"""Qualification predicates over saved observations. No process or file access."""

from collections import Counter
import hashlib
import json


def executions_match(events, invocations):
    """Match each execution to the invocation on the same attempt, including repeats."""
    recorded = Counter((attempt, event["reference"]) for attempt, event in events if event["kind"] == "execution")
    return recorded == Counter((i["key"]["attempt"], i["invocation"]) for i in invocations)


def competing_proposals(proposals, operation, receipt):
    """Require distinct monitor and notification proposals on the same committed revision."""
    if receipt["kind"] != "committed" or len({p["attempt"] for p in proposals}) != len(proposals):
        return set()
    current = [p for p in proposals if p["operation"] == operation and p["source"] == receipt["revision"]]
    recovery = {p["attempt"] for p in current if p["origin"] == "monitor"}
    notified = {p["attempt"] for p in current if p["origin"] == "notification"
                and p["request"] == receipt["requestID"] and p["commit"] == receipt["revision"]}
    return recovery | notified if recovery and len(notified) == 1 else set()


def _digest(body):
    encoded = json.dumps(body, separators=(",", ":"), sort_keys=True, ensure_ascii=False, allow_nan=False)
    return hashlib.sha256(encoded.encode()).hexdigest()


def _identified(row, binding, kind):
    revision, request, record = row["revision"], row["request"], row["decision"]
    return (set(binding) == {"history", "operation", "attempt", "digest"}
            and all(isinstance(value, str) and value.strip() for value in binding.values())
            and type(revision) is int and revision > 0 and isinstance(request, str) and bool(request.strip())
            and type(record["source"]) is int and record["source"] == revision - 1 and type(record["time"]) is int
            and record["key"] == binding and record["kind"] == kind)


def _committed(row, receipts):
    revision, request = row["revision"], row["request"]
    matches = [r for r in receipts if r.get("requestID") == request or r["revision"] == revision]
    if len(matches) != 1:
        return False
    receipt = matches[0]
    return (receipt["kind"] == "committed" and receipt["reference"] == row["decision"]["key"]["operation"]
            and receipt["requestID"] == request and type(receipt["revision"]) is int and receipt["revision"] == revision)


def _page(report, binding, *, control=False):
    """Check the accepted pages used by the result and withheld-reply witnesses."""
    if (type(report["major"]) is not int or report["major"] != 1 or report["key"] != binding
            or report["disposition"] != "accepted" or type(report["active"]) is not bool
            or report["stopped"] is not control or report["observationGap"] is not False
            or type(report["highWater"]) is not int or not 0 <= report["highWater"] < 2**63 - 1
            or report["stream"] not in ("unknown", "open", "ended") or ("interruption" in report and not control)
            or not isinstance(report["events"], list) or len(report["events"]) > 64):
        return False
    kinds = {"acceptance", "execution", "intervention", "question", "progress", "evidence", "outcome"}
    if control:
        kinds.add("stop")
    ids, sequences = set(), set()
    for event in report["events"]:
        n, uid, ref = event["sequence"], event["id"], event["reference"]
        if (type(n) is not int or not 0 < n <= report["highWater"] or n in sequences
                or not isinstance(uid, str) or not uid or uid in ids
                or not isinstance(ref, str) or not ref.strip() or len(ref) > 256
                or event["kind"] not in kinds):
            return False
        sequences.add(n)
        ids.add(uid)
    if "interruption" in report:
        return (report["interruption"] == "owner" and report["result"] == "interrupted"
                and report["launchClosed"] is True and not report["active"])
    if "result" in report:
        return report["result"] == "succeeded" and report["launchClosed"] is True and not report["active"]
    return report["launchClosed"] is False


def _matching_proof(proof, binding):
    return (type(proof["major"]) is int and proof["major"] == 1 and proof["key"] == binding
            and proof["targetMatches"] is True and isinstance(proof["reference"], str)
            and bool(proof["reference"].strip()) and len(proof["reference"]) <= 256
            and proof["effect"] in ("verified", "absent", "unknown", "ambiguous")
            and proof["writers"] in ("clear", "present", "unknown", "isolated"))


