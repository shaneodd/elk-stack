#!/usr/bin/env bash
# update-checker — reports pending OS updates for this host to the ELK inventory
# pipeline (asset-inventory). Read-only: it only *queries* the package manager,
# never installs anything. No dependencies beyond bash + curl + the distro's
# package manager; JSON is built without jq.
#
# This script is an adapter to schema/asset-document.json — the one place where
# this host's private facts become asset-document field names. The contract is
# machine-checked: python3 scripts/check-agent-payload.py runs this script with
# DRY_RUN=1 and diffs the emitted document against the spec.
#
# Install (as root):  ./install.sh http://<elk-host>:9601/
# Manual test:       UPDATE_CHECKER_URL=http://<elk-host>:9601/ ./update-checker.sh
# Contract check:    DRY_RUN=1 ./update-checker.sh   # print doc, no pkg query, no POST

set -uo pipefail

INGEST_URL="${UPDATE_CHECKER_URL:-http://localhost:9601/}"
DRY_RUN="${DRY_RUN:-0}"
AGENT_VERSION="1.0.0"
NOW=$(date -u +%FT%T.000Z)

# ---------- identity ----------
# Doc id must match what netdisco computes for this machine: the MAC of the NIC
# on the default route, normalised lowercase. Falls back to the source IP.
NIC=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
MAC=""
[[ -n "${NIC:-}" && -r "/sys/class/net/$NIC/address" ]] && MAC=$(tr 'A-Z' 'a-z' < "/sys/class/net/$NIC/address")
SRC_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
DOC_ID="mac:$MAC"; [[ -z "$MAC" ]] && DOC_ID="ip:${SRC_IP:-unknown}"
HOST_NAME=$(hostname 2>/dev/null || echo unknown)

OS_FAMILY=""; OS_PLATFORM=""; OS_VERSION=""
if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  OS_PLATFORM=${PRETTY_NAME:-$ID}
  OS_VERSION=${VERSION_ID:-}
  case ${ID:-} in
    debian|ubuntu|linuxmint|raspbian|pop) OS_FAMILY=debian ;;
    fedora|rhel|centos|rocky|alma|amzn)   OS_FAMILY=redhat ;;
    arch|manjaro|endeavouros)             OS_FAMILY=arch ;;
    *) OS_FAMILY=${ID:-unknown} ;;
  esac
fi
KERNEL=$(uname -r)

# ---------- pending updates -> TSV on stdout ----------
# Columns: package \t current \t candidate \t security(true/false)
list_updates() {
  if command -v apt >/dev/null 2>&1; then
    # "name/suite  candidate  arch [upgradable from: 1.2]" ; suites with
    # "security" in the name (e.g. jammy-security) mark security updates.
    apt-get update -qq -o Acquire::Retries=2 >/dev/null 2>&1 || true
    LC_ALL=C apt list --upgradable 2>/dev/null | awk '
      /upgradable from:/ {
        split($1, a, "/"); pkg=a[1]; suite=a[2];
        cand=$2;
        cur=$0; sub(/.*upgradable from: /, "", cur); sub(/\].*/, "", cur);
        sec = (suite ~ /security/) ? "true" : "false";
        printf "%s\t%s\t%s\t%s\n", pkg, cur, cand, sec
      }'
  elif command -v dnf >/dev/null 2>&1; then
    # "pkgname.arch  version  repo"; security = pkgname prefix found among
    # packages listed by `dnf updateinfo list security` (advisory-level match).
    local sec_pkgs
    sec_pkgs=$(dnf -q updateinfo list security 2>/dev/null | awk '{print $NF}')
    dnf -q check-update 2>/dev/null | awk -v sec="$sec_pkgs" '
      NF==3 && $1 ~ /\.[a-z0-9_]+$/ && $2 != "" {
        pkg=$1; sub(/\.[^.]+$/, "", pkg);
        s = (index(sec, pkg "-") > 0) ? "true" : "false";
        printf "%s\t\t%s\t%s\n", pkg, $2, s
      }'
  elif command -v pacman >/dev/null 2>&1; then
    # checkupdates (pacman-contrib) preferred; -Qu needs synced dbs, plain fallback.
    { checkupdates 2>/dev/null || pacman -Qu 2>/dev/null; } | awk '
      NF >= 3 && $2 ~ /[0-9]/ {
        pkg=$1; cur=$2; cand=$NF;
        sub(/\[[^]]*\][[:space:]]*$/, "", cand);      # drop "[ignored]"
        if (cand == "->" || cand ~ /^\[/) cand=$(NF-1);
        if (pkg ~ /=/) { split(pkg, a, "="); pkg=a[1]; cur=""; cand=a[2] }
        if (cand ~ /[0-9]/) printf "%s\t%s\t%s\tfalse\n", pkg, cur, cand
      }'
  else
    echo "update-checker: no supported package manager found" >&2
    exit 1
  fi
}

