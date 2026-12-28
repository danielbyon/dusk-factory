"""Check the driver and its case inventory without importing or running any participant."""

import ast
import builtins
import hashlib
import json
import os
from pathlib import Path
import subprocess
import symtable
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from evidence import (competing_proposals, executions_match, late_delivery, late_reports, missing_observation,
                      verified_result, writer_order)
from locking import reserve_writer, writer_state


def verify_names(path):
    source = path.read_text()
    tree = ast.parse(source, filename=str(path))
    compile(tree, str(path), "exec")
    table = symtable.symtable(source, str(path), "exec")
    known = set(dir(builtins)) | {"__file__"}
    known.update(s.get_name() for s in table.get_symbols() if s.is_assigned() or s.is_imported())
    scopes = [table]
    while scopes:
        scope = scopes.pop()
        for symbol in scope.get_symbols():
            if symbol.is_global() and symbol.is_referenced() and symbol.get_name() not in known:
                raise SystemExit(f"Unresolved {symbol.get_name()} in {path.name} {scope.get_name()}")
        scopes.extend(scope.get_children())
    return tree, known


def literal(tree, name):
    item, = [node for node in tree.body if isinstance(node, ast.Assign)
             and any(isinstance(t, ast.Name) and t.id == name for t in node.targets)]
    return ast.literal_eval(item.value)


def lock_probe(fd):
    """Run in a separate process because POSIX locks belong to the process."""
    state = writer_state(fd)
    try:
        reserve_writer(fd)
    except BlockingIOError:
        print(state, "excluded")
    else:
        print(state, "acquired")


def check_locks():
    # No participant runs. Keep an observer open while another process
    # tries the writer's one nonblocking acquisition on an empty file.
    scratch = HERE.parent / ".build" / "lock-checks"
    if scratch.resolve() != scratch:
        raise SystemExit("Invalid lock scratch path")
    scratch.mkdir(parents=True, exist_ok=True, mode=0o700)
    fd, name = tempfile.mkstemp(dir=scratch)

    def probe():
        source = "import sys; sys.path.insert(0, sys.argv[1]); import checks; checks.lock_probe(int(sys.argv[2]))"
        return subprocess.run([sys.executable, "-I", "-B", "-c", source, str(HERE), str(fd)],
                              pass_fds=(fd,), check=True, stdout=subprocess.PIPE, text=True, timeout=5).stdout.strip()

    with os.fdopen(fd, "r+b"), open(name, "rb") as reader:
        if writer_state(reader.fileno()) != "clear" or probe() != "clear acquired":
            raise SystemExit("Reader interfered with writer")
        reserve_writer(fd)
        if probe() != "present excluded":
            raise SystemExit("A second writer was not excluded")
    if Path(name).stat().st_size != 0:
        raise SystemExit("Lock probe wrote data")
    print("Checked reader overlap and writer exclusion on", name)


