# dusk-factory

Dusk records the terms of a bounded, read-only pull request review on a Mac. The Owner can select a pull request, see what blocks admission and inspect the agreement after a restart. Assignment requires separate permission. The standard service ships without a live worker adapter. Only the [controlled qualification host](Qualification/README.md) connects the dispatch path to a disposable worker.

## 1. Build and run

Use macOS 13 or later, Swift tools 6.4, Git and an existing GitHub CLI installation. Run these commands at the package root. Keep the two executables together.

```sh
xcrun swift build -c release --force-resolved-versions
DUSK="$PWD/.build/release/dusk"
```

Use `dusk --help` or `dusk -h` to see the command forms without connecting to a service. Only the first argument can set `--json`. Write `dusk --json task show DIR HISTORY TASK` for a task and `dusk --json authority DIR HISTORY` for all grants. The short forms `task` and `register` also work in place of `task show` and `project register`. Document commands take an absolute path. The CLI sends the original file bytes, including whitespace.

Choose a short, permanent location on local storage. Use the physical absolute path, with no symlinks. The directory must be new or empty, owned by the current account and accessible only to that account (0700). Allow **99 UTF-8 bytes** for its path. The socket suffix `/ctl` and terminating NUL need the other five bytes in Darwin’s 104-byte socket address.

```sh
PORTFOLIO="$HOME/.dusk-review"
"$DUSK" service init "$PORTFOLIO"
```

Before initialization, the command prints a launch reference and request ID to standard error. Retain the directory, history UUID and request ID **outside** the portfolio. Check the committed receipt on standard output. The reference identifies a history and grants no permissions. Losing it means you cannot verify a replacement or a restored copy against the intended history.

Start the service explicitly. Set the same variables in a second terminal for client commands. Use the history printed at initialization.

```sh
HISTORY='REPLACE-WITH-THE-RETAINED-HISTORY-UUID'
"$DUSK" service start "$PORTFOLIO" "$HISTORY"
```

Leave the supervisor in the foreground. Its child alone owns the portfolio. Ctrl+C or SIGTERM tells the child to stop accepting connections and finish submitted operations. Closing a client leaves the service running. The supervisor can restart its child after a confirmed unexpected exit. It never replaces a process that might still be running.

## 2. Register a project

Use an authorized disposable checkout at the exact PR head. The service reads Git and `gh api` from its own environment. Check the effective github.com account, including environment overrides, before starting it. Dusk does not log in, switch accounts, fetch Git objects or repair a checkout.

Keep the single UTF-8 JSON settings file outside Dusk and every managed repository, including sibling worktrees. A separate private Git repository is fine. Use an Owner-owned regular file, with no links or group or other write access. Keep credentials, grants and executable rules out. Replace the example names and paths with verified values.

```json
{
  "format": 1,
  "account": "example",
  "projects": [
    {
      "id": "review",
      "repository": "example/review",
      "checkout": "/Users/owner/review"
    }
  ]
}
```

```sh
SETTINGS="$HOME/Private/settings.json"
"$DUSK" project register "$PORTFOLIO" "$HISTORY" 0 "$SETTINGS"
"$DUSK" --json status "$PORTFOLIO" "$HISTORY"
```

Use settings revision zero for the first registration. For later changes, use `payload.expected.settings` from `status`. Dusk checks the whole document against that revision and the portfolio history. Editing the file alone has no effect. Each admitted task keeps the settings it accepted.

Registration cannot move or replace an existing project. During registration, “GitHub or checkout identity changed. Reconcile the mapping before continuing.” means Dusk could not verify the original mapping. Compare the project in `status` with the repository, default and primary branches, account and checkout on the designated Mac. Check the path, Git directories, branch, origin, commit and tree. Restore access to that exact mapping before retrying. If you cannot verify it, leave the work on hold and preserve the portfolio. A new settings revision cannot rebind it.

An entry may specify `account` and `primaryBranch`. By default Dusk records the repository’s current default branch. Both the document and each project can include `defaults` and `orchestrator` objects with optional `model`, `effort` and `tier`. For each value, the first setting wins in this order.

1. Project Orchestrator
2. Project defaults
3. Portfolio Orchestrator
4. Portfolio defaults

Use a complete, clean checkout. A clean `git status` can hide tracked changes or an empty submodule directory. At registration and on refresh, Dusk rejects gitlinks, including initialized submodules, because the parent checkout cannot establish their contents. It also refuses sparse checkout settings, filters, configuration includes and index entries marked `assume-unchanged` or `skip-worktree`. Dusk leaves the checkout and index alone.

