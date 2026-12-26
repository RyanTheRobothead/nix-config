# The weekly consistent backup of ~/aegis-data (aegis-data.nix, which has the
# overview). aegis-data-test.sh covers it.
#
#   run      back up: warm up, stop the containers, back up, start them again
#   start    start whatever `run` stopped; also after a crash or a reboot
#   sync     copy snapshots to the repository that lacks them; send late alerts
#   check    alert when a copy is overdue
#   failed   alert that `run` failed

: "${DATA:?}" "${B2:?}" "${LOCAL:?}" "${LOCAL_MOUNT:?}" "${STATE_DIRECTORY:?}"
: "${RUNTIME_DIRECTORY:?}" "${CREDENTIALS_DIRECTORY:?}" "${NTFY_URL:?}"
: "${STOP_LABEL:?}" "${STOP_LAST:?}" "${KEEP:?}"
: "${WARM_LIMIT:=3h}" "${B2_LIMIT:=5m}" "${LOCAL_LIMIT:=10m}" "${SYNC_LIMIT:=12h}"

STOPPED="$STATE_DIRECTORY/stopped" # names of the containers to start again
QUEUE="$STATE_DIRECTORY/queue"     # alerts that couldn't be sent
mkdir -p "$QUEUE"
HOST=$(uname -n)

log() { echo "$*" >&2; }

# --- Alerts -----------------------------------------------------------------

send() {
  curl -fsS --max-time 20 -H 'Content-Type: application/json' -H 'User-Agent: aegis-data' \
    -H @<(printf 'Authorization: Bearer %s' "$(cat "$CREDENTIALS_DIRECTORY/ntfy-token")") \
    --data-binary @"$1" "$NTFY_URL" >/dev/null
}

# alert PRIORITY TITLE BODY: never fails. What can't be sent now is kept, with
# the time it happened, for `sync` to send: without internet ntfy is gone too.
alert() {
  local file
  log "alert: $2: $3"
  file=$(mktemp "$QUEUE/$(date +%s).XXXXXX") || return 0
  jq -n --argjson p "$1" --arg t "$HOST: $2" --arg m "$3" \
    '{topic: "alerts", priority: $p, title: $t, message: $m, tags: ["floppy_disk"]}' >"$file" || return 0
  if send "$file"; then
    rm -f "$file"
  elif jq --arg at "$(date '+%a %H:%M')" '.message += " (Sent late, from \($at).)"' \
    "$file" >"$RUNTIME_DIRECTORY/late"; then
    cp "$RUNTIME_DIRECTORY/late" "$file" || true
  fi
}

