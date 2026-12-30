# ripbook -- rip a multi-disc audiobook from CD into a single chaptered .m4b
#
# Defaults (RIPBOOK_*_DEFAULT) are injected above this file by the NixOS module.
# Every one of them can be overridden per-run by a flag or an env var.

: "${RIPBOOK_LIBRARY_DEFAULT:=}"
: "${RIPBOOK_WORK_DEFAULT:=/var/cache/ripbook}"
: "${RIPBOOK_DEVICE_DEFAULT:=/dev/cdrom}"
: "${RIPBOOK_BITRATE_DEFAULT:=64k}"
: "${RIPBOOK_CHANNELS_DEFAULT:=1}"
: "${RIPBOOK_NTFY_URL_DEFAULT:=}"
: "${RIPBOOK_NTFY_TOKEN_FILE_DEFAULT:=}"
: "${RIPBOOK_CONTACT_DEFAULT:=ripbook}"

LIBRARY="${RIPBOOK_LIBRARY:-$RIPBOOK_LIBRARY_DEFAULT}"
WORKROOT="${RIPBOOK_WORK:-$RIPBOOK_WORK_DEFAULT}"
DEVICE="${RIPBOOK_DEVICE:-$RIPBOOK_DEVICE_DEFAULT}"
BITRATE="${RIPBOOK_BITRATE:-$RIPBOOK_BITRATE_DEFAULT}"
CHANNELS="${RIPBOOK_CHANNELS:-$RIPBOOK_CHANNELS_DEFAULT}"
NTFY_URL="${RIPBOOK_NTFY_URL:-$RIPBOOK_NTFY_URL_DEFAULT}"
NTFY_TOKEN_FILE="${RIPBOOK_NTFY_TOKEN_FILE:-$RIPBOOK_NTFY_TOKEN_FILE_DEFAULT}"
USER_AGENT="ripbook/1.0 ( ${RIPBOOK_CONTACT_DEFAULT} )"

FAST=0
KEEP=0
LOOKUP=1
RESUME=""
ENCODE_ONLY=0
RETRIES=3
TOC_ATTEMPTS=5
# Seconds to wait for a disc before saying so on the phone
WAIT_ALERT="${RIPBOOK_WAIT_ALERT:-600}"
# Seconds a killed cdparanoia gets to die before the drive is given up on
KILL_GRACE="${RIPBOOK_KILL_GRACE:-60}"
DISC_TOTAL=""
STALL_LIMIT=""
ALLOW_DAMAGED=0
SLUG=""
HANDS_FREE=0
NOTIFY=0
AUTHOR=""
TITLE=""
SERIES=""
VOLUME=""
YEAR=""
NARRATOR=""

umask 022

# ---------------------------------------------------------------- output ----