def check_result():
    """A delayed observer needs its own receipt immediately after the terminal page."""
    def digest(value):
        return hashlib.sha256(json.dumps(value, sort_keys=True, separators=(",", ":")).encode()).hexdigest()

    order = dict(history="H", operation="A", attempt="T", target=dict(checkout=dict(commonDirectory="/repo")), scope={})
    key = dict(history="H", operation="A", attempt="T", digest=digest(order))
    proof = dict(major=1, key=key, effect="verified", writers="clear", targetMatches=True, reference="sample")
    report = dict(major=1, key=key, disposition="accepted", active=False, result="succeeded",
                  launchClosed=True, stream="ended", highWater=0, stopped=False, observationGap=False, events=[])
    claim = dict(order=order, claimedAt=0, slot=0, active=False, delivery="uncertain", contact="unknown",
                 launchClosed=False, controlDelivered=False, stopObserved=False, observationGap=False,
                 observedAfterClosure=False, highWater=0, acknowledged=0, reportedThrough=0, stream="unknown")
    resources = ["slot:0", "checkout:/repo"]
    start = dict(revision=1, request="claim", decision=dict(key=key, kind="claim", source=0, time=0),
                 proof=dict(delivery="uncertain", reservations=resources, acknowledged=0, stateDigest=digest(claim)))
    claimed = dict(kind="committed", reference="A", revision=1, requestID="claim")
    pending = dict(claim, delivery="accepted", contact="connected", acceptedAt=2, terminalAt=2,
                   launchClosed=True, terminal="succeeded", stream="ended")
    released = dict(pending, observer=proof, independentEffect=proof, observedAfterClosure=True)
    state = dict(released, verifiedAt=3, independentEffectAt=3)
    record = dict(key=key, kind="observation", source=1, time=2)
    page = dict(contact="connected", delivery="accepted", report=report, reportedThrough=0, acknowledged=0,
                reservations=["checkout:/repo"], stateDigest=digest(pending))
    effect = dict(contact="connected", delivery="accepted", proof=proof, proofAfterClosure=True, acknowledged=0,
                  reservations=[], stateDigest=digest(state))
    first = dict(revision=2, request="page", decision=record, proof=page)
    last = dict(revision=3, request="effect", decision=dict(record, time=3, source=2), proof=effect)
    receipt = dict(kind="committed", reference="A", revision=2, requestID="page")
    final = dict(receipt, revision=3, requestID="effect")
    facts = dict(history="H", revision=3, claims=[], workerRows=[], attempts=[state],
                 dispatch=[start, first, last], receipts=[claimed, receipt, final])
    single = dict(released, verifiedAt=2, independentEffectAt=2)
    combined = dict(first, proof=dict(effect, report=report, reportedThrough=0, stateDigest=digest(single)))
    together = dict(facts, revision=2, attempts=[single], dispatch=[start, combined], receipts=[claimed, receipt])
    if not verified_result(facts, key) or not verified_result(together, key):
        raise SystemExit("Valid result receipts failed")
    event = dict(id="E", sequence=1, kind="evidence", reference="work")
    active = dict(major=1, key=key, disposition="accepted", active=True, stopped=False, launchClosed=False,
                  observationGap=False, highWater=1, events=[event], stream="open")
    running = dict(claim, contact="connected", delivery="accepted", acceptedAt=1, activityAt=1, active=True,
                   acknowledged=1, highWater=1, stream="open")
    earlier = dict(first, request="active", decision=dict(record, time=1),
                   proof=dict(page, acknowledged=1, report=active, reservations=resources, stateDigest=digest(running)))
    known = dict(single, acceptedAt=1, activityAt=1, acknowledged=1, highWater=1, reportedThrough=1)
    terminal = dict(combined["proof"], report=dict(report, highWater=1), acknowledged=1, reportedThrough=1,
                    stateDigest=digest(known))
    finish = dict(first, revision=3, decision=dict(record, source=2), proof=terminal)
    prior = dict(together, revision=3, attempts=[known], workerRows=[("T", event)], dispatch=[start, earlier, finish],
                 receipts=[claimed, dict(receipt, requestID="active"), dict(receipt, revision=3)])
    if not verified_result(prior, key):
        raise SystemExit("Terminal page cannot rely on the earlier saved event")
    ended = dict(earlier, proof=dict(earlier["proof"], report=dict(active, stream="ended"),
                                      stateDigest=digest(dict(running, stream="ended"))))
    if not verified_result(dict(prior, dispatch=[start, ended, finish]), key):
        raise SystemExit("An ended event stream need not end the turn")
    for change in (dict(disposition="excluded"), dict(disposition="invalid"), dict(launchClosed=True),
                   dict(active=0), dict(stopped=True), dict(highWater=True), dict(major=True)):
        row = dict(earlier, proof=dict(earlier["proof"], report=dict(active, **change)))
        if verified_result(dict(prior, dispatch=[start, row, finish]), key):
            raise SystemExit("Contradictory event source passed")
    for value in (False, 0.0):
        row = dict(last, proof=dict(effect, acknowledged=value))
        if verified_result(dict(facts, dispatch=[start, first, row]), key):
            raise SystemExit("Noninteger acknowledgment passed")
    for damaged in ([], [("T", event), ("T", event)], [("other", event)], [("T", dict(event, sequence=2))],
                    [("T", dict(event, id="other"))], [("T", dict(event, reference="other"))]):
        if verified_result(dict(prior, workerRows=damaged), key):
            raise SystemExit("Changed worker events passed")
    if verified_result(dict(prior, dispatch=[start, finish]), key):
        raise SystemExit("Stored event lost its original page")
    for rows in ([first], [last], [last, first], [first, first, last], [first, last, last], [combined, last],
                 [first, dict(last, request="page")], [dict(first, revision=1), last],
                 [dict(first, decision=dict(record, source=0)), last],
                 [dict(first, decision=dict(record, key=dict(key, digest="other"))), last],
                 [dict(first, proof=dict(page, report=dict(report, result="failed"))), last],
                 [dict(first, proof=dict(page, report=dict(report, result="interrupted"))), last],
                 [dict(first, proof=dict(page, reportedThrough=True)), last],
                 [dict(first, proof=dict(page, report=dict(report, major=True))), last],
                 [dict(first, proof=dict(page, report=dict(report, observationGap=True))), last],
                 [dict(first, proof=dict(page, report=dict(report, stopped=True))), last],
                 [dict(first, proof=dict(page, reservations=[])), last],
                 [dict(first, proof=dict(page, stateDigest="bad")), last],
                 [first, dict(last, decision=dict(last["decision"], time=1))],
                 [first, dict(last, proof=dict(effect, proof=dict(proof, targetMatches=False)))],
                 [first, dict(last, proof=dict(effect, proof=dict(proof, writers="present")))],
                 [first, dict(last, proof=dict(effect, retainedLateReply=True))],
                 [first, dict(last, proof=dict(effect, stateDigest="bad"))]):
        if verified_result(dict(facts, dispatch=[start, *rows]), key):
            raise SystemExit("Damaged result receipts passed")
    for wrong in (dict(facts, claims=["writer"]), dict(facts, revision=4), dict(facts, receipts=[claimed, receipt]),
                  dict(facts, receipts=[claimed, receipt, final, final]), dict(facts, receipts=[claimed, receipt, dict(final, reference="B")]),
                  dict(facts, receipts=[claimed, receipt, dict(final, requestID="different")]),
                  dict(facts, attempts=[dict(state, verifiedAt=2)]), dict(together, receipts=[claimed, dict(receipt, kind="refused")])):
        if verified_result(wrong, key):
            raise SystemExit("Unbound result passed")

    # Losing the receiver reply can leave the append visible before acceptance.
    sent = dict(claim, delivery="dispatched", initiatedAt=0)
    initiation = dict(first, request="send", decision=dict(record, time=0, kind="initiation"),
                      proof=dict(start["proof"], delivery="dispatched", stateDigest=digest(sent)))
    for writers in ("clear", "present"):
        initial = dict(proof, writers=writers, reference="first read")
        for when in (1, 2):
            observed = dict(sent, contact="transportLost", observer=initial, independentEffect=initial, independentEffectAt=when)
            lost = dict(revision=3, request="early", decision=dict(record, source=2, time=when),
                        proof=dict(acknowledged=0, delivery="dispatched", contact="transportLost", reservations=resources,
                                   proof=initial, proofAfterClosure=False, stateDigest=digest(observed)))
            received = dict(pending, initiatedAt=0, independentEffect=initial, independentEffectAt=when,
                            observer=initial, verifiedAt=2)
            complete = dict(received, observer=proof, observedAfterClosure=True)
            for split in (False, True):
                prefix = [start, initiation, lost]
                end = dict(finish, revision=4, decision=dict(record, source=3),
                           proof=dict(page if split else combined["proof"], stateDigest=digest(received if split else complete)))
                rows = [*prefix, end]
                if split:
                    rows.append(dict(last, revision=5, decision=dict(record, source=4, time=3),
                                     proof=dict(effect, stateDigest=digest(complete))))
                receipts = [dict(receipt, revision=r["revision"], requestID=r["request"]) for r in rows]
                early = dict(facts, revision=len(rows), receipts=receipts, attempts=[complete], dispatch=rows)
                if not verified_result(early, key):
                    raise SystemExit("Earlier independent proof lost")
                for wrong in (dict(early, dispatch=rows[:2] + rows[3:]), dict(early, receipts=receipts[1:]),
                              dict(early, attempts=[dict(complete, observer=initial)]),
                              dict(early, attempts=[dict(complete, verifiedAt=3)]),
                              dict(early, dispatch=[*prefix, end], revision=4, attempts=[received])):
                    if verified_result(wrong, key):
                        raise SystemExit("Uncorroborated early result passed")


