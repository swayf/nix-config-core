#!/usr/bin/env python3
"""Read-only exit GeoIP checker for GUI sandboxes and Camoufox profiles.

Queries the active container egress GeoIP over HTTPS (bypassing any proxy env
vars so traffic follows the container gateway directly), compares it against the
declared sandbox timeZone/locale and an optional Camoufox profile declaration
plus saved fingerprint file, and prints a ready-to-paste Nix snippet without
creating or modifying any files on disk.
"""
import argparse
import json
import math
import os
from pathlib import Path
import re
import socket
import sys
import urllib.error
import urllib.parse
import urllib.request

DEFAULT_PROVIDERS = (
    "https://ipwho.is/",
    "https://ipapi.co/json/",
    "https://ipinfo.io/json",
)
DEFAULT_TIMEOUT_SECONDS = 15.0
DEFAULT_MAX_DISTANCE_KM = 100.0
MAX_RESPONSE_BYTES = 65536
EARTH_RADIUS_KM = 6371.0088

FINGERPRINT_FILENAME = "camoufox-fingerprint.json"
SCHEMA_VERSION = 1
VALID_OS = ("windows", "macos", "linux")

TIMEZONE_RE = re.compile(r"^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*$")
LOCALE_RE = re.compile(r"^[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*$")
PROFILE_NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_-]*$")
COUNTRY_CODE_RE = re.compile(r"^[A-Za-z]{2}$")


class GeoCheckError(RuntimeError):
    """Fail-closed operational or validation error."""


def _is_strict_int(value):
    return isinstance(value, int) and not isinstance(value, bool)


def _is_real_number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def _is_nonempty_str(value):
    return isinstance(value, str) and len(value.strip()) > 0


def _parse_coordinate(value, minimum, maximum, name):
    if isinstance(value, bool):
        raise GeoCheckError(f"{name} must be a finite number in [{minimum}, {maximum}].")
    if isinstance(value, str):
        stripped = value.strip()
        if not stripped:
            raise GeoCheckError(f"{name} must be a finite number in [{minimum}, {maximum}].")
        try:
            numeric = float(stripped)
        except ValueError as exc:
            raise GeoCheckError(f"{name} is not a valid number: {value!r}.") from exc
    elif isinstance(value, (int, float)):
        numeric = float(value)
    else:
        raise GeoCheckError(f"{name} must be a finite number in [{minimum}, {maximum}].")
    if not math.isfinite(numeric) or not (minimum <= numeric <= maximum):
        raise GeoCheckError(f"{name} must be a finite number in [{minimum}, {maximum}].")
    return numeric


def validate_geolocation(geo, context="geolocation"):
    if geo is None:
        return None
    if not isinstance(geo, dict):
        raise GeoCheckError(f"{context} must be an object or null.")
    unknown = set(geo.keys()) - {"latitude", "longitude", "accuracy"}
    if unknown:
        raise GeoCheckError(f"{context} contains unsupported keys: {sorted(unknown)}.")
    if "latitude" not in geo or "longitude" not in geo:
        raise GeoCheckError(f"{context} must contain latitude and longitude.")
    lat = geo["latitude"]
    lon = geo["longitude"]
    if not _is_real_number(lat) or not (-90.0 <= float(lat) <= 90.0):
        raise GeoCheckError(f"{context}.latitude must be a finite number in [-90, 90].")
    if not _is_real_number(lon) or not (-180.0 <= float(lon) <= 180.0):
        raise GeoCheckError(f"{context}.longitude must be a finite number in [-180, 180].")
    normalized = {
        "latitude": float(lat),
        "longitude": float(lon),
    }
    if "accuracy" in geo and geo["accuracy"] is not None:
        acc = geo["accuracy"]
        if not _is_real_number(acc) or float(acc) <= 0.0:
            raise GeoCheckError(f"{context}.accuracy must be a positive finite number.")
        normalized["accuracy"] = float(acc)
    return normalized


