# Runs drive-sleep.sh ($1) against a fake hdparm, date and /sys/block. Part of
# building any host that imports drives.nix, so CI runs it.
set -euo pipefail
script=$1
work=$(mktemp -d)
mkdir "$work/bin" "$work/run" "$work/dev"
export WORK=$work PATH="$work/bin:$PATH"

fake() {
  { echo "#!$BASH"; cat; } >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}
fake date <<<'[[ "$*" == "+%s" ]] || exit 9; echo "$NOW"'
# A drive's power state is a file, by the name it was called with
fake hdparm <<'FAKE'
[[ $# == 2 ]] || exit 9
power=$WORK/power-${2##*/}
case $1 in
  -C) printf '\n%s:\n drive state is:  %s\n' "$2" "$(cat "$power")" ;;
  -y)
    [[ ! -e "$WORK/broken" ]] || exit 5
    echo "${2##*/}" >>"$WORK/slept"
    echo standby >"$power"
    ;;
  *) exit 9 ;;
esac
FAKE

export DRIVES="one $work/dev/one"$'\n'"two $work/dev/two" IDLE=1200
export RUNTIME_DIRECTORY=$work/run SYS=$work/sys

# drive NAME KERNEL READS WRITES
drive() {
  mkdir -p "$SYS/$2"
  touch "$work/dev/$2"
  ln -sfn "$work/dev/$2" "$work/dev/$1"
  echo "    $3 1 2 3  $4 5 6 7 0 9 10 0 0 0 0 0 0" >"$SYS/$2/stat"
}
power() { echo "$2" >"$work/power-$1"; }

failed=0
# expect WHAT MINUTES [SLEPT]: one run, MINUTES after the start, puts exactly
# the drives in SLEPT to sleep
expect() {
  local got rc=0
  : >"$work/slept"
  NOW=$((1800000000 + $2 * 60)) "$BASH" -euo pipefail "$script" >"$work/out" 2>&1 || rc=$?
  got=$(paste -sd' ' "$work/slept")
  if [[ "$got" == "${3:-}" && $rc == "${rc_wanted:-0}" ]]; then
    echo "ok: $1"
  else
    echo "FAILED: $1: put '$got' to sleep, wanted '${3:-}', exit $rc"
    cat "$work/out"
    failed=1
  fi
}

power one active/idle
power two active/idle
drive one sda 100 200
drive two sdb 100 200
expect "first sight" 0
drive two sdb 101 200
expect "not idle long enough; the other one reads" 5
expect "just short of it" 19
expect "one is idle, the other isn't yet" 20 one
expect "the other, 20 minutes after its read" 25 two
expect "both asleep" 60
power one active/idle
expect "woken without I/O, by a SMART reading" 65 one
power one unknown
expect "a state hdparm can't tell counts as awake" 70 one
drive one sda 100 201
power one active/idle
expect "woken by a write" 75
expect "still within 20 minutes" 94
expect "idle again" 95 one
rm "$work/dev/one"
expect "unplugged" 100
[[ ! -e "$work/run/one" ]] || { echo "FAILED: kept its state"; failed=1; }
drive one sdc 100 201
power one active/idle
expect "back under another name" 105
expect "counted from then" 124
expect "idle" 125 one
drive one sdd 100 201
power one active/idle
expect "another name again, without a run in between" 126
expect "counted from then" 145
expect "idle" 146 one
power one active/idle
power two active/idle
touch "$work/broken"
rc_wanted=1 expect "hdparm fails" 170
rm "$work/broken"
expect "tried again the next time" 175 "one two"

exit $failed
