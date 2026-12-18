# Exercises proj against throwaway repos. Usage: bash test.sh /path/to/proj
# Runs as the package's installCheckPhase, so a broken proj never builds.
set -euo pipefail

PROJ_BIN=$1
T=$(mktemp -d)
# Also stops the stand-ins for pane shells that the fake zellij starts.
trap '[ ! -f "$T/zellij.state.pids" ] || xargs -r kill <"$T/zellij.state.pids" 2>/dev/null || true; rm -rf "$T"' EXIT

export HOME=$T/home GIT_CONFIG_NOSYSTEM=1
export PROJ_HOME=$T/home/projects REPOS_HOME=$T/home/repos
export PROJ_CONFIG=$T/none.json PROJ_SETUP_DIR=$T/setup
mkdir -p "$HOME" "$REPOS_HOME" "$PROJ_SETUP_DIR"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
git config --global push.autoSetupRemote true

# A fake zellij, first on PATH, so tests never reach a real one. It logs its
# arguments and keeps "<name> <live|exited>" lines in $ZJ_STATE; zjfake.py keeps
# each session's tabs and their terminal panes as JSON in $ZJ_STATE.tabs.<name>,
# with real zellij's quirks: a new tab takes the highest open id + 1 (so a closed
# newest tab's id comes back), pane and plugin ids overlap, terminal pane ids are
# never reused, and a removed cwd reads "<path> (deleted)". Each terminal pane has
# a real process standing in for its shell: argv just "zsh", with the pane's
# ZELLIJ_SESSION_NAME and ZELLIJ_PANE_ID, killed when its tab closes. A tab with no
# cwd has no panes, as zellij's tabs opened while no client is attached have none.
# `zjfake.py edit` lets tests change a tab; ZJ_NO_LIST=1 makes it a zellij without
# list-tabs/list-panes, ZJ_BAD_JSON=1 one that answers them with junk, and
# ZJ_CLOSE_NOOP=1 makes close-tab-by-id do nothing (and still succeed).
unset ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID
export ZJ_LOG=$T/zellij.log ZJ_STATE=$T/zellij.state XDG_CACHE_HOME=$T/cache XDG_STATE_HOME=$T/state
mkdir -p "$T/bin" && : >"$ZJ_STATE" && : >"$ZJ_LOG" && export PATH=$T/bin:$PATH
cat >"$T/bin/zjfake.py" <<'EOF'
import json, os, signal, subprocess, sys
from pathlib import Path

cmd, sess, *rest = sys.argv[1:]
f = Path(f"{os.environ['ZJ_STATE']}.tabs.{sess}")
tabs = json.loads(f.read_text()) if f.exists() else []
ZSH = "/run/current-system/sw/bin/zsh"


