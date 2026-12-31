# Exercises proj against throwaway repos. Usage: bash test.sh /path/to/proj
# Runs as the package's installCheckPhase, so a broken proj never builds.
set -euo pipefail

PROJ_BIN=$1
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

export HOME=$T/home GIT_CONFIG_NOSYSTEM=1
export PROJ_HOME=$T/home/projects REPOS_HOME=$T/home/repos
export PROJ_CONFIG=$T/none.json PROJ_SETUP_DIR=$T/setup
mkdir -p "$HOME" "$REPOS_HOME" "$PROJ_SETUP_DIR"
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch main
git config --global push.autoSetupRemote true

# A fake zellij, first on PATH, so tests never reach a real one. It logs its
# arguments and keeps "<name> <live|exited>" lines in $ZJ_STATE.
unset ZELLIJ ZELLIJ_SESSION_NAME ZELLIJ_PANE_ID
export ZJ_LOG=$T/zellij.log ZJ_STATE=$T/zellij.state XDG_CACHE_HOME=$T/cache XDG_STATE_HOME=$T/state
mkdir -p "$T/bin" && : >"$ZJ_STATE" && : >"$ZJ_LOG" && export PATH=$T/bin:$PATH
echo "#!$(command -v bash)" >"$T/bin/zellij"
cat >>"$T/bin/zellij" <<'EOF'
echo "$*" >>"$ZJ_LOG"
st() { awk -v n="$1" '$1 == n { print $2 }' "$ZJ_STATE"; }
put() { { awk -v n="$1" '$1 != n' "$ZJ_STATE"; [ -z "$2" ] || echo "$1 $2"; } >"$ZJ_STATE.new"; mv "$ZJ_STATE.new" "$ZJ_STATE"; }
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
  put "$3" live ;;
--session)
  [ "$(st "$2")" = live ] || exit 1
  [ "$4" = rename-session ] && { put "$2" ""; put "$5" live; }
  exit 0 ;;
action)
  [ "$2" = switch-session ] && [ -n "${ZELLIJ+x}" ] || exit 1 ;;
delete-session)
  [ "$(st "$2")" = exited ] || exit 1
  put "$2" "" ;;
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
[ "$(grep -c '^ *tab ' <<<"$L")" = 1 ] || fail "layout has more than the project tab: $L"
grep -qF 'plugin location="zellij:tab-bar"' <<<"$L" || fail "layout tab template: $L"
expect_fail proj session zeta </dev/null
[ "$(ZELLIJ=0 ZELLIJ_SESSION_NAME=other proj session zeta -d 2>/dev/null)" = zeta ] || fail "session -d"
grep -q "^zeta live$" "$ZJ_STATE" || fail "session not started"
log_has "attach --create-background zeta options --default-layout $T/cache/proj/zellij/zeta-" || fail "started without its layout: $(cat "$ZJ_LOG")"
[ "$(reg zeta)" = "{'project': '$PROJ_HOME/zeta'}" ] || fail "session not registered: $(reg zeta)"
proj session zeta -d >/dev/null 2>&1 || fail "session -d on a running session"
proj ls | grep -q '^● zeta' || fail "ls does not mark the session: $(proj ls)"
proj status zeta | grep -q 'zellij session: running' || fail "status"
ok "session starts and registers a project's zellij session with one tab"

: >"$ZJ_LOG"
proj add-repo app -p zeta -n app2 -b zeta-two --no-fetch >/dev/null 2>&1
says 'removed worktree app2' proj rm-repo app2 -p zeta || fail "rm-repo"
grep -q -- '--session' "$ZJ_LOG" && fail "add-repo or rm-repo acted on the session: $(cat "$ZJ_LOG")"
echo '// mine' >"$PROJ_HOME/zeta/zellij.kdl"
[ "$(proj session zeta --print-layout)" = "// mine" ] || fail "project zellij.kdl ignored"
rm "$PROJ_HOME/zeta/zellij.kdl"
sed -i 's/^zeta live$/zeta exited/' "$ZJ_STATE"
: >"$ZJ_LOG"
proj add-repo app -p zeta -n app3 -b zeta-three --no-fetch >/dev/null 2>&1 || fail "add-repo to a saved session"
says Resurrected proj session zeta -d || fail "saved session not resurrected"
grep -q -- '--session' "$ZJ_LOG" && fail "add-repo or resurrect acted on the session: $(cat "$ZJ_LOG")"
ok "add-repo, rm-repo and resurrecting never open or close tabs"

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
sed -i 's/^zeta live$/zeta exited/' "$ZJ_STATE"
: >"$ZJ_LOG"
on_tty "$PROJ_BIN" session zeta >/dev/null || fail "attach to a saved session"
log_has "attach zeta" || fail "did not attach to the saved session: $(cat "$ZJ_LOG")"
log_has "attach --create-background" && fail "resurrected in the background before attaching"
ok "session attaches on a terminal (zellij resurrects a saved one), switches inside zellij, and needs a terminal"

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
grep -q -- '--session mu' "$ZJ_LOG" && fail "add-repo acted on a session proj doesn't own"
sed -i 's/^mu live$/mu exited/' "$ZJ_STATE"
proj archive mu >/dev/null 2>&1
grep -q "^mu exited$" "$ZJ_STATE" || fail "archive deleted a session proj doesn't own"
ok "sessions proj didn't start are never renamed or deleted"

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
: >"$ZJ_LOG"
says "deleted tau on origin" proj done app -p tau || fail "done on a merged branch"
grep -q -- '--session' "$ZJ_LOG" && fail "done acted on the session: $(cat "$ZJ_LOG")"
[ ! -e "$TW" ] || fail "done kept the worktree"
! on_remote tau || fail "done kept the remote branch"
git -C "$REPOS_HOME/app" rev-parse -q --verify refs/heads/tau >/dev/null || fail "done deleted the local branch"
! grep -q 'name: app' "$PROJ_HOME/tau/README.md" || fail "done left the frontmatter entry"
git -C "$PROJ_HOME" log -1 --format=%s | grep -q 'proj: tau: done app' || fail "done not committed"
ok "done deletes a merged branch's remote branch and removes its worktree"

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

