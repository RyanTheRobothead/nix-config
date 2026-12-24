# The look shared by aegis's desktop (home-manager/kde.nix) and its login
# screen (nixos/plasma.nix), which runs as a user of its own.
{ pkgs }:
{
  lookAndFeel = "org.kde.breezedark.desktop";
  accentColor = "255,131,0";
  cursorTheme = "Bibata-Modern-Amber";
  cursorPackage = pkgs.bibata-cursors;
  wallpaper = "${pkgs.kdePackages.plasma-workspace-wallpapers}/share/wallpapers/Mountain/contents/images_dark/5120x2880.png";
}
