# Runs vulnscan-inventory.sh ($1) on canned containers, with a fake docker and
# ssh. Part of building any host that imports vulnscan.nix, so CI runs it.
set -euo pipefail
script=$1
work=$(mktemp -d)
mkdir "$work/bin"
export WORK=$work PATH="$work/bin:$PATH"

fake() {
  { echo "#!$BASH"; cat; } >"$work/bin/$1"
  chmod +x "$work/bin/$1"
}
# The only docker call outside INVENTORY_CMD
fake docker <<'FAKE'
[[ "$1" == save && $# == 2 ]] || { echo "wrong call: $*" >&2; exit 1; }
echo "$2" | tee -a "$WORK/saved"
FAKE
fake ssh <<<'cat "$WORK/raw"'
# The test may run as root, and has no vulnscan group
fake chgrp <<<'exit 0'

cat >"$work/exposure.json" <<'JSON'
{"here": {"internetFacing": false, "public": ["listed"]}}
JSON
export VULNSCAN_EXPOSURE=$work/exposure.json
export VULNSCAN_STACK=/srv/stack VULNSCAN_DECLARED='["declared"]'
# shellcheck disable=SC2016
export INVENTORY_CMD='cat "$WORK/raw"'

ago() { date -u -d "@$(($(date +%s) - $1))" +%Y-%m-%dT%H:%M:%S.123456789Z; }
# container NAME CREATED WORKING_DIR: a container of this host, with an image
# of its own
container() {
  jq -nc --arg n "$1" --arg c "$2" --arg d "$3" \
    '["/" + $n, "img/" + $n + ":1", "sha256:" + $n, "bridge", {}, "", $c, $d]'
  jq -nc --arg n "$1" '["sha256:" + $n, ["img/" + $n + "@sha256:" + $n]]'
}
# run ARGS...: one inventory; `names` is then what it included
run() {
  "$BASH" -euo pipefail "$script" "$@" >"$work/out" 2>&1 || { cat "$work/out"; exit 1; }
  names=$(jq -r '[.containers[].name] | join(" ")' "$VULNSCAN_STATE/inventory/$1.json")
}
failed=0
check() {
  if [[ "$2" == "$3" ]]; then
    echo "ok: $1"
  else
    echo "FAILED: $1: got '$2', wanted '$3'"
    failed=1
  fi
}
# included WHAT YES_OR_NO NAME CREATED WORKING_DIR
included() {
  export VULNSCAN_STATE=$work/one VULNSCAN_SPOOL=$work/one-spool
  rm -rf "$VULNSCAN_STATE" "$VULNSCAN_SPOOL"
  container "$3" "$4" "$5" >"$work/raw"
  run here
  check "$1" "$names" "$([[ $2 == no ]] || echo "$3")"
}

new=$(ago 60)
included "the stack's own directory" yes a "$new" /srv/stack
included "a directory in the stack" yes a "$new" /srv/stack/aegis
included "declared by NixOS" yes declared "$new" ""
included "listed as public" yes listed "$new" ""
included "new, and none of those" no a "$new" ""
included "another compose project" no a "$new" /srv/other
included "a path that only starts the same" no a "$new" /srv/stack-x/aegis
included "just under a day old" no a "$(ago 86340)" ""
included "just over a day old" yes a "$(ago 86460)" ""
included "a creation time without a fraction" no a "$(date -u +%Y-%m-%dT%H:%M:%SZ)" ""
included "an unreadable creation time" yes a "yesterday" ""
included "no creation time" yes a "" ""
jq -c 'if length == 8 then .[6] = null | .[7] = null else . end' "$work/raw" >"$work/null"
mv "$work/null" "$work/raw"
run here
check "a null creation time and directory" "$names" a

# A test container comes and goes beside a service
export VULNSCAN_STATE=$work/state VULNSCAN_SPOOL=$work/spool
: >"$work/saved"
container service "$new" /srv/stack/aegis >"$work/raw"
run here
before=$(stat -c '%i %y' "$VULNSCAN_STATE/inventory/here.json")
container "ryuk-123" "$new" "" >>"$work/raw"
run here
check "the test container is left out" "$names" service
check "and logged" "$(grep -c '^left out ryuk-123:' "$work/out")" 1
container service "$new" /srv/stack/aegis >"$work/raw"
run here
check "the inventory file is untouched" "$(stat -c '%i %y' "$VULNSCAN_STATE/inventory/here.json")" "$before"
check "only the service's image was saved" "$(cat "$work/saved")" "sha256:service"
check "and only it is in the spool" "$(ls "$VULNSCAN_SPOOL")" "service.tar"

# Cerberus's rows have no creation time or directory
container remote "$new" "" | jq -c 'if length == 8 then .[:6] else . end' >"$work/raw"
run there someone@there
check "a remote host's containers are all included" "$names" remote
check "with their digest" "$(jq -r '.containers[0].digest' "$VULNSCAN_STATE/inventory/there.json")" "sha256:remote"

exit "$failed"