def extract_locale_region(tag):
    """Extract ISO-3166-1 alpha-2 region code from a BCP 47 locale tag, or None."""
    if not _is_nonempty_str(tag):
        return None
    parts = tag.strip().split("-")
    if len(parts) < 2:
        return None
    for subtag in parts[1:]:
        if len(subtag) == 1:
            # Extension/private-use singleton: no region subtag may follow.
            break
        if len(subtag) == 4 and subtag.isalpha():
            # Script subtag (e.g. Latn, Hans) precedes region.
            continue
        if len(subtag) == 2 and subtag.isalpha():
            return subtag.upper()
        break
    return None


def recommend_locale(expected_locale, exit_country_code):
    """Choose a deterministic BCP 47 locale matching exit_country_code.

    Preserves expected_locale verbatim when its region already matches the exit
    country (e.g. lt-LT or en-LT for LT, en-US for US). Otherwise keeps the
    primary language subtag from expected_locale (defaulting to 'en') paired
    with exit_country_code (e.g. en-LT, en-DE).
    """
    if _is_nonempty_str(expected_locale) and LOCALE_RE.match(expected_locale.strip()):
        cleaned = expected_locale.strip()
        if extract_locale_region(cleaned) == exit_country_code:
            return cleaned
        primary_lang = cleaned.split("-", 1)[0].lower()
    else:
        primary_lang = "en"
    return f"{primary_lang}-{exit_country_code}"


def haversine_km(lat1, lon1, lat2, lon2):
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    dphi = math.radians(lat2 - lat1)
    dlambda = math.radians(lon2 - lon1)
    a = (
        math.sin(dphi / 2.0) ** 2
        + math.cos(phi1) * math.cos(phi2) * math.sin(dlambda / 2.0) ** 2
    )
    return 2.0 * EARTH_RADIUS_KM * math.asin(min(1.0, math.sqrt(a)))


def format_nix_float(value):
    rounded = round(float(value), 4)
    if rounded == 0.0:
        rounded = 0.0
    return f"{rounded:.4f}"


def format_nix_string(value):
    escaped = (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("${", "\\${")
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\t", "\\t")
    )
    return f'"{escaped}"'


def format_nix_snippet(timezone, locale, latitude, longitude):
    return (
        "{\n"
        f"  timeZone = {format_nix_string(timezone)};\n"
        f"  locale = {format_nix_string(locale)};\n"
        "  geolocation = {\n"
        f"    latitude = {format_nix_float(latitude)};\n"
        f"    longitude = {format_nix_float(longitude)};\n"
        "  };\n"
        "}"
    )


def parse_geoip_response(data):
    """Normalize and strictly validate a GeoIP JSON payload.

    Supports ipwho.is, ipapi.co/json/, and ipinfo.io/json response schemas.
    """
    if not isinstance(data, dict):
        raise GeoCheckError("GeoIP response root must be a JSON object.")

    if data.get("success") is False:
        reason = data.get("message") or "provider reported success=false"
        raise GeoCheckError(f"GeoIP provider error: {reason}")
    if data.get("error"):
        reason = data.get("reason") or data.get("message") or data.get("error")
        raise GeoCheckError(f"GeoIP provider error: {reason}")
    if data.get("status") == "fail":
        reason = data.get("message") or "provider reported status=fail"
        raise GeoCheckError(f"GeoIP provider error: {reason}")
    if data.get("bogon") is True:
        raise GeoCheckError("GeoIP provider reported a bogon/private IP address.")

    ip_val = data.get("ip") or data.get("query")
    if not _is_nonempty_str(ip_val):
        raise GeoCheckError("GeoIP response missing non-empty 'ip' field.")
    ip_str = ip_val.strip()

    country_code_raw = data.get("country_code") or data.get("countryCode")
    if country_code_raw is None:
        country_field = data.get("country")
        if _is_nonempty_str(country_field) and COUNTRY_CODE_RE.match(country_field.strip()):
            country_code_raw = country_field.strip()
    if not _is_nonempty_str(country_code_raw) or not COUNTRY_CODE_RE.match(country_code_raw.strip()):
        raise GeoCheckError("GeoIP response missing valid 2-letter 'country_code'.")
    country_code = country_code_raw.strip().upper()

    tz_raw = data.get("timezone")
    if isinstance(tz_raw, dict):
        tz_raw = tz_raw.get("id")
    if not _is_nonempty_str(tz_raw) or not TIMEZONE_RE.match(tz_raw.strip()):
        raise GeoCheckError(f"GeoIP response missing valid IANA 'timezone': {tz_raw!r}.")
    timezone = tz_raw.strip()

    lat_raw = data.get("latitude") if "latitude" in data else data.get("lat")
    lon_raw = data.get("longitude") if "longitude" in data else data.get("lon")
    if lat_raw is None or lon_raw is None:
        loc_raw = data.get("loc")
        if not _is_nonempty_str(loc_raw):
            raise GeoCheckError("GeoIP response missing 'latitude'/'longitude' or 'loc'.")
        loc_parts = [part.strip() for part in loc_raw.split(",")]
        if len(loc_parts) != 2:
            raise GeoCheckError(f"GeoIP response has invalid 'loc' format: {loc_raw!r}.")
        lat_raw, lon_raw = loc_parts
    latitude = _parse_coordinate(lat_raw, -90.0, 90.0, "latitude")
    longitude = _parse_coordinate(lon_raw, -180.0, 180.0, "longitude")

    country_name = data.get("country_name")
    if not _is_nonempty_str(country_name):
        c_field = data.get("country")
        if _is_nonempty_str(c_field) and not COUNTRY_CODE_RE.match(c_field.strip()):
            country_name = c_field.strip()
        else:
            country_name = None
    else:
        country_name = country_name.strip()

    region = data.get("region") or data.get("regionName")
    region = region.strip() if _is_nonempty_str(region) else None
    city = data.get("city")
    city = city.strip() if _is_nonempty_str(city) else None

    return {
        "ip": ip_str,
        "country_code": country_code,
        "country": country_name,
        "region": region,
        "city": city,
        "timezone": timezone,
        "latitude": latitude,
        "longitude": longitude,
    }


