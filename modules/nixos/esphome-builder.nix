# Headless ESPHome build server.
#
# Lends this machine's CPU to ESPHome compiles sent from elsewhere on the LAN,
# chiefly the Tessera add-on in Home Assistant, whose host is too slow (and
# short on memory) to build screen firmware itself. It is ESPHome Device
# Builder's `--remote-build-only` mode: no dashboard, just the peer link on
# TCP 6055 (a Noise-encrypted WebSocket) plus an mDNS advertisement.
#
# Pairing (once per identity; re-pair if dataDir is wiped):
#   1. `journalctl -u docker-esphome-builder -f` (or `sudo docker logs
#      esphome-builder`) shows a 7-emoji fingerprint and a one-time pairing
#      key. The key is new on every start, and an unpaired server exits after
#      15 minutes and is restarted with a fresh one.
#   2. In Tessera: Settings -> Build server -> Connect a build server, enter
#      this host's name (an IP goes stale with DHCP), Look it up, check the
#      emoji match, enter the key.
# The server accepts exactly one pairing; later requests are refused.
{
  config,
  lib,
  ...
}:
let
  cfg = config.services.esphomeBuilder;
in
{
  options.services.esphomeBuilder = {
    enable = lib.mkEnableOption "a headless ESPHome remote build server";

    image = lib.mkOption {
      type = lib.types.str;
      # renovate: datasource=docker depName=esphome/esphome
      default = "esphome/esphome:2026.12.2";
      description = ''
        ESPHome image; it bundles esphome-device-builder. The builder compiles
        with whatever ESPHome version the sender asks for (cached as a venv in
        {option}`dataDir`), so this only needs to be recent enough to speak
        the sender's peer-link protocol.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/esphome-builder";
      description = ''
        Server identity (its keypair, so its fingerprint), the approved
        pairing, cached ESPHome venvs and build state. Wiping it means
        pairing again.
      '';
    };

    cacheDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/cache/esphome-builder";
      description = "PlatformIO and ESP-IDF toolchains; several GB, safe to delete.";
    };

    allowPairingSource = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      example = [ "192.168.1.10" ];
      description = ''
        Addresses allowed to pair (the Home Assistant host). Empty allows any;
        the pairing key is still required either way.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [
      "d ${cfg.dataDir} 0700 root root -"
      "d ${cfg.cacheDir} 0700 root root -"
    ];

    virtualisation.oci-containers.backend = "docker";
    virtualisation.oci-containers.containers.esphome-builder = {
      inherit (cfg) image;
      # The entrypoint hands `dashboard ...` to esphome-device-builder
      cmd = [
        "dashboard"
        "--remote-build-only"
        "/config"
      ]
      ++ lib.optionals (cfg.allowPairingSource != [ ]) [
        "--allow-pairing-source"
        (lib.concatStringsSep "," cfg.allowPairingSource)
      ];
      volumes = [
        "${cfg.dataDir}:/config"
        "${cfg.cacheDir}:/cache"
      ];
      extraOptions = [
        # Host networking so the mDNS advertisement reaches the LAN and the
        # host firewall (below) governs the port, unlike a published port
        "--network=host"
        # The image's healthcheck probes the dashboard on 6052, which this
        # mode never serves
        "--no-healthcheck"
      ];
    };

    # Home Assistant is a separate LAN host; tailnet peers are already trusted
    networking.firewall.allowedTCPPorts = [ 6055 ];
  };
}
