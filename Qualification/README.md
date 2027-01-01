# Controlled dispatch qualification

These checks use disposable local data. They do not contact GitHub, run Codex, change login settings or assert power preferences. The test host calls the package's service entry point with a synthetic checkout and a local execution client. The ordinary executables have no trial switch.

## 1. Build and inspect without running a case

Run from the isolated worktree on the selected Mac with the pinned packages already available. The host linker expects the Swift 6.4 Debug build layout. Keep the scratch and output paths under this worktree. Choose a fresh output directory for each link.

```sh
python3 -I -B Qualification/checks.py
python3 -I -B Qualification/test_receiver.py
xcrun swift build --build-tests --force-resolved-versions --disable-experimental-prebuilts \
  --scratch-path .build/ad/work --configuration debug
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)" python3 -I -B Qualification/build.py --scratch .build/ad/work --output .build/ad/host-reviewed
HOST=.build/ad/host-reviewed/controlled-service
PRODUCTS=.build/ad/work/out/Products/Debug
python3 -I -B Qualification/driver.py --host "$HOST" --products "$PRODUCTS" --review
```

The passive check parses Python without importing the participants. Two processes check lock behavior on a new empty file in `.build/lock-checks`. They leave the file empty.

The separate receiver tests seed private SQLite fixtures under `.build`. They replay saved requests and invocation records, then check inspection, Stop and completion. They never arm a case, open a listener or launch a worker. Set `TMPDIR` to a fresh directory under `.build` to keep one run's fixtures together.

The linker replaces only the executable entry point. The review command verifies the linked objects, binaries and source files and prints a candidate digest and case list. Preserve the reviewed binaries. A different digest needs a new review. For a retained build, use its existing host and products directly.

## 2. Release one case

A case requires separate, action-specific approval for that candidate and its effects. Never put this command in CI, a test suite or a loop. Enter the approved digest and **one** approved case name in `REVIEWED` and `CASE`.

```sh
python3 -I -B Qualification/driver.py --host "$HOST" --products "$PRODUCTS" \
  --case "$CASE" --candidate "$REVIEWED" --release "authorize-$CASE"
```

The driver refuses automation and concurrent use. It claims one case directory exclusively before launching children. A missing result, failed observation or changed input blocks the remaining campaign. Stop and keep the evidence. Do not rerun a case or remove a claim to start over.

Each case keeps `claim.json` as its reservation authorization, `inputs.json` as the inspectable candidate input manifest, and `armed.json` as the runtime handoff read by the participant and service host. The same local driver produces these records, so they serve different roles but are not independent attestations. The outer evidence seal can detect later edits only when its expected digest is preserved separately.

1. **Uninterrupted control.** Run `baseline` first. Require one send, durable acceptance, turn submission, launch, invocation, append, child exit and verified result.
2. **Duplicate controls.** `duplicate-turn` submits twice after one acceptance. `duplicate-invocation` launches twice within one submission. Both deliberately bypass receiver deduplication, and each requires two independently counted appends.
3. **Lost results.** `lost-visible` withholds the first completed append reply. The observer can see the effect. `lost-ambiguous` conceals that effect until a separate retry permission has been consumed and the second append is visible. Require one operation, two attempts and disclosure of possible and confirmed duplication.
4. **Crashes.** Each of `before-commit`, `after-commit`, `after-claim`, `after-acceptance` and `after-receipt` spends one separate service crash. The driver verifies its exact child stopped on SIGSTOP and checks the single-use marker before SIGKILL. The acceptance case uses the independent worker record. The last case requires a durable verified effect before the store receives completion. Preserve the database and journal copies before restarting the same history. Compare the successful recoveries to the uninterrupted control.
5. **Writers.** A and B need X. C uses Y. In `writers-normal`, `writers-interrupted`, `writers-partial` and `writers-unexplained`, A's turn ends while its writer holds X. C must progress in the freed slot. The partial case expects a truncated record and exit 17. The unexplained interruption requires clarification. `writers-stop` checks an explicit Owner Stop. In `writers-reconstructed`, A stays active while secondary history claims interruption. A must keep its slot, continue writing and finish once. C uses a second slot. Check the writer's close, the independent lock observation and the saved release before B's claim and send. After cancellation and restart, hold the proposals before either can claim B. Match the refresh request and its committed revision to one proposal. Require a periodic recovery scan on that same revision, then release both and check that exactly one wins.
6. **Controls.** Run `before-idle`, `middle-idle`, `after-idle`, `before-loaded`, `middle-loaded` and `after-loaded` separately. The middle pair revokes the narrower permission after validation and before handoff. The last pair holds an inspection reply through confirmed control delivery. Match the receiver and relay digests to the service's saved late reply. A timeout leaves the case inconclusive. Compare writer exit, command latency, status response time, unacknowledged events and read-only SQLite contention samples. These samples cannot measure every writer wait.
7. **Gaps.** `sequence-gap` sends events 1 through 13 and a Stop at 15. The acknowledged prefix must stay at 13. In `observation-gap`, the append child produces two observations. The receiver loses one before numbering. Match the missing ID to the independent append observation. Require acceptance, the retained execution sample and the outcome at sequences 1, 2 and 3.

The receiver numbers acceptance, execution, controls on an open stream and the first authoritative outcome under one lock. Progress traffic begins only after execution and leaves space for Stop and the outcome. Each page carries at most 64 events. Repeated inspections preserve their IDs. A Stop after the stream ends records delivery separately and leaves the outcome and interruption reason intact. Check submissions, launches, invocations, exits and appends against the independent records even when every sequence is present.

## 3. Check custody

`.build/dispatch-evidence/CASE` holds the reservation, input hashes and receipt. Each `.build/q…` directory belongs to one run. It contains the private portfolio, disposable append targets, participant database, event trace, child command records and snapshots. The observer, receiver and driver read the output and use `F_GETLK` to check for a writer. Their reads take no lock. Each writer makes one nonblocking attempt to reserve the entire target, including future appends. Each append is confined to a precreated file under that run, with a 128- or 256-byte permission limit. A normal record is 74 bytes. No operation can name a path in a checkout.

After all separate releases, verify the complete set without starting anything.

```sh
python3 -I -B Qualification/driver.py --host "$HOST" --products "$PRODUCTS" --audit
```

The audit rejects missing, duplicate, failed or changed cases. Keep failed and uncertain effects visible. Preserve all roots, claims, receipts and outstanding child identities for the Orchestrator. The campaign covers only this local receiver, service restart and these disposable effects. It cannot establish power-loss recovery, arbitrary receiver restart, deployment readiness or a live workload result.
