{
  pkgs,
  lib,
  browserProfiles,
  firefoxPolicies ? { },
  camoufoxPackages ? null,
  camoufoxLibraryPath ? lib.makeLibraryPath [
    pkgs.libglvnd
    pkgs.libgbm
    pkgs.wayland
    pkgs.libdrm
    pkgs.libva
    pkgs.pciutils
    pkgs.libpulseaudio
    pkgs.pipewire
    pkgs.alsa-lib
    pkgs.vulkan-loader
    pkgs.ffmpeg-headless
  ],
  timeZone ? "UTC",
  locale ? "en-US",
}:
let
  firefox = if firefoxPolicies == { } then pkgs.firefox else
    pkgs.firefox.override { extraPolicies = firefoxPolicies; };
  brave = pkgs.writeShellScriptBin "brave" ''
    exec ${pkgs.brave}/bin/brave --ozone-platform=wayland "$@"
  '';
  # Only run at container startup, after the previous container was removed.
  # Chromium's hostname/PID and /tmp socket links cannot survive that boundary.
  chrome = pkgs.writeShellScriptBin "chrome" ''
    exec ${pkgs.google-chrome}/bin/google-chrome-stable --ozone-platform=wayland "$@"
  '';
  resetChromiumLocks = pkgs.writeShellScript "gui-reset-chromium-locks" ''
    set -euo pipefail
    for relative in ${lib.escapeShellArgs (
      [
        ".config/BraveSoftware/Brave-Browser"
        ".config/google-chrome"
      ]
      ++ lib.mapAttrsToList (name: _: ".local/share/gcnt/browser-profiles/${name}") (
        lib.filterAttrs (_: profile: builtins.elem profile.browser [ "brave" "chrome" ]) browserProfiles
      )
    )}; do
      for name in SingletonLock SingletonCookie SingletonSocket; do
        lock="$HOME/$relative/$name"
        # Unlink only Chromium's symlinks (including dangling ones), not data.
        if [[ -L $lock ]]; then rm -f -- "$lock"; fi
      done
    done
  '';
  profileLaunchers = lib.mapAttrs (
    name: profile:
    let
      preferences = pkgs.writeText "gui-firefox-${name}-user.js" (
        lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            key: value: "user_pref(${builtins.toJSON key}, ${builtins.toJSON value});"
          ) (profile.firefoxSettings or { })
        )
        + "\n"
      );
      camoufoxConfig = pkgs.writeText "gui-camoufox-${name}-config.json" (
        builtins.toJSON {
          os = profile.os or "windows";
          timezone = timeZone;
          locale = if (profile.locale or null) != null then profile.locale else locale;
          blockWebrtc = profile.blockWebrtc or true;
          screen = {
            minWidth = profile.screen.minWidth or 1920;
            minHeight = profile.screen.minHeight or 1080;
            maxWidth = profile.screen.maxWidth or null;
            maxHeight = profile.screen.maxHeight or null;
          };
          geolocation = profile.geolocation or null;
          extraArgs = profile.extraArgs or [ ];
          firefoxSettings = profile.firefoxSettings or { };
        }
      );
    in
    pkgs.writeShellScriptBin "gcnt-profile-${name}" ''
      set -euo pipefail
      umask 077
      profile="$HOME/.local/share/gcnt/browser-profiles/${name}"
      mkdir -p "$profile"
      ${
        if profile.browser == "firefox" then
          ''
            # Writable, atomic copy; never let Firefox mutate a store file.
            temporary=$(mktemp "$profile/.user.js.XXXXXXXX")
            trap 'rm -f -- "$temporary"' EXIT
            cp ${preferences} "$temporary"
            mv -f -- "$temporary" "$profile/user.js"
            trap - EXIT
            exec ${firefox}/bin/firefox ${lib.escapeShellArgs (profile.extraArgs or [ ])} \
              --no-remote --profile "$profile" "$@"
          ''
        else if profile.browser == "camoufox" then
          assert lib.assertMsg (camoufoxPackages != null)
            "gui-container camoufox profiles require camoufoxPackages.";
          ''
            exec ${camoufoxPackages.python}/bin/python3 ${./camoufox-launch.py} \
              --config ${camoufoxConfig} \
              --profile "$profile" \
              --executable ${lib.escapeShellArg "${camoufoxPackages.browser}/bin/camoufox"} \
              --library-path ${lib.escapeShellArg camoufoxLibraryPath} \
              -- "$@"
          ''
        else
          ''
            exec ${if profile.browser == "chrome" then "${chrome}/bin/chrome" else "${brave}/bin/brave"} ${lib.escapeShellArgs (profile.extraArgs or [ ])} \
              --user-data-dir="$profile" "$@"
          ''
      }
    ''
  ) browserProfiles;
  geoCheckManifest = pkgs.writeText "gui-geo-check-manifest.json" (
    builtins.toJSON {
      inherit timeZone locale;
      profiles = lib.mapAttrs (
        _: profile: {
          inherit (profile) browser;
          locale = if (profile.locale or null) != null then profile.locale else locale;
          localeOverride = profile.locale or null;
          geolocation = profile.geolocation or null;
          os = if profile.browser == "camoufox" then profile.os or "windows" else null;
        }
      ) browserProfiles;
    }
  );
  geoCheck = pkgs.writeShellScriptBin "gcnt-geo-check" ''
    exec ${pkgs.python3}/bin/python3 ${./geo-check.py} \
      --manifest ${geoCheckManifest} \
      "$@"
  '';
in
{
  inherit firefox brave chrome geoCheck profileLaunchers resetChromiumLocks;
  packages = [ (lib.hiPrio brave) chrome geoCheck ] ++ builtins.attrValues profileLaunchers;
}
