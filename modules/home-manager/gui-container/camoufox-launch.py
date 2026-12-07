#!/usr/bin/env python3
"""Manual Camoufox profile launcher with atomic persistent fingerprint storage.

Persists <profileDir>/camoufox-fingerprint.json (schemaVersion 1) on first run,
reuses it on every subsequent launch without regeneration, synchronizes only the
Firefox version from the active Camoufox binary via camoufox.launch_options, and
fails closed without modifying the file if it is corrupted or incompatible.
"""
import argparse
import errno
import json
import math
import os
from pathlib import Path
import sys
import tempfile

FINGERPRINT_FILENAME = "camoufox-fingerprint.json"
SCHEMA_VERSION = 1
VALID_OS = ("windows", "macos", "linux")
OS_UA_MARKERS = {
    "windows": ("Windows",),
    "macos": ("Macintosh", "Mac OS X"),
    "linux": ("Linux",),
}
CONFLICTING_PREF_PREFIXES = (
    "privacy.resistFingerprinting",
    "privacy.fingerprintingProtection",
)
CONFLICTING_PREF_KEYS = frozenset({
    "media.peerconnection.enabled",
    "intl.locale.requested",
    "permissions.default.geo",
    "gfx.bundled-fonts.activate",
    "webgl.disabled",
})


class CamoufoxProfileError(RuntimeError):
    """Fail-closed error raised before mutating profile state or launching."""


def _is_strict_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _is_real_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _is_nonempty_str(value):
    return isinstance(value, str) and len(value.strip()) > 0


def validate_geolocation(geo, context="geolocation"):
    if geo is None:
        return None
    if not isinstance(geo, dict):
        raise CamoufoxProfileError(f"{context} must be an object or null.")
    unknown = set(geo.keys()) - {"latitude", "longitude", "accuracy"}
    if unknown:
        raise CamoufoxProfileError(f"{context} contains unsupported keys: {sorted(unknown)}.")
    if "latitude" not in geo or "longitude" not in geo:
        raise CamoufoxProfileError(f"{context} must contain latitude and longitude.")
    lat = geo["latitude"]
    lon = geo["longitude"]
    if not _is_real_number(lat) or not (-90.0 <= float(lat) <= 90.0):
        raise CamoufoxProfileError(f"{context}.latitude must be a finite number in [-90, 90].")
    if not _is_real_number(lon) or not (-180.0 <= float(lon) <= 180.0):
        raise CamoufoxProfileError(f"{context}.longitude must be a finite number in [-180, 180].")
    normalized = {
        "latitude": float(lat),
        "longitude": float(lon),
    }
    if "accuracy" in geo and geo["accuracy"] is not None:
        acc = geo["accuracy"]
        if not _is_real_number(acc) or float(acc) <= 0.0:
            raise CamoufoxProfileError(f"{context}.accuracy must be a positive finite number.")
        normalized["accuracy"] = float(acc)
    return normalized


def is_conflicting_pref(key):
    if key in CONFLICTING_PREF_KEYS:
        return True
    for prefix in CONFLICTING_PREF_PREFIXES:
        if key == prefix or key.startswith(prefix + "."):
            return True
    return False


def validate_firefox_settings(settings):
    if not isinstance(settings, dict):
        raise CamoufoxProfileError("firefoxSettings must be an object.")
    for key, value in settings.items():
        if not isinstance(key, str) or not key:
            raise CamoufoxProfileError("firefoxSettings keys must be non-empty strings.")
        if is_conflicting_pref(key):
            raise CamoufoxProfileError(
                f"firefoxSettings key {key!r} conflicts with Camoufox fingerprint management."
            )
        if not isinstance(value, (bool, int, str)):
            raise CamoufoxProfileError(
                f"firefoxSettings[{key!r}] must be a bool, int, or string."
            )
    return dict(settings)


