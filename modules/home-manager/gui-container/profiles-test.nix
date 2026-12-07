# Local fixtures; no host profiles, credentials or public network required.
# profiles and session build with the default pin. image needs the caller's
# package set with its browsers; use it with test-gui.py --profiles.
{
  pkgs ? import (builtins.getFlake ("path:" + toString ../../..)).inputs.nixpkgs2605 {
    system = builtins.currentSystem;
    config.allowUnfree = true;
  },
}:
let
  inherit (pkgs) lib;
  browserProfiles = {
    smoke-firefox = {
      browser = "firefox";
      label = "Firefox · Тест <&> \"quoted\"";
      order = 10;
      icon = null;
      color = "#ff9e64";
      extraArgs = [ "--width=900" ];
      firefoxSettings = {
        "browser.startup.homepage" = "about:blank";
        "browser.shell.checkDefaultBrowser" = false;
      };
    };
    smoke-brave = {
      browser = "brave";
      label = "Brave · Тест";
      order = 20;
      icon = null;
      color = "#7dcfff";
      extraArgs = [
        "--no-first-run"
        "--no-default-browser-check"
      ];
      firefoxSettings = { };
    };
    smoke-chrome = browserProfiles.smoke-brave // {
      browser = "chrome";
      label = "Google Chrome · Тест";
    };
  };
  mockBrowser =
    name:
    pkgs.writeShellScriptBin name ''
      printf '%s\0' "$@" > "$TEST_ARGS"
    '';
  mkTestPng =
    name: rgb:
    pkgs.runCommand "${name}.png" { nativeBuildInputs = [ pkgs.python3 ]; } ''
      python3 - "${builtins.toString (builtins.elemAt rgb 0)}" "${builtins.toString (builtins.elemAt rgb 1)}" "${builtins.toString (builtins.elemAt rgb 2)}" "$out" <<'PY'
      import struct, sys, zlib
      r, g, b, out = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
      def chunk(kind, data):
          return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
      raw = b"".join(b"\x00" + bytes([r, g, b, 255]) * 16 for _ in range(16))
      png = (
          b"\x89PNG\r\n\x1a\n"
          + chunk(b"IHDR", struct.pack(">IIBBBBB", 16, 16, 8, 6, 0, 0, 0))
          + chunk(b"IDAT", zlib.compress(raw))
          + chunk(b"IEND", b"")
      )
      open(out, "wb").write(png)
      PY
    '';
  camoufoxPng = mkTestPng "camoufox-icon" [ 30 120 220 ];
  customPng = mkTestPng "custom-icon" [ 40 190 90 ];
  mkMockCamoufoxBrowser =
    {
      version,
      displayVersion ? null,
      withIcon ? true,
    }:
    let
      drv = pkgs.runCommand "mock-camoufox-bin-${version}" { } ''
        mkdir -p "$out/bin/fonts/LMW" "$out/bin/fonts/LW" "$out/bin/fonts/MW" "$out/bin/fonts/W" \
          "$out/bin/fonts/M" "$out/bin/fonts/L" \
          "$out/bin/fontconfig/windows" "$out/bin/fontconfig/macos" "$out/bin/fontconfig/linux"
        cat > "$out/bin/camoufox" <<'EOF'
        #!${pkgs.bash}/bin/bash
        set -euo pipefail
        printf '%s\0' "$@" > "$TEST_ARGS"
        if [[ -n ''${TEST_LAUNCHED:-} ]]; then
          printf 'launched\n' > "$TEST_LAUNCHED"
        fi
        if [[ -n ''${TEST_ENV:-} ]]; then
          ${pkgs.python3}/bin/python3 -c '
        import json, os
        data = {k: v for k, v in os.environ.items()
                if k.startswith("CAMOU_CONFIG_") or k.startswith("CAMOU_PREFS_") or k in ("FONTCONFIG_FILE", "TZ", "LD_LIBRARY_PATH")}
        open(os.environ["TEST_ENV"], "w").write(json.dumps(data, sort_keys=True))
        '
        fi
        EOF
        chmod +x "$out/bin/camoufox"
        printf '{"version":"%s","release":"beta"}\n' ${lib.escapeShellArg version} > "$out/bin/version.json"
        for os_name in windows macos linux; do
          printf '<fontconfig><dir prefix="cwd">fonts</dir></fontconfig>\n' > "$out/bin/fontconfig/$os_name/fonts.conf"
        done
        ${lib.optionalString (displayVersion != null && withIcon) ''
          mkdir -p "$out/lib/camoufox-bin-${displayVersion}/browser/chrome/icons/default"
          cp ${camoufoxPng} "$out/lib/camoufox-bin-${displayVersion}/browser/chrome/icons/default/default128.png"
        ''}
      '';
    in
    if displayVersion == null then drv else drv.overrideAttrs (_: { passthru = { inherit displayVersion; }; });
  mockCamoufoxSite = pkgs.runCommand "mock-camoufox-site" { } ''
    mkdir -p "$out/camoufox"
    cat > "$out/camoufox/__init__.py" <<'PY'
    from enum import Enum
    import json
    import os as _os
    from pathlib import Path
    import re


    class DefaultAddons(Enum):
        UBO = "UBO"


    def launch_options(
        *,
        executable_path=None,
        fingerprint=None,
        os=None,
        block_webrtc=None,
        exclude_addons=None,
        locale=None,
        config=None,
        firefox_user_prefs=None,
        env=None,
        canvas_noise=None,
        i_know_what_im_doing=None,
        geoip=None,
        ff_version=None,
        **extra,
    ):
        assert env == {}, f"Expected isolated env={{}}, got {env!r}"
        assert canvas_noise is True, f"Expected canvas_noise=True, got {canvas_noise!r}"
        assert i_know_what_im_doing is True, f"Expected i_know_what_im_doing=True, got {i_know_what_im_doing!r}"
        assert DefaultAddons.UBO in (exclude_addons or []), f"UBO must be excluded, got {exclude_addons!r}"
        assert not geoip, f"geoip must stay disabled offline, got {geoip!r}"
        assert ff_version is None, f"ff_version must not be pinned, got {ff_version!r}"
        assert isinstance(fingerprint, dict), f"fingerprint dict required, got {type(fingerprint)}"

        exe = Path(executable_path)
        ver_data = json.loads((exe.parent / "version.json").read_text(encoding="utf-8"))
        ff_major = ver_data["version"].split(".", 1)[0]

        ua = fingerprint["navigator"]["userAgent"]
        ua = re.sub(r"(?<!\d)(1[0-9]{2})(\.0)(?!\d)", rf"{ff_major}\2", ua)
        if "Windows" in ua:
            target_os = "windows"
            font_groups = ("LMW", "LW", "MW", "W")
        elif "Mac" in ua:
            target_os = "macos"
            font_groups = ("LMW", "MW", "M")
        else:
            target_os = "linux"
            font_groups = ("LMW", "LW", "L")

        camou_cfg = dict(config or {})
        camou_cfg["navigator.userAgent"] = ua
        camou_cfg["screen.width"] = fingerprint["screen"]["width"]
        camou_cfg["screen.height"] = fingerprint["screen"]["height"]
        camou_cfg["mock.deviceId"] = fingerprint["mock"]["deviceId"]
        camou_cfg["mock.os"] = target_os
        if locale:
            parts = locale.split("-", 1)
            camou_cfg["locale:language"] = parts[0]
            if len(parts) > 1:
                camou_cfg["locale:region"] = parts[1]

        prefs = dict(firefox_user_prefs or {})
        prefs.setdefault("media.peerconnection.enabled", not bool(block_webrtc))
        prefs.setdefault("intl.locale.requested", locale or "en-US")
        if "geolocation:latitude" in camou_cfg and "geolocation:longitude" in camou_cfg:
            prefs.setdefault("permissions.default.geo", 1)

        src_fc = exe.parent / "fontconfig" / target_os / "fonts.conf"
        assert src_fc.is_file(), f"Missing {src_fc}"
        fc_text = src_fc.read_text(encoding="utf-8")
        dirs_xml = "\n".join(f"<dir>{exe.parent / 'fonts' / g}</dir>" for g in font_groups)
        fc_text = fc_text.replace('<dir prefix="cwd">fonts</dir>', dirs_xml)
        cache_dir = Path(_os.environ["HOME"]) / ".cache" / "camoufox" / "fontconfig"
        cache_dir.mkdir(parents=True, exist_ok=True)
        runtime_fc = cache_dir / f"fonts-{target_os}.conf"
        runtime_fc.write_text(fc_text, encoding="utf-8")

        return {
            "executable_path": str(exe),
            "args": [],
            "env": {
                "CAMOU_CONFIG_1": json.dumps(camou_cfg, sort_keys=True),
                "CAMOU_PREFS_1": json.dumps(prefs, sort_keys=True),
                "FONTCONFIG_FILE": str(runtime_fc),
            },
            "firefox_user_prefs": prefs,
        }
    PY
    cat > "$out/camoufox/fingerprints.py" <<'PY'
    from dataclasses import dataclass
    import os
    from pathlib import Path
    from typing import Optional


    @dataclass
    class Screen:
        min_width: Optional[int] = None
        max_width: Optional[int] = None
        min_height: Optional[int] = None
        max_height: Optional[int] = None


    def generate_fingerprint(window=None, screen=None, os=None, **conditions):
        import os as _os

        counter_path = _os.environ.get("TEST_GEN_COUNT")
        count = 1
        if counter_path:
            p = Path(counter_path)
            if p.exists():
                count = int(p.read_text(encoding="utf-8").strip()) + 1
            p.write_text(f"{count}\n", encoding="utf-8")

        width = max(1920, screen.min_width or 1920) if screen else 1920
        height = max(1080, screen.min_height or 1080) if screen else 1080
        if os == "macos":
            os_name = "MacOS"
            ua = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10.15; rv:146.0) Gecko/20100101 Firefox/146.0"
            platform = "MacIntel"
        elif os == "linux":
            os_name = "Linux"
            ua = "Mozilla/5.0 (X11; Linux x86_64; rv:146.0) Gecko/20100101 Firefox/146.0"
            platform = "Linux x86_64"
        else:
            os_name = "Windows"
            ua = "Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:146.0) Gecko/20100101 Firefox/146.0"
            platform = "Win32"

        return {
            "browser": "Firefox",
            "os": os_name,
            "navigator": {
                "userAgent": ua,
                "platform": platform,
                "hardwareConcurrency": 8,
            },
            "screen": {
                "width": width,
                "height": height,
                "availWidth": width,
                "availHeight": height - 40,
            },
            "window": {
                "outerWidth": width,
                "outerHeight": height - 40,
            },
            "mock": {
                "deviceId": f"device-{os_name.lower()}-{count}",
            },
        }
    PY
  '';
  mockCamoufoxPython = pkgs.writeShellScriptBin "python3" ''
    export PYTHONPATH="${mockCamoufoxSite}''${PYTHONPATH:+:$PYTHONPATH}"
    exec ${pkgs.python3}/bin/python3 "$@"
  '';
  mockCamoufoxV1 = mkMockCamoufoxBrowser {
    version = "158.0.1";
    displayVersion = "158.0.1-beta.41";
  };
  mockCamoufoxV2 = mkMockCamoufoxBrowser {
    version = "159.0.0";
    displayVersion = "159.0.0-beta.1";
  };
  mockCamoufoxNoIcon = mkMockCamoufoxBrowser {
    version = "158.0.1";
    displayVersion = null;
    withIcon = false;
  };
  camoufoxProfiles = browserProfiles // {
    smoke-camoufox = {
      browser = "camoufox";
      label = "Camoufox · Peter";
      order = 30;
      icon = null;
      color = "#ff9e64";
      extraArgs = [ "--new-instance" ];
      firefoxSettings = {
        "browser.startup.homepage" = "about:blank";
        "browser.shell.checkDefaultBrowser" = false;
      };
      os = "windows";
      blockWebrtc = true;
      screen = {
        minWidth = 1920;
        minHeight = 1080;
        maxWidth = null;
        maxHeight = null;
      };
      locale = null;
      geolocation = null;
    };
    smoke-camoufox-geo = {
      browser = "camoufox";
      label = "Camoufox · Geo";
      order = 40;
      icon = "${customPng}";
      color = "#ff9e64";
      extraArgs = [ ];
      firefoxSettings = { };
      os = "macos";
      blockWebrtc = false;
      screen = {
        minWidth = 2560;
        minHeight = 1440;
        maxWidth = 3840;
        maxHeight = 2160;
      };
      locale = "lt-LT";
      geolocation = {
        latitude = 54.6872;
        longitude = 25.2797;
        accuracy = 50;
      };
    };
    smoke-camoufox-theme = {
      browser = "camoufox";
      label = "Camoufox · Theme";
      order = 50;
      icon = "custom-theme-icon";
      color = "#ff9e64";
      extraArgs = [ ];
      firefoxSettings = { };
      os = "windows";
      blockWebrtc = true;
      screen = {
        minWidth = 1920;
        minHeight = 1080;
        maxWidth = null;
        maxHeight = null;
      };
      locale = null;
      geolocation = null;
    };
  };
  mockFirefox = lib.makeOverridable (
    { extraPolicies ? { } }:
    pkgs.writeShellScriptBin "firefox" ''
      # policies: ${builtins.toJSON extraPolicies}
      printf '%s\0' "$@" > "$TEST_ARGS"
    ''
  );
  camoufoxDesktop = import ./applications.nix {
    pkgs = pkgs // {
      firefox = mockFirefox { };
      brave = mockBrowser "brave";
      google-chrome = mockBrowser "google-chrome-stable";
    };
    inherit lib;
    browserProfiles = camoufoxProfiles;
    firefoxPolicies = {
      Preferences."privacy.resistFingerprinting" = {
        Value = true;
        Status = "locked";
      };
    };
    camoufoxPackages = {
      browser = mockCamoufoxV1;
      python = mockCamoufoxPython;
      icon = null;
    };
    timeZone = "America/Los_Angeles";
    locale = "en-US";
  };
  camoufoxDesktopV2 = import ./applications.nix {
    pkgs = pkgs // {
      firefox = mockBrowser "firefox";
      brave = mockBrowser "brave";
      google-chrome = mockBrowser "google-chrome-stable";
    };
    inherit lib;
    browserProfiles = camoufoxProfiles;
    camoufoxPackages = {
      browser = mockCamoufoxV2;
      python = mockCamoufoxPython;
      icon = null;
    };
    timeZone = "America/Los_Angeles";
    locale = "en-US";
  };
  camoufoxEntries = pkgs.writeText "gui-host-entries-camoufox.json" (builtins.toJSON (
    import ./host-desktop.nix {
      inherit lib pkgs;
      browserProfiles = camoufoxProfiles;
      camoufoxPackages = {
        browser = mockCamoufoxV1;
        python = mockCamoufoxPython;
        icon = null;
      };
      gcnt = "/mock/gcnt";
    }
  ));
  camoufoxEntriesFallback = pkgs.writeText "gui-host-entries-camoufox-fallback.json" (builtins.toJSON (
    import ./host-desktop.nix {
      inherit lib pkgs;
      browserProfiles = camoufoxProfiles;
      camoufoxPackages = {
        browser = mockCamoufoxNoIcon;
        python = mockCamoufoxPython;
        icon = null;
      };
      gcnt = "/mock/gcnt";
    }
  ));
  camoufoxEntriesPkgIcon = pkgs.writeText "gui-host-entries-camoufox-pkg-icon.json" (builtins.toJSON (
    import ./host-desktop.nix {
      inherit lib pkgs;
      browserProfiles = camoufoxProfiles;
      camoufoxPackages = {
        browser = mockCamoufoxNoIcon;
        python = mockCamoufoxPython;
        icon = "${customPng}";
      };
      gcnt = "/mock/gcnt";
    }
  ));
  mkWindowsShortcutsFixture =
    camoufoxPackages:
    let
      mockGcnt = pkgs.writeShellScriptBin "gcnt" ''
        exit 0
      '';
      mod = import ./windows-shortcuts.nix {
        inherit lib pkgs;
        config = {
          home = {
            username = "testuser";
            profileDirectory = "/mock/profile";
            packages = [ mockGcnt ];
          };
          programs.gui-container = {
            enable = true;
            commandName = "gcnt";
            browserProfiles = camoufoxProfiles;
            inherit camoufoxPackages;
          };
        };
      };
      pkgsList = mod.config.content.home.packages;
    in
    {
      launch = lib.findFirst (p: p.name == "gcnt-windows-launch") null pkgsList;
      shortcuts = lib.findFirst (p: p.name == "gcnt-windows-shortcuts") null pkgsList;
    };
  winShortcutsCamoufox = mkWindowsShortcutsFixture {
    browser = mockCamoufoxV1;
    python = mockCamoufoxPython;
    icon = null;
  };
  winShortcutsFallback = mkWindowsShortcutsFixture {
    browser = mockCamoufoxNoIcon;
    python = mockCamoufoxPython;
    icon = null;
  };
  desktop = import ./applications.nix {
    pkgs = pkgs // {
      firefox = mockBrowser "firefox";
      brave = mockBrowser "brave";
      google-chrome = mockBrowser "google-chrome-stable";
    };
    inherit lib browserProfiles;
  };
  adversarialDesktop = import ./applications.nix {
    pkgs = pkgs // {
      firefox = mockBrowser "firefox";
      brave = mockBrowser "brave";
    };
    inherit lib;
    browserProfiles = {
      quotes = browserProfiles.smoke-firefox // {
        label = "<&> \"quoted\" \\ path";
        firefoxSettings = {
          "test.quoted\"key" = "line1\nline2\"; ); //";
          "test.integer" = 42;
          "test.boolean" = true;
        };
        extraArgs = [
          "space separated"
          "quote'arg"
          "$(touch /tmp/gcnt-should-not-exist)"
        ];
      };
    };
  };
  entries = pkgs.writeText "gui-host-entries.json" (builtins.toJSON (
    import ./host-desktop.nix {
      inherit lib pkgs browserProfiles;
      gcnt = "/mock/gcnt";
    }
  ));
