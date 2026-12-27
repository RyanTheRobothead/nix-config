# modules/nixos/aegis-data.nix under a real systemd and Docker: do containers
# come back however a backup ends, and does the fallback work as units? The
# script's own test (aegis-data-test.sh) has the many cases.
#
# Faked: B2 is a directory, ntfy a small web server, and the secrets are files.
{ lib, pkgs, ... }:
let
  image = pkgs.dockerTools.buildImage {
    name = "sleeper";
    tag = "1";
    copyToRoot = [ pkgs.pkgsStatic.busybox ];
    # Ignores TERM, so stopping it takes a while
    config.Cmd = [
      "/bin/sh"
      "-c"
      "trap '' TERM; while true; do sleep 1; done"
    ];
  };
  ntfy = pkgs.writeText "ntfy.py" ''
    import http.server
    class H(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers["Content-Length"]))
            ok = self.headers["Authorization"] == "Bearer secret"
            open("/var/lib/posts", "ab").write(body.replace(b"\n", b" ") + b"\n" if ok else b"bad token\n")
            self.send_response(200)
            self.end_headers()
    http.server.HTTPServer(("127.0.0.1", 80), H).serve_forever()
  '';
in
{
  name = "aegis-data";

  nodes.machine = {
    imports = [ ../modules/nixos/aegis-data.nix ];
    # What sops-nix would provide
    options.sops.secrets = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule { options.path = lib.mkOption { type = lib.types.str; }; }
      );
    };
    config = {
      sops.secrets.ntfy_token_aegis.path = "${pkgs.writeText "token" "secret"}";
      services.restic.backups.backblaze = {
        initialize = true;
        repository = "/srv/b2";
        paths = [ "/etc/hostname" ];
        passwordFile = "${pkgs.writeText "password" "password"}";
        environmentFile = "${pkgs.writeText "env" "B2_ACCOUNT_ID=x"}";
        timerConfig = null;
      };
      virtualisation.docker.enable = true;
      virtualisation.fileSystems."/mnt/aegis-backup" = {
        device = "tmpfs";
        fsType = "tmpfs";
      };
      virtualisation.memorySize = 2048;
      systemd.services = {
        ntfy = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${lib.getExe pkgs.python3} ${ntfy}";
        };
      }
      //
        lib.genAttrs
          [
            "aegis-data-backup"
            "aegis-data-start"
            "aegis-data-sync"
            "aegis-data-watch"
            "aegis-data-check"
            "aegis-data-failed"
          ]
          (_: {
            environment.NTFY_URL = lib.mkForce "http://127.0.0.1/";
          });
      # The test starts them itself
      systemd.timers =
        lib.genAttrs
          [
            "aegis-data-backup"
            "aegis-data-sync"
            "aegis-data-watch"
            "aegis-data-check"
          ]
          (_: {
            enable = false;
          });
      environment.systemPackages = [
        pkgs.restic
        pkgs.jq
      ];
    };
  };

  testScript = ''
    def running():
        return set(machine.succeed("docker ps --format '{{.Names}}'").split())

    def posts():
        out = machine.succeed("cat /var/lib/posts 2>/dev/null || true; rm -f /var/lib/posts")
        return [line.split('"priority": ')[1][0] for line in out.splitlines()]

    def result(unit):
        return machine.succeed(f"systemctl show -P Result {unit}").strip()

    def snapshots(repo):
        return int(machine.succeed(
            f"restic -r {repo} --password-file ${pkgs.writeText "password" "password"} "
            "snapshots --tag aegis-data --json | jq length"))

    LOCAL = "/mnt/aegis-backup/restic-aegis-data"
    everything = {"web", "nc_postgres", "other"}

    machine.wait_for_unit("docker.service")
    machine.wait_for_unit("ntfy.service")
    machine.succeed("systemctl start restic-backups-backblaze.service")
    machine.succeed("mkdir -p /home/luckierdodge/aegis-data && date > /home/luckierdodge/aegis-data/file")
    machine.succeed("docker load < ${image}")
    label = "--label docker-volume-backup.stop-during-backup=true"
    for name, extra in [("web", label), ("nc_postgres", label), ("other", "")]:
        machine.succeed(f"docker run -d --stop-timeout 3 --restart unless-stopped --name {name} {extra} sleeper:1")

    with subtest("a good run succeeds, and sets off the sync"):
        machine.succeed("systemctl start aegis-data-backup.service")
        assert result("aegis-data-backup") == "success"
        assert running() == everything
        machine.wait_until_succeeds("test -e /var/lib/aegis-data/last-b2 && test ! -e /var/lib/aegis-data/pending-local")
        machine.wait_until_succeeds("systemctl show -P ActiveState aegis-data-sync | grep -x inactive")
        assert snapshots("/srv/b2") == 1 and snapshots(LOCAL) == 1
        assert posts() == []

    def start_and_wait_until_stopped():
        machine.succeed("systemctl start --no-block aegis-data-backup.service")
        machine.wait_until_succeeds("test -s /var/lib/aegis-data/stopped")

    for how in ["kill -s KILL", "stop"]:
        with subtest(f"containers come back after systemctl {how}"):
            start_and_wait_until_stopped()
            machine.succeed(f"systemctl {how} aegis-data-backup.service")
            machine.wait_until_succeeds(
                "systemctl show -P ActiveState aegis-data-backup | grep -xE 'inactive|failed'")
            machine.sleep(5)
            assert running() == everything, running()
            machine.succeed("test ! -e /var/lib/aegis-data/stopped")
            posts()

    with subtest("containers come back after a power cut"):
        start_and_wait_until_stopped()
        machine.wait_until_succeeds("test \"$(docker ps -q | wc -l)\" = 1")
        machine.crash()
        machine.start()
        machine.wait_for_unit("multi-user.target")
        machine.wait_until_succeeds("test ! -e /var/lib/aegis-data/stopped", timeout=120)
        assert running() == everything, running()

    with subtest("B2 is gone: fall back, alert, catch up"):
        machine.succeed("systemctl stop aegis-data-sync.service; rm -f /var/lib/posts")
        # tmpfs, so the crash emptied the local repository
        machine.succeed("date +%s > /var/lib/aegis-data/pending-local; systemctl start aegis-data-sync.service")
        before = snapshots(LOCAL)
        machine.succeed("mv /srv/b2 /srv/gone")
        machine.succeed("systemctl start aegis-data-backup.service")
        assert running() == everything
        assert snapshots(LOCAL) > before
        assert posts() == ["3"]
        machine.succeed("mv /srv/gone /srv/b2")
        # The sync that the backup set off may still be failing
        machine.succeed("systemctl stop aegis-data-sync.service; systemctl start aegis-data-sync.service")
        machine.succeed("test ! -e /var/lib/aegis-data/pending-b2")
        assert posts() == ["2"]

    with subtest("both gone: no containers stopped, and the failure alerts"):
        machine.succeed("mv /srv/b2 /srv/gone; mv " + LOCAL + " /mnt/aegis-backup/gone")
        machine.fail("systemctl start aegis-data-backup.service")
        machine.wait_until_succeeds("grep -q failed /var/lib/posts")
        assert posts() == ["5"]
        assert running() == everything
  '';
}
