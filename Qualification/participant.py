"""Private receiver, effect observer and bounded append child for the opt-in driver."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import select
import socket
import sqlite3
import subprocess
import sys
import threading
import time
from uuid import UUID, uuid4

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from locking import reserve_writer, writer_state

CASES = (
    "baseline", "duplicate-invocation", "duplicate-turn", "lost-visible", "lost-ambiguous",
    "before-commit", "after-commit", "after-claim", "after-acceptance", "after-receipt",
    "writers-normal", "writers-interrupted", "writers-partial", "writers-reconstructed",
    "writers-unexplained", "writers-stop", "sequence-gap", "observation-gap",
    "before-idle", "middle-idle", "after-idle", "before-loaded", "middle-loaded", "after-loaded",
)


def check(ok, message):
    if not ok:
        raise ValueError(message)


def canonical(value):
    return json.dumps(value, separators=(",", ":"), sort_keys=True, ensure_ascii=False, allow_nan=False).encode()


def unique(items):
    out = {}
    for name, value in items:
        check(name not in out, "duplicate key")
        out[name] = value
    return out


def identity(value):
    check(str(UUID(value)).upper() == value, "noncanonical ID")
    return value


def read(path):
    return json.loads(path.read_bytes(), object_pairs_hook=unique)


def write(path, value):
    check(not path.exists(), "output would overwrite evidence")
    preparing = path.with_name("." + path.name + "." + str(uuid4()))
    with preparing.open("xb") as stream:
        stream.write(canonical(value) + b"\n")
        stream.flush()
        os.fsync(stream.fileno())
    preparing.rename(path)


def trace(root, phase, **fields):
    item = dict(phase=phase, pid=os.getpid(), tick=time.monotonic_ns(), **fields)
    write(root / "trace" / f"{item['tick']}-{phase}-{uuid4()}.json", item)


def key(order):
    return dict(history=order["history"], operation=order["operation"], attempt=order["attempt"],
                digest=hashlib.sha256(canonical(order)).hexdigest())


def scoped(root, fixture, order):
    """Bind the candidate and the only legal output name before opening anything writable."""
    for name in ("attempt", "history", "operation", "assignment", "permission"):
        identity(order[name])
    required = {"history", "operation", "attempt", "assignment", "permission", "validUntil", "project", "host",
                "target", "scope", "agreement", "agreementRevision", "taskRevision", "selectionRevision",
                "settingsRevision", "authorityRevision", "routing"}
    check(required <= set(order) <= required | {"predecessor", "retryRevision"}
          and order["routing"] == {}, "unknown instructions")
    for name in ("agreementRevision", "taskRevision", "selectionRevision", "settingsRevision", "authorityRevision"):
        check(type(order[name]) is int and order[name] > 0, "invalid revision")
    if "predecessor" in order:
        identity(order["predecessor"])
    check("retryRevision" not in order or "predecessor" in order, "missing prior attempt")
    project = next(p for p in fixture["projects"] if p["id"] == order["project"])
    target = order["target"]
    assignment = order["scope"]
    scratch = assignment["scratch"]
    resource = identity(scratch["resource"])
    check(order["history"] == fixture["history"] and order["host"] == "controlled.local", "wrong history or host")
    check(target["checkout"] == project["checkout"] and target["repository"] == project["repository"]["id"],
          "different checkout")
    candidate = read(Path(project["checkout"]["root"]) / "candidate.json")
    check(candidate == project["checkout"] and target["head"]["commit"] == assignment["head"] == candidate["commit"]
          and candidate["tree"] == target["head"]["tree"] and target["base"]["commit"] == candidate["commit"]
          and target["base"]["tree"] == candidate["tree"], "target changed")
    check(target["number"] in (7, 8, 9) and target["pullID"] == f"PR{target['number']}", "different PR")
    check(assignment["responsibility"] == "controlledAppend" and scratch["run"] == fixture["run"]
          and resource == fixture["resources"][int(order["project"] == "other")]
          and scratch["maximumBytes"] in (128, 256), "unapproved scratch scope")
    permission = read(root / ("permission-" + identity(assignment["task"]) + "-" + str(scratch["maximumBytes"])))
    check(assignment == permission["scope"] and target == permission["target"]
          and order["validUntil"] <= permission["validUntil"]
          and order["agreementRevision"] == permission["agreementRevision"], "order outside the driver grant")
    check(order["agreement"] == read(root / "agreement.json")
          and assignment["recipient"] == order["agreement"]["responsible"]
          and assignment["evidence"] == order["agreement"]["evidence"], "instructions changed")
    return root / f"{resource}.append"


def records(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "r", encoding="ascii") as stream:
        info = os.fstat(fd)
        check(info.st_uid == os.getuid() and info.st_nlink == 1 and info.st_mode & 0o777 == 0o600,
              "unsafe disposable target")
        writers = writer_state(fd)
        return [s.rstrip("\n").split(" ") for s in stream], writers


def observation(root, fixture, case, order):
    path = scoped(root, fixture, order)
    closed = root / ("closed-" + order["attempt"])
    held_writer = case.startswith("writers-") and order["target"]["number"] == 7
    closed_before_read = held_writer and closed.exists()
    rows, writers = records(path)
    same = [row for row in rows if row[0] == order["operation"]]
    actual = [row for row in same if row == [order["operation"], order["attempt"]]]
    effect = "absent"
    if case == "writers-partial" and order["target"]["number"] == 7 and same:
        check(same == [[order["operation"], order["attempt"][:12]]], "wrong partial bytes")
        if writers == "clear":
            failed = any(read(p)["status"] == 17 and read(p)["key"] == key(order)
                         for p in (root / "trace").glob("[0-9]*-exit-*.json") if read(p)["phase"] == "exit")
            if failed:
                effect = "partial"
            else:
                writers = "unknown"
        else:
            effect = "unknown"
    elif actual:
        effect = "duplicate" if len(same) > 1 else "verified"
        if case == "lost-ambiguous" and not (root / "reveal").exists() and "predecessor" not in order:
            effect = "ambiguous"
    reference = "independent-disposable-read"
    if held_writer and writers == "clear":
        if closed_before_read:
            check(read(closed) == key(order), "different writer closed")
            reference = "writer-clear-" + order["attempt"]
            trace(root, "writer-clear", key=key(order), reference=reference)
        elif (root / ("order-" + order["attempt"])).exists():
            writers = "unknown"
    if case == "observation-gap" and actual and (root / "omission").exists():
        loss = read(root / "omission")
        check(loss["key"] == key(order), "unrelated observation loss")
        trace(root, "observed-omission", key=key(order), missing=loss["missing"]["id"], row=actual[0])
    return dict(major=1, key=key(order), effect=effect, writers=writers, reference=reference,
                targetMatches=True)


def invoke(root, fixture, case, attempt, invocation):
    launch = read(root / ("launch-" + identity(invocation)))
    check(launch == dict(attempt=attempt, parent=os.getppid()) and not (root / "finish").exists(), "unbound child")
    write(root / ("invoked-" + invocation), launch)
    order = read(root / ("order-" + identity(attempt)))
    path = scoped(root, fixture, order)
    check(order["attempt"] == attempt and int(time.time()) < order["validUntil"], "invalid launch")
    trace(root, "invocation", key=key(order), invocation=invocation)
    payload = (order["operation"] + " " + attempt + "\n").encode("ascii")
    check(len(payload) <= order["scope"]["scratch"]["maximumBytes"], "append exceeds grant")
    fd = os.open(path, os.O_WRONLY | os.O_NOFOLLOW | os.O_APPEND)
    try:
        info = os.fstat(fd)
        check(info.st_uid == os.getuid() and info.st_nlink == 1 and info.st_mode & 0o777 == 0o600,
              "unsafe append destination")
        reserve_writer(fd)
        deadline = time.monotonic() + 28
        primary = order["target"]["number"] == 7
        if case == "writers-reconstructed" and order["target"]["number"] != 8:
            if primary:
                trace(root, "writer-held", key=key(order))
            prerequisite = "continue-writer" if primary else "continued"
            while not (root / prerequisite).exists():
                check(time.monotonic() < deadline, "live turn challenge not established")
                time.sleep(0.01)
            if primary:
                check(read(root / prerequisite) == key(order), "history for another turn")
        hold = primary and (case in ("after-idle", "after-loaded", "writers-stop"))
        loaded = not primary and case.endswith("-loaded")
        if hold or loaded:
            trace(root, "running", key=key(order))
            while not (root / ("stop-" + attempt)).exists():
                if loaded and (root / "release-load").exists():
                    break
                check(time.monotonic() < deadline, "bounded worker wait expired")
                time.sleep(0.01)
            if (root / ("stop-" + attempt)).exists():
                trace(root, "cooperative-exit", key=key(order))
                return
        check(not (root / "finish").exists() and int(time.time()) < order["validUntil"], "expired worker")
        partial = primary and case == "writers-partial"
        if partial:
            payload = payload[:49] + b"\n"
        check(not (root / ("stop-" + attempt)).exists(), "stopped before append")
        check(os.write(fd, payload) == len(payload), "short append")
        os.fsync(fd)
        trace(root, "appended", key=key(order), invocation=invocation, size=len(payload), partial=partial)
        if case == "observation-gap":
            # Both observations exist before the receiver assigns stream numbers.
            samples = [dict(id=str(uuid4()).upper(), kind=kind, reference=invocation)
                       for kind in ("execution", "evidence")]
            write(root / "material", dict(key=key(order), samples=samples))
        if primary and case.startswith("writers-"):
            if case == "writers-reconstructed":
                write(root / "continued", key(order))
            else:
                trace(root, "writer-held", key=key(order))
            while not (root / "release-writer").exists():
                check(time.monotonic() < deadline, "writer release not observed")
                time.sleep(0.01)
        return 17 if partial else 0
    finally:
        os.close(fd)
        if case.startswith("writers-") and order["target"]["number"] == 7:
            trace(root, "writer-closed", key=key(order))
            write(root / ("closed-" + attempt), key(order))


class Receiver:
    def __init__(self, root, fixture, case):
        self.root, self.fixture, self.case = root, fixture, case
        self.lock = threading.Lock()
        self.work = []
        self.failures = []
        self.db = sqlite3.connect(root / "receiver.sqlite", check_same_thread=False)
        self.db.execute("""CREATE TABLE accepted(
            attempt TEXT PRIMARY KEY, binding BLOB NOT NULL, disposition TEXT NOT NULL,
            terminal TEXT, stopped INTEGER DEFAULT 0, maximum INTEGER DEFAULT 0, ack INTEGER DEFAULT 0)""")
        # Only material transitions need rows. Synthetic load ranges have
        # deterministic progress IDs and share the same sequence counter.
        self.db.execute("""CREATE TABLE events(
            attempt TEXT, sequence INTEGER, id TEXT UNIQUE NOT NULL, kind TEXT NOT NULL, reference TEXT NOT NULL,
            PRIMARY KEY(attempt,sequence))""")
        self.db.commit()

    def record(self, attempt):
        return self.db.execute("SELECT * FROM accepted WHERE attempt=?", (attempt,)).fetchone()

    def decide(self, binding, disposition):
        attempt = binding["attempt"]
        self.db.execute("INSERT INTO accepted(attempt,binding,disposition) VALUES (?,?,?)",
                        (attempt, canonical(binding), disposition))
        if disposition == "accepted":
            self.event(attempt, "acceptance")

    def observe_invocations(self, binding):
        """Fold the child's invocation records into the open stream under the receiver lock."""
        attempt = binding["attempt"]
        seen = {row[0] for row in self.db.execute(
            "SELECT reference FROM events WHERE attempt=? AND kind='execution'", (attempt,))}
        samples = (read(path) for path in (self.root / "trace").glob("[0-9]*-invocation-*.json"))
        for item in sorted(samples, key=lambda e: e["tick"]):
            if item["key"] != binding:
                continue
            invocation = identity(item["invocation"])
            # The omission case supplies its own event identity before numbering.
            if invocation not in seen and self.case != "observation-gap":
                self.event(attempt, "execution", invocation)
            seen.add(invocation)
        return seen

    def event(self, attempt, kind, reference="controlled", uid=None):
        """Allocate a material event inside the transition's lock and transaction."""
        row = self.record(attempt)
        sequence = row[5] + 1
        check(row[3] is None and sequence <= 4096, "event outside the open stream")
        self.db.execute("INSERT INTO events VALUES (?,?,?,?,?)",
                        (attempt, sequence, uid or str(uuid4()).upper(), kind, reference))
        self.db.execute("UPDATE accepted SET maximum=? WHERE attempt=?", (sequence, attempt))

    def finish(self, attempt, result):
        # An early turn result can precede both Stop and the writer's exit.
        # Only the first outcome determines why that turn ended.
        row = self.record(attempt)
        if row[3] is not None:
            return
        reason = result
        if result == "interrupted":
            reason = "owner" if row[4] else "unexplained" if self.case == "writers-unexplained" else "worker"
        self.event(attempt, "outcome", reason)
        if self.case == "sequence-gap":
            self.db.execute("UPDATE accepted SET maximum=14 WHERE attempt=?", (attempt,))
            self.event(attempt, "stop")
        self.db.execute("UPDATE accepted SET terminal=? WHERE attempt=?", (result, attempt))

    def page(self, attempt, ack, maximum):
        end = min(ack + 64, maximum)
        rows = self.db.execute("""SELECT sequence,id,kind,reference FROM events
                               WHERE attempt=? AND sequence>? AND sequence<=?""", (attempt, ack, end))
        saved = {seq: dict(sequence=seq, id=uid, kind=kind, reference=ref) for seq, uid, kind, ref in rows}
        events = []
        for sequence in range(ack + 1, end + 1):
            if self.case == "sequence-gap" and sequence == 14:
                continue
            if sequence in saved:
                events.append(saved[sequence])
            else:
                check(self.case.endswith("-loaded") or self.case == "sequence-gap", "missing material event")
                uid = UUID(bytes=hashlib.sha256((attempt + "/" + str(sequence)).encode()).digest()[:16])
                events.append(dict(id=str(uid).upper(), sequence=sequence, kind="progress", reference="controlled"))
        return events

    def process(self, request):
        root, case = self.root, self.case
        action, binding = request["action"], request["key"]
        attempt = identity(binding["attempt"])
        expected = {"major", "key", "action", "acknowledged"} | ({"order"} if action == "start" else set())
        check(set(request) == expected and request["major"] == 1 and binding["history"] == self.fixture["history"]
              and action in ("start", "inspect", "stop", "exclude"), "unsupported request")
        check(set(binding) == {"history", "operation", "attempt", "digest"}, "unknown binding")
        identity(binding["operation"])
        ack = request["acknowledged"]
        check(type(request["major"]) is int and type(ack) is int and ack >= 0 and (action != "start" or ack == 0)
              and len(binding["digest"]) == 64 and all(c in "0123456789abcdef" for c in binding["digest"]),
              "unsupported version, digest or acknowledgment")
        if action == "start":
            trace(root, "arrival", key=binding)
            order = request["order"]
            check(key(order) == binding, "order digest mismatch")
            scoped(root, self.fixture, order)
        with self.lock, self.db:
            saved = self.record(attempt)
            check(ack <= (saved[5] if saved else 0) and (case != "sequence-gap" or ack <= 13),
                  "invalid acknowledgment")
            if saved:
                if saved[1] != canonical(binding):
                    trace(root, "rejected-change", key=binding)
                    return {"refused": True}
            elif action != "inspect":
                if action == "start":
                    check(int(time.time()) < order["validUntil"], "expired start")
                    write(root / ("order-" + attempt), order)
                disposition = "accepted" if action == "start" else "excluded"
                self.decide(binding, disposition)
                self.db.commit()
                if action == "start":
                    trace(root, "acceptance", key=binding)
                    if case == "after-acceptance" and not (root / "accepted-marker").exists():
                        write(root / "accepted-marker", dict(run=self.fixture["run"], key=binding, point=4))
                    worker = threading.Thread(target=self.perform, args=(order,))
                    self.work.append(worker)
                    worker.start()
            row = self.record(attempt)
            if row is None:
                return dict(key=binding, major=1, disposition="unknown", active=False, stopped=False, launchClosed=False,
                            highWater=0, stream="unknown", observationGap=False, events=[])
            _, _, disposition, result, stopped, maximum, prior_ack = row
            if action == "start":
                return {"disposition": disposition}
            exclusion = disposition == "excluded"
            order = None if exclusion else read(root / ("order-" + attempt))
            primary = not exclusion and order["target"]["number"] == 7
            secondary = False
            running = not exclusion and result is None and bool(self.observe_invocations(binding))
            if running and primary and case.startswith("writers-") and any(
                read(p)["key"] == binding for p in (root / "trace").glob("[0-9]*-writer-held-*.json")
            ):
                if case == "writers-reconstructed":
                    # Secondary history cannot settle the owning turn.
                    if action == "inspect" and not stopped and ack and not (root / "secondary").exists():
                        write(root / "secondary", binding)
                        trace(root, "secondary", key=binding)
                        secondary = True
                else:
                    result = "succeeded" if case in ("writers-normal", "writers-partial") else "interrupted"
                    self.finish(attempt, result)
            if action == "stop" and not stopped:
                # Delivery after a sealed outcome changes control state only.
                if result is None and (not exclusion or saved is None):
                    self.event(attempt, "stop")
                self.db.execute("UPDATE accepted SET stopped=1 WHERE attempt=?", (attempt,))
                stopped = True
                if not (root / ("stop-" + attempt)).exists():
                    trace(root, "control", key=binding)
                    write(root / ("stop-" + attempt), binding)
            if case == "after-acceptance" and not (root / "reveal").exists():
                return None
            if not exclusion and case in ("after-receipt", "lost-visible", "lost-ambiguous") and result is None:
                # The first result for these cases must describe a finished append.
                return None
            if case in ("lost-visible", "lost-ambiguous") and primary and "predecessor" not in order:
                loss = root / ("lost-" + attempt)
                if not loss.exists():
                    rows, writers = records(scoped(root, self.fixture, order))
                    check([order["operation"], attempt] in rows and writers == "clear" and result == "succeeded",
                          "no completed append to withhold")
                    write(loss, binding)
                    trace(root, "withheld", key=binding, observedRows=len(rows))
                    return None
            loss = read(root / "omission") if result and (root / "omission").exists() else None
            maximum = self.record(attempt)[5]
            end = exclusion or result is not None
            active = running and not end
            if active and not primary and case.endswith("-loaded") and not stopped and maximum < 4094:
                # Reserve space for Stop and the outcome even under sustained load.
                maximum = min(4094, maximum + 32)
            events = self.page(attempt, ack, maximum)
            self.db.execute("UPDATE accepted SET maximum=?, ack=? WHERE attempt=?",
                            (maximum, max(prior_ack, ack), attempt))
            if secondary:
                return dict(major=1, key=binding, disposition=disposition, active=False, result="interrupted",
                            interruption="reconstructed", launchClosed=True, stopped=False, highWater=maximum,
                            stream="ended", observationGap=False, events=[])
            trace(root, "report", key=binding, ack=ack, maximum=maximum, count=len(events), stopped=bool(stopped),
                  active=active)
            response = dict(major=1, key=binding, disposition=disposition, active=active,
                            launchClosed=end, stopped=bool(stopped), highWater=maximum,
                            stream="ended" if end else "open", observationGap=bool(loss), events=events)
            if result:
                response["result"] = result
                if result == "interrupted":
                    response["interruption"], = self.db.execute(
                        "SELECT reference FROM events WHERE attempt=? AND kind='outcome'", (attempt,)).fetchone()
            return response

    def complete(self, order):
        """Record worker exit under the same lock as Stop and inspection."""
        root, case, attempt = self.root, self.case, order["attempt"]
        with self.lock, self.db:
            stopped = bool(self.record(attempt)[4])
            # A fast child may finish before the first inspection.
            invoked = self.observe_invocations(key(order))
            check(invoked, "completion without a matching invocation")
            if case == "observation-gap":
                material = read(root / "material")
                check(material["key"] == key(order), "wrong event producer")
                retained = material["samples"]
                missing = retained.pop()
                check("sequence" not in missing and len(retained) == 1, "already numbered")
                write(root / "omission", dict(key=key(order), retained=retained, missing=missing,
                                              before=self.record(attempt)[5]))
                sample = retained[0]
                check(sample["reference"] in invoked, "execution from another invocation")
                self.event(attempt, sample["kind"], sample["reference"], sample["id"])
            interrupted = case in ("writers-interrupted", "writers-unexplained")
            result = "interrupted" if stopped or (
                interrupted and order["target"]["number"] == 7) else "succeeded"
            self.finish(attempt, result)

    def perform(self, order):
        root, case, attempt = self.root, self.case, order["attempt"]
        try:
            if case == "after-acceptance":
                deadline = time.monotonic() + 28
                while not (root / "reveal").exists():
                    check(time.monotonic() < deadline, "acceptance hold expired")
                    time.sleep(0.01)
            # No invocation cache here. The two controls deliberately bypass
            # the acceptance layer in different places.
            for _ in range(2 if case == "duplicate-turn" else 1):
                turn = str(uuid4())
                trace(root, "submission", key=key(order), turn=turn)
                for _ in range(2 if case == "duplicate-invocation" else 1):
                    invocation = str(uuid4()).upper()
                    write(root / ("launch-" + invocation), dict(attempt=attempt, parent=os.getpid()))
                    with (root / ("child-" + invocation)).open("xb") as log:
                        process = subprocess.Popen(
                            [sys.executable, "-I", "-B", str(Path(__file__).resolve()), "invoke",
                             self.fixture["run"], case, attempt, invocation], cwd=root,
                            stdin=subprocess.DEVNULL, stderr=log, stdout=log)
                        trace(root, "launch", key=key(order), child=process.pid, turn=turn, invocation=invocation)
                        status = process.wait(timeout=34)
                        trace(root, "exit", key=key(order), child=process.pid, invocation=invocation, status=status)
                        expected = 17 if case == "writers-partial" and order["target"]["number"] == 7 else 0
                        check(status == expected, "unexpected append child exit")
            self.complete(order)
        except Exception as exc:
            self.failures.append(repr(exc))
            trace(root, "error", detail=repr(exc))