def new_pane(cwd, cmd=ZSH):  # terminal pane ids are never reused
    c = Path(f"{f}.panes")
    n = int(c.read_text()) if c.exists() else 0
    c.write_text(str(n + 1))
    fifo = Path(os.environ["ZJ_STATE"] + ".fifo")
    if not fifo.exists():
        os.mkfifo(fifo)
    # A bash reading commands from a FIFO it also holds open for writing waits
    # forever. (Not cat: coreutils may be one binary that goes by argv[0].)
    shell = subprocess.Popen(["bash", "-c", 'exec -a zsh bash 0<>"$0"', str(fifo)], start_new_session=True,
                             env={**os.environ, "ZELLIJ_SESSION_NAME": sess, "ZELLIJ_PANE_ID": str(n)},
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    with open(os.environ["ZJ_STATE"] + ".pids", "a") as pids:
        pids.write(f"{shell.pid}\n")
    return {"id": n, "cwd": cwd, "cmd": cmd, "exited": False, "pid": shell.pid}


def kill(panes):
    for p in panes:
        try:
            os.kill(p["pid"], signal.SIGTERM)
        except OSError:
            pass


def add(name, cwd):
    tid = max((t["id"] for t in tabs), default=-1) + 1
    tabs.append({"id": tid, "name": name, "panes": [new_pane(cwd)] if cwd else []})
    return tid


if cmd == "layout":  # layout <session> <file> <cwd>
    import re
    for m in re.finditer(r'^ *tab name="([^"]*)"(?: cwd="([^"]*)")?', Path(rest[0]).read_text(), re.M):
        add(m[1], f"{rest[1]}/{m[2]}" if m[2] else rest[1])
elif cmd == "new-tab":
    opts = dict(zip(rest[::2], rest[1::2]))
    print(add(opts.get("--name", ""), opts.get("--cwd", "")))
elif cmd == "query-tab-names":
    print("\n".join(t["name"] for t in tabs))
elif cmd in ("list-tabs", "list-panes"):
    if os.environ.get("ZJ_NO_LIST") or "--all" not in rest or "--json" not in rest:
        sys.exit(f"unrecognized subcommand '{cmd}'")
    if os.environ.get("ZJ_BAD_JSON"):
        sys.exit(print("Error: not JSON"))
    out = []
    for pos, t in enumerate(tabs):
        if cmd == "list-tabs":
            out.append({"tab_id": t["id"], "position": pos, "name": t["name"]})
            continue
        out.append({"id": pos, "is_plugin": True, "tab_id": t["id"], "tab_name": t["name"], "plugin_url": "tab-bar"})
        for p in t["panes"]:
            cwd = p["cwd"] if os.path.isdir(p["cwd"]) else p["cwd"] + " (deleted)"
            out.append({"id": p["id"], "is_plugin": False, "tab_id": t["id"], "tab_name": t["name"],
                        "exited": p["exited"], "pane_command": p["cmd"], "terminal_command": None, "pane_cwd": cwd})
    print(json.dumps(out))
elif cmd == "close-tab-by-id":
    if not os.environ.get("ZJ_CLOSE_NOOP"):
        kill(p for t in tabs if t["id"] == int(rest[0]) for p in t["panes"])
        tabs = [t for t in tabs if t["id"] != int(rest[0])]
elif cmd == "edit":  # edit <session> <tab> [cmd=..] [cwd=..] [exited=1] [add=<cmd>] [panes=none] [only=1] [gone=1]
    t = next(t for t in tabs if t["name"] == rest[0])
    for kv in rest[1:]:
        k, v = kv.split("=", 1)
        if k == "panes":
            kill(t["panes"])
            t["panes"] = []
        elif k == "add":
            t["panes"].append(new_pane(t["panes"][0]["cwd"], v))
        elif k == "gone":  # its shell's process can't be seen (as from another pid namespace)
            kill(t["panes"][:1])
        elif k == "only":
            tabs = [t]
        else:
            t["panes"][0][k] = v == "1" if k == "exited" else v
elif cmd == "pane-id":  # the id of a tab's first pane
    print(next(t for t in tabs if t["name"] == rest[0])["panes"][0]["id"])
f.write_text(json.dumps(tabs))
EOF
echo "#!$(command -v bash)" >"$T/bin/zellij"
cat >>"$T/bin/zellij" <<'EOF'
echo "$*" >>"$ZJ_LOG"
st() { awk -v n="$1" '$1 == n { print $2 }' "$ZJ_STATE"; }
put() { { awk -v n="$1" '$1 != n' "$ZJ_STATE"; [ -z "$2" ] || echo "$1 $2"; } >"$ZJ_STATE.new"; mv "$ZJ_STATE.new" "$ZJ_STATE"; }
fake() { python3 "$(dirname "$0")/zjfake.py" "$@"; }
case $1 in
list-sessions)
  [ -s "$ZJ_STATE" ] || { echo "No active zellij sessions found." >&2; exit 1; }
  while read -r n s; do
    if [ "$s" = exited ]; then echo "$n [Created 1s ago] (EXITED - attach to resurrect)"; else echo "$n [Created 1s ago] "; fi
  done <"$ZJ_STATE" ;;
attach)
  if [ "$2" != --create-background ]; then [ -n "$(st "$2")" ] || exit 1; put "$2" live; exit 0; fi
  [ -z "${ZELLIJ+x}" ] || { echo "nested" >&2; exit 3; }
  [ "$(st "$3")" = live ] && { echo "Session already exists" >&2; exit 1; }
  if [ "$5" = --default-layout ]; then rm -f "$ZJ_STATE.tabs.$3"; fake layout "$3" "$6" "$8"; fi
  put "$3" live ;;
--session)
  [ "$(st "$2")" = live ] || exit 1
  s=$2; shift 3
  case $1 in
  rename-session) put "$2" ""; put "$s" ""; put "$2" live; mv "$ZJ_STATE.tabs.$s" "$ZJ_STATE.tabs.$2" 2>/dev/null ;;
  new-tab) a=$1; shift; fake "$a" "$s" "$@" ;;
  query-tab-names | list-tabs | list-panes | close-tab-by-id) a=$1; shift; fake "$a" "$s" "$@" || exit ;;
  esac
  exit 0 ;;
action)
  [ "$2" = switch-session ] && [ -n "${ZELLIJ+x}" ] || exit 1 ;;
delete-session)
  [ "$(st "$2")" = exited ] || exit 1
  put "$2" ""; rm -f "$ZJ_STATE.tabs.$2" ;;
*) exit 2 ;;
esac
EOF
chmod +x "$T/bin/zellij"
# Runs a command on a pseudo-terminal, as an interactive user would.
on_tty() { python3 -c 'import pty, sys; sys.exit(pty.spawn(sys.argv[1:]) >> 8)' "$@"; }

proj() { "$PROJ_BIN" "$@"; }
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok - $*"; }
expect_fail() { if "$@" >/dev/null 2>&1; then fail "expected failure: $*"; fi; }

