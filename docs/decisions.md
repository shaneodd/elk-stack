# Decisions (ADR-lite)

Why this stack is shaped the way it is. One entry per decision: what, why, what it costs.

## All Elastic images pinned to one version (9.5.8); never `latest`
Elastic refuses to run Kibana/Logstash/beats against a mismatched Elasticsearch, and `latest` silently rolls the stack onto a new major mid-deploy. **Cost:** upgrades are a deliberate, manual, all-four-together bump (README runbook).

## Filebeat as a 4th compose service, not an apt install on the host
The whole pipeline is Docker-only: one `docker compose up` brings up shipper too, no Elastic apt repo on the host, and the Filebeat config versions with the repo. **Cost:** needs `user: root` plus read-only mounts of `/var/log` and `docker.sock`, and `--strict.perms=false` for CLI use (bind-mounted config is owned by the host uid).

## Rootful Docker, rootless rejected
Rootless Docker's user-namespace remapping makes the container unable to read root-owned `/var/log` — Filebeat crash-loops. Detection and fix: [host-setup.md](host-setup.md). **Cost:** the daemon serves a root-equivalent socket, which matters next entry.

## `xpack.security` off (dev box) + docker.sock tradeoff
Single trusted dev LAN: security off keeps the stack to four containers with no credential plumbing. The accepted tradeoff is that the read-only `docker.sock` mount (powers `add_docker_metadata`) is root-equivalent host access, and port 9200/5601 are open to the LAN without auth. **Before production:** enable security, set passwords, add credentials to `logstash/pipeline/logstash.conf`, and re-review the socket mount.

## memlock ulimits dropped
The Ubuntu Docker daemon (systemd `DefaultLimitMEMLOCK`, 8 MiB hard cap) makes `memlock: -1` fail container start with EPERM — and `bootstrap.memory_lock` was never enabled anyway (defaults to false), so the ulimit guarded nothing. Removed; a comment in `docker-compose.yml` records how to restore it properly (`DefaultLimitMEMLOCK=infinity` for the docker service + `bootstrap.memory_lock=true`). **Cost:** no mlock'd memory — acceptable for dev.

## Dashboards loaded via saved-objects import, not `filebeat setup --dashboards`
With security disabled, Kibana 8/9 redacts unauthenticated `GET /api/status` — no `version` field — and every beats setup command aborts with `fail to parse kibana version ()`. `scripts/load-dashboards.sh` instead lifts the objects bundled in the Filebeat image and POSTs them to Kibana's saved-objects import API. Footnote that cost a debugging cycle: `visState` is the one legacy import field that must be a **JSON string** (every other complex field ships as an object) — pass it as an object and import succeeds while every panel renders `can't access property "type", c is null`. The script stringifies it.

## Index naming `filebeat-YYYY.MM.dd`, owned by Logstash
The Logstash output writes `filebeat-%{+yyyy.MM.dd}` — the classic Filebeat layout, readable in `_cat/indices` and trivial to delete by day — instead of the newer `data_stream` naming. Verified there is no conflict: the pattern matches no data stream, and Filebeat's `--index-management` template (`filebeat-*`) supplies mappings; the unused `.ds-filebeat-*` backing indices the template creates stay empty. **Cost:** not the modern Elastic default; revisit only if data views start fighting the naming.

## `server.publicBaseUrl` via env parameter, real value in gitignored `.env`
The repo (this is a **public** repo) must never contain a LAN IP or hostname. Compose interpolates `${KIBANA_PUBLIC_BASE_URL:-http://localhost:5601}`; the host's `.env` carries the real URL, the fallback keeps laptop runs warning-free. Same rule covers the docs: `<elk-host>` / `<user>` placeholders only.