def handle(connection, receiver, root, fixture, case):
    with connection:
        try:
            connection.settimeout(22)
            if receiver:
                hello = dict(major=1, host="controlled.local",
                             features=["inspect", "acceptOnce", "excludeLaunch", "events", "stop"],
                             responsibilities=["controlledAppend"])
                connection.sendall(canonical(hello) + b"\n")
            with connection.makefile("rb") as incoming:
                raw = incoming.readline(262146)
                if not raw:
                    return
                check(raw.endswith(b"\n") and len(raw) <= 262145, "incomplete request")
                value = json.loads(raw, object_pairs_hook=unique)
                result = receiver.process(value) if receiver else observation(root, fixture, case, value)
                if receiver and case in ("after-idle", "after-loaded") and value["action"] == "inspect" and result:
                    attempt = value["key"]["attempt"]
                    if (result.get("disposition") == "accepted" and result["active"]
                            and not result["launchClosed"] and not result["stopped"]
                            and read(root / ("order-" + identity(attempt)))["target"]["number"] == 7
                            and not (root / "reveal").exists()):
                        digest = hashlib.sha256(canonical(result)).hexdigest()
                        trace(root, "withheld", key=value["key"], digest=digest)
                        deadline = time.monotonic() + 10
                        while not (root / "reveal").exists():
                            check(time.monotonic() < deadline, "unreleased material receipt")
                            time.sleep(0.002)
                        connection.sendall(canonical(result) + b"\n")
                        trace(root, "late-reply", key=value["key"], digest=digest)
                        return
                if result is not None:
                    connection.sendall(canonical(result) + b"\n")
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as exc:
            trace(root, "error", detail=repr(exc))


