# Nix Configuration Management
# Usage: just <command> [host]

# Default recipe that shows available commands
default:
    @just --list

# Variables for host configurations
nixos_hosts := "aegis sleeperservice"
hm_hosts := "luckierdodge@cerberus"

# NixOS Commands

# Build NixOS configuration without switching
build host="":
    #!/usr/bin/env bash
    if [ -z "{{ host }}" ]; then
        echo "Available NixOS hosts: {{ nixos_hosts }}"
        echo "Usage: just build <host>"
        exit 1
    fi
    echo "Building NixOS configuration for {{ host }}..."
    sudo nixos-rebuild build --flake .#{{ host }}

# Switch to NixOS configuration
switch host="": kill-discord
    #!/usr/bin/env bash
    if [ -z "{{ host }}" ]; then
        echo "Available NixOS hosts: {{ nixos_hosts }}"
        echo "Usage: just switch <host>"
        exit 1
    fi
    echo "Switching to NixOS configuration for {{ host }}..."
    sudo nixos-rebuild switch --flake .#{{ host }}

# Test NixOS configuration (switch with rollback on next boot)
test host="": kill-discord
    #!/usr/bin/env bash
    if [ -z "{{ host }}" ]; then
        echo "Available NixOS hosts: {{ nixos_hosts }}"
        echo "Usage: just test <host>"
        exit 1
    fi
    echo "Testing NixOS configuration for {{ host }}..."
    sudo nixos-rebuild test --flake .#{{ host }}

# Remote Hosts

# Deploy a remote host over the tailnet (asks for its sudo password)
deploy host:
    nixos-rebuild switch --flake .#{{ host }} --target-host luckierdodge@{{ host }} --sudo --ask-sudo-password

# Rebuild a Linode host from scratch through the Linode API, keeping its
# addresses; --create makes a new Linode instead. Asks for its label before
# wiping (--yes skips that). See hosts/provision-linode.sh.
[doc("Rebuild a Linode host through its API (--create for a new Linode)")]
provision host *args:
    nix shell --inputs-from . nixpkgs#linode-cli nixpkgs#jq nixpkgs#curl -c hosts/provision-linode.sh {{ host }} {{ args }}

# Delete a Linode host and its disks, after asking for its label (--yes
# skips that). Its addresses go back to Linode for good.
[doc("Delete a Linode host and its disks through the API")]
deprovision host *args:
    nix shell --inputs-from . nixpkgs#linode-cli nixpkgs#jq nixpkgs#curl -c hosts/provision-linode.sh {{ host }} --delete {{ args }}

# Install a host with nixos-anywhere, wiping its disk; just provision runs
# this. Decrypts its SSH host key (its sops identity) from secrets/<host>/
# (YubiKey touch), if it has one. The target must accept SSH as root, e.g. a
# fresh Linode's Debian image. Extra arguments go to nixos-anywhere (e.g.
# --no-reboot).
[doc("Install a host at <ip> with nixos-anywhere, wiping its disk")]
install host ip *args:
    #!/usr/bin/env bash
    set -euo pipefail
    extra=()
    if [ -f "secrets/{{ host }}/ssh_host_ed25519_key.json" ]; then
      dir=$(mktemp -d)
      trap 'rm -rf "$dir"' EXIT
      install -d -m 755 "$dir/etc/ssh"
      sops decrypt --input-type json --output-type binary \
        "secrets/{{ host }}/ssh_host_ed25519_key.json" > "$dir/etc/ssh/ssh_host_ed25519_key"
      chmod 600 "$dir/etc/ssh/ssh_host_ed25519_key"
      cp "secrets/{{ host }}/ssh_host_ed25519_key.pub" "$dir/etc/ssh/"
      extra=(--extra-files "$dir")
    fi
    nix run github:nix-community/nixos-anywhere -- \
      --flake .#{{ host }} "${extra[@]}" --target-host root@{{ ip }} {{ args }}

# Backups (backupctl on the host: modules/infra/backup.nix, SleeperService
# for now). Each asks for the host's sudo password.

# Run a host's restic backup now and show the snapshot it saved, e.g. before a
# just provision
[doc("Back up a host to B2 now")]
backup host:
    ssh -t {{ host }} sudo backupctl backup

# List a host's snapshots
[doc("List a host's restic snapshots")]
snapshots host:
    ssh -t {{ host }} sudo backupctl snapshots

# Put one service back from a snapshot (default: latest; after a rebuild, pick
# the last one from before it). Checks the restored copy, shows it beside the
# live data and asks before stopping anything. Services: just restore <host> list
[doc("Restore one service (headscale, gatus, acme) from a snapshot")]
restore host service snapshot="latest":
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "{{ service }}" = list ]; then
      ssh -t {{ host }} sudo backupctl list
    else
      ssh -t {{ host }} sudo backupctl restore {{ service }} {{ snapshot }}
    fi

# Home Manager Commands

# Build Home Manager configuration without switching
build-hm host="":
    #!/usr/bin/env bash
    if [ -z "{{ host }}" ]; then
        echo "Available Home Manager hosts: {{ hm_hosts }}"
        echo "Usage: just build-hm <host>"
        exit 1
    fi
    echo "Building Home Manager configuration for {{ host }}..."
    home-manager build --flake .#{{ host }}

