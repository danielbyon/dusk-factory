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
from evidence import competing_proposals, late_delivery, missing_observation, writer_order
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


def check_evidence():
    """Keep adverse inputs independent of the driver and participant code."""
    a = dict(operation="A", attempt="1")
    b = dict(operation="B", attempt="2")
    closed = dict(key=a, tick=1)
    cleared = dict(key=a, tick=2, reference="observed")
    release = dict(revision=3, decision=dict(key=a), proof=dict(
        proof=dict(key=a, reference="observed", writers="clear"), proofAfterClosure=True, reservations=[]))
    claim = dict(revision=4, decision=dict(key=b, kind="claim"))
    send = dict(key=b, tick=5)
    if (not writer_order(closed, cleared, release, claim, send)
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

    report = dict(active=True, stopped=False, key=a)
    digest = hashlib.sha256(json.dumps(report, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
    held = dict(tick=1, key=a, digest=digest)
    sent, forwarded = dict(held, tick=4), dict(held, tick=5)
    handled = dict(revision=6, decision=dict(key=a), proof=dict(report=report, retainedLateReply=True))
    if (not late_delivery(held, sent, forwarded, handled, 3, 2)
            or late_delivery(held, sent, dict(forwarded, digest="other"), handled, 3, 2)
            or late_delivery(held, sent, forwarded, dict(handled, proof=dict(report=report)), 3, 2)
            or late_delivery(held, sent, forwarded, handled, 6, 2)):
        raise SystemExit("Late reply handling is inconclusive")

    kept = dict(id="K", kind="execution")
    missed = dict(id="M", kind="evidence")
    material = dict(key=a, samples=[kept, missed])
    loss = dict(key=a, before=1, missing=missed, retained=[kept])
    witness = dict(key=a, row=["A", "1"], missing="M")
    events = [dict(sequence=1, id="A", kind="acceptance"), dict(kept, sequence=2)]
    if (not missing_observation(material, loss, witness, events)
            or missing_observation(material, loss, dict(witness, key=b), events)
            or missing_observation(material, loss, witness, events + [dict(missed, sequence=3)])):
        raise SystemExit("Observation loss is inconclusive")


def main():
    check_evidence()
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
    print(f"Checked {len(files)} Python sources, {len(cases)} case names and 4 evidence controls. No cases executed.")


if __name__ == "__main__":
    main()