if [[ -t 1 ]]; then
  C_B=$'\e[1m'; C_DIM=$'\e[2m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_R=$'\e[31m'; C_0=$'\e[0m'
else
  C_B=""; C_DIM=""; C_G=""; C_Y=""; C_R=""; C_0=""
fi

info() { printf '%s==>%s %s\n' "$C_B" "$C_0" "$*"; }
warn() { printf '%swarning:%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
LAST_ERROR=""
die()  { LAST_ERROR="$*"; printf '%serror:%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
ripbook -- rip a multi-disc audiobook to a single chaptered .m4b

Usage:
  ripbook [options]
  ripbook --resume <slug>
  ripbook --encode-only <slug>
  ripbook --list

Options:
  -l, --library DIR   Audiobookshelf library root
  -w, --work DIR      Scratch space for intermediate WAVs
  -d, --device DEV    Optical drive (default: /dev/cdrom)
  -n, --discs N       How many discs the book has. Replaces the "another disc?"
                      prompt with a bare "press Enter when the next disc is
                      loaded". Omit to be asked after each disc instead.
  -b, --bitrate RATE  AAC bitrate for the final m4b (default: 64k)
      --stereo        Encode stereo instead of mono
      --fast          Disable cdparanoia error correction (faster, riskier)
      --retries N     Attempts per track before giving up (default: 3)
      --keep          Keep intermediate WAVs after a successful encode
      --no-lookup     Skip the MusicBrainz lookup, prompt for everything
      --hands-free    Never prompt: just swap discs as they eject. Needs
                      --author, --title and --discs (a resumed book has them)
      --author NAME, --title NAME, --series NAME, --volume N, --year YYYY,
      --narrator NAME
                      Book details, instead of being asked for them. A
                      resumed book keeps the ones it has
      --notify        Send a phone alert when tracks are set aside, the rip
                      waits long for a disc or stops, or the book is done
      --stall-limit SECONDS
                      Give up on a track after this long, set it aside and carry
                      on (default: 60 plus half its playing time; 0: never).
                      Tracks set aside get a second try, four times as long, at
                      the end of the disc
      --allow-damaged Take the best copy there is of tracks that still fail, and
                      mark them damaged, rather than leave the book unfinished
      --resume SLUG   Continue an interrupted book
      --encode-only SLUG
                      Re-encode an already-ripped book without touching the drive
      --list          List in-progress books in the work directory
  -h, --help          Show this help

The finished book lands in, per the Audiobookshelf directory convention:
  <library>/<Author>/[<Series>/]["Vol N - "]["Year - "]<Title>[" {Narrator}"]/<Title>.m4b
EOF
}

# ------------------------------------------------------------ arg parsing ---

while [[ $# -gt 0 ]]; do
  case "$1" in
    -l|--library)     LIBRARY="${2:-}"; shift 2 ;;
    -w|--work)        WORKROOT="${2:-}"; shift 2 ;;
    -d|--device)      DEVICE="${2:-}"; shift 2 ;;
    -b|--bitrate)     BITRATE="${2:-}"; shift 2 ;;
    --stereo)         CHANNELS=2; shift ;;
    --fast)           FAST=1; shift ;;
    --retries)        RETRIES="${2:-3}"; shift 2 ;;
    -n|--discs)       DISC_TOTAL="${2:-}"; shift 2 ;;
    --keep)           KEEP=1; shift ;;
    --no-lookup)      LOOKUP=0; shift ;;
    --hands-free)     HANDS_FREE=1; shift ;;
    --author)         AUTHOR="${2:-}"; shift 2 ;;
    --title)          TITLE="${2:-}"; shift 2 ;;
    --series)         SERIES="${2:-}"; shift 2 ;;
    --volume)         VOLUME="${2:-}"; shift 2 ;;
    --year)           YEAR="${2:-}"; shift 2 ;;
    --narrator)       NARRATOR="${2:-}"; shift 2 ;;
    --notify)         NOTIFY=1; shift ;;
    --stall-limit)    STALL_LIMIT="${2:-}"; shift 2 ;;
    --allow-damaged)  ALLOW_DAMAGED=1; shift ;;
    --resume)         RESUME="${2:-}"; shift 2 ;;
    --encode-only)    RESUME="${2:-}"; ENCODE_ONLY=1; shift 2 ;;
    --list)
      if [[ -d "$WORKROOT" ]]; then
        found=0
        for d in "$WORKROOT"/*/; do
          [[ -f "$d/state.json" ]] || continue
          found=1
          jq -r '
            (if .finished then "finished"
             elif (.disc_total // "") == "" then "\(.discs_done) disc(s)"
             else "\(.discs_done)/\(.disc_total) discs" end) as $progress
            | "\(.slug)\t\($progress)\t\(.author) - \(.title)"
          ' "$d/state.json"
        done
        [[ $found -eq 1 ]] || echo "No books in progress."
      else
        echo "No books in progress."
      fi
      exit 0 ;;
    -h|--help)        usage; exit 0 ;;
    *)                die "unknown option: $1 (try --help)" ;;
  esac
done

[[ -n "$LIBRARY" ]] || die "no library path set; pass --library or set services.audiobookRipper.libraryPath"

if [[ -n "$DISC_TOTAL" ]]; then
  if ! [[ "$DISC_TOTAL" =~ ^[1-9][0-9]*$ ]]; then
    die "--discs takes a whole number of discs, got '$DISC_TOTAL'"
  fi
fi

if [[ -n "$STALL_LIMIT" ]] && ! [[ "$STALL_LIMIT" =~ ^(0|[1-9][0-9]*)$ ]]; then
  die "--stall-limit takes a whole number of seconds, got '$STALL_LIMIT'"
fi

if [[ $NOTIFY -eq 1 && -z "$NTFY_URL" ]]; then
  die "--notify needs an ntfy server; set services.audiobookRipper.ntfyUrl"
fi

if [[ $HANDS_FREE -eq 1 && -z "$RESUME" ]] \
  && [[ -z "$AUTHOR" || -z "$TITLE" || -z "$DISC_TOTAL" ]]; then
  die "--hands-free needs --author, --title and --discs"
fi

# --------------------------------------------------------------- helpers ----

# Strip characters that have no business in a path component.
sanitize() {
  local s="$1"
  s="${s//\//-}"
  s="$(printf '%s' "$s" | tr -d '\000-\037' | tr -s ' ')"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  s="${s%.}"
  printf '%s' "$s"
}

is_disc_count() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }

slugify() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]' \
    | sed -e 's/[^a-z0-9]\+/-/g' -e 's/^-\+//' -e 's/-\+$//' | cut -c1-80
}

# Prompt with an editable default when we have a terminal.
ask() {
  local prompt="$1" default="${2:-}" reply=""
  if [[ -t 0 && -n "$default" ]]; then
    read -r -e -i "$default" -p "  $prompt: " reply || true
  else
    read -r -p "  $prompt${default:+ [$default]}: " reply || true
    [[ -n "$reply" ]] || reply="$default"
  fi
  sanitize "$reply"
}

# Wait for a keypress. Used between discs: `eject` is advisory and plenty of
# drives quietly ignore it, so without a human in the loop we would sit there
# re-reading the disc that is still sitting in the tray.
pause() {
  local prompt="$1" reply=""
  # Stdin closed means nobody is there to press anything; carry on rather than
  # blocking forever. wait_for_disc still refuses to re-rip the same disc.
  if ! read -r -p "  $prompt" reply; then
    echo
  fi
}

confirm() {
  local prompt="$1" reply=""
  # A failed read means stdin closed; treat that as "no" so we never spin
  # forever, but let callers tell it from an answer.
  if ! read -r -p "  $prompt [Y/n] " reply; then
    echo
    return 2
  fi
  [[ ! "$reply" =~ ^[Nn] ]]
}

# Post to the phone. Never fatal: a rip matters more than news of it.
notify() {
  local priority="$1" title="$2" message="$3" token=""
  [[ $NOTIFY -eq 1 ]] || return 0
  if [[ -n "$NTFY_TOKEN_FILE" ]]; then
    token="$(cat "$NTFY_TOKEN_FILE" 2>/dev/null || true)"
  fi
  # The token goes through a file descriptor, not the arguments, which any
  # process on the machine can read.
  if ! jq -n --arg title "$title" --arg message "$message" --argjson priority "$priority" \
    '{topic: "alerts", title: $title, message: $message, priority: $priority}' \
    | curl -fsS --max-time 15 -o /dev/null \
      -H @<(if [[ -n "$token" ]]; then printf 'Authorization: Bearer %s\n' "$token"; fi) \
      -d @- "$NTFY_URL"; then
    warn "could not send the phone alert"
  fi
}

# ffmetadata requires =, ;, #, \ and newlines to be backslash-escaped.
ffmeta_escape() {
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/=/\\=/g' -e 's/;/\\;/g' -e 's/#/\\#/g'
}

# --------------------------------------------------------------- the disc ---

# Run cdparanoia, for at most LIMIT seconds (0: as long as it takes), with all it
# says going to LOG. Returns 124 if it had to be stopped.
#
# In the background and without timeout(1), so that ripbook stays in charge: on a
# broken drive cdparanoia can be stuck in the kernel, where nothing can kill it,
# and waiting for it would hang ripbook as well. Never call this in a subshell, or
# its die would not end ripbook.
CHILD=""
run_cdparanoia() {
  local limit="$1" log="$2" rc=0 started=$SECONDS taken stopped=0
  shift 2
  cdparanoia "$@" </dev/null >"$log" 2>&1 &
  CHILD=$!
  while kill -0 "$CHILD" 2>/dev/null; do
    taken=$(( SECONDS - started ))
    if (( limit > 0 && taken >= limit )); then
      if (( stopped == 0 )); then
        stopped=1
        kill "$CHILD" 2>/dev/null || true
      elif (( taken >= limit + 10 + KILL_GRACE )); then
        CHILD=""
        die "the drive has stopped responding, and cdparanoia cannot be stopped. Power-cycle the drive${SLUG:+, then: ripbook --resume $SLUG}"
      elif (( taken >= limit + 10 )); then
        kill -KILL "$CHILD" 2>/dev/null || true
      fi
    fi
    sleep 0.2
  done
  wait "$CHILD" || rc=$?
  CHILD=""
  if (( stopped == 1 )); then return 124; fi
  return "$rc"
}

TOC_ERROR=""

# The device node vanishing means the drive fell off the bus -- a USB drive
# browning out under load will do this -- which is worth saying out loud rather
# than looping forever waiting for a disc that can never appear.
require_device() {
  if [[ ! -e "$DEVICE" ]]; then
    die "$DEVICE does not exist -- is the drive connected and powered? (check: journalctl -k | tail)"
  fi
}

# Sets TOC to "tracknum length_sectors begin_sector" lines, one per audio track.
# Returns nonzero if the drive could not be read at all; leaves the drive's own
# complaint in TOC_ERROR. An empty TOC (data disc, no disc) is *not* an error
# here -- callers distinguish that by testing for empty output.
TOC=""
read_toc() {
  local log="$WORKROOT/.toc.log" rc=0
  TOC=""
  run_cdparanoia 120 "$log" -d "$DEVICE" -Q || rc=$?
  if (( rc != 0 )); then
    TOC_ERROR="$(cat "$log")"
    rm -f "$log"
    return 1
  fi
  TOC="$({ grep -E '^[[:space:]]*[0-9]+\.' "$log" || true; } \
    | awk '{ n = $1; sub(/\./, "", n); print n, $2, $4 }')"
  rm -f "$log"
}

disc_present() { read_toc && [[ -n "$TOC" ]]; }

# Is a parsed TOC self-consistent? Every track must have a real length, and
# tracks must start in ascending order without overlapping each other. A drive
# handing back a merged or truncated TOC violates this immediately.
toc_sane() {
  awk '
    BEGIN { ok = 1; prev_begin = -1; prev_end = -1 }
    {
      if ($2 <= 0)          { ok = 0 }
      if ($3 <= prev_begin) { ok = 0 }
      if ($3 < prev_end)    { ok = 0 }
      prev_begin = $3
      prev_end   = $3 + $2
    }
    END { if (NR == 0) ok = 0; exit (ok ? 0 : 1) }
  ' "$1"
}

# Read the TOC and only believe it once two independent reads agree on a
# self-consistent answer. This drive intermittently reports merged tracks
# (several tracks collapsed into one, others zero-length), and every byte we
# rip afterwards is derived from this table -- a single bad read silently
# corrupts the whole disc.
read_toc_verified() {
  local dest="$1" attempt=0
  while (( attempt < TOC_ATTEMPTS )); do
    attempt=$(( attempt + 1 ))

    if ! read_toc; then
      return 1
    fi
    # An empty TOC is a real answer (data disc / no disc), not a bad read.
    if [[ -z "$TOC" ]]; then
      : >"$dest"
      return 0
    fi
    printf '%s\n' "$TOC" >"$dest.a"

    if toc_sane "$dest.a" && read_toc && printf '%s\n' "$TOC" >"$dest.b" \
      && cmp -s "$dest.a" "$dest.b"; then
      mv "$dest.a" "$dest"
      rm -f "$dest.b"
      return 0
    fi

    rm -f "$dest.a" "$dest.b"
    if (( attempt < TOC_ATTEMPTS )); then
      warn "drive returned an inconsistent table of contents; re-reading it"
      sleep 2
    fi
  done
  return 1
}

# Called on every turn of a wait for a disc, with the time it began. One alert,
# once it has gone on for long: the disc may be unreadable, the tray may not have
# opened, or whoever swaps discs may not have noticed.
WAIT_ALERTED=0
alert_long_wait() {
  if (( WAIT_ALERTED == 0 && SECONDS - $2 >= WAIT_ALERT )); then
    WAIT_ALERTED=1
    warn "still waiting for disc $1. If it is in the drive, it cannot be read, or is the wrong one"
    notify 3 "ripbook is waiting for disc $1" \
      "$TITLE: if disc $1 is already in the drive, it cannot be read, or is the wrong one."
  fi
}

# Which finished disc has this table of contents? Prints its number, if any.
known_disc() {
  local disc
  for (( disc = 1; disc <= DISCS_DONE; disc++ )); do
    if cmp -s "$1" "$(toc_path "$disc")"; then
      printf '%d' "$disc"
      return 0
    fi
  done
}

# Wait until a disc is loaded, other than one already ripped: with disc-count
# mode there is no "next disc?" prompt to catch a tray closed without swapping,
# and re-ripping disc N as disc N+1 would silently duplicate a chunk of the book.
#
# Both sides of that comparison must be stable TOCs. The saved ones were written
# by read_toc_verified, and the disc in the drive is read the same way --
# comparing a single raw read here would let one bad read of the *same* disc look
# like a different one, defeating the guard precisely when the drive is
# misbehaving. Likewise a read that fails proves nothing about which disc is in:
# keep waiting. The TOC that passed is saved as the disc's own, not read again.
wait_for_disc() {
  local n="$1" waited=0 nagged=0 label probe known started=$SECONDS
  probe="$WORKDIR/.probe-toc"
  WAIT_ALERTED=0

  label="disc $n"
  if [[ -n "$DISC_TOTAL" ]]; then label="disc $n of $DISC_TOTAL"; fi

  while true; do
    if disc_present; then
      if read_toc_verified "$probe" && [[ -s "$probe" ]]; then
        known="$(known_disc "$probe")"
        [[ -n "$known" ]] || break
        if (( nagged == 0 )); then
          printf '\r%*s\r' 72 ''
          printf '  %sthat is disc %d, already ripped -- swap in %s%s\n' "$C_Y" "$known" "$label" "$C_0"
          nagged=1
        fi
      fi
    elif (( waited == 0 )); then
      printf '  %sInsert %s and close the tray...%s' "$C_DIM" "$label" "$C_0"
    fi
    waited=1
    alert_long_wait "$n" "$started"
    sleep 2
    require_device
  done

  # Resuming part-way through a disc, but with another one: the tracks from
  # before are not this disc's, though some may happen to be the same length.
  if [[ -e "$(toc_path "$n")" ]] && ! cmp -s "$probe" "$(toc_path "$n")"; then
    warn "this is not the disc $n that was begun before; starting disc $n again"
    find "$WORKDIR" -maxdepth 1 -name "$(printf 'disc%02d-track*' "$n")" -delete
  fi
  mv "$probe" "$(toc_path "$n")"
  rm -f "$probe.a" "$probe.b"
  if (( waited == 1 )); then
    sleep 1   # let the drive settle after it spins up
  fi
  printf '\r%*s\r' 72 ''
  return 0
}

# Wait for one particular disc, known by the table of contents saved when it was
# first ripped. Used to go back for missing tracks.
wait_for_this_disc() {
  local n="$1" toc probe nagged=0 started=$SECONDS
  toc="$(toc_path "$n")"
  probe="$WORKDIR/.probe-toc"
  WAIT_ALERTED=0
  printf '  %sInsert disc %d and close the tray...%s\n' "$C_DIM" "$n" "$C_0"
  while true; do
    if disc_present && read_toc_verified "$probe" && [[ -s "$probe" ]]; then
      if cmp -s "$probe" "$toc"; then break; fi
      if (( nagged == 0 )); then
        printf '  %sthat is not disc %d -- swap it%s\n' "$C_Y" "$n" "$C_0"
        nagged=1
      fi
    fi
    alert_long_wait "$n" "$started"
    sleep 2
    require_device
  done
  rm -f "$probe" "$probe.a" "$probe.b"
}

# MusicBrainz disc ID: SHA-1 over the TOC, base64 with a URL-safe alphabet.
compute_discid() {
  local toc_file="$1"
  python3 - "$toc_file" <<'PY'
import base64, hashlib, sys

tracks = {}
with open(sys.argv[1]) as fh:
    for line in fh:
        n, length, begin = line.split()
        tracks[int(n)] = (int(length), int(begin))

first, last = min(tracks), max(tracks)
# cdparanoia reports LSNs; MusicBrainz wants LBAs, which include the 150-sector pregap.
offsets = [tracks[i][1] + 150 for i in range(first, last + 1)]
leadout = tracks[last][1] + tracks[last][0] + 150

payload = "%02X%02X" % (first, last)
for value in [leadout] + offsets + [0] * (99 - len(offsets)):
    payload += "%08X" % value

digest = base64.b64encode(hashlib.sha1(payload.encode()).digest()).decode()
print(digest.replace("+", ".").replace("/", "_").replace("=", "-"))
print("%d+%d+%d+%s" % (first, last, leadout, "+".join(str(o) for o in offsets)))
PY
}

# Ask MusicBrainz about this disc. Exact disc-ID match first; the TOC endpoint is
# a fuzzy fallback, so anything it returns is a suggestion, never gospel.
musicbrainz_lookup() {
  local discid="$1" toc="$2" json="" base="https://musicbrainz.org/ws/2"

  json="$(curl -sf --max-time 20 -A "$USER_AGENT" \
    "$base/discid/$discid?fmt=json&inc=artist-credits+recordings" 2>/dev/null || true)"
  if [[ -n "$json" ]] && jq -e '.releases[0]' <<<"$json" >/dev/null 2>&1; then
    jq -c --arg exact true '{exact: true, releases: .releases}' <<<"$json"
    return 0
  fi

  sleep 1   # MusicBrainz asks for no more than one request per second
  json="$(curl -sf --max-time 20 -A "$USER_AGENT" \
    "$base/discid/-?toc=$toc&fmt=json&inc=artist-credits+recordings" 2>/dev/null || true)"
  if [[ -n "$json" ]] && jq -e '.releases[0]' <<<"$json" >/dev/null 2>&1; then
    jq -c '{exact: false, releases: .releases}' <<<"$json"
    return 0
  fi

  return 1
}

# ------------------------------------------------------------------ state ---

state_get() { jq -r --arg k "$1" '.[$k] // ""' "$STATE"; }

state_set() {
  local tmp="$STATE.tmp"
  jq --arg k "$1" --arg v "$2" '.[$k] = $v' "$STATE" >"$tmp" && mv "$tmp" "$STATE"
}

state_set_num() {
  local tmp="$STATE.tmp"
  jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "$STATE" >"$tmp" && mv "$tmp" "$STATE"
}

toc_path() { printf '%s/toc-disc%02d.txt' "$WORKDIR" "$1"; }
wav_path() { printf '%s/disc%02d-track%03d.wav' "$WORKDIR" "$1" "$2"; }

# Remember what went wrong with a track, replacing any earlier note on it.
# Kinds: missing, damaged, recovered (on a longer try), retried, slow.
note_problem() {
  local tmp="$STATE.tmp"
  jq --argjson d "$1" --argjson t "$2" --arg k "$3" --arg why "$4" '
    .problems = ([(.problems // [])[] | select(.disc != $d or .track != $t)]
      + [{disc: $d, track: $t, kind: $k, why: $why}])
  ' "$STATE" >"$tmp" && mv "$tmp" "$STATE"
}

problem_kind() {
  jq -r --argjson d "$1" --argjson t "$2" \
    'first((.problems // [])[] | select(.disc == $d and .track == $t) | .kind) // ""' "$STATE"
}

# --------------------------------------------------------------- metadata ---

collect_metadata() {
  local sug_title="" sug_author=""

  if [[ $LOOKUP -eq 1 && ( -z "$AUTHOR" || -z "$TITLE" ) ]]; then
    info "Reading disc table of contents"
    if ! read_toc_verified "$WORKROOT/.toc.tmp"; then
      if [[ -n "$TOC_ERROR" ]]; then
        die "cannot read $DEVICE: $TOC_ERROR"
      fi
      die "drive could not produce a consistent table of contents after $TOC_ATTEMPTS tries -- try cleaning the disc"
    fi
    [[ -s "$WORKROOT/.toc.tmp" ]] || die "no audio tracks found on the disc in $DEVICE"

    local discid toc mb
    { read -r discid; read -r toc; } < <(compute_discid "$WORKROOT/.toc.tmp")
    printf '  %sdisc id: %s%s\n' "$C_DIM" "$discid" "$C_0"

    if mb="$(musicbrainz_lookup "$discid" "$toc")"; then
      sug_title="$(jq -r '.releases[0].title // ""' <<<"$mb")"
      sug_author="$(jq -r '.releases[0]."artist-credit"[0].name // ""' <<<"$mb")"
      if [[ "$(jq -r '.exact' <<<"$mb")" == "true" ]]; then
        printf '  %sMusicBrainz (exact match):%s %s - %s\n' "$C_G" "$C_0" "$sug_author" "$sug_title"
      else
        printf '  %sMusicBrainz (fuzzy, verify!):%s %s - %s\n' "$C_Y" "$C_0" "$sug_author" "$sug_title"
      fi
    else
      printf '  %sno MusicBrainz match -- expected for most audiobooks%s\n' "$C_DIM" "$C_0"
    fi
    rm -f "$WORKROOT/.toc.tmp"
  fi

  AUTHOR="$(sanitize "$AUTHOR")"
  TITLE="$(sanitize "$TITLE")"
  SERIES="$(sanitize "$SERIES")"
  VOLUME="$(sanitize "$VOLUME")"
  YEAR="$(sanitize "$YEAR")"
  NARRATOR="$(sanitize "$NARRATOR")"

  # Only ask for what the flags did not give.
  if [[ $HANDS_FREE -eq 0 ]]; then
    echo
    info "Book details (blank = skip)"
    [[ -n "$AUTHOR" ]] || AUTHOR="$(ask 'Author' "$sug_author")"
    [[ -n "$AUTHOR" ]] || die "an author is required -- Audiobookshelf groups by author folder"
    [[ -n "$TITLE" ]] || TITLE="$(ask 'Title' "$sug_title")"
    [[ -n "$TITLE" ]] || die "a title is required"
    [[ -n "$SERIES" ]] || SERIES="$(ask 'Series' '')"
    if [[ -n "$SERIES" && -z "$VOLUME" ]]; then
      VOLUME="$(ask 'Volume number' '')"
    fi
    [[ -n "$YEAR" ]] || YEAR="$(ask 'Publish year' '')"
    [[ -n "$NARRATOR" ]] || NARRATOR="$(ask 'Narrator' '')"
  elif [[ -z "$AUTHOR" || -z "$TITLE" ]]; then
    die "--hands-free needs --author and --title"
  fi
  if [[ -z "$SERIES" ]]; then VOLUME=""; fi

  # Knowing the disc count up front turns the between-disc prompt into a bare
  # "press Enter" instead of a question that has to be answered each time.
  local answer
  while [[ -z "$DISC_TOTAL" ]]; do
    answer="$(ask 'Number of discs (blank = ask after each)' '')"
    if [[ -z "$answer" ]]; then
      break                       # blank: fall back to prompting per disc
    fi
    if is_disc_count "$answer"; then
      DISC_TOTAL="$answer"
      break
    fi
    warn "that is not a disc count; enter a whole number, or leave it blank"
  done
}

build_bookdir() {
  local leaf=""
  if [[ -n "$VOLUME" ]]; then leaf+="Vol $VOLUME - "; fi
  if [[ -n "$YEAR" ]];   then leaf+="$YEAR - "; fi
  leaf+="$TITLE"
  if [[ -n "$NARRATOR" ]]; then leaf+=" {$NARRATOR}"; fi

  BOOKDIR="$LIBRARY/$AUTHOR"
  if [[ -n "$SERIES" ]]; then BOOKDIR="$BOOKDIR/$SERIES"; fi
  BOOKDIR="$BOOKDIR/$leaf"
}

# ----------------------------------------------------------------- ripping --

# A track is there if it is the length the disc says it should be. CD audio is
# exactly 2352 bytes per sector and cdparanoia writes a 44-byte WAV header, so
# the right size is known in advance. Tolerate a few sectors of slop.
right_length() {
  local size expected=$(( $2 * 2352 + 44 ))
  [[ -s "$1" ]] || return 1
  size="$(stat -c %s "$1")"
  (( size <= expected + 9408 && size >= expected - 9408 ))
}

# How long a track may take. Clean ones read at 8 times playing speed or more;
# on a scratch cdparanoia can go on for hours without a word.
default_limit() { printf '%s' "$(( 60 + $1 / 150 ))"; }
track_limit() {
  if [[ -n "$STALL_LIMIT" ]]; then
    printf '%s' "$STALL_LIMIT"
  else
    default_limit "$1"
  fi
}

# rip_track DISC TRACK SECTORS LIMIT TRIES [cdparanoia options]
#
# Returns nonzero if the track could not be read, with the reason in TRACK_WHY
# and TRACK_FAULT set to stall, scratch or error. Only errors are retried here:
# another go at the others would likely cost as long again.
#
# Exiting successfully proves little:
#
# - Each track is a fresh open/read/close of the drive. Cheap USB drives
#   intermittently hand back a garbage TOC on one of those opens. Sometimes that
#   surfaces as "Invalid track number" on a track that reads fine moments later;
#   sometimes cdparanoia cheerfully rips straight past the track boundary. So
#   check the length.
# - After 20 tries at one spot cdparanoia gives up, fills it with whatever it
#   has, and carries on. Only the progress log (-e) says so, as a "skip". Such a
#   copy is put by as .glitchy, for --allow-damaged.
TRACK_WHY=""
TRACK_FAULT=""
TRACK_TRIES=0
TRACK_SECS=0
rip_track() {
  local disc="$1" n="$2" sectors="$3" limit="$4" tries="$5" out log rc skips lost said started=$SECONDS
  shift 5
  local -a args=(-d "$DEVICE" -e -w "$@")
  if [[ $FAST -eq 1 ]]; then args+=(-Z); fi
  out="$(wav_path "$disc" "$n")"
  log="$WORKDIR/.cdparanoia.log"
  TRACK_TRIES=0

  while true; do
    TRACK_TRIES=$(( TRACK_TRIES + 1 ))
    TRACK_WHY=""
    TRACK_FAULT=error
    rc=0
    run_cdparanoia "$limit" "$log" "${args[@]}" "$n" "$out.part" || rc=$?
    TRACK_SECS=$(( SECONDS - started ))
    # Without error correction, a failed read ("transport error") leaves silence.
    # With it, that is only a reason to read again.
    lost='skip'
    if [[ " ${args[*]} " == *" -Z "* ]]; then lost='skip|transport error'; fi
    skips="$(grep -cE "^##: .*\\[($lost)\\]" "$log" || true)"

    if (( rc == 124 )); then
      TRACK_FAULT=stall
      TRACK_WHY="stalled: not done after ${limit}s"
    elif (( rc != 0 )); then
      # Its last words, leaving out the progress lines
      said="$(tr '\r' '\n' <"$log" | grep -v '^##:' | grep '[^[:space:]]' | tail -n 1 | tr -d '\000-\037' | cut -c1-200 || true)"
      TRACK_WHY="cdparanoia failed: ${said:-exit $rc}"
    elif [[ ! -s "$out.part" ]]; then
      TRACK_WHY="produced no audio"
    elif ! right_length "$out.part" "$sectors"; then
      TRACK_WHY="wrong length: got $(( $(stat -c %s "$out.part") / 176400 ))s, disc says $(( sectors / 75 ))s"
    elif (( skips > 0 )); then
      TRACK_FAULT=scratch
      TRACK_WHY="scratched: cdparanoia gave up on $skips spot(s)"
      mv "$out.part" "$out.glitchy"
    else
      mv "$out.part" "$out"
      rm -f "$log" "$out.glitchy"
      return 0
    fi
    rm -f "$out.part"

    if [[ ! -e "$DEVICE" ]]; then
      printf '%sFAILED%s\n' "$C_R" "$C_0"
      die "the drive fell off the bus mid-rip ($DEVICE is gone). Reconnect it, then: ripbook --resume $SLUG"
    fi
    if [[ "$TRACK_FAULT" != error ]] || (( TRACK_TRIES >= tries )); then
      rm -f "$log"
      sleep 3
      return 1
    fi
    printf '%sretry %d (%s)%s ' "$C_Y" "$TRACK_TRIES" "$TRACK_WHY" "$C_0"
    sleep 3
  done
}

# Settle for a damaged copy of a track: the one put by if there is one, or else,
# given a LIMIT, one read without any error correction. The note comes first, so
# that dying in between cannot leave damage nobody is told about.
take_damaged() {
  local disc="$1" n="$2" sectors="$3" limit="${4:-}" out
  out="$(wav_path "$disc" "$n")"
  if ! right_length "$out.glitchy" "$sectors"; then
    [[ -n "$limit" ]] || return 1
    note_problem "$disc" "$n" damaged "read without error correction; expect glitches" || return 1
    if rip_track "$disc" "$n" "$sectors" "$limit" 1 -Z; then return 0; fi
    # That may have left a copy after all, with spots it could not read
    right_length "$out.glitchy" "$sectors" || return 1
  fi
  note_problem "$disc" "$n" damaged "some spots could not be read; expect glitches" || return 1
  mv "$out.glitchy" "$out"
}

# With --allow-damaged, take every damaged copy already put by. Needs no disc.
take_kept_copies() {
  local disc n list
  [[ $ALLOW_DAMAGED -eq 1 ]] || return 0
  list="$(missing_tracks)"
  while read -r disc n; do
    [[ -n "$disc" ]] || continue
    if take_damaged "$disc" "$n" "$(awk -v n="$n" '$1 == n { print $2 }' "$(toc_path "$disc")")"; then
      info "Took the damaged copy of disc $disc track $n"
    fi
  done <<<"$list"
}

# Rip whatever is missing from the disc in the drive, which the wait for it has
# matched with its saved table of contents. Tracks that fail are set aside so they
# cannot hold up the rest, then get one longer try at the end. Any still missing
# after that are noted; the encode checks for them.
rip_disc() {
  local disc="$1" toc_file
  toc_file="$(toc_path "$disc")"

  local total n sectors begin secs out limit item errors=0
  local -a aside=()
  total="$(wc -l <"$toc_file")"
  info "Disc $disc: $total tracks"

  while read -r n sectors begin <&3; do
    : "$begin"
    out="$(wav_path "$disc" "$n")"
    if right_length "$out" "$sectors"; then
      printf '  track %2d/%-2d  %salready ripped%s\n' "$n" "$total" "$C_DIM" "$C_0"
      continue
    elif [[ -e "$out" ]]; then
      warn "track $n was previously ripped at the wrong length; re-ripping it"
      rm -f "$out"
    fi

    secs=$(( sectors / 75 ))
    limit="$(track_limit "$sectors")"
    printf '  track %2d/%-2d  %d:%02d  ' "$n" "$total" $(( secs / 60 )) $(( secs % 60 ))
    if rip_track "$disc" "$n" "$sectors" "$limit" "$RETRIES"; then
      printf '%sok%s\n' "$C_G" "$C_0"
      if [[ -n "$(problem_kind "$disc" "$n")" ]]; then
        note_problem "$disc" "$n" recovered "read on a later try"
      elif (( TRACK_TRIES > 1 )); then
        note_problem "$disc" "$n" retried "took $TRACK_TRIES tries"
      elif (( TRACK_SECS * 2 > $(default_limit "$sectors") )); then
        note_problem "$disc" "$n" slow "took ${TRACK_SECS}s"
      fi
    else
      printf '%sset aside%s (%s)\n' "$C_Y" "$C_0" "$TRACK_WHY"
      note_problem "$disc" "$n" missing "$TRACK_WHY"
      if (( ${#aside[@]} == 0 )); then
        notify 3 "ripbook: trouble on disc $disc" \
          "$TITLE: set aside track $n of disc $disc ($TRACK_WHY). Carrying on; leave the disc in."
      fi
      aside+=("$n $sectors")
      if [[ "$TRACK_FAULT" == error ]]; then errors=$(( errors + 1 )); fi
    fi
  done 3<"$toc_file"

  (( ${#aside[@]} > 0 )) || return 0

  # Scratches do not make every single track fail outright. A full disk or a sick
  # drive does, and would do the same to every disc after this one.
  if (( total > 1 && errors == total )); then
    die "no track of disc $disc could be read, the last because: $TRACK_WHY"
  fi

  info "Disc $disc: trying ${#aside[@]} track(s) again, for longer"
  for item in "${aside[@]}"; do
    read -r n sectors <<<"$item"
    limit="$(track_limit "$sectors")"
    printf '  track %2d/%-2d  ' "$n" "$total"
    # Never giving up on a spot (-z) is safe only with a time limit
    local -a harder=()
    if (( limit > 0 )); then harder=(-z); fi
    if rip_track "$disc" "$n" "$sectors" $(( limit * 4 )) 1 "${harder[@]}"; then
      printf '%sok%s\n' "$C_G" "$C_0"
      note_problem "$disc" "$n" recovered "needed a second try of ${TRACK_SECS}s"
    elif [[ $ALLOW_DAMAGED -eq 1 ]] && take_damaged "$disc" "$n" "$sectors" $(( limit * 4 )); then
      printf '%sdamaged%s (expect glitches)\n' "$C_Y" "$C_0"
    else
      printf '%smissing%s (%s)\n' "$C_R" "$C_0" "$TRACK_WHY"
      note_problem "$disc" "$n" missing "$TRACK_WHY"
    fi
  done
}

# "disc track" for every track of a finished disc that is not there. Worked out
# from the files, not the notes, so it holds for books begun by older versions.
missing_tracks() {
  local disc toc n sectors begin
  for (( disc = 1; disc <= DISCS_DONE; disc++ )); do
    toc="$(toc_path "$disc")"
    while read -r n sectors begin; do
      : "$begin"
      right_length "$(wav_path "$disc" "$n")" "$sectors" || printf '%d %d\n' "$disc" "$n"
    done <"$toc"
  done
}

all_discs_done() { [[ -n "$DISC_TOTAL" ]] && (( DISCS_DONE >= DISC_TOTAL )); }

eject_disc() { timeout -k 10 60 eject "$DEVICE" >/dev/null 2>&1 || warn "could not eject $DEVICE"; }

# Every disc has had its turn, but some tracks are missing: ask for those discs
# again.
recover_missing() {
  local disc list
  local -a discs=()
  list="$(missing_tracks)"
  [[ -n "$list" ]] || return 0
  mapfile -t discs < <(cut -d' ' -f1 <<<"$list" | uniq)
  for disc in "${discs[@]}"; do
    echo
    info "Going back for missing tracks on disc $disc"
    wait_for_this_disc "$disc"
    rip_disc "$disc"
    eject_disc
  done
}

# ---------------------------------------------------------------- encoding --

# "chapter start-in-ms" by file name, for the report
declare -A CHAPTERS=()

encode_book() {
  local concat="$WORKDIR/concat.txt" meta="$WORKDIR/chapters.ffmeta"
  local disc n sectors begin
  local -a wavs=()
  # Exactly the tracks on the discs. Whatever else is lying about stays out.
  for (( disc = 1; disc <= DISCS_DONE; disc++ )); do
    while read -r n sectors begin; do
      : "$sectors" "$begin"
      wavs+=("$(wav_path "$disc" "$n")")
    done <"$(toc_path "$disc")"
  done
  [[ ${#wavs[@]} -gt 0 ]] || die "no ripped tracks found in $WORKDIR"

  info "Encoding ${#wavs[@]} tracks to m4b (${BITRATE}, $([[ $CHANNELS -eq 1 ]] && echo mono || echo stereo))"

  : >"$concat"
  {
    echo ';FFMETADATA1'
    echo "title=$(ffmeta_escape "$TITLE")"
    echo "album=$(ffmeta_escape "$TITLE")"
    echo "artist=$(ffmeta_escape "$AUTHOR")"
    echo "album_artist=$(ffmeta_escape "$AUTHOR")"
    echo "genre=Audiobook"
    echo "media_type=2"
    if [[ -n "$NARRATOR" ]]; then echo "composer=$(ffmeta_escape "$NARRATOR")"; fi
    if [[ -n "$YEAR" ]];     then echo "date=$(ffmeta_escape "$YEAR")"; fi
    if [[ -n "$SERIES" ]]; then
      echo "show=$(ffmeta_escape "$SERIES")"
      if [[ -n "$VOLUME" ]]; then echo "episode_id=$(ffmeta_escape "$VOLUME")"; fi
    fi
    true
  } >"$meta"

  local start=0 idx=0 dur_ms end wav escaped name
  for wav in "${wavs[@]}"; do
    escaped="${wav//\'/\'\\\'\'}"
    printf "file '%s'\n" "$escaped" >>"$concat"

    dur_ms="$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$wav" \
      | awk '{ printf "%.0f", $1 * 1000 }')"
    [[ -n "$dur_ms" && "$dur_ms" != "0" ]] || die "could not read duration of $wav"

    idx=$(( idx + 1 ))
    name="${wav##*/}"
    CHAPTERS["${name%.wav}"]="$idx $start"
    end=$(( start + dur_ms ))
    {
      echo '[CHAPTER]'
      echo 'TIMEBASE=1/1000'
      echo "START=$start"
      echo "END=$end"
      echo "title=Chapter $idx"
    } >>"$meta"
    start="$end"
  done

  printf '  %stotal runtime: %d:%02d:%02d%s\n' "$C_DIM" \
    $(( start / 3600000 )) $(( start / 60000 % 60 )) $(( start / 1000 % 60 )) "$C_0"

  local out="$WORKDIR/output.m4b"
  rm -f "$out"
  ffmpeg -nostdin -hide_banner -loglevel error -stats \
    -f concat -safe 0 -i "$concat" \
    -i "$meta" \
    -map 0:a -map_metadata 1 -map_chapters 1 \
    -c:a aac -b:a "$BITRATE" -ac "$CHANNELS" \
    -movflags +faststart \
    -f mp4 "$out" &
  # Waiting for it in the background lets a signal through at once
  CHILD=$!
  wait "$CHILD" || die "ffmpeg failed to encode the book"
  CHILD=""

  [[ -s "$out" ]] || die "ffmpeg produced an empty file"
  ENCODED="$out"
}

