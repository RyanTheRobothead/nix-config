# The weekly consistent backup of ~/aegis-data (aegis-data.nix, which has the
# overview). aegis-data-test.sh covers it.
#
#   run      back up: warm up, stop the containers, back up, start them again
#   start    start whatever `run` stopped; also after a crash or a reboot
#   sync     copy snapshots to the repository that lacks them
#   watch    start containers left down, alert if that takes too long, and
#            send alerts that couldn't be sent
#   check    alert when a copy is overdue
#   failed   alert that `run` failed

: "${DATA:?}" "${B2:?}" "${LOCAL:?}" "${LOCAL_MOUNT:?}" "${STATE_DIRECTORY:?}"
: "${RUNTIME_DIRECTORY:?}" "${NTFY_URL:?}" "${STOP_LABEL:?}" "${STOP_LAST:?}" "${KEEP:?}"
: "${WARM_LIMIT:=3h}" "${B2_LIMIT:=5m}" "${LOCAL_LIMIT:=10m}" "${SYNC_LIMIT:=12h}"
: "${SETTLE:=15}" "${RETRY_DELAY:=10}" "${LOCAL_DEADLINE:=900}"

STOPPED="$STATE_DIRECTORY/stopped" # names of the containers to start again
QUEUE="$STATE_DIRECTORY/queue"     # alerts that couldn't be sent
OUTCOME="$RUNTIME_DIRECTORY/made"  # there once `run` has its snapshot
mkdir -p "$QUEUE"
HOST=$(uname -n)

log() { echo "$*" >&2; }

# write FILE TEXT: whole or not at all, also on a full disk
write() {
  if echo "$2" >"$1.tmp" && [[ -s "$1.tmp" ]]; then
    mv "$1.tmp" "$1"
  else
    rm -f "$1.tmp"
    return 1
  fi
}

# The number a file starts with; 0 without a sensible one, which is long ago
number_in() {
  local number=""
  if [[ -r "$1" ]]; then read -r number _ <"$1" || true; fi
  if [[ "$number" =~ ^[0-9]+$ ]]; then echo "$number"; else echo 0; fi
}

# --- Alerts -----------------------------------------------------------------

# send JSON. systemd gives ExecStopPost no credentials, so `start` can be
# without a token: its alerts wait for `watch`.
send() {
  local token="${CREDENTIALS_DIRECTORY:-/nonexistent}/ntfy-token"
  [[ -r "$token" ]] || return 1
  curl -fsS --max-time 20 -H 'Content-Type: application/json' -H 'User-Agent: aegis-data' \
    -H @<(printf 'Authorization: Bearer %s' "$(cat "$token")") \
    --data-binary @- "$NTFY_URL" >/dev/null <<<"$1"
}

# alert PRIORITY TITLE BODY: never fails. What can't be sent now is kept, with
# the time it happened: without internet ntfy is gone too.
alert() {
  local json
  log "alert: $2: $3"
  json=$(jq -n --argjson p "$1" --arg t "$HOST: $2" --arg m "$3" \
    '{topic: "alerts", priority: $p, title: $t, message: $m, tags: ["floppy_disk"]}') || return 0
  send "$json" && return 0
  json=$(jq --arg at "$(date '+%a %H:%M')" '.message += " (Sent late, from \($at).)"' <<<"$json") || return 0
  write "$QUEUE/$(date +%s%N)" "$json" || log "Couldn't keep that alert"
}