def check_evidence():
    """Keep adverse inputs independent of the driver and participant code."""
    a = dict(operation="A", attempt="1")
    b = dict(operation="B", attempt="2")
    invocations = [dict(key=a, invocation="first"), dict(key=b, invocation="second")]
    first = dict(kind="execution", reference="first")
    second = dict(kind="execution", reference="second")
    rows = [("1", first), ("2", second)]
    swapped = [("1", second), ("2", first)]
    if (not executions_match([rows[1], ("2", dict(kind="outcome")), rows[0]], invocations)
            or executions_match(swapped, invocations) or executions_match(rows[:1], invocations)
            or executions_match([rows[0], rows[0]], invocations) or executions_match(rows + rows[:1], invocations)):
        raise SystemExit("An execution must match the invocation on its own attempt")

    closed = dict(key=a, tick=1)
    cleared = dict(key=a, tick=2, reference="observed")
    release = dict(revision=3, decision=dict(key=a), proof=dict(
        proof=dict(key=a, reference="observed", writers="clear", targetMatches=True), proofAfterClosure=True, reservations=[]))
    claim = dict(revision=4, decision=dict(key=b, kind="claim"))
    send = dict(key=b, tick=5)
    mismatch = dict(release["proof"]["proof"], targetMatches=False)
    if (not writer_order(closed, cleared, release, claim, send)
            or writer_order(closed, cleared, dict(release, proof=dict(release["proof"], proof=mismatch)), claim, send)
            or writer_order(closed, cleared, release, dict(claim, revision=2), send)
            or writer_order(closed, cleared, release, claim, dict(send, tick=2))
            or writer_order(closed, cleared, dict(release, proof=dict(release["proof"], proofAfterClosure=False)),
                            claim, send)):
        raise SystemExit("Writer ordering is inconclusive")

    receipt = dict(kind="committed", requestID="refresh", revision=4)
    monitor = dict(operation="B", attempt="2", origin="monitor", source=4)
    notified = dict(monitor, attempt="3", origin="notification", request="refresh", commit=4)
    if competing_proposals([monitor, notified], "B", receipt) != {"2", "3"}:
        raise SystemExit("Missing competing proposals")
    for wrong in (dict(monitor, attempt="3"), dict(notified, request="another"), dict(notified, source=3),
                  dict(notified, commit=3), dict(notified, operation="A"), dict(notified, attempt="2")):
        if competing_proposals([monitor, wrong], "B", receipt):
            raise SystemExit("A second monitor or unrelated proposal passed as the notification")
    if competing_proposals([dict(monitor, source=3), notified], "B", receipt):
        raise SystemExit("A stale monitor passed as a competing proposal")

    binding = dict(a, history="H", digest="d" * 64)
    report = dict(key=binding, major=1, disposition="accepted", active=True, stopped=False, launchClosed=False,
                  highWater=1, stream="open", observationGap=False,
                  events=[dict(sequence=1, id="e", kind="acceptance", reference="accepted")])
    digest = hashlib.sha256(json.dumps(report, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    held = dict(tick=1, pid=41, key=binding, digest=digest)
    sent, forwarded = dict(held, tick=4), dict(held, tick=5)
    decision = dict(key=binding, source=5, time=3, kind="observation")
    page = dict(report=report, retainedLateReply=True, delivery="accepted", contact="connected",
                acknowledged=2, reportedThrough=0, stateDigest="e" * 64, reservations=[])
    handled = dict(revision=6, request="late", decision=decision, proof=page)
    stale = dict(revision=7, decision=dict(key=binding), proof=dict(retainedLateReply=True, proof={}))
    receipt = dict(kind="committed", requestID="late", reference="A", revision=6)
    request = dict(phase="report", tick=0, pid=41, key=binding, ack=0, maximum=1, count=1, active=True, stopped=False)
    stop = dict(id="s", sequence=2, kind="stop", reference="controlled")
    events = report["events"] + [stop]
    control = dict(revision=3, request="stop", decision=dict(decision, source=2),
                   proof=dict(page, report=dict(report, highWater=2, events=events, stopped=True), retainedLateReply=False))
    control_receipt = dict(receipt, requestID="stop", revision=3)

    def history(row, delivery=control, stored=events):
        return dict(dispatch=[delivery, row], receipts=[control_receipt, receipt], workerRows=[("1", e) for e in stored])

    def delivered(row, traces=None, facts=None, relay=forwarded, revision=3):
        return late_delivery(held, sent, relay, row, revision, 2, [request] if traces is None else traces,
                             history(row) if facts is None else facts)

    if (late_reports([handled, stale], [receipt], held) != [handled] or late_reports([stale], [receipt], held)
            or late_reports([handled], [receipt], dict(held, digest="other"))
            or late_reports([handled], [dict(receipt, requestID="different")], held)
            or late_reports([handled], [receipt, receipt], held)
            or late_reports([handled, dict(handled, request="substitute")], [receipt], held)
            or not delivered(handled)
            or delivered(handled, relay=dict(forwarded, digest="other"))
            or delivered(dict(handled, proof=dict(report=report)))
            or delivered(handled, revision=6)):
        raise SystemExit("Late reply handling is inconclusive")
    for wrong in (dict(handled, proof=dict(page, contact="incompatible")), dict(handled, proof=dict(page, contact="cancelled")),
                  dict(handled, proof={k: v for k, v in page.items() if k != "contact"}),
                  dict(handled, decision=dict(decision, kind="claim")), dict(handled, decision=dict(decision, kind="initiation")),
                  dict(handled, decision={k: v for k, v in decision.items() if k != "kind"}),
                  dict(handled, decision=dict(decision, source=4)), dict(handled, decision=dict(decision, key=b))):
        if delivered(wrong):
            raise SystemExit("Late delivery used a different observation")

    # The held page contains event 1. The correlated request had acknowledged none.
    same = dict(control, proof=dict(control["proof"], acknowledged=1, report=dict(report, stopped=True)))
    for prefix, ack, expected in ((0, 2, True), (0, 1, True), (-1, 2, False), (False, 2, False),
                                  (1, 2, False), (2, 2, False), (3, 2, False), (999, 999, False),
                                  (0.5, 2, False), (0, True, False)):
        test = dict(handled, proof=dict(page, reportedThrough=prefix, acknowledged=ack))
        facts = history(test, same, events[:1]) if ack == 1 else history(test)
        if delivered(test, facts=facts) != expected:
            raise SystemExit(f"Uncorroborated late reply prefix {prefix!r}, acknowledgment {ack!r}")

    for traces in ([], [request, request], [dict(request, ack=1)], [dict(request, ack=False)],
                   [dict(request, count=2)], [dict(request, maximum=2)], [dict(request, tick=2)],
                   [dict(request, pid=42)], [dict(request, key=b)]):
        if delivered(handled, traces):
            raise SystemExit("No unique receiver request for the held window")
    for stored in (events[:1], [dict(events[0], id="other"), stop], [events[0], dict(stop, id="e")],
                   [events[0], dict(stop, sequence=1)], [events[0], dict(stop, reference="other")]):
        if delivered(handled, facts=history(handled, stored=stored)):
            raise SystemExit("Acknowledgment accepted without the original event rows")
    for bad in (dict(control, revision=7), dict(control, request="unknown"),
                dict(control, proof=dict(control["proof"], report=report)),
                dict(control, proof=dict(control["proof"], acknowledged=1)),
                dict(control, proof=dict(control["proof"], report=dict(report, stopped=True)))):
        if delivered(handled, facts=history(handled, delivery=bad)):
            raise SystemExit("A later or unsupported page provided the acknowledgment")

    # Event 1 was committed before the withheld request. The held window
    # can be empty, return a suffix, or stop exactly at the 64-event cap.
    for high in (1, 4, 66):
        stream = [events[0]] + [dict(sequence=n, id=str(n), kind="progress", reference="work")
                                for n in range(2, high + 1)]
        previous = dict(control, revision=2, request="earlier", decision=dict(decision, source=1),
                        proof=dict(control["proof"], report=dict(report, active=False), acknowledged=1))
        window = stream[1:65]
        for batch in (window, window[:-1], stream, window + [stop], stream[1:]):
            late = dict(report, highWater=high, events=batch)
            digest = hashlib.sha256(json.dumps(late, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
            trace = dict(request, ack=1, maximum=high, count=len(batch))
            ack = min(high, 65)
            reply = dict(handled, proof=dict(page, acknowledged=ack, reportedThrough=1, report=late))
            current = dict(control, proof=dict(control["proof"], acknowledged=ack, reportedThrough=1,
                                                report=dict(report, stopped=True, highWater=high, events=window)))
            facts = history(reply, current, stream[:ack])
            facts["dispatch"].insert(0, previous)
            facts["receipts"].insert(0, dict(receipt, requestID="earlier", revision=2))
            if late_delivery(dict(held, digest=digest), dict(sent, digest=digest), dict(forwarded, digest=digest),
                             reply, 3, 2, [trace], facts) != (batch == window):
                raise SystemExit("Incorrect late event window")
            if batch == window:
                facts["dispatch"].pop(0)
                if late_delivery(dict(held, digest=digest), dict(sent, digest=digest), dict(forwarded, digest=digest),
                                 reply, 3, 2, [trace], facts):
                    raise SystemExit("Receiver prefix has no earlier committed page")

            if batch == window and high == 66:
                # The receiver sampled the held window before the control. Both
                # windows can look complete even when the watermark moved back.
                def ordered(first, stopped, following=None, *, recorded=binding, reference="A", duplicate=False,
                            rows=(), contact="connected"):
                    prior = dict(previous, proof=dict(previous["proof"], report=first))
                    delivery = dict(current, proof=dict(current["proof"], report=stopped))
                    saved = history(reply, delivery, stream[:ack])
                    saved["dispatch"].insert(0, prior)
                    saved["receipts"].insert(0, dict(receipt, requestID="earlier", revision=2))
                    if following:
                        saved["dispatch"].insert(2, dict(delivery, revision=4, request="next",
                                                          decision=dict(decision, source=3, key=recorded),
                                                          proof=dict(delivery["proof"], report=following, contact=contact)))
                        saved["workerRows"].extend((recorded["attempt"], event) for event in rows)
                        saved["receipts"].insert(2, dict(receipt, requestID="next", revision=4, reference=reference))
                        if duplicate:
                            saved["receipts"].append(saved["receipts"][2])
                    return late_delivery(dict(held, digest=digest), dict(sent, digest=digest),
                                         dict(forwarded, digest=digest), reply, 3, 2, [trace], saved)

                first, stopped = previous["proof"]["report"], current["proof"]["report"]
                ended = dict(stopped, active=False, result="succeeded", launchClosed=True, stream="ended")
                if (not ordered(first, stopped) or not ordered(first, dict(stopped, highWater=67))
                        or not ordered(first, ended, ended) or ordered(first, dict(stopped, highWater=65))
                        or ordered(dict(first, stream="ended"), stopped)
                        or ordered(first, stopped, dict(stopped, highWater=65))
                        or ordered(first, ended, stopped) or ordered(first, ended, dict(ended, highWater=67))):
                    raise SystemExit("Inconsistent watermark or stream around the withheld reply")
                interrupted = dict(ended, result="interrupted", interruption="owner")
                # The fourth revision belongs to this attempt even if one key
                # changed. A different attempt can share the operation.
                for field in ("digest", "history", "operation", "attempt"):
                    changed = dict(binding, **{field: "other"})
                    for page_after in (ended, interrupted):
                        altered = dict(page_after, key=changed)
                        if (ordered(first, ended, page_after, recorded=changed)
                                or ordered(first, ended, altered)
                                or ordered(first, ended, altered, recorded=changed)):
                            raise SystemExit(f"Revision four passed with a changed {field}")
                if ordered(first, ended, ended, reference="B") or ordered(first, ended, ended, duplicate=True):
                    raise SystemExit("Conflicting receipt attribution")
                for operation in ("A", "B"):
                    borrowed = dict(binding, operation=operation, attempt="2")
                    if ordered(first, ended, dict(interrupted, key=borrowed), recorded=borrowed, reference=operation):
                        raise SystemExit("Another attempt reused the held order digest")
                    unrelated = dict(binding, operation=operation, attempt="2", digest="f" * 64)

                    def separate(events, stored, contact="connected"):
                        return ordered(first, ended, dict(interrupted, key=unrelated, events=events),
                                       recorded=unrelated, reference=operation, rows=stored, contact=contact)

                    independent = [dict(e, id="other-" + e["id"]) for e in stream[:ack]]
                    if not separate(independent[1:], independent):
                        raise SystemExit("Another attempt changed the held reply")
                    if (separate(window, []) or separate(window, independent)
                            or separate([stream[0]], independent)
                            or separate([dict(independent[1], reference="changed")], independent)
                            or separate([dict(independent[1], sequence=3)], independent)):
                        raise SystemExit("Connected page borrowed or changed another attempt's events")
                    if not separate(window, [], contact="incompatible"):
                        raise SystemExit("A rejected page was treated as accepted evidence")
                for outcome, other in ((ended, interrupted), (interrupted, ended)):
                    terminal = dict(outcome, stream="open")
                    if (not ordered(first, outcome, outcome) or not ordered(first, terminal, outcome)
                            or not ordered(first, stopped, outcome) or ordered(first, outcome, other)
                            or ordered(first, terminal, dict(other, stream="open"))
                            or ordered(first, terminal, stopped) or ordered(first, terminal, dict(stopped, active=False))
                            or ordered(dict(first, active=False, launchClosed=True, result="succeeded"), outcome)):
                        raise SystemExit("Inconsistent terminal history around the withheld reply")

    kept = dict(id="K", kind="execution", reference="sample")
    missed = dict(id="M", kind="evidence", reference="sample")
    material = dict(key=a, samples=[kept, missed])
    loss = dict(key=a, before=1, missing=missed, retained=[kept])
    witness = dict(key=a, row=["A", "1"], missing="M")
    events = [dict(sequence=1, id="A", kind="acceptance"), dict(kept, sequence=2),
              dict(sequence=3, id="O", kind="outcome", reference="succeeded")]
    if (not missing_observation(material, loss, witness, events)
            or missing_observation(material, loss, dict(witness, key=b), events)
            or missing_observation(material, loss, witness, events[:2])
            or missing_observation(material, loss, witness, events[:2] + [dict(events[2], id="M")])
            or missing_observation(material, loss, witness, events[:2] + [dict(events[2], kind="progress")])
            or missing_observation(material, loss, witness, events + [dict(missed, sequence=4)])):
        raise SystemExit("Observation loss is inconclusive")


def main():
    check_evidence()
    check_result()
    check_locks()
    files = {path.name: verify_names(path) for path in sorted(HERE.glob("*.py"))}
    driver, _ = files["driver.py"]
    participant, names = files["participant.py"]
    for node in ast.walk(driver):
        if isinstance(node, ast.ImportFrom) and node.module == "participant":
            for alias in node.names:
                if alias.name not in names:
                    raise SystemExit(f"Unknown participant name {alias.name}")
    crash = {"before-commit": 1, "after-commit": 2, "after-claim": 3, "after-acceptance": 4, "after-receipt": 5}
    expected = set(crash) | {"baseline", "lost-ambiguous", "lost-visible", "duplicate-invocation",
                             "duplicate-turn", "sequence-gap", "observation-gap"}
    expected.update(f"{order}-{load}" for order in ("before", "middle", "after") for load in ("idle", "loaded"))
    expected.update("writers-" + reason for reason in (
        "normal", "interrupted", "partial", "reconstructed", "unexplained", "stop"))
    cases = literal(participant, "CASES")
    if len(cases) != len(expected) or set(cases) != expected or literal(driver, "CRASH") != crash:
        raise SystemExit("Missing, duplicate or changed case")
    definitions = json.loads((HERE.parent / "docs/execution.schema.json").read_text())["$defs"]
    for message in ("capabilities", "request", "report", "proof"):
        body = definitions[message]
        if body["properties"]["major"] != {"const": 1} or body["additionalProperties"] is not False:
            raise SystemExit("Unsupported wire envelope " + message)
    print(f"Checked {len(files)} Python sources, {len(cases)} case names and 6 evidence controls. No cases executed.")


if __name__ == "__main__":
    main()