Dusk binds the checkout to one designated Mac. It reads the configured local hostname with SystemConfiguration, lowercases the label and appends `.local`. The stored name must match exactly. A rename, missing name or invalid label puts the checkout on hold. Dusk never looks up another name or updates the binding automatically. The name identifies the expected Mac in this setup. It cannot attest to the hardware.

Dusk compares the root, Git directories, origin, branch or detached state, commit and tree with the registered mapping. It verifies the GitHub repository ID, PR ID and both sides of the PR. The local commit must match the head even when another commit has the same tree. A missing observation, conflicting link or changed default holds the affected work.

## 3. Select and admit a review

Use `"$DUSK" --json status "$PORTFOLIO" "$HISTORY"` before each decision. Copy `payload.expected` into the next command document wherever `expected` is required. It contains the history UUID and integer `settings` and `authority` revisions. Keep the preconditions with the decision. If a revision changes, inspect the new state before deciding again.

Use absolute paths to private, Owner-owned UTF-8 JSON documents of up to 256 KiB, including any command wrapper. Omit unused optional fields. Unknown and duplicate fields are rejected. Use UUIDs in the uppercase form printed by Dusk. This example shows the shape of a direct selection. Substitute the actual history and revisions.

```json
{
  "expected": {
    "history": "A384BE73-E173-4105-8254-FD795548CF43",
    "settings": 1,
    "authority": 0
  },
  "project": "review",
  "candidate": {
    "item": "https://github.com/example/review/pull/7",
    "requirements": []
  }
}
```

```sh
INPUTS="$HOME/Private"
"$DUSK" select "$PORTFOLIO" "$HISTORY" "$INPUTS/selection.json"
"$DUSK" status "$PORTFOLIO" "$HISTORY"
```

Use a GitHub issue or PR URL, or `owner/repository#number`. If the selected issue could refer to several PRs, add `pullRequest` to the candidate and identify the intended PR explicitly. When Dusk follows a link from an issue, it checks that the PR points back to the same issue. GitHub’s object IDs, repository names and numbers must agree. Only a direct Owner choice can select a merged PR for review at its verified head. The merge commit is separate evidence. A closed, unmerged PR or a later change in review state requires reconciliation.

A pending selection appears in `payload.pending` and does not count as a managed task. Dusk checks the GitHub object ID against the repository and PR number. If the same PR number now identifies a different object, Dusk holds the original selection and refuses to create a replacement.

Dusk supports up to 32 distinct prerequisites across GitHub blockers and explicit `requirements`. A blocker still needs proof if it disappears from the listing or you select the same PR through another link. Even a refused alias can reveal a blocker on the original selection. If the selection itself exceeds the limit, stop and reconcile it. A shorter listing cannot clear that hold.

For a delivery, name the issue and set `outcome` to `mergedDelivery`. Supply `delivery` and `head` together when you know the PR and its exact head commit. Dusk checks that the issue closed and the linked PR merged into the primary branch.

```json
{
  "issue": "example/review#22",
  "outcome": "mergedDelivery",
  "delivery": "example/review#8",
  "head": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
}
```

For independent work, use a free-form `result` instead of `outcome`. For example, `{"issue":"example/review#22","result":"Signed platform qualification report"}` stays pending. Dusk cannot verify that report from a merge. It treats older free-form results the same way.

A routine `refresh` takes only `selection`. To supply proof, include the selection’s current `revision` and an array of `requirements` like the delivery above. Read the revision from `pending[].selection` or `reviews[].selection` in the status payload.

1. **Before admission.** You can supply a missing delivery or correct the expected head of the same PR. Check the new revision and obtain fresh admission permission.
2. **After admission.** If a new blocker appears, Dusk holds the assignment. Use `refresh` to prove that specific delivery. Dusk checks the PR, its head and its link to the blocker again on later reads. The accepted prerequisites, agreement and original assignment stay intact. A pause, revocation or pending assessment still applies.

Dusk remembers the identity of a dependency issue or nominated delivery PR once it verifies the object. A different object at the same number cannot take its place. If a concurrent decision makes your proof request stale, inspect the current revision and submit fresh proof for the same object. Dusk keeps the verified merge identity even if the blocker later reopens. If one PR closes several issues, that merge ID still applies when any of those issues reopens. A conflicting merge puts the selection on hold. A refresh spends no grant and starts no worker.

