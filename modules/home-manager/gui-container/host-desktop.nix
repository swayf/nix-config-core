# Desktop Exec strings contain only store paths and validated profile names;
# user extraArgs are interpreted exclusively by the in-container wrappers.
{
  gcnt,
  browserProfiles,
  camoufoxPackages ? null,
  commandName ? "gcnt",
  egressLabel ? "US",
  lib,
  pkgs,
}:
let
  # The default instance keeps its existing desktop IDs and labels.
  idPrefix = if commandName == "gcnt" then "gui-container" else commandName;
  label = lib.toUpper commandName;
  firefoxIcon = "${pkgs.firefox}/share/icons/hicolor/128x128/apps/firefox.png";
  camoufoxIcon =
    if camoufoxPackages != null && (camoufoxPackages.icon or null) != null then
      camoufoxPackages.icon
    else if camoufoxPackages != null && (camoufoxPackages.browser.displayVersion or null) != null then
      "${camoufoxPackages.browser}/lib/camoufox-bin-${camoufoxPackages.browser.displayVersion}/browser/chrome/icons/default/default128.png"
    else
      firefoxIcon;
  icons = {
    firefox = firefoxIcon;
    brave = "${pkgs.brave}/share/icons/hicolor/128x128/apps/brave-browser.png";
    chrome = "${pkgs.google-chrome}/share/icons/hicolor/128x128/apps/google-chrome.png";
    camoufox = camoufoxIcon;
  };
  entry = name: command: icon: {
    inherit name icon;
    exec = "${gcnt}/bin/${commandName} ${command}";
    comment = "Container application with ${egressLabel}-only egress";
    terminal = false;
    categories = [ "Network" ];
    startupNotify = false;
  };
in
{
  ${idPrefix} =
    entry "${label} · Terminal (${egressLabel} tunnel)" "exec foot"
      "${pkgs.foot}/share/icons/hicolor/48x48/apps/foot.png";
  "${idPrefix}-firefox" = entry "${label} · Firefox (${egressLabel} tunnel)" "firefox" icons.firefox;
  "${idPrefix}-brave" = entry "${label} · Brave (${egressLabel} tunnel)" "brave" icons.brave;
  "${idPrefix}-chrome" = entry "${label} · Google Chrome (${egressLabel} tunnel)" "chrome" icons.chrome;
  "${idPrefix}-files" =
    (entry "${label} · Files (Thunar)" "exec thunar /shared"
      "${pkgs.thunar}/share/icons/hicolor/128x128/apps/org.xfce.thunar.png"
    )
    // {
      categories = [
        "System"
        "FileManager"
      ];
    };
}
// lib.mapAttrs' (
  name: profile:
  lib.nameValuePair "${idPrefix}-profile-${name}" (
    entry "${label} · ${profile.label}" "exec gcnt-profile-${name}" (
      if profile.icon == null then icons.${profile.browser} else profile.icon
    )
  )
) browserProfiles