def validate_config(cfg):
    if not isinstance(cfg, dict):
        raise CamoufoxProfileError("Profile config must be a JSON object.")
    target_os = cfg.get("os")
    if target_os not in VALID_OS:
        raise CamoufoxProfileError(f"Unsupported Camoufox os: {target_os!r}.")
    timezone = cfg.get("timezone")
    if not _is_nonempty_str(timezone):
        raise CamoufoxProfileError("Profile config timezone must be a non-empty string.")
    locale = cfg.get("locale")
    if locale is not None and not _is_nonempty_str(locale):
        raise CamoufoxProfileError("Profile config locale must be a non-empty string or null.")
    block_webrtc = cfg.get("blockWebrtc")
    if not isinstance(block_webrtc, bool):
        raise CamoufoxProfileError("Profile config blockWebrtc must be a boolean.")
    screen = cfg.get("screen")
    if not isinstance(screen, dict):
        raise CamoufoxProfileError("Profile config screen must be an object.")
    min_w = screen.get("minWidth")
    min_h = screen.get("minHeight")
    max_w = screen.get("maxWidth")
    max_h = screen.get("maxHeight")
    if not _is_strict_int(min_w) or min_w <= 0 or not _is_strict_int(min_h) or min_h <= 0:
        raise CamoufoxProfileError("Profile config screen.minWidth and minHeight must be positive integers.")
    if max_w is not None and (not _is_strict_int(max_w) or max_w < min_w):
        raise CamoufoxProfileError("Profile config screen.maxWidth must be an integer >= minWidth.")
    if max_h is not None and (not _is_strict_int(max_h) or max_h < min_h):
        raise CamoufoxProfileError("Profile config screen.maxHeight must be an integer >= minHeight.")
    extra_args = cfg.get("extraArgs", [])
    if not isinstance(extra_args, list) or not all(isinstance(a, str) for a in extra_args):
        raise CamoufoxProfileError("Profile config extraArgs must be a list of strings.")
    return {
        "os": target_os,
        "timezone": timezone,
        "locale": locale,
        "blockWebrtc": block_webrtc,
        "screen": {
            "minWidth": min_w,
            "minHeight": min_h,
            "maxWidth": max_w,
            "maxHeight": max_h,
        },
        "geolocation": validate_geolocation(cfg.get("geolocation"), context="config.geolocation"),
        "extraArgs": list(extra_args),
        "firefoxSettings": validate_firefox_settings(cfg.get("firefoxSettings", {})),
    }


def validate_record(record, expected_os):
    if not isinstance(record, dict):
        raise CamoufoxProfileError("Fingerprint file root must be a JSON object.")
    version = record.get("schemaVersion")
    if not _is_strict_int(version) or version != SCHEMA_VERSION:
        raise CamoufoxProfileError(
            f"Unsupported fingerprint schemaVersion {version!r} (expected {SCHEMA_VERSION})."
        )
    saved_os = record.get("os")
    if saved_os not in VALID_OS:
        raise CamoufoxProfileError(f"Invalid fingerprint os {saved_os!r}.")
    if saved_os != expected_os:
        raise CamoufoxProfileError(
            f"Saved fingerprint os {saved_os!r} does not match declared profile os {expected_os!r}."
        )
    if not _is_nonempty_str(record.get("timezone")):
        raise CamoufoxProfileError("Fingerprint timezone must be a non-empty string.")
    saved_locale = record.get("locale")
    if saved_locale is not None and not _is_nonempty_str(saved_locale):
        raise CamoufoxProfileError("Fingerprint locale must be a non-empty string or null.")
    validate_geolocation(record.get("geolocation"), context="fingerprint.geolocation")
    fp = record.get("fingerprint")
    if not isinstance(fp, dict) or not fp:
        raise CamoufoxProfileError("Fingerprint payload must be a non-empty JSON object.")
    navigator = fp.get("navigator")
    screen = fp.get("screen")
    if not isinstance(navigator, dict) or not isinstance(screen, dict):
        raise CamoufoxProfileError("Fingerprint payload must contain navigator and screen objects.")
    ua = navigator.get("userAgent")
    if not _is_nonempty_str(ua):
        raise CamoufoxProfileError("Fingerprint navigator.userAgent must be a non-empty string.")
    if not any(marker in ua for marker in OS_UA_MARKERS[expected_os]):
        raise CamoufoxProfileError(
            f"Fingerprint userAgent {ua!r} is incompatible with declared os {expected_os!r}."
        )
    return record


