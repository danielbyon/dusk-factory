"""Qualification predicates over saved observations. No process or file access."""

import hashlib
import json


def competing_proposals(proposals, operation, receipt):
    """Require distinct monitor and notification proposals on the same committed revision."""
    if receipt["kind"] != "committed" or len({p["attempt"] for p in proposals}) != len(proposals):
        return set()
    current = [p for p in proposals if p["operation"] == operation and p["source"] == receipt["revision"]]
    recovery = {p["attempt"] for p in current if p["origin"] == "monitor"}
    notified = {p["attempt"] for p in current if p["origin"] == "notification"
                and p["request"] == receipt["requestID"] and p["commit"] == receipt["revision"]}
    return recovery | notified if recovery and len(notified) == 1 else set()


def writer_order(closed, cleared, released, claim, send):
    binding = closed["key"]
    proof = released["proof"]
    return (closed["tick"] < cleared["tick"] < send["tick"]
            and binding == cleared["key"] == released["decision"]["key"] == proof["proof"]["key"]
            and proof["proof"]["reference"] == cleared["reference"]
            and proof["proof"]["writers"] == "clear" and proof["proofAfterClosure"]
            and proof["reservations"] == [] and released["revision"] < claim["revision"]
            and claim["decision"]["kind"] == "claim" and claim["decision"]["key"] == send["key"])


def late_delivery(held, sent, forwarded, handled, stop_revision, confirmed):
    report = handled["proof"]["report"]
    digest = hashlib.sha256(json.dumps(report, separators=(",", ":"), sort_keys=True,
                                       ensure_ascii=False, allow_nan=False).encode()).hexdigest()
    return (held["key"] == sent["key"] == forwarded["key"] == handled["decision"]["key"] == report["key"]
            and digest == held["digest"] == sent["digest"] == forwarded["digest"]
            and held["tick"] < confirmed < min(sent["tick"], forwarded["tick"])
            and handled["revision"] > stop_revision and handled["proof"].get("retainedLateReply") is True
            and report["active"] and not report["stopped"])


def missing_observation(material, loss, witness, events):
    retained, missing = material["samples"]
    binding = material["key"]
    return (binding == loss["key"] == witness["key"] and witness["missing"] == missing["id"]
            and witness["row"] == [binding["operation"], binding["attempt"]]
            and loss["before"] in (0, 1) and loss["missing"] == missing and loss["retained"] == [retained]
            and missing["kind"] == "evidence" and retained["kind"] == "execution"
            and all("sequence" not in item for item in material["samples"])
            and [event["sequence"] for event in events] == [1, 2] and events[0]["kind"] == "acceptance"
            and events[1] == dict(retained, sequence=2) and all(e["id"] != missing["id"] for e in events))
