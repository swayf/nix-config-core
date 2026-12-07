{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.gui-container;
  # Lazy: an explicit loopback port needs no Mihomo module in this evaluation.
  proxy =
    if cfg.proxy.port == null then
      { inherit (config.services.mihomo.us) port httpProxy; }
    else
      {
        inherit (cfg.proxy) port;
        httpProxy = "http://127.0.0.1:${toString cfg.proxy.port}";
      };
  image = import ./gui-container/image.nix {
    inherit pkgs lib;
    inherit (cfg) packages browserProfiles browserPolicies camoufoxPackages timeZone locale;
    imageName = "localhost/${cfg.containerName}";
    gpu = cfg.graphics.autoDetect || cfg.graphics.renderDevice != null;
  };
  gateway = import ./container-gateway.nix {
    inherit pkgs lib;
    inherit (proxy) port;
    # Deliberately no directPort, even when host DIRECT is enabled for agents.
    name = "localhost/${cfg.containerName}-gateway";
    # pasta mirrors host interfaces: do not collide with a host VPN's tun0.
    tunDevice = "gui-tun";
  };
  launcher = pkgs.writeShellApplication {
    name = "gui-container";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.util-linux
      pkgs.curl
      pkgs.nix
    ];
    text = ''
      export GUI_COMMAND=${lib.escapeShellArg cfg.commandName}
      export GUI_CONTAINER=${lib.escapeShellArg cfg.containerName}
      export GUI_EGRESS_LABEL=${lib.escapeShellArg cfg.proxy.label}
      export GUI_FLAKE_OUTPUT=${lib.escapeShellArg cfg.flakeOutput}
      export GUI_PODMAN=${lib.escapeShellArg cfg.podmanExecutable}
      export GUI_STATE=${lib.escapeShellArg cfg.stateDirectory}
      export GUI_SHARED=${lib.escapeShellArg cfg.sharedDirectory}
      export GUI_TIME_ZONE=${lib.escapeShellArg cfg.timeZone}
      export GUI_LOCALE=${lib.escapeShellArg cfg.locale}
      export GUI_BROWSER_PROFILES=${lib.escapeShellArg (lib.concatStringsSep " " (builtins.attrNames cfg.browserProfiles))}
      export GUI_BROWSER_PROFILE_LIST=${lib.escapeShellArg (
        lib.concatStringsSep "\n" (lib.mapAttrsToList (name: profile: "${profile.browser} ${name}") cfg.browserProfiles)
      )}
      export GUI_IMAGE=${image}
      export GUI_IMAGE_REF=${image.imageName}:${image.imageTag}
      export GUI_GATEWAY_IMAGE=${gateway}
      export GUI_GATEWAY_REF=${gateway.imageName}:${gateway.imageTag}
      export GUI_PROXY=${lib.escapeShellArg proxy.httpProxy}
      export GUI_GPU=${
        lib.escapeShellArg (if cfg.graphics.renderDevice == null then "" else cfg.graphics.renderDevice)
      }
      export GUI_GPU_AUTO=${if cfg.graphics.autoDetect then "1" else "0"}
      export GUI_AUDIO=${if cfg.audio.enable then "1" else "0"}
      export GUI_CAMERA_DEVICES=${lib.escapeShellArg (lib.concatStringsSep " " cfg.camera.devices)}
      export GUI_WAYLAND_SOCKET=${
        lib.escapeShellArg (if cfg.waylandSocket == null then "" else cfg.waylandSocket)
      }
      export GUI_SPEC=${
        builtins.hashString "sha256" (
          builtins.toJSON {
            inherit (cfg)
              stateDirectory
              sharedDirectory
              graphics
              audio
              camera
              waylandSocket
              ;
            launcher = builtins.readFile ./gui-container/launcher.sh;
          }
        )
      }
      ${builtins.readFile ./gui-container/launcher.sh}
    '';
  };
  gcnt = pkgs.writeShellApplication {
    name = cfg.commandName;
    text = ''
      exec ${launcher}/bin/gui-container "$@"
    '';
  };
  directoryOption =
    default: description:
    lib.mkOption {
      type = lib.types.str;
      inherit default description;
    };
