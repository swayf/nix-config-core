# WSL-only, explicitly invoked Windows integration; no activation side effects.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.gui-container;
  commandName = cfg.commandName or "gcnt";
  gcnt = lib.findFirst (
    p: (p.name or "") == commandName
  ) (throw "windows-shortcuts requires gui-container") config.home.packages;
  camoufoxPackages = cfg.camoufoxPackages or null;
  # Default command name keeps the existing Windows shortcut IDs and labels.
  entries = import ./host-desktop.nix {
    inherit gcnt lib pkgs camoufoxPackages;
    inherit (cfg) browserProfiles;
  };
  camoufoxIcon =
    if camoufoxPackages != null && (camoufoxPackages.icon or null) != null then
      camoufoxPackages.icon
    else if camoufoxPackages != null && (camoufoxPackages.browser.displayVersion or null) != null then
      "${camoufoxPackages.browser}/lib/camoufox-bin-${camoufoxPackages.browser.displayVersion}/browser/chrome/icons/default/default128.png"
    else
      entries.gui-container-firefox.icon;
  # These Exec strings contain only fixed words and validated profile names.
  commands = lib.mapAttrs (
    _: entry: lib.splitString " " (lib.removePrefix "${gcnt}/bin/gcnt " entry.exec)
  ) entries;
  launch = pkgs.writeShellApplication {
    name = "gcnt-windows-launch";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [[ $# != 1 ]]; then
        echo 'Usage: gcnt-windows-launch APPLICATION_ID' >&2
        exit 2
      fi
      # wsl.exe --exec does not run PAM or a login shell. Podman needs the
      # systemd user runtime directory, not Windows' inherited environment.
      XDG_RUNTIME_DIR="/run/user/$(id -u)"
      export XDG_RUNTIME_DIR
      case "$1" in
      ${lib.concatStringsSep "\n" (
        lib.mapAttrsToList (id: args: ''
          ${id}) exec ${gcnt}/bin/${commandName} ${lib.escapeShellArgs args} ;;
        '') commands
      )}
        *) echo "Unknown GCNT application: $1" >&2; exit 2 ;;
      esac
    '';
  };
  assets =
    pkgs.runCommand "gcnt-windows-shortcut-assets"
      {
        nativeBuildInputs = [ pkgs.imagemagick ];
      }
      ''
        mkdir -p "$out"
        ${lib.concatStringsSep "\n" (
          lib.mapAttrsToList (
            id: entry:
            let
              profileName = lib.removePrefix "gui-container-profile-" id;
              profile = cfg.browserProfiles.${profileName} or null;
              # Host theme names/custom paths need not exist at build time. Windows
              # profile shortcuts use Nix store icon overrides when provided, or
              # fall back to the browser package's portable icon (and Firefox icon).
              icon =
                if profile == null then
                  entry.icon
                else if (profile.icon or null) != null && lib.hasPrefix builtins.storeDir profile.icon then
                  profile.icon
                else if profile.browser == "camoufox" then
                  camoufoxIcon
                else
                  entries.${
                    if profile.browser == "chrome" then "gui-container-chrome" else "gui-container-${profile.browser}"
                  }.icon;
              fallbackIcon = entries.gui-container-firefox.icon;
            in
            ''
              icon_src=${lib.escapeShellArg icon}
              if [[ ! -f $icon_src ]]; then icon_src=${lib.escapeShellArg fallbackIcon}; fi
              magick "$icon_src" -define icon:auto-resize=128,64,48,32,16 "$out/${id}.ico"
            ''
          ) entries
        )}
      '';
  manifest = pkgs.writeText "gcnt-windows-shortcuts.json" (
    builtins.toJSON {
      username = config.home.username;
      launcher = "${config.home.profileDirectory}/bin/gcnt-windows-launch";
      applications = lib.mapAttrsToList (id: entry: {
        inherit id;
        inherit (entry) name;
        icon = "${assets}/${id}.ico";
      }) entries;
    }
  );
  shortcuts = pkgs.writeShellApplication {
    name = "gcnt-windows-shortcuts";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec python3 ${./windows-shortcuts.py} ${manifest} "$@"
    '';
  };
in
{
  config = lib.mkIf cfg.enable {
    home.packages = [
      launch
      shortcuts
    ];
  };
}