When Dusk opens an older portfolio, it compares the selection’s delivery proof with the prerequisite accepted for that task. The selection, issue, delivery PR and head must match. If the recorded merges disagree, or if a reopened blocker lost its merge ID, Dusk keeps the blocker pending. Refresh to verify the accepted merge and closing link. If Dusk cannot establish the original merge, the hold remains. You can still correct a proposed head that never passed verification.

### 3.1. Permission documents

Each authorization command accepts its own document. Include `expected`, `scope`, `validUntil` (absolute Unix time in seconds) and `useLimit`. For admission and assignment, the limit is one. Replace the example values, including the expiry and responsible Orchestrator’s existing role reference. The example authorizes admission only.

```json
{
  "expected": {
    "history": "A384BE73-E173-4105-8254-FD795548CF43",
    "settings": 1,
    "authority": 0
  },
  "validUntil": 1900000000,
  "useLimit": 1,
  "scope": {
    "selection": "40D61A44-59EA-44B1-9CE8-6033FB56B6E4",
    "revision": 1,
    "head": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "agreement": {
      "objective": "Review how the import command handles a missing input file.",
      "exclusions": ["No edits, execution or publication"],
      "criteria": ["Check for a failure exit and a useful diagnostic."],
      "evidence": ["Cite the exact head, source locations and any gaps."],
      "decisions": ["Read-only review"],
      "unresolvedDecisions": [],
      "responsible": {
        "orchestrator": "session-77",
        "roleReference": "assignment/77"
      }
    }
  }
}
```

1. **Optional delegated selection.** Use `authorize-selection` with a scope containing `project`, an array of `candidates` and an array of `exclusions` (issue or PR references). Supply one to 32 candidates. The use limit cannot exceed their count. Give `select` the resulting grant UUID in `grant` instead of `candidate`. Dusk compares aliases before ranking candidates. Dusk skips a review if its aliases disagree on the target, native blockers or a shared delivery check. When Dusk compares blocker lists, it records which prerequisites GitHub listed for each alias, even if the caller also supplied them. When two blockers name the same delivery PR, Dusk compares its object ID, head and merge into the primary branch. A check that lacks one issue’s closing link can still reveal a conflict about the PR. A missing link alone affects only that issue. If a conflict about the PR rules out a candidate, Dusk records which two checks disagreed and why, even when another candidate wins. Dusk keeps different nominations and extra requirements separate. Among eligible candidates Dusk prefers lower explicit `order`, higher `priority`, older PR creation time and stable ID. The grant you name must remain valid through commit. Dusk records the use against the lowest stable ID among equivalent reusable grants. If that other grant expires first, Dusk can check the candidates again and make a fresh choice. A retry can skip a check or find the same disagreement again. For example, two aliases may still disagree about a delivery PR after a new blocker makes both ineligible. Dusk keeps each disagreement with its original observations for up to two earlier attempts. It drops the earlier comparison only when both aliases agree on the disputed fact. Only the current attempt can choose a review. An issue URL and a PR URL impose different constraints. A bare number can match a verified alias. Direct selection spends no delegated permission.
2. **Admission.** Take `selection`, `revision` and `head` from the pending selection’s ID, revision and target head commit. Use `authorize-admission` with the reviewed agreement. Its receipt’s `reference` is the grant UUID. Then use `admit` with a fresh `expected`, the same `selection` and `revision`, and that UUID in `grant`. If a prerequisite changed, refresh and inspect the existing selection. Reassess the agreement against the new revision. A failed admission does not refund or repeat selection.
3. **Optional assignment.** Only after separate authorization, use `authorize-assignment`. Its scope contains `task`, the task’s `revision`, `head`, `recipient` equal to the accepted `responsible` binding, `responsibility` set to `readOnlyReview` and the exact accepted `evidence` array. The receipt references the operation. Use `operation DIR HISTORY OPERATION` to inspect attempts, restrictions and independent evidence. See [Assignment and recovery](docs/execution.md) for the rules on expiry, replacement and retry.

```sh
"$DUSK" authorize-admission "$PORTFOLIO" "$HISTORY" "$INPUTS/permission.json"
"$DUSK" authority "$PORTFOLIO" "$HISTORY"
"$DUSK" admit "$PORTFOLIO" "$HISTORY" "$INPUTS/admission.json"
TASK_ID='REPLACE-WITH-THE-ADMISSION-RECEIPT-REFERENCE'
"$DUSK" task show "$PORTFOLIO" "$HISTORY" "$TASK_ID"
```