def _load_existing_record(fp_path, expected_os):
    if os.path.islink(fp_path) or not os.path.isfile(fp_path):
        raise CamoufoxProfileError(
            f"Refusing to launch: {fp_path} is not a regular file; existing profile data left untouched."
        )
    try:
        raw = fp_path.read_text(encoding="utf-8")
        record = json.loads(raw)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise CamoufoxProfileError(
            f"Refusing to launch: could not parse {fp_path} ({exc}); file was not overwritten."
        ) from exc
    try:
        return validate_record(record, expected_os)
    except CamoufoxProfileError as exc:
        raise CamoufoxProfileError(
            f"Refusing to launch: invalid or incompatible {fp_path} ({exc}); file was not overwritten."
        ) from exc


def _fsync_directory(directory):
    try:
        dir_fd = os.open(str(directory), os.O_RDONLY)
    except OSError:
        return
    try:
        os.fsync(dir_fd)
    except OSError:
        pass
    finally:
        os.close(dir_fd)


def _write_new_record_atomically(fp_path, record):
    profile_dir = fp_path.parent
    serialized = json.dumps(record, indent=2, sort_keys=True) + "\n"
    fd, tmp_name = tempfile.mkstemp(
        prefix=".camoufox-fingerprint.",
        suffix=".tmp",
        dir=str(profile_dir),
    )
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            os.fchmod(handle.fileno(), 0o600)
            handle.write(serialized)
            handle.flush()
            os.fsync(handle.fileno())
        try:
            # Hard-link fails if another launcher created fp_path concurrently.
            os.link(str(tmp_path), str(fp_path))
            os.unlink(str(tmp_path))
        except FileExistsError:
            os.unlink(str(tmp_path))
            return False
        except OSError as exc:
            if exc.errno not in (errno.EPERM, errno.EOPNOTSUPP, errno.EXDEV, errno.ENOSYS):
                raise
            if os.path.lexists(fp_path):
                os.unlink(str(tmp_path))
                return False
            os.replace(str(tmp_path), str(fp_path))
        _fsync_directory(profile_dir)
        return True
    except BaseException:
        try:
            if os.path.lexists(tmp_path):
                os.unlink(str(tmp_path))
        except OSError:
            pass
        raise


def _load_camoufox_api():
    from camoufox import DefaultAddons, launch_options
    from camoufox.fingerprints import Screen, generate_fingerprint

    return DefaultAddons, launch_options, Screen, generate_fingerprint


def load_or_create_record(profile_dir, cfg):
    fp_path = profile_dir / FINGERPRINT_FILENAME
    if os.path.lexists(fp_path):
        return _load_existing_record(fp_path, cfg["os"])

    _, _, Screen, generate_fingerprint = _load_camoufox_api()
    screen_cfg = cfg["screen"]
    screen_kwargs = {
        "min_width": screen_cfg["minWidth"],
        "min_height": screen_cfg["minHeight"],
    }
    if screen_cfg["maxWidth"] is not None:
        screen_kwargs["max_width"] = screen_cfg["maxWidth"]
    if screen_cfg["maxHeight"] is not None:
        screen_kwargs["max_height"] = screen_cfg["maxHeight"]

    fingerprint = generate_fingerprint(
        os=cfg["os"],
        screen=Screen(**screen_kwargs),
    )
    record = {
        "schemaVersion": SCHEMA_VERSION,
        "os": cfg["os"],
        "timezone": cfg["timezone"],
        "locale": cfg["locale"],
        "geolocation": cfg["geolocation"],
        "fingerprint": fingerprint,
    }
    validate_record(record, cfg["os"])
    created = _write_new_record_atomically(fp_path, record)
    if not created:
        return _load_existing_record(fp_path, cfg["os"])
    return record


