# ELK Stack Docker Compose Setup

A minimal, fully containerized **ELK** stack (Elasticsearch, Logstash, Kibana) plus **Filebeat**, all started with a single `docker compose up -d`. Nothing Elastic-related is installed on the host — Docker is the only requirement.

Filebeat ships the host's `/var/log/*.log` files (the host filesystem is mounted read-only into the container). Any other machine on the network can also ship logs by pointing its own Filebeat/Beats agent at port `5044`.

On top of the log pipeline, a **network inventory** keeps one live document per LAN device (scans + update status from a lightweight agent) in the `asset-inventory` index, with a Kibana dashboard and alert rules. Docs: [docs/inventory.md](docs/inventory.md).

Docs: [docs/host-setup.md](docs/host-setup.md) — preparing the Docker host (rootful Docker, groups, heap sizing, `.env`). [docs/decisions.md](docs/decisions.md) — why the stack is built this way (version pinning, rootless rejection, security-off tradeoffs, dashboards import, index naming).

## Prerequisites
- Docker Engine installed ([install guide](https://docs.docker.com/engine/install/)) in **rootful** mode — rootless Docker cannot read the host's `/var/log`. Symptom check and fix: [docs/host-setup.md](docs/host-setup.md).
- Docker Compose plugin (`docker compose`) – comes with recent Docker versions. Verify with `docker compose version`.
- Ports **9200**, **5044**, **5601** and **9601** must be reachable from the machines that will send logs/inventory data and from your browser for Kibana.
- ~3 GB free RAM: Elasticsearch 1 GiB heap + Logstash 512 MiB heap + Kibana.

## Services
| Service       | Image                                                              | Port(s) exposed |
|---------------|--------------------------------------------------------------------|-----------------|
| Elasticsearch | `docker.elastic.co/elasticsearch/elasticsearch:9.5.8`              | 9200 (HTTP API) |
| Logstash      | `docker.elastic.co/logstash/logstash:9.5.8`                        | 5044 (Beats input) |
| Kibana        | `docker.elastic.co/kibana/kibana:9.5.8`                            | 5601 (Web UI) |
| Filebeat      | `docker.elastic.co/beats/filebeat:9.5.8`                           | — (outbound only) |
| Netdisco      | local build (`netdisco/`) — Alpine + nmap/arp-scan/dig loop          | — (outbound to 9601; scans the LAN) |

**All four Elastic images are pinned to the same version.** Elastic requires every product in the stack to run the same version — never bump one without the others, and never use `latest`.

## How It Works
- **Filebeat** (container) reads the host's `/var/log/*.log` (mounted read-only) and ships events to **Logstash** over the compose network (`logstash:5044`).
- **Logstash** runs two pipelines (`logstash/config/pipelines.yml`): `logstash/pipeline/filebeat.conf` writes logs to Elasticsearch as `filebeat-YYYY.MM.dd`; `logstash/pipeline/inventory.conf` accepts JSON on port 9601 and merge-upserts each device into `asset-inventory`.
- **Netdisco** scans the LAN on a loop (arp-scan + nmap + reverse DNS; optional deep scan) and posts device records to port 9601. Linux hosts (`agents/update-checker`) and the OPNsense router (`agents/opnsense-update-checker`) can run the update agent to add pending-package data.
- **Kibana** connects to Elasticsearch and provides a UI on `http://<elk-host>:5601`.
- Logstash and Kibana wait for Elasticsearch to report green/yellow health (healthcheck) before starting; Filebeat waits for Logstash.

## Quickstart
```bash
cd /path/to/elk-stack          # directory containing docker-compose.yml
# One-time: .env (gitignored). The encryption key must be stable across
# restarts - create once, never regenerate (alert rules are encrypted with it).
[ -f .env ] || echo "KIBANA_ENCRYPTION_KEY=$(head -c 32 /dev/urandom | base64 | tr -dc a-zA-Z0-9 | head -c 44)" > .env
# Optional: pin the browser-facing Kibana URL (default: http://localhost:5601)
grep -q KIBANA_PUBLIC_BASE_URL .env || echo 'KIBANA_PUBLIC_BASE_URL=http://<elk-host>:5601' >> .env
docker compose up -d
```

`.env` is gitignored — host-specific values never enter git. For the inventory scanner you can also pin subnets (`NETDISCO_SUBNETS=192.0.2.0/24 198.51.100.0/24` — use your real CIDRs) or enable the daily deep scan (`NETDISCO_DEEP=true`); sensible defaults otherwise. See [docs/host-setup.md](docs/host-setup.md).

Then run the one-time index template + dashboards load below, and verify with the end-to-end marker recipe.

## Deploy workflow (laptop → ELK host)
The ELK host runs this repo's checkout; deploys are a git push, never scp:

```bash
# one-time on the laptop:
git remote add deploy ssh://<user>@<elk-host>//home/<user>/Desktop/elk-stack
# one-time on the ELK host (inside the repo checkout):
git config receive.denyCurrentBranch updateInstead

# every deploy:
git push deploy HEAD
ssh <user>@<elk-host> 'cd ~/Desktop/elk-stack && docker compose up -d'
```

`updateInstead` makes a fast-forward push update the server's working tree automatically (it refuses if the server tree is dirty — commit or revert there first, server edits always go through git). It does not accept non-fast-forward pushes: to force-push a rewritten history, flip the server to `ignore`, push, `git reset --hard` on the server, then restore `updateInstead`.

After the first deploy, create `.env` on the host (once) with `KIBANA_ENCRYPTION_KEY` and the real `KIBANA_PUBLIC_BASE_URL` — see docs/host-setup.md — and `docker compose up -d` to apply it.

## One-time setup: templates, dashboards, inventory
The Filebeat config disables startup-time setup (it races Kibana on boot and fails flakily). Load the template and sample dashboards once, after the stack is healthy.

**1. Index template** (needs a direct Elasticsearch output, hence the `-E` overrides — Filebeat normally talks to ES only through Logstash. `--strict.perms=false` is required because the bind-mounted `filebeat.yml` is owned by your host user, not root):

```bash
docker compose exec filebeat filebeat setup --strict.perms=false \
  --index-management \
  -Eoutput.elasticsearch.enabled=true \
  -Eoutput.elasticsearch.hosts='["http://elasticsearch:9200"]' \
  -Eoutput.logstash.enabled=false
```

**2. Dashboards** — do *not* use `filebeat setup --dashboards` against this stack: with `xpack.security` disabled, Kibana 8/9 redacts `/api/status` (no version field) and beats abort with `fail to parse kibana version ()`. Instead import the objects shipped in the Filebeat image through Kibana's saved-objects API:

```bash
./scripts/load-dashboards.sh
```

The script also stringifies `visState` — the one legacy payload field Kibana demands as a JSON *string*; without it every dashboard panel renders `can't access property "type", c is null`.

**3. Network inventory** — index template, data view, the *Network Inventory* dashboard, alert rules, default index:

```bash
./scripts/load-inventory.sh
```

Idempotent, safe to re-run. It starts with a contract check
(`scripts/check-agent-payload.py`): every feed runs in `DRY_RUN` mode and the
emitted documents, plus the index template, are diffed against the asset spec
at [schema/asset-document.json](schema/asset-document.json) — nothing loads if
the contract is broken. Details: [docs/inventory.md](docs/inventory.md).

If the `asset-inventory` index already predates a template change, index
templates only apply to *new* indices — push the mapping once (data is
preserved):

```bash
curl -s -X PUT "localhost:9200/asset-inventory/_mapping" \
  -H 'Content-Type: application/json' \
  -d "$(python3 -c 'import json;print(json.dumps(json.load(open("logstash/template/asset-inventory.json"))["template"]["mappings"]))')"
```

## Dashboards
What the two loader scripts put in Kibana (Dashboards app; both scripts are idempotent):

| Dashboard(s) | Loaded by | What it shows |
|--------------|-----------|---------------|
| **Network Inventory** | `./scripts/load-inventory.sh` | The `asset-inventory` device fleet: counters (devices in window / needing updates / new in 24 h), tables of devices pending updates and devices seen without an update agent (row click drills into Discover), and a by-category donut. Alert *rules* (stale hosts, pending updates, new devices) are separate — they live under Kibana → Alerts, not on this dashboard. Details: [docs/inventory.md](docs/inventory.md). |
| **[Filebeat System] Syslog dashboard ECS**, **SSH login attempts**, **Sudo commands**, **New users and groups** | `./scripts/load-dashboards.sh` | Host logs from the `filebeat-*` indices. This script imports the ~80 sample dashboards shipped in the Filebeat image, but only the `[Filebeat System]` ones have data here — this stack ships system logs only, so every other module's dashboard (Nginx, AWS, Netflow, …) stays empty unless you enable that module on a shipper. |

Both scripts also create their data view (`filebeat-*`, `asset-inventory`) if missing.

## Verifying Everything Is Running
```bash
docker ps   # expect es01, logstash01, kibana01, filebeat01, netdisco01 up
```

- **http://<elk-host>:5601** – Kibana UI.
- `curl http://<elk-host>:9200` – cluster info JSON.
- `nc -zv <elk-host> 5044` – Logstash Beats input open.
- `nc -zv <elk-host> 9601` – Logstash inventory feed open.
- Data flowing: `curl 'http://<elk-host>:9200/_cat/indices/filebeat-*?v'` after a minute or two.
- Inventory filling: `docker compose logs --tail 20 netdisco`, then `curl -s 'http://<elk-host>:9200/asset-inventory/_count?pretty'`.

Indices on a single-node cluster report **yellow** (one unassigned replica) — that is normal, not a fault.

### End-to-end marker test
Proves host log → filebeat → logstash → ES → Kibana in one shot. Don't expect a flood just because the stack restarted: filestream tracks offsets and starts quiet files at EOF, so on an idle box **0 new docs is normal**. Force an event instead. A normal host user can't write `/var/log`, so borrow the container's root mount:

```bash
MARK="elk-e2e-$(date +%s)"
docker run --rm -v /var/log:/hostlog alpine \
  sh -c "touch /hostlog/e2e-marker.log; sleep 12; echo $MARK >> /hostlog/e2e-marker.log"
# sleep lets filebeat register the new file first; the append is what gets shipped
curl -s "http://<elk-host>:9200/_search?index=filebeat-*&q=$MARK&pretty" | head -30
```

Expect one hit (check again after ~10 s if the pipeline is still working through). Then find the same event in Kibana → Discover (`filebeat-*` data view). Clean up: `docker run --rm -v /var/log:/hostlog alpine rm /hostlog/e2e-marker.log`.

Note: changing a filestream input's `id:` resets that input's offset registry — Filebeat re-reads all matching files once, producing duplicate docs. Expected after this particular edit, not a bug.

## Living with the stack

**Disk usage:** `curl 'http://<elk-host>:9200/_cat/allocation?v'` — watch `disk.used` / `disk.avail`.

**Deleting old logs:** there is deliberately **no retention policy / ILM** on a dev box — indices are never removed automatically. Delete a day by name when disk gets tight:

```bash
curl -XDELETE 'http://<elk-host>:9200/filebeat-2026.12.01'
```

Add an ILM policy only when you actually need automatic retention.

**Version upgrades** (all four images together; check the Elastic upgrade notes first — cross-major jumps need stepping-stone versions):

```bash
# 1. back up or accept loss of ES data (dev box: usually accept)
sed -i 's/9\.5\.8/9.6.0/g' docker-compose.yml      # edit manually if you prefer
git commit -am 'Bump Elastic stack 9.5.8 → 9.6.0'
git push deploy HEAD
ssh <user>@<elk-host> 'cd ~/Desktop/elk-stack && docker compose up -d'
# 2. re-run the one-time setup section (template + dashboards) after the stack is healthy
```

## Troubleshooting
| Symptom | Cause | Fix |
|---------|-------|-----|
| `filebeat01` in a restart loop; no host logs arrive | Rootless Docker — its daemon can't read the host's `/var/log` | Switch to rootful mode: [docs/host-setup.md](docs/host-setup.md) |
| `docker: permission denied` on the socket | Your user is not in the `docker` group | `sudo usermod -aG docker $USER`, then **log out and back in** |
| `filebeat setup --dashboards` → `fail to parse kibana version ()` | Kibana 8/9 redacts `/api/status` when security is off | Use `./scripts/load-dashboards.sh` |
| Dashboard panels: `can't access property "type", c is null` | Imported `visState` not stringified | Re-run `./scripts/load-dashboards.sh` (it fixes `visState`) |
| Kibana returns 503 for the first 1–2 min after start | Waiting on Elasticsearch + saved-object migrations | Wait; poll `curl -s -o /dev/null -w '%{http_code}\n' http://<elk-host>:5601` until `200` |
| Any filebeat CLI command fails on config ownership | Bind-mounted `filebeat.yml` owned by host uid | Add `--strict.perms=false` (already in the compose `command:`) |
| `load-inventory.sh` step 4: rule API returns 500 | No stable `xpack.encryptedSavedObjects.encryptionKey` — Kibana generates a random key per boot | Set `KIBANA_ENCRYPTION_KEY` in `.env` and `docker compose up -d kibana` ([docs/host-setup.md](docs/host-setup.md)) |
| Inventory docs land as separate docs (no merge) or :9601 refuses | `inventory` pipeline not loaded — 9.x ignores `PIPELINES_PATH` (env2yaml removed), only `pipelines.path` in `logstash.yml` counts | `docker compose restart logstash`, then `curl -s 'localhost:9600/?filter_path=pipelines'` — expect `filebeat` + `inventory` |

## Shipping logs from another machine
Install Filebeat there (any recent version) and point its output at this host:
```yaml
output.logstash:
  hosts: ["<elk-host>:5044"]
```
Use a unique `id:` per filestream input on each host — ids are how Filebeat tracks read state (and changing an id re-reads everything once).

## Caveats
- **docker.sock**: the Filebeat container mounts `/var/run/docker.sock` read-only for `add_docker_metadata` (container name/image tags on events). That is root-equivalent access to the host — fine on a trusted dev box, revisit before production.
- **Security is disabled** (`xpack.security.enabled=false`) for simplicity. In production, enable security, set passwords, and add credentials to `logstash/pipeline/filebeat.conf` and `inventory.conf`.
- **Port 9601 is an unauthenticated JSON ingest** (inventory feeds) and **netdisco sends ARP sweeps onto the LAN** — both acceptable on a trusted LAN, both need review before anything less trusted.

Rationale for both, plus every other tradeoff: [docs/decisions.md](docs/decisions.md).

## Stopping the Stack
```bash
docker compose down      # stops containers, removes network, keeps data
docker compose down -v   # DELETES volumes (Elasticsearch data + Filebeat offsets) — never on the real host
```

---
**Note:** Intended for development or small-scale testing. Production needs multiple Elasticsearch nodes, TLS, authentication, ILM, resource tuning, etc.
