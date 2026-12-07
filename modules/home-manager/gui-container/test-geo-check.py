#!/usr/bin/env python3
"""Offline mock tests for gcnt-geo-check (no external network requests)."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

SCRIPT = Path(__file__).with_name("geo-check.py").resolve()
sys.path.insert(0, str(SCRIPT.parent))

import importlib.util

_SPEC = importlib.util.spec_from_file_location("geo_check", SCRIPT)
geo_check = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(geo_check)


def _snapshot_tree(root: Path):
    """Capture a complete read-only integrity snapshot of a directory tree."""
    entries = []
    if not os.path.lexists(root):
        return [("__MISSING__",)]
    for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
        dirnames.sort()
        filenames.sort()
        cur = Path(dirpath)
        rel_dir = cur.relative_to(root).as_posix()
        st = cur.lstat()
        entries.append((rel_dir, "dir", st.st_mode, st.st_mtime_ns))
        for name in filenames:
            p = cur / name
            rel = p.relative_to(root).as_posix()
            lst = p.lstat()
            if p.is_symlink():
                entries.append((rel, "symlink", os.readlink(p), lst.st_mtime_ns))
            else:
                digest = hashlib.sha256(p.read_bytes()).hexdigest()
                entries.append((rel, "file", lst.st_mode, lst.st_size, lst.st_mtime_ns, digest))
    return entries


def _extract_nix_snippet(stdout: str) -> str:
    marker = "Recommended Nix snippet:\n"
    idx = stdout.index(marker)
    return stdout[idx + len(marker):].strip()


def _parse_snippet_attrs(snippet: str):
    """Validate structure and extract timeZone, locale, latitude, longitude."""
    pattern = re.compile(
        r"^\{\n"
        r'  timeZone = "([^"]+)";\n'
        r'  locale = "([^"]+)";\n'
        r"  geolocation = \{\n"
        r"    latitude = (-?[0-9]+\.[0-9]{4});\n"
        r"    longitude = (-?[0-9]+\.[0-9]{4});\n"
        r"  \};\n"
        r"\}$"
    )
    match = pattern.match(snippet)
    assert match is not None, f"Unexpected Nix snippet format:\n{snippet}"
    return {
        "timeZone": match.group(1),
        "locale": match.group(2),
        "latitude": float(match.group(3)),
        "longitude": float(match.group(4)),
    }


def _assert_valid_nix_syntax(snippet: str):
    nix_instantiate = shutil.which("nix-instantiate")
    if nix_instantiate:
        proc = subprocess.run(
            [nix_instantiate, "--parse", "-"],
            input=snippet,
            capture_output=True,
            text=True,
            timeout=10,
        )
        assert proc.returncode == 0, f"nix-instantiate --parse failed: {proc.stderr}\n{snippet}"


class MockGeoIPServer:
    def __init__(self, routes):
        self.routes = dict(routes)
        self.requests = []
        server_ref = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                server_ref.requests.append(self.path)
                handler = server_ref.routes.get(self.path)
                if handler is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                if callable(handler):
                    status, body = handler(self)
                else:
                    status, body = handler
                if isinstance(body, (dict, list)):
                    raw = json.dumps(body).encode("utf-8")
                    ctype = "application/json"
                elif isinstance(body, str):
                    raw = body.encode("utf-8")
                    ctype = "text/plain"
                else:
                    raw = body
                    ctype = "application/octet-stream"
                self.send_response(status)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                try:
                    self.wfile.write(raw)
                except BrokenPipeError:
                    pass

            def log_message(self, format, *args):
                pass

        self._httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._httpd.server_address[1]
        self._thread = threading.Thread(target=self._httpd.serve_forever, daemon=True)
        self._thread.start()

    def url(self, path="/geo"):
        return f"http://127.0.0.1:{self.port}{path}"

    def close(self):
        self._httpd.shutdown()
        self._httpd.server_close()
        self._thread.join(timeout=5)


def _valid_fingerprint(os_name="windows", timezone="America/Los_Angeles", locale="en-US", geolocation=None):
    return {
        "schemaVersion": 1,
        "os": os_name,
        "timezone": timezone,
        "locale": locale,
        "geolocation": geolocation,
        "fingerprint": {
            "navigator": {
                "userAgent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:146.0) Gecko/20100101 Firefox/146.0",
            },
            "screen": {
                "width": 1920,
                "height": 1080,
            },
        },
    }


class GeoCheckUnitTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / "sandbox-home"
        self.home.mkdir()
        self.profiles_dir = self.home / ".local/share/gcnt/browser-profiles"

    def write_manifest(self, time_zone="America/Los_Angeles", locale="en-US", profiles=None):
        path = self.root / "manifest.json"
        path.write_text(
            json.dumps({
                "timeZone": time_zone,
                "locale": locale,
                "profiles": profiles or {},
            }),
            encoding="utf-8",
        )
        return path

    def write_fingerprint(self, profile_name, payload):
        profile_dir = self.profiles_dir / profile_name
        profile_dir.mkdir(parents=True, exist_ok=True)
        fp_path = profile_dir / "camoufox-fingerprint.json"
        if isinstance(payload, bytes):
            fp_path.write_bytes(payload)
        elif isinstance(payload, str):
            fp_path.write_text(payload, encoding="utf-8")
        else:
            fp_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        return fp_path

    def start_server(self, routes):
        server = MockGeoIPServer(routes)
        self.addCleanup(server.close)
        return server

    def run_cli(self, *args, env_extra=None):
        env = {
            k: v
            for k, v in os.environ.items()
            if k not in ("TZ", "GUI_LOCALE", "GCNT_GEO_CHECK_URL")
        }
        env["HOME"] = str(self.home)
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=15,
        )

    def test_helpers_region_recommendation_and_haversine(self):
        self.assertEqual(geo_check.extract_locale_region("en-US"), "US")
        self.assertEqual(geo_check.extract_locale_region("lt-LT"), "LT")
        self.assertEqual(geo_check.extract_locale_region("en-LT"), "LT")
        self.assertEqual(geo_check.extract_locale_region("zh-Hans-CN"), "CN")
        self.assertIsNone(geo_check.extract_locale_region("en"))
        self.assertIsNone(geo_check.extract_locale_region("es-419"))
        self.assertIsNone(geo_check.extract_locale_region("en-u-ca-gregory"))

        self.assertEqual(geo_check.recommend_locale("en-US", "US"), "en-US")
        self.assertEqual(geo_check.recommend_locale("en-US", "LT"), "en-LT")
        self.assertEqual(geo_check.recommend_locale("lt-LT", "LT"), "lt-LT")
        self.assertEqual(geo_check.recommend_locale("en-LT", "LT"), "en-LT")
        self.assertEqual(geo_check.recommend_locale("en", "DE"), "en-DE")

        self.assertAlmostEqual(geo_check.haversine_km(34.0522, -118.2437, 34.0522, -118.2437), 0.0, places=6)
        la_to_ny = geo_check.haversine_km(34.0522, -118.2437, 40.7128, -74.0060)
        self.assertTrue(3900.0 < la_to_ny < 4000.0, la_to_ny)
        self.assertEqual(geo_check.format_nix_float(-0.00001), "0.0000")

    def test_sandbox_match_across_provider_schemas_and_valid_nix_snippet(self):
        server = self.start_server({
            "/ipwhois": (200, {
                "ip": "203.0.113.10",
                "success": True,
                "country": "United States",
                "country_code": "US",
                "region": "California",
                "city": "Los Angeles",
                "latitude": 34.0522342,
                "longitude": -118.2436849,
                "timezone": {"id": "America/Los_Angeles", "abbr": "PDT"},
            }),
            "/ipapi": (200, {
                "ip": "203.0.113.11",
                "country_name": "United States",
                "country_code": "US",
                "region": "California",
                "city": "Los Angeles",
                "latitude": 34.0522,
                "longitude": -118.2437,
                "timezone": "America/Los_Angeles",
            }),
            "/ipinfo": (200, {
                "ip": "203.0.113.12",
                "country": "US",
                "region": "California",
                "city": "Los Angeles",
                "loc": "34.0522,-118.2437",
                "timezone": "America/Los_Angeles",
            }),
        })
        manifest = self.write_manifest(time_zone="America/Los_Angeles", locale="en-US")
        before = _snapshot_tree(self.home)

        for route in ("/ipwhois", "/ipapi", "/ipinfo"):
            with self.subTest(route=route):
                res = self.run_cli(
                    "--manifest", str(manifest),
                    "--url", server.url(route),
                    env_extra={"HTTP_PROXY": "http://127.0.0.1:1", "HTTPS_PROXY": "http://127.0.0.1:1"},
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertEqual(res.stderr, "")
                self.assertIn("Status: OK", res.stdout)
                snippet = _extract_nix_snippet(res.stdout)
                _assert_valid_nix_syntax(snippet)
                attrs = _parse_snippet_attrs(snippet)
                self.assertEqual(attrs["timeZone"], "America/Los_Angeles")
                self.assertEqual(attrs["locale"], "en-US")
                self.assertAlmostEqual(attrs["latitude"], 34.0522, places=4)
                self.assertAlmostEqual(attrs["longitude"], -118.2437, places=4)

        self.assertEqual(_snapshot_tree(self.home), before)

    def test_provider_fallback_on_first_failure(self):
        server = self.start_server({
            "/fail500": (500, "internal error"),
            "/fail-api": (200, {"success": False, "message": "rate limited"}),
            "/ok": (200, {
                "ip": "198.51.100.5",
                "country_code": "LT",
                "country": "Lithuania",
                "city": "Vilnius",
                "latitude": 54.6872,
                "longitude": 25.2797,
                "timezone": "Europe/Vilnius",
            }),
        })
        manifest = self.write_manifest(time_zone="Europe/Vilnius", locale="lt-LT")
        res = self.run_cli(
            "--manifest", str(manifest),
            "--url", server.url("/fail500"),
            "--url", server.url("/fail-api"),
            "--url", server.url("/ok"),
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("Status: OK", res.stdout)
        self.assertEqual(server.requests, ["/fail500", "/fail-api", "/ok"])
        attrs = _parse_snippet_attrs(_extract_nix_snippet(res.stdout))
        self.assertEqual(attrs["timeZone"], "Europe/Vilnius")
        self.assertEqual(attrs["locale"], "lt-LT")

    def test_env_url_and_env_tz_locale_without_manifest(self):
        server = self.start_server({
            "/geo": (200, {
                "ip": "198.51.100.7",
                "country_code": "LT",
                "latitude": 54.6872,
                "longitude": 25.2797,
                "timezone": "Europe/Vilnius",
            }),
        })
        res = self.run_cli(
            env_extra={
                "TZ": "Europe/Vilnius",
                "GUI_LOCALE": "en-LT",
                "GCNT_GEO_CHECK_URL": server.url("/geo"),
            }
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        attrs = _parse_snippet_attrs(_extract_nix_snippet(res.stdout))
        self.assertEqual(attrs["locale"], "en-LT")

    def test_profile_match_without_geo_with_geo_and_before_first_run_readonly(self):
        server = self.start_server({
            "/la": (200, {
                "ip": "203.0.113.20",
                "success": True,
                "country": "United States",
                "country_code": "US",
                "city": "Los Angeles",
                "latitude": 34.0522,
                "longitude": -118.2437,
                "timezone": {"id": "America/Los_Angeles"},
            }),
        })
        manifest = self.write_manifest(
            time_zone="America/Los_Angeles",
            locale="en-US",
            profiles={
                "fox-nogeo": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": None,
                    "geolocation": None,
                },
                "fox-geo": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": "en-US",
                    # ~12 km from exit coordinates (within default 100 km tolerance)
                    "geolocation": {"latitude": 34.1500, "longitude": -118.2500, "accuracy": 50},
                },
                "fox-uninitialized": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": None,
                    "geolocation": None,
                },
            },
        )
        self.write_fingerprint(
            "fox-nogeo",
            _valid_fingerprint(os_name="windows", timezone="America/Los_Angeles", locale="en-US", geolocation=None),
        )
        self.write_fingerprint(
            "fox-geo",
            _valid_fingerprint(
                os_name="windows",
                timezone="America/Los_Angeles",
                locale="en-US",
                geolocation={"latitude": 34.1500, "longitude": -118.2500, "accuracy": 50.0},
            ),
        )

        before = _snapshot_tree(self.home)
        for profile_name in ("fox-nogeo", "fox-geo", "fox-uninitialized"):
            with self.subTest(profile=profile_name):
                res = self.run_cli(
                    "--manifest", str(manifest),
                    "--url", server.url("/la"),
                    profile_name,
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                self.assertIn("Status: OK", res.stdout)
                snippet = _extract_nix_snippet(res.stdout)
                _assert_valid_nix_syntax(snippet)
                _parse_snippet_attrs(snippet)
                if profile_name == "fox-uninitialized":
                    self.assertIn("not created yet", res.stdout)
                    self.assertFalse((self.profiles_dir / "fox-uninitialized").exists())

        self.assertEqual(_snapshot_tree(self.home), before)

    def test_sandbox_mismatches_report_diagnostics_and_actionable_snippet(self):
        server = self.start_server({
            "/vilnius": (200, {
                "ip": "198.51.100.30",
                "country_code": "LT",
                "country": "Lithuania",
                "city": "Vilnius",
                "latitude": 54.6872,
                "longitude": 25.2797,
                "timezone": "Europe/Vilnius",
            }),
        })
        manifest = self.write_manifest(time_zone="America/Los_Angeles", locale="en-US")
        before = _snapshot_tree(self.home)

        res = self.run_cli("--manifest", str(manifest), "--url", server.url("/vilnius"))
        self.assertNotEqual(res.returncode, 0)
        self.assertEqual(res.stderr, "")
        self.assertIn("Status: MISMATCH", res.stdout)
        self.assertIn("sandbox timeZone 'America/Los_Angeles' != exit timezone 'Europe/Vilnius'", res.stdout)
        self.assertIn("sandbox locale 'en-US' (region 'US') != exit country 'LT'", res.stdout)

        snippet = _extract_nix_snippet(res.stdout)
        _assert_valid_nix_syntax(snippet)
        attrs = _parse_snippet_attrs(snippet)
        self.assertEqual(attrs["timeZone"], "Europe/Vilnius")
        self.assertEqual(attrs["locale"], "en-LT")
        self.assertAlmostEqual(attrs["latitude"], 54.6872, places=4)
        self.assertAlmostEqual(attrs["longitude"], 25.2797, places=4)

        # Applying the recommended attributes must make the check pass cleanly.
        updated_manifest = self.write_manifest(
            time_zone=attrs["timeZone"],
            locale=attrs["locale"],
        )
        rerun = self.run_cli("--manifest", str(updated_manifest), "--url", server.url("/vilnius"))
        self.assertEqual(rerun.returncode, 0, rerun.stdout + rerun.stderr)
        self.assertIn("Status: OK", rerun.stdout)
        self.assertEqual(_snapshot_tree(self.home), before)

    def test_locale_without_region_is_reported_as_mismatch(self):
        server = self.start_server({
            "/us": (200, {
                "ip": "203.0.113.40",
                "country_code": "US",
                "latitude": 34.0522,
                "longitude": -118.2437,
                "timezone": "America/Los_Angeles",
            }),
        })
        manifest = self.write_manifest(time_zone="America/Los_Angeles", locale="en")
        res = self.run_cli("--manifest", str(manifest), "--url", server.url("/us"))
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("has no 2-letter region", res.stdout)
        attrs = _parse_snippet_attrs(_extract_nix_snippet(res.stdout))
        self.assertEqual(attrs["locale"], "en-US")

    def test_profile_and_saved_fingerprint_mismatches(self):
        server = self.start_server({
            "/la": (200, {
                "ip": "203.0.113.50",
                "country_code": "US",
                "latitude": 34.0522,
                "longitude": -118.2437,
                "timezone": "America/Los_Angeles",
            }),
        })
        manifest = self.write_manifest(
            time_zone="America/Los_Angeles",
            locale="en-US",
            profiles={
                "fox-drift": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": None,
                    # New York coordinates (~3936 km away from LA)
                    "geolocation": {"latitude": 40.7128, "longitude": -74.0060},
                },
                "fox-saved-only": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": None,
                    "geolocation": None,
                },
            },
        )
        self.write_fingerprint(
            "fox-drift",
            _valid_fingerprint(
                os_name="macos",
                timezone="America/New_York",
                locale="en-GB",
                geolocation={"latitude": 51.5074, "longitude": -0.1278},
            ),
        )
        self.write_fingerprint(
            "fox-saved-only",
            _valid_fingerprint(
                os_name="windows",
                timezone="America/Chicago",
                locale="en-CA",
                geolocation={"latitude": 41.8781, "longitude": -87.6298},
            ),
        )

        before = _snapshot_tree(self.home)

        res1 = self.run_cli("--manifest", str(manifest), "--url", server.url("/la"), "fox-drift")
        self.assertNotEqual(res1.returncode, 0)
        self.assertIn("Status: MISMATCH", res1.stdout)
        self.assertIn("declared geolocation", res1.stdout)
        self.assertIn("saved fingerprint os 'macos' != declared os 'windows'", res1.stdout)
        self.assertIn("saved fingerprint timezone 'America/New_York' != exit timezone 'America/Los_Angeles'", res1.stdout)
        self.assertIn("saved fingerprint locale 'en-GB' (region 'GB') != exit country 'US'", res1.stdout)
        self.assertIn("saved fingerprint locale 'en-GB' != declared profile locale 'en-US'", res1.stdout)
        self.assertIn("saved fingerprint geolocation", res1.stdout)
        _assert_valid_nix_syntax(_extract_nix_snippet(res1.stdout))

        res2 = self.run_cli("--manifest", str(manifest), "--url", server.url("/la"), "fox-saved-only")
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn("saved fingerprint timezone 'America/Chicago' != exit timezone 'America/Los_Angeles'", res2.stdout)
        self.assertIn("saved fingerprint locale 'en-CA'", res2.stdout)
        self.assertIn("saved fingerprint geolocation", res2.stdout)
        _assert_valid_nix_syntax(_extract_nix_snippet(res2.stdout))

        # Tight --max-distance-km threshold triggers mismatch even for nearby coordinates.
        manifest_near = self.write_manifest(
            time_zone="America/Los_Angeles",
            locale="en-US",
            profiles={
                "fox-near": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": None,
                    "geolocation": {"latitude": 34.1500, "longitude": -118.2500},
                },
            },
        )
        res_tight = self.run_cli(
            "--manifest", str(manifest_near),
            "--url", server.url("/la"),
            "--max-distance-km", "5",
            "fox-near",
        )
        self.assertNotEqual(res_tight.returncode, 0)
        self.assertIn("max 5.0 km", res_tight.stdout)

        self.assertEqual(_snapshot_tree(self.home), before)

    def test_unknown_and_non_camoufox_profiles_fail_closed_before_network(self):
        server = self.start_server({
            "/geo": (200, {
                "ip": "203.0.113.10",
                "country_code": "US",
                "latitude": 34.0522,
                "longitude": -118.2437,
                "timezone": "America/Los_Angeles",
            }),
        })
        manifest = self.write_manifest(
            profiles={
                "firefox-personal": {"browser": "firefox", "locale": "en-US", "localeOverride": None, "geolocation": None, "os": None},
                "fox-peter": {"browser": "camoufox", "locale": "en-US", "localeOverride": None, "geolocation": None, "os": "windows"},
            }
        )
        before = _snapshot_tree(self.home)

        unknown = self.run_cli("--manifest", str(manifest), "--url", server.url("/geo"), "missing")
        self.assertNotEqual(unknown.returncode, 0)
        self.assertIn("Unknown profile 'missing'", unknown.stderr)
        self.assertIn("fox-peter", unknown.stderr)

        non_camou = self.run_cli("--manifest", str(manifest), "--url", server.url("/geo"), "firefox-personal")
        self.assertNotEqual(non_camou.returncode, 0)
        self.assertIn("not 'camoufox'", non_camou.stderr)

        traversal = self.run_cli("--manifest", str(manifest), "--url", server.url("/geo"), "../etc")
        self.assertNotEqual(traversal.returncode, 0)
        self.assertIn("Invalid profile name", traversal.stderr)

        self.assertEqual(server.requests, [])
        self.assertEqual(_snapshot_tree(self.home), before)

    def test_corrupt_or_symlink_fingerprint_fails_closed_without_mutation(self):
        server = self.start_server({
            "/geo": (200, {
                "ip": "203.0.113.10",
                "country_code": "US",
                "latitude": 34.0522,
                "longitude": -118.2437,
                "timezone": "America/Los_Angeles",
            }),
        })
        manifest = self.write_manifest(
            profiles={
                "fox-bad": {
                    "browser": "camoufox",
                    "os": "windows",
                    "locale": "en-US",
                    "localeOverride": None,
                    "geolocation": None,
                },
            }
        )
        bad_payloads = [
            ("invalid-json", b"{not json"),
            ("bad-schema", json.dumps(dict(_valid_fingerprint(), schemaVersion=2)).encode()),
            ("bad-geo", json.dumps(dict(_valid_fingerprint(), geolocation={"latitude": 999, "longitude": 0})).encode()),
            ("missing-fp", json.dumps({k: v for k, v in _valid_fingerprint().items() if k != "fingerprint"}).encode()),
        ]
        for label, payload in bad_payloads:
            with self.subTest(label=label):
                fp_path = self.write_fingerprint("fox-bad", payload)
                before = _snapshot_tree(self.home)
                res = self.run_cli("--manifest", str(manifest), "--url", server.url("/geo"), "fox-bad")
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(res.stdout, "")
                self.assertIn("gcnt-geo-check:", res.stderr)
                self.assertEqual(fp_path.read_bytes(), payload)
                self.assertEqual(_snapshot_tree(self.home), before)

        fp_path = self.profiles_dir / "fox-bad" / "camoufox-fingerprint.json"
        fp_path.unlink()
        fp_path.symlink_to("/nonexistent/target")
        before = _snapshot_tree(self.home)
        res = self.run_cli("--manifest", str(manifest), "--url", server.url("/geo"), "fox-bad")
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("not a regular file", res.stderr)
        self.assertEqual(_snapshot_tree(self.home), before)
        self.assertEqual(server.requests, [])

    def test_network_http_timeout_and_malformed_geoip_errors_fail_closed(self):
        def slow_handler(_req):
            time.sleep(0.5)
            return (200, {"ip": "203.0.113.10", "country_code": "US", "latitude": 34.0, "longitude": -118.0, "timezone": "America/Los_Angeles"})

        server = self.start_server({
            "/http500": (500, "boom"),
            "/badjson": (200, "{broken"),
            "/listjson": (200, [1, 2, 3]),
            "/success-false": (200, {"success": False, "message": "reserved range"}),
            "/error-true": (200, {"error": True, "reason": "RateLimited"}),
            "/bogon": (200, {"ip": "127.0.0.1", "bogon": True}),
            "/missing-tz": (200, {"ip": "203.0.113.10", "country_code": "US", "latitude": 34.0, "longitude": -118.0}),
            "/missing-cc": (200, {"ip": "203.0.113.10", "timezone": "America/Los_Angeles", "latitude": 34.0, "longitude": -118.0}),
            "/missing-coords": (200, {"ip": "203.0.113.10", "country_code": "US", "timezone": "America/Los_Angeles"}),
            "/bad-coords": (200, {"ip": "203.0.113.10", "country_code": "US", "timezone": "America/Los_Angeles", "latitude": 123.0, "longitude": 0.0}),
            "/bad-loc": (200, {"ip": "203.0.113.10", "country": "US", "timezone": "America/Los_Angeles", "loc": "not-a-pair"}),
            "/oversized": (200, "x" * (geo_check.MAX_RESPONSE_BYTES + 100)),
            "/slow": slow_handler,
        })
        manifest = self.write_manifest()
        before = _snapshot_tree(self.home)

        for route in (
            "/http500", "/badjson", "/listjson", "/success-false", "/error-true",
            "/bogon", "/missing-tz", "/missing-cc", "/missing-coords",
            "/bad-coords", "/bad-loc", "/oversized",
        ):
            with self.subTest(route=route):
                res = self.run_cli("--manifest", str(manifest), "--url", server.url(route))
                self.assertNotEqual(res.returncode, 0)
                self.assertEqual(res.stdout, "")
                self.assertIn("Failed to query exit GeoIP", res.stderr)

        timeout_res = self.run_cli(
            "--manifest", str(manifest),
            "--url", server.url("/slow"),
            "--timeout", "0.15",
        )
        self.assertNotEqual(timeout_res.returncode, 0)
        self.assertIn("Failed to query exit GeoIP", timeout_res.stderr)

        # Connection refused on an unused loopback port.
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        closed_port = sock.getsockname()[1]
        sock.close()
        refused = self.run_cli(
            "--manifest", str(manifest),
            "--url", f"http://127.0.0.1:{closed_port}/geo",
        )
        self.assertNotEqual(refused.returncode, 0)
        self.assertIn("Failed to query exit GeoIP", refused.stderr)

        # Reject non-HTTP(S) schemes such as file://.
        bad_scheme = self.run_cli("--manifest", str(manifest), "--url", "file:///etc/passwd")
        self.assertNotEqual(bad_scheme.returncode, 0)
        self.assertIn("Unsupported GeoIP URL", bad_scheme.stderr)

        self.assertEqual(_snapshot_tree(self.home), before)


if __name__ == "__main__":
    unittest.main()
