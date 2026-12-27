#!/usr/bin/env bash
# Install update-checker on a Linux host. Run as root:
#
#   ./install.sh http://<elk-host>:9601/
#
# Installs to /usr/local/bin/update-checker.sh, stores the ingest URL in
# /etc/default/update-checker, and schedules the check with a systemd timer
# (or a cron entry when systemd is not PID 1). Safe to re-run to upgrade.

set -euo pipefail

INGEST_URL="${1:-${UPDATE_CHECKER_URL:-}}"
if [[ -z "$INGEST_URL" ]]; then
  echo "usage: $0 http://<elk-host>:9601/" >&2
  exit 1
fi

cd "$(dirname "$0")"
[[ -f update-checker.sh ]] || { echo "update-checker.sh not found next to install.sh" >&2; exit 1; }

if [[ $EUID -ne 0 ]]; then
  echo "run as root (sudo ./install.sh ...)" >&2
  exit 1
fi

install -m 0755 update-checker.sh /usr/local/bin/update-checker.sh
mkdir -p /etc/default
cat > /etc/default/update-checker <<EOF
# Set by elk-stack agents/update-checker install.sh
UPDATE_CHECKER_URL=$INGEST_URL
EOF
chmod 0644 /etc/default/update-checker

# Sanity check the URL before scheduling anything.
if UPDATE_CHECKER_URL="$INGEST_URL" /usr/local/bin/update-checker.sh; then
  echo "install: test POST accepted by $INGEST_URL"
else
  echo "install: WARNING first run failed — check the URL and Logstash 9601 reachability" >&2
fi

if [[ -d /run/systemd/system ]]; then
  install -m 0644 update-checker.service /etc/systemd/system/update-checker.service
  install -m 0644 update-checker.timer  /etc/systemd/system/update-checker.timer
  systemctl daemon-reload
  systemctl enable --now update-checker.timer
  systemctl start update-checker.service || true
  echo "install: systemd timer enabled (systemctl list-timers 'update-checker*')"
else
  CRON_LINE='17 */6 * * * . /etc/default/update-checker; /usr/local/bin/update-checker.sh >/dev/null 2>&1'
  if ! crontab -l 2>/dev/null | grep -qF 'update-checker.sh'; then
    (crontab -l 2>/dev/null; echo "$CRON_LINE") | crontab -
  fi
  echo "install: cron entry added (no systemd detected)"
fi
