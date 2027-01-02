#!/usr/bin/env python3
"""Contract check for the asset document.

schema/asset-document.json (the spec) declares every field an asset document
may carry: name, type, owner, requiredness, allowed values. This script
verifies both adapters against it:

  1. Every feed. Each feed script runs with DRY_RUN=1 (print the document(s)
     it would POST, no package queries, no discovery, no POST); every emitted
     field must exist in the spec, be owned by that feed (or by everyone),
     match its type, respect its enum, and every field the spec requires of
     that feed must actually be emitted.
  2. The index template. logstash/template/asset-inventory.json must map
     every spec field with a compatible ES type, map nothing the spec does
     not declare, and set "dynamic": false so stray fields cannot redefine
     the document.

Run from anywhere; paths are resolved relative to the repository:

    python3 scripts/check-agent-payload.py

The feed scripts run in DRY_RUN mode only, so this is safe against a live
stack. Requires python3 (host side — the containers do not have it).
"""

import json
import os
import re
import shutil
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SPEC_PATH = os.path.join(ROOT, "schema", "asset-document.json")
TEMPLATE_PATH = os.path.join(ROOT, "logstash", "template", "asset-inventory.json")


def _netdisco_argv():
    # scan.sh needs jq; on hosts without it (servers run the stack, not dev
    # tooling) drive the netdisco container - the image where the feed really
    # lives, so the check covers what is deployed.
    if shutil.which("jq"):
        return ["bash", os.path.join(ROOT, "netdisco", "scan.sh")]
    return ["docker", "exec", "-e", "DRY_RUN=1",
            os.environ.get("NETDISCO_CONTAINER", "netdisco01"),
            "bash", "/usr/local/bin/scan.sh"]


FEEDS = {                      # owner name in the spec -> (argv emitting DRY docs)
    "netdisco": _netdisco_argv(),
    "linux-agent": ["bash", os.path.join(ROOT, "agents", "update-checker", "update-checker.sh")],
    "opnsense-update-checker": ["sh", os.path.join(ROOT, "agents", "opnsense-update-checker",
                               "update-checker.sh")],
}

SPEC_TYPES = {"keyword", "keyword[]", "long", "boolean", "date", "object[]"}
ES_TYPE = {"keyword": "keyword", "keyword[]": "keyword", "long": "long",
           "boolean": "boolean", "date": "date"}
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$")
DOC_ID_RE = re.compile(r"^(mac:[0-9a-f]{2}(:[0-9a-f]{2}){5}|ip:.+)$")


def load_spec():
    with open(SPEC_PATH) as f:
        raw = json.load(f)
    spec = {}
    for key, field in raw.items():
        if key.startswith("_"):
            continue
        if "type" not in field:          # e.g. doc_id: a rule, not a stored field
            continue
        owners = field["owner"]
        if isinstance(owners, str):
            owners = [owners]
        spec[key] = {"type": field["type"], "owners": set(owners),
                     "required": field.get("required", False),
                     "enum": field.get("enum")}
    errors = []
    for path, field in spec.items():
        if field["type"] not in SPEC_TYPES:
            errors.append(f"spec: {path}: unknown type {field['type']!r}")
        bad = field["owners"] - {"any", "pipeline"} - set(FEEDS)
        if bad:
            errors.append(f"spec: {path}: unknown owner(s) {sorted(bad)}")
    return spec, errors


def load_template():
    """-> (dynamic_setting, {dotted_path: es_type}, {dotted_object_paths})"""
    with open(TEMPLATE_PATH) as f:
        tpl = json.load(f)
    mappings = tpl["template"]["mappings"]

    leaves, objects = {}, set()

    def walk(props, prefix):
        for name, node in props.items():
            path = f"{prefix}{name}"
            if "properties" in node:
                objects.add(path)
                walk(node["properties"], path + ".")
            elif "type" in node:
                leaves[path] = node["type"]

    walk(mappings.get("properties", {}), "")
    return mappings.get("dynamic"), leaves, objects


def flatten(doc, prefix=""):
    """-> {dotted_path: value}; nulls dropped (ES treats them as absent)."""
    out = {}
    for key, value in doc.items():
        if value is None:
            continue
        path = f"{prefix}{key}"
        if isinstance(value, dict):
            out.update(flatten(value, path + "."))
        else:
            out[path] = value
    return out