# ------------------------------------------------------------------ report --

# Every track that gave trouble, and where to listen for it in the book.
report() {
  local disc track kind why key chapter ms where
  jq -r '(.problems // []) | sort_by(.disc, .track)[] | [.disc, .track, .kind, .why] | @tsv' "$STATE" \
    | while IFS=$'\t' read -r disc track kind why; do
      key="$(printf 'disc%02d-track%03d' "$disc" "$track")"
      where=""
      if [[ -n "${CHAPTERS[$key]:-}" ]]; then
        read -r chapter ms <<<"${CHAPTERS[$key]}"
        where="$(printf ', chapter %d at %d:%02d:%02d' "$chapter" \
          $(( ms / 3600000 )) $(( ms / 60000 % 60 )) $(( ms / 1000 % 60 )))"
      fi
      printf '  %-9s disc %d track %d%s: %s\n' "$kind" "$disc" "$track" "$where" "$why"
    done
}

print_report() {
  report >"$WORKDIR/report.txt"
  if [[ -s "$WORKDIR/report.txt" ]]; then
    echo
    info "Tracks that gave trouble"
    cat "$WORKDIR/report.txt"
  fi
}

# Say on the phone why a rip ended early. Not for Ctrl-C: whoever pressed it knows.
INTERRUPTED=0
on_exit() {
  local rc=$?
  # A closing terminal hangs up more than once; let the alert get out
  trap '' HUP INT TERM
  if [[ -n "$CHILD" ]]; then kill "$CHILD" 2>/dev/null || true; fi
  if (( rc != 0 && INTERRUPTED == 0 )); then
    notify 4 "ripbook stopped" "$TITLE: ${LAST_ERROR:-ripbook failed (exit $rc)}"
  fi
}

