# Looks after the hard drives in Aegis's USB enclosure, whose one small fan
# can't keep four of them cool. On 2026-12-26 they ran at 59 to 69 C, and the
# backup disk wrote at 28 MB/s instead of 187.
#
# - drive-sleep puts the two that are mostly unused to sleep after 20 idle
#   minutes. The drives have a timer for that (hdparm -S), but it does
#   nothing through this enclosure's USB bridge.
# - drive-temps alerts through ntfy when one runs hot. Scrutiny reads them
#   once a day, and has a temperature limit for only one of them.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.local.drives;

  tool =
    name: runtimeInputs:
    pkgs.writeShellApplication {
      inherit name;
      runtimeInputs = [ pkgs.coreutils ] ++ runtimeInputs;
      text = builtins.readFile (./. + "/${name}.sh");
    };
  sleep = tool "drive-sleep" [
    pkgs.gnugrep
    pkgs.hdparm
  ];
  temps = tool "drive-temps" [
    pkgs.curl
    pkgs.gnugrep
    pkgs.jq
    pkgs.smartmontools
  ];

  lines =
    drives: lib.concatStringsSep "\n" (lib.mapAttrsToList (name: d: "${name} ${d.device}") drives);

  # Root, for the drives' ATA commands, and little else
  sandbox = {
    Type = "oneshot";
    RuntimeDirectoryPreserve = true;
    CapabilityBoundingSet = [ "CAP_SYS_RAWIO" ];
    DevicePolicy = "closed";
    DeviceAllow = [ "block-sd rw" ];
    NoNewPrivileges = true;
    ProtectHome = true;
    ProtectSystem = "strict";
    PrivateTmp = true;
    SystemCallArchitectures = "native";
  };
in
{
  options.local.drives = lib.mkOption {
    default = { };
    description = "Hard drives to watch, by the name used in alerts.";
    type = lib.types.attrsOf (
      lib.types.submodule {
        options = {
          device = lib.mkOption {
            type = lib.types.strMatching "/dev/disk/by-id/[A-Za-z0-9_.:-]+";
            description = "Its path by serial number: sdX names can move.";
          };
          sleep = lib.mkEnableOption "putting it to sleep after 20 idle minutes";
        };
      }
    );
  };

  config = {
    assertions = [
      {
        assertion = lib.all (n: builtins.match "[a-z0-9-]+" n != null) (lib.attrNames cfg);
        message = "local.drives: names are used as file names; keep to a-z, 0-9 and -.";
      }
    ];

    system.checks = [
      (pkgs.runCommand "drives-test" { nativeBuildInputs = [ pkgs.jq ]; } ''
        bash ${./drive-sleep-test.sh} ${./drive-sleep.sh}
        bash ${./drive-temps-test.sh} ${./drive-temps.sh}
        touch $out
      '')
    ];

    systemd.services.drive-sleep = {
      description = "Put idle drives to sleep";
      startAt = "*:0/5";
      environment = {
        DRIVES = lines (lib.filterAttrs (_: d: d.sleep) cfg);
        IDLE = toString (20 * 60);
      };
      serviceConfig = sandbox // {
        ExecStart = lib.getExe sleep;
        RuntimeDirectory = "drive-sleep";
        PrivateNetwork = true;
      };
    };

    systemd.services.drive-temps = {
      description = "Alert when a drive runs hot";
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      startAt = "*:2/15";
      environment = {
        DRIVES = lines cfg;
        LIMIT = "60";
        URGENT = "65";
        COOL = "55";
        NTFY_URL = "https://ntfy.ryandlewis.dev";
      };
      serviceConfig = sandbox // {
        ExecStart = lib.getExe temps;
        # In memory, as in low-disk.nix
        RuntimeDirectory = "drive-temps";
        LoadCredential = "ntfy-token:${config.sops.secrets.ntfy_token_aegis.path}";
        RestrictAddressFamilies = [
          "AF_INET"
          "AF_INET6"
          "AF_UNIX"
        ];
      };
    };
  };
}