def check_value(path, value, field, feed):
    errors = []
    t = field["type"]

    def one(v):
        if t == "keyword":
            return isinstance(v, str)
        if t == "long":
            return isinstance(v, int) and not isinstance(v, bool)
        if t == "boolean":
            return isinstance(v, bool)
        if t == "date":
            return isinstance(v, str) and bool(DATE_RE.match(v))
        return True

    if t == "object[]":
        if not isinstance(value, list) or not all(isinstance(x, dict) for x in value):
            errors.append(f"{feed}: {path}: expected a list of objects, got {value!r:.60}")
        return errors
    if t == "keyword[]":
        values = value if isinstance(value, list) else [value]
        if not all(isinstance(v, str) for v in values):
            errors.append(f"{feed}: {path}: expected string or list of strings, got {value!r:.60}")
        values = [v for v in values if isinstance(v, str)]
    else:
        values = [value]
        if not one(value):
            errors.append(f"{feed}: {path}: {t}-typed field got {value!r:.60}")
    if field["enum"]:
        for v in values:
            if isinstance(v, str) and v not in field["enum"]:
                errors.append(f"{feed}: {path}: {v!r} not in enum {field['enum']}")
    return errors


def check_feed(feed, argv, spec):
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": os.environ.get("HOME", "/"),
           "DRY_RUN": "1"}
    proc = subprocess.run(argv, capture_output=True, text=True, env=env, timeout=120)
    if proc.returncode != 0:
        return ([f"{feed}: exited {proc.returncode} under DRY_RUN=1: {proc.stderr.strip()[:200]}"],
                0)
    lines = [ln for ln in proc.stdout.splitlines() if ln.strip()]
    if not lines:
        return ([f"{feed}: DRY_RUN=1 printed no document"], 0)

    errors, emitted = [], set()
    docs = []
    for line in lines:
        try:
            docs.append(json.loads(line))
        except json.JSONDecodeError as e:
            errors.append(f"{feed}: not valid JSON ({e}): {line[:80]}")
    for doc in docs:
        if not isinstance(doc.get("_id"), str) or not DOC_ID_RE.match(doc["_id"]):
            errors.append(f"{feed}: bad doc id {doc.get('_id')!r} "
                          f"(expected mac:<aa:bb:...> or ip:<addr>)")
        for path, value in flatten(doc).items():
            if path == "_id":     # the doc id: a rule checked above, not a stored field
                continue
            emitted.add(path)
            field = spec.get(path)
            if field is None:
                errors.append(f"{feed}: {path}: not in the spec")
                continue
            if "any" not in field["owners"] and feed not in field["owners"]:
                errors.append(f"{feed}: {path}: owned by {sorted(field['owners'])}, "
                              f"not emitted by this feed")
            errors += check_value(path, value, field, feed)
    for path, field in spec.items():
        if field["required"] and feed in field["owners"] and path not in emitted:
            errors.append(f"{feed}: required field {path} missing from emitted document(s)")
    return errors, len(docs)


def check_template(spec, dynamic, leaves, objects):
    errors = []
    if dynamic is not False:
        errors.append('template: mappings must set "dynamic": false '
                      f"(got {dynamic!r}) — stray feed fields would redefine the document")
    for path, field in spec.items():
        if field["type"] == "object[]":
            if path not in objects:
                errors.append(f"template: {path}: spec object[] field has no mapping object")
            continue
        want = ES_TYPE[field["type"]]
        got = leaves.get(path)
        if got is None:
            errors.append(f"template: {path}: spec field is not mapped")
        elif got != want:
            errors.append(f"template: {path}: mapped {got}, spec says {want}")
    for path in sorted(leaves):
        if path not in spec:
            errors.append(f"template: {path}: mapped but not in the spec")
    # An object node is legal if the spec declares an object[] field there
    # (e.g. updates.items) or if some spec field lives beneath it (e.g. host).
    for path in sorted(objects):
        if any(p == path or p.startswith(path + ".") for p, f in spec.items()
               if f["type"] == "object[]"):
            continue
        if not any(p.startswith(path + ".") for p in spec):
            errors.append(f"template: {path}: mapping object has no spec field beneath it")
    return errors


def main():
    spec, errors = load_spec()
    if errors:
        print("\n".join("  " + e for e in errors))
        sys.exit("FAIL: the spec itself is inconsistent")

    for feed, argv in FEEDS.items():
        result = check_feed(feed, argv, spec)
        errors += result[0]
        if not result[0]:
            print(f"  OK  {feed}: {result[1]} document(s) conform to the spec")

    errors += check_template(spec, *load_template())
    if not errors:
        dyn, leaves, _ = load_template()
        print(f"  OK  template: {len(leaves)} fields mapped, dynamic=false")
        print(f"PASS: asset document contract holds ({len(spec)} spec fields).")
        return
    print("\n".join("  FAIL " + e for e in errors))
    sys.exit(f"FAIL: {len(errors)} contract violation(s); the spec is {SPEC_PATH}")


if __name__ == "__main__":
    main()
