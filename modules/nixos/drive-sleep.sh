# Puts drives to sleep that nothing has read or written for IDLE seconds
# (drives.nix). Run often: it compares each drive's I/O counters with the last
# run's. SMART readings don't count as I/O, so a drive woken by one goes back
# to sleep on the next run. drive-sleep-test.sh covers it.

: "${DRIVES:?}" "${IDLE:?}" "${RUNTIME_DIRECTORY:?}"
SYS="${SYS:-/sys/block}"

# check NAME DEVICE. Its caller tests the result, which turns errexit off in
# here, so everything that can fail says what happens then.
check() {
  local name=$1 device=$2 state="$RUNTIME_DIRECTORY/$1" kernel now reads writes _
  if ! kernel=$(readlink -e "$device"); then
    # Unplugged, or the enclosure is off
    echo "$name: not here"
    rm -f "$state"
    return 0
  fi
  kernel=${kernel##*/}
  # reads completed, 3 more, writes completed, 3 more, in flight
  read -r reads _ _ _ writes _ _ _ _ <"$SYS/$kernel/stat" || return 1
  now=$(date +%s)

  local seen="$kernel $reads $writes" before="" since=$now
  if [[ -s "$state" ]]; then
    { read -r before && read -r since; } <"$state" || return 1
  fi
  if [[ "$seen" != "$before" ]]; then
    printf '%s\n' "$seen" "$now" >"$state.tmp" && mv "$state.tmp" "$state"
    return
  fi
  if ((now - since < IDLE)); then return 0; fi

  if hdparm -C "$device" | grep -qE 'standby|sleeping'; then return 0; fi
  echo "$name: idle for $(((now - since) / 60)) minutes, going to sleep"
  hdparm -y "$device" >/dev/null
}

failed=0
# One "name device" per line
while read -r name device; do
  [[ -n "$name" ]] || continue
  check "$name" "$device" || failed=1
done <<<"$DRIVES"
exit "$failed"
