"""Run one reviewed, disposable qualification case. Listing and verification are passive."""

import argparse
from collections import Counter
from contextlib import closing
from datetime import datetime, timezone
import fcntl
import hashlib
import json
import mmap
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import subprocess
import sys
import threading
import time
from uuid import UUID, uuid4

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
sys.path.insert(0, str(HERE))
from evidence import (competing_proposals, executions_match, late_delivery, late_reports, missing_observation,
                      verified_result, writer_order)
from participant import CASES, canonical, check, identity, key, read, records, trace, write

CRASH = {"before-commit": 1, "after-commit": 2, "after-claim": 3, "after-acceptance": 4, "after-receipt": 5}
AGREEMENT = dict(objective="Observe one bounded disposable append", exclusions=["No checkout changes"],
                 criteria=["Match independent observations"], evidence=["Operation and attempt"],
                 decisions=["Disposable fixture only"], unresolvedDecisions=[],
                 responsible=dict(orchestrator="controlled", roleReference="bounded"))
STAGES = ["send", "arrival", "acceptance", "submission", "launch", "invocation", "exit"]


def uid():
    return str(uuid4()).upper()


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def clock():
    return datetime.now(timezone.utc).isoformat()


def wait_for(description, predicate, timeout=12):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = predicate()
        if result:
            return result
        time.sleep(0.02)
    raise TimeoutError(description + " was not established")


def candidate(host, products):
    paths = read(host.parent / "link.json")
    for name, value in paths.items():
        path = ROOT / name
        check(path.resolve(strict=True) == path and (path.is_relative_to(ROOT / ".build")
              or path.is_relative_to(ROOT / "Sources")
              or name in ("Qualification/ServiceHost.swift", "Package.swift", "Package.resolved")), "wrong build root")
        check(digest(path) == value, "changed link input " + name)
    for required in (host, products / "dusk", products / "dusk-service"):
        check(str(required.relative_to(ROOT)) in paths, "wrong products")
    for location in ("Sources", "Tests", "Qualification", "Deployment", "docs"):
        for path in sorted((ROOT / location).rglob("*")):
            if path.is_file() and "__pycache__" not in path.parts:
                check(path.resolve() == path, "source link")
                paths[str(path.relative_to(ROOT))] = digest(path)
    for name in ("Package.swift", "README.md", ".github/workflows/swift.yml"):
        paths[name] = digest(ROOT / name)
    return paths, hashlib.sha256(canonical(paths)).hexdigest()