send_queued() {
  local file
  for file in "$QUEUE"/*; do
    [[ -s "$file" && "$file" != *.tmp ]] || continue
    if send "$(cat "$file")"; then rm -f "$file"; fi
  done
  # One that ntfy keeps refusing doesn't stay forever
  find "$QUEUE" -type f -mtime +7 -delete
}

# --- Repositories -----------------------------------------------------------

# B2 is reached with the credentials in the unit's environment. The local
# repository has the same password.
repo() {
  case $1 in
    b2) echo "$B2" ;;
    local) echo "$LOCAL" ;;
  esac
}

usable() {
  [[ "$1" == b2 ]] || { mountpoint -q "$LOCAL_MOUNT" && [[ -e "$LOCAL/config" ]]; }
}

# backup WHERE TAG LIMIT. INT lets restic remove its lock. Its exit status 3
# means a snapshot was made, but some files couldn't be read.
backup() {
  local rc=0 wait=()
  usable "$1" || {
    log "The $1 repository isn't there"
    return 1
  }
  if [[ "$1" == local ]]; then
    # A sync may hold it for a moment while it prunes
    unlock_local
    wait=(--retry-lock 2m)
  elif [[ "$2" == aegis-data-live ]]; then
    # The nightly prune. During the stop there is no time to wait.
    wait=(--retry-lock 30m)
  fi
  timeout --signal=INT --kill-after=20s "$3" \
    restic -r "$(repo "$1")" backup --tag "$2" "${wait[@]}" "$DATA" || rc=$?
  case $rc in
    0 | 3) ;;
    124 | 137) log "Backing up to $1 took longer than $3" ;;
    *) log "Backing up to $1 failed (restic exit status $rc)" ;;
  esac
  return "$rc"
}

# Removes locks whose process is gone, after a power cut say. Nothing else
# does for this repository, and one would block the fallback.
unlock_local() {
  usable local || return 0
  timeout 1m restic -r "$LOCAL" unlock || log "Couldn't look for stale locks"
}

# The same for the local repository while containers are down, but giving up
# after LOCAL_DEADLINE seconds whatever happens: a process stuck on the
# enclosure's I/O can't be killed, and waiting for it would keep them down.
backup_local_or_give_up() {
  local pid rc=0 end=$((SECONDS + LOCAL_DEADLINE))
  backup local "$@" 9>&- &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if ((SECONDS >= end)); then
      log "Gave up on the local repository"
      # So that it does nothing more if it does come unstuck
      pkill -KILL -P "$pid" || true
      kill -KILL "$pid" || true
      return 1
    fi
    sleep 0.5
  done
  wait "$pid" || rc=$?
  return "$rc"
}

made_snapshot() { [[ $1 == 0 || $1 == 3 ]]; }

# --- Containers -------------------------------------------------------------

running() { timeout 1m docker ps --filter "label=$STOP_LABEL" --format '{{.Names}}'; }

# split LAST|REST <names: databases and brokers, or everything else
split() {
  local name
  while read -r name; do
    if [[ " $STOP_LAST " == *" $name "* ]]; then
      [[ "$1" == REST ]] || echo "$name"
    else
      [[ "$1" == LAST ]] || echo "$name"
    fi
  done
}

# Databases stop after the services that use them, and start before them
stop_containers() {
  local names rest last
  names=$(running) || return 1
  [[ -n "$names" ]] || {
    log "No running container has the label $STOP_LABEL"
    return 1
  }
  # On disk before the first one stops: Docker leaves a container that was
  # stopped on purpose down, also after a reboot. Any that an earlier run left
  # down and couldn't be started stay on the list.
  if [[ -s "$STOPPED" ]]; then names=$(sort -u - "$STOPPED" <<<"$names") || return 1; fi
  write "$STOPPED" "$names" || return 1
  sync "$STOPPED" || return 1
  names=$(running) || return 1
  mapfile -t rest < <(split REST <<<"$names")
  mapfile -t last < <(split LAST <<<"$names")
  if ((${#rest[@]})); then timeout 3m docker stop "${rest[@]}" >/dev/null || return 1; fi
  if ((${#last[@]})); then timeout 3m docker stop "${last[@]}" >/dev/null || return 1; fi
  names=$(running) || return 1
  [[ -z "$names" ]] || {
    log "Still running: $names"
    return 1
  }
}

# Leaves the list alone until all of them have stayed up for a while: a stop
# that was under way when its caller died still finishes, and until then
# Docker says such a container is running.
start_containers() {
  [[ -s "$STOPPED" ]] || return 0
  local try name up all names=() down=()
  mapfile -t names < <(split LAST <"$STOPPED"; split REST <"$STOPPED")
  for try in 1 2 3; do
    ((try == 1)) || sleep "$RETRY_DELAY"
    down=("${names[@]}")
    timeout 1m docker info >/dev/null 2>&1 || {
      log "Docker doesn't answer"
      continue
    }
    for name in "${names[@]}"; do
      timeout 1m docker start "$name" >/dev/null || true
    done
    sleep "$SETTLE"
    down=()
    for name in "${names[@]}"; do
      if up=$(timeout 1m docker inspect --format '{{.State.Running}}' "$name"); then
        [[ "$up" == true ]] || down+=("$name")
      elif all=$(timeout 1m docker ps --all --format '{{.Names}}') && ! grep -qxF -- "$name" <<<"$all"; then
        # Removed meanwhile (docker compose): not ours to start. Only Docker's
        # own list says so: inspecting one that hangs fails too.
        log "$name is gone"
      else
        down+=("$name")
      fi
    done
    if ((${#down[@]} == 0)); then
      rm -f "$STOPPED"
      log "Containers started"
      return 0
    fi
  done
  log "Still down: ${down[*]}"
  return 1
}

# --- Commands ---------------------------------------------------------------

# mark_pending WHERE: since when a snapshot is missing there, and something
# unique, so that a sync already under way doesn't take this one for done
mark_pending() {
  local file="$STATE_DIRECTORY/pending-$1" since
  since=$(number_in "$file")
  ((since)) || since=$(date +%s)
  write "$file" "$since $(date +%s%N)" || log "Couldn't note that $1 lacks a snapshot"
}

run() {
  local target=b2 rc=0 other disturbed

  rm -f "$OUTCOME"
  # Everything still running: this takes the time, so the next one doesn't
  timeout 2m restic -r "$B2" unlock || log "Couldn't look for stale locks on B2"
  backup b2 aegis-data-live "$WARM_LIMIT" || rc=$?
  if ! made_snapshot "$rc"; then
    target=local
    usable local || {
      log "Neither repository can be used; leaving the containers alone"
      return 1
    }
    rc=0
    backup local aegis-data-live "$WARM_LIMIT" || rc=$?
    made_snapshot "$rc" || {
      log "Neither repository works; leaving the containers alone"
      return 1
    }
  fi

  # Held while containers are down, so that `start` from another unit (a
  # configuration switch can start the boot-time one) stays out
  exec 9>"$RUNTIME_DIRECTORY/lock"
  flock 9
  # Left down by an earlier run
  start_containers || true
  stop_containers
  rc=1
  if [[ $target == b2 ]]; then
    rc=0
    backup b2 aegis-data "$B2_LIMIT" 9>&- || rc=$?
  fi
  if ! made_snapshot "$rc"; then
    target=local rc=0
    backup_local_or_give_up aegis-data "$LOCAL_LIMIT" || rc=$?
  fi
  # Something else can have started one meanwhile: Docker restarting, or
  # someone's `docker compose up`
  disturbed=$(running) || disturbed="unknown, as Docker didn't answer"
  start_containers || true
  exec 9>&-

  if ! made_snapshot "$rc"; then
    log "No consistent snapshot was made anywhere"
    return 1
  fi
  if [[ -n "$disturbed" ]]; then
    log "Not a consistent snapshot. Running before it was done: $disturbed"
    timeout 15m restic -r "$(repo "$target")" tag --set aegis-data-live --tag aegis-data \
      --retry-lock 10m latest || log "Couldn't change its tag: don't trust the newest one"
    return 1
  fi
  touch "$OUTCOME" || true
  other=local
  [[ $target == b2 ]] || other=b2
  mark_pending "$other"
  if [[ $rc == 3 ]]; then
    alert 3 "backup skipped some files" \
      "The snapshot was made, but restic couldn't read everything. See \`journalctl -u aegis-data-backup\`."
  fi
  if [[ $target == b2 ]]; then
    write "$STATE_DIRECTORY/last-b2" "$(date +%s)" || true
  else
    alert 3 "backup fell back to the local disk" \
      "Backblaze failed or was too slow. The backup is safe on the enclosure, and is copied to Backblaze as soon as that works."
  fi

  # The warm-up has done its job; the nightly job prunes what this drops
  restic -r "$(repo "$target")" forget --tag aegis-data-live --keep-last 1 --retry-lock 10m ||
    log "Couldn't drop old warm-up snapshots"
}

# Copies every consistent snapshot the other side lacks, so several weeks
# without B2 catch up at once
copy_to() {
  local to=$1 from=b2
  [[ $to == b2 ]] && from=local
  if [[ $to == local && ! -e "$LOCAL/config" ]] && mountpoint -q "$LOCAL_MOUNT"; then
    # The same chunker settings, or copies wouldn't share data with backups
    restic -r "$LOCAL" init --from-repo "$B2" --from-password-file "$RESTIC_PASSWORD_FILE" \
      --copy-chunker-params || return 1
  fi
  usable local || {
    log "The local repository isn't there"
    return 1
  }
  timeout --signal=INT --kill-after=60s "$SYNC_LIMIT" \
    restic -r "$(repo "$to")" copy --from-repo "$(repo "$from")" \
    --from-password-file "$RESTIC_PASSWORD_FILE" --tag aegis-data --retry-lock 30m
}

sync_repositories() {
  local to pending mark newest
  for to in b2 local; do
    pending="$STATE_DIRECTORY/pending-$to"
    [[ -e "$pending" ]] || continue
    mark=$(cat "$pending") || continue
    if ! copy_to "$to"; then
      log "Copying to $to failed; trying again in an hour"
      continue
    fi
    if [[ $to == b2 ]]; then
      # When it was made, not when it got there
      if newest=$(restic -r "$B2" snapshots --tag aegis-data --latest 1 --json | jq -er '.[-1].time') &&
        newest=$(date -d "$newest" +%s); then
        write "$STATE_DIRECTORY/last-b2" "$newest" || true
      else
        log "Couldn't look up the newest snapshot on B2"
      fi
    fi
    if [[ "$(cat "$pending")" != "$mark" ]]; then
      log "A backup finished meanwhile; copying that one in the next run"
      continue
    fi
    rm -f "$pending"
    [[ $to != b2 ]] ||
      alert 2 "backup reached Backblaze" "The one that had fallen back to the local disk is there now."
    # Same retention as the nightly job gives B2. KEEP is a list of options.
    unlock_local
    # shellcheck disable=SC2086
    { restic -r "$LOCAL" forget --prune --group-by host,paths,tags $KEEP --retry-lock 10m &&
      restic -r "$LOCAL" check --retry-lock 10m; } ||
      alert 4 "local backup repository has a problem" "Pruning or checking it failed. See \`journalctl -u aegis-data-sync\`."
  done
}

age_minutes() { echo $((($(date +%s) - $(number_in "$1")) / 60)); }

# Busy means `run` is in the middle of it, and starts them itself
start_unless_busy() {
  exec 9>"$RUNTIME_DIRECTORY/lock"
  if flock -n 9; then start_containers; fi
}

# Every few minutes, apart from everything that can hang or take hours
watch() {
  local minutes
  send_queued
  [[ -s "$STOPPED" ]] || return 0
  # Say it before trying: with Docker hanging, that can take long
  minutes=$((($(date +%s) - $(stat -c %Y "$STOPPED")) / 60))
  # A run needs less than this, even when B2 and the disk are both slow. Once
  # an hour is enough to say it.
  if ((minutes >= 30)) && [[ -z "$(find "$RUNTIME_DIRECTORY/said-down" -mmin -60 2>/dev/null)" ]]; then
    alert 5 "containers down since the backup" \
      "For $minutes minutes: $(paste -sd' ' "$STOPPED"). Try \`docker start\`, and see \`journalctl -u 'aegis-data-*'\`."
    touch "$RUNTIME_DIRECTORY/said-down"
  fi
  start_unless_busy || log "Trying again in ten minutes"
}

failed() {
  if [[ -s "$STOPPED" ]]; then
    alert 5 "containers down after the backup" \
      "Not started yet: $(paste -sd' ' "$STOPPED"). It is tried again every ten minutes."
  fi
  if [[ -e "$OUTCOME" ]]; then
    alert 4 "weekly backup didn't finish cleanly" \
      "The backup itself was made. See \`journalctl -u aegis-data-backup\`."
  else
    alert 5 "weekly backup failed" \
      "No consistent backup of aegis-data was made this time. See \`journalctl -u aegis-data-backup\`."
  fi
}

check() {
  local to
  if (($(age_minutes "$STATE_DIRECTORY/last-b2") >= 8 * 1440)); then
    alert 4 "no recent backup on Backblaze" \
      "The last consistent backup of aegis-data to reach it is more than a week old, or there is none yet."
  fi
  for to in b2 local; do
    if [[ -e "$STATE_DIRECTORY/pending-$to" ]] && (($(age_minutes "$STATE_DIRECTORY/pending-$to") >= 1440)); then
      alert 4 "backup not copied to ${to/b2/Backblaze} yet" \
        "It has been waiting for over a day. See \`journalctl -u aegis-data-sync\`."
    fi
  done
}

case "${1:-}" in
  run) run ;;
  start) start_unless_busy ;;
  sync) sync_repositories ;;
  watch) watch ;;
  check) check ;;
  failed) failed ;;
  *)
    echo "usage: aegis-data run|start|sync|watch|check|failed" >&2
    exit 2
    ;;
esac
