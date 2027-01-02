#!/bin/sh
# update-checker (OPNsense) — reports pending package/OS updates for this
# router to the ELK inventory pipeline (asset-inventory). Read-only: it only
# *queries* pkg and opnsense-update, never installs anything.
#
# OPNsense is FreeBSD-based: plain /bin/sh (no bash), pkg(8), BSD userland.
# This script is an adapter to schema/asset-document.json — the one place
# where pkg/opnsense-update's private vocabulary becomes asset-document field
# names. The contract is machine-checked: python3 scripts/check-agent-payload.py
# runs this script with DRY_RUN=1 and diffs the emitted document against the
# spec. Same document contract as the Linux agent — see docs/inventory.md.
#
# Install:  see README.md (copy to /usr/local/bin, schedule via
#           System: Settings: Cron in the GUI).
# Test run: UPDATE_CHECKER_URL=http://<elk-host>:9601/ /usr/local/bin/opnsense-update-checker.sh
# Contract: DRY_RUN=1 /usr/local/bin/opnsense-update-checker.sh  # print doc, no pkg query, no POST

INGEST_URL="${UPDATE_CHECKER_URL:-http://localhost:9601/}"
DRY_RUN="${DRY_RUN:-0}"
AGENT_VERSION="1.0.0"
[ -r /usr/local/etc/update-checker.conf ] && . /usr/local/etc/update-checker.conf

NOW=$(date -u +%FT%T.000Z)

# ---------- identity ----------
# Doc id must match netdisco's: MAC of the NIC on the default route, lowercase.
NIC=$(route -n get default 2>/dev/null | awk '/interface:/ {print $2}')
MAC=""
[ -n "$NIC" ] && MAC=$(ifconfig "$NIC" 2>/dev/null | awk '/ether/ {print $2; exit}' | tr 'A-Z' 'a-z')
SRC_IP=$(route -n get default 2>/dev/null | awk '/src:/ {print $2; exit}')
if [ -n "$MAC" ]; then DOC_ID="mac:$MAC"; else DOC_ID="ip:${SRC_IP:-unknown}"; fi

HOST=$(hostname 2>/dev/null | cut -d. -f1)
[ -n "$HOST" ] || HOST=unknown
FQDN=$(hostname 2>/dev/null)
OS_VER=$(opnsense-version 2>/dev/null | head -n 1)
[ -n "$OS_VER" ] || OS_VER=$(uname -sr)
KERNEL=$(uname -r)

# ---------- pending updates (pkg) ----------
# Refresh the catalog (cheap, read-only), then count outdated packages:
# `pkg version -l '<'` lists "< name - pkg ver < needs updating (repo has x)".
# DRY_RUN (contract check) skips every pkg/opnsense-update call: the numbers
# below are placeholders, only the document *shape* is checked.
if [ "$DRY_RUN" = "1" ]; then
  PENDING=0
  TOTAL=0
  SECURITY=0
  OS_UPDATE=0
else
  pkg update -q >/dev/null 2>&1
  PENDING=$(pkg version -v -l '<' 2>/dev/null | grep -c '<' || true)
  [ -n "$PENDING" ] || PENDING=0
  TOTAL=$(pkg query '%o' 2>/dev/null | wc -l | tr -d ' ')
  [ -n "$TOTAL" ] || TOTAL=0

  # Vulnerable packages from the audit DB (skip the vault refresh to stay quick).
  SECURITY=$(pkg audit -q 2>/dev/null | wc -l | tr -d ' ')
  [ -n "$SECURITY" ] || SECURITY=0

  # Pending OS (base/kernel) update heuristic: `opnsense-update -c` prints the
  # newest kernel build in the repo; `opnsense-version -v kernel` the installed
  # one. Different (and both non-empty) means an OS update is pending. Output
  # format varies slightly by release, so compare only digits/dots.
  OS_UPDATE=0
  NEW_BUILD=$(opnsense-update -c 2>/dev/null | head -n 1 | tr -cd '0-9.')
  CUR_BUILD=$(opnsense-version -v kernel 2>/dev/null | tr -cd '0-9.')
  if [ -n "$NEW_BUILD" ] && [ -n "$CUR_BUILD" ] && [ "$NEW_BUILD" != "$CUR_BUILD" ]; then
    OS_UPDATE=1
  fi
fi

# Spec vocabulary: updates.status is current|pending (the enum lives in
# schema/asset-document.json); pkg's "there are updates" maps to pending.
if [ "$PENDING" -gt 0 ] || [ "$SECURITY" -gt 0 ] || [ "$OS_UPDATE" -gt 0 ]; then
  STATUS="pending"
else
  STATUS="current"
fi

# ---------- emit ----------
# One NDJSON line, Content-Type: text/plain (see docs/inventory.md).
json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\001-\037'
}

HOST_X=$(json_escape "$HOST")
FQDN_X=$(json_escape "$FQDN")
OS_X=$(json_escape "$OS_VER")
MAC_JSON="null";              [ -n "$MAC" ]    && MAC_JSON="\"$MAC\""
IP_JSON="[]";                 [ -n "$SRC_IP" ] && IP_JSON="[\"$SRC_IP\"]"
OS_UPDATE_BOOL=false;         [ "$OS_UPDATE" -gt 0 ] && OS_UPDATE_BOOL=true

printf '{"_id":"%s","@timestamp":"%s","source_feed":"opnsense-update-checker","host":{"name":"%s","hostname":"%s","mac":%s,"ip":%s,"os":{"platform":"opnsense","family":"opnsense","version":"%s","kernel":"%s"}},"device":{"category":"router","role":"gateway"},"agent":{"present":true,"type":"update-checker","version":"%s","os_family":"opnsense","kernel":"%s","checked_at":"%s"},"updates":{"status":"%s","available_count":%s,"security_count":%s,"checked_at":"%s","items":[],"packages_total":%s,"os_update_available":%s,"package_manager":"pkg"}}\n' \
  "$DOC_ID" "$NOW" "$HOST_X" "$FQDN_X" "$MAC_JSON" "$IP_JSON" "$OS_X" "$KERNEL" \
  "$AGENT_VERSION" "$KERNEL" "$NOW" \
  "$STATUS" "$PENDING" "$SECURITY" "$NOW" "$TOTAL" "$OS_UPDATE_BOOL" \
  > /tmp/update-checker.ndjson

if [ "$DRY_RUN" = "1" ]; then
  cat /tmp/update-checker.ndjson
  rm -f /tmp/update-checker.ndjson
  exit 0
fi

if curl -fsS -m 15 -H 'Content-Type: text/plain' \
     --data-binary @/tmp/update-checker.ndjson "$INGEST_URL"; then
  :
else
  # Non-fatal: the next scheduled run retries. Log to syslog for visibility.
  logger -t update-checker "POST to $INGEST_URL failed"
fi
rm -f /tmp/update-checker.ndjson