def _validate_provider_url(url):
    parsed = urllib.parse.urlparse(url)
    if parsed.scheme not in ("https", "http") or not parsed.netloc:
        raise GeoCheckError(f"Unsupported GeoIP URL (expected http:// or https://): {url!r}.")


def fetch_geoip_from_url(url, timeout):
    _validate_provider_url(url)
    request = urllib.request.Request(
        url,
        headers={
            "User-Agent": "gcnt-geo-check/1",
            "Accept": "application/json",
        },
    )
    # Bypass host/env proxy variables so traffic uses the container gateway directly.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(request, timeout=timeout) as response:
            status = getattr(response, "status", 200)
            if status != 200:
                raise GeoCheckError(f"HTTP {status}")
            raw = response.read(MAX_RESPONSE_BYTES + 1)
    except urllib.error.HTTPError as exc:
        raise GeoCheckError(f"HTTP {exc.code}: {exc.reason}") from exc
    except urllib.error.URLError as exc:
        raise GeoCheckError(f"network error: {exc.reason}") from exc
    except (TimeoutError, socket.timeout) as exc:
        raise GeoCheckError(f"timed out after {timeout:g}s") from exc
    except OSError as exc:
        raise GeoCheckError(f"network error: {exc}") from exc

    if len(raw) > MAX_RESPONSE_BYTES:
        raise GeoCheckError(f"response exceeded {MAX_RESPONSE_BYTES} bytes")
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise GeoCheckError(f"invalid JSON: {exc}") from exc

    parsed = parse_geoip_response(payload)
    parsed["provider"] = url
    return parsed


def fetch_geoip(urls, timeout):
    errors = []
    for url in urls:
        try:
            return fetch_geoip_from_url(url, timeout)
        except GeoCheckError as exc:
            errors.append(f"{url}: {exc}")
    details = "; ".join(errors) if errors else "no GeoIP providers configured"
    raise GeoCheckError(f"Failed to query exit GeoIP ({details}).")


def load_manifest(path):
    manifest_path = Path(path)
    try:
        data = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise GeoCheckError(f"Failed to read manifest {manifest_path}: {exc}") from exc
    if not isinstance(data, dict):
        raise GeoCheckError(f"Manifest {manifest_path} root must be a JSON object.")
    tz = data.get("timeZone")
    locale = data.get("locale")
    profiles = data.get("profiles", {})
    if not _is_nonempty_str(tz) or not TIMEZONE_RE.match(tz):
        raise GeoCheckError(f"Manifest {manifest_path} has invalid timeZone: {tz!r}.")
    if not _is_nonempty_str(locale) or not LOCALE_RE.match(locale):
        raise GeoCheckError(f"Manifest {manifest_path} has invalid locale: {locale!r}.")
    if not isinstance(profiles, dict):
        raise GeoCheckError(f"Manifest {manifest_path} profiles must be a JSON object.")
    return {
        "timeZone": tz,
        "locale": locale,
        "profiles": profiles,
    }


