# KDE Plasma 6 for aegis, configured only from here.
#
# Stock Plasma plus the few choices below. Settings changed in System Settings
# do not last: everything KDE keeps in the files plasma-manager manages goes
# back to stock (or to the value here) when the configuration is applied,
# which includes every boot, and the desktop layout (panels, widgets,
# wallpaper) is rebuilt at every login. Settings declared here are locked in
# the GUI.
#
# To add a setting: try it in System Settings, run `plasma-drift` to see which
# key it changed, and declare that here, with a programs.plasma option if
# there is one (https://nix-community.github.io/plasma-manager/options.xhtml)
# and programs.plasma.configFile if not. Don't paste in rc2nix output: it
# mixes window sizes, UUIDs and other state in with the settings.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.plasma;
  theme = import ../nixos/plasma-theme.nix { inherit pkgs; };
  configHome = config.xdg.configHome;
  baseline = "${config.xdg.stateHome}/plasma-drift";
  # plasmashellrc is part of the desktop layout, which plasma-drift doesn't cover
  managedFiles = lib.remove "plasmashellrc" (
    lib.unique (lib.subtractLists cfg.resetFilesExclude cfg.resetFiles ++ lib.attrNames cfg.configFile)
  );

  # Keys to leave as they are when the configuration is applied. Not
  # ColorSchemeHash: without it Plasma generates the colours again at the next
  # login, which clears an accent colour picked in the GUI.
  keep =
    keys:
    lib.genAttrs keys (_: {
      persistent = true;
    });
  themeColours =
    lib.genAttrs
      (map (group: "Colors:${group}") [
        "Button"
        "Complementary"
        "Header"
        "Header/Inactive"
        "Selection"
        "Tooltip"
        "View"
        "Window"
      ])
      (
        _:
        keep [
          "BackgroundAlternate"
          "BackgroundNormal"
          "DecorationFocus"
          "DecorationHover"
          "ForegroundActive"
          "ForegroundInactive"
          "ForegroundLink"
          "ForegroundNegative"
          "ForegroundNeutral"
          "ForegroundNormal"
          "ForegroundPositive"
          "ForegroundVisited"
        ]
      )
    //
      lib.genAttrs
        [
          "ColorEffects:Disabled"
          "ColorEffects:Inactive"
        ]
        (
          _:
          keep [
            "ChangeSelectionColor"
            "Color"
            "ColorAmount"
            "ColorEffect"
            "ContrastAmount"
            "ContrastEffect"
            "Enable"
            "IntensityAmount"
            "IntensityEffect"
          ]
        )
    // {
      KDE = keep [
        "contrast"
        "frameContrast"
      ];
      WM = keep [
        "activeBackground"
        "activeBlend"
        "activeForeground"
        "inactiveBackground"
        "inactiveBlend"
        "inactiveForeground"
      ];
    };

  plasma-drift = pkgs.writeShellApplication {
    name = "plasma-drift";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.diffutils
      pkgs.gawk
      pkgs.gnugrep
    ];
    text = ''
      # Print each key as [group] key=value, sorted, so reordering isn't a
      # change. Leaves out what KDE writes by itself: shortcuts still at their
      # default (key=current,default,description), the colours of the active scheme,
      # window state and bookkeeping.
      flatten() {
        [ -f "$1" ] || return 0
        awk -v shortcuts="$([[ $1 == */kglobalshortcutsrc ]] && echo 1)" '
          /^\[/ { group = $0; next }
          !NF || /^(_k_friendly_name|dbVersion|ColorSchemeHash|Version|ViewPropsTimestamp|contrast|frameContrast)=/ { next }
          group ~ /^\[(Colors:|ColorEffects:|WM\]|Module-device_automounter|Tiling\]|Session: |KFileDialog Settings\]|MainWindow\])/ { next }
          group == "[Xwayland]" && /^Scale=/ { next }
          group == "[Desktops]" && /^(Id_[0-9]+=|Number=1$|Rows=1$)/ { next }
          /^(LANG=en_US.UTF-8|(next|previous) activity=Meta\+(Shift\+)?A,none,.*)$/ { next }
          group ~ /InverseAction\]$/ { next }
          shortcuts {
            split(substr($0, index($0, "=") + 1), v, ",")
            if (v[1] == v[2]) next
          }
          { print group " " $0 }
        ' "$1" | sort
      }
      drifted=0
      for f in ${lib.escapeShellArgs managedFiles}; do
        changes=$(diff <(flatten "${baseline}/$f") <(flatten "${configHome}/$f") | grep '^[<>]' || true)
        if [ -n "$changes" ]; then
          drifted=1
          printf '%s\n%s\n\n' "$f" "$changes"
        fi
      done
      if [ "$drifted" = 0 ]; then
        echo "No drift: KDE's config files are as Nix wrote them."
      else
        echo "< as Nix wrote it   > now. Undeclared changes are reset when the config is next applied."
      fi
    '';
  };

  # Monitors are matched by EDID model, not connector: the cables have moved
  # between ports before.
  plasma-monitors = pkgs.writeShellApplication {
    name = "plasma-monitors";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.jq
      pkgs.kdePackages.libkscreen
    ];
    text = ''
      connector() {
        for d in /sys/class/drm/card*-*; do
          if grep -qa "$1" "$d/edid" 2>/dev/null; then
            basename "$d" | cut -d- -f2-
            return
          fi
        done
      }
      main=$(connector "DELL S3221QS")
      side=$(connector "DELL P2425H")

      # kscreen-doctor exits 0 even when it couldn't apply something, so check
      failed=0
      expect() { # output, jq condition on it
        if ! kscreen-doctor -j | jq -e --arg name "$1" \
          ".outputs[] | select(.name == \$name) | $2" >/dev/null; then
          echo "$1: not as declared: $2" >&2
          failed=1
        fi
      }

      layout=()
      if [ -n "$main" ]; then
        layout+=(
          "output.$main.enable"
          "output.$main.mode.3840x2160@60"
          "output.$main.scale.1.45"
          "output.$main.position.0,0"
          "output.$main.priority.1"
        )
      fi
      if [ -n "$side" ]; then
        # 3840 / 1.45, rounded up
        x=0
        priority=1
        if [ -n "$main" ]; then
          x=2649
          priority=2
        fi
        layout+=(
          "output.$side.enable"
          "output.$side.position.$x,0"
          "output.$side.priority.$priority"
        )
      fi
      [ ''${#layout[@]} -gt 0 ] || exit 0
      kscreen-doctor "''${layout[@]}"
      # On its own, so that a refusal doesn't take the layout with it
      [ -z "$main" ] || kscreen-doctor "output.$main.hdr.enable" "output.$main.wcg.enable"

      sleep 1
      if [ -n "$main" ]; then
        expect "$main" '.enabled and .priority == 1 and .pos.x == 0 and (.scale - 1.45 | fabs) < 0.01'
        expect "$main" '.hdr and .wcg'
      fi
      if [ -n "$side" ]; then
        expect "$side" ".enabled and .priority == $priority and .pos.x == $x"
      fi
      exit "$failed"
    '';
  };

  plasma-reset-layout = pkgs.writeShellScript "plasma-reset-layout" ''
    ${pkgs.coreutils}/bin/rm -f \
      ${configHome}/plasma-org.kde.plasma.desktop-appletsrc \
      ${configHome}/plasmashellrc \
      ${config.xdg.dataHome}/plasma-manager/last_run_desktop_script_*
  '';
  # Both units below run once per login, so they don't use RemainAfterExit.
  # Home Manager then starts them again whenever it activates during a
  # session, which this skips.
  beforePlasmashell = "${pkgs.runtimeShell} -c '! ${pkgs.systemd}/bin/systemctl --user --quiet is-active plasma-plasmashell.service'";
in
{
  programs.plasma = {
    enable = true;
    # Nix is the only owner of KDE's config files: undeclared keys are removed
    overrideConfig = true;
    # and declared ones can't be changed in the GUI.
    immutableByDefault = true;
    # Holds the IDs of KDE's activities, which the desktop layout refers to:
    # state, not settings. Resetting it orphans the wallpapers.
    resetFilesExclude = [ "kactivitymanagerdrc" ];

    # Dark mode. Plasma applies the rest of the theme from this at login.
    configFile.kdeglobals = lib.mkMerge [
      {
        KDE.LookAndFeelPackage = theme.lookAndFeel;
        General.AccentColor = theme.accentColor;
      }
      # The colours it generates from the theme. Resetting them would turn
      # newly opened apps light until the next login.
      themeColours
    ];

    # Not workspace.cursor, which leaves the setting open to GUI changes
    configFile.kcminputrc.Mouse.cursorTheme = theme.cursorTheme;
    workspace.wallpaper = theme.wallpaper;
    kscreenlocker.appearance.wallpaper = theme.wallpaper;

    kscreenlocker.timeout = 15; # minutes; Plasma's default is 5

    # Night Light, 18:00 to 06:00 (Plasma's default hours). Its other mode,
    # sunset to sunrise, looks up the location online. Not
    # kwin.nightLight, which writes the settings of an older Plasma.
    configFile.kwinrc.NightColor.Active = true;
    configFile.knighttimerc.General.Source = "Times";
    # Added to plasma-manager's default list, which lacks it
    resetFiles = lib.mkOptionDefault [ "knighttimerc" ];

    # Leave secrets to gnome-keyring (nixos/plasma.nix): ksecretd, KWallet's
    # own store, stays off, and KWallet uses org.freedesktop.secrets instead.
    configFile.kwalletrc = {
      KSecretD.Enabled = false;
      "org.freedesktop.secrets".apiEnabled = false;
    };

    # aegis is also a server, and sleep is disabled in nixos/configuration.nix
    powerdevil.AC.autoSuspend.action = "nothing";
  };

  home.packages = [ plasma-drift ];

  # What plasma-manager wrote, for plasma-drift to compare with
  home.activation.plasmaDriftBaseline = lib.hm.dag.entryAfter [ "configure-plasma" ] ''
    run rm -rf "${baseline}"
    for f in ${lib.escapeShellArgs managedFiles}; do
      if [ -f "${configHome}/$f" ]; then
        run install -Dm600 "${configHome}/$f" "${baseline}/$f"
      fi
    done
  '';

  systemd.user.services = {
    # plasma-manager leaves the layout file alone. Without it plasmashell
    # builds the stock layout, and plasma-manager's login scripts then apply
    # any panels and wallpaper declared here. Runs once per login, before
    # plasmashell starts: removing the file under a running plasmashell leaves
    # it to write back only the parts it has changed.
    plasma-reset-layout = {
      Unit = {
        Description = "Reset the Plasma desktop layout to the declared one";
        Before = [ "plasma-plasmashell.service" ];
      };
      Service = {
        Type = "oneshot";
        ExecCondition = beforePlasmashell;
        ExecStart = "${plasma-reset-layout}";
      };
      Install.WantedBy = [ "plasma-core.target" ];
    };

    # KWin keeps monitor settings in its own state file, which plasma-manager
    # can't manage, so set them at each login.
    plasma-monitors = {
      Unit = {
        Description = "Apply the declared monitor layout";
        After = [ "plasma-kwin_wayland.service" ];
        Before = [ "plasma-plasmashell.service" ];
      };
      Service = {
        Type = "oneshot";
        ExecCondition = beforePlasmashell;
        ExecStart = "${plasma-monitors}/bin/plasma-monitors";
        TimeoutStartSec = 15;
      };
      Install.WantedBy = [ "plasma-core.target" ];
    };
  };
}
