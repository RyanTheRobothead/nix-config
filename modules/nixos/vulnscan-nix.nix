# Vulnerability scanning of the host's own NixOS closure, for any host.
#
# vulnxscan (vulnix, Grype and OSV) scans /run/current-system daily, chosen
# after a trial from 2026-10-22 to 2026-12-19: vulnix alone failed outright
# when NVD was slow and added nothing vulnxscan doesn't. It pages only on
# known-exploited findings that security/nix-exclusions.toml doesn't cover,
# and alerts when a scanner has been missing two runs running.
#
# flakeHosts scans other hosts too, as the flake's default branch builds
# them: Aegis covers SleeperService this way, which follows main through its
# nightly upgrade and is too small for vulnix's NVD import (about 3 GB).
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

  # The closure scan's unit settings, shared by this host's and other hosts'
  nixScanPath = [
    pkgs.vulnix
    pkgs.sbomnix
    pkgs.grype
    config.nix.package
  ];
  nixScanEnvironment = cfg.environment // {
    HOME = "/var/cache/vulnscan/home";
    VULNSCAN_NIX_EXCLUSIONS = "${../../security/nix-exclusions.toml}";
  };
  nixScanServiceConfig = cfg.serviceConfig // {
    Type = "oneshot";
    ExecStart = "${lib.getExe scanner} nix-scan";
    Nice = 19;
    IOSchedulingClass = "idle";
    # NVD's feeds can crawl
    TimeoutStartSec = "3h";
  };
  # Both hosts resolve through MagicDNS: a catch-up run at boot needs it for
  # CISA's catalog, NVD, osv.dev and GitHub
  online = {
    wants = [ "network-online.target" ];
    after = [
      "network-online.target"
      "tailscaled.service"
    ];
  };
  hostState = host: "/var/lib/vulnscan/hosts/${host}";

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

      flakeHosts = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        example = [ "sleeperservice" ];
        description = ''
          Other hosts whose system to build from the flake's default branch
          and scan here, each daily at hostsStartAt with its own state under
          /var/lib/vulnscan/hosts and its own Monday summary.
        '';
      };

      flake = lib.mkOption {
        type = lib.types.str;
        default = "github:RyanTheRobothead/nix-config";
        description = "The flake those hosts upgrade from (system.autoUpgrade.flake).";
      };

      hostsStartAt = lib.mkOption {
        type = lib.types.str;
        default = "*-*-* 04:05:00";
        description = ''
          When to scan flakeHosts: after their 03:40 upgrade, and before
          Renovate's 04:17 run on Aegis (an automerge after it would change
          main, so the scan would no longer match the deployed system) and
          Aegis's own 04:40 upgrade (which restarts a changed unit mid-scan).
          A slow 03:00 scan just delays it: vulnix locks its cache.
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

  config = lib.mkMerge [
    {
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

      systemd.services.vulnscan-nix = online // {
        description = "Scan the system closure for vulnerabilities";
        onFailure = [ "vulnscan-notify-failure@%n.service" ];
        inherit (cfg.nix) startAt;
        path = nixScanPath;
        environment =
          nixScanEnvironment // lib.optionalAttrs cfg.nix.updateGrypeDb { VULNSCAN_NIX_GRYPE_UPDATE = "1"; };
        serviceConfig = nixScanServiceConfig;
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
    }

    # Other hosts' systems, as main builds them
    (lib.mkIf (cfg.nix.flakeHosts != [ ]) {
      systemd.tmpfiles.rules = [
        "d /var/lib/vulnscan/hosts 0750 root vulnscan -"
      ]
      ++ lib.concatMap (host: [
        "d ${hostState host} 0750 vulnscan vulnscan -"
      ]) cfg.nix.flakeHosts;
      systemd.services = lib.mkMerge (
        map (host: {
          "vulnscan-nix-${host}" = online // {
            description = "Scan ${host}'s system closure, as main builds it, for vulnerabilities";
            onFailure = [ "vulnscan-notify-failure@%n.service" ];
            # Queued together (catch-up at boot), run one scan at a time:
            # vulnscan-scan swaps Grype's database under a running scan
            after = online.after ++ [
              "vulnscan-nix.service"
              "vulnscan-scan.service"
            ];
            startAt = cfg.nix.hostsStartAt;
            path = nixScanPath;
            environment = nixScanEnvironment // {
              VULNSCAN_HOST = host;
              VULNSCAN_STATE = hostState host;
              VULNSCAN_FLAKE = cfg.nix.flake;
              VULNSCAN_FLAKE_HOST = host;
            };
            serviceConfig = nixScanServiceConfig;
          };
          "vulnscan-nix-summary-${host}" = online // {
            description = "Post the weekly summary of ${host}'s system closure scan";
            onFailure = [ "vulnscan-notify-failure@%n.service" ];
            startAt = "Mon *-*-* 08:00:00";
            environment = cfg.environment // {
              VULNSCAN_HOST = host;
              VULNSCAN_STATE = hostState host;
            };
            serviceConfig = cfg.serviceConfig // {
              Type = "oneshot";
              ExecStart = "${lib.getExe scanner} nix-summary";
            };
          };
        }) cfg.nix.flakeHosts
      );
      systemd.timers = lib.mkMerge (
        map (host: {
          "vulnscan-nix-${host}".timerConfig.Persistent = true;
          "vulnscan-nix-summary-${host}".timerConfig.Persistent = true;
        }) cfg.nix.flakeHosts
      );

    })
  ];
}
