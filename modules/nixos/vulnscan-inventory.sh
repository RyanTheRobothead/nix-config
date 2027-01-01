# vulnscan-inventory -- record which images a host is running
#
#   vulnscan-inventory <host>              this host, via the Docker socket
#   vulnscan-inventory <host> <ssh-dest>   a remote host, over SSH
#
# Writes <state>/inventory/<host>.json: every running container (but for those
# left out, below) with its image,
# the registry digest it was pinned by, its published ports and its exposure
# (public, tailnet or local, from exposure.json). For this host it also saves
# each new image with `docker save` into the spool, keyed by that digest, so the
# scanners read image files without the Docker socket or a registry pull.
#
# Tests and agents start containers on this host too, often under a new name
# each time, and each would bring its image's old findings back as new alerts.
# So a container here is only included if it is a service (of the compose
# stack, declared by NixOS, or listed as public in exposure.json) or was
# created at least a day ago, which catches one started by hand and forgotten.
# A remote host's are all included.
#
# INVENTORY_CMD and the defaults (VULNSCAN_*_DEFAULT) are injected above this
# file by the NixOS module. Every default can be overridden by an env var.

: "${VULNSCAN_STATE_DEFAULT:=/var/lib/vulnscan}"
: "${VULNSCAN_SPOOL_DEFAULT:=/var/cache/vulnscan/images}"
: "${VULNSCAN_EXPOSURE_DEFAULT:=/etc/vulnscan/exposure.json}"
: "${VULNSCAN_GROUP_DEFAULT:=vulnscan}"
: "${VULNSCAN_STACK_DEFAULT:=/home/luckierdodge/repos/dockerfiles}"
: "${VULNSCAN_DECLARED_DEFAULT:=[]}"
: "${VULNSCAN_MIN_AGE_DEFAULT:=86400}"

STATE="${VULNSCAN_STATE:-$VULNSCAN_STATE_DEFAULT}"
SPOOL="${VULNSCAN_SPOOL:-$VULNSCAN_SPOOL_DEFAULT}"
EXPOSURE="${VULNSCAN_EXPOSURE:-$VULNSCAN_EXPOSURE_DEFAULT}"
GROUP="${VULNSCAN_GROUP:-$VULNSCAN_GROUP_DEFAULT}"
SSH_KEY="${VULNSCAN_SSH_KEY:-}"
# The compose stack's directory, NixOS's containers as a JSON array of names,
# and the age in seconds from which any container is included
STACK="${VULNSCAN_STACK:-$VULNSCAN_STACK_DEFAULT}"
DECLARED="${VULNSCAN_DECLARED:-$VULNSCAN_DECLARED_DEFAULT}"
MIN_AGE="${VULNSCAN_MIN_AGE:-$VULNSCAN_MIN_AGE_DEFAULT}"

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  echo "usage: vulnscan-inventory <host> [<ssh-dest>]" >&2
  exit 2
fi
HOST="$1"
DEST="${2:-}"

umask 027