Set `TASK_ID` from the successful admission receipt’s `reference`. For any document command use the same argument order as `admit`. Add `--json` immediately before the command for machine-readable output.

### 3.2. Inspect changes and restrictions

`status`, `task show`, `authority`, `operation` and `receipt` read committed data without polling GitHub. Inspect the cutoff, settings, grant use, holds, obligations and next checks. `authority` accepts an optional task UUID. A recorded use remains in history after expiry or revocation. Large inspections travel in authenticated frames of at most 8 MiB. Every frame belongs to the same committed snapshot. The CLI verifies the sequence before displaying any part of it. Memory use grows with the complete view.

1. `refresh` checks one selection. Startup checks every outstanding selection, including those awaiting assignment. Dusk records edits even when a duplicate selection is refused, another candidate wins or a later dependency read fails. Each observed title or body change needs reassessment, including a change back to the original text.
2. `record-assessment` relays an existing Orchestrator assessment through the authenticated Owner connection. Check the original turn as described below. A material change holds the work. A current no-impact decision can restore the same unsent intent without spending the permission again.
3. `pause` takes no input file. It suspends delegated spending and admission. An explicit selection is still possible. `revoke` takes a document containing `grant`. A pause or revocation uses the facts in the current transaction, even if unrelated decisions have committed since the request began. Neither command depends on a successful inspection.
4. `resume` takes the current `expected` object. It rechecks each selection. If a read fails, that selection stays on hold until a fresh observation succeeds. Resuming never lifts a revocation.

Dusk fingerprints the linked issue’s title and body with SHA-256. Each UTF-8 field has a length prefix. A null body differs from an empty one. Dusk stores no comparison copies or diffs.

An edit counts whenever Dusk verifies the same repository, issue number and issue ID. That includes a closed issue, a link from another PR, a native blocker listing and a prerequisite check. A later checkout failure cannot erase the edit. If the issue changes back before the next refresh, the task still needs assessment. A verified listing can also establish a blocker even when its detail lookup fails. The other PR’s own requirements stay with that PR.

### 3.3. Relay a checked assessment

1. Open the authoritative assignment and original turn. Check the session and role against the task’s accepted `responsible` binding. Keep the original assessment as a private UTF-8 JSON file with mode 0600 in a 0700 directory. Preserve the exact bytes, including any final newline. Leave issue text and diffs out of the assessment.
2. The assessment contains `task`, `revision`, `agreementRevision`, the observed `issue` object with `id`, `number` and `digest`, the responsible binding as `author`, a unique `assessmentReference`, `assessedAt` in Unix seconds, `finding`, a concise `rationale` and the `affected` obligation kinds. Use `noImpact` or `material`. Include `review` for a material change.
3. As Owner, retain a separate private source record from the checked turn in the portfolio directory. Name it `verified-<key>.json`, where `key` is the lowercase SHA-256 of the exact UTF-8 turn reference without JSON quotes or an added newline. Use mode 0600 and keep the record within 256 KiB. Use the source’s session, assignment and exact original bytes. Generating a record from an unverified draft would defeat this check.

| Source record field | Value |
| --- | --- |
| `history` | Retained portfolio history UUID |
| `source` | The verified `orchestrator` and `roleReference` object |
| `reference` | Full turn reference matching `assessmentReference` |
| `checkedAt` | Time of the source check in Unix seconds, at or after `assessedAt` |
| `original` | Base64 of the exact assessment bytes from the original turn |

Run `"$DUSK" record-assessment "$PORTFOLIO" "$HISTORY" "$INPUTS/assessment.json"`. Dusk compares both files with the accepted role, checks the time and history, then refreshes the issue. It records the submitting Owner, author, verification time and both file digests. The Owner is trusted to check the source session. Dusk cannot authenticate the external session itself. If the source is unavailable, leave the assessment pending.

## 4. Recover a decision

The CLI prints each mutation’s request UUID to standard error before submission. Keep that ID with the original decision. If a reply goes missing, inspect the receipt before making another request. A new CLI invocation generates a new ID. A verified retry of identical normalized contents and preconditions under the original ID returns the original receipt. Different contents conflict.

```sh
"$DUSK" receipt "$PORTFOLIO" "$HISTORY" "$REQUEST_ID"
```

