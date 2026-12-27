# update-checker agent

A small read-only agent for Linux hosts. Once every 6 hours (and 2 minutes
after boot) it asks the distro package manager what is upgradable and POSTs one
JSON document to the ELK inventory endpoint, where it merges into the host's
`asset-inventory` doc. It **never installs anything**.

## Install

```bash
sudo ./install.sh http://<elk-host>:9601/
```

The installer copies the script to `/usr/local/bin`, stores the URL in
`/etc/default/update-checker`, does a test run, and schedules a systemd timer
(cron fallback on non-systemd hosts). Re-run it any time to upgrade.

Manual one-off run:

```bash
UPDATE_CHECKER_URL=http://<elk-host>:9601/ ./update-checker.sh
```

Uninstall: `sudo systemctl disable --now update-checker.timer`, delete the two
unit files plus `/usr/local/bin/update-checker.sh` (or the crontab entry).

## What it reports

- `agent.*` — presence, OS family, kernel, last check time
- `updates.*` — `status` (`current`/`pending`), counts, and up to 50 pending
  packages (`items[]`, security-flagged where the manager exposes it)
- `host.*` — hostname, MAC of the default-route NIC, IP, OS details

Supported managers: `apt` (security = `*-security`/ESM suites), `dnf`
(security via `updateinfo`), `pacman` (`checkupdates`; security flag not
available). Unsupported distros are not covered by this agent — they will show
up in inventory via netdisco with `updates.status` absent, which the
"manual review" dashboard panel surfaces.

The document id is `mac:<default-route NIC mac>` (lowercase) so the agent's
data merges into the same doc netdisco created for the machine — install on a
host whose NIC you also sweep, and both feeds land on one document.

## Windows hosts

No agent yet (phase 4): a PowerShell equivalent using `winget upgrade` /
`WUA` will POST the same shape. Until then Windows boxes appear in inventory
via netdisco only and land in the manual-review panel.