# The scanners read what the root unit writes, but never own it
share() {
  chmod 0640 "$@"
  if [ "$(id -u)" = 0 ]; then chgrp "$GROUP" "$@"; fi
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# One JSON array per line: [name, image, imageId, networkMode, ports, service]
# for each container, then [imageId, repoDigests] for each image in use. This
# host's containers also have [..., created, composeWorkingDir]
if [ -n "$DEST" ]; then
  # The remote side's authorized_keys forces INVENTORY_CMD; nothing else runs
  ssh_opts=(-o BatchMode=yes -o StrictHostKeyChecking=yes -o IdentitiesOnly=yes)
  if [ -n "$SSH_KEY" ]; then ssh_opts+=(-i "$SSH_KEY"); fi
  ssh "${ssh_opts[@]}" "$DEST" inventory >"$tmp/raw"
else
  # Not sh: a systemd unit's PATH has only the runtime inputs
  "$BASH" -c "$INVENTORY_CMD" >"$tmp/raw"
fi

jq -s --arg host "$HOST" --slurpfile exposure "$EXPOSURE" \
  --arg stack "$STACK" --argjson declared "$DECLARED" --argjson minAge "$MIN_AGE" '
  # Docker writes fractions of a second, which fromdateiso8601 rejects. An age
  # that cannot be read counts as old: when in doubt, scan
  def old:
    (try (sub("\\.[0-9]+"; "") | fromdateiso8601) catch 0) <= now - $minAge;

  (($exposure[0][$host].public // []) + $declared) as $services
  | map(select(length == 8)
      | . as [$name0, $_image, $_id, $_net, $_ports, $_service, $created, $dir]
      | ($name0 | ltrimstr("/")) as $name
      | select(
          (($services | index($name)) != null
            or (($dir // "") + "/" | startswith($stack + "/"))
            or ($created | old))
          | not)
      | $name0) as $leftOut
  | {
      rows: map(select(length == 2 or (.[0] as $n | $leftOut | index($n)) == null)),
      leftOut: ($leftOut | map(ltrimstr("/")) | sort)
    }
' "$tmp/raw" >"$tmp/rows.json"

jq -r '.leftOut[] | "left out \(.): not a service, and too new"' "$tmp/rows.json"

jq --arg host "$HOST" --slurpfile exposure "$EXPOSURE" '
  # Repository part of an image reference: no tag or digest, Docker Hub
  # spelled the short way, so "docker.io/library/postgres:16" is "postgres"
  def repo:
    sub("@sha256:.*$"; "") | sub(":[^/:]*$"; "")
    | sub("^docker\\.io/"; "") | sub("^library/"; "");

  ($exposure[0][$host] // {internetFacing: false, public: []}) as $e
  | .rows
  | (map(select(length == 2) | {key: .[0], value: (.[1] // [])}) | from_entries)
    as $digests
  | [ .[] | select(length >= 6)
      | . as [$name0, $image, $id, $net, $ports, $service]
      | ($name0 | ltrimstr("/")) as $name
      | ($digests[$id] // []) as $rd
      # The digest it was pinned by: the RepoDigest of the repo it was started
      # from, any RepoDigest, or the image ID for an image never pushed
      | (([$rd[] | select(repo == ($image | repo))] + $rd)[0] // $id
          | sub("^.*@"; "")) as $digest
      | [($ports // {})[] | (. // [])[] | .HostIp] as $binds
      | ($binds | any(. == "0.0.0.0" or . == "::" or . == "")) as $everywhere
      | ($e.public | index($name)) as $listed
      | {
          name: $name,
          service: $service,
          image: $image,
          imageId: $id,
          repoDigests: $rd,
          digest: $digest,
          networkMode: $net,
          ports: $ports,
          exposure: (
            if $listed != null or ($e.internetFacing and $everywhere) then "public"
            elif ($binds | length) == 0 and ($net | test("^(host|container:)") | not)
            then "local"
            else "tailnet"
            end),
          # Public only because it binds every interface: nobody decided that
          unlistedPublic: ($listed == null and $e.internetFacing and $everywhere)
        }
    ]
  | {host: $host, generated: (now | todate), containers: sort_by(.name)}
' "$tmp/rows.json" >"$tmp/inventory.json"

jq -r '.containers[] | select(.unlistedPublic) | .name' "$tmp/inventory.json" |
  while read -r name; do
    echo "warning: $HOST/$name publishes on every interface of an internet-facing host but isn't listed in exposure.nix" >&2
  done

count=$(jq '.containers | length' "$tmp/inventory.json")
mkdir -p "$STATE/inventory"
current="$STATE/inventory/$HOST.json"
# Rewriting triggers a scan, so leave the file alone when nothing changed;
# its generated time is then when the containers last changed
if [ -e "$current" ] &&
  jq -e --slurpfile new "$tmp/inventory.json" \
    '.containers == $new[0].containers' "$current" >/dev/null; then
  echo "$HOST: $count containers, unchanged"
else
  # inventory/ is shared with the vulnscan user: mktemp never reuses a name
  # someone else planted, and mv replaces the old file without following it
  new=$(mktemp "$STATE/inventory/.$HOST.XXXXXX")
  cat "$tmp/inventory.json" >"$new"
  share "$new"
  mv -f "$new" "$current"
  echo "$HOST: $count containers"
fi

# Remote images are pulled by digest from their registry when scanned
[ -z "$DEST" ] || exit 0

mkdir -p "$SPOOL"
jq -r '.containers | unique_by(.digest)[] | "\(.digest) \(.imageId)"' \
  "$tmp/inventory.json" >"$tmp/images"

while read -r digest id; do
  f="$SPOOL/${digest#sha256:}.tar"
  [ -e "$f" ] && continue
  echo "saving $digest ($id)"
  docker save "$id" >"$f.part"
  share "$f.part"
  mv "$f.part" "$f"
done <"$tmp/images"

# Drop images nothing runs any more, and any save cut short
for f in "$SPOOL"/*.tar "$SPOOL"/*.part; do
  [ -e "$f" ] || continue
  digest="sha256:$(basename "$f" .tar)"
  case "$f" in
  *.part) ;;
  *) grep -q "^$digest " "$tmp/images" && continue ;;
  esac
  echo "removing $(basename "$f")"
  rm -f "$f"
done