# A remote with a `develop` default branch, and a normal clone of it.
git init -q --bare "$T/remote/app.git"
git clone -q "$T/remote/app.git" "$T/seed" 2>/dev/null
git -C "$T/seed" checkout -q -b develop
echo hi >"$T/seed/README"
git -C "$T/seed" add README && git -C "$T/seed" commit -qm init
git -C "$T/seed" push -q origin develop
git -C "$T/remote/app.git" symbolic-ref HEAD refs/heads/develop
git clone -q "$T/remote/app.git" "$REPOS_HOME/app"
# A repo with no commits, and a directory that is not a repo.
git init -q "$REPOS_HOME/empty"
mkdir "$REPOS_HOME/notgit"

# Setup hook runs in the new worktree.
cat >"$PROJ_SETUP_DIR/app" <<'EOF'
#!/bin/sh
echo "$PROJ_SLUG" >.setup-ran
echo .setup-ran >>"$(git rev-parse --git-path info/exclude)"
EOF
chmod +x "$PROJ_SETUP_DIR/app"
cat >"$PROJ_SETUP_DIR/default" <<'EOF'
#!/bin/sh
echo default >.default-ran
echo .default-ran >>"$(git rev-parse --git-path info/exclude)"
EOF
chmod +x "$PROJ_SETUP_DIR/default"

proj init
proj init # idempotent
[ -d "$PROJ_HOME/.git" ] || fail "init made no repo"
ok "init"

proj new alpha -d "Test brief" >/dev/null
proj add-repo app -p alpha >/dev/null
WT=$PROJ_HOME/alpha/repos/app
[ "$(git -C "$WT" branch --show-current)" = alpha ] || fail "branch is not alpha"
[ "$(git -C "$WT" rev-parse HEAD)" = "$(git -C "$REPOS_HOME/app" rev-parse origin/develop)" ] || fail "not based on origin/HEAD"
[ -z "$(git -C "$WT" config branch.alpha.merge || true)" ] || fail "new branch tracks its base"
[ "$(cat "$WT/.setup-ran")" = alpha ] || fail "setup hook did not run"
[ -f "$WT/.default-ran" ] || fail "default hook did not run alongside the repo's hook"
grep -q 'name: app' "$PROJ_HOME/alpha/README.md" || fail "frontmatter lacks repo"
grep -q 'Test brief' "$PROJ_HOME/alpha/README.md" || fail "brief lost"
ok "add-repo creates a worktree from origin/HEAD and runs setup"

[ -z "$(git -C "$PROJ_HOME" status --porcelain)" ] || fail "projects repo dirty: $(git -C "$PROJ_HOME" status --porcelain)"
! git -C "$PROJ_HOME" ls-files -s | grep -q '^160000' || fail "worktree committed as gitlink"
ok "projects repo is clean and holds no embedded repos"

python3 -c "import json,sys; d=json.load(open(sys.argv[1])); assert [f['path'] for f in d['folders']]==['.','repos/app'], d" \
  "$PROJ_HOME/alpha/alpha.code-workspace" || fail "workspace"
ok "workspace lists the project and its worktree"

expect_fail proj add-repo empty -p alpha
expect_fail proj add-repo notgit -p alpha
expect_fail proj add-repo missing -p alpha
expect_fail proj new Bad_Slug
expect_fail proj new delta -r missing
[ ! -e "$PROJ_HOME/delta" ] || fail "failed new left a directory"
grep -q "^created: $(date +%F)$" "$PROJ_HOME/alpha/README.md" || fail "created date is quoted"
ok "clean errors for empty, non-git and missing repos"

# Hand edits to the frontmatter survive a rewrite.
sed -i 's/^tags: \[\]/tags: [one, two]  # keep me/' "$PROJ_HOME/alpha/README.md"
echo "Extra note" >>"$PROJ_HOME/alpha/README.md"

# Dirty and unpushed work blocks removal.
echo change >>"$WT/README"
expect_fail proj rm-repo app -p alpha
git -C "$WT" commit -qam change
expect_fail proj rm-repo app -p alpha
expect_fail proj archive alpha
proj check >/dev/null && fail "check passed with unpushed work"
git -C "$WT" push -q 2>/dev/null
proj check >/dev/null || fail "check failed after push"
ok "dirty/unpushed work blocks rm-repo and archive; check reports it"

grep -q 'tags: \[one, two\]  # keep me' "$PROJ_HOME/alpha/README.md" || fail "hand-edited frontmatter lost"
grep -q 'Extra note' "$PROJ_HOME/alpha/README.md" || fail "body lost"
ok "frontmatter comments and body survive"

# Rename: worktree still works from both sides.
proj mv alpha beta >/dev/null
WT=$PROJ_HOME/beta/repos/app
git -C "$WT" status >/dev/null || fail "moved worktree broken"
git -C "$REPOS_HOME/app" worktree list | grep -q "$WT" || fail "repo does not know the new path"
[ -f "$PROJ_HOME/beta/beta.code-workspace" ] && [ ! -e "$PROJ_HOME/beta/alpha.code-workspace" ] || fail "workspace not renamed"
[ "$(proj here 2>/dev/null || true)" = "" ] || true
(cd "$WT" && [ "$(proj here)" = beta ]) || fail "here"
ok "mv repairs worktrees"