# -------------------------------------------------------------------- main --

mkdir -p "$WORKROOT"

if [[ $ENCODE_ONLY -eq 0 ]]; then
  require_device
fi

if [[ -n "$RESUME" ]]; then
  SLUG="$RESUME"
  WORKDIR="$WORKROOT/$RESUME"
  STATE="$WORKDIR/state.json"
  [[ -f "$STATE" ]] || die "no book in progress with slug '$RESUME' (try --list)"
  AUTHOR="$(state_get author)"
  TITLE="$(state_get title)"
  SERIES="$(state_get series)"
  VOLUME="$(state_get volume)"
  YEAR="$(state_get year)"
  NARRATOR="$(state_get narrator)"
  BOOKDIR="$(state_get bookdir)"
  DISCS_DONE="$(jq -r '.discs_done // 0' "$STATE")"
  # An explicit --discs on resume wins, and is remembered for later resumes.
  if [[ -n "$DISC_TOTAL" ]]; then
    state_set disc_total "$DISC_TOTAL"
  else
    DISC_TOTAL="$(state_get disc_total)"
  fi
  if [[ $HANDS_FREE -eq 1 && -z "$DISC_TOTAL" ]]; then
    die "--hands-free needs to know how many discs there are: add --discs"
  fi
  if [[ -n "$DISC_TOTAL" ]]; then
    info "Resuming: $AUTHOR - $TITLE ($DISCS_DONE of $DISC_TOTAL discs ripped)"
  else
    info "Resuming: $AUTHOR - $TITLE ($DISCS_DONE disc(s) already ripped)"
  fi
