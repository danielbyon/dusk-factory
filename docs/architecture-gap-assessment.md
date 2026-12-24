# Dusk Factory · Final architecture gap assessment

**December 24, 2026 · Through Q353 · Focused review approved · Q19 authorized**

## 1. Verdict

**Broad discovery is complete.** The December 23 focused re-review returned **APPROVE**. On December 24 the Owner closed IR-01 through IR-06 at the design level and Q131 in full. The amended plan addresses the original failure cases. Deployment qualification remains open. See [ADR §9.1](adr/0001-deterministic-orchestration.md#91-focused-verification-after-independent-review) for the exact reviewed snapshot and execution limits.

The [architecture decision record](adr/0001-deterministic-orchestration.md) governs. ADR §§2.74–2.75 cover G1–G4, the three v2 deferrals and the accepted corrections, including 9a and 9b. All five accepted risks stand. Other recommendations remain advisory.

| Review | Result |
|---|---|
| Stack fit through Q353 | 352 approved decisions. 110 fit unchanged, 203 with clarification, 39 depend on evidence. Q195 moved from evidence-dependent to clarification when automatic corrections were deferred. No direct conflict with Swift 6, TCA and GRDB. A compatible design can still fail qualification. |
| Other dispositions | Q39–Q45 remain endorsed for planning. Q162 awaits the Desktop experiment. Q189 is inapplicable. Q95a–Q95d are counted separately. |
| Proof | All F01–F12 remain mandatory before final selection. F13–F22 are proposed extensions. Apply the approved methods in §§5.21–5.22. The 39 evidence dependencies can share observations and include work that can wait for feature acceptance. |
| Review threshold | Retain a finding if it could change the architecture, permit loss or unauthorized work, be expensive to reverse, or require evidence unavailable from ordinary deterministic tests. Leave routine design details with the implementation. |

### 1.1. What changed after review

1. **A · Mac Desktop.** No change to the planned method. Keep Q162 deferred and distinguish turn interruption from verified process exit.
2. **B · Native Windows.** Under IR-02 include accepted attempts that may launch later. Under IR-06 exercise lost runtime visibility before an event is numbered while every numbered event reaches the Mac. Preserve the true acknowledgment and disclose missing observations. Use an adapter fixture where the deployment limitation is established. Keep independent witness records out of recovery.
3. **C · Durable service.** Under IR-01 order restriction commits against actual local initiation. Automate the missing middle case after a successful check and before handoff. A restriction that commits first must yield zero sends. If the interval is inseparable, demonstrate the ordering and independently corroborate it. Add the G2 restore cases below.
4. **Publishing hosts.** Under IR-04 and IR-05 qualify the complete write scope and protection of the remote value before enabling each publisher. Validation-only work does not require push capability.
5. **Q131.** Interactive decisions still have independent answers and receipts. The stale reference to guided project permissions was removed. That feature remains deferred.

## 2. Approved amendments and outstanding evidence

### G1 · A Windows start can be in transit when the link fails

**Resolve during investigation B · Q27, Q48, Q64, Q71–Q73, Q147–Q149, R3.** The existing cases cover an obsolete start after reconnect and a lost reply after acceptance. Between them is a start already buffered at the receiver when the link silently fails, before Windows records acceptance. The Mac can commit a stop while Windows still considers the connection live.

**Approved extension to §5.19.** In the existing silent-loss case, place the interruption as close as observable to receipt but before durable acceptance. Compare the independent Windows launch trace, acceptance record, both endpoints’ observations and the Mac stop. Also verify how a reconnect identifies the configured host and authorized controller under Q1e and Q55. Bind the controller and host to the selected connection using existing authenticated transport facilities where available. Treat Q4 model login and Q55 caller authority as separate facts. R1 still applies.

**Pass condition.** Show what orders acceptance relative to link loss and how a stale start is excluded. Preserve earlier accepted work. If the mechanism proves only when a disconnect was *detected*, record the interval it cannot account for. Do not quietly redefine Q48 or extend R3 to cover new starts. Compare supported mechanisms under Q164. If none can meet the boundary, bring that specific tradeoff back to the Owner before selecting the transport. A helper also needs to demonstrate the missing guarantee.

### G2 · A restored portfolio can omit pending work and restrictions

**Resolve the discovery requirement during B, test recovery with the service · Q38, Q58, Q66, Q73, Q163, Q179–Q184, Q222.** Take a backup, start a new Windows assignment, acknowledge its start on the Mac, then restore the older copy while its process still writes. The restored database has no attempt ID to query. Windows may already have discarded the acknowledged event. Replaying unacknowledged events and looking up known IDs can both succeed while missing this writer.

**Approved recovery rule.** Establish whether the host can identify outstanding Dusk work independently of the restored list, or whether another observation can bound the affected resources. Include accepted attempts still able to launch, active writers and surviving commands. Reconcile against retained records and actual writers without importing or stopping unrelated sessions. Use the existing paused restore and Q184 holds when scope is unknown. No permanent second task database is justified by this case.

**Pass condition.** A file-backed restore test detects the writer or retains the necessary hold. A conflicting push, cleanup or reassignment cannot start. After explicit resume, verified independent work can proceed if the exposure is bounded. Recover facts independently where prior acknowledgments have left gaps. Q10 still favors authorized recovery once those prerequisites are met.

**IR-02 · Pending launch.** Restore after acceptance but before launch with no known attempt ID, no replay and no active process. Discover and protect the pending attempt, independently rule out its future launch or keep all potential conflicts held or isolated. Exercise a delayed launch after resume. Keep the broader pause if the exposure cannot be bounded.

**IR-03 · Owner decision 9a.** Restore a copy predating a narrow publication revocation without access to newer records. A fresh project grant, resume and restart must leave the affected push held. Require explicit reconciliation of possible lost restrictions for identified actions across tasks, a project or the portfolio. A scoped release clears only that uncertainty. Preserve known restrictions, require current authority and recheck every gate. Keep the history gap visible. No second authority database is needed.

### G3 · Windows qualification can depend on the push it is meant to gate

**Clarify before the first affected task · Q37, Q100, Q241, Q261, Q287, Q306, Q326.** A Mac-built commit needs a Windows-only check. OBIGAMING normally fetches that commit from GitHub. If the agreement requires the Windows result before *any* push, there is no first step. Pushing to an existing PR can also trigger CI or review immediately.

**Approved ordering.** Use the existing assurance contract to say which action each test gates. Where the agreement permits it, run applicable pre-push checks, authorize and verify the branch push, fetch the exact commit and tree, then require the Windows result before the action it guards. Keep draft publication, promotion and merge independently gated. A push remains a publication even if its purpose is transport.

**Pass condition.** Exercise both orderings in ordinary tests. With an explicit pre-push Windows requirement or publication hold, never push to unblock the test. Use an already authorized route if available. Otherwise expose that precise dependency for an Owner decision. No new transfer service, arbitrary workflow settings or duplicate GitHub status list.

### G4 · The Mac’s GitHub account check does not identify a worker’s Git push

**Resolve before enabling pushes on each host · Q36–Q37, Q89, Q97–Q100, Q326, Q329.** The Mac service checks its GitHub API identity. A Git operation can run on a different machine with its own push destination and credentials. A correct checkout and a matching commit do not establish where a write will go or which account will perform it.

**Approved rule and pass condition.** Verify the effective push destination, project, account evidence, branch and expected ref on the executing host before the write. Check how the connection establishes this identity without assuming the Mac’s login carries over. Check the result against the authorized remote. Use a disposable remote with a mismatched push destination, a changed effective account and a moved ref. Withhold only the affected write when identity or target cannot be established. Prefer an already qualified publishing host when the candidate is available there. Keep credentials out of the ledger and workers out of the GitHub API control path.

**IR-04 · Complete scope.** Limit routine pushes to one verified destination and one explicit task-branch update. Test a second push URL after the authorized one and automatic annotated tags separately. Independently verify that no unauthorized publication was attempted and no extra refs changed.

**IR-05 · Owner decision 9b.** Permit an explicit expected-ref lease through the actual update only with independent proof of creation or fast-forward. A lease does not authorize rewriting history. Move the remote after preflight to a different ancestor of the candidate, delete the expected branch, then separately create a branch expected absent. Withhold each stale update and reconcile before proceeding. Also reject a divergent candidate even with a matching lease.

## 3. Three approved v2 deferrals

**Effective for v1.** The Owner deferred these capabilities. The retained controls and safeguards remain required. The revisit criteria are reasons to reconsider the feature in v2, without committing to ship it.

| Deferred capability | Retained in v1 | Cost and reason to revisit |
|---|---|---|
| 1. Defer automatic mid-turn corrections, Q195 and Q197–Q199 | Use Q199’s observation path across adapters. Keep Q194 inspection, Q196 Owner-only interruption for stalls, Q54 and Q61 recovery on completed handoffs, mandatory Desktop steering and Q135–Q136 decision delivery. Preserve Q198’s simple annotation for any applicable Dusk message. | Avoid detecting repeated live failures, targeting a moving turn and recovering an uncertain injection. A loop can occupy a slot longer. Revisit if Q70 shows repeated access failures wasting meaningful time with a known safe correction. |
| 2. Defer the project permission wizard, Q336 and the setup-specific flow in Q339 | Keep individual service commands, the Q332 effective authority view and explicit Q30 project pause and resume. Show that grants can affect open tasks immediately. Keep Q335 and Q337 intact. | Owners may miss a grant during setup. Revisit if onboarding repeatedly leaves routine work waiting for a predictable permission. Avoid a second way to edit the same grants before that need appears. |
| 3. Defer the standing issue-creation grant, Q324 | Keep Q320’s same-task transition. Find an existing issue first. When none exists, request one explicit filing decision. Preserve separate approval for substantive work. | Costs one decision on an occasional transition. Revisit if maintenance frequently becomes substantive and issue filing materially delays work. Avoid automatically creating issues that the Owner subsequently declines. |

**Two implementation suggestions within the approved design**

1. **Q121–Q126, Q295, Q300, Q332 and Q340–Q348.** Use the same committed facts and cutoff for status, reports, explanations and CLI views. Keep published reports immutable and validate the rendered task identities independently. A filtered cleanup view can serve Q300. Avoid separate histories and scheduled jobs for each presentation.
2. **Q47, Q193, Q221–Q226, Q246 and Q254–Q260.** Reuse the scheduler’s existing claims, holds and follow-up checks. Keep one normal open implementation PR per task. The Q259 corrective exception can park the waiting PR and run the fix through ordinary gates. A second scheduler or a general PR dependency language would add complexity. Removing the exception could strand a needed repair.

## 4. Keep the safeguards that address observed failures

| Failure or temptation | Retain in v1 | Evidence of success |
|---|---|---|
| A handoff produces no evidence and the next prompt repeats it | Q54, Q60–Q61, Q69, Q193, Q342–Q347 | Track time to the first changed action separately from time to verified progress. Correct a false no-op when late evidence arrives. Catch eligible work missing from the outbox. |
| A portfolio report combines unrelated work | Q121–Q125, Q256 | Use a known 10-project, 14-task ledger matching the original report’s shape. Require 14 distinct expected task identities, one row per task, all counts, decision links and explicit coverage. Replace one row with a duplicate and require rejection even when totals match. |
| CI, review and merge are treated as the same success | Q104–Q105, Q113–Q120, Q234–Q241, Q243–Q251, Q261–Q277 | Use live GitHub requirements, independently match the reviewed candidate and observe actual post-merge jobs. Test a base change between the last read and merge. Keep an unprotected direct path unavailable. Q246 serializes Dusk alone. Keep required queues Owner-operated. |
| Permission changes or cleanup strand safe work | Q109–Q110, Q288–Q304, Q333–Q335, Q337–Q338 | Revocation creates a hold. Removing an override can expose a broader grant. An MCP error reaches the Owner while safe work continues. Keep required worktree and disposable-output cleanup separate from optional items and protected evidence. |

Preserve **R1–R5** as accepted. Record Full Access discrepancies, ambiguous retries and duplicate effects, delayed restrictions, replies racing bot-thread resolution and known monitoring outages. Report unknowns honestly. A silent service cannot reliably report its own hang. No new isolation layer, exactly-once guarantee or watchdog is assumed.

## 5. Where discovery should stop

The Owner authorized A, B and C to proceed in parallel on December 24, 2026, each in its own dedicated Codex session. Keep each result independent. No authorization to publish or to restart a shared daemon follows from this decision.

1. **A · Mac Desktop.** Use §§5.18 and 5.21 to establish live observation of the same engine-created turn, steering and interruption. Compare turn state with actual process lifetime. Revisit Q162 only with evidence about existing sessions. No shared restart authority exists. Desktop control of remote sessions remains optional.
2. **B · OBIGAMING.** Use native Windows and PowerShell, including G1, G2 discovery under IR-02 and the IR-06 evidence distinction. Test the actual G2 restore with the service. Exercise G3 in ordinary tests and prove G4 on each publishing host before enabling its pushes. Preserve Mac-only scheduling, the provider-independent JSON contract and Q164’s evidence threshold for host software. Across A and B use Q155’s configured selections. Both hosts use `gpt-6-luna`. The Mac also uses OpenCodex with the verified catalog entry for `Deepseek Flash`.
3. **C · The real service path.** Exercise one Swift 6 and TCA decision path with GRDB and a separate worker. Verify all five Q151 crash boundaries, Q152’s actual invocation count, Q153 contention and all three automated Q154 cases at idle and under load. After a lost reply, reuse verified success. In the ambiguous case verify writer exit and current authority, then resume or retry and report any duplicate under R2. A proposed transition cannot dispatch. Only committed intent can be claimed. Recheck authority before sending. Effect cancellation cannot release a surviving writer. Keep SQLite authoritative and avoid another effect runtime. Measure control latency and independent progress under load. If TCA itself fails after isolating I/O, compare the same traces in Swift and GRDB before reconsidering Swift under §6.1.
4. **Before selection.** Map actual evidence and limits to each F01–F12. Retain methods and conclusions under Q141. Keep ordinary integration tests with the service. Leave feature-specific qualification in ADR §9.2. No additional prototype suite is proposed.
5. **Before first live use.** Start with a newly selected task outside Boba’s active queue. Existing tasks stay on their approved process under Q33. For an explicit transfer, reconcile prior writers and withdraw overlapping dispatch authority first. Q168 only guards against duplicate Dusk services. On rollback, pause dispatch and reconcile accepted work before returning ownership. No session importer is needed.

**Decision rule.** Reopen discovery or commission another independent review only when qualification reveals a material constraint, contradicts an approved invariant or requires a substantive change to the execution architecture. Scope the review to that evidence and its consequences.
