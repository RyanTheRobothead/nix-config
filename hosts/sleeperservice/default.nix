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
  # main: the 03:40 autoUpgrade pulls it nightly. A failed upgrade is the one
  # way it stops doing so, and nothing else would notice.
  systemd.services.nixos-upgrade.onFailure = [ "notify-failure@%n.service" ];

  sops.secrets.tailscale_authkey.sopsFile = ../../secrets/sleeperservice/host.yaml;
  sops.secrets.luckierdodge_password_hash = {
    sopsFile = ../../secrets/sleeperservice/host.yaml;
    neededForUsers = true;
  };

  # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
  system.stateVersion = "26.05";
}
