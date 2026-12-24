#!/usr/bin/env bash
# Compare every record in dnsconfig.js with what a nameserver actually serves.
#
#   dns/verify.sh <zone> [nameserver]
#   dns/verify.sh --offline
#
# The nameserver defaults to the zone's first public NS, so with no argument
# this checks what the internet sees today. Point it at ns1.desec.io to check
# deSEC before switching nameservers. Exits non-zero if any record set
# differs; TTL-only differences are reported but don't fail.
#
# --offline only checks that this script can still read DNSControl's output,
# for every zone. print-ir's format is internal to DNSControl and has changed
# between major versions, so PRs run this to catch it before a merge.
set -euo pipefail

usage="usage: dns/verify.sh <zone> [nameserver] | --offline"
zone=${1:?$usage}
cd "$(dirname "$0")"

# name<TAB>type<TAB>ttl<TAB>rdata for one zone, in the presentation format dig
# prints. Fails if a value is missing or doesn't look like that format, rather
# than reporting every live record as different.
expected() {
  dnscontrol print-ir --config dnsconfig.js 2>/dev/null |
    jq -r --arg z "$1" '
      { A: "^[0-9.]+$", AAAA: "^[0-9a-f:.]+$", CNAME: "\\.$",
        MX: "^[0-9]+ [^ ]+\\.$", CAA: "^[0-9]+ [a-z]+ \".*\"$", TXT: "^\".*\"$"
      } as $form
      | [ .domains[] | select(.name == $z) | .records[] | select(.type != "NS") ]
      | if length == 0 then error("no records for zone \($z) in print-ir output") else .[] end
      | ($form[.type] // ".") as $re
      | if (.rdata // "" | test($re)) then .
        else error("cannot read print-ir record, has its format changed? \(tojson)") end
      | [ .name, .type, (.ttl | tostring), .rdata ] | join("\t")' |
    sort -u
}

if [ "$zone" = --offline ]; then
  zones=$(dnscontrol print-ir --config dnsconfig.js 2>/dev/null | jq -r '.domains[].name')
  [ -n "$zones" ] || { echo "no zones in print-ir output" >&2; exit 1; }
  for z in $zones; do
    records=$(expected "$z")
    echo "ok    $z: $(wc -l <<< "$records") records readable"
  done
  exit 0
fi

ns=${2:-$(dig +short NS "$zone" | head -1)}
want_file=$(mktemp)
trap 'rm -f "$want_file"' EXIT
expected "$zone" > "$want_file"

fail=0
while IFS=$'\t' read -r name type; do
  fqdn=$([ "$name" = "@" ] && echo "$zone." || echo "$name.$zone.")
  # A wildcard is checked through a name that only it can answer.
  [ "$name" = "*" ] && fqdn="dns-verify-wildcard-probe.$zone."
  want=$(awk -F'\t' -v n="$name" -v t="$type" '$1 == n && $2 == t { print $4 }' "$want_file" | sort)
  wttl=$(awk -F'\t' -v n="$name" -v t="$type" '$1 == n && $2 == t { print $3 }' "$want_file" | sort -u | head -1)
  answer=$(dig +noall +answer +norecurse "$type" "$fqdn" @"$ns" | awk -v t="$type" '$4 == t')
  have=$(echo "$answer" | awk '{ $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); print }' | sed '/^$/d' | sort)
  have_line=${have//$'\n'/ | }
  httl=$(echo "$answer" | awk 'NR == 1 { print $2 }')
  if [ "$want" != "$have" ]; then
    fail=1
    printf 'DIFF  %-45s %-5s\n  want: %s\n  have: %s\n' "$name" "$type" "${want//$'\n'/ | }" "${have_line:-<nothing>}"
  elif [ "$wttl" != "$httl" ]; then
    printf 'TTL   %-45s %-5s want %s, have %s\n' "$name" "$type" "$wttl" "$httl"
  else
    printf 'ok    %-45s %s\n' "$name" "$type"
  fi
done < <(cut -f1,2 "$want_file" | sort -u)

echo "checked $zone against $ns"
exit $fail
