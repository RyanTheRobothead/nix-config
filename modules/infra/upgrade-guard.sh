# upgrade-guard -- wraps nixos-upgrade's script (modules/infra/upgrade-health.nix):
#   begin          record the running system and which health checks pass
#   finish <code>  after the upgrade, which exited with <code>: if the system
#                  changed and one of those checks now fails, go back
#
# Runs as root in nixos-upgrade.service. STATE, TIMEOUT and INTERVAL are
# injected above this file.

profile=/nix/var/nix/profiles/system

begin() {
  local report rc
  mkdir -p "$STATE"
  readlink -f /run/current-system >"$STATE/system"
  # A check that fails now can't cause a rollback later, so don't let a blip
  # take one out
  for try in 1 2 3; do
    rc=0
    report=$(upgrade-health) || rc=$?
    if [ "$rc" = 0 ] || [ "$try" = 3 ]; then break; fi
    sleep "$INTERVAL"
  done
  echo "Health before the upgrade:"
  echo "$report"
  awk '$1 == "ok" { print $2 }' <<<"$report" >"$STATE/checks"
}

# Wait for the recorded checks to pass twice in a row
verify() {
  local since deadline report rc passes=0
  since=$(date +%s)
  deadline=$((since + TIMEOUT))
  while true; do
    rc=0
    report=$(upgrade-health --since "$since" "${checks[@]}") || rc=$?
    if [ "$rc" = 0 ]; then
      passes=$((passes + 1))
      if [ "$passes" -ge 2 ]; then
        echo "$report"
        return 0
      fi
    else
      passes=0
      if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "$report"
        if [ "$rc" = 2 ]; then
          echo "No word from Aegis's Gatus; going by the local checks alone."
          return 0
        fi
        return 1
      fi
    fi
    sleep "$INTERVAL"
  done
}

finish() {
  local code=$1 before after newest
  before=$(<"$STATE/system")
  after=$(readlink -f /run/current-system)
  mapfile -t checks <"$STATE/checks"

  if [ "$after" = "$before" ]; then
    newest=$(readlink -f "$profile")
    if [ "$newest" = "$after" ]; then
      echo "Nothing new to run."
    elif [ "$code" = 0 ]; then
      echo "Still running $after; the newest generation, $newest, waits for a reboot."
    else
      echo "The upgrade failed before activating $newest; still running $after."
    fi
    exit "$code"
  fi
  if [ "${#checks[@]}" = 0 ]; then
    echo "No health check passed before the upgrade, so none is held against it."
    exit "$code"
  fi

  echo "Now running $after. Checking its health:"
  if verify; then
    echo "Healthy after the upgrade."
    exit "$code"
  fi

  echo "Unhealthy after the upgrade: rolling back to $before."
  nix-env -p "$profile" --set "$before"
  "$before/bin/switch-to-configuration" switch || echo "The rollback's switch reported errors."
  if [ "$(readlink -f /run/current-system)" != "$before" ]; then
    # A bootloader that can't be written stops a switch before it activates
    # anything; getting back in matters more
    "$before/bin/switch-to-configuration" test || true
  fi
  if verify; then
    echo "Rolled back; healthy again. The next upgrade tries again until main is fixed."
  else
    echo "Rolled back, but still unhealthy."
  fi
  exit 1
}

case ${1:-} in
begin) begin ;;
finish) finish "$2" ;;
*)
  echo "Usage: upgrade-guard begin | finish <code>" >&2
  exit 64
  ;;
esac
