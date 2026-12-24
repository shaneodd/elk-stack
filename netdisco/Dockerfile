FROM alpine:3.20

# nmap/arp-scan for discovery, bind-tools for reverse DNS, jq/curl to build & POST docs.
RUN apk add --no-cache \
      nmap \
      arp-scan \
      bind-tools \
      iproute2 \
      curl \
      jq \
      bash

COPY scan.sh /usr/local/bin/scan.sh
RUN chmod +x /usr/local/bin/scan.sh

# network_mode: host is set in docker-compose.yml (raw sockets need real L2).
ENTRYPOINT ["/usr/local/bin/scan.sh"]
