# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Repository Overview

This is a personal Nix configuration repository managing system configurations across multiple machines using Nix flakes, NixOS, and Home Manager, with declarative system and user configurations.

## System Update Commands

### Just Commands (Recommended)
The repository includes a `justfile` that provides convenient commands for all operations:

```bash
# List all available commands
just

# Auto-detect current system and switch configuration
just auto-switch

# Auto-detect current system and build configuration
just auto-build

# Host-specific commands
just switch <host>           # NixOS hosts: aegis
just deploy <host>           # Remote hosts over the tailnet: sleeperservice
just provision <host>        # Rebuild a Linode host from scratch via its API (docs/runbooks/rebuild-host.md)
just install <host> <ip>     # The nixos-anywhere step alone, onto any machine accepting root SSH
just deprovision <host>      # Delete a Linode host and its disks (e.g. after a nervousenergy rehearsal)
just backup <host>           # Back up a host to B2 now (SleeperService; backupctl on the host)
just snapshots <host>        # List its restic snapshots
just restore <host> <service> [snapshot]  # Put one service back (headscale, gatus, acme; docs/runbooks/restore.md)
just switch-hm <host>        # Home Manager: luckierdodge@cerberus

# Build without switching
just build <host>
just build-hm <host>

# Flake management
just update                  # Update all flake inputs
just update-input <input>    # Update specific input
just check                   # Check flake configuration
just fmt                     # Format Nix files

# Public DNS (dns/dnsconfig.js, applied to deSEC with DNSControl). CI
# (.github/workflows/dns.yml) previews DNS PRs, applies on merge to main and
# checks weekly for drift, so these are for local checks and emergencies.
just dns-check               # Validate offline
just dns-preview [--domains z] # Diff against deSEC (read-only token in ~/.config/desec/token)
just dns-push [--domains z]    # Apply the diff (decrypts the apply token from sops; YubiKey)
just dns-verify <zone> [ns]  # Compare records with a nameserver (default: live NS)

# Maintenance
just clean                   # Clean user generations
just clean-system           # Clean system generations
just clean-all              # Clean both
just optimize               # Optimize Nix store
just repair                 # Repair Nix store
just generations            # Show generations
just hosts                  # Show all available hosts
```

### Direct Commands (Manual)

#### NixOS Systems
```bash
# Apply system configuration for specific hosts
sudo nixos-rebuild switch --flake .#aegis

# Build without switching (test configuration)
sudo nixos-rebuild build --flake .#hostname
```

#### Home Manager (Standalone)
```bash
# Apply user environment configurations
home-manager switch --flake .#luckierdodge@cerberus
```

#### Development Commands
```bash
# Format all Nix files
nix fmt

# Check flake configuration
nix flake check

# Update flake inputs
nix flake update

# Garbage collection
nix-collect-garbage -d
sudo nix-collect-garbage -d  # NixOS systems
```

### Pre-commit Hooks
The repository includes pre-commit hooks for code quality and formatting:

```bash
# Install pre-commit hooks (run once)
pre-commit install

# Run hooks on all files
pre-commit run --all-files

# Run hooks on staged files only
pre-commit run
```

**Configured hooks:**
- **nixfmt**: Automatic Nix code formatting
- **check-yaml**: Validates YAML syntax
- **check-toml**: Validates TOML syntax
- **check-ast**: Validates Python AST
- **check-merge-conflict**: Detects merge conflict markers
- **check-added-large-files**: Prevents large files from being committed
- **mixed-line-ending**: Ensures consistent line endings
- **end-of-file-fixer**: Ensures files end with a newline
- **trailing-whitespace**: Removes trailing whitespace
- **check-json5**: Validates JSON5 syntax

The hooks will automatically run before each commit. Use `just fmt` or `nix fmt` to manually format Nix files.

## Upgrades and rollback (sleeperservice)

SleeperService's nightly `nixos-upgrade` rolls itself back if it breaks the way in
(`modules/infra/upgrade-health.nix`): it notes which health checks pass before the switch, and if
one of them still fails five minutes after it, returns to the previous system and fails, which
alerts through ntfy. After a rollback it also refuses to reboot into a new kernel until an upgrade
holds up or someone deploys by hand. It can't undo state a new version migrated, and it doesn't
cover other upgrades that go through a reboot, or `just deploy`.