# A deleted worktree comes back from the frontmatter.
git -C "$REPOS_HOME/app" worktree remove "$WT"
proj ls | grep -q 'app!' || fail "ls does not flag missing worktree"
proj sync beta 2>/dev/null
[ "$(git -C "$WT" branch --show-current)" = alpha ] || fail "sync did not restore branch"
ok "sync recreates missing worktrees"

# A hand-made worktree is adopted.
git -C "$REPOS_HOME/app" worktree add -q -b extra "$PROJ_HOME/beta/repos/other" origin/develop
proj check >/dev/null && fail "check missed unlisted worktree"
proj sync beta 2>/dev/null
grep -q 'name: other' "$PROJ_HOME/beta/README.md" || fail "not adopted"
ok "sync adopts hand-made worktrees"

proj rm-repo other -p beta 2>/dev/null
git -C "$REPOS_HOME/app" rev-parse --verify -q extra >/dev/null || fail "branch deleted"
ok "rm-repo keeps the branch"

# Archive and back.
proj archive beta 2>/dev/null
[ -f "$PROJ_HOME/archive/beta/README.md" ] && [ ! -e "$PROJ_HOME/beta" ] || fail "archive"
[ -z "$(git -C "$REPOS_HOME/app" worktree list | grep beta || true)" ] || fail "archive left worktrees"
grep -q 'status: archived' "$PROJ_HOME/archive/beta/README.md" || fail "status"
proj ls | grep -q beta && fail "archived project listed"
proj ls --all | grep -q beta || fail "ls --all"
proj unarchive beta >/dev/null 2>&1
git -C "$PROJ_HOME/beta/repos/app" status >/dev/null || fail "unarchive did not restore worktree"
ok "archive and unarchive"

# Bare-layout clone.
proj clone "$T/remote/app.git" bareapp >/dev/null 2>&1
[ -f "$REPOS_HOME/bareapp/.git" ] && [ -d "$REPOS_HOME/bareapp/.bare" ] || fail "bare layout"
proj new gamma -r bareapp --no-fetch >/dev/null 2>&1
git -C "$PROJ_HOME/gamma/repos/bareapp" rev-parse --verify -q origin/develop >/dev/null || fail "bare clone lacks remote branches"
ok "clone makes a bare layout usable by new -r"

# zellij: a session per project.
! grep -v '^list-sessions' "$ZJ_LOG" || fail "zellij acted with no session running"
REG=$XDG_STATE_HOME/proj/zellij.json
# Whether a command's output (stdout and stderr) contains a string. Not a pipe into
# grep -q, which exits early and fails the pipeline by killing the command (pipefail).
says() { local want=$1 out; shift; out=$("$@" 2>&1) || true; grep -qF -- "$want" <<<"$out"; }
reg() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["sessions"].get(sys.argv[2], {}))' "$REG" "$1"; }
log_has() { grep -qF -- "$1" "$ZJ_LOG"; }
proj new zeta -r app --no-fetch >/dev/null 2>&1
L=$(proj session zeta --print-layout)
grep -qF "cwd \"$PROJ_HOME/zeta\"" <<<"$L" || fail "layout cwd: $L"
grep -qF 'tab name="zeta" focus=true' <<<"$L" || fail "layout project tab: $L"
grep -qF 'tab name="app" cwd="repos/app"' <<<"$L" || fail "layout worktree tab: $L"
grep -qF 'plugin location="zellij:tab-bar"' <<<"$L" || fail "layout tab template: $L"
expect_fail proj session zeta </dev/null
[ "$(ZELLIJ=0 ZELLIJ_SESSION_NAME=other proj session zeta -d 2>/dev/null)" = zeta ] || fail "session -d"
grep -q "^zeta live$" "$ZJ_STATE" || fail "session not started"
log_has "attach --create-background zeta options --default-layout $T/cache/proj/zellij/zeta-" || fail "started without its layout: $(cat "$ZJ_LOG")"
[ "$(reg zeta)" = "{'project': '$PROJ_HOME/zeta'}" ] || fail "session not registered: $(reg zeta)"
proj session zeta -d >/dev/null 2>&1 || fail "session -d on a running session"
proj ls | grep -q '^● zeta' || fail "ls does not mark the session: $(proj ls)"
proj status zeta | grep -q 'zellij session: running' || fail "status"
ok "session starts and registers a project's zellij session with a tab per worktree"

