#!/usr/bin/env bash
# One-time load of the Filebeat sample dashboards into Kibana.
#
# Why not `filebeat setup --dashboards`?
# Kibana 8+/9 redacts GET /api/status for unauthenticated callers when
# xpack.security is disabled (the response has no `version` field), and
# beats aborts with "fail to parse kibana version ()". Instead we import
# the dashboard objects shipped inside the Filebeat image straight through
# Kibana's saved-objects import API.
#
# Prereqs: stack up (filebeat01, kibana01, es01 running), docker + python3 +
# curl on the host. Run from anywhere.
set -euo pipefail

KIBANA="${KIBANA:-http://localhost:5601}"
ES="${ES:-http://localhost:9200}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Copying bundled Kibana objects out of filebeat01..."
docker cp filebeat01:/usr/share/filebeat/kibana/7 "$TMP/k7"
docker cp filebeat01:/usr/share/filebeat/kibana/8 "$TMP/k8"

echo "Converting object files to NDJSON..."
python3 - "$TMP" <<'EOF'
import json, glob, sys, os
tmp = sys.argv[1]
out_path = os.path.join(tmp, "export.ndjson")
n = 0
with open(out_path, "w") as out:
    for d in ("k7", "k8"):
        for f in sorted(glob.glob(os.path.join(tmp, d, "*", "*.json"))):
            o = json.load(open(f))
            o.pop("version", None)
            a = o.get("attributes", {})
            ksm = a.get("kibanaSavedObjectMeta")
            if isinstance(ksm, dict):
                for k, v in ksm.items():
                    if not isinstance(v, str):
                        ksm[k] = json.dumps(v)
            for k, v in list(a.items()):
                # legacy saved objects store their payloads as JSON *strings*;
                # note visState is the one that does NOT end in "JSON"
                if (k.endswith("JSON") or k == "visState") and not isinstance(v, str):
                    a[k] = json.dumps(v)
            out.write(json.dumps(o, separators=(",", ":")) + "\n")
            n += 1
print(f"{n} objects")
EOF

echo "Ensuring filebeat-* data view exists..."
curl -sf -X POST "$KIBANA/api/saved_objects/index-pattern/filebeat-*" \
  -H "kbn-xsrf: true" -H "Content-Type: application/json" \
  -d '{"attributes":{"title":"filebeat-*","timeFieldName":"@timestamp","fields":"[]"}}' \
  >/dev/null || echo "(already exists or creation failed; continuing)"

echo "Importing saved objects into Kibana..."
curl -sf -X POST "$KIBANA/api/saved_objects/_import?overwrite=true" \
  -H "kbn-xsrf: true" -F "file=@$TMP/export.ndjson" |
  python3 -c "import sys,json; d=json.load(sys.stdin); print('success:', d['success'], '| imported:', d['successCount'], '| errors:', len(d.get('errors',[])))"

echo "Verifying index template loaded (from 'filebeat setup --index-management')..."
curl -sf -o /dev/null -w "filebeat-9.5.8 template: HTTP %{http_code}\n" \
  "$ES/_index_template/filebeat-9.5.8" ||
  echo "WARNING: template missing - run: docker compose exec -T filebeat filebeat setup --strict.perms=false --index-management -Eoutput.elasticsearch.enabled=true -Eoutput.elasticsearch.hosts=[\"http://elasticsearch:9200\"] -Eoutput.logstash.enabled=false"

echo "Done. Open Kibana -> Dashboards and filter for 'Filebeat'."
