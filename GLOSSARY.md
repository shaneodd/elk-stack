# Glossary

Project-specific vocabulary for the network-inventory stack. Depth terms
(module, interface, depth, seam, adapter, leverage, locality) are used with
their general meaning; "owner" below means the script entitled to write a
field of the asset document.

## Asset document

One document in the `asset-inventory` index describing one host — a netdisco
row, a Linux update report, an OPNsense report, or the fusion of all three.
Its shape is defined by the [asset spec](schema/asset-document.json), not by
any emitter. Owned by the pipeline: only the Logstash merge script writes the
`first_seen`/`last_seen` bookkeeping fields.

## Feed

A program that produces asset documents: `netdisco` (the scan), the Linux
update-checker agent, the OPNsense update-checker agent. Every document a
feed emits carries `source_feed` naming its producer. Each feed is an
**adapter** to the asset spec — the single place where that feed's private
names ("packages_available", status "ok") are translated into spec names
(`updates.available_count`, "current").

## Asset spec

`schema/asset-document.json` — the one declaration of every field in an asset
document: name, type, owning feed, requiredness, allowed values. A field is
written by exactly one feed, so ownership is part of a field's identity. The
index template and `scripts/check-agent-payload.py` are both derived-from and
validated-against the spec.

## Document id

The `_id` of an asset document: `mac:<mac>` — the lowercase, colon-separated
MAC of the NIC on the host's default route — falling back to `ip:<addr>`
when no MAC is known. All three feeds compute it the same way so their
documents merge into one per host. If the id is wrong, two feeds report the
same host as two assets — the only failure mode in this pipeline that
corrupts data rather than just delaying it.
