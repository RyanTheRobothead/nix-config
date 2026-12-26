# Runs aegis-data.sh ($1) with the real restic. Two local repositories stand
# in for B2 and the enclosure, and docker, curl and mountpoint are fakes. Part
# of building any host that imports aegis-data.nix, so CI runs it.
set -euo pipefail
script=$1
work=$(mktemp -d)
mkdir "$work"/{bin,state,run,creds,data,enclosure,containers,cache}
echo secret >"$work/creds/ntfy-token"
REAL_RESTIC=$(command -v restic)
export WORK=$work REAL_RESTIC PATH="$work/bin:$PATH"

fake() {
  { echo "#!$BASH"; cat; } >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}
fake mountpoint <<<'[[ "$*" == "-q $WORK/enclosure" && ! -e "$WORK/unmounted" ]]'
fake curl <<'FAKE'
[[ ! -e "$WORK/offline" ]] || exit 7
[[ " $* " != *secret* ]] || { echo "token in arguments" >&2; exit 1; }
[[ "$1" == -f* && "${*: -1}" == "$NTFY_URL" ]] || { echo "wrong call: $*" >&2; exit 1; }
tokens=0
for arg; do
  if [[ "$arg" == @/dev/fd/* && "$(cat "${arg#@}")" == "Authorization: Bearer secret" ]]; then
    tokens=$((tokens + 1))
  elif [[ "$arg" == @/* && "$arg" != @/dev/fd/* ]]; then
    body=${arg#@}
  fi
done
((tokens == 1)) || { echo "no token" >&2; exit 1; }
jq -r '"\(.topic)/\(.priority)" + if .message | test("Sent late") then "/late" else "" end' "$body" >>"$WORK/posts"
FAKE
# containers/NAME holds "up" or "down". Everything that happens goes in events.
fake docker <<'FAKE'
[[ ! -e "$WORK/docker-down" ]] || exit 1
cd "$WORK/containers"
case $1 in
  ps) [[ "$*" == "ps --filter label=stop=true --format {{.Names}}" ]] || exit 9; grep -lx up -- * || true ;;
  info) ;;
  inspect) [[ -e "$2" ]] ;;
  stop | start)
    action=$1; shift
    echo "$action $*" >>"$WORK/events"
    for name; do
      [[ -e "$name" && ! -e "$WORK/stuck-$action-$name" ]] || exit 1
      if [[ $action == stop ]]; then echo down >"$name"; else echo up >"$name"; fi
    done ;;
  *) exit 9 ;;
esac
FAKE
# The real one, unless B2 is told to misbehave. B2 fails for good with "down",
# hangs with "hang", and "final-" limits either to the second backup.
fake restic <<'FAKE'
args=" $* "
where=local
[[ "$args" != *"$WORK/b2"* ]] || where=b2
kind=other
[[ "$args" != *" backup --tag aegis-data-live "* ]] || kind=warm
[[ "$args" != *" backup --tag aegis-data "* ]] || kind=final
if [[ $kind != other ]]; then
  echo "backup $where $kind, running: $(cat "$WORK"/containers/* | grep -cx up || true)" >>"$WORK/events"
fi
mode=$(cat "$WORK/b2-mode" 2>/dev/null || true)
if [[ $where == b2 && ( "$mode" != final-* || $kind == final ) ]]; then
  case ${mode#final-} in
    down) exit 1 ;;
    hang) exec sleep 300 ;;
  esac
fi
if [[ -e "$WORK/skip-files" && $kind == final ]]; then
  "$REAL_RESTIC" "$@" || exit
  exit 3
fi
exec "$REAL_RESTIC" "$@"
FAKE

export DATA=$work/data B2=$work/b2 LOCAL=$work/enclosure/repo LOCAL_MOUNT=$work/enclosure
export STATE_DIRECTORY=$work/state RUNTIME_DIRECTORY=$work/run CREDENTIALS_DIRECTORY=$work/creds
export NTFY_URL=http://ntfy.invalid STOP_LABEL=stop=true STOP_LAST="db broker"
export KEEP="--keep-daily 7 --keep-weekly 4" WARM_LIMIT=10s B2_LIMIT=10s LOCAL_LIMIT=60s RETRY_DELAY=0
export RESTIC_PASSWORD_FILE=$work/password RESTIC_CACHE_DIR=$work/cache
echo password >"$RESTIC_PASSWORD_FILE"
"$REAL_RESTIC" -q -r "$B2" init

failed=0
problem() { echo "FAILED: $what: $*"; bad=1; failed=1; }
# scenario WHAT: fresh containers, new data, everything working
scenario() {
  what=$1 bad=0
  rm -f "$work"/{b2-mode,offline,unmounted,docker-down,skip-files} "$work"/stuck-*
  local name
  for name in db broker web app; do echo up >"$work/containers/$name"; done
  : >"$work/events"
  : >"$work/posts"
  date +%N >>"$work/data/file"
}
# does COMMAND STATUS [POSTS]
does() {
  local rc=0 got
  : >"$work/posts"
  "$BASH" -euo pipefail "$script" "$1" >"$work/out" 2>&1 || rc=$?
  got=$(paste -sd' ' "$work/posts")
  [[ $rc == "$2" ]] || problem "$1 exited $rc, not $2"
  [[ "$got" == "${3:-}" ]] || problem "$1 posted '$got', not '${3:-}'"
  ((bad == 0)) || cat "$work/out"
}
# happened LINE...: exactly these events
happened() {
  local got want
  got=$(cat "$work/events") want=$(printf '%s\n' "$@")
  [[ "$got" == "$want" ]] || problem "events:"$'\n'"$got"$'\n'"wanted:"$'\n'"$want"
}
all_up() { [[ -z "$(grep -Lx up "$work"/containers/*)" ]] || problem "containers down"; }
snapshots() { "$REAL_RESTIC" -r "$1" snapshots --tag aegis-data --json | jq length; }
# have B2_COUNT LOCAL_COUNT, consistent snapshots in each
have() {
  local got
  got="$(snapshots "$B2") $([[ -e "$LOCAL/config" ]] && snapshots "$LOCAL" || echo 0)"
  [[ "$got" == "$1 $2" ]] || problem "B2 and local have $got consistent snapshots, not $1 $2"
}
# The newest consistent snapshot in $1 is the data as it is now
newest_is_current() {
  "$REAL_RESTIC" -r "$1" dump --tag aegis-data latest "$DATA/file" | cmp -s - "$DATA/file" ||
    problem "the newest snapshot in ${1##*/} isn't current"
}
ok() { ((bad)) || echo "ok: $what"; }
STOP=("stop app web" "stop broker db")
START=("start broker" "start db" "start app" "start web")