def _receive(state, evidence, binding, events, time):
    report = evidence["report"]
    high = report["highWater"]
    prefix = evidence.get("reportedThrough", 0)
    if (not _page(report, binding) or evidence["contact"] != "connected" or high < state["highWater"]
            or state["stream"] == "ended" and (report["stream"] != "ended" or high != state["highWater"])
            or type(prefix) is not int or not 0 <= prefix <= state["acknowledged"]):
        return False
    for event in report["events"]:
        if events.setdefault(event["sequence"], event) != event:
            return False
    while state["acknowledged"] + 1 in events:
        state["acknowledged"] += 1
    state.update(delivery="accepted", highWater=high, active=report["active"], stream=report["stream"],
                 reportedThrough=max(state["reportedThrough"], prefix))
    state.setdefault("acceptedAt", time)
    if report["active"]:
        state.setdefault("activityAt", time)
    if "result" in report:
        state.update(terminal="succeeded", terminalAt=time, launchClosed=True)
    return True


def verified_result(facts, binding):
    """Check the successful turn at the marker. Adjacent receipts alone cannot prove atomicity."""
    try:
        claim, = facts["attempts"]
        order, slot = claim["order"], claim["slot"]
        rows = facts["dispatch"]
        if (binding != dict(history=facts["history"], operation=order["operation"], attempt=order["attempt"],
                            digest=_digest(order)) or order["history"] != facts["history"] or facts["claims"] != []
                or type(slot) is not int or slot < 0 or type(facts["revision"]) is not int
                or rows[-1]["revision"] != facts["revision"] or len({r["request"] for r in rows}) != len(rows)):
            return False
        writers = ["checkout:" + order["target"]["checkout"]["commonDirectory"]]
        if "scratch" in order["scope"]:
            writers.append("resource:" + order["scope"]["scratch"]["resource"])
        events = {}
        state = dict(order=order, slot=slot, claimedAt=rows[0]["decision"]["time"], active=False, delivery="uncertain",
                     contact="unknown", stream="unknown", highWater=0, acknowledged=0, reportedThrough=0,
                     launchClosed=False, observedAfterClosure=False, controlDelivered=False, stopObserved=False,
                     observationGap=False)
        # The terminal page and the releasing proof can share a receipt. A
        # separate proof must immediately follow the page in this snapshot.
        end = rows[-1]
        page = end if "report" in end["proof"] else rows[-2]
        if (page is not end and (page["revision"] + 1 != end["revision"] or "proof" in page["proof"]
                                 or page["decision"]["time"] >= end["decision"]["time"])):
            return False
        if "reportedThrough" not in page["proof"] or page["proof"]["report"]["stream"] != "ended":
            return False
        previous, last_time = 0, state["claimedAt"]
        for index, row in enumerate(rows):
            evidence, decision = row["proof"], row["decision"]
            when = decision["time"]
            kind = "claim" if index == 0 else "observation"
            if index == 1 and "initiatedAt" in claim:
                kind = "initiation"
            if (not _identified(row, binding, kind) or not _committed(row, facts["receipts"])
                    or row["revision"] <= previous or when < last_time or "retainedLateReply" in evidence):
                return False
            previous, last_time = row["revision"], when
            if kind != "observation":
                if any(k in evidence for k in ("contact", "report", "proof", "proofAfterClosure", "reportedThrough")):
                    return False
                if kind == "initiation":
                    state.update(delivery="dispatched", initiatedAt=when)
            else:
                state["contact"] = evidence["contact"]
                if "report" in evidence:
                    if not _receive(state, evidence, binding, events, when):
                        return False
                else:
                    contacts = ("connected",) if row is end else ("transportLost", "unavailable")
                    if "reportedThrough" in evidence or state["contact"] not in contacts:
                        return False
                if "proof" in evidence:
                    proof = evidence["proof"]
                    if not _matching_proof(proof, binding) or evidence["proofAfterClosure"] is not state["launchClosed"]:
                        return False
                    state.update(observer=proof, observedAfterClosure=state["launchClosed"])
                    if proof["effect"] == "verified" and "independentEffect" not in state:
                        state.update(independentEffect=proof, independentEffectAt=when)
                elif "proofAfterClosure" in evidence:
                    return False
                # An append can be visible while the receiver still withholds acceptance.
                if "acceptedAt" in state and "independentEffect" in state:
                    state.setdefault("verifiedAt", when)
                if row is not end and row is not page and ("verifiedAt" in state or state["launchClosed"]):
                    return False
            expected = [] if row is end else writers if row is page else [f"slot:{slot}", *writers]
            if (evidence["delivery"] != state["delivery"] or evidence["reservations"] != expected
                    or type(evidence["acknowledged"]) is not int or evidence["acknowledged"] != state["acknowledged"]
                    or evidence["stateDigest"] != _digest(state)):
                return False
        stored = facts["workerRows"]
        release = end["proof"]["proof"]
        return (state["launchClosed"] and state["observedAfterClosure"] and release["effect"] == "verified"
                and release["writers"] == "clear" and _digest(claim) == _digest(state)
                and len(stored) == len(events) == len({e["id"] for _, e in stored})
                and all(attempt == binding["attempt"] and type(e["sequence"]) is int
                        and events.get(e["sequence"]) == e for attempt, e in stored))
    except (KeyError, IndexError, ValueError, TypeError, AttributeError):
        return False


