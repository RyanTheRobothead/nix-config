# Rolls a nixos-upgrade back when it breaks the way in. SSH here is open on
# the tailnet only, so an upgrade that loses Tailscale, sshd or that firewall
# rule leaves nothing but the Lish console.
#
# `upgrade-health` checks from inside (Tailscale, sshd, nginx) and asks
# Aegis's Gatus what it sees from outside, which catches firewall mistakes.
# `upgrade-guard` wraps the upgrade: it notes which checks pass, and if one of
# those still fails some minutes after the switch, goes back to the system
# that ran before and fails the unit, which alerts.
#
# Not covered:
# - An upgrade that goes through a reboot (new kernel or initrd).
# - `just deploy`, where someone is watching.
# - State a new version migrated: only the system goes back.
# - A login refused by a sshd that answers.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.local.upgradeHealth;

  health = pkgs.writeShellApplication {
    name = "upgrade-health";
    runtimeInputs = [
      config.services.tailscale.package
      pkgs.bash
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
    ];
    text = ''
      GATUS_URL=${lib.escapeShellArg cfg.gatus.url}
      OUTSIDE=(${lib.escapeShellArgs cfg.gatus.endpoints})
      declare -A HTTPS=(${
        lib.concatStrings (lib.mapAttrsToList (n: url: " [${n}]=${lib.escapeShellArg url}") cfg.https)
      } )
    ''
    + builtins.readFile ./upgrade-health.sh;
  };

  guard = pkgs.writeShellApplication {
    name = "upgrade-guard";
    runtimeInputs = [
      health
      config.nix.package
      pkgs.coreutils
      pkgs.gawk
    ];
    text = ''
      STATE=/run/upgrade-guard
      TIMEOUT=${toString cfg.timeout}
      INTERVAL=${toString cfg.interval}
    ''
    + builtins.readFile ./upgrade-guard.sh;
  };
in
{
  options.local.upgradeHealth = {
    https = lib.mkOption {
      type = lib.types.attrsOf (lib.types.strMatching "https://.+/.*");
      default = { };
      description = "Pages this host's nginx must serve, by name.";
    };
    gatus = {
      url = lib.mkOption {
        type = lib.types.str;
        description = "A Gatus elsewhere that watches this host.";
      };
      endpoints = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Keys (group_name) of its checks of this host.";
      };
    };
    timeout = lib.mkOption {
      type = lib.types.ints.positive;
      default = 300;
      description = "Seconds an upgraded system gets to become healthy.";
    };
    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 10;
      description = "Seconds between tries.";
    };
  };

  config = {
    environment.systemPackages = [ health ];

    # Ahead of the module's own script, in the same shell. The trap also runs
    # when the upgrade fails, since a switch that fails to start one unit has
    # still switched; and it is this generation's guard, not the new one's.
    systemd.services.nixos-upgrade.script = lib.mkBefore ''
      ${lib.getExe guard} begin
      trap 'code=$?; trap - EXIT; ${lib.getExe guard} finish "$code"' EXIT
    '';
  };
}
