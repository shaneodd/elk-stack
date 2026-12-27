# Update checker — OPNsense router

Reports pending **pkg** updates, vulnerable packages (audits), and OS
(base/kernel) updates for an OPNsense router into `asset-inventory`, so the
dashboard and the *needs updates* / *vulnerable packages* rules cover it like
any Linux host. Read-only: queries `pkg` / `opnsense-update`, installs nothing.

Same feed contract as the [Linux agent](../update-checker/README.md)
(one NDJSON line, `Content-Type: text/plain`, doc id `mac:<mac>` — so it
merges with the netdisco row for the router instead of duplicating it).

OPNsense is FreeBSD-based, so this is a POSIX `/bin/sh` script using BSD
`route`/`ifconfig`/`pkg` — the Linux agent will not run there.

## Install

SSH as root (enable it first: **System ‣ Access ‣ Administrator**, or the
console menu option for SSH), then:

```sh
scp agents/opnsense-update-checker/update-checker.sh \
    root@<router>:/usr/local/bin/opnsense-update-checker.sh
ssh root@<router> chmod 755 /usr/local/bin/opnsense-update-checker.sh
```

Set the ingest URL once (GUI cron commands run with a minimal environment,
so the script reads this file instead of relying on exported vars):

```sh
ssh root@<router> \
  "echo 'UPDATE_CHECKER_URL=http://<elk-host>:9601/' > /usr/local/etc/update-checker.conf"
```

Test run — should POST one line and print nothing but a 200-ish ACK:

```sh
ssh root@<router> /usr/local/bin/opnsense-update-checker.sh
```

## Schedule

OPNsense's cron is GUI-managed (hand-edits to `/etc/crontab` are rewritten by
configd), so add the job in the UI: **System ‣ Services ‣ Cron** (older
versions: **System ‣ Settings ‣ Cron**) → *Add*:

| Field    | Value                                     |
| -------- | ----------------------------------------- |
| Minute   | `23`                                      |
| Hour     | `*/6`                                     |
| Command  | `/usr/local/bin/opnsense-update-checker.sh` |

(`pkg update` + `pkg audit` on a router link take a few seconds; every 6 h
matches the Linux hosts, offset by a few minutes.)

## Notes

- The OS-update check is a heuristic (`opnsense-update -c` vs the installed
  kernel build). If it reports a false positive, that's the line to adjust —
  it does not affect package counts.
- `security_count` comes from `pkg audit -q` against the existing audit DB;
  run `pkg audit -F` manually (or add it to the same cron with minute `53`)
  to refresh the vault.
- No bash, no jq, no ports needed beyond what OPNsense ships (curl, pkg).
