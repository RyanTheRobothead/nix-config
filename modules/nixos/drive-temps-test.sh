# Runs drive-temps.sh ($1) against fake smartctl, date and curl. Part of
# building any host that imports drives.nix, so CI runs it.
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
# Each fake accepts only the call it stands for. A temperature of "asleep" or
# "broken" gives what smartctl prints then; it exits 64 when the drive has old
# errors logged, as two of Aegis's do. "asleep:40" is asleep and can still say
# it is at 40; plain "asleep" can't. Only a sleeping drive may be asked that way.
fake smartctl <<'FAKE'
if [[ "$1 $2" == "--json --log=scttempsts" && $# == 3 ]]; then
  value=$(cat "$WORK/temp/${3#/}")
  case $value in
    asleep:*) echo "{\"temperature\": {\"current\": ${value#asleep:}}}"; exit 0 ;;
    asleep) echo '{"smartctl": {"messages": [{"string": "Read SCT Status failed"}]}}'; exit 4 ;;
    *) echo "asked an awake drive for its SCT status" >>"$WORK/posts"; exit 1 ;;
  esac
fi
[[ "$1 $2 $3" == "--nocheck=standby --json --attributes" && $# == 4 ]] || exit 1
value=$(cat "$WORK/temp/${4#/}")
case $value in
  asleep*) echo '{"smartctl": {"messages": [{"string": "Device is in STANDBY mode, exit(2)"}]}}'; exit 2 ;;
  # What it prints when asking for the power state fails
  confused) echo '{"smartctl": {"messages": [{"string": "Device is in SLEEP mode, exit(2)"}]}}'; exit 2 ;;
  broken) echo '{"smartctl": {"messages": [{"string": "Smartctl open device failed"}]}}'; exit 2 ;;
  garbage) echo 'not json'; exit 1 ;;
  *) echo "{\"temperature\": {\"current\": $value}}"; exit 64 ;;
esac
FAKE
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
jq -r '"\(.topic)/\(.priority)/\(.title | split(" ")[1])"' >>"$WORK/posts"
FAKE

mkdir "$work/temp"
export DRIVES=$'one /1\ntwo /2\n' LIMIT=60 URGENT=65 COOL=55 NTFY_URL=http://ntfy.invalid
export RUNTIME_DIRECTORY=$work/run CREDENTIALS_DIRECTORY=$work/creds

failed=0
# expect WHAT MINUTES ONE TWO [POSTS]: one run, MINUTES after the start, with
# the drives at those temperatures, makes exactly POSTS ("4/one 3/two")
expect() {
  local what=$1 got rc=0 want
  : >"$work/posts"
  echo "$3" >"$work/temp/1"
  echo "$4" >"$work/temp/2"
  NOW=$((1800000000 + $2 * 60)) "$BASH" -euo pipefail "$script" >"$work/out" 2>&1 || rc=$?
  got=$(paste -sd' ' "$work/posts")
  want=$(for p in ${5:-}; do echo "alerts/$p"; done | paste -sd' ')
  if [[ "$got" == "$want" && $rc == "${rc_wanted:-0}" ]]; then
    echo "ok: $what"
  else
    echo "FAILED: $what: posted '$got', wanted '$want', exit $rc"
    cat "$work/out"
    failed=1
  fi
}

expect "cool" 0 50 40
expect "just under the limit" 15 59 40
expect "at the limit once" 30 60 40
expect "back under it" 45 59 40
expect "at the limit once more: not in a row" 60 60 40
expect "twice in a row" 75 60 40 4/one
expect "still hot" 90 62 40
expect "almost a day later" 1490 62 40
expect "a day later" 1515 62 40 4/one
expect "under the limit isn't cool yet" 1530 55 40
expect "nor news when hot again" 1545 61 40
expect "still" 1560 61 40
expect "cool" 1575 54 40 3/one
expect "cool only once" 1590 54 40

expect "urgent at once" 1600 65 40 5/one
expect "still urgent" 1615 70 40
expect "a day later" 3040 63 40 4/one
expect "cool" 3044 50 40 3/one
expect "urgent" 3048 66 40 5/one
expect "hovering around urgent" 3055 64 40
expect "isn't news" 3070 65 40
expect "under the limit, not cool" 3085 57 40
expect "urgent again" 3100 66 40 5/one
expect "cool" 3115 50 40 3/one
expect "hot, first reading" 3130 61 40
expect "urgent on the second" 3145 66 40 5/one
expect "cool" 3160 50 40 3/one

expect "both, each on its own" 3200 66 60 5/one
expect "the second one's second reading" 3215 66 60 4/two
expect "one falls asleep, still counted as hot" 3230 asleep 60
expect "and wakes up cool" 3245 40 60 3/one
expect "the other cools" 3260 40 50 3/two
expect "hot, first reading" 3275 60 40
expect "asleep between readings" 3290 asleep 40
expect "hot again when it wakes" 3305 60 40 4/one
expect "cool" 3320 40 40 3/one

expect "hot, first reading" 3335 60 40
expect "asleep and still hot: the second" 3340 asleep:60 40 4/one
expect "asleep, not cool yet" 3345 asleep:55 40
expect "cools while asleep" 3350 asleep:41 40 3/one
expect "cool only once" 3355 asleep:38 40
logged() {
  if grep -qxF "$1" "$work/out"; then echo "ok: logs '$1'"; else
    echo "FAILED: didn't log '$1'"
    cat "$work/out"
    failed=1
  fi
}
logged "one: 38 C, asleep"
logged "two: 40 C"
expect "asleep, and doesn't answer" 3360 asleep 40
logged "one: asleep, no temperature"

rc_wanted=1 expect "an unreadable drive fails the run, not the others" 3400 broken 70 5/two
rc_wanted=1 expect "so does nonsense" 3415 garbage 40 3/two
rc_wanted=1 expect "and an unknown power state" 3420 confused 40
touch "$work/offline"
rc_wanted=1 expect "ntfy unreachable" 3430 70 40
rm "$work/offline"
expect "tried again the next time" 3445 70 40 5/one
touch "$work/offline"
rc_wanted=1 expect "a failed all-clear" 3460 40 40
rm "$work/offline"
expect "tried again too" 3475 40 40 3/one

exit $failed
