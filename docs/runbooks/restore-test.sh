#!/usr/bin/env bash
# Restore test for Aegis's restic repo on B2 (see restore.md). Run as root: sudo bash restore-test.sh
set -euo pipefail

DEST=/var/tmp/restore-test
LOG=$DEST/restore-test.log
mkdir -p "$DEST"
exec > >(tee -a "$LOG") 2>&1

echo "== $(date -Is) snapshots"
restic-backblaze snapshots --latest 3

echo "== $(date -Is) part 1: restore one small file and compare"
F=/home/luckierdodge/repos/nix-config/flake.nix
restic-backblaze restore latest --path /home/luckierdodge/repos --target "$DEST/quick" --include "$F"
if cmp "$DEST/quick$F" "$F"; then
  echo "flake.nix matches live copy"
else
  echo "flake.nix differs from live copy (expected if edited since the last backup)"
fi

echo "== $(date -Is) part 2: restore Vaultwarden from the newest consistent backup"
mkdir -p "$DEST/vw"
restic-backblaze restore latest --tag aegis-data --target "$DEST/vw" \
  --include /home/luckierdodge/aegis-data/vaultwarden

echo "== $(date -Is) checks"
DB=$(find "$DEST/vw" -name db.sqlite3 | head -1)
echo "db: $DB"
nix shell nixpkgs#sqlite --command sqlite3 "$DB" \
  'PRAGMA integrity_check;' \
  'SELECT count(*) AS users FROM users;' \
  'SELECT count(*) AS ciphers FROM ciphers;'
du -sh "$DEST/vw"
echo "== $(date -Is) done"
