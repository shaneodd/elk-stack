# ELK Stack Docker Compose Setup

A minimal, fully containerized **ELK** stack (Elasticsearch, Logstash, Kibana) plus **Filebeat**, all started with a single `docker compose up -d`. Nothing Elastic-related is installed on the host — Docker is the only requirement.

Filebeat ships the host's `/var/log/*.log` files (the host filesystem is mounted read-only into the container). Any other machine on the network can also ship logs by pointing its own Filebeat/Beats agent at port `5044`.

## Prerequisites
- Docker Engine installed ([install guide](https://docs.docker.com/engine/install/))
- Docker Compose plugin (`docker compose`) – comes with recent Docker versions. Verify with `docker compose version`.
- Ports **9200**, **5044** and **5601** must be reachable from the machines that will send logs and from your browser for Kibana.
- ~3 GB free RAM: Elasticsearch 1 GiB heap + Logstash 512 MiB heap + Kibana.

## Services
| Service       | Image                                                              | Port(s) exposed |
|---------------|--------------------------------------------------------------------|-----------------|
| Elasticsearch | `docker.elastic.co/elasticsearch/elasticsearch:9.5.8`              | 9200 (HTTP API) |
| Logstash      | `docker.elastic.co/logstash/logstash:9.5.8`                        | 5044 (Beats input) |
| Kibana        | `docker.elastic.co/kibana/kibana:9.5.8`                            | 5601 (Web UI) |
| Filebeat      | `docker.elastic.co/beats/filebeat:9.5.8`                           | — (outbound only) |

**All four images are pinned to the same version.** Elastic requires every product in the stack to run the same version — never bump one without the others, and never use `latest`.

## How It Works
- **Filebeat** (container) reads the host's `/var/log/*.log` (mounted read-only) and ships events to **Logstash** over the compose network (`logstash:5044`).
- **Logstash** applies the pipeline in `logstash/pipeline/logstash.conf` and writes to Elasticsearch as `filebeat-YYYY.MM.dd` indices.
- **Kibana** connects to Elasticsearch and provides a UI on `http://<host-ip>:5601`.
- Logstash and Kibana wait for Elasticsearch to report green/yellow health (healthcheck) before starting; Filebeat waits for Logstash.

## Starting the Stack
```bash
cd /path/to/elk-stack   # directory containing docker-compose.yml
docker compose up -d
```

## One-time setup: index template + dashboards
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

## Verifying Everything Is Running
```bash
docker ps   # expect es01, logstash01, kibana01, filebeat01 up
```

- **http://<host-ip>:5601** – Kibana UI.
- `curl http://<host-ip>:9200` – cluster info JSON.
- `nc -zv <host-ip> 5044` – Logstash Beats input open.
- Data flowing: `curl 'http://<host-ip>:9200/_cat/indices/filebeat-*?v'` after a minute or two.

## Shipping logs from another machine
Install Filebeat there (any recent version) and point its output at this host:
```yaml
output.logstash:
  hosts: ["<elk-host-ip>:5044"]
```
Use a unique `id:` per filestream input on each host — ids are how Filebeat tracks read state.

## Caveats
- **docker.sock**: the Filebeat container mounts `/var/run/docker.sock` read-only for `add_docker_metadata` (container name/image tags on events). That is root-equivalent access to the host — fine on a trusted dev box, revisit before production.
- **Security is disabled** (`xpack.security.enabled=false`) for simplicity. In production, enable security, set passwords, and add credentials to `logstash/pipeline/logstash.conf`.

## Stopping the Stack
```bash
docker compose down      # stops containers, removes network, keeps data
docker compose down -v   # also deletes volumes (Elasticsearch data + Filebeat offsets)
```

---
**Note:** Intended for development or small-scale testing. Production needs multiple Elasticsearch nodes, TLS, authentication, ILM, resource tuning, etc.
