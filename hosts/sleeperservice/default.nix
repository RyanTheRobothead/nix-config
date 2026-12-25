# SleeperService: the Linode VPS replacing Cerberus. It installs with
# nixos-anywhere and comes up on the tailnet. It runs public ingress, ntfy,
# Gatus, Headscale (test devices only until the Phase 2 cutover), Smokeping
# and LibreSpeed.
{ ... }:
{
  imports = [
    ../../modules/profiles/linode.nix
    ../../modules/profiles/server.nix
    ../../modules/profiles/hardening.nix
    ../../modules/infra/ingress.nix
    ../../modules/infra/ntfy.nix
    ../../modules/infra/gatus.nix
    ../../modules/infra/headscale.nix
    ../../modules/infra/smokeping.nix
    ../../modules/infra/librespeed.nix
    ../../modules/infra/backup.nix
    ../../modules/infra/upgrade-health.nix
    ../../modules/nixos/agent-sudo.nix
  ];

  networking.hostName = "sleeperservice";

  # comin will evaluate the flake here (about 1.5 GB for Aegis's config)
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 2048;
    }
  ];

  # Aegis scans this host's packages as main builds them
  # (local.vulnscan.nix.flakeHosts in modules/nixos/vulnscan.nix), trusting that it runs
  # main: the 03:40 autoUpgrade pulls it nightly. Nothing else would notice
  # when it stops, so both ways alert:
  # - the upgrade fails (fetch, build or switch);
  # - it builds a new kernel outside the reboot window (a catch-up run at
  #   boot, say), installs it for the next boot and exits 0 without switching.
  #   The check then finds the running system isn't the newest generation.
  systemd.services.nixos-upgrade.onFailure = [ "notify-failure@%n.service" ];
  systemd.services.nixos-upgrade-check = {
    description = "Check the running system is the newest generation";
    onFailure = [ "notify-failure@%n.service" ];
    startAt = "*-*-* 05:10:00";
    serviceConfig.Type = "oneshot";
    script = ''
      running=$(readlink -f /run/current-system)
      newest=$(readlink -f /nix/var/nix/profiles/system)
      if [ "$running" != "$newest" ]; then
        echo "running $running, but the newest generation is $newest" >&2
        exit 1
      fi
    '';
  };

  # An upgrade that breaks one of these rolls itself back
  local.upgradeHealth = {
    # Both at home, so its internet going out during an upgrade looks like
    # being cut off: the next night puts that right. Cerberus drops pings.
    peers = [
      "aegis"
      "homeassistant"
    ];
    https = {
      ntfy = "https://ntfy.ryandlewis.dev/v1/health";
      headscale = "https://hs.ryandlewis.dev/health";
    };
    # Aegis's (dockerfiles aegis/gatus/config.yaml)
    gatus = {
      url = "http://aegis:8090";
      endpoints = [
        "sleeperservice_ssh"
        "sleeperservice_ntfy"
      ];
    };
  };

  # For agents on Aegis, over SSH
  local.agentSudo.commands = [
    "restic-backblaze snapshots"
    "systemctl start restic-backups-backblaze.service"
    # Merged main only: the unit takes no flake (Deploying, in CLAUDE.md)
    "systemctl start nixos-upgrade.service"
  ];

  sops.secrets.tailscale_authkey.sopsFile = ../../secrets/sleeperservice/host.yaml;
  sops.secrets.luckierdodge_password_hash = {
    sopsFile = ../../secrets/sleeperservice/host.yaml;
    neededForUsers = true;
  };

  # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
  system.stateVersion = "26.05";
}
