#!/bin/sh
# update-checker (OPNsense) — reports pending package/OS updates for this
# router to the ELK inventory pipeline (asset-inventory). Read-only: it only
# *queries* pkg and opnsense-update, never installs anything.
#
# OPNsense is FreeBSD-based: plain /bin/sh (no bash), pkg(8), BSD userland.
# Same output contract as the Linux agent — see docs/inventory.md.
#
# Install:  see README.md (copy to /usr/local/bin, schedule via
#           System: Settings: Cron in the GUI).
# Test run: UPDATE_CHECKER_URL=http://<elk-host>:9601/ /usr/local/bin/opnsense-update-checker.sh

INGEST_URL="${UPDATE_CHECKER_URL:-http://localhost:9601/}"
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

# ---------- pending updates (pkg) ----------
# Refresh the catalog (cheap, read-only), then count outdated packages:
# `pkg version -l '<'` lists "< name - pkg ver < needs updating (repo has x)".
pkg update -q >/dev/null 2>&1
PENDING=$(pkg version -v -l '<' 2>/dev/null | grep -c '<' || true)
[ -n "$PENDING" ] || PENDING=0
TOTAL=$(pkg query '%o' 2>/dev/null | wc -l | tr -d ' ')
[ -n "$TOTAL" ] || TOTAL=0

# Vulnerable packages from the audit DB (skip the vault refresh to stay quick).
SECURITY=$(pkg audit -q 2>/dev/null | wc -l | tr -d ' ')
[ -n "$SECURITY" ] || SECURITY=0

# ---------- pending OS (base/kernel) update ----------
# Heuristic: `opnsense-update -c` prints the newest kernel build in the repo;
# `opnsense-version -v kernel` prints the installed one. Different (and both
# non-empty) means an OS update is pending. Output format varies slightly by
# release, so compare only digits/dots after normalising.
OS_UPDATE=0
NEW_BUILD=$(opnsense-update -c 2>/dev/null | head -n 1 | tr -cd '0-9.')
CUR_BUILD=$(opnsense-version -v kernel 2>/dev/null | tr -cd '0-9.')
if [ -n "$NEW_BUILD" ] && [ -n "$CUR_BUILD" ] && [ "$NEW_BUILD" != "$CUR_BUILD" ]; then
  OS_UPDATE=1
fi

if [ "$PENDING" -gt 0 ] || [ "$SECURITY" -gt 0 ] || [ "$OS_UPDATE" -gt 0 ]; then
  STATUS="updates"
else
  STATUS="ok"
fi

# ---------- emit ----------
# One NDJSON line, Content-Type: text/plain (see docs/inventory.md).
json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\001-\037'
}

HOST_X=$(json_escape "$HOST")
FQDN_X=$(json_escape "$FQDN")
OS_X=$(json_escape "$OS_VER")

printf '{"_id":"%s","@timestamp":"%s","source_feed":"opnsense-update-checker","host":{"name":"%s","hostname":"%s","ip":["%s"],"os":{"platform":"opnsense","name":"OPNsense","version":"%s","kernel":"%s"}},"agent":{"present":true,"managed":true,"type":"update-checker","version":"1.0.0"},"device":{"category":"router","role":"gateway"},"updates":{"status":"%s","package_manager":"pkg","packages_available":%s,"packages_total":%s,"security_count":%s,"os_update_available":%s,"last_checked":"%s"}}\n' \
  "$DOC_ID" "$NOW" "$HOST_X" "$FQDN_X" "${SRC_IP:-}" "$OS_X" "$(uname -r)" \
  "$STATUS" "$PENDING" "$TOTAL" "$SECURITY" "$OS_UPDATE" "$NOW" \
  > /tmp/update-checker.ndjson

if curl -fsS -m 15 -H 'Content-Type: text/plain' \
     --data-binary @/tmp/update-checker.ndjson "$INGEST_URL"; then
  :
else
  # Non-fatal: the next scheduled run retries. Log to syslog for visibility.
  logger -t update-checker "POST to $INGEST_URL failed"
fi
rm -f /tmp/update-checker.ndjson
