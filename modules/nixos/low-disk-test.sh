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
# the space ext4 keeps for root
fake stat <<<'[[ "$*" == "-f -c %a %S /" ]] || exit 9; echo "$((AVAILABLE * 1000000)) 1000"'
fake date <<<'[[ "$*" == "+%s" ]] || exit 9; echo "$NOW"'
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

failed=0
# expect WHAT HOURS AVAILABLE_GB [PRIORITY]: one run, HOURS after
# the start, posts once with PRIORITY, or not at all without one
expect() {
  local what=$1 got rc=0
  : >"$work/posts"
  NOW="$((1800000000 + $2 * 3600))" AVAILABLE=$3 \
    "$BASH" -euo pipefail "$script" >"$work/out" 2>&1 || rc=$?
  got=$(cut -d' ' -f1,2 "$work/posts" | paste -sd,)
  if [[ "$got" == "${4:+alerts $4}" && $rc == "${rc_wanted:-0}" ]]; then
    echo "ok: $what"
  else
    echo "FAILED: $what: posted '$got', exit $rc"
    cat "$work/out"
    failed=1
  fi
}

expect "plenty of room" 0 300
expect "at the threshold" 1 200
expect "drops below it" 2 199 4
expect "still low an hour later" 3 199
expect "and 20 hours later" 22 199
expect "still low a day later" 26 150 4
expect "just above the threshold isn't recovered" 27 205
expect "nor news when it drops again" 28 199
expect "recovers" 29 210 3
expect "recovers only once" 30 210

expect "straight below the floor" 80 19 5
expect "still there an hour later" 81 0
expect "above the floor, still low" 82 150
expect "back below the floor" 83 5 5
expect "still there a day later" 107 5 5
expect "above the floor, still low" 108 150
expect "room again" 109 300 3
expect "low" 110 100 4
expect "from low to the floor" 111 10 5
expect "room again" 112 300 3
expect "below the floor" 113 10 5
expect "up past the threshold, not recovered" 114 205
expect "back below the floor" 115 10 5
expect "room again" 116 300 3

touch "$work/offline"
rc_wanted=7 expect "ntfy unreachable fails the run" 120 100
rm "$work/offline"
expect "and the next run tries again" 121 100 4
touch "$work/offline"
rc_wanted=7 expect "so does a failed recovery message" 122 300
rm "$work/offline"
expect "which is tried again too" 123 300 3

exit $failed
