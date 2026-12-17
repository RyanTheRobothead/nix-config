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
export ZJ_LOG=$T/zellij.log ZJ_STATE=$T/zellij.state XDG_CACHE_HOME=$T/cache
mkdir -p "$T/bin" && : >"$ZJ_STATE" && export PATH=$T/bin:$PATH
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
  [ "$2" = --create-background ] || exit 2
  [ -z "${ZELLIJ+x}" ] || { echo "nested" >&2; exit 3; }
  [ "$(st "$3")" = live ] && { echo "Session already exists" >&2; exit 1; }
  put "$3" live ;;
--session)
  [ "$(st "$2")" = live ] || exit 1
  [ "$4" = rename-session ] && { put "$2" ""; put "$5" live; }
  exit 0 ;;
delete-session)
  [ "$(st "$2")" = exited ] || exit 1
  put "$2" "" ;;
*) exit 2 ;;
esac
EOF
chmod +x "$T/bin/zellij"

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
proj new zeta -r app --no-fetch >/dev/null 2>&1
L=$(proj session zeta --print-layout)
grep -qF "cwd \"$PROJ_HOME/zeta\"" <<<"$L" || fail "layout cwd: $L"
grep -qF 'tab name="zeta" focus=true' <<<"$L" || fail "layout project tab: $L"
grep -qF 'tab name="app" cwd="repos/app"' <<<"$L" || fail "layout worktree tab: $L"
grep -qF 'plugin location="zellij:tab-bar"' <<<"$L" || fail "layout tab template: $L"
expect_fail proj session zeta </dev/null
[ "$(ZELLIJ=0 ZELLIJ_SESSION_NAME=other proj session zeta -d 2>/dev/null)" = zeta ] || fail "session -d"
grep -q "^zeta live$" "$ZJ_STATE" || fail "session not started"
grep -qF "attach --create-background zeta options --default-layout $T/cache/proj/zellij/zeta.kdl --default-cwd $PROJ_HOME/zeta" "$ZJ_LOG" \
  || fail "session started without its layout: $(cat "$ZJ_LOG")"
proj session zeta -d >/dev/null 2>&1 || fail "session -d on a running session"
proj ls | grep -q '^● zeta' || fail "ls does not mark the session: $(proj ls)"
proj status zeta | grep -q 'zellij session: running' || fail "status"
ok "session starts a project's zellij session with a tab per worktree"

proj add-repo app -p zeta -n app2 -b zeta-two --no-fetch >/dev/null 2>&1
grep -qF -- "--session zeta action new-tab --name app2 --cwd $PROJ_HOME/zeta/repos/app2 --no-focus" "$ZJ_LOG" \
  || fail "add-repo opened no tab: $(cat "$ZJ_LOG")"
proj rm-repo app2 -p zeta 2>&1 | grep -q 'close it yourself' || fail "rm-repo did not mention the tab"
grep -q 'close-tab' "$ZJ_LOG" && fail "rm-repo closed a tab"
echo '// mine' >"$PROJ_HOME/zeta/zellij.kdl"
[ "$(proj session zeta --print-layout)" = "// mine" ] || fail "project zellij.kdl ignored"
rm "$PROJ_HOME/zeta/zellij.kdl"
ok "add-repo opens a tab in a running session; rm-repo leaves tabs alone"

proj mv zeta eta >/dev/null 2>&1
grep -q "^eta live$" "$ZJ_STATE" && ! grep -q "^zeta " "$ZJ_STATE" || fail "mv did not rename the session"
sed -i 's/^eta live$/eta exited/' "$ZJ_STATE"
proj ls | grep -q '^○ eta' || fail "ls does not mark a saved session"
proj archive eta 2>/dev/null
! grep -q "^eta " "$ZJ_STATE" || fail "archive kept the saved session"
echo "theta live" >>"$ZJ_STATE"
proj new theta >/dev/null 2>&1
proj archive theta 2>&1 | grep -q 'still running' || fail "archive did not mention the live session"
grep -q "^theta live$" "$ZJ_STATE" || fail "archive touched a live session"
: >"$ZJ_LOG"
PROJ_ZELLIJ=0 proj new iota -r app --no-fetch >/dev/null 2>&1
expect_fail env PROJ_ZELLIJ=0 "$PROJ_BIN" session iota -d
PROJ_ZELLIJ=0 proj ls | grep -q '^iota' || fail "ls with zellij off"
[ ! -s "$ZJ_LOG" ] || fail "zellij called while off: $(cat "$ZJ_LOG")"
ok "mv renames, archive retires saved sessions, and PROJ_ZELLIJ=0 turns it off"

[ -z "$(git -C "$PROJ_HOME" status --porcelain)" ] || fail "projects repo dirty at end: $(git -C "$PROJ_HOME" status --porcelain)"
[ "$(git -C "$PROJ_HOME" log --oneline | wc -l)" -ge 8 ] || fail "expected a commit per operation"
proj --no-commit ls --json | python3 -c 'import json,sys; json.load(sys.stdin)' || fail "ls --json"
ok "every operation is committed"

echo "all proj tests passed"
