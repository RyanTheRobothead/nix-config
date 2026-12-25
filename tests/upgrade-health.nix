# modules/infra/upgrade-health.nix: which upgrades does SleeperService keep,
# and which does it roll back?
#
# Real: the nixos-upgrade unit, the switches, sshd, nginx, the firewall and a
# Gatus on another machine. Faked: nixos-rebuild's evaluation and build (it
# takes the next system from /root/next) and tailscaled (eth1, the
# machines' own network, stands in for tailscale0).
{ lib, pkgs, ... }:
let
  # aegis is node 1, server 2 (alphabetical)
  tailnet = "192.168.1.2";
in
{
  name = "upgrade-health";

  nodes.aegis =
    { pkgs, ... }:
    {
      networking.firewall.allowedTCPPorts = [ 8090 ];
      services.gatus = {
        enable = true;
        settings = {
          web.port = 8090;
          endpoints = [
            {
              name = "ssh";
              group = "server";
              url = "tcp://${tailnet}:22";
              interval = "5s";
              client.timeout = "2s";
              conditions = [ "[CONNECTED] == true" ];
            }
          ];
        };
      };
    };

  nodes.server =
    {
      config,
      pkgs,
      ...
    }:
    let
      cert = pkgs.runCommand "cert" { nativeBuildInputs = [ pkgs.openssl ]; } ''
        mkdir $out
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes \
          -days 36500 -subj /CN=web.test -addext subjectAltName=DNS:web.test \
          -keyout $out/key.pem -out $out/cert.pem
      '';
      variant = configuration: { inherit configuration; };
    in
    {
      imports = [ ../modules/infra/upgrade-health.nix ];

      services.tailscale.package = pkgs.writeShellScriptBin "tailscale" ''
        state=$(cat /etc/tailscale-state 2>/dev/null || echo Running)
        echo "{\"BackendState\":\"$state\",\"TailscaleIPs\":[\"${tailnet}\"],\"Self\":{\"Online\":true}}"
      '';

      # A real GRUB, to see what a reboot would start
      virtualisation.useBootLoader = true;

      services.openssh = {
        enable = true;
        openFirewall = false;
      };
      networking.firewall.interfaces.eth1.allowedTCPPorts = [ 22 ];

      security.pki.certificateFiles = [ "${cert}/cert.pem" ];
      services.nginx = {
        enable = true;
        virtualHosts."web.test" = {
          onlySSL = true;
          sslCertificate = "${cert}/cert.pem";
          sslCertificateKey = "${cert}/key.pem";
          locations."/".return = "200 ok";
        };
      };

      local.upgradeHealth = {
        peers = [ "192.168.1.1" ];
        https.web = "https://web.test/";
        gatus = {
          url = "http://192.168.1.1:8090";
          endpoints = [ "server_ssh" ];
        };
        settle = 12;
        timeout = 30;
        interval = 2;
      };

      system.autoUpgrade = {
        enable = true;
        flake = "unused";
        allowReboot = true;
        rebootWindow = {
          lower = "03:30";
          upper = "05:00";
        };
      };
      systemd.timers.nixos-upgrade.enable = false;
      system.build.nixos-rebuild = lib.mkForce (
        pkgs.writeShellScriptBin "nixos-rebuild" ''
          set -e
          next=$(cat /root/next)
          ${config.nix.package}/bin/nix-env -p /nix/var/nix/profiles/system --set "$next"
          if [ "$1" = switch ]; then
            # A test's chance to change something mid-upgrade
            if [ -e /root/during ]; then . /root/during; fi
            "$next/bin/switch-to-configuration" switch
          fi
        ''
      );

      specialisation = {
        good = variant { environment.etc.upgraded.text = "yes"; };
        no-sshd = variant { services.openssh.enable = lib.mkForce false; };
        no-nginx = variant { services.nginx.enable = lib.mkForce false; };
        no-tailscale = variant { environment.etc.tailscale-state.text = "Stopped"; };
        # Online as far as tailscaled knows, but nothing gets out
        cut-off = variant {
          systemd.services.cut-off = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig = {
              Type = "oneshot";
              RemainAfterExit = true;
              ExecStart = "${pkgs.iptables}/bin/iptables -I OUTPUT -o eth1 -j DROP";
              ExecStop = "${pkgs.iptables}/bin/iptables -D OUTPUT -o eth1 -j DROP";
            };
          };
        };
        # On purpose: the check goes with it
        retired-nginx = variant {
          services.nginx.enable = lib.mkForce false;
          local.upgradeHealth.https = lib.mkForce { };
        };
        no-sshd-failing-unit = variant {
          services.openssh.enable = lib.mkForce false;
          systemd.services.broken = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig.Type = "oneshot";
            script = "exit 1";
          };
        };
        firewalled = variant {
          networking.firewall.interfaces.eth1.allowedTCPPorts = lib.mkForce [ ];
        };
        # A unit that fails to start makes the switch fail, though the host is fine
        failing-unit = variant {
          systemd.services.broken = {
            wantedBy = [ "multi-user.target" ];
            serviceConfig.Type = "oneshot";
            script = "exit 1";
          };
        };
        new-initrd = variant { boot.initrd.systemd.contents."/etc/new".text = "yes"; };
      };
    };

  testScript = ''
    import re

    start_all()
    aegis.wait_for_unit("gatus.service")
    server.wait_for_unit("multi-user.target")
    server.wait_for_unit("nginx.service")
    server.wait_until_succeeds("upgrade-health", timeout=120)
    print(server.succeed("upgrade-health"))

    base = server.succeed("readlink -f /run/current-system").strip()

    def running():
        return server.succeed("readlink -f /run/current-system").strip()

    def newest():
        return server.succeed("readlink -f /nix/var/nix/profiles/system").strip()

    def system(name):
        return server.succeed(f"readlink -f {base}/specialisation/{name}").strip()

    def upgrade(target):
        """Start the unit as an agent would; return its exit status and log."""
        server.succeed("systemctl reset-failed")
        cursor = server.succeed("journalctl -n 0 --show-cursor").split("cursor: ")[1].strip()
        server.succeed(f"echo {target} > /root/next")
        # Its exit status says little: a switch that re-executes systemd cuts
        # systemctl off while the upgrade goes on
        server.execute("systemctl start nixos-upgrade.service", timeout=300)
        server.wait_until_fails(
            "systemctl show -P ActiveState nixos-upgrade.service | grep -x activating", timeout=300
        )
        result = server.succeed("systemctl show -P Result nixos-upgrade.service").strip()
        status = 0 if result == "success" else 1
        log = server.succeed(
            f"journalctl -u nixos-upgrade.service -o cat --no-pager --after-cursor='{cursor}'"
        )
        print(log)
        return status, log

    def boots(target):
        """Is this what GRUB starts by default?"""
        entry = server.succeed("grep -m1 -A20 '^menuentry' /boot/grub/grub.cfg")
        return f"init={target}/init" in entry

    def reset_clock():
        now = aegis.succeed("date +%s").strip()
        server.succeed(f"date -s @{now}")

    def back_to_base():
        server.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {base}")
        server.succeed(f"{base}/bin/switch-to-configuration switch")
        assert running() == base
        server.wait_until_succeeds("upgrade-health", timeout=60)

    def rolls_back(name, check):
        status, log = upgrade(system(name))
        assert status != 0, "a rollback must fail the unit, for its alert"
        assert re.search(rf"^fail {check} ", log, re.M), f"{check} should have failed"
        assert "Rolled back; healthy again" in log
        assert running() == base and newest() == base and boots(base)
        server.succeed("upgrade-health")

    with subtest("nothing new"):
        status, log = upgrade(base)
        assert status == 0 and running() == base and "Nothing new to run" in log

    with subtest("a good upgrade stays"):
        status, log = upgrade(system("good"))
        assert status == 0 and "Healthy after the upgrade" in log
        assert running() == system("good") == newest()
        assert boots(system("good"))
        back_to_base()

    with subtest("losing Tailscale rolls back"):
        rolls_back("no-tailscale", "tailscale")

    with subtest("being cut off from the tailnet rolls back"):
        rolls_back("cut-off", "tailnet")

    with subtest("a hand deploy after a rollback clears it"):
        server.succeed("test -e /var/lib/upgrade-guard/rejected")
        good = system("good")
        server.succeed(f"nix-env -p /nix/var/nix/profiles/system --set {good}")
        server.succeed(f"{good}/bin/switch-to-configuration switch")
        assert upgrade(good)[0] == 0
        server.fail("test -e /var/lib/upgrade-guard/rejected")
        back_to_base()

    with subtest("a rollback that can't write its records still switches back"):
        frozen = "/nix/var/nix/profiles /var/lib/upgrade-guard"
        server.succeed(f"echo '${pkgs.e2fsprogs}/bin/chattr +i {frozen}' > /root/during")
        status, log = upgrade(system("no-sshd"))
        server.succeed(f"rm /root/during; ${pkgs.e2fsprogs}/bin/chattr -i {frozen}")
        assert status != 0 and "COULDN'T RESET THE SYSTEM PROFILE" in log
        assert "Couldn't record the rollback" in log
        assert "Rolled back; healthy again" in log
        assert running() == base and boots(base)
        back_to_base()

    with subtest("losing sshd rolls back"):
        rolls_back("no-sshd", "ssh")

    with subtest("so does losing it in a switch that fails"):
        rolls_back("no-sshd-failing-unit", "ssh")

    with subtest("after a rollback, no reboot into a new initrd"):
        server.succeed("date -s 04:00")
        status, log = upgrade(system("new-initrd"))
        reset_clock()
        assert status != 0 and "Not rebooting into" in log
        server.fail("test -e /run/systemd/shutdown/scheduled")
        assert running() == base == newest() and boots(base)

    with subtest("until an upgrade holds up"):
        status, log = upgrade(system("good"))
        assert status == 0
        server.fail("test -e /var/lib/upgrade-guard/rejected")
        back_to_base()

    with subtest("retiring nginx along with its check stays"):
        status, log = upgrade(system("retired-nginx"))
        assert status == 0 and "Healthy after the upgrade" in log
        assert running() == system("retired-nginx")
        back_to_base()

    with subtest("losing nginx rolls back"):
        rolls_back("no-nginx", "https:web")
        # Main reverted to what runs: nothing is held against the next one
        server.succeed("test -e /var/lib/upgrade-guard/rejected")
        assert upgrade(base)[0] == 0
        server.fail("test -e /var/lib/upgrade-guard/rejected")

    with subtest("a firewall mistake rolls back, on what Gatus sees"):
        status, log = upgrade(system("firewalled"))
        assert re.search(r"^ok ssh ", log, re.M), "sshd still answers locally"
        assert status != 0 and running() == base and newest() == base
        assert "fail outside:server_ssh" in log
        aegis.succeed("nc -z -w 5 ${tailnet} 22")

    with subtest("a failed unit alerts, but doesn't roll back a healthy host"):
        status, log = upgrade(system("failing-unit"))
        assert status != 0 and "Healthy after the upgrade" in log
        assert running() == system("failing-unit")
        back_to_base()

    with subtest("a check that failed before isn't held against the upgrade"):
        server.succeed("systemctl stop nginx")
        status, log = upgrade(system("no-nginx"))
        assert status == 0 and "Healthy after the upgrade" in log
        assert running() == system("no-nginx")
        back_to_base()

    with subtest("Gatus going away mid-upgrade doesn't roll back"):
        drop = "OUTPUT -d 192.168.1.1 -p tcp --dport 8090 -j REJECT"
        server.succeed(f"echo '/run/current-system/sw/bin/iptables -I {drop}' > /root/during")
        status, log = upgrade(system("good"))
        assert status == 0 and "going by the local checks alone" in log
        assert running() == system("good")
        server.succeed(f"rm /root/during; iptables -D {drop}")
        back_to_base()

    with subtest("nor does it being away all along"):
        aegis.succeed("systemctl stop gatus")
        status, log = upgrade(system("good"))
        assert status == 0 and "Healthy after the upgrade" in log
        assert running() == system("good")
        aegis.succeed("systemctl start gatus")
        back_to_base()

    with subtest("a rollback that doesn't help says so, once"):
        block = "INPUT -i eth1 -p tcp --dport 22 -j DROP"
        server.succeed(f"echo '/run/current-system/sw/bin/iptables -I {block}' > /root/during")
        status, log = upgrade(system("good"))
        assert status != 0 and "Rolled back, but still unhealthy" in log
        assert log.count("rolling back to") == 1 and running() == base
        server.succeed(f"rm /root/during; iptables -D {block}")
        server.succeed("rm /var/lib/upgrade-guard/rejected")
        server.wait_until_succeeds("upgrade-health", timeout=60)

    with subtest("a new initrd by day waits for the night's reboot"):
        server.succeed("date -s 12:00")
        status, log = upgrade(system("new-initrd"))
        assert status == 0 and "waits for a reboot" in log
        assert running() == base and newest() == system("new-initrd")
  '';
}