send_queued() {
  local file
  for file in "$QUEUE"/*; do
    [[ -s "$file" ]] || continue
    send "$file" || return 0
    rm -f "$file"
  done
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
  local rc=0
  usable "$1" || {
    log "The $1 repository isn't there"
    return 1
  }
  timeout --signal=INT --kill-after=20s "$3" \
    restic -r "$(repo "$1")" backup --tag "$2" "$DATA" || rc=$?
  case $rc in
    0 | 3) ;;
    124 | 137) log "Backing up to $1 took longer than $3" ;;
    *) log "Backing up to $1 failed (restic exit status $rc)" ;;
  esac
  return "$rc"
}

made_snapshot() { [[ $1 == 0 || $1 == 3 ]]; }

# --- Containers -------------------------------------------------------------

running() { docker ps --filter "label=$STOP_LABEL" --format '{{.Names}}'; }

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
  # stopped on purpose down, also after a reboot
  echo "$names" >"$STOPPED.tmp" && sync "$STOPPED.tmp" && mv "$STOPPED.tmp" "$STOPPED" || return 1
  mapfile -t rest < <(split REST <<<"$names")
  mapfile -t last < <(split LAST <<<"$names")
  if ((${#rest[@]})); then docker stop "${rest[@]}" >/dev/null || return 1; fi
  if ((${#last[@]})); then docker stop "${last[@]}" >/dev/null || return 1; fi
  names=$(running) || return 1
  [[ -z "$names" ]] || {
    log "Still running: $names"
    return 1
  }
}

start_containers() {
  [[ -s "$STOPPED" ]] || return 0
  local try name down=()
  for try in 1 2 3; do
    ((try == 1)) || sleep "${RETRY_DELAY:-10}"
    down=()
    for name in $(split LAST <"$STOPPED") $(split REST <"$STOPPED"); do
      docker start "$name" >/dev/null && continue
      # One that was removed meanwhile (docker compose) isn't ours to start
      if docker info >/dev/null 2>&1 && ! docker inspect "$name" >/dev/null 2>&1; then
        log "$name is gone"
      else
        down+=("$name")
      fi
    done
    ((${#down[@]})) || {
      rm -f "$STOPPED"
      log "Containers started"
      return 0
    }
  done
  alert 5 "containers still down after the backup" \
    "Couldn't start: ${down[*]}. Try \`docker start\`, and see \`journalctl -u aegis-data-backup\`."
  return 1
}

# --- Commands ---------------------------------------------------------------

run() {
  local target=b2 rc=0 other

  # Everything still running: this takes the time, so the next one doesn't
  backup b2 aegis-data-live "$WARM_LIMIT" || rc=$?
  if ! made_snapshot "$rc"; then
    target=local
    usable local || {
      log "Neither repository can be used; leaving the containers alone"
      return 1
    }
    backup local aegis-data-live "$WARM_LIMIT" || log "Carrying on without a warm-up"
  fi

  # Held while containers are down, so that `start` from another unit (a
  # configuration switch can start the boot-time one) stays out
  exec 9>"$RUNTIME_DIRECTORY/lock"
  flock 9
  stop_containers
  rc=1
  if [[ $target == b2 ]]; then
    rc=0
    backup b2 aegis-data "$B2_LIMIT" 9>&- || rc=$?
  fi
  if ! made_snapshot "$rc"; then
    target=local rc=0
    backup local aegis-data "$LOCAL_LIMIT" 9>&- || rc=$?
  fi
  start_containers || true
  exec 9>&-

  if ! made_snapshot "$rc"; then
    log "No consistent snapshot was made anywhere"
    return 1
  fi
  if [[ $rc == 3 ]]; then
    alert 3 "backup skipped some files" \
      "The snapshot was made, but restic couldn't read everything. See \`journalctl -u aegis-data-backup\`."
  fi
  if [[ $target == b2 ]]; then
    date +%s >"$STATE_DIRECTORY/last-b2"
    other=local
  else
    other=b2
    alert 3 "backup fell back to the local disk" \
      "Backblaze failed or was too slow. The backup is safe on the enclosure, and is copied to Backblaze as soon as that works."
  fi
  [[ -e "$STATE_DIRECTORY/pending-$other" ]] || date +%s >"$STATE_DIRECTORY/pending-$other"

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
  local to pending
  send_queued
  for to in b2 local; do
    pending="$STATE_DIRECTORY/pending-$to"
    [[ -e "$pending" ]] || continue
    if ! copy_to "$to"; then
      log "Copying to $to failed; trying again in an hour"
      continue
    fi
    rm -f "$pending"
    if [[ $to == b2 ]]; then
      date +%s >"$STATE_DIRECTORY/last-b2"
      alert 2 "backup reached Backblaze" "The one that had fallen back to the local disk is there now."
    fi
    # Same retention as the nightly job gives B2. KEEP is a list of options.
    # shellcheck disable=SC2086
    { restic -r "$LOCAL" forget --prune --group-by host,paths,tags $KEEP --retry-lock 10m &&
      restic -r "$LOCAL" check; } ||
      alert 4 "local backup repository has a problem" "Pruning or checking it failed. See \`journalctl -u aegis-data-sync\`."
  done
}

age_days() { echo $((($(date +%s) - $(cat "$1" 2>/dev/null || echo 0)) / 86400)); }

check() {
  local to
  if (($(age_days "$STATE_DIRECTORY/last-b2") >= 8)); then
    alert 4 "no recent backup on Backblaze" \
      "The last consistent backup of aegis-data to reach it is more than a week old, or there is none yet."
  fi
  for to in b2 local; do
    if [[ -e "$STATE_DIRECTORY/pending-$to" ]] && (($(age_days "$STATE_DIRECTORY/pending-$to") >= 1)); then
      alert 4 "backup not copied to ${to/b2/Backblaze} yet" \
        "It has been waiting for over a day. See \`journalctl -u aegis-data-sync\`."
    fi
  done
}

case "${1:-}" in
  run) run ;;
  start)
    # Busy: `run` is in the middle of it, and starts them itself
    exec 9>"$RUNTIME_DIRECTORY/lock"
    flock -n 9 || exit 0
    start_containers
    ;;
  sync) sync_repositories ;;
  check) check ;;
  failed)
    alert 5 "weekly backup failed" \
      "No consistent backup of aegis-data was made this time. See \`journalctl -u aegis-data-backup\`."
    ;;
  *)
    echo "usage: aegis-data run|start|sync|check|failed" >&2
    exit 2
    ;;
esac
