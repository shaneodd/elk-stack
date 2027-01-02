# Decisions (ADR-lite)

Why this stack is shaped the way it is. One entry per decision: what, why, what it costs.

## All Elastic images pinned to one version (9.5.8); never `latest`
Elastic refuses to run Kibana/Logstash/beats against a mismatched Elasticsearch, and `latest` silently rolls the stack onto a new major mid-deploy. **Cost:** upgrades are a deliberate, manual, all-four-together bump (README runbook).

## Filebeat as a 4th compose service, not an apt install on the host
The whole pipeline is Docker-only: one `docker compose up` brings up shipper too, no Elastic apt repo on the host, and the Filebeat config versions with the repo. **Cost:** needs `user: root` plus read-only mounts of `/var/log` and `docker.sock`, and `--strict.perms=false` for CLI use (bind-mounted config is owned by the host uid).

## Rootful Docker, rootless rejected
Rootless Docker's user-namespace remapping makes the container unable to read root-owned `/var/log` — Filebeat crash-loops. Detection and fix: [host-setup.md](host-setup.md). **Cost:** the daemon serves a root-equivalent socket, which matters next entry.

## `xpack.security` off (dev box) + docker.sock tradeoff
Single trusted dev LAN: security off keeps the stack to five containers with no credential plumbing. The accepted tradeoff is that the read-only `docker.sock` mount (powers `add_docker_metadata`) is root-equivalent host access, and ports 9200/5601/9601 are open to the LAN without auth. **Before production:** enable security, set passwords, add credentials to `logstash/pipeline/filebeat.conf` and `logstash/pipeline/inventory.conf`, and re-review the socket mount.

## memlock ulimits dropped
The Ubuntu Docker daemon (systemd `DefaultLimitMEMLOCK`, 8 MiB hard cap) makes `memlock: -1` fail container start with EPERM — and `bootstrap.memory_lock` was never enabled anyway (defaults to false), so the ulimit guarded nothing. Removed; a comment in `docker-compose.yml` records how to restore it properly (`DefaultLimitMEMLOCK=infinity` for the docker service + `bootstrap.memory_lock=true`). **Cost:** no mlock'd memory — acceptable for dev.

## Dashboards loaded via saved-objects import, not `filebeat setup --dashboards`
With security disabled, Kibana 8/9 redacts unauthenticated `GET /api/status` — no `version` field — and every beats setup command aborts with `fail to parse kibana version ()`. `scripts/load-dashboards.sh` instead lifts the objects bundled in the Filebeat image and POSTs them to Kibana's saved-objects import API. Footnote that cost a debugging cycle: `visState` is the one legacy import field that must be a **JSON string** (every other complex field ships as an object) — pass it as an object and import succeeds while every panel renders `can't access property "type", c is null`. The script stringifies it.

## Index naming `filebeat-YYYY.MM.dd`, owned by Logstash
The Logstash output writes `filebeat-%{+yyyy.MM.dd}` — the classic Filebeat layout, readable in `_cat/indices` and trivial to delete by day — instead of the newer `data_stream` naming. Verified there is no conflict: the pattern matches no data stream, and Filebeat's `--index-management` template (`filebeat-*`) supplies mappings; the unused `.ds-filebeat-*` backing indices the template creates stay empty. **Cost:** not the modern Elastic default; revisit only if data views start fighting the naming.

## `server.publicBaseUrl` via env parameter, real value in gitignored `.env`
The repo (this is a **public** repo) must never contain a LAN IP or hostname. Compose interpolates `${KIBANA_PUBLIC_BASE_URL:-http://localhost:5601}`; the host's `.env` carries the real URL, the fallback keeps laptop runs warning-free. Same rule covers the docs: `<elk-host>` / `<user>` placeholders only.

## Logstash runs two pipelines via `pipelines.yml`, not one giant config
Logs (beats :5044 → `filebeat-*`) and inventory (HTTP JSON :9601 → `asset-inventory`) share nothing — pipeline, index, lifecycle. A single config full of `if [@metadata][beat]` branches couples them forever. `logstash/config/pipelines.yml` (mounted to `config/pipelines.yml`, selected via
`pipelines.path` in `logstash.yml` — the 9.x image no longer ships `env2yaml`,
so a `PIPELINES_PATH` env var is silently ignored) defines both; `filebeat.conf` was simply renamed from `logstash.conf`. **Cost:** one more mounted file and one more port; `manage_template => false` on the inventory output because the template is owned by `scripts/load-inventory.sh`, not auto-guessed by Logstash.

## Single `asset-inventory` index with painless `scripted_upsert` merge
One current-state doc per device, doc id `mac:<mac>` else `ip:<addr>`, fed by independent partial documents (netdisco, update-checker agent). A painless merge script fuses them per namespace (`host.*`, `netdisco.*`, `agent.*`, `updates.*`), sets `first_seen` only on create and `last_seen` on every write — feeds must never send those two fields. Alternatives rejected: per-feed indices joined at query time (Kibana can't join); an agent doing read-modify-write against ES (lost updates between feeds, and dumb devices have no agent). **Cost:** the merge script defines the merge *semantics*; the field *contract* is `schema/asset-document.json`, and the template maps with `dynamic: false` so undeclared fields are stored nowhere — new feed fields must be declared in the spec and mapped in `logstash/template/asset-inventory.json`, and `scripts/check-agent-payload.py` (run first by `scripts/load-inventory.sh`) fails the load otherwise; no history (deliberate: current-state model, no ILM).

## Netdisco with `network_mode: host` instead of the compose bridge
ARP scanning needs raw sockets and the host's real L2 segment; from a bridge network the container sees only its virtual subnet — it would "discover" nothing. So netdisco joins the host network with `NET_RAW`+`NET_ADMIN` and posts to Logstash via `127.0.0.1:9601`. **Cost:** it leaves the compose network's DNS and the blast radius of the container is the host network; capped capabilities instead of `privileged`.

## Inventory feed endpoint :9601 unauthenticated
The stack already runs with `xpack.security.enabled=false`; adding auth to just this one ingest endpoint buys nothing on a trusted LAN and would break the zero-dependency agent design. **Before production:** security on for everything (9200/5601/5044/9601 together) — see the security entry above; never route 9601 beyond the LAN.

## Alarms via Kibana rules only — no connectors, no ElastAlert
The requirement is "alarm when updates are needed" with Kibana as the only viewer: three `.es-query` rules (updates pending / agent stale / new device) created idempotently by `scripts/load-inventory.sh` through the alerting REST API (saved-objects import cannot create rules). Rules live in **Stack Management → Rules**; connectors (email/Slack) stay unconfigured. Two 9.x gotchas: the `.query` rule type no longer exists (400 "types that failed validation" — `.es-query` is the search-threshold equivalent, `index` as an array, the ES query as a JSON string in `esQuery`), and every rule write returns 500 unless Kibana has a stable `xpack.encryptedSavedObjects.encryptionKey` (see [host-setup.md](host-setup.md)). **Cost:** with security off, alerts have no access control — same posture as the rest of the dashboard; if a future Kibana build breaks scheduled rules with security disabled, the documented fallback is an ElastAlert 2 container.
