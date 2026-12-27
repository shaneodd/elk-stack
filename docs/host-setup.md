# Host setup (the machine running the stack)

Prepare a Linux host so the compose stack runs reliably. Everything here was verified on a 4-core / 5.1 GiB RAM Ubuntu Server host.

## Rootful Docker is mandatory
Filebeat bind-mounts the host's `/var/log` **read-only as root inside a container**. Rootless Docker remaps users through a user namespace, so the container cannot read root-owned host logs — the visible failure is `filebeat01` crashing in a restart loop with permission errors on `/var/log`.

Verify which mode you are in:

```bash
ls -l /run/docker.sock      # rootful: socket owned by root:docker
docker context ls           # rootful: only a `default` context on unix:///var/run/docker.sock
                            # rootless: a `rootless` context present (and often active)
```

If rootless is active, disable it and switch to the system daemon:

```bash
systemctl --user disable --now docker   # stop + never autostart the rootless daemon
sudo systemctl enable --now docker      # make sure the rootful daemon owns the socket
docker context use default
```

## Your user needs the `docker` group
Without it every `docker` command fails with `permission denied on /var/run/docker.sock`:

```bash
sudo usermod -aG docker $USER
```

The group only applies to **new** login sessions — log out and back in (or `newgrp docker`), otherwise the error persists and looks unfixed.

## Heap sizing
Sized for the smallest host this runs on (4 cores, 5.1 GiB RAM, nothing else on it):

| Process  | Heap               | Why |
|----------|--------------------|-----|
| Elasticsearch | `-Xms1g -Xmx1g`  | Floor for usable indexing/search on a few GB of logs; beyond ~2 GiB here it just starves the page cache Lucene wants |
| Logstash | `-Xms512m -Xmx512m` | The pipeline is one filter chain; 512 MiB is ample |
| Kibana   | (no JVM knob) ~700 MiB RSS | Node process, not heap-tuned via env |

ES 1g + LS 512m + Kibana ~700m + OS ≈ stays under 5 GiB with headroom. Bigger host → raise `ES_JAVA_OPTS` in `docker-compose.yml` first; keep the sum of heaps clearly below physical RAM.

## `.env` convention
Host-specific values live in `.env` next to `docker-compose.yml` and are **gitignored** — they must never reach the repo.

```bash
# .env — on the ELK host only
# REQUIRED, created once — stable Kibana encryption key (alerting/rules API
# returns 500 without it, and rule objects cannot be decrypted after a key
# change). Generate: head -c 32 /dev/urandom | base64 | tr -dc a-zA-Z0-9 | head -c 44
KIBANA_ENCRYPTION_KEY=<44-char value>
KIBANA_PUBLIC_BASE_URL=http://<elk-host>:5601
# Optional inventory scanner overrides (defaults work; CIDRs are examples from
# RFC 5737 doc space — put your real subnets here, they stay out of git):
# NETDISCO_SUBNETS=192.0.2.0/24 198.51.100.0/24
# NETDISCO_DEEP=true
# NETDISCO_INTERVAL=900
```

Compose interpolates it into Kibana's `server.publicBaseUrl` (`${KIBANA_PUBLIC_BASE_URL:-http://localhost:5601}`), so the committed file works unchanged on a laptop while the real host advertises its LAN URL in generated links. Add future host-specific values the same way: parameterize in `docker-compose.yml`, set the real value in `.env`.

## Pre-reinstall backup (outside this repo)
A backup of the **pre-reinstall** server exists outside this repo at `~/Desktop/elk-server-backup/` (MANIFEST.md + patch + `server-home/`). Read the manifest before touching it. Two standing warnings:

- Its `elasticsearch.yml` contains a **leaked encryption key** — never commit the file or any of its values, and rotate that key before ever re-enabling security.
- Nothing from that bundle is ever copied into this repo; concrete host details (IPs, hostnames, paths, usernames) stay out of git. This repo uses placeholders (`<elk-host>`, `<user>`) everywhere.
