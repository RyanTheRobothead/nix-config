# Runs low-disk.sh ($1) against fake stat, date and curl. Part of building
# any host that imports low-disk.nix, so CI runs it.
set -euo pipefail
script=$1
work=$(mktemp -d)
mkdir "$work/bin" "$work/run" "$work/creds"
echo secret >"$work/creds/ntfy-token"
export WORK=$work PATH="$work/bin:$PATH"

fake() {
  { echo "#!$BASH"; cat; } >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}
# Each fake accepts only the call it stands for: %a, not %f, which counts
# the space ext4 keeps for root, and local time, not UTC
fake stat <<<'[[ "$*" == "-f -c %a %S /" ]] || exit 9; echo "$((AVAILABLE * 1000000)) 1000"'
fake date <<<'[[ "$*" == "+%s %a %H:%M" ]] || exit 9; echo "$NOW"'
fake curl <<'FAKE'
[[ ! -e "$WORK/offline" ]] || exit 7
[[ " $* " != *secret* ]] || { echo "token in arguments" >&2; exit 1; }
[[ "$1" == -f* && "${*: -1}" == "$NTFY_URL" ]] || { echo "wrong call: $*" >&2; exit 1; }
tokens=0
for arg; do
  if [[ "$arg" == @/* && "$(cat "${arg#@}")" == "Authorization: Bearer secret" ]]; then
    tokens=$((tokens + 1))
  fi
done
((tokens == 1)) || { echo "no token" >&2; exit 1; }
jq -r '"\(.topic) \(.priority) \(.title)"' >>"$WORK/posts"
FAKE

export MOUNT=/ THRESHOLD=200000000000 FLOOR=20000000000 NTFY_URL=http://ntfy.invalid
export RUNTIME_DIRECTORY=$work/run CREDENTIALS_DIRECTORY=$work/creds
export QUIET_DAY=Sat QUIET_FROM=03:25 QUIET_UNTIL=05:30

failed=0
# expect WHAT HOURS "DAY TIME" AVAILABLE_GB [PRIORITY]: one run, HOURS after
# the start, posts once with PRIORITY, or not at all without one
expect() {
  local what=$1 got rc=0
  : >"$work/posts"
  NOW="$((1800000000 + $2 * 3600)) $3" AVAILABLE=$4 \
    "$BASH" -euo pipefail "$script" >"$work/out" 2>&1 || rc=$?
  got=$(cut -d' ' -f1,2 "$work/posts" | paste -sd,)
  if [[ "$got" == "${5:+alerts $5}" && $rc == "${rc_wanted:-0}" ]]; then
    echo "ok: $what"
  else
    echo "FAILED: $what: posted '$got', exit $rc"
    cat "$work/out"
    failed=1
  fi
}

expect "plenty of room" 0 "Mon 10:00" 300
expect "at the threshold" 1 "Mon 11:00" 200
expect "drops below it" 2 "Mon 12:00" 199 4
expect "still low an hour later" 3 "Mon 13:00" 199
expect "and 20 hours later" 22 "Tue 08:00" 199
expect "still low a day later" 26 "Tue 12:00" 150 4
expect "just above the threshold isn't recovered" 27 "Tue 13:00" 205
expect "nor news when it drops again" 28 "Tue 14:00" 199
expect "recovers" 29 "Tue 15:00" 210 3
expect "recovers only once" 30 "Tue 16:00" 210

expect "just before the window" 40 "Sat 03:24" 150 4
expect "recovers in the window" 41 "Sat 04:00" 300 3
expect "low as the window starts" 42 "Sat 03:25" 150
expect "low at its last minute" 43 "Sat 05:29" 150
expect "low as it ends" 44 "Sat 05:30" 150 4
expect "a daily reminder waits for the window to end" 69 "Sat 04:00" 150
expect "then comes" 70 "Sat 06:00" 150 4
expect "room again" 71 "Sat 07:00" 300 3
expect "the same hours on another day" 72 "Sun 04:00" 150 4
expect "room again" 73 "Sun 05:00" 300 3

expect "below the floor in the window" 80 "Sat 04:00" 19 5
expect "still there an hour later" 81 "Sat 05:00" 0
expect "above the floor, still in the window" 82 "Sat 05:10" 150
expect "back below the floor" 83 "Sat 05:20" 5 5
expect "still there a day later" 107 "Sun 05:20" 5 5
expect "above the floor, still low" 108 "Sun 06:00" 150
expect "room again" 109 "Sun 07:00" 300 3
expect "low" 110 "Sun 08:00" 100 4
expect "from low to the floor" 111 "Sun 09:00" 10 5
expect "room again" 112 "Sun 10:00" 300 3
expect "below the floor" 113 "Sun 11:00" 10 5
expect "up past the threshold, not recovered" 114 "Sun 12:00" 205
expect "back below the floor" 115 "Sun 13:00" 10 5
expect "room again" 116 "Sun 14:00" 300 3

touch "$work/offline"
rc_wanted=7 expect "ntfy unreachable fails the run" 120 "Mon 10:00" 100
rm "$work/offline"
expect "and the next run tries again" 121 "Mon 11:00" 100 4
touch "$work/offline"
rc_wanted=7 expect "so does a failed recovery message" 122 "Mon 12:00" 300
rm "$work/offline"
expect "which is tried again too" 123 "Mon 13:00" 300 3

exit $failed
