# ELK Stack Docker Compose Setup

This repository contains a minimal **ELK** (Elasticsearch, Logstash, Kibana) stack that can be started with Docker Compose. It is designed to work alongside a host-installed **Filebeat** service shipping logs from the same machine (or any other machine on the network).

## Prerequisites
- Docker Engine installed ([install guide](https://docs.docker.com/engine/install/))
- Docker Compose plugin (`docker compose`) – comes with recent Docker versions. Verify with `docker compose version`.
- Ports **9200**, **5044** and **5601** must be reachable from the machines that will send logs (Filebeat) and from your browser for Kibana.
- ~3 GB free RAM: Elasticsearch 1 GiB heap + Logstash 512 MiB heap + Kibana.

## Services
| Service      | Image                                      | Port(s) exposed |
|--------------|--------------------------------------------|-----------------|
| Elasticsearch| `docker.elastic.co/elasticsearch/elasticsearch:9.5.8` | 9200 (HTTP API) |
| Logstash     | `docker.elastic.co/logstash/logstash:9.5.8`            | 5044 (Beats input) |
| Kibana       | `docker.elastic.co/kibana/kibana:9.5.8`                | 5601 (Web UI) |

**All three images are pinned to the same version.** Elastic requires every product in the stack to run the same version — never bump one without the others, and never use `latest`.

Filebeat is **not** part of this compose file — it is installed on the host from Elastic's apt repo (see below).

## How It Works
- **Logstash** listens on port `5044` for Beats input (Filebeat).
- Received events are forwarded to Elasticsearch at `http://elasticsearch:9200` as `filebeat-YYYY.MM.dd` indices.
- Kibana connects to Elasticsearch and provides a UI on `http://<host-ip>:5601`.

## Starting the Stack
```bash
cd /path/to/elk-stack   # directory containing docker-compose.yml
docker compose up -d    # start in detached mode
```
Docker Compose will pull the required images (if not already cached) and start the three containers. Kibana and Logstash wait for Elasticsearch to report green/yellow health before starting.

## Verifying Everything Is Running
```bash
# List running containers
docker ps
```
You should see `es01`, `logstash01` and `kibana01` up.

- Open a browser to **http://<host-ip>:5601** – you should see the Kibana UI.
- Test Elasticsearch: `curl http://<host-ip>:9200` – it returns JSON with cluster info.
- Check Logstash is listening: `nc -zv <host-ip> 5044` (should report open).

## Configuring Filebeat (host install)
Install Filebeat 9.x from Elastic's apt repo so its major version matches the stack:

```bash
sudo wget -qO /usr/share/keyrings/elastic-9.gpg https://packages.elastic.co/GPG-KEY-elastic
echo "deb [signed-by=/usr/share/keyrings/elastic-9.gpg] https://artifacts.elastic.co/packages/9.x/apt stable main" \
  | sudo tee /etc/apt/sources.list.d/elastic-9.x.list
sudo apt update && sudo apt install -y filebeat
```

Deploy `filebeat/filebeat.yml` from this repo to `/etc/filebeat/filebeat.yml` (adjust `id:` per host), then:

```bash
sudo systemctl enable --now filebeat
```

For a remote Filebeat host, point its output at this machine:
```yaml
output.logstash:
  hosts: ["<elk-host-ip>:5044"]
```

### Optional: Disable Security (as in this compose)
Security features are disabled for simplicity (`xpack.security.enabled=false`). In production you should enable security and set proper passwords. Update `logstash/pipeline/logstash.conf` with appropriate credentials if you enable it.

## Stopping the Stack
```bash
docker compose down   # stops containers and removes network
```
If you also want to delete stored data:
```bash
docker compose down -v   # removes volumes (deletes Elasticsearch data)
```

---
**Note:** This setup is intended for development or small-scale testing. For a production-grade deployment you would need multiple Elasticsearch nodes, TLS/SSL, authentication, resource tuning, etc.