# ---------- build one NDJSON doc (jq-free, esc() keeps strings safe) ----------
esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

TSV=$(mktemp); trap 'rm -f "$TSV"' EXIT
if [[ "$DRY_RUN" == "1" ]]; then
  : > "$TSV"                       # contract check: skip the package query entirely
else
  list_updates > "$TSV" 2>/dev/null || true
fi

COUNT=$(grep -c . "$TSV" || true)
SECCOUNT=$(awk -F'\t' '$4=="true"' "$TSV" | grep -c . || true)
STATUS=current; (( COUNT > 0 )) && STATUS=pending

ITEMS=$(head -50 "$TSV" | awk -F'\t' '
  function e(s) { gsub(/\\/, "\\\\", s); gsub(/"/, "\\\"", s); return s }
  { if (NR>1) printf ",";
    printf "{\"package\":\"%s\",\"current\":\"%s\",\"candidate\":\"%s\",\"security\":%s}", e($1), e($2), e($3), ($4=="true"?"true":"false") }')

IP_JSON="[]"; [[ -n "${SRC_IP:-}" ]] && IP_JSON="[\"$SRC_IP\"]"
MAC_JSON=null;   [[ -n "$MAC" ]]     && MAC_JSON="\"$MAC\""

DOC=$(cat <<EOF
{"_id":"$(esc "$DOC_ID")","source_feed":"linux-agent",
 "host":{"name":"$(esc "$HOST_NAME")","hostname":"$(esc "$HOST_NAME")","mac":$MAC_JSON,"ip":$IP_JSON,
         "os":{"platform":"$(esc "$OS_PLATFORM")","family":"$(esc "$OS_FAMILY")","version":"$(esc "$OS_VERSION")","kernel":"$(esc "$KERNEL")"}},
 "agent":{"present":true,"type":"update-checker","version":"$AGENT_VERSION","os_family":"$(esc "$OS_FAMILY")","kernel":"$(esc "$KERNEL")","checked_at":"$NOW"},
 "updates":{"status":"$STATUS","available_count":$COUNT,"security_count":$SECCOUNT,"checked_at":"$NOW","items":[$ITEMS]}}
EOF
)
# NDJSON: exactly one line per document — strip the heredoc's layout newlines
# (they are outside any string, so deleting them is safe).
DOC=$(printf '%s' "$DOC" | tr -d '\n')

if [[ "$DRY_RUN" == "1" ]]; then
  printf '%s\n' "$DOC"
  exit 0
fi

if printf '%s\n' "$DOC" | curl -fsS -m 30 --retry 3 --retry-delay 10 -X POST \
     -H 'Content-Type: text/plain' --data-binary @- "$INGEST_URL" >/dev/null; then
  echo "update-checker: posted $DOC_ID (count=$COUNT sec=$SECCOUNT)"
else
  echo "update-checker: ERROR POST to $INGEST_URL failed" >&2
  exit 1
fi