class Run:
    def __init__(self, case, run, host, products):
        self.case, self.run, self.host, self.products = case, run, host, products
        self.root = ROOT / ".build" / ("q" + run[:12])
        self.root.mkdir(mode=0o700)
        (self.root / "trace").mkdir()
        self.db = self.root / "db"
        self.receipts = self.root / "commands"
        self.receipts.mkdir()
        self.participants = []
        self.children = []
        self.service = None
        self.suspended = False
        self.marker = None
        self.details = {}
        self.environment = dict(PATH="/usr/bin:/bin", HOME=str(self.root), TMPDIR=str(self.root),
                                LANG="en_US.UTF-8", SWIFT_BACKTRACE="enable=no")
        check(len(os.fsencode(self.db / "ctl")) < 104, "socket path too long")

    def spawn(self, name, argv):
        directory = self.receipts / f"{len(self.children):04d}-{name}"
        directory.mkdir()
        with (directory / "out").open("xb") as out, (directory / "err").open("xb") as err:
            child = subprocess.Popen(list(map(str, argv)), env=self.environment, cwd=self.root, stdin=subprocess.DEVNULL,
                                     stdout=out, stderr=err, close_fds=True)
        self.children.append((child, directory))
        write(directory / "command.json", dict(pid=child.pid, argv=child.args, tick=time.monotonic_ns()))
        return child, directory

    def collect(self, item, timeout=8):
        child, directory = item
        status = child.wait(timeout=timeout)
        if not (directory / "exit.json").exists():
            write(directory / "exit.json", dict(pid=child.pid, status=status, tick=time.monotonic_ns()))
        return status, (directory / "out").read_bytes()

    def command(self, name, value=None, *, later=False, required=True):
        argv = [self.products / "dusk", "--json", name, self.db, self.history]
        if isinstance(value, dict):
            path = self.receipts / (uid() + ".json")
            write(path, value)
            if name == "register":
                argv.append("0")
            argv.append(path)
        elif value is not None:
            argv.append(value)
        start = time.monotonic_ns()
        pair = self.spawn(name, argv)
        if later:
            return pair
        status, body = self.collect(pair)
        if status and not required:
            return None
        check(status == 0, name + " returned " + str(status))
        reply = json.loads(body)
        check(reply["kind"] in ("committed", "inspection"), name + " refused")
        trace(self.root, "reply", name=name, request=reply.get("requestID"), revision=reply["revision"],
              latency=time.monotonic_ns() - start)
        return reply.get("payload", reply)

    def events(self, phase):
        return [event for p in sorted((self.root / "trace").glob("[0-9]*-" + phase + "-*.json"))
                if (event := read(p))["phase"] == phase]

    def initialize(self):
        init = self.spawn("initialize", [self.products / "dusk-service", "init", self.db])
        code, body = self.collect(init)
        check(code == 0, "initialization failed")
        self.history = identity(json.loads(body)["reference"])
        self.resources = [uid(), uid()]
        projects = []
        for index, project in enumerate(("review", "other")):
            folder = self.root / project
            folder.mkdir()
            repo = "example/" + project
            checkout = dict(host="controlled.local", root=str(folder), gitDirectory=str(folder / ".git"),
                            commonDirectory=str(folder / ".git"), branch="topic", origin="https://github.com/" + repo,
                            commit=hashlib.sha256((repo + " commit").encode()).hexdigest(),
                            tree=hashlib.sha256((repo + " tree").encode()).hexdigest())
            write(folder / "candidate.json", checkout)
            projects.append(dict(id=project, repository=dict(id=index + 10, name=repo, defaultBranch="main"),
                                 primaryBranch="main", account="controlled", checkout=checkout, routing={}))
            (self.root / (self.resources[index] + ".append")).touch(mode=0o600, exist_ok=False)
        self.projects = projects
        write(self.root / "agreement.json", AGREEMENT)
        single_slot = self.case.startswith("writers-") and self.case != "writers-reconstructed"
        write(self.root / "fixture.json", dict(run=self.run, history=self.history, resources=self.resources,
                                              projects=projects, slots=1 if single_slot else 2))
        for role in ("receiver", "observer"):
            child = self.spawn(role, [sys.executable, "-I", "-B", HERE / "participant.py", role, self.run, self.case])
            self.participants.append(child)
            wait_for(role, lambda: self.events(role + "-ready"))
        if self.case in CRASH or self.restriction:
            with (self.root / "marker").open("x+b") as marker:
                marker.write(bytes(4096))
                marker.flush()
                self.marker = mmap.mmap(marker.fileno(), 4096)

    @property
    def restriction(self):
        return self.case.endswith(("-loaded", "-idle"))

    def start(self, mode=None):
        check(self.service is None, "only one service child")
        path = self.db / "owner.key"
        prior = path.stat().st_ino if path.is_file() else None
        args = [self.host, "--disposable", self.root, self.run]
        if mode is not None:
            args.append(mode)
        self.service = self.spawn("service", args)
        wait_for("new listener", lambda: path.is_file() and path.stat().st_ino != prior and
                 self.command("status", required=False))

    def drain(self):
        if not self.service:
            return
        check(not self.suspended, "preserve an unverified stopped service")
        proc = self.service[0]
        check(proc.poll() is None, "unexpected service exit")
        proc.send_signal(signal.SIGTERM)
        status, _ = self.collect(self.service)
        self.service = None
        check(status == 0, "service did not drain cleanly")

    def finish(self):
        errors = []
        if self.service and not self.suspended:
            try:
                self.drain()
            except Exception as exc:
                errors.append(repr(exc))
        write(self.root / "finish", {})
        # Failed participants do not excuse skipping the other exact child waits.
        deadline = time.monotonic() + 48
        for pair in self.children:
            child, directory = pair
            if (directory / "exit.json").exists():
                continue
            if self.suspended and pair == self.service:
                errors.append("unverified stopped child " + str(child.pid))
                continue
            try:
                status, _ = self.collect(pair, timeout=max(0, deadline - time.monotonic()))
                if pair in self.participants and status:
                    errors.append("participant error " + str(child.pid))
            except Exception as exc:
                errors.append(repr(exc))
        if self.marker is not None:
            check(self.marker[2] == 0, "dispatch barrier expired")
            self.marker.close()
        check(not errors, str(errors))
        check(not self.events("error"), "participant failure")
        check(all(proc.poll() is not None for proc, _ in self.children), "unreaped child")

    def expected(self):
        return self.command("status")["expected"]

    def register(self):
        entries = [dict(id=p["id"], repository=p["repository"]["name"], checkout=p["checkout"]["root"])
                   for p in self.projects]
        self.command("register", dict(format=1, account="controlled", projects=entries))

    def admit(self, number, priority):
        project = self.projects[int(number == 9)]
        item = "https://github.com/" + project["repository"]["name"] + "/pull/" + str(number)
        chosen = self.command("select", dict(expected=self.expected(), project=project["id"],
                                             candidate=dict(item=item, requirements=[], priority=priority)))
        selection = chosen["reference"]
        status = self.command("status")
        choice = next(p["selection"] for p in status["pending"] if p["selection"]["id"] == selection)
        scope = dict(selection=selection, revision=choice["revision"], head=project["checkout"]["commit"],
                     agreement=AGREEMENT)
        grant = self.command("authorize-admission", self.grant(scope))["reference"]
        task = self.command("admit", dict(expected=self.expected(), selection=selection,
                                         revision=choice["revision"], grant=grant))["reference"]
        return self.command("task", task)["reviews"][0]["task"]

    def grant(self, scope):
        return dict(expected=self.expected(), scope=scope, validUntil=int(time.time()) + 180, useLimit=1)

    def assignment(self, task, limit=256, prior=None, later=False):
        resource = self.resources[int(task["target"]["number"] == 9)]
        scope = dict(task=task["id"], revision=task["revision"], head=task["target"]["head"]["commit"],
                     recipient=AGREEMENT["responsible"], responsibility="controlledAppend",
                     evidence=AGREEMENT["evidence"], scratch=dict(run=self.run, resource=resource, maximumBytes=limit))
        value = self.grant(scope)
        write(self.root / f"permission-{task['id']}-{limit}",
              dict(scope=scope, validUntil=value["validUntil"], target=task["target"],
                   agreementRevision=task["agreementRevision"]))
        if prior:
            value = dict(predecessor=prior, permission=value)
        return self.command("replace-assignment" if prior else "authorize-assignment", value, later=later)

    def view(self, operation):
        return self.command("operation", operation)

    def until(self, operation, predicate, description):
        def observed():
            view = self.view(operation)
            return view if predicate(view) else None
        return wait_for(description, observed)

    def verified(self, operation):
        return self.until(operation, lambda v: v["attempts"] and "verifiedAt" in v["attempts"][-1]
                          and v["attempts"][-1]["launchClosed"]
                          and v["attempts"][-1].get("observer", {}).get("writers") in ("clear", "isolated")
                          and v["attempts"][-1]["reportedThrough"] == v["attempts"][-1]["acknowledged"]
                          and not v["pendingControls"], "independent verification, writer clearance and acknowledgment")

    def snapshot(self, name):
        folder = self.root / name
        folder.mkdir()
        for suffix in ("", "-journal", "-wal", "-shm"):
            source = self.db / ("portfolio.sqlite" + suffix)
            if source.exists():
                check(source.is_file() and not source.is_symlink(), "unsafe portfolio file")
                shutil.copyfile(source, folder / source.name)
        pristine = {p.name: digest(p) for p in folder.iterdir()}
        # Read a second copy. Even SQLite journal recovery must leave the
        # first copy and the actual pre-recovery portfolio untouched.
        query = folder / "inspection"
        query.mkdir()
        for name in pristine:
            shutil.copyfile(folder / name, query / name)
        with closing(sqlite3.connect(query / "portfolio.sqlite")) as db:
            check(db.execute("PRAGMA quick_check").fetchone() == ("ok",), "preflight SQLite check")
            result = {table: [json.loads(row[0]) for row in db.execute(f"SELECT body FROM {table} ORDER BY rowid")]
                      for table in ("outbox", "attempts", "grantUses", "grants")}
            worker_rows = [(attempt, json.loads(body)) for attempt, body in
                           db.execute("SELECT attempt,body FROM workerEvents ORDER BY rowid")]
            result["workerEvents"] = [event for _, event in worker_rows]
            result["history"], result["revision"] = db.execute("SELECT history,revision FROM portfolio").fetchone()
            result["claims"] = db.execute("SELECT * FROM reservations").fetchall()
            result["receipts"] = [json.loads(row[0]) for row in db.execute("SELECT reply FROM receipts")]
            result["dispatch"] = [dict(revision=rev, request=req, decision=json.loads(decision), proof=json.loads(proof))
                                  for rev, req, decision, proof in db.execute(
                                      "SELECT revision,request,normalized,body FROM receipts JOIN evidence USING(revision)"
                                      " WHERE caller='service:dispatch' ORDER BY revision")]
        check(result["history"] == self.history, "wrong database history")
        write(folder / "state.json", dict(files=pristine, facts=result))
        # The invocation check needs the stored attempt. Keep wire events intact for the gap checks.
        return dict(result, workerRows=worker_rows)

    def marker_fields(self, point, operation=None):
        page = self.marker
        check(page[0] == point and page[1:3] == bytes(2) and page[16:32] == UUID(self.run).bytes
              and int.from_bytes(page[4:8], sys.byteorder) == self.service[0].pid, "mismatched single-use marker")
        op = str(UUID(bytes=page[32:48])).upper()
        attempt = str(UUID(bytes=page[48:64])).upper() if any(page[48:64]) else None
        check(any(page[32:48]) and (operation is None or op == operation), "wrong operation")
        check((attempt is None) == (point in (1, 2)), "missing or premature attempt")
        return dict(run=self.run, operation=op, attempt=attempt, point=point)

    def crash_once(self, point, client):
        service = self.service[0]
        marker = None
        if point == 4:
            path = self.root / "accepted-marker"
            wait_for("independent worker acceptance", path.exists)
            record = read(path)
            check(record["run"] == self.run and record["point"] == 4 and len(self.events("acceptance")) == 1
                  and self.events("acceptance")[0]["key"] == record["key"], "worker marker mismatch")
            marker = dict(run=self.run, operation=identity(record["key"]["operation"]),
                          attempt=identity(record["key"]["attempt"]), point=4)
            with closing(sqlite3.connect((self.root / "receiver.sqlite").as_uri() + "?mode=ro", uri=True)) as peer:
                saved = peer.execute("SELECT binding,disposition FROM accepted WHERE attempt=?",
                                     (marker["attempt"],)).fetchone()
                check(saved == (canonical(record["key"]), "accepted"), "missing durable independent acceptance")
            with closing(sqlite3.connect((self.db / "portfolio.sqlite").as_uri() + "?mode=ro", uri=True)) as db:
                body = db.execute("SELECT body FROM attempts WHERE id=?", (marker["attempt"],)).fetchone()
                check(body and key(json.loads(body[0])["order"]) == record["key"]
                      and "acceptedAt" not in json.loads(body[0]), "no matching unacknowledged service claim")
            check(service.poll() is None, "service exited before independent stop")
            os.kill(service.pid, signal.SIGSTOP)

        def stopped():
            pid, status = os.waitpid(service.pid, os.WNOHANG | os.WUNTRACED)
            if not pid:
                return False
            self.suspended = os.WIFSTOPPED(status)
            if not self.suspended:
                service.returncode = os.waitstatus_to_exitcode(status)
            check(pid == service.pid and self.suspended and os.WSTOPSIG(status) == signal.SIGSTOP,
                  "child did not stop on SIGSTOP")
            return status

        status = wait_for("verified service SIGSTOP", stopped)
        if marker is None:
            marker = self.marker_fields(point)
        write(self.root / "stop-proof.json", dict(pid=service.pid, waitStatus=status, marker=marker, tick=time.monotonic_ns()))
        check(self.suspended and service.returncode is None, "wrong child state")
        os.kill(service.pid, signal.SIGKILL)
        code, _ = self.collect(self.service)
        self.service = None
        self.suspended = False
        check(code == -signal.SIGKILL, "service not reaped after controlled crash")
        self.collect(client)
        before = self.snapshot("before-recovery")
        self.assert_boundary(before, marker, client)
        write(self.root / "reveal", {})
        self.start()
        if point == 1:
            check(not self.command("status")["reviews"][0]["intents"], "recovered rolled-back intent")
            return []
        self.verified(marker["operation"])
        return [marker["operation"]]

    def assert_boundary(self, facts, marker, client):
        point, operation, attempt = marker["point"], marker["operation"], marker["attempt"]
        expected = int(point > 1)
        check(len(facts["outbox"]) == expected and len(facts["attempts"]) == int(point >= 3), "wrong commit boundary")
        requests = re.findall(r"Request ([0-9A-F-]{36})", (client[1] / "err").read_text())
        check(len(requests) == 1, "missing caller request")
        receipts = [item for item in facts["receipts"] if item["requestID"] == requests[0]]
        check(len(receipts) == expected, "wrong decision count")
        if expected:
            check(receipts[0]["reference"] == operation == facts["outbox"][0]["operation"], "wrong operation")
        uses = [u for u in facts["grantUses"] if u["operation"] == operation]
        check(len(uses) == expected, "wrong assignment use")
        if point >= 3:
            claim = facts["attempts"][0]
            check(key(claim["order"])["attempt"] == attempt and claim["order"]["operation"] == operation,
                  "wrong claimed attempt")
            if point == 3:
                check(len(facts["claims"]) == 3 and claim["delivery"] == "uncertain", "claim not isolated")
            check(("acceptedAt" in claim) == (point == 5), "wrong receipt boundary")
            if point == 5:
                check(verified_result(facts, key(claim["order"])),
                      "missing durable verified result before store completion")
        else:
            check(not facts["claims"], "premature competing claim")
        for stage in ("send", "arrival", "acceptance"):
            events = self.events(stage)
            check(len(events) == int(point >= 4), "unexpected " + stage)
            if events:
                check(events[0]["key"] == key(facts["attempts"][0]["order"]), "mismatched " + stage)
        counts = self.counts()
        if point < 5:
            check(not any(counts[p] for p in ["launch", "submission", "invocation", "append"]), "premature activity")
        else:
            check(all(counts[p] == 1 for p in [*STAGES, "append"]), "missing independent completed invocation")
        self.details.update(boundary=marker, before=counts, originalRequest=requests[0])

    def counts(self):
        totals = {stage: len(self.events(stage)) for stage in STAGES}
        totals["append"] = sum(len(records(self.root / (resource + ".append"))[0]) for resource in self.resources)
        return totals

    def run_single(self):
        point = CRASH.get(self.case)
        self.start(str(point) if point and point != 4 else None)
        self.register()
        task = self.admit(7, 1)
        client = self.assignment(task, later=bool(point))
        if point:
            return self.crash_once(point, client)
        operation = client["reference"]
        if self.case == "lost-ambiguous":
            unresolved = self.until(operation, lambda v: v["attempts"] and
                                    v["attempts"][0].get("observer", {}).get("effect") == "ambiguous" and
                                    v["attempts"][0]["launchClosed"] and
                                    v["attempts"][0]["observer"]["writers"] == "clear",
                                    "genuine residual ambiguity and writer clearance")
            check(not unresolved["eligible"] and len(unresolved["attempts"]) == 1, "unpermitted repeat")
            first = unresolved["attempts"][0]["order"]["attempt"]
            permit = dict(expected=self.expected(), operation=operation, attempt=first,
                          validUntil=int(time.time()) + 45, acknowledgeDuplicate=True)
            self.command("authorize-retry", permit)
            wait_for("second append", lambda: self.counts()["append"] == 2)
            write(self.root / "reveal", {})
            view = self.verified(operation)
            check(len(view["attempts"]) == 2 and view["attempts"][1]["order"]["predecessor"] == first
                  and view["attempts"][1]["order"]["attempt"] != first
                  and view["confirmedDuplication"] and view["possibleDuplication"], "retry disclosure missing")
        else:
            view = self.verified(operation)
            if self.case == "sequence-gap":
                final = view["attempts"][0]
                check(view["stopped"] and final["acknowledged"] == 13 and final["highWater"] == 15,
                      "Stop or prefix was lost")
                wait_for("receiver prefix", lambda: any(e["ack"] == 13 for e in self.events("report")))
            if self.case == "observation-gap":
                final = view["attempts"][0]
                check(final["observationGap"] and final["acknowledged"] == final["highWater"], "wrong gap type")
        if self.case.startswith("lost-"):
            losses = self.events("withheld")
            first = self.events("appended")[0]
            check(len(losses) == 1 and first["key"] == losses[0]["key"] and first["tick"] < losses[0]["tick"]
                  and losses[0]["observedRows"] == 1, "loss was not witnessed after the first append")
        return [operation]

    def evidence_revision(self, binding, matches):
        with closing(sqlite3.connect((self.db / "portfolio.sqlite").as_uri() + "?mode=ro", uri=True)) as db:
            rows = db.execute("SELECT revision,normalized,body FROM receipts JOIN evidence USING(revision)"
                              " WHERE caller='service:dispatch' ORDER BY revision DESC")
            return next((rev for rev, decision, proof in rows if json.loads(decision)["key"] == binding
                         and matches(json.loads(proof))), None)

    def measure_control(self, name, payload):
        # A separate read-only connection samples SQLite contention. Count busy
        # samples explicitly. A quiet reader cannot establish zero writer wait.
        samples, errors = [], []
        finish, ready = threading.Event(), threading.Event()

        def sample():
            try:
                uri = (self.db / "portfolio.sqlite").as_uri() + "?mode=ro"
                with closing(sqlite3.connect(uri, uri=True, timeout=0)) as db:
                    while True:
                        first = time.monotonic_ns()
                        try:
                            revision, = db.execute("SELECT revision FROM portfolio").fetchone()
                            samples.append(dict(tick=first, elapsed=time.monotonic_ns() - first, revision=revision))
                        except sqlite3.OperationalError as error:
                            check("locked" in str(error) or "busy" in str(error), str(error))
                            samples.append(dict(tick=first, elapsed=time.monotonic_ns() - first, busy=True))
                        ready.set()
                        if finish.wait(0.005):
                            return
            except Exception as exc:
                errors.append(repr(exc))
                ready.set()

        sampler = threading.Thread(target=sample)
        sampler.start()
        try:
            check(ready.wait(2) and not errors, "database sampler unavailable")
            before = time.monotonic_ns()
            receipt = self.command(name, payload)
            committed = time.monotonic_ns()
        finally:
            finish.set()
            sampler.join(timeout=2)
            write(self.root / "database-probes.json", dict(samples=samples, errors=errors))
        check(not sampler.is_alive() and samples and not errors, "missing contention observation")
        self.details.update(busySamples=sum(s.get("busy", False) for s in samples), samples=len(samples),
                            maximumReadNS=max(s["elapsed"] for s in samples), beforeControl=before,
                            afterControl=committed, latencyNS=committed - before)
        return receipt, before

    def run_restriction(self):
        phase, traffic = self.case.split("-")
        self.start("parked")
        self.register()
        primary = self.admit(7, 10)
        other = self.admit(9, 20 if traffic == "loaded" else 1)
        if phase == "middle":
            # Same 74-byte effect. The earlier 128-byte cap is narrower
            # than the replacement's 256-byte authority over this resource.
            prior = self.assignment(primary, limit=128)["reference"]
            narrow = self.view(prior)["binding"]
            operation = self.assignment(primary, prior=prior)["reference"]
            check(self.view(prior)["supersededBy"] == operation, "missing link")
            check(self.view(operation)["binding"] != narrow, "same permission")
        else:
            operation = self.assignment(primary)["reference"]
        independent = self.assignment(other)["reference"]
        self.drain()
        point = {"before": 6, "middle": 7}.get(phase)
        self.start(f"{point},{operation}" if point else None)
        if point:
            wait_for("dispatch barrier", lambda: self.marker[0] == point)
            marker = self.marker_fields(point, operation)
            attempt = marker["attempt"]
            write(self.root / "barrier.json", marker)
        else:
            held = wait_for("withheld receipt", lambda: self.events("withheld"))
            check(held[0]["key"]["operation"] == operation, "wrong delayed receipt")
            attempt = held[0]["key"]["attempt"]
            wait_for("independent worker interval", lambda: any(e["key"] == held[0]["key"] for e in self.events("running")))
        if traffic == "loaded":
            wait_for("unrelated progress traffic", lambda: any(
                e["key"]["operation"] == independent and e["count"] >= 32 for e in self.events("report")))
        elif phase != "after":
            self.verified(independent)
        if phase == "middle":
            receipt, before = self.measure_control("revoke", {"grant": narrow})
        else:
            receipt, before = self.measure_control("stop", {"operation": operation, "attempt": attempt})
        check(receipt["kind"] == "committed", "restriction not committed")
        # Check the actual transaction independently while the selected path is held.
        with closing(sqlite3.connect((self.db / "portfolio.sqlite").as_uri() + "?mode=ro", uri=True)) as db:
            row = db.execute("SELECT request FROM receipts WHERE revision=?", (receipt["revision"],)).fetchone()
            check(row == (receipt["requestID"],), "missing durable restriction")
        trace(self.root, "restriction-confirmed", operation=operation, request=receipt["requestID"])
        if point:
            check(self.marker[2] == 0, "dispatch barrier expired")
            self.marker[1] = 1
        else:
            delivered = wait_for("committed control while the earlier reply is held", lambda: self.evidence_revision(
                held[0]["key"], lambda proof: proof.get("report", {}).get("stopped")))
            check(delivered > receipt["revision"], "control preceded its restriction")
            self.details.update(controlDelivery=delivered)
            write(self.root / "reveal", {})
        self.command("status")
        if traffic == "loaded":
            write(self.root / "release-load", {})
        view = self.until(operation, lambda v: v["attempts"][-1]["launchClosed"] and
                          v["attempts"][-1]["controlDelivered"] and
                          v["attempts"][-1].get("observer", {}).get("writers") == "clear" and
                          v["attempts"][-1]["reportedThrough"] == v["attempts"][-1]["acknowledged"],
                          "confirmed control, writer exit and closed launch")
        check(len(view["attempts"]) == 1 and view["attempts"][0]["order"]["attempt"] == attempt,
              "restriction retargeted")
        check(not view["eligible"], "restriction lost")
        controls = [e for e in self.events("control") if e["key"]["attempt"] == attempt]
        check(len(controls) == 1, "wrong control delivery")
        if phase == "middle":
            grants = {g["id"]: g for g in self.command("authority")["grants"]}
            check("revokedAt" in grants[narrow] and "revokedAt" not in grants[view["binding"]], "wrong revocation")
        else:
            check(view["stopped"], "scoped Stop disappeared")
        for stage in ("send", "launch", "invocation"):
            actions = [e for e in self.events(stage) if e["key"]["operation"] == operation]
            check(len(actions) == int(phase == "after"), "wrong affected " + stage)
            if actions:
                check(actions[0]["tick"] < before, "handoff order unproved")
        if phase == "after":
            wait_for("service handled the withheld reply", lambda: self.evidence_revision(
                held[0]["key"], lambda proof: proof.get("retainedLateReply")))
            exit_event = self.events("cooperative-exit")
            check(len(exit_event) == 1 and exit_event[0]["key"]["attempt"] == attempt
                  and exit_event[0]["tick"] >= controls[0]["tick"], "termination ordering unproved")
        self.verified(independent)
        reports = [e for e in self.events("report") if e["key"]["operation"] == independent]
        status = [e["latency"] for e in self.events("reply") if e["name"] == "status" and e["tick"] > before]
        check(reports and status, "missing queue or responsiveness samples")
        if traffic == "loaded":
            check(any(e["tick"] < before and e["count"] >= 32 for e in reports)
                  and any(e["tick"] > before for e in reports), "no independent progress across the control")
        if phase == "after":
            observed = self.events("restriction-confirmed")[0]
            check(all(e["tick"] > observed["tick"] for e in self.events("late-reply")), "reply released too early")
        self.details.update(restriction=receipt, independent=independent, targeted=operation,
                            maximumStatusNS=max(status), progressReports=len(reports),
                            maximumUnacknowledged=max(e["maximum"] - e["ack"] for e in reports))
        return [operation, independent]

    def race_discovery(self, prior, operation):
        prefix = "proposal-" + operation + "-"

        def proposals():
            found = []
            for path in sorted(self.root.glob(prefix + "*")):
                check(not path.name.endswith(".expired"), "proposal barrier expired")
                attempt, source, origin, *cause = path.name[len(prefix):].split("_")
                proposal = dict(operation=operation, attempt=identity(attempt), source=int(source), origin=origin)
                if origin == "notification":
                    request, revision = cause
                    proposal.update(request=identity(request), commit=int(revision))
                else:
                    check(not cause and origin in ("monitor", "startup"), "unknown discovery origin")
                found.append(proposal)
            return found

        # Finish the earlier writer's acknowledgment before choosing the revision
        # on which both scans must compete. Keep all proposals outside the writer.
        self.writer_clearance(prior)
        first = wait_for("first recovery proposal", proposals)
        check(all(p["origin"] in ("monitor", "startup") for p in first), "unexpected notification")
        other = next(item["task"] for item in self.command("status")["reviews"]
                     if item["task"]["target"]["number"] == 9)
        receipt = self.command("refresh", {"selection": other["selection"]})
        wait_for("notification and monitor on the same revision",
                 lambda: competing_proposals(proposals(), operation, receipt))
        check(not self.view(operation)["attempts"], "claim before both proposals were held")
        pending = proposals()
        trace(self.root, "contended", operation=operation, proposals=pending,
              request=receipt["requestID"], notification=receipt["revision"])
        write(self.root / "race-release", {})

    def writer_clearance(self, operation):
        return self.until(operation, lambda v: v["attempts"][0]["launchClosed"]
                          and v["attempts"][0].get("observer", {}).get("writers") == "clear"
                          and v["attempts"][0]["reportedThrough"] == v["attempts"][0]["acknowledged"],
                          "original writer clearance and durable prefix")

    def run_writers(self):
        self.start("parked")
        self.register()
        a, b, c = [self.assignment(self.admit(n, 10 - n))["reference"] for n in (7, 8, 9)]
        self.drain()
        self.start(None if self.case == "writers-stop" else "cancel")
        live = self.case == "writers-reconstructed"
        if self.case == "writers-stop":
            running = wait_for("active controlled writer", lambda: self.events("running"))[0]
            check(running["key"]["operation"] == a, "wrong writer")
            self.command("stop", dict(operation=a, attempt=running["key"]["attempt"]))
            held = self.until(a, lambda v: v["attempts"][0]["controlDelivered"] and v["attempts"][0]["launchClosed"],
                              "Owner Stop")
            check(held["stopped"] and not held["clarificationRequired"]
                  and held["attempts"][0]["interruption"] == "owner", "Owner Stop lost")
        else:
            def held_by_a(view):
                if not view["attempts"]:
                    return False
                first = view["attempts"][0]
                if first.get("observer", {}).get("writers") != "present":
                    return False
                if live:
                    return first["active"] and first.get("sawReconstructedInterruption") and not first["launchClosed"]
                return first["launchClosed"]

            held = self.until(a, held_by_a, "writer retained with the correct owning turn")
            check(not held["stopped"] and not self.view(b)["attempts"], "conflict started or false Owner Stop")
            first = held["attempts"][0]
            binding = key(first["order"])
            if live:
                check(read(self.root / "secondary") == binding and "terminal" not in first,
                      "secondary history settled a live turn")
                write(self.root / "continue-writer", binding)
                wait_for("owning writer continued", (self.root / "continued").exists)
            else:
                expected = "succeeded" if self.case in ("writers-normal", "writers-partial") else "interrupted"
                check(first["terminal"] == expected, "wrong turn end")
                if expected == "interrupted":
                    reason = "unexplained" if self.case == "writers-unexplained" else "worker"
                    check(first["interruption"] == reason, "interruption provenance lost")
            check(held["clarificationRequired"] == (self.case == "writers-unexplained"), "wrong clarification")
            write(self.root / ("cancel-" + binding["attempt"]), binding)
            cancel_revision = wait_for("service cancelled observation", lambda: self.evidence_revision(
                binding, lambda evidence: evidence.get("contact") == "cancelled"))
            check(records(self.root / (self.resources[0] + ".append"))[1] == "present", "writer ended on cancellation")
            trace(self.root, "observation-cancelled", key=binding, revision=cancel_revision)
            self.verified(c)
            if live:
                secondary, = self.events("secondary")
                continued, = [e for e in self.events("appended") if e["key"] == binding]
                other, = [e for e in self.events("appended") if e["key"]["operation"] == c]
                check(secondary["tick"] < continued["tick"] < other["tick"], "no concurrent independent progress")
                wait_for("live report after history", lambda: any(e["key"] == binding and e["active"]
                         and e["tick"] > secondary["tick"] for e in self.events("report")))
                current = self.view(a)
                check(current["attempts"][0]["active"] and not current["clarificationRequired"]
                      and not current["stopped"] and not current["eligible"], "false closure or replay")
            self.drain()
            check(records(self.root / (self.resources[0] + ".append"))[1] == "present", "writer disappeared")
            self.start("race," + b)
            check(not self.view(b)["attempts"], "conflict lost across restart")
            trace(self.root, "clearance-request", operation=b)
            write(self.root / "release-writer", {})
            self.race_discovery(a, b)
        self.verified(b)
        self.verified(c)
        original = self.writer_clearance(a)
        check(len(original["attempts"]) == 1, "unexpected replay")
        prior = original["attempts"][0]
        if live:
            check(prior["terminal"] == "succeeded" and "verifiedAt" in prior and prior["sawReconstructedInterruption"]
                  and not original["stopped"] and not original["clarificationRequired"], "original outcome lost")
        if self.case == "writers-partial":
            check(prior["terminal"] == "succeeded" and prior["observer"]["effect"] == "partial"
                  and "verifiedAt" not in prior, "partial command failed to correct the result")
        self.details.update(writer=a, conflict=b, independent=c)
        return [a, b, c]

    def verify_writer(self, final):
        a, b = self.details["writer"], self.details["conflict"]
        closed, = self.events("writer-closed")
        check(closed["key"]["operation"] == a, "wrong writer closed")
        sent, = [e for e in self.events("send") if e["key"]["operation"] == b]
        claim, = [d for d in final["dispatch"] if d["decision"]["kind"] == "claim"
                  and d["decision"]["key"]["operation"] == b]
        release = next(d for d in final["dispatch"] if d["decision"]["key"] == closed["key"]
                       and not d["proof"]["reservations"])
        cleared = next(e for e in self.events("writer-clear") if e["key"] == closed["key"])
        check(writer_order(closed, cleared, release, claim, sent), "claim or handoff before actual writer clearance")
        if self.case != "writers-stop":
            racing, = self.events("contended")
            receipt, = [r for r in final["receipts"] if r["requestID"] == racing["request"]
                        and r["revision"] == racing["notification"]]
            contenders = competing_proposals(racing["proposals"], b, receipt)
            check(not list(self.root.glob("proposal-*.expired")) and cleared["tick"] < racing["tick"] < sent["tick"]
                  and claim["decision"]["source"] == receipt["revision"]
                  and sent["key"]["attempt"] in contenders, "no winning contender on the notified revision")
            self.details.update(competingProposals=sorted(contenders))
        if self.case == "writers-reconstructed":
            secondary, = [d for d in final["dispatch"] if d["proof"].get("report", {}).get("interruption")
                          == "reconstructed"]
            check(secondary["decision"]["key"] == closed["key"] and
                  any(r.startswith("slot:") for r in secondary["proof"]["reservations"])
                  and len(secondary["proof"]["reservations"]) == 3, "secondary history released claims")
        self.details.update(writerRelease=release["revision"], conflictingClaim=claim["revision"])

    def verify(self, operations):
        self.drain()
        final = self.snapshot("final")
        counts = self.counts()
        check(not final["claims"], "outstanding reservation")
        for a in final["attempts"]:
            check(a["launchClosed"] and a["reportedThrough"] == a["acknowledged"], "unfinished stream or claim")
            check(a["stream"] == "ended" and (a["acknowledged"] == a["highWater"] or self.case == "sequence-gap"),
                  "unexpected stream gap")
        check(all(records(self.root / (resource + ".append"))[1] == "clear" for resource in self.resources),
              "independent writer not clear")
        expected = len(operations)
        if self.restriction and not self.case.startswith("after-"):
            expected -= 1
        if self.case == "lost-ambiguous":
            expected += 1
        turns = expected + int(self.case == "duplicate-turn")
        invokes = turns + int(self.case == "duplicate-invocation")
        appends = invokes - int(self.case in ("writers-stop", "after-idle", "after-loaded"))
        wanted = dict(zip(STAGES, [expected, expected, expected, turns, invokes, invokes, invokes]))
        wanted["append"] = appends
        check(counts == wanted, f"wrong independent counts {counts} versus {wanted}")
        accepted = [key(a["order"]) for a in final["attempts"] if a["delivery"] == "accepted"]
        kinds = Counter(e["kind"] for e in final["workerEvents"])
        check(kinds["acceptance"] == kinds["outcome"] == len(accepted) and kinds["execution"] == invokes,
              "incomplete material event history")
        for stage in ("send", "arrival", "acceptance"):
            check(Counter(map(canonical, accepted)) == Counter(canonical(e["key"]) for e in self.events(stage)),
                  "identity drift at " + stage)
        invocations = self.events("invocation")
        check(len({e["invocation"] for e in invocations}) == invokes, "duplicate invocation hidden")
        check(executions_match(final["workerRows"], invocations), "execution without a matching invocation")
        for report in self.events("report"):
            if report["active"]:
                check(any(e["key"] == report["key"] and e["tick"] < report["tick"] for e in invocations),
                      "activity before invocation")
        for event in self.events("exit"):
            failed = self.case == "writers-partial" and event["key"]["operation"] == self.details["writer"]
            check(event["status"] == (17 if failed else 0), "unexpected child exit")
        for phase in ("launch", "invocation", "exit"):
            check(Counter(e["invocation"] for e in self.events(phase)) ==
                  Counter(e["invocation"] for e in self.events("launch")), "missing child correlation")
        rows = [tuple(row) for resource in self.resources for row in records(self.root / (resource + ".append"))[0]]
        check(Counter(rows) == Counter((e["key"]["operation"], e["key"]["attempt"][:12] if e["partial"] else e["key"]["attempt"])
                                       for e in self.events("appended")), "effect trace mismatch")
        if self.case.startswith("writers-"):
            self.verify_writer(final)
        if self.case in ("after-idle", "after-loaded"):
            held, = self.events("withheld")
            sent, = self.events("late-reply")
            forwarded, = [e for e in self.events("forwarded")
                          if e["key"] == held["key"] and e["digest"] == held["digest"]]
            handled, = late_reports(final["dispatch"], final["receipts"], held)
            confirmed, = self.events("restriction-confirmed")
            check(late_delivery(held, sent, forwarded, handled, self.details["controlDelivery"], confirmed["tick"],
                                self.events("report"), final),
                  "withheld reply not returned and committed after control delivery")
            self.details.update(lateReplyRevision=handled["revision"], reportDigest=held["digest"])
        if self.case == "observation-gap":
            material, loss = read(self.root / "material"), read(self.root / "omission")
            witness = self.events("observed-omission")[0]
            events = sorted(final["workerEvents"], key=lambda e: e["sequence"])
            append, = self.events("appended")
            check(append["key"] == material["key"] == key(final["attempts"][0]["order"])
                  and append["tick"] < witness["tick"] and append["invocation"] == loss["missing"]["reference"]
                  and missing_observation(material, loss, witness, events), "no independent pre-numbering loss")
            self.details.update(missingObservation=witness["missing"])
        if self.case == "after-claim":
            first, second = final["attempts"]
            check(first["delivery"] == "excluded" and first["launchClosed"] and
                  second["order"]["predecessor"] == first["order"]["attempt"] and
                  first["order"]["operation"] == second["order"]["operation"], "unexcluded late start")
        if self.case == "sequence-gap":
            events = sorted(final["workerEvents"], key=lambda e: e["sequence"])
            check([e["sequence"] for e in events] == [*range(1, 14), 15] and events[-1]["kind"] == "stop",
                  "durable gap or Stop lost")
        if self.case in CRASH or self.case == "baseline":
            completed = [a for a in final["attempts"] if "verifiedAt" in a]
            check(len(completed) == expected, "wrong number of recovered successes")
            if completed:
                success = completed[0]
                self.details["outcome"] = {field: success[field] for field in ("delivery", "terminal", "launchClosed",
                                           "acknowledged", "reportedThrough", "highWater", "stream", "observationGap")}
                if self.case != "baseline":
                    baseline = read(ROOT / ".build/dispatch-evidence/baseline/receipt.json")["observed"]
                    check(baseline["outcome"] == self.details["outcome"] and baseline["counts"] == counts,
                          "outcome or invocation counts differ from uninterrupted run")
        if self.case in CRASH:
            check(sum(r["requestID"] == self.details["originalRequest"] for r in final["receipts"])
                  == int(self.case != "before-commit"), "assignment receipt changed on recovery")
        self.details.update(counts=counts, operations=operations, revision=final["revision"])

    def execute(self):
        self.initialize()
        if self.restriction:
            operations = self.run_restriction()
        elif self.case.startswith("writers-"):
            operations = self.run_writers()
        else:
            operations = self.run_single()
        self.verify(operations)


