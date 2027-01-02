#!/usr/bin/env bash
# netdisco — periodic LAN discovery, one current-state doc per device.
#
# Quick pass (every NETDISCO_INTERVAL s):
#   arp-scan  -> IP+MAC+vendor for everything on the local link(s)
#   nmap -sn  -> live IPs beyond the router (no MAC available there)
#   dig -x    -> reverse-DNS names (parallel, short timeouts)
# Deep pass (optional, once per NETDISCO_DEEP_HOURS when NETDISCO_DEEP=true):
#   nmap -sV -O -> open ports, service versions, OS guess, category heuristics
#
# Each device is POSTed as one NDJSON line to the Logstash inventory endpoint
# (9601), which merges it into asset-inventory (doc id = mac:<mac> else ip:<addr>).
#
# This script is an adapter to schema/asset-document.json — the one place where
# nmap/arp-scan's private output becomes asset-document field names. The
# contract is machine-checked: python3 scripts/check-agent-payload.py runs this
# script with DRY_RUN=1 and diffs the emitted documents against the spec.

set -uo pipefail

INTERVAL="${NETDISCO_INTERVAL:-900}"
DEEP="${NETDISCO_DEEP:-false}"
DEEP_HOURS="${NETDISCO_DEEP_HOURS:-24}"
INGEST_URL="${NETDISCO_INGEST_URL:-http://127.0.0.1:9601/}"
STATE_DIR="${NETDISCO_STATE_DIR:-/var/lib/netdisco}"
[[ "${DRY_RUN:-0}" == "1" ]] || mkdir -p "$STATE_DIR"   # contract check writes nothing

log() { printf '[netdisco] %s %s\n' "$(date -u +%FT%TZ)" "$*"; }

GATEWAY_IP=$(ip route 2>/dev/null | awk '/default/ {print $3; exit}')

# Subnets to sweep: NETDISCO_SUBNETS if set, else connected IPv4 subnets from host
# routes minus docker/veth plumbing (sweeping br-* would only index ELK containers).
subnets() {
  if [[ -n "${NETDISCO_SUBNETS:-}" ]]; then
    printf '%s\n' $NETDISCO_SUBNETS
  else
    ip -o -4 route show scope link | awk '$0 !~ /docker|br-|veth|virbr/ {print $1}'
  fi
}

declare -A IP2MAC IP2VENDOR IP2NAME METHODS

# ---------- quick pass ----------
quick_pass() {
  local subnet
  IP2MAC=(); IP2VENDOR=(); IP2NAME=(); METHODS=()
  while read -r subnet; do
    [[ -z "$subnet" ]] && continue

    # arp-scan prints: IP \t MAC \t Vendor  (vendor may be "(Unknown)")
    timeout 240 arp-scan --retry=1 --timeout=400 "$subnet" 2>/dev/null \
      | awk -F'\t' '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $1"\t"$2"\t"$3}' \
      > "$STATE_DIR/arp" || true
    while IFS=$'\t' read -r ip mac vendor; do
      [[ -n "$ip" ]] || continue
      IP2MAC[$ip]=${mac,,}
      [[ -n "$vendor" && "$vendor" != "-" ]] && IP2VENDOR[$ip]=$vendor
      METHODS[$ip]="${METHODS[$ip]:+${METHODS[$ip]},}arp"
    done < "$STATE_DIR/arp" 2>/dev/null

    # Ping sweep catches hosts routed beyond the router (no L2, hence no MAC).
    timeout 240 nmap -sn -n -T4 --max-parallelism 50 -oG - "$subnet" 2>/dev/null \
      | awk '/\tStatus: Up/ && !/Ignored/ {print $2}' > "$STATE_DIR/ping" || true
    while read -r ip; do
      [[ -n "$ip" ]] || continue
      METHODS[$ip]="${METHODS[$ip]:+${METHODS[$ip]},}ping"
    done < "$STATE_DIR/ping" 2>/dev/null
  done < <(subnets)

  # Reverse DNS in parallel; the LAN resolver's PTR usually carries DHCP names.
  printf '%s\n' "${!METHODS[@]}" | grep . | sort -u > "$STATE_DIR/hosts"
  < "$STATE_DIR/hosts" xargs -P 8 -I{} sh -c \
    'n=$(dig +short +time=1 +tries=1 -x "{}" 2>/dev/null | head -1 | sed "s/\.$//"); [ -n "$n" ] && printf "%s\t%s\n" "{}" "$n"' \
    > "$STATE_DIR/names" 2>/dev/null || true
  while IFS=$'\t' read -r ip name; do IP2NAME[$ip]=$name; done < "$STATE_DIR/names" 2>/dev/null
  log "quick pass: $(grep -c . "$STATE_DIR/hosts" || echo 0) hosts up"
}