proj add-repo app -p zeta -n app2 -b zeta-two --no-fetch >/dev/null 2>&1
log_has "--session zeta action new-tab --name app2 --cwd $PROJ_HOME/zeta/repos/app2 --no-focus" || fail "add-repo opened no tab"
ZT=$ZJ_STATE.tabs.zeta
zj() { python3 "$T/bin/zjfake.py" "$@"; }
# How many open tabs in session zeta have that name.
ntabs() { python3 -c 'import json, sys; print(sum(t["name"] == sys.argv[2] for t in json.load(open(sys.argv[1]))))' "$ZT" "$1"; }
tab() { [ "$(ntabs "$1")" -gt 0 ]; }
wt_add() { proj add-repo app -p zeta -n "$1" -b "zeta-$1" --no-fetch >/dev/null 2>&1; }
says 'closed tab app2 in zellij session zeta' proj rm-repo app2 -p zeta || fail "rm-repo did not close the tab"
! tab app2 && tab zeta && tab app || fail "rm-repo closed the wrong tabs: $(cat "$ZT")"
# A worktree named like the project: its tab goes, the project's tab stays.
wt_add zeta
[ "$(ntabs zeta)" = 2 ] || fail "no second tab named zeta: $(cat "$ZT")"
says 'closed tab zeta' proj rm-repo zeta -p zeta || fail "rm-repo did not close a worktree tab named like the project"
[ "$(ntabs zeta)" = 1 ] && grep -qF "\"cwd\": \"$PROJ_HOME/zeta\"" "$ZT" || fail "rm-repo closed the project tab: $(cat "$ZT")"
# Nothing to lose: a tab whose panes zellij hasn't made yet, or whose command has exited.
wt_add lazy && zj edit zeta lazy panes=none
says 'closed tab lazy' proj rm-repo lazy -p zeta || fail "rm-repo did not close a tab with no panes"
wt_add ex && zj edit zeta ex "cmd=make watch" exited=1
says 'closed tab ex' proj rm-repo ex -p zeta || fail "rm-repo did not close a tab whose command exited"
ok "rm-repo closes the removed worktree's idle tab, and only that tab"

busy() { # <worktree> <message>: rm-repo leaves its tab open, saying why
  says "$2" proj rm-repo "$1" -p zeta || fail "rm-repo $1: no '$2' in: $(proj rm-repo "$1" -p zeta 2>&1)"
  tab "$1" || fail "rm-repo closed tab $1"
  [ ! -e "$PROJ_HOME/zeta/repos/$1" ] || fail "tab $1 blocked removing the worktree"
}
wt_add fg && zj edit zeta fg "cmd=nvim README"
busy fg 'tab fg is still running nvim README; close it yourself'
wt_add script && zj edit zeta script "cmd=/run/current-system/sw/bin/bash ./run.sh"
busy script 'still running bash ./run.sh'
wt_add split && zj edit zeta split "add=cargo watch"
busy split 'still running cargo watch'
# A job started in the tab, as zellij's environment marks it, wherever its cwd.
wt_add bg
(cd "$T" && ZELLIJ_SESSION_NAME=zeta ZELLIJ_PANE_ID=$(zj pane-id zeta bg) exec sleep 300 </dev/null >/dev/null 2>&1) &
echo $! >>"$ZJ_STATE.pids"
busy bg 'tab bg is left open: sleep 300 still running in it; close it yourself'
wt_add blind && zj edit zeta blind gone=1
busy blind "can't see what runs in tab blind, so it's left open"
wt_add own
ZELLIJ=0 ZELLIJ_SESSION_NAME=zeta ZELLIJ_PANE_ID=$(zj pane-id zeta own) busy own 'the one proj is running in'
wt_add moved && zj edit zeta moved "cwd=$T"
busy moved 'tab moved has a pane outside the worktree; left it open'
wt_add old
ZJ_NO_LIST=1 busy old 'tab old may still be open; close it yourself'
wt_add junk
ZJ_BAD_JSON=1 busy junk 'tab junk may still be open'
wt_add twins
zellij --session zeta action new-tab --name twins --cwd "$PROJ_HOME/zeta/repos/twins" >/dev/null
busy twins "2 tabs named twins look like the worktree's; left them open"
wt_add solo && cp "$ZT" "$T/tabs.saved" && zj edit zeta solo only=1
busy solo "tab solo is the session's only tab"
cp "$T/tabs.saved" "$ZT"
ok "rm-repo leaves open a busy tab, one with jobs, one it can't see into, its own, one elsewhere, twins, the last, and any with an older zellij"