scenario "the first run, and seeding the local repository"
does check 0 alerts/4
does run 0
happened "backup b2 warm, running: 4" "${STOP[@]}" "backup b2 final, running: 0" "${START[@]}"
have 1 0
does sync 0
have 1 1
newest_is_current "$LOCAL"
does check 0
[[ -z "$(ls "$STATE_DIRECTORY" | grep -E 'pending|stopped' || true)" ]] || problem "state left behind"
[[ "$("$REAL_RESTIC" -r "$B2" cat config | jq -r .chunker_polynomial)" == "$("$REAL_RESTIC" -r "$LOCAL" cat config | jq -r .chunker_polynomial)" ]] ||
  problem "the repositories chunk differently"
all_up; ok

scenario "B2 is down from the start"
echo down >"$work/b2-mode"
does run 0 alerts/3
happened "backup b2 warm, running: 4" "backup local warm, running: 4" "${STOP[@]}" \
  "backup local final, running: 0" "${START[@]}"
newest_is_current "$LOCAL"
does sync 0
[[ -e "$STATE_DIRECTORY/pending-b2" ]] || problem "nothing pending"
does check 0
echo $(($(date +%s) - 90000)) >"$STATE_DIRECTORY/pending-b2"
does check 0 alerts/4
rm "$work/b2-mode"
does sync 0 alerts/2
newest_is_current "$B2"
does sync 0
does check 0
all_up; ok

