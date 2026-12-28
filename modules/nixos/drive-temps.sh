# Posts to ntfy's `alerts` topic when a drive runs hot (drives.nix): at
# LIMIT on two readings in a row, at URGENT at once, daily while it lasts, and
# once when it is back under COOL. Sleeping drives are read without waking them.
# Temperatures are in Celsius. drive-temps-test.sh covers it.

: "${DRIVES:?}" "${LIMIT:?}" "${URGENT:?}" "${COOL:?}" "${NTFY_URL:?}"
: "${RUNTIME_DIRECTORY:?}" "${CREDENTIALS_DIRECTORY:?}"

# Just under a day, so a run a second early doesn't skip to the next
REMIND_AFTER=$((24 * 3600 - 450))

# post PRIORITY TITLE BODY. The token goes to curl as a header file, not an
# argument, so it stays out of /proc/*/cmdline.
post() {
  jq -n --argjson p "$1" --arg t "$2" --arg m "$3" \
    '{topic: "alerts", priority: $p, title: $t, message: $m, tags: ["thermometer"]}' |
    curl -fsS --max-time 30 -H 'Content-Type: application/json' -H 'User-Agent: drive-temps' \
      -H @<(printf 'Authorization: Bearer %s' "$(cat "$CREDENTIALS_DIRECTORY/ntfy-token")") \
      --data-binary @- "$NTFY_URL" >/dev/null
}

# check NAME DEVICE. Its caller tests the result, which turns errexit off in
# here, so everything that can fail says what happens then.
check() {
  local name=$1 device=$2 json celsius now asleep=""
  local state="$RUNTIME_DIRECTORY/$name"
  # Its exit status mixes "asleep" with old entries in the drive's error log,
  # so go by the output
  json=$(smartctl --nocheck=standby --json --attributes "$device") || true
  celsius=$(jq -r '.temperature.current // empty' <<<"$json") || celsius=
  if [[ ! "$celsius" =~ ^[0-9]+$ ]]; then
    # Not SLEEP: smartctl also says that when asking for the state fails
    if ! grep -q STANDBY <<<"$json"; then
      echo "$name: can't read a temperature from $device" >&2
      return 1
    fi
    # Unlike the attributes, a drive's SCT status can be read without waking
    # it. That is up to the drive: Aegis's two that sleep both allow it.
    asleep=", asleep"
    json=$(smartctl --json --log=scttempsts "$device") || true
    celsius=$(jq -r '.temperature.current // empty' <<<"$json") || celsius=
    if [[ ! "$celsius" =~ ^[0-9]+$ ]]; then
      echo "$name: asleep, no temperature"
      return 0
    fi
  fi
  echo "$name: $celsius C$asleep"

  # none, hot or urgent; when it last alerted; readings in a row at LIMIT
  local before=none alerted=0 streak=0
  if [[ -s "$state" ]]; then
    read -r before alerted streak <"$state" || return 1
  fi
  now=$(date +%s)
  if ((celsius >= LIMIT)); then streak=$((streak + 1)); else streak=0; fi
  # Urgent again is news only after getting back under LIMIT, so hovering
  # around URGENT isn't
  if [[ "$before" == urgent ]] && ((celsius < LIMIT)); then before=hot; fi

  if ((celsius >= URGENT)); then
    if [[ "$before" != urgent ]] || ((now - alerted >= REMIND_AFTER)); then
      post 5 "$HOST: $name is at $celsius °C" \
        "Far past the $LIMIT °C limit. Check the enclosure's fan, or shut it down." || return 1
      before=urgent alerted=$now
    fi
  elif ((celsius >= LIMIT)); then
    if { [[ "$before" == none ]] && ((streak >= 2)); } ||
      { [[ "$before" != none ]] && ((now - alerted >= REMIND_AFTER)); }; then
      post 4 "$HOST: $name is at $celsius °C" "At or over the $LIMIT °C limit." || return 1
      before=hot alerted=$now
    fi
  elif [[ "$before" != none ]] && ((celsius < COOL)); then
    post 3 "$HOST: $name has cooled down" "It is at $celsius °C." || return 1
    before=none
  fi

  echo "$before $alerted $streak" >"$state.tmp" && mv "$state.tmp" "$state"
}

HOST=$(uname -n)
failed=0
# One "name device" per line
while read -r name device; do
  [[ -n "$name" ]] || continue
  check "$name" "$device" || failed=1
done <<<"$DRIVES"
exit "$failed"