1. **No verified service response.** Check the retained location and history. If the service is stopped, start it explicitly. Do not initialize another portfolio.
2. **Missing output.** A command can finish even if the CLI cannot display the reply. Use `receipt` with the request ID printed on standard error. If the service has no receipt, inspect the current state and reconcile the effect before retrying. If only an inspection failed to display, repeat the read.
3. **Committed or refused.** A receipt with a revision describes the durable decision at that revision. If Dusk can recover the receipt but cannot load the current state, the receipt still stands. Resolve the storage problem and inspect `status` before relying on current authority. A refusal without a revision establishes no new durable decision. An assignment receipt never proves that a worker ran.
4. **Uncertain initialization or paused start.** If receipt output failed or the reply was lost, keep the original launch reference and request ID. While the service is stopped, use `service recover-launch "$PORTFOLIO" "$HISTORY" "$REQUEST_ID"`. If it is running, use `receipt`. The launch reference must match the original directory and history. An old pause receipt does not reinstate the pause. To start paused, append `--paused` to `service start`. The service commits the pause before reconciliation. If the original intent cannot be reconciled, leave the launch stopped.
5. **Unsafe or incompatible storage.** Preserve the original directory and its files. Stop on a missing database, wrong history, unexpected links or permissions, or an unsupported schema. Do not remove lock files, copy a different database into place or use initialization for recovery.

## 5. How the service makes a decision

The CLI has no database connection. A private Unix socket checks the peer’s effective user and authenticates the connection using a per-launch capability. The service writes it to a private file in the portfolio directory and replaces `owner.key` only after the write is complete. An invalid existing file stops startup. Preserve the directory for inspection. The Owner account, service environment, tools and filesystem are trusted. A process with full access to that account can impersonate the Owner.

One Swift 6 Composable Architecture store owns the service’s decisions. Effects collect Git and GitHub observations outside SQLite. The reducer proposes changes against a committed revision. A GRDB transaction checks the caller’s receipt first. It rechecks the relevant state and grant, then saves the facts, evidence, uses, obligations and intent together. If a request depends on a permission revision that changed during discovery, the writer refuses it.

Two clients can start from the same snapshot and finish their GitHub checks in a different order. Dusk compares each failed check with the last successful check of that same fact. If a bare number previously identified a PR and the lookup now fails, Dusk holds the review until it confirms that PR again. If you selected an issue and Dusk can no longer confirm which PR closes it, refresh the original selection. Selecting the PR directly cannot clear that hold.

A successful link check does not confirm the linked issue’s current details or its blocker list. For a delivery, Dusk checks the blocker, nominated PR and closing link separately. If one PR delivers two blockers, a later check of that PR can confirm its head and merge for both. Each blocker still needs its own issue and closing link checked. A branch change and a missing link can each hold the review, even when they arrive in the same refresh. Rechecking unchanged proof leaves the selection revision alone.

The writer compares checks committed since the request took its snapshot. The monotonic times apply within one service run. A later check of the same fact can settle a conflict. If Dusk cannot start a repository check because a tool is unavailable, the affected review stays on hold until a check that started after the failure succeeds. A stale request or an expired grant cannot authorize work or prove a delivery. Either can reveal a reason to keep work on hold.

If an issue changes and then reverts, Dusk displays the latest fingerprint even when the request that read it was refused. If a retry stops because permission expired or a lookup failed, Dusk keeps the last fingerprint it read for each affected review. An older read that saw no change leaves a later assessment intact. If the issue changes back after that assessment, the task needs a fresh assessment even if another refresh finds the assessed text again. Repeated reads of the same edit count once.

Startup takes the exclusive lock, checks the original file and verifies SQLite’s URI handling before opening with `mode=rw`. This mode forbids creating a replacement. SQLite recovers a private rollback journal before Dusk reads portfolio facts. Dusk checks the history, schema, receipts and original intent bindings before applying the forward migration. An incompatible portfolio stops startup, including a paused start. A compatible review keeps its original operation and grant use.

To check whether a service reached its listener, filter Console on the Mac by subsystem `dusk.service` and category `lifecycle`. Startup reconciliation can finish with work still on hold. A listening event means the local socket is ready. A drained event means the listener closed and the last client finished. macOS controls log retention. Use `status` and `receipt` for durable decisions.

### 5.1. Where to change the service