scenario "B2 hangs from the start"
echo hang >"$work/b2-mode"
does run 0 alerts/3
newest_is_current "$LOCAL"
rm "$work/b2-mode"
does sync 0 alerts/2
newest_is_current "$B2"
all_up; ok

for mode in down hang; do
  scenario "B2 goes $mode while the containers are stopped"
  echo "final-$mode" >"$work/b2-mode"
  does run 0 alerts/3
  happened "backup b2 warm, running: 4" "${STOP[@]}" "backup b2 final, running: 0" \
    "backup local final, running: 0" "${START[@]}"
  newest_is_current "$LOCAL"
  rm "$work/b2-mode"
  does sync 0 alerts/2
  newest_is_current "$B2"
  all_up; ok
done

scenario "no internet: B2 and ntfy both gone, alerts come later"
echo down >"$work/b2-mode"
touch "$work/offline"
does run 0
rm "$work/b2-mode" "$work/offline"
does sync 0 "alerts/3/late alerts/2"
does sync 0
all_up; ok

scenario "the enclosure is off, B2 works"
touch "$work/unmounted"
does run 0
newest_is_current "$B2"
does sync 0
[[ -e "$STATE_DIRECTORY/pending-local" ]] || problem "nothing pending"
rm "$work/unmounted"
does sync 0
newest_is_current "$LOCAL"
all_up; ok

scenario "neither works: nothing is stopped"
touch "$work/unmounted"
echo down >"$work/b2-mode"
does run 1
happened "backup b2 warm, running: 4"
does failed 0 alerts/5
all_up; ok

scenario "B2 fails during the stop, and the enclosure is off"
touch "$work/unmounted"
echo final-down >"$work/b2-mode"
does run 1
happened "backup b2 warm, running: 4" "${STOP[@]}" "backup b2 final, running: 0" "${START[@]}"
all_up; ok

scenario "restic couldn't read some files"
touch "$work/skip-files"
does run 0 alerts/3
newest_is_current "$B2"
all_up; ok

scenario "a container that won't stop: no backup that claims to be consistent"
touch "$work/stuck-stop-web"
does run 1
! grep -q final "$work/events" || problem "backed up anyway"
# systemd runs this next, whatever happened (ExecStopPost)
does start 0
all_up; ok

scenario "docker doesn't answer"
touch "$work/docker-down"
does run 1
[[ ! -e "$STATE_DIRECTORY/stopped" ]] || problem "left a list of stopped containers"
rm "$work/docker-down"
all_up; ok

scenario "killed while the containers are stopped"
echo final-hang >"$work/b2-mode"
B2_LIMIT=300s setsid "$BASH" -euo pipefail "$script" run >"$work/out" 2>&1 &
pid=$!
until grep -q "b2 final" "$work/events"; do sleep 0.1; done
: >"$work/events"
does start 0
[[ ! -s "$work/events" ]] || problem "started containers in the middle of a backup"
kill -KILL -- "-$pid"
wait "$pid" 2>/dev/null || true
does start 0
happened "${START[@]}"
all_up; ok

scenario "a container won't start; another was removed"
printf 'db\nweb\ngone\n' >"$STATE_DIRECTORY/stopped"
echo down >"$work/containers/web"
touch "$work/stuck-start-web"
does start 1 alerts/5
[[ -e "$STATE_DIRECTORY/stopped" ]] || problem "forgot which"
rm "$work/stuck-start-web"
does start 0
[[ ! -e "$STATE_DIRECTORY/stopped" ]] || problem "kept the list"
all_up; ok

scenario "nothing reached B2 for eight days"
echo $(($(date +%s) - 8 * 86400)) >"$STATE_DIRECTORY/last-b2"
does check 0 alerts/4
ok

exit $failed
