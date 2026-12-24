# The system side of aegis's KDE Plasma desktop. Its settings are in
# home-manager/kde.nix.
{ lib, pkgs, ... }:
let
  theme = import ./plasma-theme.nix { inherit pkgs; };
  ini = pkgs.formats.ini { };
in
{
  services.displayManager.plasma-login-manager.enable = true;
  services.desktopManager.plasma6.enable = true;

  environment.systemPackages = [
    pkgs.kdePackages.kcalc
    pkgs.kdePackages.filelight
    pkgs.kdePackages.kamoso
    # The package alone: programs.seahorse would also make it the SSH askpass
    pkgs.seahorse
    # System-wide, for the login screen
    theme.cursorPackage
  ];
  programs.partition-manager.enable = true;
  programs.kdeconnect.enable = true; # opens TCP and UDP 1714-1764
  programs.kde-pim.enable = false;

  # The login screen's theme: its user's own KDE settings. Copied, as Plasma
  # adds the generated colours to them, and replaced at every boot: C alone
  # leaves an existing file as it is, so r removes it first.
  systemd.tmpfiles.settings.plasma-login-theme =
    let
      file = name: settings: {
        "/var/lib/plasmalogin/.config/${name}" = {
          r = { };
          C = {
            user = "plasmalogin";
            group = "plasmalogin";
            mode = "0600";
            argument = toString (ini.generate name settings);
          };
        };
      };
    in
    {
      "/var/lib/plasmalogin/.config".d = {
        user = "plasmalogin";
        group = "plasmalogin";
        mode = "0700";
      };
    }
    // file "kdeglobals" {
      General.AccentColor = theme.accentColor;
      KDE.LookAndFeelPackage = theme.lookAndFeel;
    }
    // file "kcminputrc" { Mouse.cursorTheme = theme.cursorTheme; };
  # Not in the module's settings, which would escape the nested group's brackets
  environment.etc."plasmalogin.conf.d/50-wallpaper.conf".text = ''
    [Greeter][Wallpaper][org.kde.image][General]
    Image=file://${theme.wallpaper}
  '';

  # One keyring whatever the desktop: apps ask for org.freedesktop.secrets, and
  # gnome-keyring provides it without needing GNOME. It unlocks with the login
  # password. KWallet is told not to compete for it in home-manager/kde.nix,
  # and passes KDE apps' requests on to it.
  services.gnome.gnome-keyring.enable = true;
  security.pam.services.login.kwallet.enable = lib.mkForce false;
  security.pam.services.kde.kwallet.enable = lib.mkForce false;
  # Plasma's own kde-portals.conf, except that Flatpaks' secrets go there too
  xdg.portal.config.kde = {
    default = [ "kde" ];
    "org.freedesktop.impl.portal.Settings" = [
      "kde"
      "gtk"
    ];
    "org.freedesktop.impl.portal.Notification" = [ "plasmanotify" ];
    "org.freedesktop.impl.portal.Secret" = [ "gnome-keyring" ];
  };
}
