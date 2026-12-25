# upgrade-health -- can this host still be reached and does it still serve?
#
# Read-only and needs no root. modules/infra/upgrade-health.nix injects the
# settings (PEERS, GATUS_URL, OUTSIDE, HTTPS) above this file.
#
# Prints a line per check, "<ok|fail|unknown> <name> <detail>", and exits
#   0  all ok
#   1  at least one failed
#   2  none failed, but an outside result is missing

usage() {
  cat >&2 <<EOT
Usage: upgrade-health [--since <epoch seconds>] [<check>...]
       upgrade-health --list     each check and what it asks for

  --since   only count outside results newer than this
  <check>   only run these (default: all)
EOT
  exit 64
}

since=0
if [ "${1:-}" = --since ]; then
  [[ ${2:-} =~ ^[0-9]+$ ]] || usage
  since=$2
  shift 2
fi

all=(tailscale tailnet ssh)
for name in "${!HTTPS[@]}"; do all+=("https:$name"); done
for key in "${OUTSIDE[@]}"; do all+=("outside:$key"); done
if [ "${1:-}" = --list ]; then
  for name in "${all[@]}"; do
    case $name in
    tailnet) echo "$name ${PEERS[*]}" ;;
    https:*) echo "$name ${HTTPS[${name#https:}]}" ;;
    outside:*) echo "$name $GATUS_URL" ;;
    *) echo "$name" ;;
    esac
  done
  exit 0
fi
[ $# -gt 0 ] || set -- "${all[@]}"

failed=0
unknown=0
say() {
  echo "$*"
  case $1 in
  fail) failed=1 ;;
  unknown) unknown=1 ;;
  esac
}

tailscale_status() {
  timeout 10 tailscale status --json --peers=false 2>/dev/null
}

check_tailscale() {
  local state
  state=$(tailscale_status | jq -r '"\(.BackendState) online=\(.Self.Online)"') || state=
  if [ "$state" = "Running online=true" ]; then
    say ok tailscale "$state"
  else
    say fail tailscale "${state:-no answer from tailscaled}"
  fi
}

# Does any other machine answer over the tailnet? tailscaled can be online
# while the host's own traffic goes nowhere, and then Gatus can't be asked.
check_tailnet() {
  local peer
  for peer in "${PEERS[@]}"; do
    if ping -c 2 -W 3 "$peer" >/dev/null 2>&1; then
      say ok tailnet "$peer answers"
      return
    fi
  done
  say fail tailnet "no answer from ${PEERS[*]}"
}

# sshd's greeting on the tailnet address, from this host. That doesn't cross
# the firewall's tailscale0 rules; the outside checks do.
check_ssh() {
  local ip banner
  ip=$(tailscale_status | jq -er '.TailscaleIPs[0]') || {
    say fail ssh "no tailnet address"
    return
  }
  # shellcheck disable=SC2016
  banner=$(timeout 10 bash -c 'exec 3<>"/dev/tcp/$1/22" && read -r line <&3 && echo "$line"' _ "$ip" 2>/dev/null) || banner=
  case $banner in
  SSH-2.0-*) say ok ssh "$ip" ;;
  *) say fail ssh "no SSH greeting on $ip" ;;
  esac
}

# Through this host's nginx, whatever public DNS says
check_https() {
  local url=${HTTPS[$1]:-} host error
  [ -n "$url" ] || usage
  host=${url#https://}
  host=${host%%/*}
  if error=$(curl -fsS -m 10 -o /dev/null --resolve "$host:443:127.0.0.1" "$url" 2>&1); then
    say ok "https:$1" "$url"
  else
    say fail "https:$1" "$error"
  fi
}

# What Aegis's Gatus last saw. It going away isn't this host's failure.
check_outside() {
  local body result time success
  if ! body=$(curl -fsS -m 10 "$GATUS_URL/api/v1/endpoints/$1/statuses" 2>&1); then
    say unknown "outside:$1" "$body"
    return
  fi
  if ! result=$(jq -er '.results[-1] | "\(.timestamp) \(.success)"' <<<"$body" 2>/dev/null) ||
    ! time=$(date -d "${result% *}" +%s 2>/dev/null); then
    say unknown "outside:$1" "no result in Gatus's answer"
    return
  fi
  success=${result##* }
  # Gatus checks every minute; anything much older says nothing about now
  if [ "$time" -le "$since" ] || [ "$time" -lt "$(($(date +%s) - 300))" ]; then
    say unknown "outside:$1" "no new result since $(date -d "@$time" +%T)"
  elif [ "$success" = true ]; then
    say ok "outside:$1" "at $(date -d "@$time" +%T)"
  else
    say fail "outside:$1" "at $(date -d "@$time" +%T)"
  fi
}

for check; do
  case $check in
  tailscale) check_tailscale ;;
  tailnet) check_tailnet ;;
  ssh) check_ssh ;;
  https:*) check_https "${check#https:}" ;;
  outside:*) check_outside "${check#outside:}" ;;
  *) usage ;;
  esac
done

[ "$failed" = 0 ] || exit 1
[ "$unknown" = 0 ] || exit 2