# Between judging the tab and closing it, the worktree's removal is committed:
# a hook there stands in for whatever happens meanwhile.
cat >"$PROJ_HOME/.git/hooks/pre-commit" <<HOOK
#!/bin/sh
[ ! -f "$T/meanwhile" ] || { sh "$T/meanwhile"; rm "$T/meanwhile"; }
HOOK
chmod +x "$PROJ_HOME/.git/hooks/pre-commit"
wt_add late && echo "python3 $T/bin/zjfake.py edit zeta late cmd=vim" >"$T/meanwhile"
busy late 'tab late is still running vim'
wt_add reused
cat >"$T/meanwhile" <<MEANWHILE
id=\$(zellij --session zeta action list-tabs --all --json | python3 -c 'import json, sys; print([t["tab_id"] for t in json.load(sys.stdin) if t["name"] == "reused"][0])')
zellij --session zeta action close-tab-by-id \$id
zellij --session zeta action new-tab --name reused --cwd "$PROJ_HOME/zeta/repos/reused" >/dev/null
MEANWHILE
busy reused 'tab reused changed while the worktree was removed; left it open'
rm "$PROJ_HOME/.git/hooks/pre-commit"
wt_add stuck
ZJ_CLOSE_NOOP=1 says 'could not close tab stuck' proj rm-repo stuck -p zeta || fail "close-tab-by-id doing nothing went unnoticed"
wt_add dirty && echo change >>"$PROJ_HOME/zeta/repos/dirty/README"
expect_fail proj rm-repo dirty -p zeta
tab dirty || fail "a failed rm-repo closed the tab"
proj rm-repo dirty -p zeta --force >/dev/null 2>&1
ok "rm-repo rechecks the tab after removing the worktree, checks the close, and closes nothing when removal fails"
echo '// mine' >"$PROJ_HOME/zeta/zellij.kdl"
[ "$(proj session zeta --print-layout)" = "// mine" ] || fail "project zellij.kdl ignored"
rm "$PROJ_HOME/zeta/zellij.kdl"
sed -i 's/^zeta live$/zeta exited/' "$ZJ_STATE"
: >"$ZJ_LOG"
says 'gets a tab for app3' proj add-repo app -p zeta -n app3 -b zeta-three --no-fetch || fail "add-repo to a saved session"
proj add-repo app -p zeta -n gone -b zeta-gone --no-fetch >/dev/null 2>&1 && proj rm-repo gone -p zeta >/dev/null 2>&1
log_has list-panes && fail "rm-repo looked into a saved session"
says Resurrected proj session zeta -d || fail "saved session not resurrected"
log_has "new-tab --name app3" || fail "resurrect did not add the new worktree's tab"
log_has "new-tab --name app " && fail "resurrect duplicated a tab"
ok "add-repo opens a tab in a running session, or on resurrection"

# Run as a user would, on a terminal: attach outside zellij, switch inside it.
: >"$ZJ_LOG"
on_tty "$PROJ_BIN" session zeta >/dev/null || fail "attach"
log_has "attach zeta" || fail "did not attach: $(cat "$ZJ_LOG")"
ZELLIJ=0 ZELLIJ_SESSION_NAME=other on_tty "$PROJ_BIN" session zeta >/dev/null || fail "switch"
log_has "action switch-session zeta" || fail "did not switch: $(cat "$ZJ_LOG")"
ZELLIJ=0 on_tty "$PROJ_BIN" session zeta >/dev/null || fail "switch without a session name"
[ "$(grep -c 'switch-session zeta' "$ZJ_LOG")" = 2 ] || fail "nested attach when ZELLIJ_SESSION_NAME is unset"
ZELLIJ=0 ZELLIJ_SESSION_NAME=zeta says 'Already in' on_tty "$PROJ_BIN" session zeta || fail "already in"
expect_fail on_tty sh -c "\"$PROJ_BIN\" session zeta >/dev/null"
ok "session attaches on a terminal, switches inside zellij, and needs a terminal"

proj mv zeta/ eta >/dev/null 2>&1
grep -q "^eta live$" "$ZJ_STATE" && ! grep -q "^zeta " "$ZJ_STATE" || fail "mv did not rename the session"
[ "$(reg eta)" = "{'project': '$PROJ_HOME/eta', 'stale': True}" ] && [ "$(reg zeta)" = "{}" ] || fail "registry after mv: $(cat "$REG")"
sed -i 's/^eta live$/eta exited/' "$ZJ_STATE"
proj ls | grep -q '^○ eta' || fail "ls does not mark a saved session"
: >"$ZJ_LOG"
says 'paths from before a rename' proj session eta -d || fail "stale saved session resurrected"
log_has "attach --create-background eta options --default-layout" || fail "stale session not rebuilt"
ok "mv renames the session; a saved one from before the rename is rebuilt"

echo "mu live" >>"$ZJ_STATE"
says 'keeps its name' proj mv eta mu || fail "mv renamed onto a taken session name"
grep -q "^eta live$" "$ZJ_STATE" && grep -q "^mu live$" "$ZJ_STATE" || fail "sessions after a blocked rename"
says "wasn't started by proj" proj session mu -d || fail "foreign session not flagged"
proj ls | grep -q '^  mu' || fail "ls marks a session proj doesn't own"
: >"$ZJ_LOG"
proj add-repo app -p mu -n app4 -b mu-four --no-fetch >/dev/null 2>&1
log_has new-tab && fail "add-repo opened a tab in a session proj doesn't own"
proj rm-repo app4 -p mu >/dev/null 2>&1
log_has list-panes && fail "rm-repo looked into a session proj doesn't own"
sed -i 's/^mu live$/mu exited/' "$ZJ_STATE"
proj archive mu >/dev/null 2>&1
grep -q "^mu exited$" "$ZJ_STATE" || fail "archive deleted a session proj doesn't own"
ok "sessions proj didn't start are never renamed, deleted or given tabs"