1. **Commands.** Swift ArgumentParser validates the client arguments in `Sources/dusk/CLI.swift`. The leading `service` command replaces the process with the sibling `dusk-service` executable. Keep its arguments in `ServiceMain` so the foreground PID and signal handling survive the handoff.
2. **Effects.** After opening the portfolio, `ServiceMain` binds it to one TCA store with Dependencies. The same scope supplies the repository client, date and UUID generators for startup, requests and retries. `RequestEffects` captures the clients before dispatching blocking work. A test supplies its own portfolio and observations. The writer reads wall time again inside the transaction before it spends a grant.
3. **Timeouts.** Each Git or GitHub CLI invocation has 20 seconds of awake time. Reading output and waiting for exit share that budget. The production `SuspendingClock` and Dispatch uptime both exclude system sleep. Neither clock decides when a grant expires. Tests advance a Clocks `TestClock` and separately check real pipes, termination and child exit.
4. **Operational logging.** Each service start gets a swift-log logger through Dependencies. `ServiceLifecycle` records reconciliation and `OwnerConnection` records listening and shutdown. `LifecycleHandler` sends only fixed messages and matching `phase` and `outcome` values to macOS unified logging. Keep logger metadata empty. Leave requests, errors, identifiers and issue text out of the log.

### 5.2. Package choices

Swift Testing and TCA's `TestStore` check decisions and publication order. The tests use CustomDump to compare records and SnapshotTesting with GRDBSnapshotTesting to compare database contents. For CLI output, assert the received fields, request IDs and file bytes directly. Timestamps and generated IDs would make full output snapshots brittle.

Keep Foundation `Process` for Git and GitHub CLI. A move to Swift Subprocess would need to simplify the code while preserving executable checks, the restricted environment, output bounds and confirmed exit. Add other Point-Free packages only when a concrete use justifies them.

Swift 6 diagnostics stay enabled. Opt-in strict memory checking flags the Darwin file, socket, process and buffer calls. Review those lifetimes before enforcing it. Authorization depends on validated values and durable grant uses across processes. A noncopyable value could protect a local handle but could not enforce that database rule. Manual startup is the default. The [Mac setup instructions](docs/execution.md#4-mac-setup) explain login registration and optional idle sleep prevention.

## 6. Verify locally

Use the locked graph and build both executables before running the process tests.

```sh
xcrun swift build -c debug --force-resolved-versions
xcrun swift test -c debug --force-resolved-versions --enable-code-coverage
xcrun swift build -c release --force-resolved-versions
xcrun swift test -c release --force-resolved-versions
```

The Swift Testing suites exercise file-backed portfolios, a real local Git checkout and a controlled substitute for GitHub CLI. `--filter ReviewJourney` runs the normal three-process sequence. `--filter ServiceFaults` runs independent fault scenarios. `--filter CLICompatibility` checks the authenticated commands and local help. `--filter Frameworks` checks isolated dependencies and timeouts. `--filter OperationalLogging` checks the event allowlist, logger copies and lifecycle ordering. It runs the service in child processes so signal handling stays isolated.

The tests use the executables beside the test bundle, including when you pass `--scratch-path`. Disposable evidence stays under `.build/runs` by default. Set `DUSK_TEST_RUN` to a short alphanumeric directory name to keep a run separate. To exercise the settings boundary, each process that needs a private settings repository creates a unique 0700 directory under `/private/tmp/dusk-settings-…`. Each fixture records its own path in `settings-location`. No test needs a real account, credentials or a live PR.

The suites count observed linked-issue changes and record assessments. They cannot measure edits between reads, actual amendments, unnecessary reassessments, extra agent turns or work against obsolete terms. Live GitHub resolution, worker execution, power-loss recovery and Windows behavior require separate qualification. The test suite never arms the [separate process trials](Qualification/README.md).

## 7. Architecture

The design calls for a Mac service to supervise native execution on macOS and Windows. The architecture review is complete. Three questions remain for execution qualification under Q19.

1. **Mac Desktop.** Can the Owner observe, steer and interrupt a live session created by the service?
2. **Native Windows.** Can the Mac recover reliable evidence of accepted work and execution after a connection loss?
3. **Durable service.** Can the Swift service honor Owner restrictions, recover from crashes and keep independent work moving?

The [architecture decision record](docs/adr/0001-deterministic-orchestration.md) defines the approved behavior, accepted risks and qualification plan. The [gap assessment](docs/architecture-gap-assessment.md) explains what remains to be demonstrated. The [glossary](GLOSSARY.md) defines the project’s terms.
