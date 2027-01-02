#!/usr/bin/env bash
# One-time (idempotent) load of the network-inventory Kibana/ES assets:
#   0. contract check (feeds + template vs schema/asset-document.json)
#   1. asset-inventory index template      (ES composable template)
#   2. asset-inventory data view           (time field = last_seen)
#   3. inventory dashboard + panels        (saved-objects import)
#   4. alert rules (updates / stale agent / new device)  via the alerting API
#   5. default index -> asset-inventory
#
# Mirrors load-dashboards.sh: plain curl against the APIs; works with
# xpack.security disabled. Run after `docker compose up`, once Kibana answers.
#
#   ./scripts/load-inventory.sh            (or KIBANA=http://<host>:5601 ...)
set -euo pipefail

KIBANA="${KIBANA:-http://localhost:5601}"
ES="${ES:-http://localhost:9200}"
DIR="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "0/5 Contract check (feeds and template vs schema/asset-document.json)..."
python3 "$DIR/scripts/check-agent-payload.py"

echo "Waiting for Kibana at $KIBANA ..."
for _ in $(seq 1 60); do
  curl -sf -o /dev/null -H 'kbn-xsrf: true' \
    "$KIBANA/api/saved_objects/_find?type=config&per_page=1" && break
  sleep 5
done

echo "1/5 Index template..."
curl -sf -X PUT "$ES/_index_template/asset-inventory" \
  -H 'Content-Type: application/json' \
  -d @"$DIR/logstash/template/asset-inventory.json" >/dev/null
echo "  PUT /_index_template/asset-inventory"

echo "2/5 Data view..."
curl -sf -X PUT "$KIBANA/api/saved_objects/index-pattern/asset-inventory" \
  -H 'kbn-xsrf: true' -H 'Content-Type: application/json' \
  -d '{"attributes":{"title":"asset-inventory","timeFieldName":"last_seen","fields":"[]"}}' \
  >/dev/null || echo "  (already exists)"

echo "3/5 Dashboard + panels..."
python3 "$DIR/scripts/inventory-objects.py" > "$TMP/objects.ndjson"
curl -sf -X POST "$KIBANA/api/saved_objects/_import?overwrite=true" \
  -H 'kbn-xsrf: true' -F "file=@$TMP/objects.ndjson" |
  python3 -c "import sys,json; d=json.load(sys.stdin); print('  imported:', d['successCount'], '| errors:', len(d.get('errors',[]))); [print('  ERROR', e) for e in d.get('errors',[])]"

echo "4/5 Alert rules..."
python3 - "$KIBANA" "$DIR/scripts/inventory-objects.py" <<'EOF'
import json, subprocess, sys, importlib.util
kibana, objs_py = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("io_", objs_py)
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)

def api(method, path, body=None):
    cmd = ["curl", "-s", "-X", method, kibana + path, "-H", "kbn-xsrf: true"]
    if body is not None:
        cmd += ["-H", "Content-Type: application/json", "-d", json.dumps(body)]
    res = subprocess.run(cmd, capture_output=True, text=True)
    out = res.stdout
    if res.returncode != 0 or not out.strip():
        sys.exit(f"  ERROR {method} {path}: curl failed rc={res.returncode} {res.stderr.strip()}")
    data = json.loads(out)
    # Kibana signals errors with a statusCode field in the JSON body.
    if isinstance(data, dict) and data.get("statusCode", 200) >= 400:
        sys.exit(f"  ERROR {method} {path}: {data.get('message', out[:200])}")
    return data

existing = {}
found = api("GET", "/api/alerting/rules/_find?per_page=200") or {}
for r in found.get("data", []):
    existing[r["name"]] = r["id"]

for rule in m.RULES:
    body = dict(rule)
    if rule["name"] in existing:
        rid = existing[rule["name"]]
        # Kibana 9.5: PATCH/_update are gone; PUT takes exactly {name, params,
        # schedule} and preserves everything else (enabled stays as the
        # operator left it). consumer/rule_type_id are create-only.
        api("PUT", f"/api/alerting/rule/{rid}",
            {k: rule[k] for k in ("name", "params", "schedule")})
        print(f"  updated  {rule['name']}")
    else:
        body.pop("id", None)          # API assigns ids on create
        api("POST", "/api/alerting/rule", body)
        print(f"  created  {rule['name']}")
EOF

echo "5/5 Default index..."
# Kibana 9.x: POST /api/kibana/settings with a "changes" body; the route can be
# unavailable depending on configuration, which is cosmetic.
curl -sf -X POST "$KIBANA/api/kibana/settings" -H 'kbn-xsrf: true' \
  -H 'Content-Type: application/json' \
  -d '{"changes":{"defaultIndex":"asset-inventory"}}' >/dev/null || \
  echo "  (settings API unavailable; pick 'asset-inventory' as default index in Kibana UI if desired)"

echo "Done. Kibana -> Dashboards -> 'Network Inventory'; rules under Stack Management -> Rules."
