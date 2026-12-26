# Posts to ntfy's `alerts` topic when a filesystem runs low (low-disk.nix):
# when it drops below THRESHOLD, daily while it stays there, and once when it
# recovers. Below FLOOR it alerts even in the weekly quiet window. Sizes are
# in bytes. low-disk-test.sh covers it.

: "${MOUNT:?}" "${THRESHOLD:?}" "${FLOOR:?}" "${NTFY_URL:?}" "${RUNTIME_DIRECTORY:?}"
: "${CREDENTIALS_DIRECTORY:?}" "${QUIET_DAY:?}" "${QUIET_FROM:?}" "${QUIET_UNTIL:?}"

# "<low|floor> <time of the last alert>", or no file when there's room
STATE="$RUNTIME_DIRECTORY/state"
# Just under a day, so an hourly run a second early doesn't skip to the next
REMIND_AFTER=$((24 * 3600 - 1800))
# Recovered means some way above the threshold, so hovering there isn't news
RECOVERED=$((THRESHOLD + THRESHOLD / 20))

gb() { echo "$(($1 / 1000000000)) GB"; }

# post PRIORITY TITLE BODY. The token goes to curl as a header file, not an
# argument, so it stays out of /proc/*/cmdline.
post() {
  jq -n --argjson p "$1" --arg t "$2" --arg m "$3" \
    '{topic: "alerts", priority: $p, title: $t, message: $m, tags: ["floppy_disk"]}' |
    curl -fsS --max-time 30 -H 'Content-Type: application/json' -H 'User-Agent: low-disk' \
      -H @<(printf 'Authorization: Bearer %s' "$(cat "$CREDENTIALS_DIRECTORY/ntfy-token")") \
      --data-binary @- "$NTFY_URL" >/dev/null
}

remember() {
  echo "$1 $2" >"$STATE.tmp"
  mv "$STATE.tmp" "$STATE"
}

# What an ordinary process can still write: ext4 keeps some free space for root
read -r blocks size < <(stat -f -c '%a %S' "$MOUNT")
available=$((blocks * size))
read -r now day time < <(date '+%s %a %H:%M')

before=none alerted=0
if [[ -s "$STATE" ]]; then
  read -r before alerted <"$STATE"
fi

host=$(uname -n)
echo "$MOUNT has $(gb "$available") available (alert below $(gb "$THRESHOLD"))"

# Up from the floor, however far: dropping back there is news again
if [[ "$before" == floor ]] && ((available >= FLOOR)); then
  remember low "$alerted"
fi

if ((available < FLOOR)); then
  if [[ "$before" != floor ]] || ((now - alerted >= REMIND_AFTER)); then
    post 5 "$host: $MOUNT is almost full" \
      "Only $(gb "$available") available. Services fail when it runs out."
    remember floor "$now"
  fi
elif ((available < THRESHOLD)); then
  if [[ "$day" == "$QUIET_DAY" && ! "$time" < "$QUIET_FROM" && "$time" < "$QUIET_UNTIL" ]]; then
    echo "In the quiet window: no alert"
  elif [[ "$before" == none ]] || ((now - alerted >= REMIND_AFTER)); then
    post 4 "$host: $MOUNT is low on space" \
      "$(gb "$available") available, under the $(gb "$THRESHOLD") the Saturday 03:30 backup needs to run safely."
    remember low "$now"
  fi
elif [[ "$before" != none ]] && ((available >= RECOVERED)); then
  post 3 "$host: $MOUNT has room again" "$(gb "$available") available."
  rm "$STATE"
fi
