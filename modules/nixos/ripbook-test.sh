# Runs ripbook.sh ($1) against a fake drive, ffmpeg and ntfy. Part of building
# any host that enables services.audiobookRipper, so CI runs it.
set -euo pipefail
script=$1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
echo secret >"$work/token"
real_sleep=$(command -v sleep)
export WORK=$work REAL_SLEEP=$real_sleep PATH="$work/bin:$PATH"

fake() {
  { echo "#!$BASH"; cat; } >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}

# The drive. $WORK/tray lists the discs that will be put in, one a line; eject
# takes out the first. "2 stuck" is a disc 2 that eject leaves in until the
# drive has been asked about it 6 more times. Disc N has N+1 tracks of 4 seconds.
# $WORK/bad lists "disc track fault", where fault is one of
#   hang      never finishes, unless read without error correction
#   hang-once hangs the first time only
#   dead      always an error
#   skip      gives up on a spot, and says so only in the progress log
#   skip-once the same, unless told never to give up (-z)
#   short     claims success, but stops early, the first time only
fake cdparanoia <<'FAKE'
read -r disc how <"$WORK/tray" || { echo "no disc" >&2; exit 1; }
if [[ " $* " == *" -Q "* ]]; then
  if [[ "$how" == ejecting* ]]; then
    left=${how#ejecting}
    if ((left == 0)); then sed -i 1d "$WORK/tray"; else sed -i "1s/.*/$disc ejecting$((left - 1))/" "$WORK/tray"; fi
  fi
  for ((t = 1; t <= disc + 1; t++)); do
    echo "  $t.      $((300 + disc)) [00:04.00]  $(((t - 1) * 400)) [00:00.00]    no   no  2"
  done
  exit 0
fi
track=${*: -2:1} out=${*: -1}
echo "$disc $track $*" >>"$WORK/reads"
size=$(((300 + disc) * 2352 + 44))
fault=$(sed -n "s/^$disc $track //p" "$WORK/bad")
again=$WORK/seen-$disc-$track
case "$fault" in
  hang) [[ " $* " == *" -Z "* ]] || exec "$REAL_SLEEP" 60 ;;
  hang-once) [[ -e "$again" ]] || { touch "$again"; exec "$REAL_SLEEP" 60; } ;;
  dead) echo "$(printf '##: 0 [read] @ 1\n\n004: Something broke')" >&2; exit 1 ;;
  skip) [[ " $* " == *" -Z "* ]] || echo "##: 6 [skip] @ 1234" >&2 ;;
  skip-once) [[ " $* " == *" -z "* ]] || echo "##: 6 [skip] @ 1234" >&2 ;;
  short) [[ -e "$again" ]] || { touch "$again"; size=100000; } ;;
