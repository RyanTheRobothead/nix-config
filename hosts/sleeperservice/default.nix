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
    ../../modules/nixos/vulnscan-nix.nix
  ];

  networking.hostName = "sleeperservice";

  # comin will evaluate the flake here (about 1.5 GB for Aegis's config)
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 2048;
    }
  ];

  # Scan this host's closure daily (vulnscan-nix.nix). After the 03:40
  # upgrade and its 03:30-05:00 reboot window, so a reboot can't cut a run
  # short; nothing else here keeps Grype's database current. The token is
  # declared with ntfy's others (modules/infra/ntfy.nix).
  local.vulnscan = {
    ntfyTokenSecret = "ntfy_token_sleeperservice";
    nix = {
      startAt = "*-*-* 05:30:00";
      updateGrypeDb = true;
      summary = true;
    };
  };
  # Aegis's run peaked at 1 GB; past this the scan is throttled, not nginx
  # or ntfy
  systemd.services.vulnscan-nix.serviceConfig.MemoryHigh = "1.5G";

  sops.secrets.tailscale_authkey.sopsFile = ../../secrets/sleeperservice/host.yaml;
  sops.secrets.luckierdodge_password_hash = {
    sopsFile = ../../secrets/sleeperservice/host.yaml;
    neededForUsers = true;
  };

  # https://nixos.wiki/wiki/FAQ/When_do_I_update_stateVersion
  system.stateVersion = "26.05";
}
