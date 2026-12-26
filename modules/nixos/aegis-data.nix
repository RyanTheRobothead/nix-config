# The weekly consistent backup of ~/aegis-data, every container's data, with
# restic: to B2 first, and to the disk enclosure if B2 fails for any reason.
#
# - aegis-data-backup, weekly: backs up with everything running, which takes
#   the time; stops the containers and backs up again, which takes seconds;
#   starts them. If B2 fails before or during the stop, the local repository
#   takes over. ExecStopPost starts the containers however it ends, and
#   aegis-data-start does so after a crash or power cut.
# - aegis-data-sync, after it and hourly: copies snapshots to whichever
#   repository lacks them.
# - aegis-data-watch, every ten minutes: starts containers left down, alerts
#   when they stay down, and sends alerts that couldn't be sent.
# - aegis-data-check, daily: alerts when a copy is overdue, also when the
#   backup never ran.
#
# Restoring: docs/runbooks/restore.md. The script's test is part of building
# this host; the units have a VM test, `nix build -L .#tests.aegis-data`.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  nightly = config.services.restic.backups.backblaze;

  tool = pkgs.writeShellApplication {
    name = "aegis-data";
    runtimeInputs = [
      config.virtualisation.docker.package
      nightly.package
      pkgs.coreutils
      pkgs.curl
      pkgs.findutils
      pkgs.gnugrep
      pkgs.jq
      pkgs.procps # pkill
      pkgs.util-linux # flock, mountpoint
    ];
    text = builtins.readFile ./aegis-data.sh;
  };

  service =
    command: extra:
    lib.recursiveUpdate {
      wants = [ "network-online.target" ];
      after = [
        "network-online.target"
        "docker.service"
      ];
      # A switch must not interrupt a backup
      restartIfChanged = false;
      environment = {
        DATA = "/home/luckierdodge/aegis-data";
        B2 = nightly.repository;
        LOCAL = "/mnt/aegis-backup/restic-aegis-data";
        LOCAL_MOUNT = "/mnt/aegis-backup";
        # Named after the job this replaced; renaming it would recreate every
        # container
        STOP_LABEL = "docker-volume-backup.stop-during-backup=true";
        STOP_LAST = "immich-postgres immich-valkey nc_postgres paperless_broker paperless_db";
        KEEP = "--keep-daily 7 --keep-weekly 4 --keep-monthly 6 --keep-yearly 2";
        NTFY_URL = "https://ntfy.ryandlewis.dev";
        RESTIC_PASSWORD_FILE = nightly.passwordFile;
        RESTIC_CACHE_DIR = "/var/cache/restic-backups-backblaze";
        # A line every five minutes in the journal
        RESTIC_PROGRESS_FPS = "0.0033";
      };
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "${lib.getExe tool} ${command}";
        EnvironmentFile = nightly.environmentFile;
        LoadCredential = "ntfy-token:${config.sops.secrets.ntfy_token_aegis.path}";
        StateDirectory = "aegis-data";
        StateDirectoryMode = "0700";
        RuntimeDirectory = "aegis-data";
        # Shared by all of these units
        RuntimeDirectoryPreserve = true;
        CacheDirectory = "restic-backups-backblaze";
        CacheDirectoryMode = "0700";
        PrivateTmp = true;
        ProtectHome = "read-only";
        NoNewPrivileges = true;
      };
    } extra;
in
{
  system.checks = [
    (pkgs.runCommand "aegis-data-test"
      {
        nativeBuildInputs = [
          nightly.package
          pkgs.jq
          pkgs.procps
          pkgs.util-linux
        ];
      }
      ''
        export HOME=$TMPDIR
        bash ${./aegis-data-test.sh} ${./aegis-data.sh}
        touch $out
      ''
    )
  ];

  systemd.services = {
    aegis-data-backup = service "run" {
      description = "Back up ~/aegis-data, stopping containers briefly";
      # Not Persistent: catching up at boot would stop containers at any time
      # of day. A missed week alerts instead.
      startAt = "Sat 03:30";
      onSuccess = [ "aegis-data-sync.service" ];
      onFailure = [ "aegis-data-failed.service" ];
      serviceConfig = {
        ExecStopPost = "${lib.getExe tool} start";
        # More than every step's own limit together
        TimeoutStartSec = "8h";
        # Also for ExecStopPost, which waits for containers to stay up
        TimeoutStopSec = "15min";
      };
    };
    aegis-data-start = service "start" {
      description = "Start containers that an interrupted backup left stopped";
      wantedBy = [ "multi-user.target" ];
      requires = [ "docker.service" ];
      unitConfig.ConditionPathExists = "/var/lib/aegis-data/stopped";
    };
    aegis-data-sync = service "sync" {
      description = "Bring both aegis-data repositories up to date";
      startAt = "hourly";
    };
    aegis-data-watch = service "watch" {
      description = "Start containers a backup left down, and send late alerts";
      startAt = "*:0/10";
    };
    aegis-data-check = service "check" {
      description = "Alert when a copy of the aegis-data backup is overdue";
      startAt = "09:00";
    };
    aegis-data-failed = service "failed" {
      description = "Alert that the aegis-data backup failed";
    };
  };
}