def load_saved_fingerprint_readonly(fp_path):
    """Read and validate camoufox-fingerprint.json without mutating the filesystem.

    Returns None if the file does not exist yet; raises GeoCheckError if the
    path is a symlink, non-regular file, unreadable, invalid JSON, or violates
    schemaVersion 1.
    """
    if not os.path.lexists(fp_path):
        return None
    if os.path.islink(fp_path) or not os.path.isfile(fp_path):
        raise GeoCheckError(f"Fingerprint path {fp_path} is not a regular file.")
    try:
        raw = fp_path.read_text(encoding="utf-8")
        record = json.loads(raw)
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise GeoCheckError(f"Failed to parse saved fingerprint {fp_path}: {exc}") from exc

    if not isinstance(record, dict):
        raise GeoCheckError(f"Saved fingerprint {fp_path} root must be a JSON object.")
    version = record.get("schemaVersion")
    if not _is_strict_int(version) or version != SCHEMA_VERSION:
        raise GeoCheckError(
            f"Saved fingerprint {fp_path} has unsupported schemaVersion {version!r} "
            f"(expected {SCHEMA_VERSION})."
        )
    saved_os = record.get("os")
    if saved_os not in VALID_OS:
        raise GeoCheckError(f"Saved fingerprint {fp_path} has invalid os {saved_os!r}.")
    saved_tz = record.get("timezone")
    if not _is_nonempty_str(saved_tz) or not TIMEZONE_RE.match(saved_tz):
        raise GeoCheckError(f"Saved fingerprint {fp_path} has invalid timezone {saved_tz!r}.")
    saved_locale = record.get("locale")
    if saved_locale is not None and (
        not _is_nonempty_str(saved_locale) or not LOCALE_RE.match(saved_locale)
    ):
        raise GeoCheckError(f"Saved fingerprint {fp_path} has invalid locale {saved_locale!r}.")
    saved_geo = validate_geolocation(
        record.get("geolocation"), context=f"{fp_path} geolocation"
    )
    fp = record.get("fingerprint")
    if not isinstance(fp, dict) or not fp:
        raise GeoCheckError(f"Saved fingerprint {fp_path} payload must be a non-empty object.")
    if not isinstance(fp.get("navigator"), dict) or not isinstance(fp.get("screen"), dict):
        raise GeoCheckError(
            f"Saved fingerprint {fp_path} payload must contain navigator and screen objects."
        )
    return {
        "schemaVersion": version,
        "os": saved_os,
        "timezone": saved_tz,
        "locale": saved_locale,
        "geolocation": saved_geo,
    }