# Project relationships: parent / related / tags in ls, status, and preserved on mutations.
proj new org-parent -d "Base" >/dev/null
grep -q 'specs/<topic>.md' "$PROJ_HOME/org-parent/README.md" || fail "new scaffold lacks specs/ hint"
proj new org-child -d "Child" >/dev/null
proj new org-sibling -d "Sibling" >/dev/null
sed -i 's/^tags: \[\]/tags: [madsci]/; s/^links: \[\]/related: [org-sibling]\nparent: org-parent/' "$PROJ_HOME/org-child/README.md"
sed -i 's/^links: \[\]/related: [org-child]\nparent: org-parent/' "$PROJ_HOME/org-sibling/README.md"
sed -i 's/^links: \[\]/related: [org-missing]/' "$PROJ_HOME/org-parent/README.md"
[ "$(proj ls --parent org-parent --slugs)" = "$(printf 'org-child\norg-sibling')" ] || fail "ls --parent"
[ "$(proj ls --tag madsci --slugs)" = "org-child" ] || fail "ls --tag"
[ -z "$(proj ls --parent nobody --slugs)" ] || fail "ls --parent with no matches"
proj ls --json | python3 -c '
import json, sys
rows = {r["slug"]: r for r in json.load(sys.stdin)}
c = rows["org-child"]
assert c["parent"] == "org-parent" and c["related"] == ["org-sibling"] and c["tags"] == ["madsci"], c
assert rows["org-parent"]["parent"] is None and rows["org-parent"]["tags"] == [], rows["org-parent"]
' || fail "ls --json relationship fields"
says 'parent: org-parent (active)' proj status org-child || fail "status parent line"
says 'related: org-sibling (active)' proj status org-child || fail "status related line"
says 'tags: madsci' proj status org-child || fail "status tags line"
says 'related: org-missing (missing)' proj status org-parent || fail "status missing related"
proj status org-child --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["parent"] == "org-parent" and d["tags"] == ["madsci"], d
' || fail "status --json relationship fields"
proj status org-child --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["parent_status"] == "active" and d["related_status"] == {"org-sibling": "active"}, d
' || fail "status --json relationship state annotations"
proj status org-parent --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["related_status"] == {"org-missing": "missing"}, d
' || fail "status --json missing related_status"
proj ls --parent org-parent --json | python3 -c '
import json, sys
rows = json.load(sys.stdin)
assert sorted(r["slug"] for r in rows) == ["org-child", "org-sibling"], rows
' || fail "ls --parent --json"
proj ls --tag madsci --json | python3 -c '
import json, sys
rows = json.load(sys.stdin)
assert [r["slug"] for r in rows] == ["org-child"], rows
' || fail "ls --tag --json"

assert_rels() { # project whose expected links are org-parent / [org-sibling] / [madsci]
  proj status "$1" --json | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["parent"] == "org-parent" and d["related"] == ["org-sibling"] and d["tags"] == ["madsci"], d
' || fail "relationships lost on $1"
}
proj add-repo app -p org-child >/dev/null
assert_rels org-child
proj mv org-child org-moved >/dev/null
assert_rels org-moved
proj archive org-moved >/dev/null
assert_rels org-moved
proj unarchive org-moved >/dev/null
assert_rels org-moved

proj archive org-parent >/dev/null
says 'parent: org-parent (archived)' proj status org-moved || fail "status archived parent"
proj status org-moved --json | python3 -c '
import json, sys
assert json.load(sys.stdin)["parent_status"] == "archived"
' || fail "json archived parent_status"
proj unarchive org-parent >/dev/null
says 'parent: org-parent (active)' proj status org-moved || fail "unarchive did not restore parent state"

feature org-done
sed -i 's/^tags: \[\]/tags: [madsci]/; s/^links: \[\]/related: [org-sibling]\nparent: org-parent/' "$PROJ_HOME/org-done/README.md"
merge_into org-done develop
proj done app -p org-done >/dev/null
assert_rels org-done
[ ! -e "$PROJ_HOME/org-done/repos/app" ] || fail "done left org-done worktree"
ok "parent/related/tags and JSON annotations survive add, mv, archive, unarchive and done"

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