def _target_pages(dispatch, receipts, binding, stored=None):
    """Bind each page before deciding whether it belongs to another attempt."""
    seen = set()
    for row in dispatch:
        if "report" not in row["proof"]:
            continue
        key = row["decision"]["key"]
        if (key != row["proof"]["report"]["key"] or not _identified(row, key, "observation")
                or not _committed(row, receipts) or row["revision"] in seen):
            raise ValueError("Conflicting page attribution")
        seen.add(row["revision"])
        if stored is not None and row["proof"]["contact"] == "connected":
            for event in row["proof"]["report"]["events"]:
                seq = event["sequence"]
                if type(seq) is not int or stored.get((key["attempt"], seq)) != event:
                    raise ValueError("Event does not match its stored attempt and sequence")
        if key["attempt"] != binding["attempt"]:
            # A retry can share the operation, but the order digest includes the attempt.
            if key["digest"] == binding["digest"]:
                raise ValueError("Another attempt reused the held order digest")
            continue
        if key != binding:
            raise ValueError("Attempt identity changed")
        yield row


def late_reports(dispatch, receipts, held):
    """Find the withheld reply for this attempt. A proof can have its own receipt."""
    try:
        pages = [r for r in _target_pages(dispatch, receipts, held["key"]) if r["proof"].get("retainedLateReply")]
        return pages if len(pages) == 1 and _digest(pages[0]["proof"]["report"]) == held["digest"] else []
    except (KeyError, ValueError, TypeError, AttributeError):
        return []


def writer_order(closed, cleared, released, claim, send):
    binding = closed["key"]
    proof = released["proof"]
    return (closed["tick"] < cleared["tick"] < send["tick"]
            and binding == cleared["key"] == released["decision"]["key"] == proof["proof"]["key"]
            and proof["proof"]["reference"] == cleared["reference"]
            and proof["proof"]["targetMatches"] and proof["proof"]["writers"] == "clear" and proof["proofAfterClosure"]
            and proof["reservations"] == [] and released["revision"] < claim["revision"]
            and claim["decision"]["kind"] == "claim" and claim["decision"]["key"] == send["key"])