# Switch to Home Manager configuration
switch-hm host="":
    #!/usr/bin/env bash
    if [ -z "{{ host }}" ]; then
        echo "Available Home Manager hosts: {{ hm_hosts }}"
        echo "Usage: just switch-hm <host>"
        exit 1
    fi
    echo "Switching to Home Manager configuration for {{ host }}..."
    home-manager switch --flake .#{{ host }}

# Smart Commands (Auto-detect platform)

# Auto-detect current hostname and switch accordingly
auto-switch: kill-discord
    #!/usr/bin/env bash
    hostname=$(hostname)
    echo "Detected hostname: $hostname"

    case $hostname in
        aegis)
            echo "Switching NixOS configuration for $hostname..."
            sudo nixos-rebuild switch --flake .#$hostname
            ;;
        cerberus)
            echo "Switching Home Manager configuration for luckierdodge@$hostname..."
            home-manager switch --flake .#luckierdodge@$hostname
            ;;
        *)
            echo "Unknown hostname: $hostname"
            echo "Available configurations:"
            echo "  NixOS: {{ nixos_hosts }}"
            echo "  Home Manager: {{ hm_hosts }}"
            exit 1
            ;;
    esac

# Auto-detect current hostname and build accordingly
auto-build:
    #!/usr/bin/env bash
    hostname=$(hostname)
    echo "Detected hostname: $hostname"

    case $hostname in
        aegis)
            echo "Building NixOS configuration for $hostname..."
            sudo nixos-rebuild build --flake .#$hostname
            ;;
        cerberus)
            echo "Building Home Manager configuration for luckierdodge@$hostname..."
            home-manager build --flake .#luckierdodge@$hostname
            ;;
        *)
            echo "Unknown hostname: $hostname"
            echo "Available configurations:"
            echo "  NixOS: {{ nixos_hosts }}"
            echo "  Home Manager: {{ hm_hosts }}"
            exit 1
            ;;
    esac

# Flake Management

# Kill Discord, which ends up in a broken state if left running across a system switch
kill-discord:
    #!/usr/bin/env bash
    # Match on process name (not -f), so this doesn't match the recipe's own shell
    if pkill -i discord; then
        echo "Stopping Discord..."
        for _ in $(seq 20); do
            pgrep -i discord >/dev/null || exit 0
            sleep 0.5
        done
        pkill -9 -i discord || true
    fi

# Update all flake inputs
update:
    echo "Updating flake inputs..."
    nix flake update

# Update specific flake input
update-input input:
    echo "Updating flake input: {{ input }}..."
    nix flake lock --update-input {{ input }}

# Check flake configuration
check:
    echo "Checking flake configuration..."
    nix flake check

# Show flake info
info:
    echo "Flake information:"
    nix flake show

# Format all Nix files
fmt:
    echo "Formatting Nix files..."
    nix fmt

# DNS Commands (dns/dnsconfig.js, applied to deSEC)

# Validate the DNS config offline
dns-check:
    nix develop .#dns -c dnscontrol check --config dns/dnsconfig.js
    nix develop .#dns -c dns/verify.sh --offline

# Show what dns-push would change at deSEC (e.g. --domains <zone>). Uses
# DESEC_TOKEN, else the read-only token in ~/.config/desec/token.
dns-preview *args:
    DESEC_TOKEN="${DESEC_TOKEN:-$(cat ~/.config/desec/token)}" \
      nix develop .#dns -c dnscontrol preview --config dns/dnsconfig.js --creds dns/creds.json {{ args }}

# Apply the DNS config to deSEC. Uses DESEC_TOKEN, else decrypts the CI apply
# token from secrets/desec.yaml (YubiKey touch). Normally CI does this.
dns-push *args:
    DESEC_TOKEN="${DESEC_TOKEN:-$(sops decrypt --extract '["desec_token_ci_apply"]' secrets/desec.yaml)}" \
      nix develop .#dns -c dnscontrol push --config dns/dnsconfig.js --creds dns/creds.json {{ args }}

# Compare a zone's records with a nameserver (default: the zone's live NS)
dns-verify zone ns="":
    nix develop .#dns -c dns/verify.sh {{ zone }} {{ ns }}

# Development and Maintenance

# Clean up old generations (user)
clean:
    echo "Cleaning up old user generations..."
    nix-collect-garbage -d

# Clean up old generations (system) - requires sudo
clean-system:
    echo "Cleaning up old system generations..."
    sudo nix-collect-garbage -d

# Full cleanup (both user and system)
clean-all: clean clean-system

# Show current generations
generations:
    echo "System generations:"
    sudo nix-env --list-generations --profile /nix/var/nix/profiles/system
    echo ""
    echo "User generations:"
    nix-env --list-generations

# Optimize nix store
optimize:
    echo "Optimizing Nix store..."
    nix store optimise

# Repair nix store
repair:
    echo "Repairing Nix store..."
    nix store repair

# Show all available hosts
hosts:
    echo "Available configurations:"
    echo "  NixOS hosts: {{ nixos_hosts }}"
    echo "  Home Manager hosts: {{ hm_hosts }}"
    echo ""
    echo "Commands:"
    echo "  just switch <host>        - Switch NixOS configuration"
    echo "  just switch-hm <host>     - Switch Home Manager configuration"
    echo "  just auto-switch          - Auto-detect and switch current host"
    echo "  just auto-build           - Auto-detect and build current host"
