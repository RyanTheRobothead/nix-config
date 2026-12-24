# Hex: local voice dictation. Hold Meta+Space, speak, and the text is pasted
# into the focused app. In a terminal, hold Meta+Shift+Space instead.
{ inputs, ... }:
{
  imports = [ inputs.hex.homeManagerModules.hex ];

  programs.hex = {
    enable = true;
    autostart = true;
    # Downloaded once, into ~/.local/share/hex, by the hex-model user service
    model = "parakeet_unified_en";
    installModel = true;
    # Not Hex's default, Ctrl+Alt+Space: letting go of Alt moves the focus to
    # the menu bar in Electron apps, and the text is lost. Changing it means
    # changing its ID below too, as for the terminal one.
    shortcut = "super+space";
    settings = {
      # Pastes with Ctrl+Shift+V, for terminals: Hex can't tell which app is
      # focused under KDE. An experimental feature of Hex's.
      "labs.terminal_paste_shortcut" = true;
      terminal_paste_hotkey = "super+shift+space";
      # Its default has Alt too. The tray icon's menu can still do it.
      paste_last_hotkey = null;
      # Annotate, a screen capture tool, which takes F9 from every app
      "capture.enabled" = false;
      # Open the microphone only while dictating, not for the whole session
      release_microphone_while_idle = true;
    };
  };

  # The portal holds Hex's shortcuts, and a nightly upgrade can stop and start
  # it. Hex would keep running without them, so stop (PartOf) and start
  # (WantedBy) it too.
  systemd.user.services.hex = {
    Unit = {
      PartOf = [ "xdg-desktop-portal.service" ];
      After = [ "xdg-desktop-portal.service" ];
    };
    Install.WantedBy = [ "xdg-desktop-portal.service" ];
  };

  # KDE keeps the shortcuts it has granted to apps in kglobalshortcutsrc,
  # which kde.nix resets. Without this it would ask about Hex's at every boot.
  # Hex puts the keys in the ID.
  programs.plasma.shortcuts."anomaly.hex" = {
    "dictation-LOGO-space" = "Meta+Space";
    "terminal-paste-SHIFT-LOGO-space" = "Meta+Shift+Space";
  };
}