def _late_window(held, handled, stop_revision, reports, facts):
    """Rebuild the prefix from committed pages. A later Stop can overtake the held reply."""
    binding = held["key"]
    evidence = handled["proof"]
    report = evidence["report"]
    prefix, high = evidence["reportedThrough"], report["highWater"]
    if not 0 <= prefix <= min(high, evidence["acknowledged"]):
        return False
    requests = [r for r in reports if r["key"] == binding and r["tick"] < held["tick"]
                and r["active"] is True and r["stopped"] is False]
    request, = requests
    if (request["phase"] != "report" or type(held["pid"]) is not int or request["pid"] != held["pid"]
            or any(type(request[k]) is not int for k in ("tick", "pid", "ack", "maximum", "count"))
            or (request["ack"], request["maximum"], request["count"]) != (prefix, high, len(report["events"]))
            or late_reports(facts["dispatch"], facts["receipts"], held) != [handled]):
        return False

    stored = {}
    ids = set()
    for attempt, event in facts["workerRows"]:
        seq = event["sequence"]
        if type(seq) is not int or seq < 1 or (attempt, seq) in stored or event["id"] in ids:
            return False
        ids.add(event["id"])
        stored[attempt, seq] = event

    ack = 0
    stopped = False
    previous = 0
    watermark = 0
    ended = False
    terminal = None
    for row in _target_pages(facts["dispatch"], facts["receipts"], binding, stored):
        revision = row["revision"]
        page = row["proof"]
        if revision > handled["revision"]:
            continue
        reply = page["report"]
        start, maximum = page["reportedThrough"], reply["highWater"]
        if (revision <= previous or page["contact"] != "connected" or page["delivery"] != "accepted"
                or not _page(reply, binding, control=stop_revision <= revision < handled["revision"])
                or type(start) is not int or not 0 <= start <= min(maximum, ack)):
            return False
        if revision == stop_revision:
            if prefix > ack:
                return False
            stopped = True
        # The receiver sampled the held page before the control. Only its
        # receipt came last. Check stream order separately from the saved prefix.
        if revision != handled["revision"]:
            for sample in (report, reply) if revision == stop_revision else (reply,):
                high = sample["highWater"]
                closed = sample["stream"] == "ended"
                if sample["stream"] == "unknown" or (sample["active"] and closed):
                    return False
                if high < watermark or (ended and (not closed or high != watermark)):
                    return False
                # The stream can stay open after the launch has a final result.
                outcome = sample.get("result"), sample.get("interruption")
                if terminal is not None and (not sample["launchClosed"] or outcome != terminal):
                    return False
                if sample["launchClosed"]:
                    terminal = outcome
                watermark, ended = high, closed
        end = min(start + 64, maximum)
        if reply["events"] != [stored[binding["attempt"], n] for n in range(start + 1, end + 1)]:
            return False
        ack = max(ack, end)
        if type(page["acknowledged"]) is not int or page["acknowledged"] != ack:
            return False
        previous = revision
    return stopped and previous == handled["revision"] and ack == evidence["acknowledged"]


def late_delivery(held, sent, forwarded, handled, stop_revision, confirmed, reports, facts):
    try:
        evidence, binding = handled["proof"], held["key"]
        report = evidence["report"]
        return (_identified(handled, binding, "observation") and evidence["contact"] == "connected"
                and evidence["delivery"] == "accepted" and evidence.get("retainedLateReply") is True
                and _page(report, binding) and report["active"] and binding == sent["key"] == forwarded["key"]
                and _digest(report) == held["digest"] == sent["digest"] == forwarded["digest"]
                and type(sent["pid"]) is int and sent["pid"] == held["pid"]
                and type(evidence["acknowledged"]) is int and type(evidence["reportedThrough"]) is int
                and all(type(v) is int for v in (stop_revision, held["tick"], confirmed, sent["tick"], forwarded["tick"]))
                and held["tick"] < confirmed < min(sent["tick"], forwarded["tick"])
                and handled["revision"] > stop_revision
                and _late_window(held, handled, stop_revision, reports, facts))
    except (KeyError, ValueError, TypeError, AttributeError):
        return False


def missing_observation(material, loss, witness, events):
    retained, missing = material["samples"]
    binding = material["key"]
    return (binding == loss["key"] == witness["key"] and witness["missing"] == missing["id"]
            and witness["row"] == [binding["operation"], binding["attempt"]]
            and loss["before"] == 1 and loss["missing"] == missing and loss["retained"] == [retained]
            and missing["kind"] == "evidence" and retained["kind"] == "execution"
            and all("sequence" not in item for item in material["samples"])
            and retained["reference"] == missing["reference"]
            and [event["sequence"] for event in events] == [1, 2, 3] and events[0]["kind"] == "acceptance"
            and events[1] == dict(retained, sequence=2) and events[2]["kind"] == "outcome"
            and events[2]["reference"] == "succeeded" and len({e["id"] for e in events}) == 3
            and all(e["id"] != missing["id"] for e in events))