proj new nu >/dev/null 2>&1
proj session nu -d >/dev/null 2>&1
says 'still running' proj archive nu || fail "archive did not mention the live session"
grep -q "^nu live$" "$ZJ_STATE" || fail "archive touched a live session"
[ "$(reg nu)" = "{'project': '$PROJ_HOME/archive/nu'}" ] || fail "registry after archive: $(reg nu)"
proj unarchive nu >/dev/null 2>&1
[ "$(reg nu)" = "{'project': '$PROJ_HOME/nu'}" ] || fail "registry after unarchive: $(reg nu)"
proj session nu -d >/dev/null 2>&1 || fail "unarchived project lost its session"
proj archive nu >/dev/null 2>&1
git -C "$PROJ_HOME" rm -rq archive/nu && rm -rf "$PROJ_HOME/archive/nu" && git -C "$PROJ_HOME" commit -qm "drop nu"
proj new nu >/dev/null 2>&1
says "belongs to $PROJ_HOME/archive/nu" proj session nu -d || fail "a new project took over an archived one's session"
ok "archive keeps a running session tied to the archived project"

: >"$ZJ_LOG"
PROJ_ZELLIJ=0 proj new iota -r app --no-fetch >/dev/null 2>&1
expect_fail env PROJ_ZELLIJ=0 "$PROJ_BIN" session iota -d
PROJ_ZELLIJ=0 proj ls | grep -q '^iota' || fail "ls with zellij off"
[ ! -s "$ZJ_LOG" ] || fail "zellij called while off: $(cat "$ZJ_LOG")"
ok "PROJ_ZELLIJ=0 turns it off"

[ -z "$(git -C "$PROJ_HOME" status --porcelain)" ] || fail "projects repo dirty at end: $(git -C "$PROJ_HOME" status --porcelain)"
[ "$(git -C "$PROJ_HOME" log --oneline | wc -l)" -ge 8 ] || fail "expected a commit per operation"
proj --no-commit ls --json | python3 -c 'import json,sys; json.load(sys.stdin)' || fail "ls --json"
ok "every operation is committed"

# done: deletes a remote branch, so only a merged branch that proj made.
feature() { # a project whose app worktree has one commit, pushed
  proj new "$1" -r app --no-fetch >/dev/null 2>&1
  local w=$PROJ_HOME/$1/repos/app
  echo "$1" >"$w/$1" && git -C "$w" add "$1" && git -C "$w" commit -qm "$1"
  git -C "$w" push -q -u origin "$1" 2>/dev/null
}
merge_into() { # merge origin/<branch> into origin/<target> with a merge commit, as a PR would
  git -C "$T/seed" fetch -q origin
  git -C "$T/seed" checkout -q -B "$2" "origin/$2"
  git -C "$T/seed" merge -q --no-ff "origin/$1" -m "Merge $1"
  git -C "$T/seed" push -q origin "$2"
}
on_remote() { git -C "$T/remote/app.git" rev-parse -q --verify "refs/heads/$1" >/dev/null; }

feature tau
TW=$PROJ_HOME/tau/repos/app
expect_fail proj done app -p tau
[ -d "$TW" ] && on_remote tau || fail "done acted on an unmerged branch"
merge_into tau develop
echo dirt >>"$TW/tau"
expect_fail proj done app -p tau
git -C "$TW" checkout -q -- tau
proj session tau -d >/dev/null 2>&1
out=$(proj done app -p tau 2>&1) || fail "done on a merged branch: $out"
grep -qF "deleted tau on origin" <<<"$out" || fail "done did not delete the remote branch: $out"
grep -qF "closed tab app in zellij session tau" <<<"$out" || fail "done did not close the tab: $out"
grep -qF '"name": "tau"' "$ZJ_STATE.tabs.tau" && ! grep -qF '"name": "app"' "$ZJ_STATE.tabs.tau" || fail "tabs after done: $(cat "$ZJ_STATE.tabs.tau")"
[ ! -e "$TW" ] || fail "done kept the worktree"
! on_remote tau || fail "done kept the remote branch"
git -C "$REPOS_HOME/app" rev-parse -q --verify refs/heads/tau >/dev/null || fail "done deleted the local branch"
! grep -q 'name: app' "$PROJ_HOME/tau/README.md" || fail "done left the frontmatter entry"
git -C "$PROJ_HOME" log -1 --format=%s | grep -q 'proj: tau: done app' || fail "done not committed"
ok "done deletes a merged branch's remote branch, removes its worktree and closes its tab"