else
  collect_metadata
  build_bookdir
  SLUG="$(slugify "$AUTHOR-$TITLE")"
  # Nothing of the title left, as with one in Japanese: tell such books apart
  if [[ -z "$(slugify "$TITLE")" ]]; then
    SLUG="book-$(printf '%s' "$AUTHOR-$TITLE" | sha1sum | cut -c1-12)"
  fi
  WORKDIR="$WORKROOT/$SLUG"
  STATE="$WORKDIR/state.json"

  echo
  info "Will write to:"
  printf '  %s%s/%s.m4b%s\n' "$C_B" "$BOOKDIR" "$TITLE" "$C_0"
  if [[ $HANDS_FREE -eq 0 ]]; then
    confirm "Look right?" || die "aborted"
  fi

  if [[ -f "$STATE" ]]; then
    warn "a book with slug '$SLUG' is already in progress; resuming it"
    DISCS_DONE="$(jq -r '.discs_done // 0' "$STATE")"
    if [[ -n "$DISC_TOTAL" ]]; then
      state_set disc_total "$DISC_TOTAL"
    else
      DISC_TOTAL="$(state_get disc_total)"
    fi
  else
    mkdir -p "$WORKDIR"
    jq -n \
      --arg slug "$SLUG" --arg author "$AUTHOR" --arg title "$TITLE" \
      --arg series "$SERIES" --arg volume "$VOLUME" --arg year "$YEAR" \
      --arg narrator "$NARRATOR" --arg bookdir "$BOOKDIR" \
      --arg disc_total "$DISC_TOTAL" \
      '{slug: $slug, author: $author, title: $title, series: $series,
        volume: $volume, year: $year, narrator: $narrator, bookdir: $bookdir,
        disc_total: $disc_total, discs_done: 0}' >"$STATE"
    DISCS_DONE=0
  fi
