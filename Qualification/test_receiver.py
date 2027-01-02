"""Exercise saved receiver decisions without a socket, worker or trial driver."""

import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from uuid import uuid4

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from evidence import missing_observation
from participant import Receiver, key, read, trace, write


class ReceiverTests(unittest.TestCase):
    def scratch(self):
        build = HERE.parent / ".build"
        self.assertEqual(build.resolve(), build)
        build.mkdir(mode=0o700, exist_ok=True)
        scratch = Path(os.environ.get("TMPDIR", build)).resolve()
        root = Path(tempfile.mkdtemp(prefix="receiver-", dir=scratch if build in scratch.parents else build))
        (root / "trace").mkdir()
        return root

    def accepted(self, root, fixture, case, order):
        binding = key(order)
        attempt = order["attempt"]
        receiver = Receiver(root, fixture, case)
        self.addCleanup(receiver.db.close)
        write(root / ("order-" + attempt), order)
        with receiver.lock, receiver.db:
            receiver.decide(binding, "accepted")
        self.assertFalse(receiver.work)
        return receiver

    def seed(self, case, number=7, executing=True):
        root = self.scratch()
        order = {field: str(uuid4()).upper() for field in ("history", "operation", "attempt")}
        order["target"] = {"number": number}
        receiver = self.accepted(root, {"history": order["history"]}, case, order)
        if executing:
            trace(root, "invocation", key=key(order), invocation=str(uuid4()).upper())
        return receiver, order, dict(major=1, key=key(order), action="inspect", acknowledged=0)

    def test_activity_requires_the_bound_invocation(self):
        for case in ("baseline", "after-loaded", "writers-normal", "after-idle", "observation-gap"):
            with self.subTest(case=case):
                receiver, order, request = self.seed(case, executing=False)
                binding = request["key"]
                invocation = str(uuid4()).upper()
                trace(receiver.root, "submission", key=binding, turn="first")
                trace(receiver.root, "launch", key=binding, invocation=invocation)
                trace(receiver.root, "invocation", key=dict(binding, digest="0" * 64), invocation=invocation)
                initial = receiver.process(request)
                self.assertFalse(initial["active"] or initial["launchClosed"])
                self.assertEqual([e["kind"] for e in initial["events"]], ["acceptance"])
                self.assertFalse(receiver.process(dict(request, acknowledged=1))["active"])
                trace(receiver.root, "invocation", key=binding, invocation=invocation)
                running = receiver.process(request)
                self.assertTrue(running["active"])
                if case == "observation-gap":
                    self.assertEqual(running["events"], initial["events"])
                else:
                    self.assertEqual([e["kind"] for e in running["events"]], ["acceptance", "execution"])
                    self.assertEqual(running["events"][-1]["reference"], invocation)
                    self.assertEqual(receiver.process(request), running)
                    receiver.complete(order)
                    self.assertFalse(receiver.process(request)["active"])
                self.assertFalse(receiver.work)

    def test_changed_start_cannot_replace_an_accepted_order(self):
        def uid():
            return str(uuid4()).upper()

        root = self.scratch()
        revision = dict(commit="a" * 64, tree="b" * 64)
        checkout = dict(host="controlled.local", root=str(root), gitDirectory=str(root / ".git"),
                        commonDirectory=str(root / ".git"), branch="topic", origin="https://github.com/example/review",
                        **revision)
        write(root / "candidate.json", checkout)
        project = dict(id="review", checkout=checkout, repository=dict(id=10))
        fixture = dict(history=uid(), run=uid(), resources=[uid()], projects=[project])
        base = dict(repository=10, name="example/review", branch="main", **revision)
        target = dict(checkout=checkout, head=dict(base, branch="topic"), base=base, repository=10,
                      number=7, pullID="PR7", state=dict(open={}))
        agreement = dict(responsible=dict(orchestrator="local", roleReference="review"), evidence=["review"],
                         objective="Review the saved order", exclusions=["No worker"], criteria=["Same binding"],
                         decisions=["Use the fixture"], unresolvedDecisions=[])
        write(root / "agreement.json", agreement)
        scratch = dict(run=fixture["run"], resource=fixture["resources"][0], maximumBytes=256)
        scope = dict(scratch=scratch, task=uid(), revision=1, head=revision["commit"], responsibility="controlledAppend",
                     recipient=agreement["responsible"], evidence=agreement["evidence"])
        grant = dict(scope=scope, target=target, validUntil=4102444800, agreementRevision=1)
        write(root / ("permission-" + scope["task"] + "-256"), grant)
        attempt = uid()
        order = dict(history=fixture["history"], operation=uid(), attempt=attempt, assignment=uid(), permission=uid(),
                     project="review", host="controlled.local", routing={}, agreement=agreement,
                     taskRevision=1, selectionRevision=1, settingsRevision=1, authorityRevision=1, **grant)
        receiver = self.accepted(root, fixture, "baseline", order)
        request = dict(major=1, key=key(order), action="inspect", acknowledged=0)
        # Both requests satisfy the grant. Only one matches the accepted digest.
        changed = dict(order, settingsRevision=2)
        original = dict(request, action="start", order=order)
        before = receiver.record(attempt)
        with patch("threading.Thread.start", side_effect=AssertionError):
            self.assertEqual(receiver.process(original), {"disposition": "accepted"})
            self.assertEqual(receiver.process(dict(original, order=changed, key=key(changed))), {"refused": True})
            with self.assertRaisesRegex(ValueError, "order digest mismatch"):
                receiver.process(dict(original, order=changed))
            self.assertEqual(receiver.process(original), {"disposition": "accepted"})
        self.assertEqual(receiver.record(attempt), before)
        self.assertEqual(read(receiver.root / ("order-" + attempt)), order)
        self.assertEqual([e["kind"] for e in receiver.process(request)["events"]], ["acceptance"])
        self.assertFalse(receiver.work)

    def test_terminal_outcome_survives_stop(self):
        for case, cause in (("writers-interrupted", "worker"), ("writers-unexplained", "unexplained"),
                            ("writers-normal", None), ("writers-stop", "owner"), ("writers-reconstructed", None)):
            with self.subTest(case=case):
                receiver, order, request = self.seed(case)
                binding = request["key"]
                self.assertTrue(receiver.process(request)["active"])
                request["acknowledged"] = 1
                if case == "writers-stop":
                    self.assertTrue(receiver.process(dict(request, action="stop"))["stopped"])
                trace(receiver.root, "writer-held", key=binding)
                first = receiver.process(request)
                if case == "writers-reconstructed":
                    self.assertEqual(first["interruption"], "reconstructed")
                    self.assertTrue(receiver.process(request)["active"])
                    self.assertIsNone(receiver.record(binding["attempt"])[3])
                    receiver.complete(order)
                    self.assertEqual(receiver.process(request)["result"], "succeeded")
                    continue
                expected = "interrupted" if cause else "succeeded"
                self.assertEqual((first["result"], first.get("interruption")), (expected, cause))
                stopped = receiver.process(dict(request, action="stop"))
                inspected = receiver.process(request)
                receiver.complete(order)
                after_exit = receiver.process(request)
                self.assertEqual(first["events"], after_exit["events"])
                for report in (stopped, inspected, after_exit):
                    self.assertTrue(report["stopped"] and report["launchClosed"])
                    self.assertEqual((report["result"], report.get("interruption")), (expected, cause))
                self.assertFalse(receiver.work)

    def test_fast_completion_and_replay(self):
        receiver, order, request = self.seed("baseline")
        attempt = request["key"]["attempt"]
        receiver.complete(order)
        first = receiver.process(request)
        self.assertEqual([e["kind"] for e in first["events"]], ["acceptance", "execution", "outcome"])
        self.assertEqual(first["highWater"], 3)
        self.assertEqual(receiver.process(dict(request, acknowledged=3))["events"], [])
        self.assertEqual(receiver.process(request), first)
        self.assertEqual(receiver.record(attempt)[6], 3)
        self.assertEqual(receiver.process(dict(request, action="stop"))["events"], first["events"])

    def test_control_pagination_and_replay(self):
        receiver, order, request = self.seed("after-loaded", number=8)
        for _ in range(3):
            receiver.process(request)
        stopped = receiver.process(dict(request, action="stop"))
        attempt = request["key"]["attempt"]
        receiver.complete(order)
        first = receiver.process(request)
        self.assertEqual(len(first["events"]), 64)
        tail = receiver.process(dict(request, acknowledged=64))
        events = first["events"] + tail["events"]
        self.assertEqual([e["sequence"] for e in events], list(range(1, first["highWater"] + 1)))
        self.assertEqual(len({e["id"] for e in events}), len(events))
        self.assertEqual([e["kind"] for e in events if e["kind"] != "progress"],
                         ["acceptance", "execution", "stop", "outcome"])
        self.assertEqual(first["events"], stopped["events"])
        self.assertEqual(first["interruption"], "owner")
        self.assertEqual(tail["events"][-1]["reference"], "owner")
        self.assertEqual(receiver.process(request), first)
        self.assertEqual(receiver.record(attempt)[6], 64)

    def test_loaded_stream_reserves_every_transition(self):
        for delayed, inspect_again, stop_first in ((False, True, False), (True, False, False),
                                                  (True, True, False), (True, False, True)):
            with self.subTest(delayed=delayed, inspect_again=inspect_again, stop_first=stop_first):
                receiver, order, request = self.seed("after-loaded", number=8, executing=not delayed)
                attempt = order["attempt"]
                water = [receiver.process(request)["highWater"] for _ in range(130)]
                stop = dict(request, action="stop")
                if stop_first:
                    water.append(receiver.process(stop)["highWater"])
                if delayed:
                    trace(receiver.root, "invocation", key=request["key"], invocation=str(uuid4()).upper())
                    with receiver.lock, receiver.db:
                        receiver.observe_invocations(request["key"])
                    water.append(receiver.record(attempt)[5])
                if inspect_again:
                    water.append(receiver.process(request)["highWater"])
                water.append(receiver.process(stop)["highWater"])
                receiver.complete(order)
                final = receiver.process(request)
                water.append(final["highWater"])
                self.assertEqual(water, sorted(water))
                self.assertEqual(water[129], 1 if delayed else 4094)
                self.assertLessEqual(water[-1], 4096)
                events = list(final["events"])
                while len(events) < water[-1]:
                    page = receiver.process(dict(request, acknowledged=len(events)))
                    self.assertTrue(page["events"])
                    events.extend(page["events"])
                middle = ["stop", "execution"] if stop_first else ["execution", "stop"]
                self.assertEqual([e["kind"] for e in events if e["kind"] != "progress"],
                                 ["acceptance", *middle, "outcome"])
                self.assertEqual([e["sequence"] for e in events], list(range(1, water[-1] + 1)))
                self.assertEqual(len({e["id"] for e in events}), water[-1])
                self.assertEqual(receiver.process(stop), final)
                self.assertFalse(receiver.work)

    def test_numbered_gap_keeps_the_stop(self):
        receiver, order, request = self.seed("sequence-gap")
        attempt = request["key"]["attempt"]
        receiver.complete(order)
        events = receiver.process(request)["events"]
        self.assertEqual([e["sequence"] for e in events], [*range(1, 14), 15])
        self.assertEqual(events[-1]["kind"], "stop")
        self.assertIn("outcome", [e["kind"] for e in events])
        self.assertEqual(receiver.process(dict(request, acknowledged=13))["events"], events[-1:])
        with self.assertRaises(ValueError):
            receiver.process(dict(request, acknowledged=15))
        self.assertEqual(receiver.record(attempt)[6], 13)

    def test_omission_precedes_numbering(self):
        receiver, order, request = self.seed("observation-gap")
        invocation = read(next((receiver.root / "trace").glob("*-invocation-*.json")))["invocation"]
        samples = [dict(id=str(uuid4()).upper(), kind=kind, reference=invocation) for kind in ("execution", "evidence")]
        material = dict(key=request["key"], samples=samples)
        write(receiver.root / "material", material)
        receiver.complete(order)
        report = receiver.process(request)
        self.assertTrue(report["observationGap"])
        self.assertEqual(report["highWater"], 3)
        loss = read(receiver.root / "omission")
        witness = dict(key=request["key"], row=[order["operation"], order["attempt"]], missing=samples[1]["id"])
        self.assertTrue(missing_observation(material, loss, witness, report["events"]))
        self.assertEqual(receiver.process(request), report)
        self.assertEqual(receiver.process(dict(request, acknowledged=3))["events"], [])

    def test_exit_before_stop_preserves_cause(self):
        for case, reason in (("writers-interrupted", "worker"), ("writers-unexplained", "unexplained")):
            with self.subTest(case=case):
                receiver, order, request = self.seed(case)
                receiver.complete(order)
                result = receiver.process(dict(request, action="stop"))
                self.assertTrue(result["stopped"])
                self.assertEqual(result["interruption"], reason)
                self.assertEqual(result["events"][-1]["reference"], reason)
                self.assertEqual(receiver.process(request), result)


if __name__ == "__main__":
    required = ["ReceiverTests." + name for name in unittest.defaultTestLoader.getTestCaseNames(ReceiverTests)]
    if not required or (sys.argv[1:] and sorted(sys.argv[1:]) != required):
        raise SystemExit("Run each saved receiver check exactly once")
    result = unittest.main(exit=False).result
    if not result.wasSuccessful() or result.skipped or result.testsRun != len(required):
        raise SystemExit("Missing, skipped or failed receiver checks")