```bash
ssh sleeperservice upgrade-health                    # the checks, read-only, no root
nix build -L .#tests.upgrade-health                  # VM test (needs KVM; CI doesn't run it)
```

## Low-disk alert (aegis)

`modules/nixos/low-disk.nix` checks `/` hourly (every ten minutes around the Saturday backup) and
posts to ntfy's `alerts` topic below `local.lowDisk.threshold` (200 GB available), daily while it
stays low, and once when it recovers to 5% above that. The Saturday 03:30 backup stages its
archive (about 158 GB) there: raise the threshold as that grows. Its test, `low-disk-test.sh`, runs
as part of building the host.

## Enclosure drives (aegis)

`modules/nixos/drives.nix` looks after the drives in the USB enclosure (`local.drives` in
`nixos/aegis.nix`, by serial). `drive-sleep` puts the backup disk and jaina-disk-2 to sleep after 20
minutes without I/O; `drive-temps` posts to ntfy's `alerts` topic at 60 °C or more, at once from
65 °C. Neither wakes a sleeping drive. Don't rely on `hdparm -S`: the backup disk ignores it.
Without waking them: `smartctl --nocheck=standby -i <device>` reads a drive's state, and
`smartctl -l scttempsts <device>` the temperature of these two (another model might wake).

btrfs scrubs run weekly, on different days, as the backup disk passed 60 °C with both running:
aegis-storage from Monday 00:00, for about 60 hours at 50 MiB/s per drive, and aegis-backup on
Friday 10:00 without a limit, for about 35 minutes.

## Agents and sudo

Agents run as luckierdodge and may use sudo without a password only for the exact commands in
each host's `local.agentSudo.commands`; `modules/nixos/agent-sudo.nix` has the rules for adding
one. This is for agents the user is working with; unattended ones use none of it. Backups are on
the list, and need no asking. Report the snapshot each one saves:

```bash
sudo -n systemctl start restic-backups-backblaze.service                      # Aegis
ssh sleeperservice sudo -n systemctl start restic-backups-backblaze.service   # SleeperService
sudo -n restic-backblaze snapshots                                            # either host
```

`just backup` does the same for the user, through `backupctl`, which can't go on the list.

### Deploying (agents)

An agent the user is working with can apply merged `main` to a host ahead of its nightly run,
by starting the same unit. sudo makes sure only `main` can be applied; the rest is up to you:

- **Ask.** Deploy a host only when the user says to deploy that host, each time. Merging a PR, or
  "run it", isn't that. In a batch, the user can agree to the runbook's deploy steps by name up
  front (recorded in the batch spec under `specs/`); those then need no second question.