in
{
  profiles =
    pkgs.runCommand "gui-container-profile-tests" { nativeBuildInputs = [ pkgs.python3 ]; }
      ''
        export HOME="$TMPDIR/home" TEST_ARGS="$TMPDIR/args"
        mkdir -p "$HOME"
        ${desktop.profileLaunchers.smoke-firefox}/bin/gcnt-profile-smoke-firefox --headless 'extra argument'
        python3 - <<'PY'
        import json, os
        from pathlib import Path
        home = Path(os.environ['HOME'])
        args = Path(os.environ['TEST_ARGS']).read_bytes().split(b'\0')[:-1]
        profile = home / '.local/share/gcnt/browser-profiles/smoke-firefox'
        assert args == [b'--width=900', b'--no-remote', b'--profile', str(profile).encode(), b'--headless', b'extra argument'], args
        assert profile.is_dir()
        prefs = profile / 'user.js'
        assert not prefs.is_symlink()
        assert 'user_pref("browser.shell.checkDefaultBrowser", false);' in prefs.read_text()
        assert 'user_pref("browser.startup.homepage", "about:blank");' in prefs.read_text()
        assert (profile.stat().st_mode & 0o777) == 0o700
        (profile / 'cookies-marker').write_text('preserved')
        prefs.write_text('stale configuration')
        PY
        ${desktop.profileLaunchers.smoke-firefox}/bin/gcnt-profile-smoke-firefox
        ${desktop.profileLaunchers.smoke-brave}/bin/gcnt-profile-smoke-brave --version
        python3 - <<'PY'
        import json, os
        from pathlib import Path
        home = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles'
        assert (home / 'smoke-firefox/cookies-marker').read_text() == 'preserved'
        assert 'stale configuration' not in (home / 'smoke-firefox/user.js').read_text()
        assert not list((home / 'smoke-firefox').glob('.user.js.*'))
        args = Path(os.environ['TEST_ARGS']).read_bytes().split(b'\0')[:-1]
        assert args == [b'--ozone-platform=wayland', b'--no-first-run', b'--no-default-browser-check',
                        ('--user-data-dir=' + str(home / 'smoke-brave')).encode(), b'--version'], args
        assert not (home / 'smoke-brave/user.js').exists()
        entries = json.loads(Path('${entries}').read_text())
        assert entries['gui-container']['exec'] == '/mock/gcnt/bin/gcnt exec foot'
        assert entries['gui-container-firefox']['exec'] == '/mock/gcnt/bin/gcnt firefox'
        assert entries['gui-container-brave']['exec'] == '/mock/gcnt/bin/gcnt brave'
        assert entries['gui-container-chrome']['exec'] == '/mock/gcnt/bin/gcnt chrome'
        assert Path(entries['gui-container-chrome']['icon']).is_file()
        assert entries['gui-container-profile-smoke-chrome']['icon'] == entries['gui-container-chrome']['icon']
        entry = entries['gui-container-profile-smoke-firefox']
        assert entry['name'] == 'GCNT · Firefox · Тест <&> "quoted"'
        assert entry['exec'] == '/mock/gcnt/bin/gcnt exec gcnt-profile-smoke-firefox'
        assert entry['icon'].endswith('/apps/firefox.png') and not entry['terminal']
        assert Path(entry['icon']).is_file()
        assert entries['gui-container-profile-smoke-brave']['icon'].endswith('/apps/brave-browser.png')
        assert Path(entries['gui-container-profile-smoke-brave']['icon']).is_file()
        assert Path(entries['gui-container']['icon']).is_file()
        PY
        ${desktop.chrome}/bin/chrome '--new-window' 'https://example.invalid/path with spaces' ""
        python3 - <<'PY'
        import os
        from pathlib import Path
        args = Path(os.environ['TEST_ARGS']).read_bytes().split(b'\0')[:-1]
        assert args == [b'--ozone-platform=wayland', b'--new-window', b'https://example.invalid/path with spaces', b""], args
        PY
        ${desktop.profileLaunchers.smoke-chrome}/bin/gcnt-profile-smoke-chrome --version
        python3 - <<'PY'
        import os
        from pathlib import Path
        profile = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/smoke-chrome'
        args = Path(os.environ['TEST_ARGS']).read_bytes().split(b'\0')[:-1]
        assert args == [b'--ozone-platform=wayland', b'--no-first-run', b'--no-default-browser-check',
                        ('--user-data-dir=' + str(profile)).encode(), b'--version'], args
        assert profile.is_dir() and not (profile / 'user.js').exists()
        PY
        # Startup cleanup covers default/named Chromium browsers, never Firefox or data.
        python3 - <<'PY'
        import os
        from pathlib import Path
        home = Path(os.environ['HOME'])
        for relative in ('.config/BraveSoftware/Brave-Browser',
                         '.config/google-chrome',
                         '.local/share/gcnt/browser-profiles/smoke-brave',
                         '.local/share/gcnt/browser-profiles/smoke-chrome',
                         '.local/share/gcnt/browser-profiles/smoke-firefox'):
            profile = home / relative
            profile.mkdir(parents=True, exist_ok=True)
            (profile / 'cookies-marker').write_text('preserved')
            for name, target in (('SingletonLock', 'old-container-36'),
                                 ('SingletonCookie', '123456'),
                                 ('SingletonSocket', '/tmp/old-brave/SingletonSocket')):
                (profile / name).symlink_to(target)
        PY
        ${desktop.resetChromiumLocks}
        ${desktop.resetChromiumLocks}
        python3 - <<'PY'
        import os
        from pathlib import Path
        home = Path(os.environ['HOME'])
        for relative in ('.config/BraveSoftware/Brave-Browser',
                         '.config/google-chrome',
                         '.local/share/gcnt/browser-profiles/smoke-brave',
                         '.local/share/gcnt/browser-profiles/smoke-chrome'):
            profile = home / relative
            assert (profile / 'cookies-marker').read_text() == 'preserved'
            for name in ('SingletonLock', 'SingletonCookie', 'SingletonSocket'):
                assert not os.path.lexists(profile / name)
        firefox = home / '.local/share/gcnt/browser-profiles/smoke-firefox'
        assert (firefox / 'SingletonLock').is_symlink()
        # Unexpected regular files/directories must not be deleted.
        brave = home / '.local/share/gcnt/browser-profiles/smoke-brave'
        (brave / 'SingletonLock').write_text('not a symlink')
        (brave / 'SingletonSocket').mkdir()
        PY
        ${desktop.resetChromiumLocks}
        # Normal browser launches must leave current locks untouched.
        ln -s current-container-42 "$HOME/.local/share/gcnt/browser-profiles/smoke-brave/SingletonCookie"
        ${desktop.profileLaunchers.smoke-brave}/bin/gcnt-profile-smoke-brave --version
        python3 - <<'PY'
        import os
        from pathlib import Path
        brave = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/smoke-brave'
        assert (brave / 'SingletonLock').read_text() == 'not a symlink'
        assert (brave / 'SingletonSocket').is_dir()
        assert os.readlink(brave / 'SingletonCookie') == 'current-container-42'
        PY
        ${adversarialDesktop.profileLaunchers.quotes}/bin/gcnt-profile-quotes
        python3 - <<'PY'
        import json, os
        from pathlib import Path
        args = Path(os.environ['TEST_ARGS']).read_bytes().split(b'\0')[:-1]
        assert args[:3] == [b'space separated', b"quote'arg", b'$(touch /tmp/gcnt-should-not-exist)'], args
        prefs = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/quotes/user.js'
        values = {}
        for line in prefs.read_text().splitlines():
            if line:
                key, value = json.loads('[' + line[len('user_pref('):-2] + ']')
                values[key] = value
        assert values == {'test.quoted"key': 'line1\nline2"; ); //', 'test.integer': 42, 'test.boolean': True}, values
        PY

        # Camoufox first run: offline atomic fingerprint generation, env isolation, policies isolation.
        export TEST_ENV="$TMPDIR/camoufox-env.json"
        export TEST_GEN_COUNT="$TMPDIR/camoufox-gen-count"
        export TEST_LAUNCHED="$TMPDIR/camoufox-launched"
        rm -f "$TEST_ENV" "$TEST_GEN_COUNT" "$TEST_LAUNCHED"
        CAMOU_CONFIG_99='stale-config' CAMOU_PREFS_99='stale-prefs' FONTCONFIG_FILE='/stale/fonts.conf' \
          LD_LIBRARY_PATH='/existing/lib:${lib.getLib pkgs.libglvnd}/lib:/existing/lib' \
          ${camoufoxDesktop.profileLaunchers.smoke-camoufox}/bin/gcnt-profile-smoke-camoufox --headless 'https://example.invalid/a b'
        python3 - <<'PY'
        import json, os
        from pathlib import Path

        home = Path(os.environ['HOME'])
        profile = home / '.local/share/gcnt/browser-profiles/smoke-camoufox'
        fp_file = profile / 'camoufox-fingerprint.json'
        assert fp_file.is_file() and not fp_file.is_symlink()
        assert (fp_file.stat().st_mode & 0o777) == 0o600
        assert not list(profile.glob('.camoufox-fingerprint.*'))
        assert not (profile / 'user.js').exists()
        assert Path(os.environ['TEST_GEN_COUNT']).read_text().strip() == '1'

        record = json.loads(fp_file.read_text(encoding='utf-8'))
        assert record['schemaVersion'] == 1
        assert record['os'] == 'windows'
        assert record['timezone'] == 'America/Los_Angeles'
        assert record['locale'] == 'en-US'
        assert record['geolocation'] is None
        assert isinstance(record['fingerprint'], dict)
        assert record['fingerprint']['os'] == 'Windows'
        assert record['fingerprint']['screen']['width'] >= 1920
        assert record['fingerprint']['screen']['height'] >= 1080
        first_device_id = record['fingerprint']['mock']['deviceId']

        args = Path(os.environ['TEST_ARGS']).read_bytes().split(b'\0')[:-1]
        assert args == [b'--new-instance', b'--no-remote', b'--profile', str(profile).encode(),
                        b'--headless', b'https://example.invalid/a b'], args

        env = json.loads(Path(os.environ['TEST_ENV']).read_text(encoding='utf-8'))
        assert 'CAMOU_CONFIG_99' not in env
        assert 'CAMOU_PREFS_99' not in env
        assert env['TZ'] == 'America/Los_Angeles'
        ld_entries = env['LD_LIBRARY_PATH'].split(':')
        assert len(ld_entries) == len(set(ld_entries)), ld_entries
        assert '${lib.getLib pkgs.libglvnd}/lib' in ld_entries, ld_entries
        assert '${lib.getLib pkgs.libgbm}/lib' in ld_entries, ld_entries
        assert '${lib.getLib pkgs.wayland}/lib' in ld_entries, ld_entries
        assert '${lib.getLib pkgs.libpulseaudio}/lib' in ld_entries, ld_entries
        assert ld_entries[-1] == '/existing/lib', ld_entries
        fc_path = Path(env['FONTCONFIG_FILE'])
        assert fc_path.is_file()
        fc_text = fc_path.read_text(encoding='utf-8')
        assert '/bin/fonts/W</dir>' in fc_text and '/bin/fonts/LMW</dir>' in fc_text
        assert '/bin/fonts/L</dir>' not in fc_text

        cfg = json.loads(env['CAMOU_CONFIG_1'])
        assert cfg['timezone'] == 'America/Los_Angeles'
        assert cfg['locale:language'] == 'en' and cfg['locale:region'] == 'US'
        assert not any(k.startswith('geolocation:') for k in cfg)
        assert 'addons' not in cfg
        assert 'Windows NT' in cfg['navigator.userAgent']
        assert 'Firefox/158.0' in cfg['navigator.userAgent']
        assert cfg['mock.deviceId'] == first_device_id

        prefs = json.loads(env['CAMOU_PREFS_1'])
        assert prefs['media.peerconnection.enabled'] is False
        assert prefs['browser.startup.homepage'] == 'about:blank'
        assert prefs['browser.shell.checkDefaultBrowser'] is False
        assert 'permissions.default.geo' not in prefs
        assert 'privacy.resistFingerprinting' not in prefs

        # Verify Firefox policies applied to Firefox, NOT to Camoufox launcher.
        ff_script = Path('${camoufoxDesktop.firefox}/bin/firefox').read_text(encoding='utf-8')
        assert 'privacy.resistFingerprinting' in ff_script
        cm_script = Path('${camoufoxDesktop.profileLaunchers.smoke-camoufox}/bin/gcnt-profile-smoke-camoufox').read_text(encoding='utf-8')
        assert 'privacy.resistFingerprinting' not in cm_script
        assert '${camoufoxDesktop.firefox}' not in cm_script
        assert not (Path('${camoufoxDesktop.profileLaunchers.smoke-camoufox}/bin/camoufox').exists())

        # Create cookies marker and snapshot fingerprint file bytes before second launch.
        (profile / 'cookies.sqlite').write_text('cookie-data-v1', encoding='utf-8')
        Path(os.environ['TMPDIR'], 'fp-snapshot.json').write_bytes(fp_file.read_bytes())
        PY

        # Camoufox second run: reuses saved fingerprint without regeneration, preserves cookies.
        rm -f "$TEST_ENV" "$TEST_LAUNCHED"
        ${camoufoxDesktop.profileLaunchers.smoke-camoufox}/bin/gcnt-profile-smoke-camoufox
        python3 - <<'PY'
        import json, os
        from pathlib import Path
        profile = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/smoke-camoufox'
        fp_file = profile / 'camoufox-fingerprint.json'
        snapshot = Path(os.environ['TMPDIR'], 'fp-snapshot.json').read_bytes()
        assert Path(os.environ['TEST_GEN_COUNT']).read_text().strip() == '1'
        assert fp_file.read_bytes() == snapshot
        assert (profile / 'cookies.sqlite').read_text(encoding='utf-8') == 'cookie-data-v1'
        env = json.loads(Path(os.environ['TEST_ENV']).read_text(encoding='utf-8'))
        cfg = json.loads(env['CAMOU_CONFIG_1'])
        assert cfg['mock.deviceId'] == json.loads(snapshot)['fingerprint']['mock']['deviceId']
        assert 'Firefox/158.0' in cfg['navigator.userAgent']
        PY

        # Camoufox core upgrade (158 -> 159): updates ONLY Firefox version, preserves device & cookies.
        rm -f "$TEST_ENV" "$TEST_LAUNCHED"
        ${camoufoxDesktopV2.profileLaunchers.smoke-camoufox}/bin/gcnt-profile-smoke-camoufox
        python3 - <<'PY'
        import json, os
        from pathlib import Path
        profile = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/smoke-camoufox'
        fp_file = profile / 'camoufox-fingerprint.json'
        snapshot = Path(os.environ['TMPDIR'], 'fp-snapshot.json').read_bytes()
        assert Path(os.environ['TEST_GEN_COUNT']).read_text().strip() == '1'
        assert fp_file.read_bytes() == snapshot
        assert (profile / 'cookies.sqlite').read_text(encoding='utf-8') == 'cookie-data-v1'
        env = json.loads(Path(os.environ['TEST_ENV']).read_text(encoding='utf-8'))
        cfg = json.loads(env['CAMOU_CONFIG_1'])
        saved_fp = json.loads(snapshot)['fingerprint']
        assert cfg['mock.deviceId'] == saved_fp['mock']['deviceId']
        assert cfg['screen.width'] == saved_fp['screen']['width']
        assert cfg['screen.height'] == saved_fp['screen']['height']
        assert 'Firefox/159.0' in cfg['navigator.userAgent']
        assert 'Windows NT' in cfg['navigator.userAgent']
        PY

        # Explicit OS override (macos), blockWebrtc=false, custom locale/screen/geolocation.
        rm -f "$TEST_ENV" "$TEST_LAUNCHED"
        ${camoufoxDesktop.profileLaunchers.smoke-camoufox-geo}/bin/gcnt-profile-smoke-camoufox-geo
        python3 - <<'PY'
        import json, os
        from pathlib import Path
        profile = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/smoke-camoufox-geo'
        record = json.loads((profile / 'camoufox-fingerprint.json').read_text(encoding='utf-8'))
        assert record['os'] == 'macos'
        assert record['locale'] == 'lt-LT'
        assert record['geolocation'] == {'latitude': 54.6872, 'longitude': 25.2797, 'accuracy': 50.0}
        env = json.loads(Path(os.environ['TEST_ENV']).read_text(encoding='utf-8'))
        cfg = json.loads(env['CAMOU_CONFIG_1'])
        prefs = json.loads(env['CAMOU_PREFS_1'])
        assert cfg['mock.os'] == 'macos'
        assert cfg['screen.width'] >= 2560 and cfg['screen.height'] >= 1440
        assert cfg['locale:language'] == 'lt' and cfg['locale:region'] == 'LT'
        assert cfg['geolocation:latitude'] == 54.6872
        assert cfg['geolocation:longitude'] == 25.2797
        assert cfg['geolocation:accuracy'] == 50.0
        assert prefs['media.peerconnection.enabled'] is True
        assert prefs['permissions.default.geo'] == 1
        fc_text = Path(env['FONTCONFIG_FILE']).read_text(encoding='utf-8')
        assert '/bin/fonts/M</dir>' in fc_text and '/bin/fonts/W</dir>' not in fc_text
        PY

        # Fail-closed on corrupt/incompatible fingerprint files without overwriting or launching.
        python3 - <<'PY'
        import json, os, subprocess
        from pathlib import Path

        launcher = '${camoufoxDesktop.profileLaunchers.smoke-camoufox}/bin/gcnt-profile-smoke-camoufox'
        profile = Path(os.environ['HOME']) / '.local/share/gcnt/browser-profiles/smoke-camoufox'
        fp_file = profile / 'camoufox-fingerprint.json'
        launched = Path(os.environ['TEST_LAUNCHED'])
        gen_before = Path(os.environ['TEST_GEN_COUNT']).read_text().strip()

        valid_record = json.loads(Path(os.environ['TMPDIR'], 'fp-snapshot.json').read_text(encoding='utf-8'))
        bad_cases = [
            ('corrupt-json', b'{broken json'),
            ('bad-schema', json.dumps(dict(valid_record, schemaVersion=99)).encode()),
            ('missing-fp', json.dumps({k: v for k, v in valid_record.items() if k != 'fingerprint'}).encode()),
            ('wrong-os', json.dumps(dict(valid_record, os='macos')).encode()),
            ('bad-ua-os', json.dumps(dict(valid_record, fingerprint=dict(
                valid_record['fingerprint'],
                navigator={'userAgent': 'Mozilla/5.0 (X11; Linux x86_64; rv:146.0) Gecko/20100101 Firefox/146.0'}
            ))).encode()),
        ]
        for label, payload in bad_cases:
            fp_file.write_bytes(payload)
            if launched.exists():
                launched.unlink()
            res = subprocess.run([launcher], capture_output=True, text=True)
            assert res.returncode != 0, f"{label} unexpectedly succeeded"
            assert not launched.exists(), f"{label} launched browser"
            assert fp_file.read_bytes() == payload, f"{label} modified fingerprint file"
            assert (profile / 'cookies.sqlite').read_text(encoding='utf-8') == 'cookie-data-v1'
            assert Path(os.environ['TEST_GEN_COUNT']).read_text().strip() == gen_before

        # Symlink at fingerprint path must also fail closed without following or replacing it.
        fp_file.unlink()
        fp_file.symlink_to('/nonexistent/target')
        if launched.exists():
            launched.unlink()
        res = subprocess.run([launcher], capture_output=True, text=True)
        assert res.returncode != 0
        assert not launched.exists()
        assert fp_file.is_symlink() and os.readlink(fp_file) == '/nonexistent/target'
        assert (profile / 'cookies.sqlite').read_text(encoding='utf-8') == 'cookie-data-v1'
        fp_file.unlink()
        fp_file.write_bytes(Path(os.environ['TMPDIR'], 'fp-snapshot.json').read_bytes())
        PY

        # Chromium lock cleanup excludes Camoufox profiles just like Firefox.
        python3 - <<'PY'
        import os, shutil
        from pathlib import Path
        home = Path(os.environ['HOME'])
        for relative in ('.local/share/gcnt/browser-profiles/smoke-brave',
                         '.local/share/gcnt/browser-profiles/smoke-camoufox'):
            p = home / relative
            p.mkdir(parents=True, exist_ok=True)
            for name in ('SingletonLock', 'SingletonCookie', 'SingletonSocket'):
                link = p / name
                if link.is_dir() and not link.is_symlink():
                    shutil.rmtree(link)
                elif os.path.lexists(link):
                    link.unlink()
                link.symlink_to('old-container-99')
        PY
        ${camoufoxDesktop.resetChromiumLocks}
        python3 - <<'PY'
        import os
        from pathlib import Path
        home = Path(os.environ['HOME'])
        brave = home / '.local/share/gcnt/browser-profiles/smoke-brave'
        camou = home / '.local/share/gcnt/browser-profiles/smoke-camoufox'
        for name in ('SingletonLock', 'SingletonCookie', 'SingletonSocket'):
            assert not os.path.lexists(brave / name)
            assert (camou / name).is_symlink()
        PY

        # Desktop entries & Windows shortcuts for Camoufox (package icon, Firefox fallback, icon override).
        python3 - <<'PY'
        import json, re
        from pathlib import Path

        entries = json.loads(Path('${camoufoxEntries}').read_text(encoding='utf-8'))
        assert 'gui-container-camoufox' not in entries
        cm = entries['gui-container-profile-smoke-camoufox']
        assert cm['name'] == 'GCNT · Camoufox · Peter'
        assert cm['exec'] == '/mock/gcnt/bin/gcnt exec gcnt-profile-smoke-camoufox'
        assert cm['icon'].endswith('/lib/camoufox-bin-158.0.1-beta.41/browser/chrome/icons/default/default128.png')
        assert Path(cm['icon']).is_file()
        assert entries['gui-container-profile-smoke-camoufox-geo']['icon'] == '${customPng}'
        assert entries['gui-container-profile-smoke-camoufox-theme']['icon'] == 'custom-theme-icon'

        fallback = json.loads(Path('${camoufoxEntriesFallback}').read_text(encoding='utf-8'))
        assert fallback['gui-container-profile-smoke-camoufox']['icon'] == fallback['gui-container-firefox']['icon']

        pkg_icon = json.loads(Path('${camoufoxEntriesPkgIcon}').read_text(encoding='utf-8'))
        assert pkg_icon['gui-container-profile-smoke-camoufox']['icon'] == '${customPng}'
        assert pkg_icon['gui-container-profile-smoke-camoufox-theme']['icon'] == 'custom-theme-icon'

        def load_manifest(shortcuts_pkg):
            script = Path(shortcuts_pkg, 'bin/gcnt-windows-shortcuts').read_text(encoding='utf-8')
            match = re.search(r'/nix/store/[^\s"]+-gcnt-windows-shortcuts\.json', script)
            assert match, script
            return json.loads(Path(match.group(0)).read_text(encoding='utf-8'))

        manifest = load_manifest('${winShortcutsCamoufox.shortcuts}')
        apps = {a['id']: a for a in manifest['applications']}
        assert 'gui-container-camoufox' not in apps
        assert 'gui-container-profile-smoke-camoufox' in apps
        assert 'gui-container-profile-smoke-camoufox-geo' in apps
        assert 'gui-container-profile-smoke-camoufox-theme' in apps
        ff_ico = Path(apps['gui-container-firefox']['icon']).read_bytes()
        cm_ico = Path(apps['gui-container-profile-smoke-camoufox']['icon']).read_bytes()
        geo_ico = Path(apps['gui-container-profile-smoke-camoufox-geo']['icon']).read_bytes()
        theme_ico = Path(apps['gui-container-profile-smoke-camoufox-theme']['icon']).read_bytes()
        assert cm_ico and cm_ico != ff_ico
        assert geo_ico and geo_ico != cm_ico and geo_ico != ff_ico
        assert theme_ico == cm_ico

        launch_script = Path('${winShortcutsCamoufox.launch}/bin/gcnt-windows-launch').read_text(encoding='utf-8')
        assert 'gui-container-profile-smoke-camoufox)' in launch_script
        assert 'gui-container-camoufox)' not in launch_script

        fb_manifest = load_manifest('${winShortcutsFallback.shortcuts}')
        fb_apps = {a['id']: a for a in fb_manifest['applications']}
        fb_ff_ico = Path(fb_apps['gui-container-firefox']['icon']).read_bytes()
        fb_cm_ico = Path(fb_apps['gui-container-profile-smoke-camoufox']['icon']).read_bytes()
        assert fb_cm_ico == fb_ff_ico
        PY

        # Built gcnt-geo-check wrapper uses embedded manifest and checks sandbox + saved Camoufox profiles read-only.
        python3 - <<'PY'
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
        import json, os, subprocess, threading
        from pathlib import Path

        geo_bin = '${camoufoxDesktop.geoCheck}/bin/gcnt-geo-check'
        home = Path(os.environ['HOME'])
        fp_file = home / '.local/share/gcnt/browser-profiles/smoke-camoufox/camoufox-fingerprint.json'
        fp_before = fp_file.read_bytes()

        responses = {
            '/la': (200, {
                'ip': '203.0.113.10',
                'success': True,
                'country': 'United States',
                'country_code': 'US',
                'city': 'Los Angeles',
                'latitude': 34.0522,
                'longitude': -118.2437,
                'timezone': {'id': 'America/Los_Angeles'},
            }),
            '/lt': (200, {
                'ip': '198.51.100.20',
                'country_code': 'LT',
                'country': 'Lithuania',
                'city': 'Vilnius',
                'latitude': 54.6872,
                'longitude': 25.2797,
                'timezone': 'Europe/Vilnius',
            }),
        }

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                status, payload = responses[self.path]
                raw = json.dumps(payload).encode('utf-8')
                self.send_response(status)
                self.send_header('Content-Type', 'application/json')
                self.send_header('Content-Length', str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)
            def log_message(self, fmt, *args):
                pass

        httpd = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        port = httpd.server_address[1]
        thread = threading.Thread(target=httpd.serve_forever, daemon=True)
        thread.start()
        try:
            ok_sandbox = subprocess.run([geo_bin, '--url', f'http://127.0.0.1:{port}/la'], capture_output=True, text=True)
            assert ok_sandbox.returncode == 0, ok_sandbox.stdout + ok_sandbox.stderr
            assert 'Status: OK' in ok_sandbox.stdout
            assert 'timeZone = "America/Los_Angeles";' in ok_sandbox.stdout
            assert 'locale = "en-US";' in ok_sandbox.stdout

            ok_profile = subprocess.run([geo_bin, '--url', f'http://127.0.0.1:{port}/la', 'smoke-camoufox'], capture_output=True, text=True)
            assert ok_profile.returncode == 0, ok_profile.stdout + ok_profile.stderr
            assert 'Status: OK' in ok_profile.stdout
            assert str(fp_file) in ok_profile.stdout

            # smoke-camoufox-geo has locale=lt-LT and Vilnius coordinates -> mismatch against LA exit.
            bad_geo = subprocess.run([geo_bin, '--url', f'http://127.0.0.1:{port}/la', 'smoke-camoufox-geo'], capture_output=True, text=True)
            assert bad_geo.returncode != 0
            assert 'Status: MISMATCH' in bad_geo.stdout
            assert 'declared geolocation' in bad_geo.stdout

            # LT exit mismatches America/Los_Angeles sandbox.
            bad_sandbox = subprocess.run([geo_bin, '--url', f'http://127.0.0.1:{port}/lt'], capture_output=True, text=True)
            assert bad_sandbox.returncode != 0
            assert 'Status: MISMATCH' in bad_sandbox.stdout
            assert 'timeZone = "Europe/Vilnius";' in bad_sandbox.stdout
            assert 'locale = "en-LT";' in bad_sandbox.stdout

            assert fp_file.read_bytes() == fp_before
        finally:
            httpd.shutdown()
            httpd.server_close()
            thread.join(timeout=5)
        PY
        touch "$out"
      '';
  session = pkgs.runCommand "gui-container-session-tests" {
    nativeBuildInputs = [ pkgs.python3 pkgs.coreutils pkgs.bash pkgs.shellcheck pkgs.dbus ];
    TEST_SESSION = pkgs.writeShellScript "gui-session-test" (builtins.readFile ./session.sh);
    TEST_EXEC = pkgs.writeShellScript "gui-exec-test" (builtins.readFile ./exec.sh);
    TEST_DBUS_RUN = "${pkgs.dbus}/bin/dbus-run-session";
    TEST_DBUS_CONFIG = "${pkgs.dbus}/share/dbus-1/session.conf";
    TEST_DBUS_SEND = "${pkgs.dbus}/bin/dbus-send";
  } ''
    shellcheck -s bash ${./session.sh} ${./exec.sh} ${./launcher.sh}
    python3 ${./test-session.py}
    touch "$out"
  '';
  image = import ./image.nix {
    inherit pkgs lib browserProfiles;
    gpu = false;
    packages = [ ];
  };
}