esac
truncate -s "$size" "$out"
FAKE
fake eject <<'FAKE'
read -r disc how <"$WORK/tray" || exit 0
if [[ "$how" == stuck ]]; then sed -i "1s/.*/$disc ejecting6/" "$WORK/tray"; else sed -i 1d "$WORK/tray"; fi
FAKE
fake sleep <<<'exec "$REAL_SLEEP" 0.01'
fake ffprobe <<<'echo $((($(stat -c %s "${*: -1}") - 44) / 176400))'
fake ffmpeg <<'FAKE'
cp "$WORK/books/a-b/chapters.ffmeta" "$WORK/meta"
echo book >"${*: -1}"
FAKE
fake curl <<'FAKE'
[[ ! -e "$WORK/offline" ]] || exit 7
[[ " $* " != *secret* ]] || { echo "token in arguments" >&2; exit 1; }
for arg; do
  if [[ "$arg" == @/* ]]; then header=$(cat "${arg#@}"); fi
done
[[ "$header" == "Authorization: Bearer secret" ]] || { echo "no token" >&2; exit 1; }
jq -r '"\(.topic) \(.priority) \(.title)"' >>"$WORK/posts"
FAKE

touch "$work/device"
export RIPBOOK_LIBRARY=$work/library RIPBOOK_WORK=$work/books RIPBOOK_DEVICE=$work/device
export RIPBOOK_NTFY_URL=http://ntfy.invalid RIPBOOK_NTFY_TOKEN_FILE=$work/token
new=(--author A --title B --hands-free --stall-limit 2 --notify)
book=$work/library/A/B/B.m4b

failed=0
name=""
# begin NAME DISC...: an empty library, and these discs to be put in
begin() {
  name=$1
  shift
  rm -rf "$work"/{library,books,posts,reads,offline,meta} "$work"/seen-*
  : >"$work/bad"
  : >"$work/posts"
  tray "$@"
}
tray() { printf '%s\n' "$@" >"$work/tray"; : >"$work/reads"; }
run() {
  rc=0
  timeout 300 "$BASH" -euo pipefail "$script" "$@" >"$work/out" 2>&1 <"${stdin:-/dev/null}" || rc=$?
}
check() {
  if eval "$2"; then
    echo "ok: $name: $1"
  else
    echo "FAILED: $name: $1 (exit $rc)"
    sed 's/^/    /' "$work/out" "$work/posts"
    failed=1
  fi
}
state() { jq -r "$1" "$work/books/a-b/state.json"; }
chapters() { grep -c '^\[CHAPTER\]' "$work/meta"; }

begin "clean book" 1 2
run "${new[@]}" --discs 2
check "is built" '[[ $rc == 0 && -e "$book" && $(chapters) == 5 ]]'
check "reads each track once" '[[ $(wc -l <"$work/reads") == 5 ]]'
check "cleans up" '[[ ! -e "$work/books/a-b" ]]'
check "has nothing to report" '! grep -q "gave trouble" "$work/out"'
check "sends one alert" '[[ $(cat "$work/posts") == "alerts 3 ripbook: book done" ]]'

begin "track that hangs once" 1 2
echo "1 1 hang-once" >"$work/bad"
run "${new[@]}" --discs 2
check "is recovered" '[[ $rc == 0 && $(chapters) == 5 ]]'
check "waits for the rest of the disc" '[[ $(cut -d" " -f1,2 "$work/reads" | paste -sd,) == "1 1,1 2,1 1,2 1,2 2,2 3" ]]'
check "is in the report" 'grep -q "recovered disc 1 track 1, chapter 1 at 0:00:00" "$work/out"'
check "sends an alert" 'grep -q "^alerts 3 ripbook: trouble on disc 1$" "$work/posts"'

begin "track of the wrong length" 1
echo "1 2 short" >"$work/bad"
run "${new[@]}" --discs 1
check "is read again" '[[ $rc == 0 && $(wc -l <"$work/reads") == 3 ]]'
check "is in the report" 'grep -q "retried   disc 1 track 2, chapter 2 at 0:00:04: took 2 tries" "$work/out"'

begin "track that never reads" 1 2
echo "1 2 hang" >"$work/bad"
run "${new[@]}" --discs 2
check "holds up the book, not the discs" '[[ $rc != 0 && ! -e "$book" && $(state .discs_done) == 2 ]]'
check "is named" 'grep -q "missing: disc 1 track 2$" "$work/out"'
check "sends an alert" 'grep -q "^alerts 4 ripbook stopped$" "$work/posts"'
tray 1
run --encode-only a-b
check "isn't left out by --encode-only" '[[ $rc != 0 && ! -e "$book" ]]'
: >"$work/bad"
tray 2 1
# The wrong disc first: nothing ejects it, so swap it by hand
(for _ in {1..5000}; do
  if grep -q "not disc 1" "$work/out" 2>/dev/null; then echo 1 >"$work/tray"; break; fi
  "$real_sleep" 0.05
done) &
: >"$work/out"
run --resume a-b --hands-free
wait
check "is read from the right disc on resume" '[[ $rc == 0 && $(cut -d" " -f1,2 "$work/reads") == "1 2" ]]'
check "completes the book" '[[ $(chapters) == 5 && -e "$book" ]]'

begin "damage, accepted" 1
echo "1 1 hang" >"$work/bad"
run "${new[@]}" --discs 1 --allow-damaged
check "builds the book" '[[ $rc == 0 && -e "$book" && $(chapters) == 2 ]]'
check "says where" 'grep -q "damaged   disc 1 track 1, chapter 1 at 0:00:00" "$work/books/a-b/report.txt"'
check "keeps the tracks" '[[ -e "$work/books/a-b/disc01-track001.wav" ]]'

begin "scratch cdparanoia gives up on" 1
echo "1 1 skip" >"$work/bad"
run "${new[@]}" --discs 1
check "holds up the book" '[[ $rc != 0 && ! -e "$book" ]]'
check "is explained" 'grep -q "missing   disc 1 track 1: scratched: cdparanoia gave up on 1 spot" "$work/out"'
tray
run --resume a-b --allow-damaged
check "can be accepted without the disc" '[[ $rc == 0 && ! -s "$work/reads" && $(chapters) == 2 ]]'
check "is reported as damage" 'grep -q "damaged   disc 1 track 1, chapter 1" "$work/out"'

begin "scratch that yields to persistence" 1
echo "1 1 skip-once" >"$work/bad"
run "${new[@]}" --discs 1
check "is recovered" '[[ $rc == 0 ]] && grep -q "recovered disc 1 track 1" "$work/out"'
check "leaves nothing behind" '[[ ! -e "$work/books/a-b" ]]'

begin "no time limit" 1
echo "1 1 skip-once" >"$work/bad"
run "${new[@]}" --discs 1 --stall-limit 0
check "never uses -z, which could go on forever" '[[ $rc != 0 ]] && ! grep -q -e " -z " "$work/reads"'

begin "damage nothing can read" 1
echo "1 1 dead" >"$work/bad"
run "${new[@]}" --discs 1 --allow-damaged
check "still holds up the book" '[[ $rc != 0 && ! -e "$book" ]]'
check "says why" 'grep -q "cdparanoia failed: 004: Something broke" "$work/out"'

begin "fault that is not the disc's" 1 2
printf '1 1 dead\n1 2 dead\n' >"$work/bad"
run "${new[@]}" --discs 2
check "stops at the first disc" '[[ $rc != 0 && $(state .discs_done) == 0 ]] && ! grep -q "^2 " "$work/reads"'

begin "same disc left in" "1 stuck" 2
run "${new[@]}" --discs 2
check "isn't ripped twice" '[[ $rc == 0 && $(cut -d" " -f1,2 "$work/reads" | paste -sd,) == "1 1,1 2,2 1,2 2,2 3" ]]'

begin "earlier disc put in again" 1 2 1
(for _ in {1..5000}; do
  if grep -q "that is disc 1, already ripped" "$work/out" 2>/dev/null; then echo 3 >"$work/tray"; break; fi
  "$real_sleep" 0.05
done) &
RIPBOOK_WAIT_ALERT=0 run "${new[@]}" --discs 3
wait
check "isn't ripped twice" '[[ $rc == 0 && $(chapters) == 9 && $(grep -c "^1 " "$work/reads") == 2 ]]'
check "sends an alert while it waits" 'grep -q "^alerts 3 ripbook is waiting for disc 3$" "$work/posts"'

# signalled SIGNAL "DISC TRACK" DISCS: rip DISCS discs, and signal ripbook once
# it gets to that track
signalled() {
  rc=0
  : >"$work/out"
  "$BASH" -euo pipefail "$script" "${new[@]}" --stall-limit 0 --discs "$3" \
    >"$work/out" 2>&1 </dev/null &
  local pid=$!
  for _ in {1..5000}; do
    if grep -q "^$2 " "$work/reads"; then break; fi
    "$real_sleep" 0.05
  done
  kill "-$1" "$pid"
  wait "$pid" || rc=$?
}
begin "told to stop" 1
echo "1 2 hang" >"$work/bad"
signalled TERM "1 2" 1
check "sends an alert" '[[ $rc == 143 ]] && grep -q "^alerts 4 ripbook stopped$" "$work/posts"'
: >"$work/bad"
tray 1
run --resume a-b
check "resumes where it was" '[[ $rc == 0 && $(cut -d" " -f1,2 "$work/reads") == "1 2" && $(chapters) == 2 ]]'

begin "half-ripped book" 1 2
echo "2 3 hang" >"$work/bad"
signalled TERM "2 3" 3
run --encode-only a-b
check "isn't built by --encode-only" '[[ $rc != 0 && ! -e "$book" && -e "$work/books/a-b/disc02-track001.wav" ]]'
touch "$work/books/a-b/disc01-track009.wav"
run --encode-only a-b --discs 1
check "can be, if that is all there is" '[[ $rc == 0 && $(chapters) == 2 ]]'

begin "alert that fails" 1
touch "$work/offline"
run "${new[@]}" --discs 1
check "doesn't stop the rip" '[[ $rc == 0 && -e "$book" ]]'

begin "book already in the library" 1
mkdir -p "${book%/*}"
echo old >"$book"
run "${new[@]}" --discs 1
check "is refused before ripping" '[[ $rc != 0 && ! -s "$work/reads" && $(cat "$book") == old ]]'

begin "hands-free without a disc count" 1
run "${new[@]}"
check "is refused" '[[ $rc != 0 && ! -s "$work/reads" ]]'

# As people run it at a prompt, without any of the new options
begin "interactive" 1 2
stdin=$work/answers
printf '%s\n' A B "" "" "" "" y y n >"$stdin"
run --no-lookup
check "asks, and builds the book" '[[ $rc == 0 && -e "$book" && $(chapters) == 5 ]]'
check "sends nothing" '[[ ! -s "$work/posts" ]]'

begin "interactive, with a bad track" 1
echo "1 2 dead" >"$work/bad"
printf '%s\n' A B "" "" "" "" y n >"$stdin"
run --no-lookup
check "remembers there are no more discs" '[[ $rc != 0 && $(state .disc_total) == 1 ]]'
stdin=

begin "book begun by an older version" 2
mkdir -p "$work/books/a-b"
jq -n --arg dir "${book%/*}" '{slug: "a-b", author: "A", title: "B", series: "", volume: "",
  year: "", narrator: "", bookdir: $dir, disc_total: "2", discs_done: 1}' >"$work/books/a-b/state.json"
printf '1 301 0\n2 301 400\n' >"$work/books/a-b/toc-disc01.txt"
truncate -s $((301 * 2352 + 44)) "$work"/books/a-b/disc01-track00{1,2}.wav
run --resume a-b
check "resumes" '[[ $rc == 0 && -e "$book" && $(chapters) == 5 ]]'

exit "$failed"