fi

FINAL="$BOOKDIR/$(sanitize "$TITLE").m4b"

# Nobody is there to answer "overwrite it?" hours from now, so check up front.
if [[ $HANDS_FREE -eq 1 && -e "$FINAL" ]]; then
  die "$FINAL already exists; move it away, or run without --hands-free"
fi

trap 'INTERRUPTED=1; echo; warn "interrupted -- resume with: ripbook --resume $SLUG"; exit 130' INT
trap 'LAST_ERROR="it was told to stop"; exit 143' TERM
trap 'LAST_ERROR="its terminal closed"; exit 129' HUP
trap on_exit EXIT

for (( disc = 1; disc <= DISCS_DONE; disc++ )); do
  [[ -s "$(toc_path "$disc")" ]] \
    || die "$(toc_path "$disc") is missing, so there is no telling whether disc $disc is complete"
done

if [[ $ENCODE_ONLY -eq 0 ]]; then
  if all_discs_done; then
    take_kept_copies
    recover_missing
  fi
  while ! all_discs_done; do
    disc=$(( DISCS_DONE + 1 ))
    echo

    wait_for_disc "$disc"
    rip_disc "$disc"
    DISCS_DONE="$disc"
    state_set_num discs_done "$DISCS_DONE"

    eject_disc

    if [[ -n "$DISC_TOTAL" ]]; then
      # Disc count known: no prompting, just feed the next one in.
      if all_discs_done; then
        info "All $DISC_TOTAL discs ripped"
        break
      fi
      info "Ripped $DISCS_DONE of $DISC_TOTAL discs"
      if [[ $HANDS_FREE -eq 0 ]]; then
        pause "Load disc $(( DISCS_DONE + 1 )) of $DISC_TOTAL, then press Enter..."
      fi
    else
      echo
      more=0
      confirm "Ripped $DISCS_DONE disc(s). Another disc?" || more=$?
      if (( more != 0 )); then
        # End of input is not an answer, and half a book must not pass for one
        if (( more == 2 )); then
          die "no answer to whether there are more discs. Carry on with: ripbook --resume $SLUG --discs N"
        fi
        # Remembered, so that a resume goes back for missing tracks instead of
        # asking for a disc that does not exist.
        DISC_TOTAL="$DISCS_DONE"
        state_set disc_total "$DISC_TOTAL"
        break
      fi
    fi
  done