# Commits pushed to the remote branch after the merge are not deleted with it.
feature upsilon
merge_into upsilon develop
git -C "$T/seed" checkout -q -B upsilon origin/upsilon && echo late >"$T/seed/late"
git -C "$T/seed" add late && git -C "$T/seed" commit -qm late && git -C "$T/seed" push -q origin upsilon
expect_fail proj done app -p upsilon
on_remote upsilon && [ -d "$PROJ_HOME/upsilon/repos/app" ] || fail "done deleted unmerged commits on the remote"
# A branch proj didn't create (here, an existing long-lived one) is never deleted.
git -C "$T/seed" push -q origin "origin/develop~1:refs/heads/release"
proj add-repo app -p upsilon -n rel -b release >/dev/null 2>&1
says "didn't create release" proj done rel -p upsilon || fail "done on a branch proj didn't create"
on_remote release || fail "done deleted a branch proj didn't create"
# A branch with no commits of its own is an ancestor of the default branch, not merged.
proj new phi -r app --no-fetch >/dev/null 2>&1
git -C "$PROJ_HOME/phi/repos/app" push -q -u origin phi 2>/dev/null
expect_fail proj done app -p phi
on_remote phi || fail "done deleted a branch with no commits of its own"
ok "done refuses remote commits past the merge, branches proj didn't make, and empty branches"

# The default branch is the remote's, not a stale local origin/HEAD.
feature chi
git -C "$T/seed" push -q origin origin/develop:refs/heads/side
merge_into chi side
git -C "$REPOS_HOME/app" fetch -q origin
git -C "$REPOS_HOME/app" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/side
says "has not been merged into origin/develop" proj done app -p chi || fail "done trusted a stale origin/HEAD"
on_remote chi || fail "done deleted a branch merged only into a non-default branch"
git -C "$REPOS_HOME/app" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/develop
# A failed delete exits non-zero and keeps the worktree, so done can be rerun.
feature psi
merge_into psi develop
printf '#!/bin/sh\necho "no deletes" >&2\nexit 1\n' >"$T/remote/app.git/hooks/pre-receive"
chmod +x "$T/remote/app.git/hooks/pre-receive"
expect_fail proj done app -p psi
[ -d "$PROJ_HOME/psi/repos/app" ] || fail "done removed the worktree after a failed delete"
rm "$T/remote/app.git/hooks/pre-receive"
proj done app -p psi >/dev/null 2>&1 || fail "done rerun"
! on_remote psi || fail "rerun kept the remote branch"
# A remote branch already deleted (as GitHub can do on merge) is fine.
feature omega
merge_into omega develop
git -C "$T/seed" push -q origin --delete omega
proj done app -p omega >/dev/null 2>&1 || fail "done after the remote branch was deleted"
[ ! -e "$PROJ_HOME/omega/repos/app" ] || fail "done kept the worktree of a deleted remote branch"
ok "done uses the remote's default branch, can be rerun after a failed delete, and skips a deleted one"

# Only what this worktree pushed: not a remote tip that differs, unpushed commits or another branch.
feature kappa
KW=$PROJ_HOME/kappa/repos/app
merge_into kappa develop
git -C "$KW" reset -q --hard HEAD~1
says "pull or reconcile first" proj done app -p kappa || fail "done with the remote branch ahead of the worktree"
on_remote kappa || fail "done deleted a remote tip the worktree doesn't have"
git -C "$KW" reset -q --hard origin/kappa
echo more >"$KW/more" && git -C "$KW" add more && git -C "$KW" commit -qm more
expect_fail proj done app -p kappa
git -C "$KW" reset -q --hard origin/kappa
git -C "$KW" checkout -q -b other
says "not its recorded branch" proj done app -p kappa || fail "done on another branch"
git -C "$KW" checkout -q kappa
echo secret >"$KW/.env" && echo .env >>"$(git -C "$KW" rev-parse --git-path info/exclude)"
says ", .env" proj done app -p kappa || fail "done did not list the ignored files it removed"
ok "done refuses a remote tip the worktree lacks, unpushed commits and another branch; lists ignored files"

# proj never pushes the projects repo (a timer does); check reports what is unpushed.
git init -q --bare "$T/remote/projects.git"
git -C "$PROJ_HOME" remote add origin "$T/remote/projects.git"
git -C "$PROJ_HOME" push -q -u origin main 2>/dev/null
remote_head() { git -C "$T/remote/projects.git" rev-parse main; }
proj check >/dev/null 2>&1 || fail "check before any new commit: $(proj check 2>&1)"
echo '{"push": true}' >"$T/push.json"
PROJ_CONFIG=$T/push.json proj new pi >/dev/null 2>&1
[ "$(remote_head)" != "$(git -C "$PROJ_HOME" rev-parse HEAD)" ] || fail "proj pushed the projects repo"
PROJ_CONFIG=$T/push.json proj check >/dev/null 2>&1 && fail "check missed unpushed commits in the projects repo"
PROJ_CONFIG=$T/push.json says 'not pushed yet (proj-push.timer' proj check || fail "check hint with the push timer"
says 'not pushed (git push)' proj check || fail "check hint without the push timer"
git -C "$PROJ_HOME" push -q 2>/dev/null
proj check >/dev/null 2>&1 || fail "check after push: $(proj check 2>&1)"
ok "proj never pushes the projects repo; check reports unpushed commits with the right hint"

echo "all proj tests passed"
