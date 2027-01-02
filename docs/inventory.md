# Network inventory (asset-inventory)

One index, **`asset-inventory`**, holds one current-state document per device
on the LAN. Several feeds describe the same device from their own angle; each
POSTs partial JSON to the Logstash inventory endpoint and the merge script
fuses them into a single doc (doc id `mac:<mac>` when known, else `ip:<addr>`).
Updates are **reported and alarmed in Kibana only** — nothing is auto-applied.

```
 netdisco (container)      update-checker (per Linux host / OPNsense router)
   arp-scan/nmap/dig         apt/dnf query — pkg query (FreeBSD)
          \                        /
           POST NDJSON → Logstash :9601  (pipeline "inventory")
                    painless scripted_upsert merge
                  asset-inventory  (doc per device)
                           │
                Kibana data view + dashboard + rules
```

Feed contract: the field contract lives in
[schema/asset-document.json](../schema/asset-document.json) — `scripts/check-agent-payload.py`
runs each feed with `DRY_RUN=1` and diffs the printed documents, plus the
index template, against that spec; `scripts/load-inventory.sh` runs the check
first and loads nothing if it fails. On the wire: POST NDJSON (one device per
line) with **`Content-Type: text/plain`** and a top-level `"_id"` per device.
Sending `application/json` makes the Logstash http input ignore the
`json_lines` codec and swallow the whole body as one document — every line
after the first is silently dropped. Feeds must not send
`first_seen`/`last_seen`; the merge script owns them.

## Feeds

### netdisco (compose service, runs on the ELK host)
- Quick pass every `NETDISCO_INTERVAL` s (default 900): `arp-scan` for
  IP+MAC+vendor on the local link, `nmap -sn` for hosts beyond the router,
  parallel `dig -x` for names. Writes `host.{mac,ip,name}`,
  `device.manufacturer`, `netdisco.{methods,last_scan}`.
- Deep pass, opt-in (`NETDISCO_DEEP=true`) once per `NETDISCO_DEEP_HOURS`:
  `nmap -sV -O` adds `device.{os,category}` and `netdisco.{open_ports,deep_scan}`.
- Subnets: `NETDISCO_SUBNETS` (space-separated CIDRs, set in `.env`) or
  auto-discovered from the host's connected routes (docker/veth excluded).
- Needs `network_mode: host` + `NET_RAW`/`NET_ADMIN`: raw sockets and real L2
  are impossible from a bridge network.

### update-checker agent (`agents/update-checker/`)
- Read-only bash, no dependencies; systemd timer (6 h + boot), cron fallback.
- Install on any Linux host: `sudo ./install.sh http://<elk-host>:9601/`
- Writes `host.{name,os,...}`, `agent.*` and `updates.*` (status, counts,
  up to 50 pending packages with security flags where the manager exposes them).
- Windows hosts: no agent yet (phase 4). They still appear via netdisco and
  land on the **manual review** panel — honest coverage of agentless devices.

### update-checker agent — OPNsense variant (`agents/opnsense-update-checker/`)
- OPNsense is FreeBSD-based (POSIX sh, BSD `route`/`ifconfig`, `pkg`), so it
  gets its own script with the **same feed contract** as the Linux agent —
  doc id `mac:<mac>`, one NDJSON line, `updates.*` fields.
- Reports outdated `pkg` packages, `pkg audit` hits, and a heuristic
  base/kernel OS update flag (`opnsense-update -c`).
- Scheduling must go through the OPNsense GUI (System ‣ Services ‣ Cron);
  hand-edited `/etc/crontab` entries are rewritten by configd.

## Document shape (namespaces per feed)

`schema/asset-document.json` is the authoritative contract — every field's
name, type, owner, requiredness and allowed values. Summary (the spec
decides):

| Field                     | Owner              | Meaning                              |
|---------------------------|--------------------|--------------------------------------|
| `first_seen` / `last_seen`| merge script       | first ever / most recent write       |
| `host.{name,mac,ip,os}`   | any feed           | identity; last writer wins on shared |
| `device.category`         | netdisco, OPNsense | inferred device type                 |
| `device.role`             | OPNsense agent     | `gateway`                            |
| `device.{manufacturer,os,firmware}` and `netdisco.*` | netdisco | scan findings        |
| `agent.*`                 | agents             | presence, type/version, OS family, check time |
| `updates.*`               | agents             | status `current`/`pending`, counts, `items[]` |

Merge semantics (painless, `scripted_upsert`): one-level map merge per
namespace, scalars replace, `first_seen` set only on create, `last_seen` on
every write. Re-POSTing is always safe — no delete path exists by design
(current-state model, no history).

## Kibana side

Run once after `docker compose up` (idempotent, safe to re-run). Requires
`KIBANA_ENCRYPTION_KEY` in `.env` — rule writes 500 without it
([host-setup.md](host-setup.md)):

```bash
./scripts/load-inventory.sh            # or KIBANA=http://<elk-host>:5601 ...
```

Creates: index template, `asset-inventory` data view (time field
`last_seen`), the **Network Inventory** dashboard (device tables, needs-updates,
manual review, new devices), and three rules:

| Rule | Fires when | Schedule |
|------|-----------|----------|
| `Inventory: updates pending` | any device has `updates.available_count > 0` | 1 h |
| `Inventory: agent check-in stale` | agent present but no check for 48 h | 1 h |
| `Inventory: new device seen` | `first_seen` within 24 h | 15 m |

Alerts live in **Stack Management → Alerts** (rules under **Rules**); no
connectors are configured — Kibana is the alarm channel.

Devices without `updates.status` (IoT, printers, Windows) are covered by the
manual-review panel rather than guessed at.

## Verifying

```bash
# contract check — feeds run in DRY_RUN mode, no network, safe any time
python3 scripts/check-agent-payload.py
# feed endpoint reachable from the LAN
curl -s -H 'Content-Type: text/plain' http://<elk-host>:9601/ -d '{"_id":"ip:192.0.2.99","host":{"name":"smoke-test"}}'
# doc merged?
curl -s 'http://<elk-host>:9200/asset-inventory/_doc/ip:192.0.2.99?pretty'
docker compose logs --tail 20 netdisco
```

Then remove the smoke-test doc:
`curl -s -X DELETE 'http://<elk-host>:9200/asset-inventory/_doc/ip:192.0.2.99'`

## Tuning / noise notes

- ARP sweeps can trip a router's IDS — if that happens, raise
  `NETDISCO_INTERVAL` or pin `NETDISCO_SUBNETS` to a quieter scope.
- The 9601 feed endpoint is unauthenticated (matches the stack's
  security-off posture; see `docs/decisions.md`). Do **not** expose it beyond
  the LAN.
- Rules only fire while the Kibana task manager runs; with security disabled
  the `.es-query` rule types still execute (verified during rollout). If a
  future Kibana build breaks that, the documented fallback is an ElastAlert 2
  container writing alert docs into the same index namespace.