fi

# --encode-only can come at any point
if ! all_discs_done; then
  die "only $DISCS_DONE${DISC_TOTAL:+ of $DISC_TOTAL} disc(s) finished. Carry on with: ripbook --resume $SLUG (or, if that is the whole book, add --discs $DISCS_DONE)"
fi

take_kept_copies
missing="$(missing_tracks | awk '{ printf "%sdisc %d track %d", (NR > 1 ? ", " : ""), $1, $2 }')"
if [[ -n "$missing" ]]; then
  print_report
  echo
  info "Everything else is ripped and kept. Clean the disc(s), then: ripbook --resume $SLUG"
  info "Or add --allow-damaged to accept those tracks with glitches"
  info "(those cdparanoia got through, giving up on some spots, need no disc for that)"
  die "not building the book yet, missing: $missing"
fi

echo
encode_book

mkdir -p "$BOOKDIR"
if [[ -e "$FINAL" ]]; then
  warn "$FINAL already exists"
  if [[ $HANDS_FREE -eq 1 ]] || ! confirm "Overwrite it?"; then
    die "aborted; encoded file left at $ENCODED"
  fi
fi
mv "$ENCODED" "$FINAL"
chmod 0644 "$FINAL"

echo
info "Done: $C_B$FINAL$C_0"
printf '  %s%s%s\n' "$C_DIM" "$(du -h "$FINAL" | cut -f1) on disk" "$C_0"

print_report

# For --list, if it stays around
state_set_num finished true

if [[ $KEEP -eq 1 ]]; then
  info "Intermediate WAVs kept in $WORKDIR"
elif jq -e 'any((.problems // [])[]; .kind == "damaged")' "$STATE" >/dev/null; then
  info "Some tracks are damaged, so the WAVs are kept in $WORKDIR"
  info "Happy with how it sounds? Delete that directory"
else
  rm -rf "$WORKDIR"
fi

info "Trigger a library scan in Audiobookshelf to pick it up."
notify 3 "ripbook: book done" "$TITLE is in the library."