in
{
  imports = [
    (lib.mkRemovedOptionModule [ "programs" "gui-container" "width" ] ''
      Applications now use host Wayland/WSLg windows. Remove width and resize each window on the host.
    '')
    (lib.mkRemovedOptionModule [ "programs" "gui-container" "height" ] ''
      Applications now use host Wayland/WSLg windows. Remove height and resize each window on the host.
    '')
    (lib.mkRemovedOptionModule [ "programs" "gui-container" "browser" "autostart" ] ''
      Browsers no longer start automatically. Remove this option and use
      gcnt firefox, gcnt brave, gcnt chrome or the container shell to launch them.
    '')
  ];
  options.programs.gui-container = {
    enable = lib.mkEnableOption "container applications on host Wayland/WSLg with fail-closed Mihomo US egress";
    commandName = lib.mkOption {
      type = lib.types.strMatching "[a-z][a-z0-9-]*";
      default = "gcnt";
      description = "Host command and desktop launcher namespace. Use a distinct name for each independently evaluated instance.";
    };
    containerName = lib.mkOption {
      type = lib.types.strMatching "[a-z][a-z0-9-]*";
      default = "hm-gui";
      description = "Podman container and localhost image name; the gateway uses NAME-gateway. Instances must not share it.";
    };
    package = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = gcnt;
      description = "Host command, for explicit composition of independently evaluated instances.";
    };
    proxy = {
      port = lib.mkOption {
        type = lib.types.nullOr lib.types.port;
        default = null;
        description = "Existing loopback Mihomo mixed listener with UDP for all container traffic. Null selects services.mihomo.us.";
      };
      label = lib.mkOption {
        type = lib.types.strMatching "[A-Za-z0-9_-]+";
        default = "US";
        description = "Diagnostic egress label in help, check output and desktop launchers. Does not select routing.";
      };
    };
    timeZone = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+)*";
      default = "UTC";
      example = "America/Chicago";
      description = "IANA time zone for container applications, independent of the host. Uses tzdata for daylight-saving transitions and is printed on stderr before startup.";
    };
    locale = lib.mkOption {
      type = lib.types.strMatching "[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*";
      default = "en-US";
      example = "en-US";
      description = "Default BCP 47 locale tag for container profiles that support locale spoofing (e.g. Camoufox), unless overridden per profile.";
    };
    camoufoxPackages = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            browser = lib.mkOption {
              type = lib.types.package;
              description = "Camoufox browser package providing bin/camoufox (with bundled fonts, fontconfig and version metadata).";
            };
            python = lib.mkOption {
              type = lib.types.package;
              description = "Python package providing bin/python3 with the offline camoufox fingerprint generator installed.";
            };
            icon = lib.mkOption {
              type = lib.types.nullOr lib.types.str;
              default = null;
              description = "Optional default icon path for Camoufox desktop/Windows launchers; null resolves from the browser package with fallback to Firefox.";
            };
          };
        }
      );
      default = null;
      description = ''
        Optional caller-supplied Camoufox packages (browser binary and offline Python
        fingerprint generator). Required when any browserProfiles entry uses
        browser = "camoufox". Kept external so nix-config-core stays free of
        camoufox-nix flake inputs.
      '';
    };
    flakeOutput = lib.mkOption {
      type = lib.types.str;
      default = "gcnt";
      description = "Flake package output suggested after update (gcnt-wsl for WSL).";
    };
    podmanExecutable = lib.mkOption {
      type = lib.types.str;
      default =
        if config.platform.isNixOS then "/run/current-system/sw/bin/podman" else "/usr/bin/podman";
      description = "Host rootless Podman with crun, pasta and subordinate UID/GID mappings.";
    };
    waylandSocket = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/.+");
      default = null;
      example = "/mnt/wslg/runtime-dir/wayland-0";
      description = ''
        Explicit absolute host Wayland socket. Null resolves WAYLAND_DISPLAY
        against XDG_RUNTIME_DIR as before. WSLg can use a separate socket path
        without replacing the systemd/Podman runtime directory. Only this socket
        is mounted, not its parent directory. GCNT_WAYLAND_SOCKET overrides the
        declaration at runtime; an empty value selects WAYLAND_DISPLAY instead
        (for waypipe). Changing socket recreates the GUI container and closes
        its existing windows, but preserves its private HOME.
      '';
    };
    stateDirectory = directoryOption "${config.xdg.dataHome}/gui-container" "Private persistent home/profile directory; not the host home.";
    sharedDirectory = directoryOption "${config.home.homeDirectory}/share-GUI" "Dedicated host directory exposed read-write at /shared.";
    packages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [ ];
      example = lib.literalExpression "[ pkgs.gimp pkgs.gedit ]";
      description = "Extra programs in the immutable image, in addition to Firefox, Brave, Google Chrome, Thunar and foot. Rebuild Home Manager to update; no host Nix store or daemon is shared.";
    };
    browserPolicies = lib.mkOption {
      default = { };
      description = ''
        Container-only enterprise policies for all default and named browser profiles.
        Firefox policies are embedded in its wrapper; Brave and Chrome policies are
        installed in their managed Linux policy directories. These settings do not
        affect host browsers. Mandatory policies may prevent per-profile overrides.
      '';
      type = lib.types.submodule {
        options = lib.genAttrs [ "firefox" "brave" "chrome" ] (browser: lib.mkOption {
          type = lib.types.attrsOf (pkgs.formats.json { }).type;
          default = { };
          description = "Enterprise policies for container ${browser}, as a JSON object.";
        });
      };
    };
    browserProfiles = lib.mkOption {
      default = { };
      description = ''
        Container-only browser profiles and host desktop launchers. Attribute names
        identify persistent directories, gcnt NAME shortcuts and gcnt-profile-NAME
        commands; do not rename them to change a launcher label. Built-in CLI commands
        take precedence over profile names; colliding profiles remain accessible via
        gcnt exec gcnt-profile-NAME. Default Firefox/Brave/Chrome launchers and their
        existing default profiles remain available.
      '';
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, name, ... }: {
            options = {
              browser = lib.mkOption {
                type = lib.types.enum [
                  "firefox"
                  "brave"
                  "chrome"
                  "camoufox"
                ];
                description = "Browser to launch inside the container.";
              };
              label = lib.mkOption {
                type = lib.types.str;
                default = name;
                description = "Host desktop launcher label (UTF-8 supported).";
              };
              order = lib.mkOption {
                type = lib.types.int;
                default = 100;
                description = "Legacy panel order, retained for compatibility. Host application menus choose their own order.";
              };
              icon = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Host icon theme name or host-visible image path (prefer a Nix store path) for the desktop launcher.";
              };
              color = lib.mkOption {
                type = lib.types.strMatching "#[0-9a-fA-F]{6}";
                default =
                  if config.browser == "firefox" || config.browser == "camoufox" then
                    "#ff9e64"
                  else
                    "#7dcfff";
                description = "Legacy panel accent color, retained for compatibility; unused by host desktop launchers.";
              };
              extraArgs = lib.mkOption {
                type = lib.types.listOf lib.types.str;
                default = [ ];
                description = "Additional browser arguments, e.g. URLs or Chromium feature flags.";
              };
              firefoxSettings = lib.mkOption {
                type = lib.types.attrsOf (
                  lib.types.oneOf [
                    lib.types.bool
                    lib.types.int
                    lib.types.str
                  ]
                );
                default = { };
                description = "Firefox preferences written to user.js (Firefox) or passed via CAMOU_PREFS_* (Camoufox, excluding fingerprint-conflicting prefs). Not supported for Brave or Chrome.";
              };
              os = lib.mkOption {
                type = lib.types.enum [
                  "windows"
                  "macos"
                  "linux"
                ];
                default = "windows";
                description = "Target OS for Camoufox fingerprint generation (defaults to \"windows\"). Only supported when browser = \"camoufox\".";
              };
              blockWebrtc = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Block WebRTC in Camoufox (defaults to true). Only supported when browser = \"camoufox\".";
              };
              screen = {
                minWidth = lib.mkOption {
                  type = lib.types.ints.positive;
                  default = 1920;
                  description = "Minimum screen width for Camoufox fingerprint generation (defaults to 1920).";
                };
                minHeight = lib.mkOption {
                  type = lib.types.ints.positive;
                  default = 1080;
                  description = "Minimum screen height for Camoufox fingerprint generation (defaults to 1080).";
                };
                maxWidth = lib.mkOption {
                  type = lib.types.nullOr lib.types.ints.positive;
                  default = null;
                  description = "Optional maximum screen width for Camoufox fingerprint generation.";
                };
                maxHeight = lib.mkOption {
                  type = lib.types.nullOr lib.types.ints.positive;
                  default = null;
                  description = "Optional maximum screen height for Camoufox fingerprint generation.";
                };
              };
              locale = lib.mkOption {
                type = lib.types.nullOr (lib.types.strMatching "[A-Za-z]{2,3}(-[A-Za-z0-9]{2,8})*");
                default = null;
                example = "en-US";
                description = "Optional BCP 47 locale tag override for this Camoufox profile; null inherits programs.gui-container.locale.";
              };
              geolocation = lib.mkOption {
                type = lib.types.nullOr (
                  lib.types.submodule {
                    options = {
                      latitude = lib.mkOption {
                        type = lib.types.number;
                        description = "Latitude in decimal degrees [-90, 90].";
                      };
                      longitude = lib.mkOption {
                        type = lib.types.number;
                        description = "Longitude in decimal degrees [-180, 180].";
                      };
                      accuracy = lib.mkOption {
                        type = lib.types.nullOr lib.types.number;
                        default = null;
                        description = "Optional positive geolocation accuracy in meters.";
                      };
                    };
                  }
                );
                default = null;
                description = "Optional explicit geolocation spoof for Camoufox; null leaves geolocation unset without network lookups.";
              };
            };
          }
        )
      );
    };
    graphics.autoDetect = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Automatically expose the first accessible Intel/AMD Mesa render node when renderDevice is null; fall back to software rendering if none is available. No proprietary NVIDIA or WSL /dev/dxg support.";
    };
    graphics.renderDevice = lib.mkOption {
      type = lib.types.nullOr (lib.types.strMatching "/dev/dri/renderD[0-9]+");
      default = null;
      description = "Explicit Intel/AMD Mesa render node, overriding automatic detection. Null with autoDetect disabled uses software rendering; no proprietary NVIDIA support.";
    };
    audio.enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Expose host PulseAudio/PipeWire-Pulse. Permits both playback and microphone capture.";
    };
    camera.devices = lib.mkOption {
      type = lib.types.listOf (lib.types.strMatching "/dev/video[0-9]+");
      default = [ ];
      apply = lib.unique;
      example = [ "/dev/video0" ];
      description = "Explicit host V4L2 capture nodes accessible to all GUI container processes. Each node must be readable and writable at startup.";
    };
    image = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = image;
    };
    gatewayImage = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = gateway;
    };
  };
  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.all (name: builtins.match "[a-zA-Z0-9][a-zA-Z0-9_-]*" name != null) (
          builtins.attrNames cfg.browserProfiles
        );
        message = "gui-container browserProfiles names must contain only letters, digits, underscores and hyphens, starting with a letter or digit.";
      }
      {
        assertion = lib.all (
          profile: builtins.elem profile.browser [ "firefox" "camoufox" ] || profile.firefoxSettings == { }
        ) (builtins.attrValues cfg.browserProfiles);
        message = "gui-container browserProfiles.firefoxSettings is only supported for Firefox and Camoufox.";
      }
      {
        assertion =
          !(lib.any (profile: profile.browser == "camoufox") (builtins.attrValues cfg.browserProfiles))
          || cfg.camoufoxPackages != null;
        message = "gui-container browserProfiles with browser = \"camoufox\" require programs.gui-container.camoufoxPackages.";
      }
      {
        assertion =
          let
            conflictingCamoufoxPref =
              key:
              builtins.elem key [
                "media.peerconnection.enabled"
                "intl.locale.requested"
                "permissions.default.geo"
                "gfx.bundled-fonts.activate"
                "webgl.disabled"
              ]
              || key == "privacy.resistFingerprinting"
              || lib.hasPrefix "privacy.resistFingerprinting." key
              || key == "privacy.fingerprintingProtection"
              || lib.hasPrefix "privacy.fingerprintingProtection." key;
          in
          lib.all (
            profile:
            profile.browser != "camoufox"
            || !(lib.any conflictingCamoufoxPref (builtins.attrNames profile.firefoxSettings))
          ) (builtins.attrValues cfg.browserProfiles);
        message = "gui-container Camoufox browserProfiles.firefoxSettings must not set fingerprint-conflicting preferences (privacy.resistFingerprinting*, privacy.fingerprintingProtection*, media.peerconnection.enabled, intl.locale.requested, permissions.default.geo, gfx.bundled-fonts.activate, webgl.disabled).";
      }
      {
        assertion = lib.all (
          profile:
          profile.browser == "camoufox"
          || (
            profile.os == "windows"
            && profile.blockWebrtc
            && profile.screen.minWidth == 1920
            && profile.screen.minHeight == 1080
            && profile.screen.maxWidth == null
            && profile.screen.maxHeight == null
            && profile.locale == null
            && profile.geolocation == null
          )
        ) (builtins.attrValues cfg.browserProfiles);
        message = "gui-container browserProfiles Camoufox options (os, blockWebrtc, screen, locale, geolocation) are only supported when browser = \"camoufox\".";
      }
      {
        assertion = lib.all (
          profile:
          (profile.screen.maxWidth == null || profile.screen.maxWidth >= profile.screen.minWidth)
          && (profile.screen.maxHeight == null || profile.screen.maxHeight >= profile.screen.minHeight)
          && (
            profile.geolocation == null
            || (
              profile.geolocation.latitude >= -90
              && profile.geolocation.latitude <= 90
              && profile.geolocation.longitude >= -180
              && profile.geolocation.longitude <= 180
              && (profile.geolocation.accuracy == null || profile.geolocation.accuracy > 0)
            )
          )
        ) (builtins.attrValues cfg.browserProfiles);
        message = "gui-container browserProfiles screen bounds (max >= min) or geolocation coordinates/accuracy are out of range.";
      }
      {
        assertion =
          cfg.proxy.port != null
          || (config.services.mihomo.us.enable && config.services.mihomo.us.listen == "127.0.0.1");
        message = "gui-container requires the Mihomo US listener on 127.0.0.1.";
      }
      {
        assertion =
          lib.all
            (
              path:
              lib.hasPrefix "/" path
              && path != "/"
              && path != config.home.homeDirectory
              && !(lib.hasInfix "," path)
              && !(lib.hasInfix "\n" path)
            )
            [
              cfg.stateDirectory
              cfg.sharedDirectory
            ]
          && cfg.stateDirectory != cfg.sharedDirectory;
        message = "gui-container needs distinct dedicated absolute state/shared directories, not HOME, without commas or newlines.";
      }
    ];
    home.packages = [
      launcher
      gcnt
    ];
    xdg.desktopEntries = import ./gui-container/host-desktop.nix {
      inherit gcnt lib pkgs;
      inherit (cfg) browserProfiles camoufoxPackages commandName;
      egressLabel = cfg.proxy.label;
    };
  };
}