def evaluate_check(
    exit_geo,
    sandbox_tz,
    sandbox_locale,
    *,
    profile_name=None,
    profile_decl=None,
    saved_record=None,
    max_distance_km=DEFAULT_MAX_DISTANCE_KM,
):
    mismatches = []
    exit_tz = exit_geo["timezone"]
    exit_cc = exit_geo["country_code"]
    exit_lat = exit_geo["latitude"]
    exit_lon = exit_geo["longitude"]

    if sandbox_tz != exit_tz:
        mismatches.append(f"sandbox timeZone '{sandbox_tz}' != exit timezone '{exit_tz}'")

    if profile_name is None:
        effective_locale = sandbox_locale
        region = extract_locale_region(effective_locale)
        if region is None:
            mismatches.append(
                f"sandbox locale '{effective_locale}' has no 2-letter region matching exit country '{exit_cc}'"
            )
        elif region != exit_cc:
            mismatches.append(
                f"sandbox locale '{effective_locale}' (region '{region}') != exit country '{exit_cc}'"
            )
    else:
        effective_locale = (
            profile_decl["locale"] if profile_decl is not None else sandbox_locale
        )
        region = extract_locale_region(effective_locale)
        if region is None:
            mismatches.append(
                f"profile '{profile_name}' locale '{effective_locale}' has no 2-letter region "
                f"matching exit country '{exit_cc}'"
            )
        elif region != exit_cc:
            mismatches.append(
                f"profile '{profile_name}' locale '{effective_locale}' (region '{region}') "
                f"!= exit country '{exit_cc}'"
            )

        decl_geo = profile_decl["geolocation"] if profile_decl is not None else None
        if decl_geo is not None:
            dist = haversine_km(decl_geo["latitude"], decl_geo["longitude"], exit_lat, exit_lon)
            if dist > max_distance_km:
                mismatches.append(
                    f"profile '{profile_name}' declared geolocation "
                    f"({decl_geo['latitude']:.4f}, {decl_geo['longitude']:.4f}) is {dist:.1f} km "
                    f"from exit ({exit_lat:.4f}, {exit_lon:.4f}) (max {max_distance_km:.1f} km)"
                )

        if saved_record is not None:
            if profile_decl is not None and profile_decl.get("os") is not None:
                if saved_record["os"] != profile_decl["os"]:
                    mismatches.append(
                        f"saved fingerprint os '{saved_record['os']}' != declared os '{profile_decl['os']}'"
                    )
            if saved_record["timezone"] != exit_tz:
                mismatches.append(
                    f"saved fingerprint timezone '{saved_record['timezone']}' != exit timezone '{exit_tz}'"
                )
            elif saved_record["timezone"] != sandbox_tz:
                mismatches.append(
                    f"saved fingerprint timezone '{saved_record['timezone']}' != sandbox timeZone '{sandbox_tz}'"
                )

            saved_locale = saved_record["locale"]
            if saved_locale is None:
                mismatches.append(
                    f"saved fingerprint locale is null (declared profile locale '{effective_locale}')"
                )
            else:
                saved_region = extract_locale_region(saved_locale)
                if saved_region is None:
                    mismatches.append(
                        f"saved fingerprint locale '{saved_locale}' has no 2-letter region "
                        f"matching exit country '{exit_cc}'"
                    )
                elif saved_region != exit_cc:
                    mismatches.append(
                        f"saved fingerprint locale '{saved_locale}' (region '{saved_region}') "
                        f"!= exit country '{exit_cc}'"
                    )
                if saved_locale != effective_locale:
                    mismatches.append(
                        f"saved fingerprint locale '{saved_locale}' != declared profile locale '{effective_locale}'"
                    )

            saved_geo = saved_record["geolocation"]
            if saved_geo is not None:
                dist = haversine_km(
                    saved_geo["latitude"], saved_geo["longitude"], exit_lat, exit_lon
                )
                if dist > max_distance_km:
                    mismatches.append(
                        f"saved fingerprint geolocation "
                        f"({saved_geo['latitude']:.4f}, {saved_geo['longitude']:.4f}) is {dist:.1f} km "
                        f"from exit ({exit_lat:.4f}, {exit_lon:.4f}) (max {max_distance_km:.1f} km)"
                    )

    recommended_locale = recommend_locale(effective_locale, exit_cc)
    snippet = format_nix_snippet(exit_tz, recommended_locale, exit_lat, exit_lon)
    return {
        "ok": len(mismatches) == 0,
        "mismatches": mismatches,
        "recommended": {
            "timeZone": exit_tz,
            "locale": recommended_locale,
            "geolocation": {
                "latitude": round(exit_lat, 4),
                "longitude": round(exit_lon, 4),
            },
        },
        "snippet": snippet,
    }


def _format_geo(geo):
    if geo is None:
        return "unset"
    base = f"{geo['latitude']:.4f}, {geo['longitude']:.4f}"
    if "accuracy" in geo:
        return f"{base} (accuracy {geo['accuracy']:g} m)"
    return base


def _format_locale(locale):
    if locale is None:
        return "unset"
    region = extract_locale_region(locale)
    return f"{locale} (region: {region or 'none'})"


