# Vulnerability scanning of the host's own NixOS closure, for any host.
#
# vulnxscan (vulnix, Grype and OSV) scans /run/current-system daily, chosen
# after a trial from 2026-10-22 to 2026-12-19: vulnix alone failed outright
# when NVD was slow and added nothing vulnxscan doesn't. It pages only on
# known-exploited findings that security/nix-exclusions.toml doesn't cover,
# and alerts when a scanner has been missing two runs running.
#
# Also the vulnscan user, the shared state directories, the failure notifier
# and the settings every vulnscan unit uses, which vulnscan.nix (Aegis's
# image scan) builds on.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.local.vulnscan;

  scanner = pkgs.writers.writePython3Bin "vulnscan-scan" {
    # Line length is left to the formatter's judgement
    flakeIgnore = [ "E501" ];
  } (builtins.readFile ./vulnscan-scan.py);
in
{
  options.local.vulnscan = {
    ntfyTokenSecret = lib.mkOption {
      type = lib.types.str;
      example = "ntfy_token_aegis";
      description = ''
        The sops secret holding this host's ntfy token, write-only to the
        alerts, security and digest topics (modules/infra/ntfy.nix). The host
        declares the secret.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Environment for every vulnscan unit; vulnscan.nix adds the image scan's.";
    };

    nix = {
      startAt = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 03:00:00";
        description = "When the closure scan runs. Keep it clear of the host's upgrade and reboot window.";
      };

      updateGrypeDb = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Update Grype's database before each scan. Leave off where another
          unit (vulnscan-scan) already updates it: two updaters would share
          one cache.
        '';
      };

      summary = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = ''
          Post a weekly summary of the closure scan, for a host without the
          image scan (whose summary already includes it).
        '';
      };
    };

    # For vulnscan.nix's own units
    scanner = lib.mkOption {
      type = lib.types.package;
      internal = true;
      readOnly = true;
      default = scanner;
    };

    serviceConfig = lib.mkOption {
      type = lib.types.attrs;
      internal = true;
      readOnly = true;
      description = "Hardening and credentials shared by the scanners' units.";
      default = {
        User = "vulnscan";
        Group = "vulnscan";
        LoadCredential = "ntfy-token:${config.sops.secrets.${cfg.ntfyTokenSecret}.path}";
        CapabilityBoundingSet = [ "" ];
        NoNewPrivileges = true;
        PrivateDevices = true;
        PrivateTmp = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        ReadWritePaths = [
          "/var/lib/vulnscan"
          "/var/cache/vulnscan"
        ];
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          # The nix daemon, for sbomnix
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
        UMask = "0027";
      };
    };
  };

  config = {
    local.vulnscan.environment = {
      VULNSCAN_HOST = config.networking.hostName;
      VULNSCAN_NTFY_URL = "https://ntfy.ryandlewis.dev";
      VULNSCAN_NTFY_TOKEN_FILE = "%d/ntfy-token";
      GRYPE_DB_CACHE_DIR = "/var/cache/vulnscan/grype";
      # Syft unpacks whole images here; immich's are several GB
      TMPDIR = "/var/cache/vulnscan/tmp";
    };

    users.users.vulnscan = {
      isSystemUser = true;
      group = "vulnscan";
    };
    users.groups.vulnscan = { };
    # Read the reports without sudo
    users.users.luckierdodge.extraGroups = [ "vulnscan" ];

    # StateDirectory, which would chown them to each unit's user, isn't used.
    # Whatever root writes into is root's: the scanners parse untrusted data,
    # and a compromised vulnscan must not be able to plant a symlink root then
    # writes through.
    systemd.tmpfiles.rules = [
      "d /var/lib/vulnscan 0750 root vulnscan -"
      # Outside restic's paths: nothing here needs restoring
      "d /var/cache/vulnscan 0750 root vulnscan -"
      # The scanners' own: root never writes here
      "d /var/lib/vulnscan/metrics 0750 vulnscan vulnscan -"
      "d /var/cache/vulnscan/grype 0750 vulnscan vulnscan -"
      "d /var/cache/vulnscan/tmp 0750 vulnscan vulnscan -"
      "d /var/lib/vulnscan/nix 0750 vulnscan vulnscan -"
      # vulnix keeps its NVD data under $HOME/.cache
      "d /var/cache/vulnscan/home 0750 vulnscan vulnscan -"
    ];

    systemd.services.vulnscan-nix = {
      description = "Scan the system closure for vulnerabilities";
      onFailure = [ "vulnscan-notify-failure@%n.service" ];
      wants = [ "network-online.target" ];
      # Both hosts resolve through MagicDNS: a catch-up run at boot needs it
      # for CISA's catalog, NVD and osv.dev
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      inherit (cfg.nix) startAt;
      path = [
        pkgs.vulnix
        pkgs.sbomnix
        pkgs.grype
        config.nix.package
      ];
      environment =
        cfg.environment
        // {
          HOME = "/var/cache/vulnscan/home";
          VULNSCAN_NIX_EXCLUSIONS = "${../../security/nix-exclusions.toml}";
        }
        // lib.optionalAttrs cfg.nix.updateGrypeDb { VULNSCAN_NIX_GRYPE_UPDATE = "1"; };
      serviceConfig = cfg.serviceConfig // {
        Type = "oneshot";
        ExecStart = "${lib.getExe scanner} nix-scan";
        Nice = 19;
        IOSchedulingClass = "idle";
        # NVD's feeds can crawl
        TimeoutStartSec = "3h";
      };
    };
    systemd.timers.vulnscan-nix.timerConfig.Persistent = true;

    systemd.services.vulnscan-nix-summary = lib.mkIf cfg.nix.summary {
      description = "Post the weekly system closure scan summary";
      onFailure = [ "vulnscan-notify-failure@%n.service" ];
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "tailscaled.service"
      ];
      startAt = "Mon *-*-* 08:00:00";
      environment = cfg.environment;
      serviceConfig = cfg.serviceConfig // {
        Type = "oneshot";
        ExecStart = "${lib.getExe scanner} nix-summary";
      };
    };
    systemd.timers.vulnscan-nix-summary = lib.mkIf cfg.nix.summary {
      timerConfig.Persistent = true;
    };

    systemd.services."vulnscan-notify-failure@" = {
      description = "Report that %i failed";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      environment = cfg.environment;
      serviceConfig = cfg.serviceConfig // {
        Type = "oneshot";
        ExecStart = "${lib.getExe scanner} notify-failure %i";
      };
    };
  };
}
