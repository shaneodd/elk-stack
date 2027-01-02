#!/usr/bin/env python3
"""Kibana saved objects + alert rules for the asset-inventory dashboard.

Prints one saved object per line (NDJSON for /api/saved_objects/_import) on
stdout. RULES is imported by load-inventory.sh and POSTed to the alerting API.
Legacy kbnLegacy vis types (metric/table) are used deliberately: esql-based
objects need newer APIs and are more brittle through the import endpoint.
"""
import json

VERSION = "7.10.2"
DV = "asset-inventory"          # data view id (created by load-inventory.sh)
DV_REF = [{"name": "kibanaSavedObjectMeta.searchSourceJSON.index",
           "type": "index-pattern", "id": DV}]


def search_source(query=None, lucene=None):
    # Kibana 9.5 expects the modern Query object {language, query} here.
    # The legacy {"query": <dsl>} wrapper is stored verbatim as a raw DSL
    # leaf and lands in bool.must, making every panel query fail with
    # "[1:36] unknown field [query]".
    ss = {"version": VERSION, "index": DV,
          "query": {"language": "kuery", "query": ""}, "filter": []}
    if lucene:
        ss["filter"] = [{"meta": {"index": DV, "alias": None, "type": "query",
                                  "key": None, "negate": False, "disabled": False,
                                  "value": lucene},
                         "query": {"query_string": {
                             "query": lucene, "analyze_wildcard": True}}}]
    if query:
        # raw ES DSL leaf, stored the way Kibana's DSL query language does
        ss["query"] = {"language": "lucene", "query": query}
    return json.dumps(ss)


def terms(field, agg_id, size=50, label=None, order_by="1"):
    a = {"id": str(agg_id), "enabled": True, "type": "terms", "schema": "bucket",
         "params": {"field": field, "size": size, "order": "desc",
                    "orderBy": order_by, "otherBucket": False,
                    "otherBucketLabel": "Other", "missingBucket": True,
                    "missingBucketLabel": "(none)"}}
    if label:
        a["params"]["customLabel"] = label
    return a


def metric(agg_id, typ, field=None, label=None):
    a = {"id": str(agg_id), "enabled": True, "type": typ, "schema": "metric",
         "params": {}}
    if field:
        a["params"]["field"] = field
    if label:
        a["params"]["customLabel"] = label
    return a


def table_vis(vid, title, aggs, lucene=None):
    vis = {"title": title, "type": "table",
           "params": {"perPage": 25, "showPartialRows": False,
                      "showMeticsAtAllLevels": False, "showTotal": False,
                      "sortDim": 1, "sortMetric": None, "totalFunc": "sum",
                      "percentageMode": False, "resizeColumns": True,
                      "tableColumns": {"aggregateLimit": 5, "order": "desc",
                                       "orderBy": "1"}},
           "aggs": aggs, "type": "table"}
    return {"id": vid, "type": "visualization", "updated_at": "2020-01-01T00:00:00.000Z",
            "attributes": {"title": title, "visState": json.dumps(vis),
                           "uiStateJSON": "{}", "description": "",
                           "version": 1, "kibanaSavedObjectMeta":
                               {"searchSourceJSON": search_source(lucene=lucene)}},
            "references": DV_REF}


METRIC_PARAMS = {
    "addLegend": False, "addTooltip": True,
    "gauge": {"autoExtend": False, "backStyle": "Full", "extBg": False,
              "extBgColor": "#FFFFFF", "extArc": False,
              "extArcColor": "rgba(245, 233, 139, 0.4)", "linesWidth": 2,
              "lineColor": "#627990", "lineStops": None, "percentColor": "green",
              "showPointer": True, "needleColor": "rgb(40, 113, 184)",
              "type": "Meter",
              "thresholds": {"mode": "percentage", "steps": [
                  {"color": "rgb(61, 162, 80)", "style": {
                      "backgroundColor": "rgb(61, 162, 80)", "backgroundAlpha": 1},
                   "value": 0}]}},
    "axis": {"show": True, "rangeType": "Value", "scale": "linear",
             "labels": {"show": True}, "forceFitTicks": False},
    "grid": {"categoryLines": False, "style": {"color": "#eee"},
             "valueAxis": "valueAxis"},
    "categoryAxes": [{"id": "categoryAxis", "show": True, "scaleLines": 0}],
    "timeRegions": [],
}


def count_metric_vis(vid, title, label, lucene=None):
    vis = {"title": title, "type": "metric", "params": METRIC_PARAMS,
           "aggs": [metric(1, "count", label=label)], "type": "metric"}
    return {"id": vid, "type": "visualization", "updated_at": "2020-01-01T00:00:00.000Z",
            "attributes": {"title": title, "visState": json.dumps(vis),
                           "uiStateJSON": "{}", "description": "", "version": 1,
                           "kibanaSavedObjectMeta":
                               {"searchSourceJSON": search_source(lucene=lucene)}},
            "references": DV_REF}