def render_report(
    exit_geo,
    sandbox_tz,
    sandbox_locale,
    evaluation,
    *,
    profile_name=None,
    profile_decl=None,
    fp_path=None,
    saved_record=None,
):
    location_parts = [p for p in (exit_geo["city"], exit_geo["region"], exit_geo["country"]) if p]
    if location_parts:
        location_str = f"{', '.join(location_parts)} ({exit_geo['country_code']})"
    else:
        location_str = exit_geo["country_code"]

    lines = [
        "Exit GeoIP:",
        f"  IP:          {exit_geo['ip']}",
        f"  Location:    {location_str}",
        f"  Timezone:    {exit_geo['timezone']}",
        f"  Coordinates: {exit_geo['latitude']:.4f}, {exit_geo['longitude']:.4f}",
        f"  Provider:    {exit_geo['provider']}",
        "",
    ]

    if profile_name is None:
        lines.extend([
            "Expected (sandbox):",
            f"  timeZone:    {sandbox_tz}",
            f"  locale:      {_format_locale(sandbox_locale)}",
            "",
        ])
    else:
        effective_locale = (
            profile_decl["locale"] if profile_decl is not None else sandbox_locale
        )
        decl_geo = profile_decl["geolocation"] if profile_decl is not None else None
        lines.extend([
            f"Expected (sandbox + profile '{profile_name}'):",
            f"  sandbox timeZone:  {sandbox_tz}",
            f"  sandbox locale:    {_format_locale(sandbox_locale)}",
            f"  profile locale:    {_format_locale(effective_locale)}",
            f"  profile geo:       {_format_geo(decl_geo)}",
        ])
        if saved_record is None:
            lines.append(f"  saved fingerprint: not created yet ({fp_path})")
        else:
            lines.extend([
                f"  saved fingerprint: {fp_path}",
                f"  saved os:          {saved_record['os']}",
                f"  saved timeZone:    {saved_record['timezone']}",
                f"  saved locale:      {_format_locale(saved_record['locale'])}",
                f"  saved geo:         {_format_geo(saved_record['geolocation'])}",
            ])
        lines.append("")

    if evaluation["ok"]:
        lines.append("Status: OK")
    else:
        lines.append("Status: MISMATCH")
        lines.append("Mismatches:")
        for item in evaluation["mismatches"]:
            lines.append(f"  - {item}")

    lines.extend([
        "",
        "Recommended Nix snippet:",
        evaluation["snippet"],
    ])
    return "\n".join(lines) + "\n"


