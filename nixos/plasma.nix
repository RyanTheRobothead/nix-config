# The system side of aegis's KDE Plasma desktop. Its settings are in
# home-manager/kde.nix.
{ lib, ... }:
{
  services.displayManager.plasma-login-manager.enable = true;
  services.desktopManager.plasma6.enable = true;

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