build_quick_doc() {  # ip -> one NDJSON line
  local ip=$1
  local mac="${IP2MAC[$ip]:-}" vendor="${IP2VENDOR[$ip]:-}" \
        name="${IP2NAME[$ip]:-}" methods="${METHODS[$ip]:-ping}"
  [[ -n "$methods" ]] || methods=ping
  local id="ip:$ip"; [[ -n "$mac" ]] && id="mac:$mac"
  jq -cn \
    --arg id "$id" --arg mac "$mac" --arg vendor "$vendor" --arg name "$name" \
    --arg ip "$ip" --arg methods "$methods" --arg ts "$(date -u +%FT%T.000Z)" '
    {_id: $id, source_feed: "netdisco",
     host: {mac: (if $mac=="" then null else $mac end), ip: [$ip],
            name: (if $name=="" then null else $name end)},
     device: {manufacturer: (if $vendor=="" then null else $vendor end)},
     netdisco: {methods: ($methods | split(",") | unique), last_scan: $ts}}
    | del(.. | nulls)'
}

post() {  # $1 = NDJSON file, $2 = label
  local file=$1 lines
  lines=$(grep -c . "$file" || true)
  (( lines > 0 )) || { log "$2: nothing to send"; return 0; }
  if curl -fsS -m 30 --retry 2 --retry-delay 5 -X POST \
       -H 'Content-Type: text/plain' --data-binary "@$file" "$INGEST_URL" >/dev/null; then
    log "$2: POSTed $lines device(s)"
  else
    log "WARN $2: POST to $INGEST_URL failed; will retry next cycle"
  fi
}

# ---------- deep pass ----------
# ports-string format: " tcp/22 ssh OpenSSH 8.9p1  tcp/443 https ..."
category() {  # $1=ports $2=ip $3=vendor -> category or ""
  local ports=$1 ip=$2 vendor=${3,,}
  [[ -n "$GATEWAY_IP" && "$ip" == "$GATEWAY_IP" ]] && { echo router; return; }
  case "$ports" in *" tcp/554 "*|*" tcp/8554 "*) echo camera; return;; esac
  case "$ports" in *" tcp/631 "*|*" tcp/9100 "*|*" tcp/515 "*) echo printer; return;; esac
  case "$ports" in *" tcp/5060 "*|*" tcp/5061 "*) echo voip; return;; esac
  case "$vendor" in
    *espressif*|*tuya*|*xiaomi*|*sonoff*|*broadlink*|*signify*|*ikea*|*shenzhen*) echo iot; return;;
  esac
  echo ""
}

build_deep_doc() {  # id ports os category -> one NDJSON line
  local id=$1 ports=$2 os=$3 catv=$4
  jq -cn --arg id "$id" --arg ports "$ports" --arg os "$os" --arg cat "$catv" \
         --arg ts "$(date -u +%FT%T.000Z)" '
    {_id: $id, source_feed: "netdisco",
     device: {category: (if $cat=="" then null else $cat end),
              os: (if $os=="" then null else $os end)},
     netdisco: {open_ports: ($ports | split(" ") | map(select(. != ""))),
                deep_scan: $ts}}
    | del(.. | nulls)'
}

