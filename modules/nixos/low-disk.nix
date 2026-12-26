# Alerts through ntfy when the root disk runs low, days before the Saturday
# volume backup needs the room. That backup (dockerfiles aegis/backup.env)
# stages its whole archive, 158 GB in December 2026, on the root disk while it
# copies it to the backup disk. On 2026-12-26 it didn't fit, and every
# container that writes to that disk failed for an hour and a half.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.local.lowDisk;

  lowDisk = pkgs.writeShellApplication {
    name = "low-disk";
    runtimeInputs = with pkgs; [
      coreutils
      curl
      jq
    ];
    text = builtins.readFile ./low-disk.sh;
  };

  gigabytes = n: toString (n * 1000 * 1000 * 1000);
in
{
  options.local.lowDisk = {
    threshold = lib.mkOption {
      type = lib.types.ints.positive;
      default = 200;
      description = ''
        Alert when less than this many GB (10^9 bytes) are available on /. Keep
        it above the size of the Saturday archive, with some room to spare. It
        counts as recovered 5% above this.
      '';
    };
    floor = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = "Alert below this many GB even while the Saturday backup runs.";
    };
  };

  config = {
    assertions = [
      {
        assertion = cfg.floor < cfg.threshold;
        message = "local.lowDisk: the floor must be below the threshold.";
      }
    ];

    system.checks = [
      (pkgs.runCommand "low-disk-test" { nativeBuildInputs = [ pkgs.jq ]; } ''
        bash ${./low-disk-test.sh} ${./low-disk.sh}
        touch $out
      '')
    ];

    systemd.services.low-disk = {
      description = "Alert when the root disk is low on space";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      startAt = [
        "hourly"
        # Around the backup, when the disk can fill within minutes
        "Sat *-*-* 03..05:00/10:00"
      ];
      environment = {
        MOUNT = "/";
        THRESHOLD = gigabytes cfg.threshold;
        FLOOR = gigabytes cfg.floor;
        NTFY_URL = "https://ntfy.ryandlewis.dev";
        # The Saturday backup: archives from 03:30, copied by about 05:00
        QUIET_DAY = "Sat";
        QUIET_FROM = "03:25";
        QUIET_UNTIL = "05:30";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe lowDisk;
        DynamicUser = true;
        # In memory, not /var/lib: with a full disk it couldn't note that it
        # alerted, and would again every hour. A reboot forgets it: an alert may
        # repeat, or a recovery go unsaid.
        RuntimeDirectory = "low-disk";
        RuntimeDirectoryPreserve = true;
        LoadCredential = "ntfy-token:${config.sops.secrets.ntfy_token_aegis.path}";
        CapabilityBoundingSet = [ "" ];
        NoNewPrivileges = true;
        PrivateDevices = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
        SystemCallArchitectures = "native";
      };
    };
  };
}