def relay(connection, root):
    """Witness complete transport frames before the receiver can deduplicate them."""
    with connection, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as upstream:
        try:
            upstream.settimeout(22)
            connection.settimeout(22)
            upstream.connect(str(root / "rx"))
            with upstream.makefile("rb") as source, connection.makefile("rb") as inbound:
                connection.sendall(source.readline(4096))
                frame = inbound.readline(262146)
                if not frame:
                    return
                check(frame.endswith(b"\n"), "incomplete transport")
                message = json.loads(frame, object_pairs_hook=unique)
                if message["action"] == "start":
                    trace(root, "send", key=message["key"])
                upstream.sendall(frame)
                result = source.readline(262146)
                if result and message["action"] != "start":
                    connection.sendall(result)
                    if message["action"] == "inspect" and (root / "reveal").exists():
                        trace(root, "forwarded", key=message["key"], digest=hashlib.sha256(result.rstrip()).hexdigest())
        except (ConnectionResetError, BrokenPipeError):
            pass
        except Exception as exc:
            trace(root, "error", detail=repr(exc))


def serve(role, root, fixture, case):
    receiver = Receiver(root, fixture, case) if role == "receiver" else None
    end = time.monotonic() + 110
    workers = []
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener, socket.socket(
        socket.AF_UNIX, socket.SOCK_STREAM
    ) as tap:
        path = root / ("rx" if receiver else "eye")
        listener.bind(str(path))
        path.chmod(0o600)
        listener.listen(32)
        listeners = [listener]
        if not receiver:
            tap.bind(str(root / "tap"))
            (root / "tap").chmod(0o600)
            tap.listen(32)
            listeners.append(tap)
        trace(root, role + "-ready")
        while not (root / "finish").exists():
            check(time.monotonic() < end, "driver deadline expired")
            for endpoint in select.select(listeners, [], [], 0.1)[0]:
                connection, _ = endpoint.accept()
                if endpoint == tap:
                    thread = threading.Thread(target=relay, args=(connection, root))
                else:
                    thread = threading.Thread(target=handle, args=(connection, receiver, root, fixture, case))
                thread.start()
                workers.append(thread)
        for thread in workers:
            thread.join(timeout=23)
            check(not thread.is_alive(), "unreaped exchange")
        if receiver:
            for child in receiver.work:
                child.join(timeout=36)
                check(not child.is_alive(), "unreaped invocation")
            receiver.db.close()
            check(not receiver.failures, "unconfirmed child status")
    trace(root, role + "-exit")


if __name__ == "__main__":
    args = argparse.ArgumentParser(description=__doc__)
    args.add_argument("role", choices=["receiver", "observer", "invoke"])
    args.add_argument("run")
    args.add_argument("case", choices=CASES)
    args.add_argument("attempt", nargs="?")
    args.add_argument("invocation", nargs="?")
    options = args.parse_args()
    os.umask(0o077)
    directory = HERE.parent / ".build" / ("q" + identity(options.run)[:12])
    check(directory.resolve() == directory == Path.cwd() and directory.stat().st_mode & 0o777 == 0o700,
          "not the disposable run directory")
    config = read(directory / "fixture.json")
    release = read(directory / "armed.json")
    check(config["run"] == release["run"] == options.run and release["case"] == options.case
          and not (directory / "result.json").exists(), "unarmed run")
    if options.role == "invoke":
        raise SystemExit(invoke(directory, config, options.case, options.attempt, options.invocation))
    else:
        check(release["driver"] == os.getppid(), "only the driver may start a participant")
        serve(options.role, directory, config, options.case)