deep_pass() {
  [[ -s "$STATE_DIR/hosts" ]] || return 0
  log "deep pass: nmap -sV -O on $(grep -c . "$STATE_DIR/hosts") host(s)"
  # awk folds nmap's XML into one line per host: ip|portlist|osGuess
  timeout 3600 nmap -sV -O -Pn -n -T4 --top-ports 200 --version-light \
      --host-timeout 120s --max-parallelism 10 -oX - $(grep . "$STATE_DIR/hosts") 2>/dev/null \
  | awk '
      /<host /          { ip=""; ports=""; os=""; p=""; pr="" }
      /addrtype="ipv4"/ { match($0, /addr="[^"]+"/); ip=substr($0, RSTART+6, RLENGTH-7) }
      /<port /          {
          if (match($0, /portid="[^"]+"/))   p=substr($0, RSTART+8, RLENGTH-9)
          if (match($0, /protocol="[^"]+"/)) pr=substr($0, RSTART+10, RLENGTH-11)
      }
      /<service /       {
          s = pr "/" p
          if (match($0, /name="[^"]+"/))    s=s" " substr($0, RSTART+6, RLENGTH-7)
          if (match($0, /product="[^"]+"/)) s=s" " substr($0, RSTART+9, RLENGTH-10)
          if (match($0, /version="[^"]+"/)) s=s" " substr($0, RSTART+9, RLENGTH-10)
          ports=ports" " s
      }
      /<osmatch /       { if (os=="" && match($0, /name="[^"]+"/)) os=substr($0, RSTART+6, RLENGTH-7) }
      /<\/host>/        { if (ip!="") print ip "|" ports "|" os }
  ' > "$STATE_DIR/deep" 2>/dev/null || true

  : > "$STATE_DIR/deep.ndjson"
  local ip ports os catv id mac
  while IFS='|' read -r ip ports os; do
    [[ -n "$ip" ]] || continue
    mac="${IP2MAC[$ip]:-}"; id="ip:$ip"; [[ -n "$mac" ]] && id="mac:$mac"
    catv=$(category "$ports" "$ip" "${IP2VENDOR[$ip]:-}")
    build_deep_doc "$id" "$ports" "$os" "$catv" >> "$STATE_DIR/deep.ndjson"
  done < "$STATE_DIR/deep"
  post "$STATE_DIR/deep.ndjson" "deep pass"
  date +%s > "$STATE_DIR/last_deep"
}

deep_due() {
  [[ "$DEEP" == "true" ]] || return 1
  local last; last=$(cat "$STATE_DIR/last_deep" 2>/dev/null || echo 0)
  (( $(date +%s) - last >= DEEP_HOURS * 3600 ))
}

# ---------- contract check ----------
# DRY_RUN=1: print one quick and one deep document from canned values — no
# discovery, no POST. The real builders produce them, so this is exactly what
# python3 scripts/check-agent-payload.py validates against the asset spec.
if [[ "${DRY_RUN:-0}" == "1" ]]; then
  IP2MAC=([192.0.2.10]="aa:bb:cc:dd:ee:ff")
  IP2VENDOR=([192.0.2.10]="Example Vendor")
  IP2NAME=([192.0.2.10]="dry.example")
  METHODS=([192.0.2.10]="arp,ping")
  build_quick_doc 192.0.2.10
  build_deep_doc "mac:aa:bb:cc:dd:ee:ff" " tcp/22 ssh OpenSSH 9.6p1  tcp/443 https" "Linux 5.15" "router"
  exit 0
fi

# ---------- main loop ----------
log "start: subnets=[$(subnets | tr '\n' ' ')] interval=${INTERVAL}s deep=${DEEP}"
sleep 5   # let Logstash bind :9601
while :; do
  quick_pass
  : > "$STATE_DIR/quick.ndjson"
  while read -r ip; do
    [[ -n "$ip" ]] || continue
    build_quick_doc "$ip" >> "$STATE_DIR/quick.ndjson"
    # One line per responding device so `docker logs netdisco01` is a readable
    # report: which IP came back, its reverse-DNS name, MAC, and how we saw it.
    log "up: ip=${ip} name=${IP2NAME[$ip]:--} mac=${IP2MAC[$ip]:--} via=$(tr ',' '\n' <<<"${METHODS[$ip]:-ping}" | sort -u | paste -sd,)"
  done < <(grep . "$STATE_DIR/hosts" || true)
  post "$STATE_DIR/quick.ndjson" "quick pass"
  if deep_due; then deep_pass; fi
  sleep "$INTERVAL"
done