- **Leave to the user:** unmerged branches (`just switch`, `just deploy`), NixOS release upgrades,
  anything that migrates state (a rollback doesn't undo that), restores, provision, deprovision
  and reboots. So never start SleeperService's between 03:25 and 05:00: with a new kernel, it would
  reboot.

Before:

1. CI is green on `main`'s head commit. Note its SHA.
2. Tell the user which commits will go live, including Renovate's automerges.
3. SleeperService: run a backup, and note its snapshot.
4. Aegis: ask whether a branch is being tested there. The switch would replace it with `main`, so
   if one is, stop, even at an agreed step. Then run `just kill-discord`.

```bash
sudo -n systemctl start nixos-upgrade.service                      # Aegis
ssh sleeperservice sudo -n systemctl start nixos-upgrade.service   # SleeperService
```

After, and don't go by that command's exit status. A switch that restarts systemd or Tailscale cuts
it off while the upgrade goes on, and an upgrade with a new kernel exits 0 without running it:

1. Wait until `systemctl show -P ActiveState nixos-upgrade.service` is no longer `activating`. On
   SleeperService that includes up to two minutes of health checks before the switch, five after
   it, and five more after a rollback.
2. Read `journalctl -u nixos-upgrade.service`. On SleeperService its last lines say how it went:
   - "Healthy after the upgrade" or "Nothing new to run": fine, if the unit didn't fail.
   - "waits for a reboot": it reboots itself at the next 03:40 run.
   - "Rolled back": `main` broke it.
   - "Not rebooting into": an earlier rollback blocks a new kernel. `main` may be fixed by now; the
     user has to `just deploy sleeperservice` and reboot it.

   Aegis has no such checks. If its kernel changed, tell the user it needs a reboot.
3. `readlink -f /run/current-system` on the host is what the SHA you noted evaluates to:
   `nix eval --raw github:RyanTheRobothead/nix-config/<sha>#nixosConfigurations.<host>.config.system.build.toplevel.outPath`.
   If not, see whether something merged meanwhile, and tell the user it went live too.
4. `systemctl --failed` is empty, and Gatus is green.

If it failed or rolled back, report it and stop. The nightly run tries the same `main` again, so say
that the commit at fault needs reverting before then.

## Projects and worktrees (proj)

`proj` (`pkgs/proj/proj.py`, a stdlib + ruamel.yaml Python script) manages projects in
`~/projects`, each a flat directory with a README.md (YAML frontmatter + brief + short 1-2 line
Notes entries linking out; frontmatter may have `parent`/`related`/`tags` for project links),
`specs/` (self-contained specs, `.md` or offline self-contained `.html`), `notes/` (longer notes),
a generated VS Code workspace, `scratch/` (throwaway files), and worktrees of `~/repos/*` under
`<project>/repos/`. `~/projects` is its own private git repo; proj commits its own changes there
(with `programs.proj.push`, the `proj-push` systemd user timer pushes it every 15 minutes while
you are logged in) and a gitleaks pre-commit hook guards it. Agents also commit their own changes
there regularly and without asking, scoped strictly to the paths they touched so they never
sweep up another session's uncommitted work. Options are in `modules/home-manager/proj.nix`
(enabled in `home-manager/home.nix`), which writes the agent conventions into `~/.claude/CLAUDE.md`
and `~/.config/opencode/AGENTS.md`, plus progressive-disclosure skills under `~/.claude/skills/`
(`proj-workflow` with `references/html-specs.md` when `workflow` is on, and `proj-beans`; OpenCode
reads `~/.claude/skills` too). It also installs `pkgs.beans` (`beans` CLI), used opt-in per project
that has `<slug>/.beans.yml` (agents never run `beans prime`).

```bash
proj new <slug> -d "brief" -r <repo>   # project + worktree on branch <slug>
proj add-repo <repo> [-b branch]        # inside a project
proj ls [--parent p] [--tag t] | status | check   # overview (filter by parent/tag), state, unsafe worktrees
proj sync [slug]                        # recreate/adopt worktrees, regenerate workspace
proj archive <slug> | unarchive | mv    # refuse on dirty or unpushed work without --force
proj done <worktree-name>               # after merge: delete remote branch, remove worktree
pcd <slug> [repo]                       # zsh: cd into a project or worktree
pz [slug]                               # zsh: proj session, the project's zellij session
pt [worktree]                           # zsh, in zellij: new tab in a worktree of this project
```

The agent instructions also carry the change workflow (`programs.proj.agentInstructions.workflow`):
define and write a spec in `specs/<topic>.md` (or `.html`), then implement through to a PR with
green CI, and merge (merge commit) only on the user's word, finishing with `proj done`.
Independent subagents review specs (before the user sees them) and PRs (recorded in a PR comment)
until a review is clean, at most five times. A change that takes several PRs and manual
steps can run as a batch: every PR written and reviewed up front as a draft, then one runbook in
the batch spec whose go authorizes exactly its listed merges, at their recorded head commits, in
order. Global instructions carry the invariants; `proj-workflow` holds detailed templates and
runbooks. Agents are explicitly authorized to do project hygiene unprompted (splitting README
bloat, spawning sibling projects, safe `proj archive`/`mv` when nothing live uses the project).

Each project can have a zellij session named after its slug (`programs.proj.zellij`). `proj
session` starts it from the project's `zellij.kdl`, or a generated layout with one tab in the
project directory, then attaches (or switches, from inside zellij). proj never opens or closes
tabs; `pt [worktree]` opens one in a worktree when wanted. Only sessions proj started are managed;
they are recorded with their project's path in `~/.local/state/proj/zellij.json`, so a
hand-made session that shares a slug is never renamed or deleted. mv renames a session (a
saved one is rebuilt, its paths being stale), archive deletes a saved one; live sessions are
never killed. Agents must not drive these sessions: they are the user's terminals.

`nix build .#projTool` runs `pkgs/proj/test.sh` against throwaway repos, with a fake `zellij`
first on PATH; add a case there when changing behaviour.

## OpenCode agents

`home-manager/dotfiles/opencode/agents/` holds global OpenCode agents, each linked into
`~/.config/opencode/agents/` by a line in `home-manager/home.nix`. `advisor` is a read-only
subagent on a stronger model, for reviewing a plan before it is implemented or for advice on a hard
decision. Ask for it by name, e.g. "have the advisor review the spec in README.md". That is
extra: it doesn't count as one of the independent reviews above.

## Foundry dev instances (foundry-dev)

`foundry-dev` (`pkgs/foundry-dev/foundry_dev.py`, options in `modules/home-manager/foundry-dev.nix`)
runs a development Foundry VTT container per proj project, so module and system work never
touches production (`neofoundryvtt`). It uses the production container's image, listens on
localhost at a port derived from the project slug, keeps data in `~/.local/share/foundry-dev/<slug>`,
and bind-mounts each worktree under the project's `repos/` that holds a `system.json` or
`module.json`. Declared dependencies that are not mounted are installed from their manifests.
Only the account credentials and admin key from production's env file are passed in.

```bash
foundry-dev up [--world <id>]      # in a project: (re)start, print URL
foundry-dev seed <world> [-n id]   # copy a production world in (production is only read)
foundry-dev logs [-f] | url | ls | down [--all]
```

The EULA is accepted once by hand in any dev instance; the signed license is then shared by
all of them (`~/.local/share/foundry-dev/license.json`). proj setup hooks in `home.nix` build
CSS and packs for `swnr` and `characters-without-number` worktrees.

## Plasma desktop (aegis)

KDE Plasma is configured only in `home-manager/kde.nix` (settings), `nixos/plasma.nix`
(session, login screen, apps, keyring, portals) and `nixos/plasma-theme.nix` (the colours, cursor and
wallpaper that desktop and login screen share). It stays close to stock: add a setting when it is wanted, one at a
time, and never paste in `rc2nix` output. GUI changes don't last: undeclared settings are reset
whenever the configuration is applied (including at boot), declared ones are locked, and panels,
widgets and wallpaper are rebuilt at every login.

```bash
plasma-drift                 # settings changed in the GUI since Nix wrote them, by file and key
```

Secrets go to gnome-keyring under any desktop; KWallet's own store is off and KDE apps are
passed through to it.

## Audiobook Ripping (aegis)

`ripbook` rips multi-disc audiobook CDs into a single chaptered `.m4b` placed
directly in the Audiobookshelf library. Defined in `modules/nixos/audiobook-ripper.nix`
(script body in `modules/nixos/ripbook.sh`), enabled only on `aegis` since it is the
only host with an optical drive.

```bash
ripbook                      # start a book: prompts for metadata, then loops discs
ripbook --discs 9            # skip the per-disc prompt; just feed discs in
ripbook --list               # show books left half-ripped
ripbook --resume <slug>      # continue after a failure or Ctrl-C
ripbook --encode-only <slug> # re-encode already-ripped discs (e.g. at a new bitrate)
# Nothing to press, just swap discs as they eject; alerts go to the phone
ripbook --hands-free --notify --author "..." --title "..." --discs 9
ripbook --help
```

Flow: reads the disc TOC, computes a MusicBrainz disc ID and offers any match as a
*suggestion*, prompts for author/title/series/year/narrator and the disc count, then
rips each disc with `cdparanoia` and ejects. When the book's disc count is known
(prompted, or `--discs N`) the between-disc step is a bare "press Enter"; leave the count
blank to be asked "another disc?" after each instead. Once every disc is in, it
concatenates them into one AAC `.m4b` with a chapter per CD track.

`eject` is advisory and this drive frequently ignores it, so `ripbook` waits for a
keypress before looking for the next disc rather than spinning on the one still in the
tray (`--hands-free` watches the drive instead). It also compares each newly loaded disc
against the TOCs of those already ripped and refuses to rip the same disc twice, in case the
swap did not actually happen.

Output follows the Audiobookshelf directory convention:
`<library>/<Author>/[<Series>/][Vol N - ][Year - ]<Title>[ {Narrator}]/<Title>.m4b`

Intermediate WAVs and resume state live under `services.audiobookRipper.workDir`
(~700 MB per disc); they are deleted after a successful encode unless `--keep`
or some tracks are damaged.
Rips are resumable at track granularity, so a failed disc only re-reads what is missing.

**Correctness guards.** The USB drive intermittently returns a corrupt table of contents
(tracks merged, others reported zero-length) and occasionally rips past a track boundary
while still exiting successfully. Both silently produce a book with misaligned chapters,
so `ripbook` defends against them:

- A TOC is only believed once two independent reads agree on a self-consistent table
  (ascending, non-overlapping starts; every track a real length).
- Every ripped track is checked byte-exact against the TOC — CD audio is exactly
  2352 bytes per sector plus a 44-byte WAV header — and re-ripped on mismatch
  (`--retries`, default 3). Resumed rips re-validate already-present files.

**Scratched discs.** `cdparanoia` can work on a scratch for hours without an error, so a
track gets 60 s plus half its playing time (`--stall-limit` changes it). It can also give up
on a spot, fill it in and exit successfully; only its progress log shows that, so `ripbook`
reads it. A track that stalls, has such spots or keeps failing is set aside, the rest of the
disc is ripped, and it then gets one try four times as long. If it is still missing, the
other discs carry on but the book is not built: `ripbook` names the missing tracks and exits
nonzero. Clean those discs and `--resume`, which asks for them by number and reads only what
is missing, or add `--allow-damaged` to take the best copy there is. A report at the end
lists every track that gave trouble, with its time in the book. When any is damaged the WAVs
are kept. `modules/nixos/ripbook-test.sh` covers this with a fake drive, as part of building
aegis.

Occasional `retry` lines during a rip are the drive, not a bug.

## Architecture Overview

### Flake Structure
- **flake.nix**: Main entry point defining all system configurations, inputs, and outputs
- **nixos/**: NixOS system configurations per machine
- **home-manager/**: User environment configurations (can be standalone or integrated)
- **modules/**: Reusable modules for both NixOS and Home Manager
- **overlays/**: Package overlays and modifications
- **pkgs/**: Custom package definitions

### Configuration Pattern
The repository uses a modular approach where:
1. Each machine has its own configuration file (e.g., `nixos/aegis.nix`, `home-manager/cerberus.nix`)
2. Common base configurations are in `nixos/configuration.nix` and `home-manager/`: `core.nix` is the shell,
   editors and dotfiles every host gets (servers set `local.headless` to keep GUI toolkits out), and
   `home.nix` adds workstation toolchains and agents on top
3. Machine-specific configurations import and extend the base configurations
4. Home Manager is integrated into system configurations for seamless user environment management

### Key Features
- **Secrets Management**: Uses sops-nix for encrypted secrets
- **Remote Development**: Includes VSCode Server configuration
- **Container Support**: Docker configuration with IPv6 support
- **Desktop Environment**: KDE Plasma 6 with Wayland support
- **Package Management**: Flatpak integration for GUI applications

### Machine Configurations
- **aegis**: x86_64-linux NixOS system
- **sleeperservice**: x86_64-linux NixOS VPS on Linode (`hosts/sleeperservice/`, profiles in `modules/profiles/`), replacing Cerberus
- **cerberus**: Home Manager only configuration

### Development Environment
The configuration includes development tools like:
- Git, GitHub CLI, Docker
- Programming languages (Node.js, Python, Haskell)
- Terminal tools (tmux, zsh, starship, fzf)
- Editors (Vim, VSCode)
- Claude Code CLI
- **just**: Command runner for task automation
- **pre-commit**: Git hook framework for code quality

When modifying configurations, always test with `just build <host>` or equivalent before switching to avoid breaking system state. The pre-commit hooks will automatically validate and format code before commits.