# ---------- panels ----------
OBJECTS = [
    count_metric_vis("inv-devices-count", "Devices seen (window)", "Devices seen"),
    count_metric_vis("inv-needs-updates-count", "Needs updates",
                     "Devices w/ updates", "updates.available_count > 0"),
    table_vis("inv-by-category", "Inventory — by category",
              [metric(1, "count", label="Count"),
               terms("device.category", 2, label="Category")]),
    table_vis("inv-needs-updates", "Inventory — needs updates",
              [metric(1, "max", "updates.available_count", "Updates"),
               metric(2, "max", "updates.security_count", "Security"),
               terms("host.name", 3, order_by="1", label="Device"),
               terms("host.ip", 4, order_by="_count", label="IP")],
              lucene="updates.available_count > 0"),
    table_vis("inv-manual-review", "Inventory — manual review (no agent)",
              [metric(1, "count", label="Devices"),
               terms("host.name", 2, label="Device"),
               terms("host.ip", 3, order_by="_count", label="IP")],
              lucene="NOT agent.present:true AND netdisco.methods:*"),
    table_vis("inv-new-devices", "Inventory — new devices (24h)",
              [metric(1, "count", label="Devices"),
               terms("host.name", 2, label="Device"),
               terms("host.ip", 3, order_by="_count", label="IP")],
              lucene="first_seen:[now-24h TO *]"),
]

PANELS = [
    # (vis id, x, y, w, h)  — 48-column grid
    ("inv-devices-count",       0,  0,  8, 6),
    ("inv-needs-updates-count", 8,  0,  8, 6),
    ("inv-new-devices",        16,  0, 32, 6),
    ("inv-needs-updates",       0,  6, 24, 8),
    ("inv-manual-review",      24,  6, 24, 8),
    ("inv-by-category",         0, 14, 24, 8),
]

dash = {
    "id": "inv-network-inventory", "type": "dashboard",
    "updated_at": "2020-01-01T00:00:00.000Z",
    "attributes": {
        "title": "Network Inventory", "description":
            "All LAN devices from netdisco + update-checker agents (asset-inventory index).",
        "hits": 0, "timeRestore": True,
        "timeFrom": "now-24h/m", "timeTo": "now",
        "optionsJSON": json.dumps({"useMargins": True, "syncColors": False,
                                   "hidePanelTitles": False}),
        "panelsJSON": json.dumps([
            {"gridData": {"x": x, "y": y, "w": w, "h": h, "i": vid},
             "panelIndex": vid, "version": VERSION,
             "panelRefName": f"panel_{i}"}
            for i, (vid, x, y, w, h) in enumerate(PANELS)]),
        "uiStateJSON": "{}", "version": 1,
        "kibanaSavedObjectMeta": {"searchSourceJSON": search_source()},
    },
    "references": [{"name": f"panel_{i}", "type": "visualization", "id": vid}
                   for i, (vid, *_r) in enumerate(PANELS)],
}
OBJECTS.append(dash)


# ---------- alert rules (POST/PUT /api/alerting/rule) ----------
def es_query_rule(rid, name, query, window, interval, size=500):
    """Build a .es-query rule — the 9.5 search-threshold equivalent.

    Verified against the live 9.5 API: `index` must be an ARRAY, the query
    rides in `esQuery` as a JSON *string* that contains a "query" key, and the
    lookback is timeWindowSize/timeWindowUnit over timeField. The old `.query`
    type and the `notify` field no longer exist (create 400s / drops them);
    alerts surface in Kibana's Rules UI without connector actions.
    """
    return {"id": rid, "name": name, "consumer": "observability",
            "rule_type_id": ".es-query", "enabled": True,
            "schedule": {"interval": interval},
            "params": {"index": ["asset-inventory"],
                       "esQuery": json.dumps({"query": query}),
                       "timeWindowSize": int(window[:-1]), "timeWindowUnit": window[-1],
                       "timeField": "last_seen", "size": size,
                       "threshold": ["0"], "thresholdComparator": ">"}}


RULES = [
    es_query_rule("inv-rule-updates-pending", "Inventory: updates pending",
                  {"range": {"updates.available_count": {"gt": 0}}},
                  "60m", "1h"),
    es_query_rule("inv-rule-agent-stale", "Inventory: agent check-in stale",
                  {"bool": {"must": [
                      {"term": {"agent.present": True}},
                      {"range": {"updates.checked_at": {"lte": "now-48h"}}},
                  ]}},
                  "2880m", "1h"),
    es_query_rule("inv-rule-new-device", "Inventory: new device seen",
                  {"range": {"first_seen": {"gte": "now-24h"}}},
                  "1440m", "15m"),
]


if __name__ == "__main__":
    # The data view must be part of the import batch: Kibana 9.x cannot resolve
    # index-pattern references against a data view that lives outside the file.
    data_view = {
        "id": DV,
        "type": "index-pattern",
        "updated_at": "2020-01-01T00:00:00.000Z",
        "references": [],
        "attributes": {"title": DV, "timeFieldName": "last_seen"},
    }
    print(json.dumps(data_view, separators=(",", ":")))
    for o in OBJECTS:
        print(json.dumps(o, separators=(",", ":")))
