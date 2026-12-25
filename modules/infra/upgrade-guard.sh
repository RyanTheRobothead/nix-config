# upgrade-guard -- wraps nixos-upgrade's script (modules/infra/upgrade-health.nix):
#   begin          record the running system and which health checks pass
#   finish <code>  after the upgrade, which exited with <code>: if the system
#                  changed and one of those checks now fails, go back
#
# Runs as root in nixos-upgrade.service. STATE, TIMEOUT and INTERVAL are
# injected above this file.

profile=/nix/var/nix/profiles/system
before= # the system to go back to; set by finish

begin() {
  local report rc deadline
  mkdir -p "$STATE" "$(dirname "$REJECTED")"
  readlink -f /run/current-system >"$STATE/system"
  # Someone has moved the host on by hand since the rollback
  if [ -e "$REJECTED" ] && [ "$(<"$REJECTED")" != "$(<"$STATE/system")" ]; then
    rm "$REJECTED"
  fi

  deadline=$(($(date +%s) + SETTLE))
  while true; do
    rc=0
    report=$(upgrade-health) || rc=$?
    if [ "$rc" = 0 ] || [ "$(date +%s)" -ge "$deadline" ]; then break; fi
    sleep "$INTERVAL"
  done
  echo "Health before the upgrade:"
  echo "$report"
  # A check that fails now can't cause a rollback later. Each is kept with
  # what it asks for, as --list prints it.
  upgrade-health --list |
    awk 'NR == FNR { if ($1 == "ok") ok[$2] = 1; next } $1 in ok' <(echo "$report") - >"$STATE/checks"
}

# The recorded checks that the new system still defines the same way
still_wanted() {
  local new=/run/current-system/sw/bin/upgrade-health list
  if [ -x "$new" ] && list=$("$new" --list) && [ -n "$list" ]; then
    { grep -Fx -f <(echo "$list") "$STATE/checks" || true; } | cut -d' ' -f1
  else
    cut -d' ' -f1 "$STATE/checks"
  fi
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

reset_profile() {
  nix-env -p "$profile" --set "$before" ||
    echo "COULDN'T RESET THE SYSTEM PROFILE: it still names $(readlink -f "$profile")."
}

finish() {
  local code=$1 after newest
  before=$(<"$STATE/system")
  after=$(readlink -f /run/current-system)
  if [ "$after" = "$before" ]; then
    newest=$(readlink -f "$profile")
    if [ "$newest" = "$after" ]; then
      if [ "$code" = 0 ]; then
        echo "Nothing new to run."
        # Main is what runs here again (a revert, say)
        rm -f "$REJECTED"
      else
        echo "The upgrade failed before installing anything."
      fi
    elif [ -e "$REJECTED" ]; then
      echo "Not rebooting into $newest: the last upgrade was rolled back, and nothing has"
      echo "held up since. Fix main, then deploy by hand (just deploy) and reboot."
      shutdown -c || true
      reset_profile
      "$before/bin/switch-to-configuration" boot || echo "THE NEXT REBOOT MAY START $newest."
      exit 1
    elif [ "$code" = 0 ]; then
      echo "Still running $after; the newest generation, $newest, waits for a reboot."
    else
      echo "The upgrade failed before activating $newest; still running $after."
    fi
    exit "$code"
  fi
  mapfile -t checks < <(still_wanted)
  if [ "${#checks[@]}" = 0 ]; then
    echo "No health check that passed before still applies, so none is held against it."
    exit "$code"
  fi

  echo "Now running $after. Checking its health:"
  if verify; then
    echo "Healthy after the upgrade."
    rm -f "$REJECTED"
    exit "$code"
  fi

  echo "Unhealthy after the upgrade: rolling back to $before."
  # Nothing here may stop the switch back: not a full disk, nor a Nix database
  # the new system's Nix has moved on
  echo "$before" >"$REJECTED" || echo "Couldn't record the rollback; a new kernel's reboot won't be refused."
  reset_profile
  "$before/bin/switch-to-configuration" switch || echo "The rollback's switch reported errors."
  if [ "$(readlink -f /run/current-system)" != "$before" ]; then
    # A bootloader that can't be written stops a switch before it activates
    # anything; getting back in matters more
    "$before/bin/switch-to-configuration" test || true
    echo "THE NEXT REBOOT MAY START $after: the boot loader wasn't updated."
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