def parse_args(argv):
    parser = argparse.ArgumentParser(
        prog="gcnt-geo-check",
        description=(
            "Read-only check comparing the container exit GeoIP against declared "
            "sandbox timeZone/locale and an optional Camoufox profile."
        ),
    )
    parser.add_argument(
        "profile",
        nargs="?",
        default=None,
        help="Optional declared Camoufox profile name to verify against exit GeoIP.",
    )
    parser.add_argument(
        "--manifest",
        default=None,
        help="Path to read-only JSON sandbox/profile manifest.",
    )
    parser.add_argument(
        "--profiles-dir",
        default=None,
        help="Directory holding persistent browser profiles (read-only).",
    )
    parser.add_argument(
        "--timezone",
        default=None,
        help="Override expected sandbox IANA timeZone.",
    )
    parser.add_argument(
        "--locale",
        default=None,
        help="Override expected sandbox BCP 47 locale.",
    )
    parser.add_argument(
        "--url",
        action="append",
        dest="urls",
        default=None,
        help="Explicit GeoIP JSON endpoint URL (may be repeated; disables default providers).",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_SECONDS,
        help=f"Per-provider HTTP timeout in seconds (default: {DEFAULT_TIMEOUT_SECONDS:g}).",
    )
    parser.add_argument(
        "--max-distance-km",
        type=float,
        default=DEFAULT_MAX_DISTANCE_KM,
        help=f"Maximum allowed distance in km for profile geolocation (default: {DEFAULT_MAX_DISTANCE_KM:g}).",
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else list(argv))

    if not math.isfinite(args.timeout) or args.timeout <= 0.0:
        raise GeoCheckError("--timeout must be a positive finite number.")
    if not math.isfinite(args.max_distance_km) or args.max_distance_km < 0.0:
        raise GeoCheckError("--max-distance-km must be a non-negative finite number.")

    manifest = load_manifest(args.manifest) if args.manifest else None

    sandbox_tz = args.timezone
    if sandbox_tz is None:
        sandbox_tz = manifest["timeZone"] if manifest is not None else os.environ.get("TZ")
    if not _is_nonempty_str(sandbox_tz) or not TIMEZONE_RE.match(sandbox_tz.strip()):
        raise GeoCheckError(f"Expected sandbox timeZone is missing or invalid: {sandbox_tz!r}.")
    sandbox_tz = sandbox_tz.strip()

    sandbox_locale = args.locale
    if sandbox_locale is None:
        sandbox_locale = (
            manifest["locale"] if manifest is not None else os.environ.get("GUI_LOCALE")
        )
    if not _is_nonempty_str(sandbox_locale) or not LOCALE_RE.match(sandbox_locale.strip()):
        raise GeoCheckError(f"Expected sandbox locale is missing or invalid: {sandbox_locale!r}.")
    sandbox_locale = sandbox_locale.strip()

    profile_name = args.profile
    profile_decl = None
    fp_path = None
    saved_record = None

    if profile_name is not None:
        if not PROFILE_NAME_RE.match(profile_name):
            raise GeoCheckError(f"Invalid profile name: {profile_name!r}.")
        if manifest is not None:
            profiles = manifest["profiles"]
            if profile_name not in profiles:
                camoufox_names = sorted(
                    name for name, spec in profiles.items() if spec.get("browser") == "camoufox"
                )
                hint = (
                    f" Declared Camoufox profiles: {', '.join(camoufox_names)}."
                    if camoufox_names
                    else " No Camoufox profiles are declared in this sandbox."
                )
                raise GeoCheckError(f"Unknown profile {profile_name!r}.{hint}")
            raw_decl = profiles[profile_name]
            browser = raw_decl.get("browser")
            if browser != "camoufox":
                raise GeoCheckError(
                    f"Profile {profile_name!r} uses browser {browser!r}, not 'camoufox' "
                    "(omit PROFILE to check sandbox-level timeZone/locale)."
                )
            if "localeOverride" in raw_decl:
                decl_locale = (
                    raw_decl["localeOverride"]
                    if raw_decl["localeOverride"] is not None
                    else sandbox_locale
                )
            else:
                decl_locale = (
                    raw_decl["locale"] if raw_decl.get("locale") is not None else sandbox_locale
                )
            if not _is_nonempty_str(decl_locale) or not LOCALE_RE.match(decl_locale):
                raise GeoCheckError(
                    f"Manifest profile {profile_name!r} has invalid locale: {decl_locale!r}."
                )
            profile_decl = {
                "browser": browser,
                "os": raw_decl.get("os"),
                "locale": decl_locale,
                "geolocation": validate_geolocation(
                    raw_decl.get("geolocation"), context=f"manifest profile {profile_name!r} geolocation"
                ),
            }

        if args.profiles_dir is not None:
            profiles_dir = Path(args.profiles_dir)
        else:
            home = os.environ.get("HOME")
            if not _is_nonempty_str(home):
                raise GeoCheckError("HOME is not set and --profiles-dir was not provided.")
            profiles_dir = Path(home) / ".local" / "share" / "gcnt" / "browser-profiles"

        fp_path = profiles_dir / profile_name / FINGERPRINT_FILENAME
        saved_record = load_saved_fingerprint_readonly(fp_path)

    if args.urls:
        urls = list(args.urls)
    else:
        env_url = os.environ.get("GCNT_GEO_CHECK_URL", "").strip()
        urls = [env_url] if env_url else list(DEFAULT_PROVIDERS)

    for url in urls:
        _validate_provider_url(url)

    exit_geo = fetch_geoip(urls, args.timeout)
    evaluation = evaluate_check(
        exit_geo,
        sandbox_tz,
        sandbox_locale,
        profile_name=profile_name,
        profile_decl=profile_decl,
        saved_record=saved_record,
        max_distance_km=args.max_distance_km,
    )
    sys.stdout.write(
        render_report(
            exit_geo,
            sandbox_tz,
            sandbox_locale,
            evaluation,
            profile_name=profile_name,
            profile_decl=profile_decl,
            fp_path=fp_path,
            saved_record=saved_record,
        )
    )
    return 0 if evaluation["ok"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except GeoCheckError as error:
        print(f"gcnt-geo-check: {error}", file=sys.stderr)
        sys.exit(1)
