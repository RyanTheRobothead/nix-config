# Hex: local voice dictation. Hold Meta+Space, speak, and the text is pasted
# into the focused app.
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
    # changing its ID below too.
    shortcut = "super+space";
    settings = {
      # Its default has Alt too. The tray icon's menu can still do it.
      paste_last_hotkey = null;
      # Annotate, a screen capture tool, which takes F9 from every app
      "capture.enabled" = false;
    };
  };

  # KDE keeps the shortcuts it has granted to apps in kglobalshortcutsrc,
  # which kde.nix resets. Without this it would ask about Hex's at every boot.
  # Hex puts the keys in the ID.
  programs.plasma.shortcuts."anomaly.hex"."dictation-LOGO-space" = "Meta+Space";
}