def prior(results, case, identity_hash):
    path = results / case / "receipt.json"
    check(path.is_file(), "missing receipt for " + case)
    receipt = read(path)
    check(receipt["candidate"] == identity_hash and receipt["case"] == case and receipt["passed"] is True,
          "failed, skipped, inconclusive or mismatched receipt")
    root = ROOT / ".build" / ("q" + identity(receipt["run"])[:12])
    for name, value in receipt["files"].items():
        path = root / name
        check(path.resolve() == path and path.is_relative_to(root) and digest(path) == value, "evidence changed")
    if case in CRASH:
        check(read(root / "stop-proof.json")["marker"]["point"] == CRASH[case], "missing crash marker")
    return receipt


def execute(case, host, products, results, inputs, identity_hash):
    check(not any(os.environ.get(name) for name in ("CI", "GITHUB_ACTIONS", "XCTestConfigurationFilePath")),
          "trials are disabled in automation")
    check(results.resolve() == results, "noncanonical evidence directory")
    results.mkdir(mode=0o700, exist_ok=True)
    with (results / "campaign.lock").open("ab") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        for entry in results.iterdir():
            if entry.is_dir():
                prior(results, entry.name, identity_hash)
        if case != "baseline":
            prior(results, "baseline", identity_hash)
        reservation = results / case
        reservation.mkdir(mode=0o700)
        run = uid()
        authorization = dict(candidate=identity_hash, case=case, run=run, when=clock(), driver=os.getpid())
        write(reservation / "claim.json", authorization)
        write(reservation / "inputs.json", inputs)
        job = Run(case, run, host, products)
        write(job.root / "armed.json", authorization)
        failure = []
        try:
            job.execute()
        except BaseException as exc:
            failure.append(repr(exc))
        finally:
            try:
                job.finish()
            except BaseException as exc:
                failure.append(repr(exc))
        if candidate(host, products)[1] != identity_hash:
            failure.append("candidate changed during the run")
        passed = not failure
        report = dict(**authorization, finished=clock(), passed=passed, failures=failure, observed=job.details,
                      children=[dict(pid=child.pid, exit=child.returncode) for child, _ in job.children])
        write(job.root / "result.json", report)
        files = {str(p.relative_to(job.root)): digest(p) for p in sorted(job.root.rglob("*"))
                 if p.is_file() and not p.is_symlink()}
        write(reservation / "receipt.json", dict(**report, files=files))
        print(json.dumps(report, indent=2))
        check(passed, "inconclusive or failed trial. Preserve the run and stop.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--host", required=True, type=Path)
    parser.add_argument("--products", required=True, type=Path)
    action = parser.add_mutually_exclusive_group(required=True)
    action.add_argument("--review", action="store_true")
    action.add_argument("--audit", action="store_true")
    action.add_argument("--case", choices=CASES)
    parser.add_argument("--candidate")
    parser.add_argument("--release")
    arguments = parser.parse_args()
    os.umask(0o077)
    check(Path.cwd() == ROOT and sys.flags.isolated and sys.dont_write_bytecode, "use python3 -I -B at the repository root")
    check(len(set(CASES)) == 24 and set(CRASH.values()) == set(range(1, 6)), "invalid case inventory")
    products, host = arguments.products.absolute(), arguments.host.absolute()
    inputs, identity_hash = candidate(host, products)
    results = ROOT / ".build/dispatch-evidence"
    if arguments.review:
        print(json.dumps(dict(candidate=identity_hash, cases=CASES, crashes=CRASH), indent=2))
    elif arguments.audit:
        receipts = [prior(results, case, identity_hash) for case in CASES]
        check(len({r["run"] for r in receipts}) == len(CASES), "reused trial")
        print("Verified", len(receipts), "distinct complete receipts for", identity_hash)
    else:
        check(arguments.candidate == identity_hash and arguments.release == "authorize-" + arguments.case,
              "case-specific release and exact reviewed candidate required")
        execute(arguments.case, host, products, results, inputs, identity_hash)


if __name__ == "__main__":
    main()