def merge_library_paths(*paths):
    seen = set()
    merged = []
    for raw in paths:
        if not raw:
            continue
        for entry in str(raw).split(":"):
            if entry and entry not in seen:
                seen.add(entry)
                merged.append(entry)
    return ":".join(merged)


def build_launch_environment(executable, cfg, record, library_path=None):
    DefaultAddons, launch_options, _, _ = _load_camoufox_api()
    camou_config = {"timezone": cfg["timezone"]}
    geo = cfg["geolocation"]
    if geo is not None:
        camou_config["geolocation:latitude"] = geo["latitude"]
        camou_config["geolocation:longitude"] = geo["longitude"]
        if "accuracy" in geo:
            camou_config["geolocation:accuracy"] = geo["accuracy"]

    options = launch_options(
        executable_path=executable,
        fingerprint=record["fingerprint"],
        os=cfg["os"],
        block_webrtc=cfg["blockWebrtc"],
        exclude_addons=[DefaultAddons.UBO],
        locale=cfg["locale"],
        config=camou_config,
        firefox_user_prefs=dict(cfg["firefoxSettings"]),
        env={},
        canvas_noise=True,
        i_know_what_im_doing=True,
    )

    child_env = {
        key: value
        for key, value in os.environ.items()
        if not key.startswith("CAMOU_CONFIG_") and not key.startswith("CAMOU_PREFS_")
    }
    child_env["TZ"] = cfg["timezone"]
    for key, value in options.get("env", {}).items():
        child_env[key] = str(value)
    if library_path:
        merged_ld = merge_library_paths(library_path, child_env.get("LD_LIBRARY_PATH"))
        if merged_ld:
            child_env["LD_LIBRARY_PATH"] = merged_ld
    return child_env


def parse_args(argv):
    if "--" in argv:
        sep = argv.index("--")
        own_argv = argv[:sep]
        browser_args = argv[sep + 1:]
    else:
        own_argv = argv
        browser_args = []

    parser = argparse.ArgumentParser(description="Launch a persistent Camoufox profile.")
    parser.add_argument("--config", required=True, help="Path to JSON profile config.")
    parser.add_argument("--profile", required=True, help="Path to persistent profile directory.")
    parser.add_argument("--executable", required=True, help="Path to camoufox binary.")
    parser.add_argument(
        "--library-path",
        default="",
        help="Optional colon-separated library path prepended to child LD_LIBRARY_PATH.",
    )
    parsed = parser.parse_args(own_argv)
    return parsed, browser_args


def main(argv=None):
    parsed, browser_args = parse_args(sys.argv[1:] if argv is None else list(argv))
    os.umask(0o077)

    try:
        raw_cfg = json.loads(Path(parsed.config).read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise CamoufoxProfileError(f"Failed to read profile config {parsed.config}: {exc}") from exc

    cfg = validate_config(raw_cfg)
    executable = parsed.executable
    if not (os.path.isfile(executable) and os.access(executable, os.X_OK)):
        raise CamoufoxProfileError(f"Camoufox executable is missing or not executable: {executable}")

    profile_dir = Path(parsed.profile)
    profile_dir.mkdir(parents=True, exist_ok=True)
    record = load_or_create_record(profile_dir, cfg)
    child_env = build_launch_environment(executable, cfg, record, library_path=parsed.library_path)
    argv_exec = [
        executable,
        *cfg["extraArgs"],
        "--no-remote",
        "--profile",
        str(profile_dir),
        *browser_args,
    ]
    os.execve(executable, argv_exec, child_env)


if __name__ == "__main__":
    try:
        main()
    except CamoufoxProfileError as error:
        print(f"camoufox-launch: {error}", file=sys.stderr)
        sys.exit(1)
