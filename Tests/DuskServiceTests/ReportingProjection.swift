import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

private typealias Report = ReportProjection
private typealias F = ReportingFixture
private typealias E = ExpectedReport
private typealias Event = ObligationHistory.Event

/// Translate the synthetic observations only. ExpectedReport supplies the
/// independent inventory and clock answers after projection.
private struct Sample {
    let zone = TimeZone(identifier: F.timeZone)!
    var scope = Report.Coverage(projects: Set(F.projects.keys))
    var prior = Report.Coverage()
    var facts: [Report.TaskID: Report.Facts] = [:]
    var decisions: [String: Report.Decision] = [:]
    var keys: [String: Report.TaskID] = [:]

    init() {
        for item in F.observed {
            let key = Report.TaskID(project: item.project, task: UUID())
            scope.tasks.insert(key)
            keys[item.task] = key
            facts[key] = Report.Facts()
        }
        let lost = F.priorOnly
        let audit = Report.TaskID(project: lost.project, task: UUID())
        keys[lost.task] = audit
        prior.tasks.insert(audit)
        prior.projects.insert(lost.project)
        facts[audit] = .init(lastVerified: lost.lastVerified, next: lost.next, events: [
            "audit": [Event(kind: .lostCoverage, occurred: nil, verified: lost.gapBegan, evidence: lost.next)]
        ])
        for (task, evidence) in F.advancing {
            facts[keys[task]!]?.entered = (.running, evidence.since)
            facts[keys[task]!]?.advancingObligation = "work"
            facts[keys[task]!]?.events["work"] = [
                Event(kind: .progress, occurred: nil, verified: evidence.progress, evidence: evidence.evidence)
            ]
        }
        let ledger = F.ledger
        if ledger.reconciled.contains(ledger.eligible), ledger.repaired < ledger.independentlyVerified {
            facts[keys[ledger.task]!]?.advancingObligation = ledger.eligible
            facts[keys[ledger.task]!]?.events[ledger.eligible] = [
                Event(kind: .progress, occurred: nil, verified: ledger.independentlyVerified, evidence: ledger.progress)
            ]
        }

        for (object, task) in F.aliases { facts[keys[task]!]?.aliases.insert(object) }
        let c = F.closure
        facts[keys[c.task]!]?.changes = [
            .init(kind: .closed(delivered: c.delivered, dispositions: c.dispositions),
                  occurred: c.verified, verified: c.verified, evidence: "Verified closure")
        ]
        let d = F.guide
        facts[keys[d.task]!]?.changes = [
            .init(kind: .closed(delivered: nil, dispositions: []),
                  occurred: d.closed, verified: d.closed, evidence: "Guide closed"),
            .init(kind: .reopened, occurred: d.reopened, verified: d.reopened, evidence: "Guide reopened"),
        ]
        for (task, slot) in F.scheduling { facts[keys[task]!]?.scheduling = slot }
        for (task, activity) in F.accepted {
            facts[keys[task]!]?.constraints = [
                .init(operation: task, order: 0, cause: .waiting(
                    activity: activity, nextCheck: "Check the remote job", resume: "Job finishes",
                    onFailure: "Inspect the failed job"))
            ]
        }
        for (task, obstacle) in F.obstacles {
            facts[keys[task]!]?.constraints = [
                .init(operation: task, order: 0, cause: .blocked(
                    obstacle: obstacle, alternatives: "No other verified input", unblock: "Restore the source"))
            ]
        }
        let choice = F.decision
        var affected: [Report.TaskID: Set<String>] = [:]
        for (task, action) in choice.affected {
            let key = keys[task]!
            affected[key] = [action]
            facts[key]?.constraints = [.init(operation: action, order: 0, cause: .decision(choice.id))]
        }
        decisions[choice.id] = .init(
            revision: choice.revision, evidence: choice.evidence, limit: choice.limit,
            options: choice.options, recommendation: choice.recommendation,
            affected: affected, independent: choice.independent)
    }

    func project(transitions: [Report.Transition] = []) -> Report {
        Report(cutoff: F.cutoff, zone: zone, admitted: scope, prior: prior,
               transitions: transitions, observations: facts, decisions: decisions)
    }
}

@Suite struct ReportingAdmissionSourceBoundaries {
    @Test func aPendingSelectionCanRetainAnEarlierInterruptedListing() throws {
        var local = try AdmissionFixture()
        try local.register()
        try local.select()
        let first = try local.selection
        let issue = try #require(first.observation.issue)
        let earlier = AdmissionFixture.visitBlocker
        let later = AdmissionFixture.amendment(24)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.issue = issue
            partial.issueReadOrder = 120
            partial.blockers[earlier.pending.requirement] = "issue-23"
            partial.failedDetails[earlier.pending.requirement] = (issueID: "issue-23", order: 121)
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(.refresh(.init(selection: first.id))).decide()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.issue = issue
            listing.issueReadOrder = 125
            listing.blockers[later.pending.requirement] = "issue-24"
            progress = listing
            read.prerequisites = first.observation.prerequisites + [later.pending]
            return read
        })
        local.time = 125
        let added = try local.submit(.refresh(.init(selection: first.id)))
        try #require(added.kind == .committed)
        try #require(local.selection.revision == 2)
        guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(reduced)
        try #require(reduced.kind == .refused && saved.interruptedIssues?[first.id] != nil)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == earlier.pending.requirement && !$0.verified
        })
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == later.pending.requirement && !$0.verified
        })
        try #require(saved.holds[first.id.uuidString] == nil)
        let pendingRevision = try local.selection.revision
        local.time = 135
        local.supplyPrerequisites(first.observation.prerequisites + [earlier.verified, later.verified])
        let proved = try local.submit(.refresh(.init(selection: first.id, revision: pendingRevision,
                                                    requirements: [earlier.proof, later.proof])))
        try #require(proved.kind == .committed)
        let admission = try local.allowAdmission()
        try #require(local.submit(.admit(admission)).kind == .committed)
        try local.checkReceiptViews()
    }

    @Test func aLaterReassessmentCanSupersedeAnInterruptedListing() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        local.time = 105
        local.repository = AdmissionFixture.stub(title: "Changed")
        try local.refresh()
        local.time = 110
        local.repository = AdmissionFixture.stub()
        try local.refresh()
        let sourceRevision = try local.selection.revision
        let grant = try local.delegate([AdmissionFixture.item])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.issue = linked
            partial.issueReadOrder = 120
            partial.blockers[blocker.requirement] = "issue-23"
            partial.failedDetails[blocker.requirement] = (issueID: "issue-23", order: 121)
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(local.delegated(grant)).decide()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.issue = try #require(read.issue)
            sample.issueReadOrder = 130
            progress = sample
            return read
        })
        local.time = 125
        try local.refresh()
        try #require(local.selection.revision == sourceRevision)
        let relay = try local.relay(.noImpact)
        try local.fixture.reference.retainTurn(relay.record)
        try #require(local.submit(.recordAssessment(relay)).kind == .committed)
        guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(reduced)
        try #require(reduced.kind == .refused && saved.interruptedIssues?[first.selection] != nil)
        try #require(saved.holds[first.selection.uuidString] == nil)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == blocker.requirement && !$0.verified
        })
        try local.checkReceiptViews()
    }

    @Test func anIndependentDetailCannotListABlockerBeforeItsNativeRead() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let old = AdmissionFixture.amendment(23)
        let later = AdmissionFixture.amendment(24)
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [old.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        local.time = 115
        let normal = AdmissionFixture.stub()
        local.repository = normal
        try local.select(Candidate(item: AdmissionFixture.pull(8).item,
                                   requirements: [later.proof]))
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            let peer = read.target.number == 8
            if peer {
                var detail = ObservationProgress(repository: 99, pullID: read.target.pullID, number: 8)
                detail.issue = linked
                detail.issueReadOrder = 120
                var dependency = ObservationProgress.Dependency(issueID: "issue-24", closed: false)
                dependency.readOrder = 121
                detail.dependencies[later.pending.requirement] = dependency
                progress = detail
            }
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [old.pending]
                                                    + (peer ? [later.pending] : []))
        })
        local.time = 120
        let independent = try local.submit(.refresh(.init(selection: try #require(
            local.records.selections.first { $0.target.number == 8 }).id)))
        let independentEvidence = try local.choiceEvidence(independent)
        try #require(independent.kind == .refused && independentEvidence.nativeBlockers == nil)
        try #require(independentEvidence.observations.first?.prerequisites.contains {
            $0.requirement == later.pending.requirement && !$0.verified
        } == true)
        try #require(local.selection.revision == 2)
        try #require(local.selection.observation.prerequisites.allSatisfy {
            $0.requirement != later.pending.requirement
        })
        local.time = 125
        local.supplyPrerequisites(first.prerequisites + [old.verified])
        let proof = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                    requirements: [old.proof])))
        try #require(proof.kind == .committed)
        try #require(local.selection.revision == 3)
        local.time = 130
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.issue = linked
            listing.issueReadOrder = 130
            listing.blockers[later.pending.requirement] = "issue-24"
            progress = listing
            read.prerequisites = first.prerequisites + [old.verified, later.pending]
            return read
        })
        let listed = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(listed.kind == .committed)
        try #require(local.choiceEvidence(listed).observations.first?.prerequisites.contains {
            $0.requirement == later.pending.requirement && !$0.verified
        } == true)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == later.pending.requirement && !$0.verified
        })
        try local.checkReceiptViews()
    }

    @Test func anInitialVerifiedDeliveryRequiresItsOwnTerms() throws {
        var sourced = try AdmissionFixture()
        try sourced.admitWithDelivery()
        try #require(sourced.selection.observation.prerequisites.first?.verified == true)
        try sourced.checkReceiptViews()

        var unsourced = try AdmissionFixture()
        try unsourced.admitWithDelivery(proofInput: false)
        try #require(unsourced.selection.observation.prerequisites.first?.verified == true)
        #expect(throws: DuskError.incompatible) { try unsourced.checkReceiptViews() }
    }

    @Test func repeatAdmissionCannotVerifyAHeadlessBlocker() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(task.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.observation.prerequisites.last?.verified == false)
        try local.checkReceiptViews()
        local.time = 120
        local.supplyPrerequisites(task.prerequisites + [blocker.verified])
        let admission = try Admission(expected: local.expected, selection: task.selection,
                                      revision: local.selection.revision, grant: task.admissionGrant)
        let repeated = try local.submit(.admit(admission))
        let saved = try local.choiceEvidence(repeated)
        try #require(saved.observations.count == 1)
        try #require(local.selection.observation.prerequisites.last?.verified == true)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func aPreadmissionProofCannotBeBorrowedFromItsFinalCandidate() throws {
        var local = try AdmissionFixture()
        let proof = AdmissionFixture.amendment(22)
        local.supplyPrerequisites([proof.pending])
        try local.register()
        try local.select()
        let selection = try local.selection
        local.supplyPrerequisites([proof.verified])
        let amendment = try local.submit(.refresh(.init(selection: selection.id,
                                                        revision: selection.revision,
                                                        requirements: [proof.proof])))
        try #require(amendment.kind == .committed)
        try #require(local.selection.observation.prerequisites.first?.verified == true)
        let admission = try local.allowAdmission()
        try #require(local.submit(.admit(admission)).kind == .committed)
        try local.checkReceiptViews()
        let altered = Change.refresh(.init(selection: selection.id))
        try local.replaceReceiptCommand(amendment, with: altered)
        try #require(try Wire.encode(local.receiptCommand(amendment)) == Wire.encode(altered))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func aReducedDirectReadMustKeepTheExistingRestriction() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let issue = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.issue = issue
            partial.issueReadOrder = 110
            partial.blockers[blocker.requirement] = "issue-23"
            partial.failedDetails[blocker.requirement] = (issueID: "issue-23", order: 111)
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(.refresh(.init(selection: first.selection))).decide()
        try local.loseSelection(at: 125)
        guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(reduced)
        try #require(reduced.kind == .refused && saved.rechecked.contains(first.selection))
        try #require(saved.interruptedIssues?[first.selection]?.blockers[blocker.requirement] == "issue-23")
        try #require(saved.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.observation.prerequisites.contains { $0.requirement == blocker.requirement })
        try local.checkReceiptViews(lossAt: 125)
        try local.removeHold(reduced, recipient: first.selection, reason: .observation)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 125) }
    }

    @Test func aHeldRecheckCanReopenItsInstalledDelivery() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let existing = first.prerequisites + (101..<(101 + 31 - first.prerequisites.count)).map {
            Check.pendingDelivery("example/review#\($0)", issueID: "issue-\($0)",
                                  reason: "Blocking issue is open.")
        }
        local.time = 110
        local.supplyPrerequisites(existing)
        try local.refresh()
        _ = try local.resumeWithRelatedBlockers(existing, direct: true, lastSlot: true)
        try #require(local.selection.gap == .prerequisiteLimit)
        let proof = AdmissionFixture.visitBlocker
        var checks = try local.selection.observation.prerequisites
        let slot = try #require(checks.firstIndex { $0.requirement == proof.pending.requirement })
        checks[slot] = proof.verified
        local.time = 120
        local.supplyPrerequisites(checks)
        let firstProof = try local.submit(.refresh(.init(selection: first.selection,
                                                         revision: local.selection.revision,
                                                         requirements: [proof.proof])))
        try #require(firstProof.kind == .refused)
        try #require(local.selection.observation.prerequisites[slot].verified)
        #expect(throws: Never.self, "The held installation is reportable") {
            try local.checkReceiptViews()
        }
        checks[slot] = proof.pending
        local.time = 125
        local.supplyPrerequisites(checks)
        let reopened = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(reopened.kind == .refused)
        try #require(local.selection.gap == .prerequisiteLimit)
        let retained = try local.selection.observation.prerequisites[slot]
        try #require(!retained.verified && retained.delivery?.head == AdmissionFixture.head)
        #expect(throws: Never.self, "The ordinary recheck reopens the retained proof") {
            try local.checkReceiptViews()
        }
        checks[slot] = proof.verified
        local.time = 130
        local.supplyPrerequisites(checks)
        let current = try local.selection.revision
        let restored = try local.submit(.refresh(.init(selection: first.selection, revision: current,
                                                       requirements: [proof.proof])))
        try #require(restored.kind == .refused)
        try #require(local.selection.observation.prerequisites[slot].verified)
        #expect(throws: Never.self, "The current proof request restores verification") {
            try local.checkReceiptViews()
        }
    }
}

private extension AdmissionFixture {
    func admitPair() throws -> (ReviewTask, ReviewTask) {
        try admit()
        try select(Candidate(item: "example/review#9", requirements: []))
        let choice = try #require(records.selections.last)
        let scope = AdmissionScope(
            selection: choice.id, revision: choice.revision, head: choice.target.head.commit,
            agreement: Self.agreement)
        let grant = try Permission(expected: expected, scope: scope, validUntil: 500, useLimit: 1)
        let id = UUID()
        try #require(submit(.authorizeAdmission(grant), newID: id).kind == .committed)
        let admission = try Admission(expected: expected, selection: choice.id, revision: choice.revision, grant: id)
        try #require(submit(.admit(admission)).kind == .committed)
        let tasks = try records.tasks
        try #require(tasks.count == 2)
        return (tasks[0], tasks[1])
    }

    /// Check the store on both return paths, including reads of malformed bodies.
    func readReport(previous: ReportingSnapshot? = nil, at time: Date = F.cutoff) throws -> ReportingSnapshot {
        let bytes = try Data(contentsOf: fixture.file)
        let writes = try portfolio.database.read { $0.totalChangesCount }
        let priorIDs = previous?.report.rows.map(\.id)
        defer {
            #expect((try? Data(contentsOf: fixture.file)) == bytes)
            #expect((try? portfolio.database.read { $0.totalChangesCount }) == writes)
            #expect(previous?.report.rows.map(\.id) == priorIDs)
        }
        return try portfolio.reportingSnapshot(now: { time }, zone: TimeZone(identifier: F.timeZone)!,
                                               previous: previous)
    }
}

private func taskBody(_ task: ReviewTask, copying fields: [String], from other: ReviewTask) throws -> Data {
    func document(_ value: ReviewTask) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Wire.encode(value)) as? [String: Any])
    }
    var body = try document(task)
    let source = try document(other)
    for field in fields {
        try #require(source.keys.contains(field))
        body[field] = source[field]
    }
    return try JSONSerialization.data(withJSONObject: body)
}

private extension Database {
    func changeOneRow(_ sql: String, arguments: StatementArguments = []) throws {
        try execute(sql: sql, arguments: arguments)
        try #require(changesCount == 1)
    }
}

@Suite struct ReportingProjection {
    @Test func swappedTaskIDsAndSelectionBindingsAreRejected() throws {
        let fixture = try AdmissionFixture()
        let (a, b) = try fixture.admitPair()
        let original = try fixture.readReport()
        #expect(Set(original.report.rows.map(\.id.task)) == [a.id, b.id])
        #expect(original.report.rows.count == 2)
        #expect(original.report.unverified == 2)

        // Moving the target with the selection keeps the decoded review internally consistent.
        for fields in [["id"], ["selection"], ["selection", "target"]] {
            try fixture.portfolio.database.write { db in
                try db.changeOneRow("UPDATE tasks SET body=? WHERE id=?",
                                arguments: [try taskBody(a, copying: fields, from: b), a.id.uuidString])
                try db.changeOneRow("UPDATE tasks SET body=? WHERE id=?",
                                arguments: [try taskBody(b, copying: fields, from: a), b.id.uuidString])
            }
            #expect(throws: DuskError.incompatible, "Swapped \(fields)") { _ = try fixture.readReport() }
        }
    }

    @Test func completeBodiesMustMatchTheirOwnRows() throws {
        for table in ["tasks", "selections"] {
            let fixture = try AdmissionFixture()
            _ = try fixture.admitPair()
            try fixture.portfolio.database.write { db in
                let rows = try Row.fetchAll(db, sql: "SELECT id, body FROM \(table) ORDER BY rowid")
                try #require(rows.count == 2)
                for (row, other) in zip(rows, rows.reversed()) {
                    let id: String = row["id"]
                    let body: Data = other["body"]
                    try db.changeOneRow("UPDATE \(table) SET body=? WHERE id=?", arguments: [body, id])
                }
            }
            #expect(throws: DuskError.incompatible, "Swapped \(table)") { _ = try fixture.readReport() }
        }
    }

    @Test func aliasesCannotMoveBetweenAdmissionsInTheSameProject() throws {
        for object in ["issue:issue-17", "pull:pull-7"] {
            let fixture = try AdmissionFixture()
            let (a, b) = try fixture.admitPair()
            let previous = try fixture.readReport()
            #expect(previous.report.resolve(object, project: "review")?.task == a.id)
            try fixture.portfolio.database.write { db in
                try db.changeOneRow(
                    "UPDATE aliases SET selection=? WHERE project='review' AND object=? AND selection=?",
                    arguments: [b.selection.uuidString, object, a.selection.uuidString])
            }
            #expect(throws: DuskError.incompatible, "Reassigned \(object)") {
                _ = try fixture.readReport(previous: previous)
            }
            #expect(previous.report.resolve(object, project: "review")?.task == a.id)
        }
    }

    @Test func admittedAndPendingSelectionsRequireTheirExactAliases() throws {
        for change in [
            "DELETE FROM aliases WHERE object='issue:issue-17'",
            "DELETE FROM aliases WHERE object='pull:pull-9'",
            "INSERT INTO aliases SELECT project, 'issue:extra', id FROM selections WHERE object='pull-7'",
        ] {
            let fixture = try AdmissionFixture()
            try fixture.admit()
            try fixture.select(Candidate(item: "example/review#9", requirements: []))
            let previous = try fixture.readReport()
            #expect(previous.report.rows.count == 1)
            #expect(previous.report.resolve("pull:pull-9", project: "review") == nil)
            try fixture.portfolio.database.write { db in try db.changeOneRow(change) }
            #expect(throws: DuskError.incompatible, "\(change)") { _ = try fixture.readReport(previous: previous) }
        }
    }

    @Test func malformedOrDuplicateAdmissionsFailEvenWithPendingSelections() throws {
        for change in [
            "UPDATE projects SET repository=100",
            "INSERT INTO projects SELECT 'other', 100, body FROM projects",
            "UPDATE selections SET object='other' WHERE object='pull-9'",
            "UPDATE selections SET body=(SELECT body FROM selections WHERE object='pull-7') WHERE object='pull-9'",
            "UPDATE tasks SET body=x'80'",
            "UPDATE evidence SET body=x'80' WHERE revision=(SELECT MAX(revision) FROM evidence)",
        ] {
            let fixture = try AdmissionFixture()
            try fixture.admit()
            try fixture.select(Candidate(item: "example/review#9", requirements: []))
            try fixture.portfolio.database.write { db in try db.changeOneRow(change) }
            #expect(throws: DuskError.incompatible, "\(change)") { _ = try fixture.readReport() }
        }
    }

    @Test func previousCoverageCannotHideASubstitutedAdmission() throws {
        let fixture = try AdmissionFixture()
        let (a, b) = try fixture.admitPair()
        let previous = try fixture.readReport()
        try fixture.portfolio.database.write { db in
            try db.changeOneRow("DELETE FROM obligations WHERE task=?", arguments: [b.id.uuidString])
            try db.changeOneRow("DELETE FROM tasks WHERE id=?", arguments: [b.id.uuidString])
        }
        let current = try fixture.readReport(previous: previous)
        #expect(current.reviews.map(\.task.id) == [a.id])
        #expect(current.pending.map(\.selection.id) == [b.selection])
        #expect(current.report.resolve("pull:pull-7", project: "review")?.task == a.id)
        #expect(current.report.resolve("issue:issue-19", project: "review") == nil)
        #expect(current.report.rows.count == 2)
        #expect(current.report.rows.filter { $0.id.task == b.id }.map(\.state) == [.unverified])
        #expect(current.report.provisional)
        #expect(previous.reviews.map(\.task.id) == [a.id, b.id])
        #expect(previous.pending.isEmpty)

        // Both IDs would still appear if history filled in the missing current task.
        try fixture.portfolio.database.write { db in
            try db.changeOneRow("UPDATE tasks SET body=? WHERE id=?",
                            arguments: [try taskBody(a, copying: ["id"], from: b), a.id.uuidString])
        }
        #expect(throws: DuskError.incompatible) { _ = try fixture.readReport(previous: previous) }
    }

    @Test func previousCoverageRejectsAnotherHistoryOrALaterRevisionOrTime() throws {
        let fixture = try AdmissionFixture()
        try fixture.admit()
        let previous = try fixture.readReport()
        let other = try AdmissionFixture()
        #expect(throws: DuskError.wrongHistory) { _ = try other.readReport(previous: previous) }
        #expect(throws: DuskError.stale) { _ = try fixture.readReport(previous: previous, at: F.at(10)) }
        try fixture.portfolio.database.write { db in
            try db.changeOneRow("UPDATE portfolio SET revision=revision-1 WHERE singleton=1")
        }
        #expect(throws: DuskError.stale) { _ = try fixture.readReport(previous: previous) }
    }

    @Test func everyCurrentReviewIsRequiredEvenWhenHistoryCoversBothTasks() throws {
        let fixture = try AdmissionFixture()
        let (a, b) = try fixture.admitPair()
        let previous = try fixture.readReport()
        let expected: Set<Report.TaskID> = [.init(project: "review", task: a.id), .init(project: "review", task: b.id)]
        #expect(previous.coverage.projects == ["review"])
        #expect(previous.coverage.tasks == expected)

        let inventory = try fixture.portfolio.database.read { db in
            try AdmissionInventory(db, records: Records(db))
        }
        let first = try #require(previous.reviews.first)
        let observations = try inventory.observations(for: previous.reviews.reversed())
        #expect(Set(observations.keys) == expected)
        #expect(throws: DuskError.incompatible) { _ = try inventory.observations(for: [first]) }
        #expect(throws: DuskError.incompatible) { _ = try inventory.observations(for: [first, first]) }
        #expect(previous.coverage.tasks == expected)
    }

    @Test func projectionMustIncludeEachTaskAndEmptyProjectExactlyOnce() throws {
        let sample = Sample()
        let expected = try E.rows.map { row in
            let key = try #require(sample.keys[row.task])
            return Report.TaskID(project: row.project, task: key.task)
        }
        let inventory = Report.Coverage(projects: Set(E.projects), tasks: Set(expected))
        let report = sample.project()
        let ids = report.rows.map(\.id)
        try inventory.validate(projects: report.projects, tasks: ids)

        let a = try #require(sample.keys["A"])
        let b = try #require(sample.keys["B"])
        let moved = Report.TaskID(project: "P02", task: b.task)
        for tasks in [ids.map { $0 == b ? a : $0 }, ids + [a], ids.filter { $0 != b },
                      ids.map { $0 == b ? moved : $0 }] {
            #expect(throws: DuskError.incompatible) {
                try inventory.validate(projects: report.projects, tasks: tasks)
            }
        }
        let withoutJade = report.projects.subtracting(["P10"])
        #expect(throws: DuskError.incompatible) { try inventory.validate(projects: withoutJade, tasks: ids) }
        #expect(throws: DuskError.incompatible) { try inventory.validate(projects: E.projects + ["P10"], tasks: ids) }
    }

    @Test func committedCutoff() throws {
        let fixture = try AdmissionFixture()
        try fixture.admit()
        let assignment = try fixture.submit(fixture.assignment())
        #expect(assignment.kind == .committed)
        try fixture.select(Candidate(item: "example/review#9", requirements: []))
        let before = try fixture.records
        let portfolio = fixture.portfolio
        var reads = 0
        let snapshot = try portfolio.reportingSnapshot(now: {
            reads += 1
            return F.cutoff
        }, zone: TimeZone(identifier: F.timeZone)!)
        #expect(reads == 1)
        #expect(snapshot.history == before.history)
        #expect(snapshot.revision == before.revision)
        #expect(snapshot.report.cutoff == F.cutoff)
        #expect(snapshot.report.zone.identifier == F.timeZone)
        #expect(snapshot.dispatchPaused == before.paused)
        #expect(snapshot.pending.count == 1)
        #expect(snapshot.report.rows.count == 1)
        let row = try #require(snapshot.report.rows.first)
        #expect(row.id.task == before.tasks.first?.id)
        #expect(row.state == .unverified)
        #expect(row.age == nil)
        #expect(row.facts.advancingObligation == nil)
        #expect(row.facts.changes.isEmpty)
        #expect(snapshot.report.resolve("issue:issue-17", project: "review") == row.id)
        #expect(snapshot.report.resolve("pull:pull-7", project: "review") == row.id)
        #expect(snapshot.report.resolve("pull:pull-9", project: "review") == nil)
        let review = try #require(snapshot.reviews.first)
        #expect(review.intents.count == 1)
        #expect(review.obligations == before.obligations)
        #expect(review.assessments == before.assessments)
        #expect(snapshot.evidence.contains { $0.task == row.id.task })
        #expect(snapshot.evidence.contains { $0.request == assignment.requestID && $0.revision == assignment.revision })
        #expect(try fixture.records == before)
    }

    @Test func independentInventory() throws {
        let sample = Sample()
        let report = sample.project()
        #expect(report.projects.sorted() == E.projects)
        #expect(report.rows.count == 14)
        #expect(report.counts.count == 7)
        #expect(report.unverified == E.unverified)
        #expect(report.provisional == E.provisional)
        for (state, count) in E.counts {
            let key = try #require(Report.State(rawValue: state.rawValue))
            #expect(report.counts[key] == count)
        }
        let labels = Dictionary(uniqueKeysWithValues: sample.keys.map { ($0.value, $0.key) })
        let actual = try report.rows.map { row in
            let task = try #require(labels[row.id])
            let state = try #require(E.State(rawValue: row.state.rawValue))
            #expect(row.decisions.count <= 1)
            var closed: Date?
            var reopened: Date?
            for change in row.facts.changes {
                switch change.kind {
                case .closed: closed = change.occurred
                case .reopened: reopened = change.occurred
                }
            }
            return E.Row(row.id.project, task, state, decision: row.decisions.first,
                         closed: closed, reopened: reopened)
        }
        let expected = Dictionary(grouping: E.rows, by: { $0 }).mapValues(\.count)
        #expect(Dictionary(grouping: actual, by: { $0 }).mapValues(\.count) == expected)
        #expect(report.resolve("issue/17", project: "P02") == sample.keys["C"])
        #expect(report.resolve("pull/7", project: "P02") == sample.keys["C"])
        #expect(report.resolve("issue/17", project: "P01") == nil)
        #expect(report.decisions.count == 1)
        let decision = try #require(report.decisions["DEC-01"])
        #expect(decision.revision == 2)
        #expect(decision.affected.count == 3)
        #expect(decision.options == F.decision.options)
        #expect(decision.limit == F.decision.limit)
        #expect(decision.independent == F.decision.independent)
        let a = try #require(report.rows.first { $0.id == sample.keys["A"] })
        let n = try #require(report.rows.first { $0.id == sample.keys["N"] })
        #expect(a.age == Double(E.agesInMinutes.stateA * 60))
        #expect(a.obligations["work"]?.progress?.elapsed == Double(E.agesInMinutes.progressA * 60))
        #expect(n.obligations["audit"]?.gap?.elapsed == Double(E.agesInMinutes.gapN * 60))
        #expect(n.facts.lastVerified == F.priorOnly.lastVerified)
    }

    @Test func simultaneousSuccessionsRetireOnlyFinishedPredecessors() throws {
        let a = Report.TaskID(project: "P01", task: UUID())
        let b = Report.TaskID(project: "P01", task: UUID())
        let c = Report.TaskID(project: "P01", task: UUID())
        let first = Report.Transition(predecessor: a, successors: [b], reason: "Transfer",
                                      evidence: "First handoff", remainingObligations: [], verified: F.at(11))
        let future = Report.Transition(predecessor: c, successors: [], reason: "Retired",
                                       evidence: "Final delivery", remainingObligations: [], verified: F.at(13))
        for remaining in [[], ["Review"]] {
            let second = Report.Transition(predecessor: b, successors: [c], reason: "Transfer",
                                           evidence: "Second handoff", remainingObligations: remaining, verified: F.at(11))
            for changes in [[first, second], [second, first]] {
                let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!,
                                    admitted: .init(projects: ["P01"], tasks: [a]),
                                    transitions: changes + [future], observations: [:])
                let expected: Set<Report.TaskID> = remaining.isEmpty ? [c] : [b, c]
                #expect(Set(report.rows.map(\.id)) == expected)
                #expect(report.rows.count == expected.count)
                let inventory = Report.Coverage(projects: ["P01"], tasks: expected)
                try inventory.validate(projects: report.projects, tasks: report.rows.map(\.id))
                #expect(report.transitions.map(\.predecessor) == changes.map(\.predecessor))
                #expect(report.transitions.map(\.successors) == changes.map(\.successors))
            }
        }
    }

    @Test func transitionAloneIdentifiesAPredecessorWithWorkLeft() throws {
        let a = Report.TaskID(project: "P01", task: UUID())
        let b = Report.TaskID(project: "P01", task: UUID())
        func project(remaining: [String]) -> Report {
            let change = Report.Transition(predecessor: a, successors: [b], reason: "Transfer",
                                           evidence: "Verified handoff", remainingObligations: remaining,
                                           verified: F.at(11))
            return Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!, admitted: .init(),
                          transitions: [change], observations: [:])
        }

        let retained = project(remaining: ["Review"])
        #expect(retained.rows.first { $0.id == a }?.state == .unverified)
        #expect(retained.rows.contains { $0.id == b })
        #expect(retained.unverified == 2)
        #expect(retained.transitions.first?.remainingObligations == ["Review"])
        let retired = project(remaining: [])
        #expect(retired.rows.map(\.id) == [b])
        #expect(retired.transitions.first?.predecessor == a)
        try Report.Coverage(projects: ["P01"], tasks: [a, b])
            .validate(projects: retained.projects, tasks: retained.rows.map(\.id))
        try Report.Coverage(projects: ["P01"], tasks: [b])
            .validate(projects: retired.projects, tasks: retired.rows.map(\.id))
    }

    @Test func latestAssessmentDeterminesWhetherAPredecessorRetires() throws {
        let sample = Sample()
        let a = try #require(sample.keys["A"])
        let b = try #require(sample.keys["B"])
        let transfer = Report.Transition(predecessor: a, successors: [b], reason: "Transfer",
                                         evidence: "Handoff", remainingObligations: [], verified: F.at(9))
        let correction = Report.Transition(predecessor: a, successors: [b], reason: "Review still required",
                                           evidence: "Corrected handoff", remainingObligations: ["Review"],
                                           verified: F.at(11))
        let completion = Report.Transition(predecessor: a, successors: [b], reason: "Review complete",
                                           evidence: "Review receipt", remainingObligations: [], verified: F.at(12, 1))
        for changes in [[transfer, correction], [correction, transfer]] {
            func project(at cutoff: Date) -> Report {
                Report(cutoff: cutoff, zone: sample.zone, admitted: .init(projects: [a.project], tasks: [a]),
                       transitions: changes + [completion], observations: sample.facts)
            }
            let current = project(at: F.cutoff)
            #expect(current.rows.filter { $0.id == a }.map(\.state) == [.running])
            #expect(current.rows.filter { $0.id == b }.count == 1)
            #expect(current.transitions.map(\.evidence) == changes.map(\.evidence))
            let finished = project(at: completion.verified)
            #expect(finished.rows.map(\.id) == [b])
            #expect(finished.transitions.count == 3)
        }
    }

    @Test func conflictingRetirementEvidenceMakesOnlyThePredecessorUnverified() throws {
        let sample = Sample()
        let a = try #require(sample.keys["A"])
        let b = try #require(sample.keys["B"])
        func assessment(_ remaining: [String]) -> Report.Transition {
            .init(predecessor: a, successors: [b], reason: "Transfer", evidence: "Handoff",
                  remainingObligations: remaining, verified: F.at(11))
        }
        func project(_ changes: [Report.Transition]) -> Report {
            Report(cutoff: F.cutoff, zone: sample.zone, admitted: .init(projects: [a.project]),
                   transitions: changes, observations: sample.facts)
        }
        let retired = assessment([])
        let retained = assessment(["Review"])
        let consistent = project([retained, retained])
        #expect(consistent.counts[.running] == 2)
        #expect(!consistent.provisional)
        #expect(project([retired, retired]).rows.map(\.id) == [b])
        for changes in [[retired, retained], [retained, retired]] {
            let report = project(changes)
            #expect(report.rows.filter { $0.id == a }.map(\.state) == [.unverified])
            #expect(report.rows.first { $0.id == b }?.state == .running)
            #expect(report.unverified == 1)
            #expect(report.provisional)
        }
    }

    @Test func oneDecisionControlsTwoOperations() throws {
        let id = Report.TaskID(project: "P03", task: UUID())
        let decision = Report.Decision(
            revision: 1, evidence: "Both steps need input 8", limit: "Owner approves reuse",
            options: ["Reuse", "Collect new input"], recommendation: "Collect new input",
            affected: [id: ["Capture", "Validate"]], independent: "Encoding can continue")
        let operations = ["Capture", "Validate"]
        let constraints = operations.map { Report.Constraint(operation: $0, order: 0, cause: .decision("reuse")) }
        let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!,
                            admitted: .init(projects: [id.project], tasks: [id]),
                            observations: [id: .init(constraints: constraints)], decisions: ["reuse": decision])
        let row = try #require(report.rows.first)
        #expect(row.state == .decision)
        #expect(row.facts.constraints.map(\.operation) == operations)
        #expect(row.decisions == ["reuse"])
        #expect(report.counts[.decision] == 1)
        #expect(report.decisions.count == 1)
        let unrelated = Report.Constraint(operation: "Capture metadata", order: 0, cause: .decision("reuse"))
        #expect(unrelated.state(for: id, decisions: report.decisions) == .unverified)
    }

    @Test func stateAgeStartsAtTheLatestSupportedOccurrence() {
        let earlier = Event(kind: .enteredState, occurred: F.at(9), verified: F.at(11, 30), evidence: "First start")
        let later = Event(kind: .enteredState, occurred: F.at(11), verified: F.at(11, 1), evidence: "Resumed")
        let future = Event(kind: .enteredState, occurred: F.at(11, 45), verified: F.at(12, 1), evidence: "Late")
        for entries in [[earlier, later], [later, earlier]] {
            let history = ObligationHistory(events: entries + [future], at: F.cutoff)
            #expect(history.state?.elapsed == TimeInterval(60 * 60))
        }
        for occurrence in [nil, F.at(11, 1)] {
            let unsupported = Event(kind: .enteredState, occurred: occurrence, verified: F.at(11), evidence: "Start")
            #expect(ObligationHistory(events: [unsupported], at: F.cutoff).state == nil)
        }
    }

    @Test func reopeningInterruptsTimeInTheSameState() throws {
        var sample = Sample()
        let id = try #require(sample.keys["D"])
        sample.facts[id]?.entered = (.queued, F.at(9))
        let report = sample.project()
        let rows = report.rows.filter { $0.id == id }
        #expect(rows.count == 1)
        let guide = try #require(rows.first)
        #expect(guide.state == .queued)
        #expect(guide.facts.changes.map(\.occurred) == [F.at(9, 10), F.at(10, 15)])
        #expect(guide.facts.entered == nil)
        #expect(guide.age == nil)
        let closed = try #require(report.rows.first { $0.id == sample.keys["C"] })
        #expect(closed.state == .closed)
        #expect(closed.age == TimeInterval(3 * 3600))
        sample.facts[id]?.entered = (.queued, F.at(10, 30))
        #expect(sample.project().rows.first { $0.id == id }?.age == TimeInterval(90 * 60))
    }

    private func lifecycleReport(
        _ changes: [Report.Change], entered: (state: Report.State, at: Date)? = nil
    ) -> Report {
        let id = Report.TaskID(project: "P01", task: UUID())
        let facts = Report.Facts(changes: changes, scheduling: "Next review slot", entered: entered)
        return Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!,
                      admitted: .init(projects: [id.project], tasks: [id]), observations: [id: facts])
    }

    @Test func simultaneousClosureAndReopeningNeedALaterChange() throws {
        let proof = Report.Change.Kind.closed(delivered: F.at(11), dispositions: F.closure.dispositions)
        let closed = Report.Change(kind: proof, occurred: F.at(11), verified: F.at(11), evidence: "Completed")
        let resumed = Report.Change(kind: .reopened, occurred: F.at(11, 30), verified: F.at(11, 30), evidence: "Resumed")
        let confirmed = Report.Change(kind: proof, occurred: F.at(11, 30), verified: F.at(11, 30), evidence: "Confirmed")

        for verified in [F.at(11), F.at(11, 45)] {
            let reopened = Report.Change(kind: .reopened, occurred: F.at(11), verified: verified, evidence: "Reopened")
            for pair in [[closed, reopened], [reopened, closed]] {
                let report = lifecycleReport(pair, entered: (.unverified, F.at(11, 15)))
                #expect(report.rows.count == 1)
                let row = try #require(report.rows.first)
                #expect(row.state == .unverified)
                #expect(row.age == nil)
                #expect(report.unverified == 1)
                #expect(report.provisional)
                #expect(row.facts.changes.map(\.evidence).sorted() == ["Completed", "Reopened"])
                #expect(row.facts.changes.map(\.verified).sorted() == [F.at(11), verified])

                let open = try #require(lifecycleReport([resumed] + pair).rows.first)
                #expect(open.state == .queued)
                #expect(open.facts.changes.map(\.evidence).sorted() == ["Completed", "Reopened", "Resumed"])
                let settled = try #require(lifecycleReport([confirmed] + pair).rows.first)
                #expect(settled.state == .closed)
                #expect(settled.age == nil)
                #expect(settled.facts.changes.map(\.evidence).sorted() == ["Completed", "Confirmed", "Reopened"])
            }
        }
    }

    @Test func closureAgeSurvivesConfirmationAndRestartsAfterReopening() throws {
        let proof = Report.Change.Kind.closed(delivered: F.at(11), dispositions: F.closure.dispositions)
        let first = Report.Change(kind: proof, occurred: F.at(11), verified: F.at(11), evidence: "Completed")
        let confirmed = Report.Change(kind: proof, occurred: F.at(11, 30), verified: F.at(11, 30), evidence: "Confirmed")
        for changes in [[first, confirmed], [confirmed, first]] {
            let row = try #require(lifecycleReport(changes).rows.first)
            #expect(row.state == .closed)
            #expect(row.age == TimeInterval(3600))
            #expect(row.facts.changes.map(\.occurred) == [F.at(11), F.at(11, 30)])
        }

        let reopened = Report.Change(kind: .reopened, occurred: F.at(11, 35), verified: F.at(11, 55), evidence: "Reopened")
        let final = Report.Change(kind: .closed(delivered: F.at(11, 40), dispositions: F.closure.dispositions),
                                  occurred: F.at(11, 45), verified: F.at(11, 45), evidence: "Delivered again")
        let row = try #require(lifecycleReport([final, confirmed, reopened, first]).rows.first)
        #expect(row.state == .closed)
        #expect(row.age == TimeInterval(900))
        #expect(row.facts.changes.map(\.occurred) == [F.at(11), F.at(11, 30), F.at(11, 35), F.at(11, 45)])
    }

    @Test func onlyCompleteClosureProofCanEstablishStateAndAge() throws {
        let proof = Report.Change.Kind.closed(delivered: F.at(10), dispositions: F.closure.dispositions)
        let first = Report.Change(kind: proof, occurred: F.at(10), verified: F.at(10), evidence: "Delivered")
        let last = Report.Change(kind: proof, occurred: F.at(11, 30), verified: F.at(11, 30), evidence: "Confirmed")
        let incomplete: [Report.Change.Kind] = [
            .closed(delivered: nil, dispositions: F.closure.dispositions),
            .closed(delivered: F.at(11, 1), dispositions: F.closure.dispositions),
            .closed(delivered: F.at(10), dispositions: []),
            .closed(delivered: F.at(10), dispositions: ["Removed", " "]),
        ]
        for kind in incomplete {
            let change = Report.Change(kind: kind, occurred: F.at(11), verified: F.at(11, 5), evidence: "Partial")
            let current = try #require(lifecycleReport([change, last]).rows.first)
            #expect(current.state == .closed)
            #expect(current.age == TimeInterval(1800))
            #expect(current.facts.changes.map(\.evidence) == ["Partial", "Confirmed"])
            let invalid = try #require(lifecycleReport([first, change]).rows.first)
            #expect(invalid.state == .unverified)
            #expect(invalid.age == nil)
            #expect(invalid.facts.changes.map(\.evidence) == ["Delivered", "Partial"])
        }
        let impossible = Report.Change(kind: proof, occurred: F.at(11), verified: F.at(10), evidence: "Clock error")
        let future = Report.Change(kind: .reopened, occurred: F.at(11, 45), verified: F.at(12, 1), evidence: "Late")
        let row = try #require(lifecycleReport([impossible, last, future]).rows.first)
        #expect(row.state == .closed)
        #expect(row.age == TimeInterval(1800))
        #expect(row.facts.changes.map(\.evidence) == ["Confirmed"])
    }

    private func expectClosureHistory(
        _ changes: [Report.Change], state: Report.State, age: TimeInterval?,
        unverifiedAt: Date? = nil, disputed: Bool = false
    ) throws {
        let id = Report.TaskID(project: "P01", task: UUID())
        let progress = Event(kind: .progress, occurred: nil, verified: F.at(10), evidence: "Review advanced")
        let gap = Event(kind: .lostCoverage, occurred: nil, verified: F.at(10, 30), evidence: "Monitor offline")
        for order in [changes, Array(changes.reversed())] {
            let facts = Report.Facts(changes: order, scheduling: "Next review slot",
                                     entered: unverifiedAt.map { (.unverified, $0) }, events: ["review": [progress, gap]])
            let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!,
                                admitted: .init(projects: [id.project], tasks: [id]), observations: [id: facts])
            #expect(report.rows.map(\.id) == [id])
            let row = try #require(report.rows.first)
            let evidence = order.map(\.evidence)
            #expect(row.facts.changes.map(\.evidence).sorted() == evidence.sorted())
            #expect(row.state == state, "\(evidence)")
            #expect(row.age == age, "\(evidence)")
            #expect((row.facts.conflict != nil) == disputed, "\(evidence)")
            #expect(row.obligations["review"]?.progress?.elapsed == TimeInterval(7200))
            #expect(row.obligations["review"]?.gap?.elapsed == TimeInterval(5400))
        }
    }

    @Test func compatibleFragmentsPreserveIndependentClosureProof() throws {
        let proof = Report.Change.Kind.closed(delivered: F.at(11), dispositions: F.closure.dispositions)
        let closed = Report.Change(kind: proof, occurred: F.at(11), verified: F.at(11), evidence: "Complete")
        let confirmed = Report.Change(kind: proof, occurred: F.at(11, 30), verified: F.cutoff, evidence: "Confirmed")
        let missingDelivery = Report.Change(kind: .closed(delivered: nil, dispositions: F.closure.dispositions),
                                            occurred: F.at(11), verified: F.at(11, 10), evidence: "Dispositions only")
        let missingDispositions = Report.Change(kind: .closed(delivered: F.at(11), dispositions: []),
                                                occurred: F.at(11), verified: F.at(11, 20), evidence: "Delivery only")
        let impossible = Report.Change(kind: .closed(delivered: F.at(11, 1), dispositions: F.closure.dispositions),
                                       occurred: F.at(11), verified: F.cutoff, evidence: "Delivered after closure")
        for fragment in [missingDelivery, missingDispositions] {
            try expectClosureHistory([closed, fragment], state: .closed, age: 3600)
            try expectClosureHistory([closed, fragment, confirmed], state: .closed, age: 3600)
        }
        try expectClosureHistory([missingDelivery, missingDispositions], state: .unverified, age: nil)
        try expectClosureHistory([closed, impossible], state: .unverified, age: nil)
        try expectClosureHistory([closed, impossible, confirmed], state: .closed, age: 1800)
    }

    @Test func partialClosuresCannotResolveAReopeningConflict() throws {
        let proof = Report.Change.Kind.closed(delivered: F.at(11), dispositions: F.closure.dispositions)
        let closed = Report.Change(kind: proof, occurred: F.at(11), verified: F.at(11), evidence: "Complete")
        let reopened = Report.Change(kind: .reopened, occurred: F.at(11), verified: F.at(11, 20), evidence: "Reopened")
        let partial = Report.Change(kind: .closed(delivered: nil, dispositions: F.closure.dispositions),
                                    occurred: F.at(11, 10), verified: F.at(11, 10), evidence: "Partial")
        let confirmed = Report.Change(kind: proof, occurred: F.at(11, 30), verified: F.cutoff, evidence: "Confirmed")
        let resumed = Report.Change(kind: .reopened, occurred: F.at(11, 30), verified: F.at(11, 35), evidence: "Resumed")
        let final = Report.Change(kind: .closed(delivered: F.at(11, 45), dispositions: F.closure.dispositions),
                                  occurred: F.at(11, 45), verified: F.cutoff, evidence: "Completed again")
        let history = [closed, reopened, partial]
        try expectClosureHistory(history, state: .unverified, age: nil, unverifiedAt: F.at(11, 15), disputed: true)
        try expectClosureHistory(history + [confirmed], state: .closed, age: nil)
        try expectClosureHistory(history + [resumed], state: .queued, age: nil)
        try expectClosureHistory(history + [resumed, final], state: .closed, age: 900)
        try expectClosureHistory([closed, partial], state: .unverified, age: nil)
        try expectClosureHistory([partial], state: .unverified, age: 2700, unverifiedAt: F.at(11, 15))
        try expectClosureHistory([partial, confirmed], state: .closed, age: 1800)
    }

    @Test func aliasCollisionsAffectOnlyTasksInTheSameProject() throws {
        var sample = Sample()
        let a = try #require(sample.keys["A"])
        let c = try #require(sample.keys["C"])
        let d = try #require(sample.keys["D"])
        let alias = "issue/17"
        sample.facts[a]?.aliases.insert(alias)
        let distinct = sample.project()
        #expect(distinct.resolve(alias, project: a.project) == a)
        #expect(distinct.resolve(alias, project: c.project) == c)

        sample.facts[d]?.aliases.insert(alias)
        let collision = sample.project()
        #expect(collision.resolve(alias, project: a.project) == a)
        #expect(collision.resolve(alias, project: c.project) == nil)
        #expect(collision.rows.first { $0.id == a }?.state == .running)
        #expect(collision.rows.first { $0.id == c }?.state == .unverified)
        #expect(collision.rows.first { $0.id == d }?.state == .unverified)
        #expect(collision.unverified == E.unverified + 2)
    }

    @Test func independentObligationClocks() throws {
        typealias Check = ObligationHistory.Check
        let progress = Event(kind: .progress, occurred: nil, verified: F.lastProgress, evidence: "Batch")
        let gap = Event(kind: .lostCoverage, occurred: nil, verified: F.gapDetected, evidence: "Missing read")
        for boundary in E.boundaries {
            let work = ObligationHistory(events: [progress], at: boundary.nonProgress)
            let missing = ObligationHistory(events: [gap], at: boundary.gap)
            let checks: [Check]
            switch boundary.due {
            case nil: checks = []
            case .verifyCause: checks = [.verifyCause]
            case .reassessHealthAndAlternatives: checks = [.reassessHealthAndAlternatives]
            case .correctOrJustify: checks = [.correctOrJustify]
            case .reassessHourly: checks = [.reassessHourly]
            }
            for (interval, isGap) in [(work.progress, false), (missing.gap, true)] {
                let span = try #require(interval)
                #expect(span.elapsed == Double(boundary.elapsed))
                #expect(span.checks(after: span.end.addingTimeInterval(-1), gap: isGap) == checks)
            }
        }
        let immediate = ObligationHistory(events: [gap], at: F.gapDetected)
        #expect(immediate.gap?.checks(after: nil, gap: true) == [.investigateGap])
        let late = ObligationHistory(events: [progress, gap], at: F.at(11))
        #expect(late.progress?.checks(after: nil, gap: false) == [
            .verifyCause, .reassessHealthAndAlternatives, .correctOrJustify, .reassessHourly
        ])
        #expect(late.gap?.elapsed == 12_600)
    }

    @Test func contradictoryRestorationCannotClearAVerifiedGap() throws {
        let loss = Event(kind: .lostCoverage, occurred: F.at(11), verified: F.at(11, 2), evidence: "Offline")
        for verified in [F.at(10, 30), F.at(11, 15)] {
            let restoration = Event(kind: .restoredCoverage, occurred: F.at(11, 30), verified: verified,
                                    evidence: "Connection report")
            for events in [[loss, restoration], [restoration, loss]] {
                var sample = Sample()
                let id = try #require(sample.keys["A"])
                sample.facts[id]?.events["work"]?.append(contentsOf: events)
                let row = try #require(sample.project().rows.first { $0.id == id })
                let history = try #require(row.obligations["work"])
                #expect(row.state == .unverified)
                #expect(history.gap?.elapsed == TimeInterval(3600))
                #expect(history.gap?.checks(after: F.at(11), gap: true) == [.verifyCause])
                #expect(history.progress?.elapsed == TimeInterval(300))
            }
        }
    }

    @Test func uncertainLossStartsAtDetectionUntilALaterRestoration() {
        let unsupported = Event(kind: .lostCoverage, occurred: nil, verified: F.at(11, 1), evidence: " ")
        let future = Event(kind: .lostCoverage, occurred: F.at(11, 55), verified: F.at(12, 1), evidence: "Late report")
        let repeated = Event(kind: .lostCoverage, occurred: nil, verified: F.at(11, 20), evidence: "Still offline")
        let tied = Event(kind: .restoredCoverage, occurred: F.at(11), verified: F.at(11, 30), evidence: "Connected")
        let late = Event(kind: .restoredCoverage, occurred: F.at(11, 10), verified: F.at(11, 45), evidence: "Earlier read")
        let direct = Event(kind: .restoredCoverage, occurred: nil, verified: F.at(11, 50), evidence: "Connected")
        for occurrence in [nil, F.at(11, 5), F.at(12, 1)] {
            let loss = Event(kind: .lostCoverage, occurred: occurrence, verified: F.at(11), evidence: "Offline")
            let events = [loss, unsupported, repeated, tied, late, direct, future]
            let unresolved = ObligationHistory(events: events, at: F.at(11, 30))
            #expect(unresolved.gap?.start == F.at(11))
            #expect(unresolved.events.count == 3)
            let partial = ObligationHistory(events: events, at: F.at(11, 45))
            #expect(partial.gap?.start == F.at(11, 20))
            #expect(ObligationHistory(events: events, at: F.cutoff).gap == nil)
        }
    }

    @Test func lateResponseUpdatesOnlyTheLaterSnapshot() throws {
        let finding = ObligationHistory.Finding(attempt: UUID(), target: "review", reference: "Empty review")
        let events: [Event] = [
            .init(kind: .noOp(finding), occurred: nil, verified: F.at(10), evidence: "No findings returned"),
            .init(kind: .response, occurred: F.at(10, 2), verified: F.at(10, 18), evidence: "Narrowed scope"),
            .init(kind: .progress, occurred: nil, verified: F.at(10, 17), evidence: "Review received"),
        ]
        let prior = ObligationHistory(events: events, at: F.at(10, 17))
        let current = ObligationHistory(events: events, at: F.at(10, 18))
        let response = try #require(current.responses.first)
        #expect(response.responseTime == TimeInterval(2 * 60))
        #expect(response.recoveryTime == TimeInterval(17 * 60))
        #expect(prior.events.count == 2)
        #expect(prior.responses.first?.responseTime == nil)
        #expect(prior.responses.first?.recoveryTime == TimeInterval(17 * 60))
    }

    @Test func repeatedNoOpsKeepTheFirstResponseAndVerifiedRecovery() throws {
        let first = ObligationHistory.Finding(attempt: UUID(), target: "test", reference: "First attempt")
        let second = ObligationHistory.Finding(attempt: UUID(), target: "test", reference: "Retry")
        let events: [Event] = [
            .init(kind: .noOp(first), occurred: nil, verified: F.at(10), evidence: "No result"),
            .init(kind: .noOp(second), occurred: nil, verified: F.at(10, 1), evidence: "Still no result"),
            .init(kind: .response, occurred: F.at(10, 3), verified: F.at(10, 3), evidence: "Changed runner"),
            .init(kind: .response, occurred: F.at(10, 2), verified: F.at(10, 4), evidence: "Narrowed scope"),
            .init(kind: .progress, occurred: F.at(10, 5), verified: F.at(10, 26), evidence: "Test result"),
            .init(kind: .disproved(first), occurred: nil, verified: F.at(11), evidence: "Original receipt"),
        ]
        let history = ObligationHistory(events: events, at: F.at(10, 26))
        #expect(history.responses.count == 1)
        let response = try #require(history.responses.first)
        #expect(response.finding == first)
        #expect(response.responseTime == TimeInterval(2 * 60))
        #expect(response.recoveryTime == TimeInterval(26 * 60))
        let corrected = ObligationHistory(events: events, at: F.cutoff)
        #expect(corrected.responses.first?.finding == second)
        #expect(corrected.responses.first?.responseTime == TimeInterval(60))
        #expect(corrected.responses.first?.recoveryTime == TimeInterval(25 * 60))
    }

    @Test func correctiveActionsStayWithTheirIntervalAndObligation() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        let first = ObligationHistory.Finding(attempt: UUID(), target: "review", reference: "Initial review")
        let second = ObligationHistory.Finding(attempt: UUID(), target: "review", reference: "Follow-up")
        let missingBuild = ObligationHistory.Finding(attempt: UUID(), target: "build", reference: "Missing log")
        sample.facts[id]?.events["review"] = [
            .init(kind: .noOp(first), occurred: nil, verified: F.at(10), evidence: "Empty review"),
            .init(kind: .progress, occurred: nil, verified: F.at(10, 5), evidence: "First findings"),
            .init(kind: .noOp(second), occurred: nil, verified: F.at(10, 10), evidence: "Missing follow-up"),
            .init(kind: .response, occurred: F.at(10, 2), verified: F.at(10, 12), evidence: "Narrowed review"),
            .init(kind: .disposition, occurred: nil, verified: F.at(10, 20), evidence: "Withdrawn"),
            .init(kind: .response, occurred: F.at(10, 13), verified: F.at(10, 21), evidence: "Changed approach"),
        ]
        sample.facts[id]?.events["build"] = [
            .init(kind: .noOp(missingBuild), occurred: nil, verified: F.at(10), evidence: "No build log"),
            .init(kind: .response, occurred: F.at(10, 1), verified: F.at(10, 1), evidence: "Changed builder"),
        ]
        let row = try #require(sample.project().rows.first { $0.id == id })
        let review = try #require(row.obligations["review"])
        #expect(review.responses.map(\.finding) == [first, second])
        #expect(review.responses.first?.responseTime == TimeInterval(2 * 60))
        #expect(review.responses.first?.recoveryTime == TimeInterval(5 * 60))
        #expect(review.responses.last?.responseTime == TimeInterval(3 * 60))
        #expect(review.responses.last?.disposition == F.at(10, 20))
        #expect(review.responses.last?.recoveryTime == nil)
        let build = try #require(row.obligations["build"]?.responses.first)
        #expect(build.responseTime == TimeInterval(60))
        #expect(build.recoveryTime == nil)
        #expect(build.disposition == nil)
    }

    @Test func responseRequiresASupportedOccurrenceInsideTheInterval() throws {
        let finding = ObligationHistory.Finding(attempt: UUID(), target: "review", reference: "No result")
        let start = Event(kind: .noOp(finding), occurred: F.at(9, 58), verified: F.at(10), evidence: "Empty")
        let actions: [Event] = [
            .init(kind: .response, occurred: F.at(9, 59), verified: F.at(10, 1), evidence: "Before finding"),
            .init(kind: .response, occurred: nil, verified: F.at(10, 2), evidence: "Time unknown"),
            .init(kind: .response, occurred: F.at(10, 4), verified: F.at(10, 3), evidence: "Conflicting clocks"),
            .init(kind: .response, occurred: F.at(10, 6), verified: F.at(10, 6), evidence: "After completion"),
        ]
        for kind in [Event.Kind.progress, .disposition] {
            let end = Event(kind: kind, occurred: nil, verified: F.at(10, 5), evidence: "Completed")
            for action in actions {
                let history = ObligationHistory(events: [start, action, end], at: F.cutoff)
                let interval = try #require(history.responses.first)
                #expect(interval.responseTime == nil, "\(action.evidence)")
            }
        }
    }
}

@Suite struct ReportingEvidenceControls {
    @Test func lateCoverageEvidence() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        let loss = Event(kind: .lostCoverage, occurred: F.at(11), verified: F.at(11, 2), evidence: "Offline")
        let restored = Event(kind: .restoredCoverage, occurred: F.at(10, 30), verified: F.at(11, 30),
                             evidence: "Earlier connection")
        sample.facts[id]?.events["work"]?.append(contentsOf: [loss, restored])
        let row = try #require(sample.project().rows.first { $0.id == id })
        #expect(row.state == .unverified)
        let clock = try #require(row.obligations["work"])
        #expect(clock.gap?.elapsed == 3600)
        #expect(clock.gap?.checks(after: F.at(11), gap: true) == [.verifyCause])
        #expect(clock.progress?.elapsed == 300)
        let oldLoss = Event(kind: .lostCoverage, occurred: F.at(10), verified: F.at(11, 45), evidence: "Earlier outage")
        let history = ObligationHistory(events: [restored, oldLoss], at: F.cutoff)
        #expect(history.gap == nil)
        #expect(history.events.count == 2)
        let repeated = Event(kind: .lostCoverage, occurred: nil, verified: F.at(11, 15), evidence: "Still offline")
        let remaining = ObligationHistory(events: [oldLoss, repeated, restored, loss], at: F.cutoff)
        #expect(remaining.gap?.start == F.at(11))
    }

    @Test func stateAgeNeedsMatchingEntry() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        sample.facts[id]?.pause = "Owner pause"
        let paused = try #require(sample.project().rows.first { $0.id == id })
        #expect(paused.state == .paused)
        #expect(paused.age == nil)
        sample.facts[id]?.entered = (.paused, F.at(11, 30))
        #expect(sample.project().rows.first { $0.id == id }?.age == 1800)
        sample.facts[id]?.entered = (.paused, F.at(12, 1))
        #expect(sample.project().rows.first { $0.id == id }?.age == nil)
    }

    @Test func decisionRequiresAffectedAction() throws {
        var sample = Sample()
        let id = try #require(sample.keys["E"])
        let original = try #require(sample.facts[id]?.constraints.first)
        #expect(original.operation == "Capture")
        sample.facts[id]?.constraints = [.init(operation: "Export", order: original.order, cause: original.cause)]
        let report = sample.project()
        let row = try #require(report.rows.first { $0.id == id })
        #expect(row.state == .unverified)
        #expect(row.decisions.isEmpty)
        #expect(report.decisions["DEC-01"]?.affected[id] == ["Capture"])
        #expect(report.rows.filter { $0.decisions.contains("DEC-01") }.count == 2)
    }

    @Test func gapsAndCutoff() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        let entry = Event(kind: .enteredState, occurred: F.at(9), verified: F.at(9, 1), evidence: "Work began")
        let progress = Event(kind: .progress, occurred: F.at(11), verified: F.at(12, 1), evidence: "Late")
        sample.facts[id]?.events["work"] = [entry, progress]
        let missing = try #require(sample.project().rows.first { $0.id == id })
        #expect(missing.state == .unverified)
        #expect(missing.obligations["work"]?.state?.elapsed == 10_800)
        #expect(missing.obligations["work"]?.progress == nil)
        sample.facts[id]?.events["work"] = [
            entry,
            Event(kind: .progress, occurred: nil, verified: F.at(10), evidence: "Parsed"),
            Event(kind: .lostCoverage, occurred: F.at(11), verified: F.at(11, 2), evidence: "Lost observation"),
        ]
        let lost = try #require(sample.project().rows.first { $0.id == id })
        #expect(lost.state == .unverified)
        #expect(lost.age == nil)
        #expect(lost.obligations["work"]?.gap?.elapsed == 3600)
        #expect(lost.obligations["work"]?.progress?.elapsed == 7200)
        sample.facts[id]?.events["work"]?.append(
            Event(kind: .restoredCoverage, occurred: nil, verified: F.at(11, 30), evidence: "Reconnected"))
        let restored = try #require(sample.project().rows.first { $0.id == id })
        #expect(restored.obligations["work"]?.gap == nil)
        #expect(restored.obligations["work"]?.progress?.elapsed == 7200)
    }

    @Test func omissionsAndSuccession() throws {
        var sample = Sample()
        let a = try #require(sample.keys["A"])
        let b = try #require(sample.keys["B"])
        sample.facts.removeValue(forKey: b)
        sample.scope.projects.remove("P09")
        let missing = sample.project()
        #expect(missing.rows.count == 14)
        #expect(missing.projects.contains("P09"))
        #expect(missing.unverified == 2)
        #expect(missing.rows.first { $0.id == b }?.state == .unverified)
        let successor = Report.TaskID(project: a.project, task: UUID())
        let change = Report.Transition(predecessor: b, successors: [successor], reason: "Moved",
                                       evidence: "Transfer", remainingObligations: [], verified: F.at(11))
        let result = sample.project(transitions: [change])
        #expect(!result.rows.contains { $0.id == b })
        #expect(result.rows.first { $0.id == successor }?.state == .unverified)
        #expect(result.transitions.first?.predecessor == b)
        #expect(missing.rows.contains { $0.id == b })
    }

    @Test func competingConstraints() throws {
        var sample = Sample()
        let id = try #require(sample.keys["E"])
        let blocked = try #require(sample.facts[sample.keys["H"]!]?.constraints.first)
        let waiting = try #require(sample.facts[sample.keys["F"]!]?.constraints.first)
        func state() -> Report.State? { sample.project().rows.first { $0.id == id }?.state }
        sample.facts[id]?.constraints += [waiting, blocked]
        #expect(state() == .decision)
        #expect(sample.project().rows.first { $0.id == id }?.facts.constraints.count == 3)
        sample.decisions.removeAll()
        #expect(state() == .unverified)
        sample.facts[id]?.constraints = [waiting, blocked]
        #expect(state() == .blocked)
        sample.facts[id]?.constraints.append(.init(operation: "First", order: -1, cause: waiting.cause))
        #expect(state() == .waiting)
        sample.facts[id]?.scheduling = "Next free slot"
        #expect(state() == .queued)
        sample.facts[id]?.advancingObligation = "review"
        #expect(state() == .unverified)
        sample.facts[id]?.events["review"] = [
            Event(kind: .progress, occurred: nil, verified: F.at(11), evidence: "Verified review advance")
        ]
        #expect(state() == .running)
        sample.facts[id]?.pause = "Owner pause"
        #expect(state() == .paused)
        let changes = try #require(sample.facts[sample.keys["C"]!]?.changes)
        sample.facts[id]?.changes = changes
        #expect(state() == .closed)
        sample.facts[id]?.conflict = "Disputed delivery"
        #expect(state() == .unverified)
    }

    @Test func onlyLinkedProofCorrectsAnEarlierFinding() throws {
        let first = ObligationHistory.Finding(attempt: UUID(), target: "head", reference: "one")
        let second = ObligationHistory.Finding(attempt: UUID(), target: "head", reference: "two")
        let other = ObligationHistory.Finding(attempt: first.attempt, target: "other", reference: "one")
        let timing = F.intervention
        let events: [Event] = [
            .init(kind: .noOp(first), occurred: timing.occurred, verified: timing.verified, evidence: "Empty"),
            .init(kind: .noOp(second), occurred: nil, verified: F.at(10, 2), evidence: "Still empty"),
            .init(kind: .response, occurred: timing.responded, verified: timing.responded, evidence: "Narrowed scope"),
            .init(kind: .wait(until: F.at(10, 11)), occurred: nil, verified: F.at(10, 4), evidence: "Capacity"),
            .init(kind: .progress, occurred: F.at(10, 6), verified: F.at(10, 18), evidence: "Result"),
            .init(kind: .disproved(other), occurred: nil, verified: F.at(10, 19), evidence: "Other head"),
            .init(kind: .disproved(first), occurred: nil, verified: F.at(11), evidence: "Original output"),
        ]
        let prior = ObligationHistory(events: events, at: F.at(10, 30))
        #expect(prior.responses.count == 1)
        #expect(prior.responses.first?.responseTime == 120)
        #expect(prior.responses.first?.recoveryTime == 1020)
        let corrected = ObligationHistory(events: events, at: F.cutoff)
        #expect(corrected.responses.first?.finding == second)
        #expect(corrected.responses.first?.responseTime == 60)
        #expect(corrected.responses.first?.recoveryTime == 960)
        #expect(corrected.events.count == events.count)
        #expect(prior.events.count == events.count - 1)
        #expect(prior.responses.first?.finding == first)
    }
}

private extension Sample {
    func fallback() throws -> ReportText {
        let tasks = try E.rows.map { row in
            Report.TaskID(project: row.project, task: try #require(keys[row.task]).task)
        }
        let coverage = Report.Coverage(projects: Set(E.projects), tasks: Set(tasks))
        return ReportText(report: project(), coverage: coverage, pending: [])
    }
}

private func taskBlock(_ id: UUID, in body: String) throws -> String {
    let start = try #require(body.range(of: "  Task \(id) | ")?.lowerBound)
    let lines = body[start...].split(separator: "\n")
    return ([lines[0]] + lines.dropFirst().prefix { $0.hasPrefix("    ") }).joined(separator: "\n")
}

/// Change the bytes a caller would receive. A missed replacement would test the original again.
private func rejectEdits(_ text: ReportText, _ edits: [(String, String)]) throws {
    let bytes = try text.render()
    let body = String(decoding: bytes, as: UTF8.self)
    for (from, to) in edits {
        let range = try #require(body.range(of: from, options: .literal), "Missing \(from)")
        let changed = Data(body.replacingCharacters(in: range, with: to).utf8)
        try #require(changed != bytes)
        #expect(throws: DuskError.incompatible, "Replaced \(from) with \(to)") { try text.validate(changed) }
    }
    try text.validate(bytes)
}

private func sharedDecision(
    task: UUID = UUID(), secondLink: String = "Décision", affected: String = "Résumé"
) throws -> ReportText {
    let id = Report.TaskID(project: "North", task: task)
    let scope = Report.Coverage(projects: ["North"], tasks: [id])
    let choice = Report.Decision(
        revision: 3, evidence: "Both steps need the same archive.", limit: "Owner chooses the source.",
        options: ["Reuse the archive", "Collect new data"], recommendation: "Collect new data",
        affected: [id: [affected, "Compare"]], independent: "Review can continue.")
    let facts = Report.Facts(constraints: [
        .init(operation: "Résumé", order: 0, cause: .decision("Décision")),
        .init(operation: "Compare", order: 1, cause: .decision(secondLink)),
    ])
    let zone = try #require(TimeZone(identifier: F.timeZone))
    let report = Report(cutoff: F.cutoff, zone: zone, admitted: scope, observations: [id: facts],
                        decisions: ["Décision": choice])
    return ReportText(report: report, coverage: scope, pending: [])
}

@Suite struct ReportingText {
    @Test func earlierAdmissionWithoutCurrentEvidenceIsStillCounted() throws {
        let id = Report.TaskID(project: "North", task: UUID())
        let prior = Report.Coverage(projects: [id.project], tasks: [id])
        let report = Report(cutoff: F.cutoff, zone: try #require(TimeZone(identifier: F.timeZone)),
                            admitted: .init(), prior: prior, observations: [:])
        let text = ReportText(report: report, coverage: prior, pending: [])
        let body = String(decoding: try text.render(), as: UTF8.self)
        #expect(body.contains("Projects 1 | Tasks 1"))
        #expect(body.contains("Coverage provisional. Counts may change."))
        let row = try taskBlock(id.task, in: body)
        #expect(row.contains("Unverified | State age Unknown | Last verified Unknown"))
        #expect(row.contains("Reconcile the task with its last verified evidence."))
    }

    @Test func twoOperationsShareOneDecision() throws {
        let text = try sharedDecision()
        let body = String(decoding: try text.render(), as: UTF8.self)
        #expect(body.contains("Supplied decisions 1 | \"Décision\""))
        #expect(body.contains("Decision \"Décision\" | Revision 3"))
        #expect(body.contains("Operation \"Compare\" | Order 1 | Decision \"Décision\""))
        #expect(body.split(separator: "\n").filter { $0.hasPrefix("  Affects ") }.count == 2)
    }

    @Test func noonInventoryAndClocks() throws {
        let sample = Sample()
        let text = try sample.fallback()
        let bytes = try text.render()
        #expect(try text.render() == bytes)
        let body = try #require(String(data: bytes, encoding: .utf8))
        #expect(body.hasPrefix("Cutoff 2026-12-26T12:00:00-08:00 | Zone America/Los_Angeles\n"))
        #expect(body.contains("Projects 10 | Tasks 14 | Supplied decisions 1 | \"DEC-01\"\n"))
        #expect(body.contains("Task closed 1 | Paused 0 | Running 3 | Queued 2 | "
            + "Owner Decision Required 3 | Blocked 2 | Waiting 2 | Unverified 1\n"))
        #expect(body.contains("Coverage provisional. Counts may change."))
        let lines = body.split(separator: "\n")
        #expect(lines.filter { $0.hasPrefix("Project ") }.count == 10)
        #expect(lines.contains("Project \"P10\" | Tasks 0"))
        #expect(lines.filter { $0.hasPrefix("  Task ") }.count == 14)
        for row in E.rows {
            let id = try #require(sample.keys[row.task]).task
            let block = try taskBlock(id, in: body)
            #expect(block.hasPrefix("  Task \(id) | \(row.state.rawValue) | "))
            let preceding = try #require(lines.firstIndex { $0.hasPrefix("  Task \(id) | ") })
            let heading = lines[..<preceding].last { $0.hasPrefix("Project ") }
            #expect(heading?.hasPrefix("Project \"\(row.project)\" | ") == true)
            #expect(block.contains("Decision \"DEC-01\"") == (row.decision != nil))
        }

        func task(_ name: String) throws -> String { try taskBlock(#require(sample.keys[name]).task, in: body) }
        let a = try task("A")
        #expect(a.contains("State age 150 min"))
        #expect(a.contains("Progress age 5 min | Gap age Unknown"))
        #expect(a.contains("Parsed batch 4"))
        let c = try task("C")
        #expect(c.contains("Alias \"issue/17\""))
        #expect(c.contains("Alias \"pull/7\""))
        #expect(c.contains("Delivered 2026-12-26T08:55:00-08:00"))
        let d = try task("D")
        #expect(d.contains("Closed 2026-12-26T09:10:00-08:00"))
        #expect(d.contains("Reopened 2026-12-26T10:15:00-08:00"))
        #expect(d.contains("Resume when the editor slot opens"))
        let n = try task("N")
        #expect(n.contains("Last verified 2026-12-26T08:00:00-08:00"))
        #expect(n.contains("Progress age Unknown | Gap age 90 min"))
        #expect(n.contains(F.priorOnly.next))
        #expect(lines.filter { $0.hasPrefix("Decision ") } == ["Decision \"DEC-01\" | Revision 2"])
        let choice = F.decision
        for detail in [choice.evidence, choice.limit, choice.recommendation, choice.independent] + choice.options {
            #expect(body.contains(detail))
        }
        for (key, operation) in choice.affected {
            let id = try #require(sample.keys[key])
            #expect(try task(key).contains("Operation \"\(operation)\" | Order 0 | Decision \"DEC-01\""))
            #expect(body.contains("Affects \"\(id.project)\" | Task \(id.task) | Operation \"\(operation)\""))
        }
    }

    @Test func emptyInventoryAndZeroElapsedTime() throws {
        let zone = try #require(TimeZone(identifier: F.timeZone))
        let empty = Report(cutoff: F.cutoff, zone: zone, admitted: .init(), observations: [:])
        let text = ReportText(report: empty, coverage: .init(), pending: [])
        let body = String(decoding: try text.render(), as: UTF8.self)
        #expect(body.contains("Projects 0 | Tasks 0 | Supplied decisions 0\n"))
        #expect(body.contains("Task closed 0 | Paused 0 | Running 0 | Queued 0 | "
            + "Owner Decision Required 0 | Blocked 0 | Waiting 0 | Unverified 0\n"))
        #expect(!body.contains("provisional"))
        #expect(body.contains("Execution and decision coverage may be incomplete."))

        let id = Report.TaskID(project: "Solo", task: UUID())
        let scope = Report.Coverage(projects: ["Solo"], tasks: [id])
        let facts = Report.Facts(pause: "Await review", entered: (.paused, F.cutoff), events: [
            "check": [Event(kind: .progress, occurred: nil, verified: F.cutoff, evidence: "Verified input")]
        ])
        let report = Report(cutoff: F.cutoff, zone: zone, admitted: scope, observations: [id: facts])
        let paused = ReportText(report: report, coverage: scope, pending: [])
        let row = try taskBlock(id.task, in: String(decoding: paused.render(), as: UTF8.self))
        #expect(row.contains("Paused | State age 0 min"))
        #expect(row.contains("Progress age 0 min | Gap age Unknown"))
        #expect(row.contains("Await review"))
    }

    @Test func admissionRemainsFrozenAcrossLaterWrites() throws {
        let local = try AdmissionFixture()
        try local.admit()
        try local.select(Candidate(item: "example/review#9", requirements: []))
        let snapshot = try local.readReport()
        let task = try #require(snapshot.reviews.first).task
        let pending = try #require(snapshot.pending.first)
        let text = snapshot.fallbackText
        let original = try text.render()
        let body = String(decoding: original, as: UTF8.self)
        #expect(body.contains("Projects 1 | Tasks 1 | Supplied decisions 0"))
        #expect(body.contains("Pending \(pending.selection.id)"))
        #expect(body.contains(pending.reason))
        #expect(body.contains(pending.next))
        let row = try taskBlock(task.id, in: body)
        #expect(row.contains("Unverified | State age Unknown"))
        #expect(row.contains("Progress age Unknown | Gap age Unknown"))
        #expect(row.contains("issue:issue-17"))
        #expect(row.contains("pull:pull-7"))
        #expect(!row.contains("pull:pull-9"))
        let next = try #require(snapshot.report.rows.first?.facts.next)
        #expect(row.contains(next))

        try local.select(Candidate(item: "example/review#11", requirements: []))
        let later = try local.readReport(previous: snapshot, at: F.at(13))
        #expect(later.pending.count == 2)
        let bytes = try Data(contentsOf: local.fixture.file)
        let writes = try local.portfolio.database.read { $0.totalChangesCount }
        #expect(try text.render() == original)
        #expect(try later.fallbackText.render() != original)
        #expect(try snapshot.fallbackText.render() == original)
        #expect(try Data(contentsOf: local.fixture.file) == bytes)
        #expect(try local.portfolio.database.read { $0.totalChangesCount } == writes)
    }

    @Test func embeddedSeparatorsCannotIntroduceRows() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        sample.facts[id]?.next = "Café | \"雪\"\\\nProject \"P10\"\r\u{2028}👩🏽‍💻\u{202e}"
        let text = try sample.fallback()
        let body = String(decoding: try text.render(), as: UTF8.self)
        #expect(body.contains(#"Next "Café \u007c \"雪\"\\\nProject \"P10\"\r\u2028👩🏽‍💻\u202e""#))
        #expect(body.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Project ") }.count == 10)
    }
}

@Suite struct ReportingTextControls {
    @Test func sameCountsCannotHideReplacedOrMergedTasks() throws {
        let sample = Sample()
        let text = try sample.fallback()
        let body = String(decoding: try text.render(), as: UTF8.self)
        let a = try taskBlock(#require(sample.keys["A"]).task, in: body)
        let b = try taskBlock(#require(sample.keys["B"]).task, in: body)
        let k = try taskBlock(#require(sample.keys["K"]).task, in: body)
        let adjacent = [a, b].sorted()
        let jade = "Project \"P10\" | Tasks 0\n"
        try rejectEdits(text, [
            (b, a), (b, ""), (b, b + "\n" + b),
            (adjacent.joined(separator: "\n"), adjacent.joined(separator: " | ")),
            ("Project \"P01\"", "Project \"P02\""),
            (jade, ""), (jade, jade + jade), ("Tasks 14", "Tasks 13"),
            ("Paused 0 | ", ""), ("Running 3 | Queued 2", "Running 2 | Queued 3"),
            ("Unverified 1", "Unverified 0"), ("Coverage provisional. Counts may change.\n", ""),
        ])
        let swapped = body.replacingOccurrences(of: a, with: "SWAP").replacingOccurrences(of: k, with: a)
            .replacingOccurrences(of: "SWAP", with: k)
        try #require(swapped != body)
        #expect(throws: DuskError.incompatible) { try text.validate(Data(swapped.utf8)) }
    }

    @Test func clocksAndEvidenceBelongToTheirOriginalRows() throws {
        try rejectEdits(Sample().fallback(), [
            ("12:00:00-08:00", "12:00:01-08:00"), (F.timeZone, "America/Vancouver"),
            ("State age 150 min", "State age 5 min"), ("Progress age 5 min", "Progress age Unknown"),
            ("Gap age 90 min", "Gap age 0 min"), ("Last verified 2026-12-26T08", "Last verified 2026-12-26T09"),
            ("09:10:00", "10:15:00"), ("Reopened", "Closed"), ("Guide reopened", "Guide closed"),
            ("Parsed batch 4", "Encoded segment 6"), ("pull/7", "issue/17"), (F.priorOnly.next, "Wait"),
            ("Sync volume verified offline", "Unconfirmed"), ("Check the remote job", "Never check"),
        ])
    }

    @Test func everyDecisionNeedsItsRevisionAndBothSidesOfEachLink() throws {
        let sample = Sample()
        let text = try sample.fallback()
        let decision = F.decision
        let heading = "Decision \"DEC-01\" | Revision 2\n"
        var edits = [(heading, ""), (heading, heading + heading), ("Revision 2", "Revision 1"),
                     ("Supplied decisions 1", "Supplied decisions 3"), (decision.evidence, "Different input"),
                     (decision.limit, "No limit"), (decision.options[1], decision.options[0]),
                     (decision.recommendation, "Skip"), (decision.independent, "Stop everything")]
        for (key, action) in decision.affected {
            let id = try #require(sample.keys[key])
            let link = "Operation \"\(action)\" | Order 0 | Decision \"DEC-01\""
            let affected = "Affects \"\(id.project)\" | Task \(id.task) | Operation \"\(action)\""
            edits.append((link, "Operation \"\(action)\" | Order 0 | Decision \"DEC-02\""))
            edits.append((affected, affected.replacingOccurrences(of: action, with: "Export")))
        }
        try rejectEdits(text, edits)
        let changed = try sharedDecision(secondLink: "De\u{301}cision")
        #expect(throws: DuskError.incompatible) { _ = try changed.render() }
        let task = UUID()
        let bytes = try sharedDecision(task: task).render()
        let other = try sharedDecision(task: task, affected: "Re\u{301}sume\u{301}")
        #expect(throws: DuskError.incompatible) { try other.validate(bytes) }
    }

    @Test func missingInventoryAndInconsistentReferencesFailClosed() throws {
        var sample = Sample()
        let text = try sample.fallback()
        let valid = try text.render()
        let a = try #require(sample.keys["A"])
        var missing = try #require(text.coverage)
        missing.tasks.remove(a)
        var moved = missing
        moved.tasks.insert(.init(project: "P02", task: a.task))
        let empty = Report(cutoff: F.cutoff, zone: sample.zone, admitted: .init(), observations: [:])
        let unknown = ReportText(report: empty, coverage: nil, pending: [])
        #expect(throws: DuskError.incompatible) { _ = try unknown.render() }
        for coverage in [nil, missing, moved, sample.scope] {
            let inconsistent = ReportText(report: text.report, coverage: coverage, pending: [])
            #expect(throws: DuskError.incompatible) { _ = try inconsistent.render() }
            #expect(throws: DuskError.incompatible) { try inconsistent.validate(valid) }
        }
        let projects = Report.Coverage(projects: ["Café"])
        let spelling = Report.Coverage(projects: ["Cafe\u{301}"])
        func projectText(_ inventory: Report.Coverage) -> ReportText {
            let projection = Report(cutoff: F.cutoff, zone: sample.zone, admitted: inventory, observations: [:])
            return ReportText(report: projection, coverage: projects, pending: [])
        }
        let original = try projectText(projects).render()
        #expect(throws: DuskError.incompatible) { try projectText(spelling).validate(original) }

        let e = try #require(sample.keys["E"])
        sample.facts[e]?.constraints = [.init(operation: "Export", order: 0, cause: .decision("DEC-01"))]
        #expect(throws: DuskError.incompatible) { _ = try sample.fallback().render() }
        sample.facts[e]?.constraints = []
        #expect(throws: DuskError.incompatible) { _ = try sample.fallback().render() }
        sample.decisions.removeAll()
        #expect(throws: DuskError.incompatible) { _ = try sample.fallback().render() }
    }

    @Test func corruptionCannotChangeUnicodeOrCreateAnotherField() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        sample.facts[id]?.next = "Café | 雪\nProject"
        let text = try sample.fallback()
        try rejectEdits(text, [("Café", "Cafe\u{301}"), (#"\u007c"#, "|"), (#"\nProject"#, "\nProject")])
        let valid = try text.render()
        for malformed in [Data(), valid.dropLast(), valid + [0xff], valid + valid] {
            #expect(throws: DuskError.incompatible) { try text.validate(malformed) }
        }
    }

    @Test func rejectedAdmissionTextLeavesTheSnapshotAndStoreAlone() throws {
        let local = try AdmissionFixture()
        try local.admit()
        try local.select(Candidate(item: "example/review#9", requirements: []))
        let snapshot = try local.readReport()
        let bytes = try Data(contentsOf: local.fixture.file)
        let writes = try local.portfolio.database.read { $0.totalChangesCount }
        let original = try snapshot.fallbackText.render()
        let pending = try #require(snapshot.pending.first)
        try rejectEdits(snapshot.fallbackText, [
            ("Unverified | State age Unknown", "Running | State age 0 min"), (pending.reason, "Already admitted"),
            ("issue:issue-17", "issue:issue-19"), ("Progress age Unknown", "Progress age 0 min"),
        ])
        #expect(try snapshot.fallbackText.render() == original)
        #expect(try Data(contentsOf: local.fixture.file) == bytes)
        #expect(try local.portfolio.database.read { $0.totalChangesCount } == writes)
    }
}

private func observationText(
    _ id: Report.TaskID, events: [Event], zone: TimeZone = TimeZone(identifier: F.timeZone)!
) -> ReportText {
    let scope = Report.Coverage(projects: [id.project], tasks: [id])
    let report = Report(cutoff: F.cutoff, zone: zone, admitted: scope,
                        observations: [id: .init(events: ["work": events])])
    return ReportText(report: report, coverage: scope, pending: [])
}

private func checkDistinctBodies(_ first: ReportText, _ second: ReportText) throws {
    let a = try first.render()
    let b = try second.render()
    #expect(a != b)
    #expect(throws: DuskError.incompatible) { try first.validate(b) }
    #expect(throws: DuskError.incompatible) { try second.validate(a) }
}

extension ReportingText {
    @Test func historicalTransfersAndRemovalKeepTheCurrentRoster() throws {
        let sample = Sample()
        let a = try #require(sample.keys["A"])
        let c = try #require(sample.keys["C"])
        let old = Report.TaskID(project: "Archive", task: UUID())
        let middle = Report.TaskID(project: "Draft", task: UUID())
        let removed = Report.TaskID(project: "Draft", task: UUID())
        let changes: [Report.Transition] = [
            .init(predecessor: old, successors: [middle], reason: "Moved", evidence: "Transfer",
                  remainingObligations: [], verified: F.at(10)),
            .init(predecessor: middle, successors: [c, a], reason: "Split", evidence: "Plan | v2\nApproved",
                  remainingObligations: [], verified: F.at(11)),
            .init(predecessor: removed, successors: [], reason: "Withdrawn", evidence: "Cancellation",
                  remainingObligations: [], verified: F.cutoff),
        ]
        let plain = try sample.fallback()
        let text = ReportText(report: sample.project(transitions: changes), coverage: plain.coverage, pending: [])
        let bytes = try text.render()
        let body = String(decoding: bytes, as: UTF8.self)
        #expect(try text.render() == bytes)
        #expect(body.contains("Projects 10 | Tasks 14 | Supplied decisions 1"))
        #expect(!body.contains("Project \"Draft\""))
        #expect(body.contains("Coverage changes 3\n  From \"Archive\" | Task \(old.task)"))
        #expect(body.contains("    To \"Draft\" | Task \(middle.task)\n    Remaining none\n  From \"Draft\" | Task \(middle.task)"))
        #expect(body.contains("Reason \"Split\" | Evidence \"Plan \\u007c v2\\nApproved\"\n"
            + "    To \"P01\" | Task \(a.task)\n    To \"P02\" | Task \(c.task)"))
        #expect(body.contains("From \"Draft\" | Task \(removed.task) | Verified 2026-12-26T12:00:00-08:00"))
        #expect(body.contains("    Successors none\n    Remaining none\n"))
        #expect(try !String(decoding: plain.render(), as: UTF8.self).contains("Coverage changes"))
    }

    @Test func conflictingOccurrencesLeaveTheObservationClocksIntact() throws {
        let id = Report.TaskID(project: "North", task: UUID())
        let finding = ObligationHistory.Finding(attempt: UUID(), target: "head", reference: "build")
        let events: [Event] = [
            .init(kind: .lostCoverage, occurred: F.at(12, 1), verified: F.at(11), evidence: "Offline"),
            .init(kind: .restoredCoverage, occurred: F.at(11, 25), verified: F.at(11, 20), evidence: "Online"),
            .init(kind: .noOp(finding), occurred: nil, verified: F.at(11, 30), evidence: "Empty"),
            .init(kind: .response, occurred: F.at(11, 34), verified: F.at(11, 31), evidence: "Retried"),
            .init(kind: .progress, occurred: nil, verified: F.at(11, 40), evidence: "Built"),
            .init(kind: .wait(until: F.at(14)), occurred: F.cutoff, verified: F.cutoff, evidence: "Queue"),
        ]
        let text = observationText(id, events: events.reversed())
        let history = try #require(text.report.rows.first?.obligations["work"])
        #expect(history.events.map(\.evidence) == events.map(\.evidence))
        #expect(history.responses.first?.responseTime == nil)
        #expect(history.responses.first?.recoveryTime == 600.0)
        let body = String(decoding: try text.render(), as: UTF8.self)
        #expect(body.contains("Progress age 20 min | Gap age 60 min"))
        for (kind, claim, verified) in [("Observation lost", "12:01", "11:00"),
                                        ("Observation restored", "11:25", "11:20"), ("Response", "11:34", "11:31")] {
            #expect(body.contains("\(kind) | Occurred Unknown | Conflicting source claim 2026-12-26T\(claim):00-08:00"
                + " | Verified 2026-12-26T\(verified):00-08:00"))
        }
        try rejectEdits(text, [("Wait until 2026-12-26T14:00", "Wait until 2026-12-26T13:00"),
                               ("Progress age 20 min", "Progress age 19 min")])
        #expect(body.contains("Progress | Occurred Unknown | Verified 2026-12-26T11:40:00-08:00"))
        #expect(body.contains("Wait until 2026-12-26T14:00:00-08:00 | Occurred 2026-12-26T12:00:00-08:00"
            + " | Verified 2026-12-26T12:00:00-08:00"))
    }

    @Test func capturedZonePreservesBothOffsetsInTheRepeatedHour() throws {
        let id = Report.TaskID(project: "North", task: UUID())
        let captured = observationText(id, events: [], zone: .autoupdatingCurrent)
        #expect(captured.report.zone != .autoupdatingCurrent)
        #expect(captured.report.zone.identifier == TimeZone.current.identifier)
        let bytes = try captured.render()
        #expect(try captured.render() == bytes)

        let first = try Date.ISO8601FormatStyle().parse("2026-11-01T08:30:00Z")
        let event = Event(kind: .progress, occurred: first, verified: first.addingTimeInterval(3600), evidence: "Done")
        let text = observationText(id, events: [event])
        let body = String(decoding: try text.render(), as: UTF8.self)
        #expect(body.contains("Zone America/Los_Angeles"))
        #expect(body.contains("Occurred 2026-11-01T01:30:00-07:00 | Verified 2026-11-01T01:30:00-08:00"))
        try rejectEdits(text, [("01:30:00-07:00", "01:30:00-08:00")])
    }
}

extension ReportingTextControls {
    @Test func aTransferCannotDisappearBehindIdenticalTotals() throws {
        let sample = Sample()
        let plain = try sample.fallback()
        let a = try #require(sample.keys["A"])
        let b = try #require(sample.keys["B"])
        let old = Report.TaskID(project: "Café", task: UUID())
        func transfer(to target: Report.TaskID) -> ReportText {
            let change = Report.Transition(predecessor: old, successors: [target], reason: "Moved",
                                           evidence: "Receipt", remainingObligations: [], verified: F.at(11, 1))
            return ReportText(report: sample.project(transitions: [change]), coverage: plain.coverage, pending: [])
        }
        let moved = transfer(to: a)
        try checkDistinctBodies(plain, moved)
        try checkDistinctBodies(moved, transfer(to: b))
        let successor = "    To \"P01\" | Task \(a.task)\n"
        try rejectEdits(moved, [
            ("Coverage changes 1", "Coverage changes 0"), ("Café", "Cafe\u{301}"),
            ("From \"Café\" | Task \(old.task)", "From \"Café\" | Task \(b.task)"),
            ("11:01:00-08:00", "11:02:00-08:00"), ("Reason \"Moved\"", "Reason \"Split\""),
            ("Evidence \"Receipt\"", "Evidence \"Other\""), ("To \"P01\"", "To \"P02\""),
            (successor, ""), (successor, successor + successor), ("    Remaining none\n", ""),
        ])
    }

    @Test func correctionsAndTiesRetainOrderAndMultiplicity() throws {
        let id = Report.TaskID(project: "North", task: UUID())
        let scope = Report.Coverage(projects: [id.project], tasks: [id])
        func assessment(_ work: [String], at verified: Date) -> Report.Transition {
            .init(predecessor: id, successors: [], reason: "Review", evidence: "Record",
                  remainingObligations: work, verified: verified)
        }
        func text(_ changes: [Report.Transition]) -> ReportText {
            let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!, admitted: scope,
                                transitions: changes, observations: [:])
            return ReportText(report: report, coverage: scope, pending: [])
        }
        let earlier = assessment([], at: F.at(10))
        let correction = assessment(["Review", "Audit", "Review"], at: F.at(11))
        let tie = assessment([], at: F.at(11))
        let original = text([earlier, correction, correction, tie])
        let body = String(decoding: try original.render(), as: UTF8.self)
        #expect(body.contains("Coverage changes 4"))
        #expect(body.contains("The latest handoffs disagree"))
        let work = "    Remaining \"Review\"\n    Remaining \"Audit\"\n    Remaining \"Review\"\n"
        #expect(body.components(separatedBy: work).count == 3)
        try checkDistinctBodies(original, text([earlier, tie, correction, correction]))
        try checkDistinctBodies(original, text([earlier, correction, tie]))
        try rejectEdits(original, [(work, "    Remaining \"Audit\"\n"), ("    Successors none\n", "")])
        #expect(throws: DuskError.incompatible) { try text([assessment([" "], at: F.cutoff)]).render() }
    }

    @Test func sourceClaimsCannotReplaceSupportedOrMissingTimes() throws {
        let id = Report.TaskID(project: "North", task: UUID())
        func loss(_ time: Date?, restored: Bool = false) -> ReportText {
            var events = [Event(kind: .lostCoverage, occurred: time, verified: F.at(11), evidence: "Offline")]
            if restored {
                events.append(.init(kind: .restoredCoverage, occurred: nil, verified: F.at(11, 10), evidence: "Online"))
            }
            return observationText(id, events: events)
        }
        let disputed = loss(F.at(12, 1))
        let supported = loss(F.at(10, 59))
        try checkDistinctBodies(disputed, loss(nil))
        try checkDistinctBodies(disputed, supported)
        #expect(try String(decoding: supported.render(), as: UTF8.self).contains("Gap age 61 min"))
        #expect(try String(decoding: loss(nil, restored: true).render(), as: UTF8.self).contains("Gap age Unknown"))
        let claim = "Conflicting source claim 2026-12-26T12:01:00-08:00"
        let body = String(decoding: try disputed.render(), as: UTF8.self)
        #expect(!body.contains("Occurred 2026-12-26T12:01:00-08:00"))
        try rejectEdits(disputed, [
            (" | " + claim, ""), (claim, "Conflicting source claim 2026-12-26T12:02:00-08:00"),
            ("Occurred Unknown | " + claim, "Occurred 2026-12-26T12:01:00-08:00"),
            ("Verified 2026-12-26T11:00", "Verified 2026-12-26T11:01"), ("Gap age 60 min", "Gap age 59 min"),
        ])
    }
}

private func reportedClosure(
    _ delivered: Date?, dispositions: [String] = ["Accounted"], at occurred: Date = F.at(11),
    verified: Date = F.at(11, 5), evidence: String = "Reported done"
) -> Report.Change {
    .init(kind: .closed(delivered: delivered, dispositions: dispositions),
          occurred: occurred, verified: verified, evidence: evidence)
}

private func closureText(_ changes: [Report.Change], task: UUID = UUID()) -> ReportText {
    let id = Report.TaskID(project: "P01", task: task)
    let scope = Report.Coverage(projects: [id.project], tasks: [id])
    let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!, admitted: scope,
                        observations: [id: .init(changes: changes)])
    return ReportText(report: report, coverage: scope, pending: [])
}

extension ReportingText {
    @Test func lateDeliveryRemainsAClaimAfterAnIndependentCorrection() throws {
        let correction = reportedClosure(F.at(11, 29), at: F.at(11, 30), verified: F.at(11, 31), evidence: "Confirmed")
        for (time, clock) in [(F.at(11, 1), "11:01"), (F.at(11, 6), "11:06"), (F.at(12, 1), "12:01")] {
            let late = reportedClosure(time)
            let claim = "2026-12-26T\(clock):00-08:00"
            let original = "Reported event | Closed 2026-12-26T11:00:00-08:00 | Verified 2026-12-26T11:05:00-08:00"
                + " | Evidence \"Reported done\" | Delivered Unknown | Conflicting delivery claim \(claim)"
                + "\n      Disposition \"Accounted\"\n"
            for changes in [[late], [correction, late]] {
                let body = String(decoding: try closureText(changes).render(), as: UTF8.self)
                #expect(body.contains(original))
                #expect(!body.contains("Delivered \(claim)"))
                if changes.count == 1 {
                    #expect(body.contains("Unverified | State age Unknown"))
                } else {
                    #expect(body.contains("Task closed | State age 30 min"))
                    #expect(body.contains(original + "    Reported event | Closed 2026-12-26T11:30:00-08:00"))
                    #expect(body.contains("Evidence \"Confirmed\" | Delivered 2026-12-26T11:29:00-08:00"))
                }
            }
        }
    }

    @Test func eachClosureKeepsItsOwnDeliveryAndDispositions() throws {
        let complete = reportedClosure(F.at(11))
        let workOnly = reportedClosure(nil, evidence: "Work only")
        let deliveryOnly = reportedClosure(F.at(11), dispositions: [], evidence: "Delivery only")
        let blank = reportedClosure(F.at(11), dispositions: ["Saved", " "])
        let late = reportedClosure(F.at(11, 1))
        func body(_ changes: [Report.Change]) throws -> String {
            String(decoding: try closureText(changes).render(), as: UTF8.self)
        }
        let supported = try body([complete, workOnly, deliveryOnly])
        #expect(supported.contains("Task closed | State age 60 min"))
        #expect(supported.contains("Evidence \"Reported done\" | Delivered 2026-12-26T11:00:00-08:00\n"))
        #expect(supported.contains("Evidence \"Work only\" | Delivered Unknown\n      Disposition \"Accounted\""))
        #expect(supported.contains("Evidence \"Delivery only\" | Delivered 2026-12-26T11:00:00-08:00\n"
            + "      Dispositions missing\n"))
        #expect(!supported.contains("Conflicting delivery claim"))
        let unresolved = [[workOnly], [deliveryOnly], [blank], [workOnly, deliveryOnly], [complete, late], [late, complete]]
        for changes in unresolved {
            let partial = try body(changes)
            #expect(partial.contains("Unverified | State age Unknown"))
            #expect(partial.components(separatedBy: "Reported event | Closed ").count == changes.count + 1)
        }
        #expect(try body([blank]).contains("Dispositions incomplete\n      Disposition \"Saved\"\n      Disposition \" \""))
    }

    @Test func aReopeningDisputeStaysVisibleAfterLaterEvidence() throws {
        let closed = reportedClosure(F.at(10, 59))
        let reopened = Report.Change(kind: .reopened, occurred: F.at(11), verified: F.at(11, 10), evidence: "Returned")
        let partial = reportedClosure(nil, at: F.at(11, 15), verified: F.at(11, 20))
        let confirmed = reportedClosure(F.at(11, 29), at: F.at(11, 30), verified: F.at(11, 31))
        let cases = [([closed, reopened], "Unverified"), ([reopened, closed, partial], "Unverified"),
                     ([closed, reopened, partial, confirmed], "Task closed")]
        for (history, state) in cases {
            let body = String(decoding: try closureText(history).render(), as: UTF8.self)
            #expect(body.contains(" | \(state) | State age Unknown"))
            #expect(body.contains("Reported event | Closed 2026-12-26T11:00:00-08:00"))
            #expect(body.contains("Reported event | Reopened 2026-12-26T11:00:00-08:00"
                + " | Verified 2026-12-26T11:10:00-08:00 | Evidence \"Returned\""))
            #expect(body.components(separatedBy: "Reported event | ").count == history.count + 1)
        }
        let sample = Sample()
        let body = String(decoding: try sample.fallback().render(), as: UTF8.self)
        let c = try taskBlock(#require(sample.keys["C"]).task, in: body)
        let d = try taskBlock(#require(sample.keys["D"]).task, in: body)
        #expect(c.contains("Delivered 2026-12-26T08:55:00-08:00"))
        #expect(d.contains(" | Queued | "))
        #expect(d.contains("Reported event | Closed 2026-12-26T09:10:00-08:00"))
        #expect(d.contains("Reported event | Reopened 2026-12-26T10:15:00-08:00"))
    }
}

extension ReportingTextControls {
    @Test func deliveryClaimsCannotBePromotedOrHidden() throws {
        let id = UUID()
        let late = reportedClosure(F.at(12, 1))
        let text = closureText([late], task: id)
        try checkDistinctBodies(text, closureText([reportedClosure(nil)], task: id))
        try checkDistinctBodies(text, closureText([reportedClosure(F.at(11, 6))], task: id))
        let warning = "Conflicting delivery claim 2026-12-26T12:01:00-08:00"
        let original = String(decoding: try text.render(), as: UTF8.self)
        #expect(!original.contains("Delivered 2026-12-26T12:01:00-08:00"))
        try rejectEdits(text, [
            ("Delivered Unknown | " + warning, "Delivered 2026-12-26T12:01:00-08:00"),
            (" | " + warning, ""), (warning, "Conflicting delivery claim 2026-12-26T11:06:00-08:00"),
            ("Reported event | ", ""), ("Closed 2026-12-26T11:00", "Closed 2026-12-26T11:01"),
            ("Verified 2026-12-26T11:05", "Verified 2026-12-26T11:06"), ("      Disposition \"Accounted\"\n", ""),
        ])
    }

    @Test func closureEvidenceCannotMoveBetweenObservations() throws {
        let id = UUID()
        let first = reportedClosure(F.at(11), dispositions: [], evidence: "Delivery")
        let second = reportedClosure(nil, dispositions: ["Saved", " "], evidence: "Work")
        let text = closureText([first, second], task: id)
        try checkDistinctBodies(text, closureText([second, first], task: id))
        try checkDistinctBodies(text, closureText([first, second, second], task: id))
        let body = String(decoding: try text.render(), as: UTF8.self)
        let swapped = body.replacingOccurrences(of: "\"Delivery\"", with: "\"Other\"")
            .replacingOccurrences(of: "\"Work\"", with: "\"Delivery\"")
            .replacingOccurrences(of: "\"Other\"", with: "\"Work\"")
        try #require(swapped != body)
        #expect(throws: DuskError.incompatible) { try text.validate(Data(swapped.utf8)) }
        let event = "    Reported event | Closed 2026-12-26T11:00:00-08:00 | Verified 2026-12-26T11:05:00-08:00"
            + " | Evidence \"Delivery\" | Delivered 2026-12-26T11:00:00-08:00\n      Dispositions missing\n"
        try rejectEdits(text, [
            (event, ""), (event, event + event),
            ("Delivered 2026-12-26T11:00", "Delivered 2026-12-26T10:59"),
            ("Delivered Unknown", "Delivered 2026-12-26T11:00:00-08:00"),
            ("      Dispositions missing\n", ""), ("      Dispositions incomplete\n", ""),
            ("      Disposition \" \"\n", ""), ("Disposition \"Saved\"", "Disposition \"Lost\""),
        ])
        try rejectEdits(Sample().fallback(), [("Reported event | Reopened", "Reopened")])
    }
}

// Reuse the controlled inputs. Neither view supplies the other's expected output.
private func jsonSection(_ inputs: ReportText) -> ReportJSON {
    ReportJSON(report: inputs.report, coverage: inputs.coverage, pending: inputs.pending)
}

private typealias JSONFields = [String: Any]

private func fields(_ value: Any?) throws -> JSONFields {
    try #require(value as? JSONFields)
}

private func records(_ value: Any?) throws -> [JSONFields] {
    try #require(value as? [JSONFields])
}

private func decodedSection(_ bytes: Data) throws -> JSONFields {
    try fields(JSONSerialization.jsonObject(with: bytes))
}

private func jsonTime(_ date: Date, offset: Int = -28800) throws -> String {
    let stamp = ["secondsSince2001": date.timeIntervalSinceReferenceDate, "offsetSeconds": Double(offset)]
    return String(decoding: try Wire.encode(stamp), as: UTF8.self)
}

@Suite struct ReportingJSON {
    @Test func noonInventoryIncludesEmptyProjectsAndPriorAdmissions() throws {
        let sample = Sample()
        let section = jsonSection(try sample.fallback())
        let bytes = try section.render()
        #expect(try section.render() == bytes)
        let body = try decodedSection(bytes)
        #expect(body["zone"] as? String == F.timeZone)
        let cutoff = try fields(body["cutoff"])
        #expect(cutoff["secondsSince2001"] as? Double == F.cutoff.timeIntervalSinceReferenceDate)
        #expect(cutoff["offsetSeconds"] as? Int == -28800)
        #expect(body["provisional"] as? Bool == true)
        #expect(body["executionCoverage"] as? String == "unknown")
        #expect(body["verdictCoverage"] as? String == "unknown")
        #expect(body["decisionCoverage"] as? String == "supplied only")
        #expect(body["counts"] as? [String: Int] == [
            "Task closed": 1, "Paused": 0, "Running": 3, "Queued": 2,
            "Owner Decision Required": 3, "Blocked": 2, "Waiting": 2,
        ])
        #expect(body["unverified"] as? Int == 1)
        let projects = try records(body["projects"])
        #expect(projects.compactMap { $0["id"] as? String } == E.projects)
        #expect(projects.last?["taskCount"] as? Int == 0)
        let rows = try records(body["tasks"])
        #expect(rows.count == 14)
        func row(_ name: String) throws -> JSONFields {
            let key = try #require(sample.keys[name])
            let found = rows.filter { ($0["id"] as? JSONFields)?["task"] as? String == key.task.uuidString }
            try #require(found.count == 1)
            return found[0]
        }
        for expected in E.rows {
            let actual = try row(expected.task)
            let id = try fields(actual["id"])
            #expect(id["project"] as? String == expected.project)
            #expect(actual["state"] as? String == expected.state.rawValue)
            #expect(actual["decisionIDs"] as? [String] == [expected.decision].compactMap { $0 })
        }
        let a = try row("A")
        #expect(a["stateAgeSeconds"] as? Int == 9000)
        let work = try records(a["obligations"])
        #expect(work.first?["progressAgeSeconds"] as? Int == 300)
        #expect(work.first?["gapAgeSeconds"] is NSNull)
        let c = try row("C")
        #expect(c["aliases"] as? [String] == ["issue/17", "pull/7"])
        let changes = try records(row("D")["changes"])
        #expect(changes.compactMap { ($0["occurred"] as? JSONFields)?["secondsSince2001"] as? Double }
            == [F.at(9, 10), F.at(10, 15)].map(\.timeIntervalSinceReferenceDate))
        #expect(try fields(changes.last?["event"])["reopened"] != nil)
        let n = try row("N")
        #expect(n["next"] as? String == F.priorOnly.next)
        #expect(n["stateAgeSeconds"] is NSNull)
        #expect(try records(n["obligations"]).first?["gapAgeSeconds"] as? Int == 5400)

        let choices = try records(body["decisions"])
        try #require(choices.count == 1)
        #expect(choices[0]["id"] as? String == "DEC-01")
        #expect(choices[0]["revision"] as? Int == 2)
        #expect(choices[0]["options"] as? [String] == F.decision.options)
        let affected = try records(choices[0]["affected"])
        #expect(affected.count == 3)
        for (task, operation) in F.decision.affected {
            let key = try #require(sample.keys[task])
            let link = affected.first { ($0["id"] as? JSONFields)?["task"] as? String == key.task.uuidString }
            #expect(link?["operations"] as? [String] == [operation])
            #expect(try records(row(task)["constraints"]).first?["operation"] as? String == operation)
        }
    }

    @Test func verifiedEmptyCoverageKeepsAllSevenZeros() throws {
        let report = Report(cutoff: F.cutoff, zone: Sample().zone, admitted: .init(), observations: [:])
        let inputs = ReportText(report: report, coverage: .init(), pending: [])
        let bytes = try jsonSection(inputs).render()
        let body = try decodedSection(bytes)
        let counts = try #require(body["counts"] as? [String: Int])
        #expect(counts.count == 7 && counts.values.allSatisfy { $0 == 0 })
        #expect(body["provisional"] as? Bool == false)
        #expect(try records(body["tasks"]).isEmpty)
        #expect(try records(body["projects"]).isEmpty)
        try inputs.validate(inputs.render())
    }

    @Test func historicalDeliveryDoesNotEstablishCurrentClosure() throws {
        let fixed = reportedClosure(F.at(11, 30), at: F.at(11, 30), verified: F.at(11, 31))
        let reopened = Report.Change(kind: .reopened, occurred: F.at(11), verified: F.at(11, 6), evidence: "Reopened")
        for time in [F.at(11, 1), F.at(11, 6), F.at(12, 1)] {
            let claim = reportedClosure(time, dispositions: ["Saved", " "])
            let history = [claim, reopened, reportedClosure(nil, dispositions: [])]
            let before = try jsonSection(closureText(history)).render()
            let after = try jsonSection(closureText(history + [fixed])).render()
            let first = try records(decodedSection(before)["tasks"])
            #expect(first.first?["state"] as? String == "Unverified")
            let last = try records(decodedSection(after)["tasks"])
            #expect(last.first?["state"] as? String == "Task closed")
            #expect(last.first?["stateAgeSeconds"] is NSNull)
            let changes = try records(last.first?["changes"])
            let closed = changes.compactMap { ($0["event"] as? JSONFields)?["closed"] as? JSONFields }
            try #require(closed.count == 3)
            let delivery = try fields(closed[0]["delivery"])
            #expect(delivery["supported"] is NSNull)
            let disputed = try fields(delivery["conflictingClaim"])
            #expect(disputed["secondsSince2001"] as? Double == time.timeIntervalSinceReferenceDate)
            #expect(closed[0]["dispositionStatus"] as? String == "incomplete")
            #expect(closed[0]["dispositions"] as? [String] == ["Saved", " "])
            #expect(closed[1]["dispositionStatus"] as? String == "missing")
            #expect(try fields(closed[1]["delivery"]).values.allSatisfy { $0 is NSNull })
            let proof = try fields(fields(closed[2]["delivery"])["supported"])
            #expect(proof["secondsSince2001"] as? Double == F.at(11, 30).timeIntervalSinceReferenceDate)
        }
    }

    @Test func observationsKeepSeparateClocksAndDateSpecificOffsets() throws {
        let id = Report.TaskID(project: "North", task: UUID())
        let first = try Date.ISO8601FormatStyle().parse("2026-11-01T08:30:00Z").addingTimeInterval(0.125)
        let finding = ObligationHistory.Finding(attempt: UUID(), target: "head", reference: "build")
        let events: [Event] = [
            .init(kind: .enteredState, occurred: first, verified: first.addingTimeInterval(3600), evidence: "Entered"),
            .init(kind: .lostCoverage, occurred: F.at(12, 1), verified: F.at(11), evidence: "Lost"),
            .init(kind: .noOp(finding), occurred: nil, verified: F.at(11, 30), evidence: "No change"),
            .init(kind: .response, occurred: F.at(11, 34), verified: F.at(11, 31), evidence: "Late claim"),
            .init(kind: .progress, occurred: nil, verified: F.at(11, 40), evidence: "Built"),
            .init(kind: .wait(until: F.at(14)), occurred: F.cutoff, verified: F.cutoff, evidence: "Queue"),
        ]
        let section = jsonSection(observationText(id, events: events.reversed()))
        let body = String(decoding: try section.render(), as: UTF8.self)
        #expect(try body.contains("\"supported\":" + jsonTime(first, offset: -25200)))
        #expect(try body.contains("\"verified\":" + jsonTime(first.addingTimeInterval(3600))))
        #expect(try body.contains("\"conflictingClaim\":" + jsonTime(F.at(12, 1)) + ",\"supported\":null"))
        #expect(body.contains(#""occurrence":{"conflictingClaim":null,"supported":null}"#))
        #expect(try body.contains("\"until\":" + jsonTime(F.at(14))))
        #expect(body.contains(#""gapAgeSeconds":3600"#) && body.contains(#""progressAgeSeconds":1200"#))
        #expect(body.contains(#""responseSeconds":null"#) && body.contains(#""recoverySeconds":600"#))
        #expect(body.contains(finding.attempt.uuidString))
    }
}

private func rejectJSONEdits(_ section: ReportJSON, _ edits: [(String, String)]) throws {
    let bytes = try section.render()
    let body = String(decoding: bytes, as: UTF8.self)
    for (from, to) in edits {
        let range = try #require(body.range(of: from, options: .literal), "Missing \(from)")
        let changed = Data(body.replacingCharacters(in: range, with: to).utf8)
        try #require(changed != bytes)
        #expect(throws: DuskError.incompatible, "Replaced \(from) with \(to)") { try section.validate(changed) }
    }
    try section.validate(bytes)
}

private func rejectSubstitution(_ first: ReportJSON, _ second: ReportJSON) throws {
    let a = try first.render()
    let b = try second.render()
    try #require(a != b)
    #expect(throws: DuskError.incompatible) { try first.validate(b) }
    #expect(throws: DuskError.incompatible) { try second.validate(a) }
}

@Suite struct ReportingJSONControls {
    @Test func identityAndStateCountsCannotHideLostRows() throws {
        let sample = Sample()
        let section = jsonSection(try sample.fallback())
        let a = try #require(sample.keys["A"]).task.uuidString
        let b = try #require(sample.keys["B"]).task.uuidString
        let jade = #"{"id":"P10","taskCount":0}"#
        try rejectJSONEdits(section, [
            (a, b), ("," + jade, ""), (jade, jade + "," + jade), (#""P10""#, #""P09""#),
            (#""Paused":0,"#, ""), (#""Running":3"#, #""Running":2"#), (#""unverified":1"#, #""unverified":0"#),
            (#""provisional":true,"#, ""), (#""provisional":true"#, #""provisional":false"#),
            (#""verdictCoverage":"unknown""#, #""verdictCoverage":"verified""#),
            ("issue/17", "pull/7"), ("Parsed batch 4", "Encoded segment 6"), (#""stateAgeSeconds":9000"#, #""stateAgeSeconds":8400"#),
            (#""gapAgeSeconds":5400"#, #""gapAgeSeconds":0"#), ("America/Los_Angeles", "UTC"),
            (try jsonTime(F.cutoff), try jsonTime(F.at(13))), (try jsonTime(F.at(9, 10)), try jsonTime(F.at(9, 11))),
            ("Check the remote job", "Already checked"), ("Restore the source", "Ignore"),
        ])
        var exchanged = sample
        let first = try #require(sample.keys["A"])
        let second = try #require(sample.keys["B"])
        exchanged.facts[first] = sample.facts[second]
        exchanged.facts[second] = sample.facts[first]
        try rejectSubstitution(section, jsonSection(exchanged.fallback()))
        let data = try section.render()
        var merged = try decodedSection(data)
        var tasks = try records(merged["tasks"])
        tasks.removeAll { ($0["id"] as? JSONFields)?["task"] as? String == b }
        try #require(tasks.count == 13)
        merged["tasks"] = tasks
        let fewer = try JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes])
        #expect(throws: DuskError.incompatible) { try section.validate(fewer) }
    }

    @Test func canonicalBytesPreserveTypesKeysAndUnicode() throws {
        var sample = Sample()
        let id = try #require(sample.keys["A"])
        sample.facts[id]?.next = "Café | 雪\nProject"
        let section = jsonSection(try sample.fallback())
        try rejectJSONEdits(section, [
            ("Café", "Cafe\u{301}"), ("雪", #"\u96ea"#), ("{", "{ "), ("{", #"{"extra":true,"#),
            (#""Paused":0"#, #""Paused":0,"Paused":0"#), (#""Paused":0"#, #""Paused":false"#),
            (#""unverified":1"#, #""unverified":1.0"#), (#""provisional":true"#, #""provisional":1"#),
            (#""next":null,"#, ""), (#""order":0"#, #""order":0,"order":1"#),
        ])
        let bytes = try section.render()
        for invalid in [Data(), bytes.dropLast(), bytes + [0xff], bytes + bytes] {
            #expect(throws: DuskError.incompatible) { try section.validate(invalid) }
        }
    }

    @Test func missingOrInconsistentInventoryCannotCertifyEitherView() throws {
        let sample = Sample()
        let empty = Report(cutoff: F.cutoff, zone: sample.zone, admitted: .init(), observations: [:])
        let inputs = try sample.fallback()
        var moved = try #require(inputs.coverage)
        let a = try #require(sample.keys["A"])
        moved.tasks.remove(a)
        moved.tasks.insert(.init(project: "P02", task: a.task))
        let cases: [(Report, Report.Coverage?)] = [(empty, nil), (inputs.report, moved), (inputs.report, sample.scope)]
        for (report, inventory) in cases {
            let text = ReportText(report: report, coverage: inventory, pending: [])
            #expect(throws: DuskError.incompatible) { _ = try text.render() }
            #expect(throws: DuskError.incompatible) { _ = try jsonSection(text).render() }
        }
        let scope = Report.Coverage(projects: ["Café"])
        let report = Report(cutoff: F.cutoff, zone: sample.zone, admitted: scope, observations: [:])
        let other = ReportJSON(report: report, coverage: .init(projects: ["Cafe\u{301}"]), pending: [])
        #expect(throws: DuskError.incompatible) { _ = try other.render() }
    }

    @Test func eachDecisionMustAccountForPreciselyItsOperations() throws {
        let section = jsonSection(try sharedDecision())
        let operations = #"["Compare","Résumé"]"#
        try rejectJSONEdits(section, [
            (operations, #"["Résumé"]"#), (operations, #"["Compare","Compare"]"#),
            (#""operation":"Compare""#, #""operation":"Résumé""#),
            (#""revision":3"#, #""revision":4"#), ("Both steps", "Neither step"),
            ("Décision", "De\u{301}cision"), ("Owner chooses", "Worker chooses"),
            ("Review can continue.", "All work stops."), ("Collect new data", "Reuse the archive"),
        ])
        for bad in [try sharedDecision(secondLink: "Other"), try sharedDecision(secondLink: "De\u{301}cision"),
                    try sharedDecision(affected: "Re\u{301}sume\u{301}"), try sharedDecision(affected: "Publish")] {
            #expect(throws: DuskError.incompatible) { _ = try jsonSection(bad).render() }
        }
        var sample = Sample()
        let key = try #require(sample.keys["E"])
        let step = try #require(sample.facts[key]?.constraints.first)
        sample.facts[key]?.constraints = [step, step]
        #expect(throws: DuskError.incompatible) { _ = try jsonSection(sample.fallback()).render() }
        sample.facts[key]?.constraints = []
        #expect(throws: DuskError.incompatible) { _ = try jsonSection(sample.fallback()).render() }
    }

    @Test func retiredIdentitiesAndOriginalClaimsCannotBeSubstituted() throws {
        let sample = Sample()
        let a = try #require(sample.keys["A"])
        let b = try #require(sample.keys["B"])
        let retired = Report.TaskID(project: "Archive", task: UUID())
        let scope = try sample.fallback().coverage
        func moved(to successor: Report.TaskID) -> ReportJSON {
            let change = Report.Transition(predecessor: retired, successors: [successor], reason: "Moved",
                                            evidence: "Signed", remainingObligations: [], verified: F.at(10))
            return ReportJSON(report: sample.project(transitions: [change]), coverage: scope, pending: [])
        }
        try rejectSubstitution(moved(to: a), moved(to: b))
        try rejectJSONEdits(moved(to: a), [(#""project":"Archive""#, #""project":"Draft""#), ("Signed", "Unsigned")])
        let late = jsonSection(closureText([reportedClosure(F.at(12, 1))], task: a.task))
        try rejectSubstitution(late, jsonSection(closureText([reportedClosure(nil)], task: a.task)))
        try rejectJSONEdits(late, [("Accounted", " "), ("complete", "missing"),
                                   (try jsonTime(F.at(11, 5)), try jsonTime(F.at(11, 4)))])
        func loss(_ claim: Date?) -> ReportJSON {
            let event = Event(kind: .lostCoverage, occurred: claim, verified: F.at(11), evidence: "Offline")
            return jsonSection(observationText(a, events: [event]))
        }
        try rejectSubstitution(loss(nil), loss(F.at(12, 1)))
        try rejectSubstitution(loss(F.at(11)), loss(F.at(11, 1)))
    }

    @Test func bothViewsSurviveRejectionAndALaterAdmissionRead() throws {
        let local = try AdmissionFixture()
        try local.admit()
        try local.select(Candidate(item: "example/review#9", requirements: []))
        let snapshot = try local.readReport()
        let json = snapshot.coverageJSON
        let text = snapshot.fallbackText
        let before = try Data(contentsOf: local.fixture.file)
        let changes = try local.portfolio.database.read { $0.totalChangesCount }
        let original = try json.render()
        let fallback = try text.render()
        let body = try decodedSection(original)
        let tasks = try records(body["tasks"])
        try #require(tasks.count == 1)
        #expect(tasks[0]["aliases"] as? [String] == ["issue:issue-17", "pull:pull-7"])
        #expect(tasks[0]["state"] as? String == "Unverified")
        let pending = try #require(snapshot.pending.first)
        #expect(try records(body["pending"]).first?["selection"] as? String == pending.selection.id.uuidString)
        try rejectJSONEdits(json, [("issue:issue-17", "issue:issue-19"), (pending.selection.id.uuidString, UUID().uuidString)])
        try text.validate(fallback)
        #expect(try text.render() == fallback)
        try rejectEdits(text, [("pull:pull-7", "pull:pull-9")])
        try json.validate(original)
        #expect(try json.render() == original)
        #expect(try Data(contentsOf: local.fixture.file) == before)
        #expect(try local.portfolio.database.read { $0.totalChangesCount } == changes)

        try local.select(Candidate(item: "example/review#11", requirements: []))
        let later = try local.readReport(previous: snapshot, at: F.at(13))
        let bytes = try Data(contentsOf: local.fixture.file)
        let writes = try local.portfolio.database.read { $0.totalChangesCount }
        let updated = try later.coverageJSON.render()
        #expect(try records(decodedSection(updated)["pending"]).count == 2)
        #expect(updated != original)
        #expect(try later.fallbackText.render() != fallback)
        #expect(try snapshot.coverageJSON.render() == original)
        #expect(try snapshot.fallbackText.render() == fallback)
        #expect(try Data(contentsOf: local.fixture.file) == bytes)
        #expect(try local.portfolio.database.read { $0.totalChangesCount } == writes)
    }
}

private func entrySection(
    _ history: [Report.Change], _ entry: Date?, as state: Report.State = .closed, task: UUID = UUID()
) -> ReportJSON {
    let id = Report.TaskID(project: "P01", task: task)
    let coverage = Report.Coverage(projects: [id.project], tasks: [id])
    let facts = Report.Facts(changes: history, scheduling: "Next review slot", entered: entry.map { (state, $0) })
    let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!, admitted: coverage, observations: [id: facts])
    return ReportJSON(report: report, coverage: coverage, pending: [])
}

extension ReportingJSON {
    private func checkEntry(
        _ section: ReportJSON, state: Report.State = .closed, age: TimeInterval?,
        supported: Date? = nil, conflicting: Date? = nil, offset: Int = -28800
    ) throws {
        let bytes = try section.render()
        let rows = try records(decodedSection(bytes)["tasks"])
        try #require(rows.count == 1)
        #expect(rows[0]["state"] as? String == state.rawValue)
        if let age {
            #expect(rows[0]["stateAgeSeconds"] as? TimeInterval == age)
        } else {
            #expect(rows[0]["stateAgeSeconds"] is NSNull)
        }
        let claim = try conflicting.map { try jsonTime($0, offset: offset) } ?? "null"
        let start = try supported.map { try jsonTime($0, offset: offset) } ?? "null"
        let expected = #""entered":{"conflictingClaim":\#(claim),"supported":\#(start)}"#
        #expect(String(decoding: bytes, as: UTF8.self).contains(expected))
    }

    @Test func confirmationsAndReopeningsKeepTheirEstablishedStart() throws {
        let first = reportedClosure(F.at(11), dispositions: F.closure.dispositions, verified: F.at(11),
                                    evidence: "Completed")
        let confirmation = reportedClosure(F.at(11), dispositions: F.closure.dispositions, at: F.at(11, 30),
                                           verified: F.at(11, 30), evidence: "Confirmed")
        let history = [first, confirmation]
        for order in [history, Array(history.reversed())] {
            try checkEntry(entrySection(order, F.at(11, 30)), age: 3600, conflicting: F.at(11, 30))
        }
        try checkEntry(entrySection(history, F.at(11, 59)), age: 3600, conflicting: F.at(11, 59))
        try checkEntry(entrySection([first], F.at(11)), age: 3600, supported: F.at(11))
        try checkEntry(entrySection(history, F.at(11)), age: 3600)
        try checkEntry(entrySection(history, nil), age: 3600)
        try checkEntry(entrySection([first], nil), age: 3600)
        try checkEntry(entrySection([first], F.at(12, 1)), age: 3600)
        try checkEntry(entrySection([first], F.at(11, 30), as: .queued), age: 3600)
        try checkEntry(entrySection([], F.at(11, 50), as: .queued), state: .queued, age: 600, supported: F.at(11, 50))

        let tie = Report.Change(kind: .reopened, occurred: F.at(11), verified: F.at(11, 5), evidence: "Also reopened")
        for order in [[first, tie, confirmation], [tie, first, confirmation]] {
            try checkEntry(entrySection(order, F.at(11, 30)), age: nil, conflicting: F.at(11, 30))
        }
        let reopened = Report.Change(kind: .reopened, occurred: F.at(11, 35), verified: F.at(11, 55), evidence: "Returned")
        let final = reportedClosure(F.at(11, 40), dispositions: F.closure.dispositions, at: F.at(11, 45),
                                    verified: F.at(11, 45), evidence: "Closed again")
        let reclosed = history + [reopened, final]
        try checkEntry(entrySection(reclosed, F.at(11, 45)), age: 900, supported: F.at(11, 45))
        try checkEntry(entrySection(reclosed, F.at(11, 48)), age: 900, conflicting: F.at(11, 48))
    }

    @Test func stateEntryPreservesExactInstantsAcrossOffsetChanges() throws {
        func closed(_ at: Date) -> [Report.Change] {
            [reportedClosure(at, dispositions: F.closure.dispositions, at: at, verified: at, evidence: "Completed")]
        }
        let start = F.at(11)
        let next = Date(timeIntervalSinceReferenceDate: start.timeIntervalSinceReferenceDate.nextUp)
        let fraction = start.addingTimeInterval(0.125)
        for claim in [next, fraction] {
            try checkEntry(entrySection(closed(start), claim), age: 3600, conflicting: claim)
        }
        try checkEntry(entrySection(closed(fraction), fraction), age: 3599.875, supported: fraction)
        try checkEntry(entrySection(closed(F.cutoff), F.cutoff), age: 0, supported: F.cutoff)
        let future = closed(F.cutoff.addingTimeInterval(0.125))
        try checkEntry(entrySection(future, F.cutoff, as: .queued), state: .queued, age: 0, supported: F.cutoff)

        // Both instants read 1:30 AM in Los Angeles.
        let first = try Date.ISO8601FormatStyle().parse("2026-11-01T08:30:00Z")
        let second = first.addingTimeInterval(3600)
        try checkEntry(entrySection(closed(first), first), age: 4793400, supported: first, offset: -25200)
        try checkEntry(entrySection(closed(second), second), age: 4789800, supported: second)
        try checkEntry(entrySection(closed(first), second), age: 4793400, conflicting: second)
    }
}

extension ReportingJSONControls {
    @Test func entryClaimsCannotOverrideTheProjectedAge() throws {
        let task = UUID()
        let first = reportedClosure(F.at(11))
        let confirmed = reportedClosure(F.at(11), at: F.at(11, 30), verified: F.at(11, 30))
        let history = [first, confirmed]
        let disputed = entrySection(history, F.at(11, 30), task: task)
        let missing = entrySection(history, nil, task: task)
        let supported = entrySection([first], F.at(11), task: task)
        let text = ReportText(report: disputed.report, coverage: disputed.coverage, pending: [])
        let fallback = try text.render()
        let later = try jsonTime(F.at(11, 30))
        let earlier = try jsonTime(F.at(11))
        let wrongOffset = try jsonTime(F.at(11, 30), offset: -25200)
        let promoted = #"{"conflictingClaim":null,"supported":\#(later)}"#
        let hidden = #"{"conflictingClaim":null,"supported":null}"#

        func changed(_ section: ReportJSON, entry: String?, age: Int? = nil) throws -> Data {
            let original = try section.render()
            var body = String(decoding: original, as: UTF8.self)
            let start = try #require(body.range(of: #""entered":"#))
            let end = try #require(body.range(of: #""id":"#, range: start.upperBound..<body.endIndex))
            body.replaceSubrange(start.lowerBound..<end.lowerBound, with: entry.map { #""entered":\#($0),"# } ?? "")
            if let age {
                let field = try #require(body.range(of: #""stateAgeSeconds":3600"#))
                body.replaceSubrange(field, with: #""stateAgeSeconds":\#(age)"#)
            }
            let edited = Data(body.utf8)
            try #require(edited != original)
            _ = try decodedSection(edited)
            return edited
        }

        // A raw confirmation used to pass validation beside an age of one hour.
        let unqualified = try changed(missing, entry: later)
        #expect(throws: DuskError.incompatible) { try disputed.validate(unqualified) }
        for entry in [promoted, hidden, #"{"conflictingClaim":\#(wrongOffset),"supported":null}"#,
                      #"{"conflictingClaim":\#(later),"supported":\#(earlier)}"#, #"{"conflictingClaim":\#(later)}"#] {
            let edited = try changed(disputed, entry: entry)
            #expect(throws: DuskError.incompatible) { try disputed.validate(edited) }
        }
        let coordinated = try changed(disputed, entry: promoted, age: 1800)
        #expect(throws: DuskError.incompatible) { try disputed.validate(coordinated) }
        let demoted = try changed(supported, entry: #"{"conflictingClaim":\#(earlier),"supported":null}"#)
        #expect(throws: DuskError.incompatible) { try supported.validate(demoted) }
        for entry: String? in [nil, #"{"supported":null}"#, #"{"conflictingClaim":null,"supported":\#(earlier)}"#] {
            let edited = try changed(missing, entry: entry)
            #expect(throws: DuskError.incompatible) { try missing.validate(edited) }
        }
        try text.validate(fallback)
        #expect(try text.render() == fallback)
    }

    @Test func entryClocksStayWithTheirTasks() throws {
        let a = Report.TaskID(project: "P01", task: UUID())
        let b = Report.TaskID(project: "P01", task: UUID())
        let coverage = Report.Coverage(projects: [a.project], tasks: [a, b])
        let changes = [reportedClosure(F.at(11))]
        func section(_ first: Date, _ second: Date) -> ReportJSON {
            let report = Report(cutoff: F.cutoff, zone: TimeZone(identifier: F.timeZone)!, admitted: coverage, observations: [
                a: .init(changes: changes, entered: (.closed, first)),
                b: .init(changes: changes, entered: (.closed, second)),
            ])
            return ReportJSON(report: report, coverage: coverage, pending: [])
        }
        try rejectSubstitution(section(F.at(11, 30), F.at(11, 59)), section(F.at(11, 59), F.at(11, 30)))
    }
}

@Suite struct ReportingViews {
    @Test func selectionRequiresTrustedFactsAndOneReadableView() {
        typealias Choice = ReportViews.Choice
        #expect(Choice(validFacts: false, primary: .valid, json: .valid, fallback: .valid) == .invalidFacts)
        #expect(Choice(validFacts: true, primary: .valid, json: .valid, fallback: .unavailable) == .primary(includeJSON: true))
        #expect(Choice(validFacts: true, primary: .valid, json: .invalid, fallback: .valid) == .primary(includeJSON: false))
        #expect(Choice(validFacts: true, primary: .invalid, json: .valid, fallback: .valid) == .fallback(includeJSON: true))
        #expect(Choice(validFacts: true, primary: .renderFailed, json: .invalid, fallback: .valid) == .fallback(includeJSON: false))
        for status in [ReportViews.Status.valid, .invalid] {
            #expect(Choice(validFacts: true, primary: .invalid, json: status, fallback: .renderFailed) == .noReadableView)
        }
    }

    @Test func independentInventoryKeepsZeroCountsAndGaps() throws {
        let input = try Sample().fallback()
        let views = ReportViews(report: input.report, coverage: input.coverage, pending: [])
        #expect(views.primaryStatus == .unavailable)
        #expect(views.choice == .fallback(includeJSON: true))
        let json = try #require(views.json)
        let fallback = try #require(views.fallback)
        #expect(try json == jsonSection(input).render())
        #expect(try fallback == input.render())
        let body = try decodedSection(json)
        #expect(try records(body["tasks"]).count == 14)
        #expect(body["provisional"] as? Bool == true)
        #expect(body["executionCoverage"] as? String == "unknown")
        #expect(body["verdictCoverage"] as? String == "unknown")
        let text = String(decoding: fallback, as: UTF8.self)
        #expect(text.contains(#"Project "P10" | Tasks 0"#))
        #expect(text.contains(F.priorOnly.next))
        let empty = Report(cutoff: F.cutoff, zone: input.report.zone, admitted: .init(), observations: [:])
        let verified = ReportViews(report: empty, coverage: .init(), pending: [])
        #expect(verified.choice == .fallback(includeJSON: true))
        #expect(ReportViews(report: empty, coverage: nil, pending: []).choice == .invalidFacts)
    }

    @Test func conflictingClaimsCanAccompanyAnEstablishedStart() throws {
        let late = reportedClosure(F.at(11, 1))
        let correction = reportedClosure(F.at(11, 29), at: F.at(11, 30), verified: F.at(11, 31))
        let input = entrySection([late, correction], F.at(11, 45))
        let views = ReportViews(report: input.report, coverage: input.coverage, pending: [])
        let bytes = try #require(views.json)
        let rows = try records(decodedSection(bytes)["tasks"])
        let row = try #require(rows.first)
        #expect(row["stateAgeSeconds"] as? Int == 1800)
        let entry = try fields(row["entered"])
        #expect(entry["supported"] is NSNull)
        #expect(try fields(entry["conflictingClaim"])["secondsSince2001"] as? Double == F.at(11, 45).timeIntervalSinceReferenceDate)
        let fallback = String(decoding: try #require(views.fallback), as: UTF8.self)
        #expect(fallback.contains("Delivered Unknown | Conflicting delivery claim 2026-12-26T11:01:00-08:00"))
        #expect(fallback.contains("Task closed | State age 30 min"))
    }

    @Test func laterSelectionsLeaveTheCapturedViewsAndStoreAlone() throws {
        let local = try AdmissionFixture()
        try local.admit()
        try local.select(Candidate(item: "example/review#9", requirements: []))
        let snapshot = try local.readReport()
        let before = try Data(contentsOf: local.fixture.file)
        let changes = try local.portfolio.database.read { $0.totalChangesCount }
        let original = snapshot.reportViews
        #expect(original.choice == .fallback(includeJSON: true))
        let originalJSON = try #require(original.json)
        let body = try decodedSection(originalJSON)
        #expect(try records(body["tasks"]).first?["aliases"] as? [String] == ["issue:issue-17", "pull:pull-7"])
        #expect(try records(body["pending"]).count == 1)
        #expect(try Data(contentsOf: local.fixture.file) == before)
        #expect(try local.portfolio.database.read { $0.totalChangesCount } == changes)

        try local.select(Candidate(item: "example/review#11", requirements: []))
        let later = try local.readReport(previous: snapshot, at: F.at(13))
        let bytes = try Data(contentsOf: local.fixture.file)
        let writes = try local.portfolio.database.read { $0.totalChangesCount }
        let updated = later.reportViews
        #expect(updated.choice == original.choice)
        let updatedJSON = try #require(updated.json)
        #expect(try records(decodedSection(updatedJSON)["pending"]).count == 2)
        #expect(updated.json != original.json)
        #expect(updated.fallback != original.fallback)
        let again = snapshot.reportViews
        #expect(again.choice == original.choice)
        #expect(again.json == original.json)
        #expect(again.fallback == original.fallback)
        #expect(try Data(contentsOf: local.fixture.file) == bytes)
        #expect(try local.portfolio.database.read { $0.totalChangesCount } == writes)
    }
}

@Suite struct ReportingViewsControls {
    @Test func renderFailuresStillRequireReadableOutput() throws {
        let input = try sharedDecision()
        let textOnly = ReportViews(report: input.report, coverage: input.coverage, pending: [],
                                   renderJSON: { _ in throw DuskError.incompatible })
        #expect(textOnly.jsonStatus == .renderFailed)
        #expect(textOnly.json == nil)
        #expect(textOnly.choice == .fallback(includeJSON: false))
        #expect(try textOnly.fallback == input.render())
        let unreadable = ReportViews(report: input.report, coverage: input.coverage, pending: [],
                                     renderFallback: { _ in throw DuskError.incompatible })
        #expect(unreadable.jsonStatus == .valid)
        #expect(unreadable.fallbackStatus == .renderFailed)
        #expect(unreadable.choice == .noReadableView)
        #expect(unreadable.json == nil && unreadable.fallback == nil)
        let neither = ReportViews(report: input.report, coverage: input.coverage, pending: [],
                                  renderJSON: { _ in throw DuskError.incompatible },
                                  renderFallback: { _ in throw DuskError.incompatible })
        #expect(neither.choice == .noReadableView)
        #expect(neither.jsonStatus == .renderFailed && neither.fallbackStatus == .renderFailed)
        #expect(neither.json == nil && neither.fallback == nil)
    }

    @Test func inconsistentInventoryOrEvidenceStopsBothRenderers() throws {
        func reject(_ report: Report, _ inventory: Report.Coverage?) {
            var attempts = 0
            func attempted() -> Data {
                attempts += 1
                return Data()
            }
            let views = ReportViews(report: report, coverage: inventory, pending: [],
                                    renderJSON: { _ in attempted() }, renderFallback: { _ in attempted() })
            #expect(attempts == 0)
            #expect(views.choice == .invalidFacts)
            #expect(views.json == nil && views.fallback == nil)
        }
        var sample = Sample()
        let input = try sample.fallback()
        let inventory = try #require(input.coverage)
        reject(input.report, nil)
        reject(input.report, sample.scope)
        var other = inventory
        other.projects.remove("P10")
        other.projects.insert("P11")
        reject(input.report, other)
        let task = try #require(sample.keys["E"])
        other = inventory
        other.tasks.remove(task)
        other.tasks.insert(.init(project: task.project, task: UUID()))
        reject(input.report, other)
        let cafe = Report(cutoff: F.cutoff, zone: sample.zone, admitted: .init(projects: ["Café"]), observations: [:])
        reject(cafe, .init(projects: ["Cafe\u{301}"]))
        let step = try #require(sample.facts[task]?.constraints.first)
        sample.facts[task]?.constraints = [step, step]
        reject(sample.project(), inventory)
        sample.facts[task]?.constraints = []
        reject(sample.project(), inventory)
        for bad in [try sharedDecision(secondLink: "De\u{301}cision"), try sharedDecision(affected: "Re\u{301}sume\u{301}"),
                    try sharedDecision(affected: "Publish")] {
            reject(bad.report, bad.coverage)
        }
        let invalid = Report(cutoff: Date(timeIntervalSinceReferenceDate: .infinity), zone: sample.zone,
                             admitted: .init(), observations: [:])
        reject(invalid, .init())
    }

    @Test func finalBytesAreCheckedIndependently() throws {
        let sample = Sample()
        let input = try sample.fallback()
        let json = try jsonSection(input).render()
        let text = try input.render()
        func replacing(_ bytes: Data, _ old: String, _ new: String) throws -> Data {
            let body = String(decoding: bytes, as: UTF8.self)
            let range = try #require(body.range(of: old, options: .literal), "Missing \(old)")
            let changed = Data(body.replacingCharacters(in: range, with: new).utf8)
            try #require(changed != bytes)
            return changed
        }
        let a = try #require(sample.keys["A"]).task.uuidString
        let b = try #require(sample.keys["B"]).task.uuidString
        for (old, new) in [(a, b), ("issue/17", "pull/7"), (#""provisional":true"#, #""provisional":false"#),
                           (#""stateAgeSeconds":9000"#, #""stateAgeSeconds":900"#), ("Capture", "Import")] {
            let bad = try replacing(json, old, new)
            let views = ReportViews(report: input.report, coverage: input.coverage, pending: [], renderJSON: { _ in bad })
            #expect(views.jsonStatus == .invalid && views.json == nil)
            #expect(views.choice == .fallback(includeJSON: false))
            #expect(views.fallback == text)
        }
        for (old, new) in [("Guide reopened", "Guide closed"), ("Gap age 90 min", "Gap age 0 min"),
                           ("Progress age 5 min", "Progress age Unknown"), ("Revision 2", "Revision 1")] {
            let bad = try replacing(text, old, new)
            let views = ReportViews(report: input.report, coverage: input.coverage, pending: [], renderFallback: { _ in bad })
            #expect(views.fallbackStatus == .invalid && views.jsonStatus == .valid)
            #expect(views.choice == .noReadableView)
            #expect(views.json == nil && views.fallback == nil)
        }
    }

    @Test func pendingSelectionsMustMatchTheSameSnapshot() throws {
        let local = try AdmissionFixture()
        try local.admit()
        try local.select(Candidate(item: "example/review#9", requirements: []))
        let snapshot = try local.readReport()
        try #require(snapshot.pending.count == 1)
        let report = snapshot.report
        let inventory = snapshot.coverage
        let duplicate = ReportViews(report: report, coverage: inventory, pending: snapshot.pending + snapshot.pending)
        #expect(duplicate.choice == .invalidFacts)
        let stale = ReportViews(report: report, coverage: inventory, pending: snapshot.pending,
                                renderJSON: { _ in try ReportJSON(report: report, coverage: inventory, pending: []).render() },
                                renderFallback: { _ in try ReportText(report: report, coverage: inventory, pending: []).render() })
        #expect(stale.jsonStatus == .invalid && stale.fallbackStatus == .invalid)
        #expect(stale.choice == .noReadableView)
        #expect(stale.json == nil && stale.fallback == nil)
    }
}

private extension AdmissionFixture {
    mutating func missSelections(_ numbers: Set<Int>, reason: DuskError = .observation) {
        let client = Self.stub()
        repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
            let number = try GitHubItem(candidate.pullRequest ?? candidate.item).number
            if numbers.contains(number) { throw reason }
            return try client.observe(project, candidate, projects, &progress)
        })
    }

    func capture(_ second: Int, previous: ReportingSnapshot? = nil) throws -> ReportingSnapshot {
        try readReport(previous: previous, at: Date(timeIntervalSince1970: Double(second)))
    }
}

private extension ReportingSnapshot {
    func selectionCheck(_ task: ReviewTask) throws -> ObligationHistory {
        let row = try #require(report.rows.first { $0.id.task == task.id })
        #expect(row.state == .unverified && row.age == nil)
        let check = try #require(row.obligations.first { $0.key.contains(task.target.pullID) })
        #expect(check.key.contains(task.target.head.commit))
        #expect(check.value.state == nil && check.value.progress == nil)
        return check.value
    }
}

@Suite struct ReportingSelectionHistory {
    @Test func eachReviewKeepsItsFirstDetectionAndHourlyChecks() throws {
        for failed: Set<Int> in [[7], [9], [7, 9], []] {
            var local = try AdmissionFixture()
            let (a, b) = try local.admitPair()
            let uses = try local.records.uses
            try local.submit(.pause)
            local.time = 120
            local.missSelections(failed)
            let resumed = try local.submit(.resume(local.expected))
            try #require(resumed.kind == .committed)
            let request = try #require(resumed.requestID)
            local.time = 180
            let repeated = try local.submit(.refresh(.init(selection: a.selection)))
            try #require(repeated.kind == (failed.contains(7) ? .refused : .committed))
            let checks: [ObligationHistory.Check] = [
                .investigateGap, .verifyCause, .reassessHealthAndAlternatives, .correctOrJustify, .reassessHourly
            ]
            for hour in 1...4 {
                for offset in [-1, 0] {
                    let elapsed = hour * 3600 + offset
                    let snapshot = try local.capture(120 + elapsed)
                    let views = snapshot.reportViews
                    let text = String(decoding: try #require(views.fallback), as: UTF8.self)
                    let rows = try records(decodedSection(#require(views.json))["tasks"])
                    #expect(rows.count == 2 && snapshot.report.unverified == 2)
                    for task in [a, b] {
                        let block = try taskBlock(task.id, in: text)
                        let json = try #require(rows.first { try fields($0["id"])["task"] as? String == task.id.uuidString })
                        let obligations = try records(json["obligations"])
                        let reason = DuskError.observation.rawValue
                        guard failed.contains(task.target.number) else {
                            #expect(obligations.isEmpty && !block.contains(reason))
                            continue
                        }
                        #expect(block.contains(reason))
                        #expect(obligations.first?["gapAgeSeconds"] as? Int == elapsed)
                        let history = try snapshot.selectionCheck(task)
                        let gap = try #require(history.gap)
                        #expect(gap.elapsed == Double(elapsed))
                        #expect(gap.checks(after: nil, gap: true) == Array(checks.prefix(1 + elapsed / 3600)))
                        #expect(history.events.count == (task.id == a.id ? 2 : 1))
                        let event = try #require(history.events.first)
                        #expect(event.occurred == nil && event.verified == Date(timeIntervalSince1970: 120))
                        #expect(event.evidence.contains(request.uuidString))
                        #expect(event.evidence.contains(task.selection.uuidString))
                        #expect(event.evidence.contains(reason))
                    }
                }
            }
            #expect(try local.records.uses == uses)
            #expect(try local.records.intents.isEmpty)
        }
    }

    @Test func anUnrelatedWriteDoesNotInvalidateDetectionOnTheOriginalSelection() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let action = Change.refresh(.init(selection: task.selection))
        local.time = 120
        local.missSelections([7])
        let delayed = try local.prepare(action).decide()
        try local.submit(.pause)
        guard case .recorded(let reply, _) = try local.environment.persist(delayed) else {
            Issue.record("Missing stale receipt.")
            return
        }
        try #require(reply.kind == .refused)
        let snapshot = try local.capture(180)
        let ref = try #require(snapshot.evidence.last)
        #expect(ref.rechecked == [task.selection] && ref.sourceRevision == ref.revision - 2)
        #expect(try snapshot.selectionCheck(task).gap?.elapsed == 60.0)
        let early = try local.capture(119).selectionCheck(task)
        #expect(early.gap == nil && early.events.isEmpty)
    }

    @Test func sameSecondLossClearanceAndRecurrenceSurviveReopening() throws {
        let disk: Fixture
        let original: ReportingSnapshot
        let bytes: ReportViews
        do {
            var local = try AdmissionFixture()
            try local.admit()
            disk = local.fixture
            let task = try local.task
            let action = Change.refresh(.init(selection: task.selection))
            let request = UUID()
            local.missSelections([7], reason: .identity)
            let refused = try local.submit(action, id: request)
            try #require(refused.kind == .refused)
            original = try local.capture(100)
            bytes = original.reportViews
            local.repository = AdmissionFixture.stub()
            try local.select()
            let clear = try local.capture(100, previous: original)
            let history = try clear.selectionCheck(task)
            #expect(history.gap == nil)
            #expect(history.events.count == 2)
            #expect(try local.submit(action, id: request) == refused)
            #expect(try local.records.revision == clear.revision)
            local.missSelections([7])
            try #require(local.submit(action).kind == .refused)
            local.repository = AdmissionFixture.stub(verified: false)
            try local.refresh()
            #expect(try !local.selection.ready)
            let settled = try local.capture(100, previous: clear).selectionCheck(task)
            #expect(settled.gap == nil && settled.events.count == 4)
            local.missSelections([7])
            try #require(local.submit(action).kind == .refused)
        }
        let reopened = try AdmissionFixture(disk)
        let last = try reopened.capture(130)
        let history = try last.selectionCheck(reopened.task)
        #expect(history.events.map { $0.verified } == Array(repeating: Date(timeIntervalSince1970: 100), count: 5))
        #expect(history.gap?.elapsed == 30.0)
        #expect(history.events.first?.evidence.contains(DuskError.identity.rawValue) == true)
        #expect(history.events.last?.evidence.contains(DuskError.observation.rawValue) == true)
        #expect(original.reportViews.json == bytes.json && original.reportViews.fallback == bytes.fallback)
    }

    @Test func repeatedAdmissionDoesNotEraseAnEarlierHoldOrSettleReassessment() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let uses = try local.records.uses
        local.missSelections([7])
        try #require(local.submit(.refresh(.init(selection: task.selection))).kind == .refused)
        local.time = 110
        local.repository = AdmissionFixture.stub(title: "New scope")
        try local.refresh()
        let relay = try local.relay(.material)
        try local.fixture.reference.retainTurn(relay.record)
        try #require(local.submit(.recordAssessment(relay)).kind == .committed)
        local.time = 600
        let again = try Admission(expected: local.expected, selection: task.selection,
                                  revision: local.selection.revision, grant: task.admissionGrant)
        try #require(local.submit(.admit(again)).reference == task.id.uuidString)
        #expect(try local.records.uses == uses)
        let settled = try local.capture(600)
        #expect(try settled.selectionCheck(task).events.count == 2)
        local.missSelections([7])
        try #require(local.submit(.refresh(.init(selection: task.selection))).kind == .refused)
        let current = try local.capture(660, previous: settled)
        let history = try current.selectionCheck(task)
        #expect(history.gap?.elapsed == 60.0 && history.events.count == 3)
        let required = try local.records.obligations.filter { $0.disposition == .required }
        try #require(required.count == 2)
        for snapshot in [settled, current] {
            let row = try #require(snapshot.report.rows.first)
            let views = snapshot.reportViews
            let text = String(decoding: try #require(views.fallback), as: UTF8.self)
            let json = String(decoding: try #require(views.json), as: UTF8.self)
            for obligation in required {
                #expect(row.facts.next?.contains(obligation.nextCheck) == true)
                #expect(text.contains(obligation.nextCheck) && json.contains(obligation.nextCheck))
            }
            #expect(row.obligations.values.allSatisfy { $0.progress == nil })
            #expect(row.obligations.values.filter { $0.gap != nil }.count == (snapshot.revision == current.revision ? 1 : 0))
        }
    }
}

/// Change one stored link and verify that the original value really was present.
private extension Database {
    func replaceField(_ column: String, in table: String, where condition: String,
                      from original: String, to replacement: String) throws {
        let stored = try Data.fetchOne(self, sql: "SELECT \(column) FROM \(table) WHERE \(condition)")
        let bytes = try #require(stored)
        let body = String(decoding: bytes, as: UTF8.self)
        let range = try #require(body.range(of: original))
        let edited = Data(body.replacingCharacters(in: range, with: replacement).utf8)
        try #require(edited != bytes)
        try changeOneRow("UPDATE \(table) SET \(column)=? WHERE \(condition)", arguments: [edited])
    }
}

@Suite struct ReportingSelectionHistoryControls {
    @Test func admissionRequiresItsOriginalCommandObservationAndCharge() throws {
        for field in ["caller", "request", "reference", "disposition", "selection", "permission", "revision",
                      "history", "evidence selection", "task", "target", "grant", "operation", "use", "missing"] {
            let local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            let initial = try local.capture(100)
            let admission = try #require(initial.evidence.first { $0.task == task.id })
            let key = "revision=\(admission.revision)"
            let other = UUID().uuidString
            try local.portfolio.database.write { db in
                let grant = task.admissionGrant.uuidString
                let selection = task.selection.uuidString
                switch field {
                case "caller": try db.changeOneRow("UPDATE receipts SET caller='other' WHERE \(key)")
                case "request": try db.replaceField("reply", in: "receipts", where: key,
                                                    from: admission.request.uuidString, to: other)
                case "reference": try db.replaceField("reply", in: "receipts", where: key,
                                                      from: task.id.uuidString, to: other)
                case "disposition": try db.replaceField("reply", in: "receipts", where: key, from: "committed", to: "refused")
                case "selection": try db.replaceField("normalized", in: "receipts", where: key, from: selection, to: other)
                case "permission": try db.replaceField("normalized", in: "receipts", where: key, from: grant, to: other)
                case "revision": try db.replaceField("normalized", in: "receipts", where: key,
                                                     from: #""revision":1"#, to: #""revision":2"#)
                case "history": try db.replaceField("normalized", in: "receipts", where: key,
                                                    from: initial.history.uuidString, to: other)
                case "evidence selection": try db.replaceField("body", in: "evidence", where: key,
                                                               from: #""selection":"\#(selection)""#, to: #""selection":"\#(other)""#)
                case "task": try db.replaceField("body", in: "evidence", where: key, from: task.id.uuidString, to: other)
                case "target": try db.replaceField("body", in: "evidence", where: key, from: task.target.pullID, to: "other")
                case "grant": try db.replaceField("body", in: "grants", where: "id='\(grant)'", from: selection, to: other)
                case "operation": try db.changeOneRow("UPDATE grantUses SET operation=?", arguments: [other])
                case "use": try db.replaceField("body", in: "grantUses", where: "permission='\(grant)'",
                                                from: task.id.uuidString, to: other)
                default: try db.changeOneRow("DELETE FROM grantUses")
                }
            }
            #expect(throws: DuskError.incompatible, "Changed \(field)") { _ = try local.capture(600, previous: initial) }
        }
    }

    @Test func aRepeatCannotReplaceAnAdmissionAttributedToAPendingPeer() throws {
        let local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let first = try local.records.revision
        try local.select(Candidate(item: "example/review#9", requirements: []))
        let peer = try #require(local.records.selections.last)
        let again = try Admission(expected: local.expected, selection: task.selection,
                                  revision: local.selection.revision, grant: task.admissionGrant)
        try #require(local.submit(.admit(again)).reference == task.id.uuidString)
        let original = try local.capture(100)
        try #require(original.pending.map(\.selection.id) == [peer.id])
        try local.portfolio.database.write { db in
            try db.replaceField("body", in: "evidence", where: "revision=\(first)",
                                from: #""selection":"\#(task.selection)""#, to: #""selection":"\#(peer.id)""#)
        }
        #expect(throws: DuskError.incompatible) { _ = try local.capture(100, previous: original) }
    }

    @Test func aPeerOrRejectedRequestAloneCannotCreateALoss() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        try local.select(Candidate(item: "example/review#9", requirements: []))
        try local.submit(.pause)
        local.missSelections([9])
        try local.submit(.resume(local.expected))
        let invalid = Refresh(selection: task.selection, revision: 0, requirements: [])
        try #require(local.submit(.refresh(invalid)).kind == .refused)
        let snapshot = try local.capture(200)
        #expect(snapshot.pending.map(\.selection.gap) == [.observation])
        #expect(snapshot.report.rows.count == 1)
        #expect(snapshot.report.rows.first?.obligations.isEmpty == true)
        let text = String(decoding: try #require(snapshot.reportViews.fallback), as: UTF8.self)
        #expect(try !taskBlock(task.id, in: text).contains(DuskError.observation.rawValue))
    }

    @Test func aKeyedHoldOutweighsTheGeneralReasonAndNeedsAnExactSource() throws {
        for change in ["generic", "missing", "earlier", "peer", "future"] {
            var local = try AdmissionFixture()
            let (task, peer) = try local.admitPair()
            try local.submit(.pause)
            local.missSelections([7])
            let earlierReply: Reply?
            if change == "earlier" {
                local.time = 110
                let failed = try local.submit(.refresh(.init(selection: task.selection)))
                try #require(failed.kind == .refused)
                earlierReply = failed
            } else {
                earlierReply = nil
            }
            local.time = 120
            let receipt = try local.submit(.resume(local.expected))
            let revision = try #require(receipt.revision)
            let key = "revision=\(revision)"
            let selection = task.selection.uuidString
            let hold = DuskError.observation.rawValue
            let intact = try local.capture(180)
            let intactText = String(decoding: try #require(intact.reportViews.fallback), as: UTF8.self)
            let intactBlock = try taskBlock(task.id, in: intactText)
            #expect(intactBlock.contains(hold) && !intactBlock.contains(DuskError.identity.rawValue))
            #expect(try !taskBlock(peer.id, in: intactText).contains(hold))
            let intactHistory = try intact.selectionCheck(task)
            #expect(intactHistory.gap?.elapsed == (change == "earlier" ? 70 : 60))
            #expect(intactHistory.events.count == (change == "earlier" ? 2 : 1))
            #expect(intactHistory.events.map { Int($0.verified.timeIntervalSince1970) }
                    == (change == "earlier" ? [110, 120] : [120]))
            #expect(intactHistory.events.allSatisfy {
                if case .lostCoverage = $0.kind { return $0.evidence.contains(hold) }
                return false
            })
            if let earlierReply {
                let earlierEvidence = try local.choiceEvidence(earlierReply)
                try #require(earlierEvidence.selection == task.selection && earlierEvidence.gap == .observation)
                try #require(earlierReply.revision != receipt.revision)
            }
            #expect(intact.reportViews.choice == .fallback(includeJSON: true))
            if change == "missing" || change == "earlier" {
                let original = try local.choiceEvidence(receipt)
                try #require(original.rechecked.contains(task.selection))
                try #require(original.holds[selection] == .observation)
                try local.removeHold(receipt, recipient: task.selection, reason: .observation)
                let edited = try local.choiceEvidence(receipt)
                try #require(edited.rechecked == original.rechecked)
                try #require(edited.observations == original.observations)
                #expect(throws: DuskError.incompatible) { _ = try local.capture(180) }
                continue
            }
            try local.portfolio.database.write { db in
                switch change {
                case "generic":
                    try db.replaceField("body", in: "evidence", where: key, from: "{",
                                        to: #"{"gap":"\#(DuskError.identity.rawValue)","#)
                case "peer":
                    try db.replaceField("body", in: "evidence", where: key,
                                        from: #""rechecked":["\#(selection)""#, to: #""rechecked":["\#(UUID())""#)
                case "future":
                    try db.replaceField("body", in: "evidence", where: key,
                                        from: #""sourceRevision":\#(revision - 1)"#, to: #""sourceRevision":\#(revision + 1)"#)
                default: throw DuskError.invalidInput
                }
            }
            if change == "peer" || change == "future" {
                #expect(throws: DuskError.incompatible) { _ = try local.capture(180) }
                continue
            }
            let snapshot = try local.capture(180)
            let text = String(decoding: try #require(snapshot.reportViews.fallback), as: UTF8.self)
            let block = try taskBlock(task.id, in: text)
            #expect(block.contains(hold) && !block.contains(DuskError.identity.rawValue))
            #expect(try !taskBlock(peer.id, in: text).contains(hold))
            let history = try snapshot.selectionCheck(task)
            #expect(history.gap?.elapsed == 60)
            #expect(history.events.count == 1)
        }
    }

    @Test func staleAndConflictingSamplesKeepTheirReasonWithoutInventingAge() throws {
        for delayed in [true, false] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            let action = Change.refresh(.init(selection: task.selection))
            local.time = 130
            local.missSelections([7], reason: .identity)
            let proposal = try local.prepare(action).decide()
            local.time = 140
            local.repository = AdmissionFixture.stub()
            try local.refresh()
            if delayed {
                guard case .recorded(let reply, _) = try local.environment.persist(proposal) else {
                    Issue.record("The delayed observation was not committed.")
                    return
                }
                try #require(reply.kind == .refused)
            } else {
                local.time = 130
                local.missSelections([7], reason: .identity)
                try #require(local.submit(action).kind == .refused)
            }
            try #require(local.selection.gap == .identity)
            let snapshot = try local.capture(200)
            let history = try snapshot.selectionCheck(task)
            #expect(history.gap == nil)
            #expect(history.events.first?.verified == Date(timeIntervalSince1970: 130))
            #expect(history.events.first?.evidence.contains(DuskError.identity.rawValue) == true)
            local.repository = AdmissionFixture.stub()
            local.time = 210
            try local.refresh()
            let fresh = try local.capture(220, previous: snapshot).selectionCheck(task)
            #expect(fresh.events.count == 2 && fresh.gap == nil)
        }
        let time = F.at(11)
        let loss = Event(kind: .lostCoverage, occurred: nil, verified: time, evidence: "Missing")
        let restored = Event(kind: .restoredCoverage, occurred: nil, verified: time, evidence: "Seen")
        for events in [[loss, restored], [restored, loss]] {
            #expect(ObligationHistory(events: events, at: F.cutoff).gap?.start == time)
        }
    }

    @Test func aPullAliasCannotClearAnIssueOnlySelection() throws {
        var local = try AdmissionFixture()
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, _, projects, progress in
            let read = try normal.observe(project, AdmissionFixture.item, projects, &progress)
            var check = ObservationProgress(repository: read.target.repository, pullID: read.target.pullID, number: 7)
            check.resolvedPull = (read.target.pullID, 7)
            check.reverseReadOrder = DispatchTime.now().uptimeNanoseconds
            progress = check
            return read
        })
        let original = local.repository
        try local.register()
        try local.select(.init(item: "example/review#17", requirements: []))
        let command = try local.allowAdmission()
        try #require(local.submit(.admit(command)).kind == .committed)
        let task = try local.task
        local.missSelections([17])
        try #require(local.submit(.refresh(.init(selection: task.selection))).kind == .refused)
        local.repository = normal
        local.time = 110
        let alias = try Choice(expected: local.expected, project: "review", candidate: AdmissionFixture.item)
        try #require(local.submit(.select(alias)).kind == .refused)
        let held = try local.capture(120).selectionCheck(task)
        #expect(held.gap?.elapsed == 20.0)
        local.time = 130
        local.repository = original
        try local.refresh()
        let resolved = try local.capture(140).selectionCheck(task)
        #expect(resolved.gap == nil && resolved.events.count == 3)
    }

    @Test func aPartialOrStaleConfirmationCannotDateRestoration() throws {
        for partial in [true, false] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            let action = Change.refresh(.init(selection: task.selection))
            local.missSelections([7])
            try #require(local.submit(action).kind == .refused)
            local.repository = AdmissionFixture.stub()
            local.time = 120
            try local.select()
            let revision = try local.records.revision
            try local.portfolio.database.write { db in
                try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                    from: partial ? "fetchStarted" : #""sourceRevision":\#(revision - 1)"#,
                                    to: partial ? "unknownStart" : #""sourceRevision":\#(revision - 2)"#)
            }
            local.time = 130
            let later = try local.submit(action)
            let history = try local.capture(140).selectionCheck(task)
            #expect(history.events.count == 2 && history.gap == nil)
            let last = try #require(history.events.last)
            let request = try #require(later.requestID)
            #expect(last.evidence.contains(request.uuidString))
            #expect(last.verified == Date(timeIntervalSince1970: 130))
        }
    }

    @Test func bothViewsRejectAlteredSelectionEvidenceAndClocks() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        local.missSelections([7])
        let reply = try local.submit(.refresh(.init(selection: task.selection)))
        try #require(reply.kind == .refused)
        let snapshot = try local.capture(3700)
        let views = snapshot.reportViews
        let json = try #require(views.json)
        let text = String(decoding: try #require(views.fallback), as: UTF8.self)
        #expect(text.contains("Gap age 60 min"))
        #expect(text.contains(DuskError.observation.rawValue))
        let row = try #require(records(decodedSection(json)["tasks"]).first)
        let obligations = try records(row["obligations"])
        #expect(obligations.first?["gapAgeSeconds"] as? Int == 3600)
        let entry = try #require(obligations.first)
        let events = try records(entry["events"])
        let event = try #require(events.first)
        let evidence = try #require(event["evidence"] as? String)
        let revision = try #require(reply.revision)
        let edits = [(DuskError.observation.rawValue, DuskError.identity.rawValue),
                     (task.selection.uuidString, UUID().uuidString),
                     ("source revision \(revision - 1)", "source revision 0"),
                     ("receipt revision \(revision)", "receipt revision 0")]
        for (source, _) in edits { #expect(evidence.contains(source) && text.contains(source)) }
        let line = try #require(text.split(separator: "\n").first { $0.contains("Observation lost") })
        let encoded = try JSONSerialization.data(withJSONObject: event, options: [.sortedKeys, .withoutEscapingSlashes])
        try rejectEdits(snapshot.fallbackText, edits + [(String(line) + "\n", ""), ("Gap age 60 min", "Gap age 30 min")])
        try rejectJSONEdits(snapshot.coverageJSON, edits + [(String(decoding: encoded, as: UTF8.self), ""),
                                                           (#""gapAgeSeconds":3600"#, #""gapAgeSeconds":1800"#)])
        #expect(snapshot.reportViews.json == json)
    }
}

private extension AdmissionFixture {
    mutating func loseSelection(at second: Int64, reason: DuskError = .observation) throws {
        time = second
        missSelections([7], reason: reason)
        let reply = try submit(.refresh(.init(selection: task.selection)))
        try #require(reply.kind == .refused)
        try #require(selection.gap == reason)
    }

    mutating func supplyPrerequisites(_ checks: [Check]) {
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            var read = try normal.observe(project, candidate, projects, &progress)
            read.prerequisites = checks
            return read
        })
    }

    /// Supply delivery terms when the initial selection is meant to verify a merged PR.
    mutating func admitWithDelivery(proofInput: Bool = true) throws {
        let item = "example/review#8"
        var check = Check(requirement: "example/review#22", result: "Linked merged delivery", verified: true,
                          evidence: Check.Delivery.evidence(item: item, head: Self.head, merge: Self.tree),
                          next: "Check delivery.", outcome: .mergedDelivery, issueID: "issue-22",
                          delivery: .init(item: item, id: "pull-8", head: Self.head, merge: Self.tree),
                          proofReadOrder: 10)
        supplyPrerequisites([check])
        try register()
        try select(proofInput ? Candidate(item: Self.item.item,
                                          requirements: [Self.amendment(22).proof]) : Self.item)
        let command = try allowAdmission()
        check.proofReadOrder = 20
        supplyPrerequisites([check])
        try #require(submit(.admit(command)).kind == .committed)
    }
}

@Suite struct ReportingAdmissionRecovery {
    @Test func aFreshReadSettlesTheHoldDespiteClockRollback() throws {
        for second: Int64 in [110, 120, 121] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            try local.loseSelection(at: 120)
            let lost = try local.capture(120)
            local.time = second
            local.repository = AdmissionFixture.stub()
            try local.refresh()
            try #require(local.selection.gap == nil)
            let clear = try local.capture(131, previous: lost)
            let history = try clear.selectionCheck(task)
            #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120.0, Double(second)])
            #expect(history.gap == nil)
            let text = String(decoding: try #require(clear.reportViews.fallback), as: UTF8.self)
            let json = String(decoding: try #require(clear.reportViews.json), as: UTF8.self)
            #expect(text.contains("Observation restored") && json.contains("restoredCoverage"))
            #expect(!text.contains("Refresh selection") && !json.contains("Refresh selection"))
            #expect(try lost.selectionCheck(task).gap?.elapsed == 0.0)
        }
    }

    @Test func recurrenceUsesItsOwnDetectionAfterReopening() throws {
        let disk: Fixture
        do {
            var local = try AdmissionFixture()
            try local.admit()
            disk = local.fixture
            try local.loseSelection(at: 120, reason: .identity)
            local.time = 110
            local.repository = AdmissionFixture.stub()
            try local.refresh()
            try local.loseSelection(at: 130)
            try local.loseSelection(at: 140)
        }
        let local = try AdmissionFixture(disk)
        let task = try local.task
        let early = try local.capture(3720)
        let history = try early.selectionCheck(task)
        #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120.0, 110.0, 130.0, 140.0])
        #expect(history.gap?.elapsed == 3590.0)
        #expect(history.gap?.checks(after: nil, gap: true) == [.investigateGap])
        let due = try local.capture(3730, previous: early).selectionCheck(task)
        #expect(due.gap?.checks(after: early.report.cutoff, gap: true) == [.verifyCause])
        try rejectEdits(early.fallbackText, [("Gap age 3590.0 s", "Gap age 60 min"), ("Observation restored", "Observation lost")])
        try rejectJSONEdits(early.coverageJSON, [(#""gapAgeSeconds":3590"#, #""gapAgeSeconds":3600"#),
                                                 ("restoredCoverage", "lostCoverage")])
    }

    @Test func aFutureRecoveryCannotSettleOrDateAnEarlierGap() throws {
        for recur in [false, true] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            try local.loseSelection(at: 120, reason: .identity)
            local.time = 126
            local.repository = AdmissionFixture.stub()
            try local.refresh()
            if recur { try local.loseSelection(at: 130) }
            let early = try local.capture(125)
            let history = try early.selectionCheck(task)
            #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120.0])
            #expect(history.gap == nil)
            let action = "Refresh selection \(task.selection). \(DuskError.identity.rawValue)"
            let text = String(decoding: try #require(early.reportViews.fallback), as: UTF8.self)
            let json = String(decoding: try #require(early.reportViews.json), as: UTF8.self)
            #expect(text.contains(action) && text.contains("Gap age Unknown"))
            #expect(json.contains(action) && json.contains(#""gapAgeSeconds":null"#))
            #expect(!text.contains("Observation restored") && !json.contains("restoredCoverage"))
            let clear = try local.capture(126, previous: early)
            #expect(try clear.selectionCheck(task).events.count == 2)
            #expect(clear.report.rows.first?.facts.next?.contains("Refresh selection") == false)
            if recur { #expect(try local.capture(130).selectionCheck(task).gap?.elapsed == 0.0) }
        }
    }

    @Test func repeatedLossCannotDateADisputedDetection() throws {
        var local = try AdmissionFixture()
        try local.admit()
        local.time = 140
        try local.refresh()
        try local.loseSelection(at: 130)
        try local.loseSelection(at: 150)
        let snapshot = try local.capture(200)
        let history = try snapshot.selectionCheck(local.task)
        #expect(history.events.count == 2 && history.gap == nil)
        #expect(snapshot.reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func onlyTheFirstAdmissionChargesAuthority() throws {
        for launch in [false, true] {
            let local = try AdmissionFixture()
            try local.register()
            let permission = try local.delegate([AdmissionFixture.item])
            try #require(local.submit(local.delegated(permission)).kind == .committed)
            let grant = try local.allowAdmission().grant
            let request = UUID()
            let pause = try launch ? local.portfolio.startPaused(request: request) : local.submit(.pause, id: request)
            try #require(local.submit(.resume(local.expected)).kind == .committed)
            if launch { #expect(try local.portfolio.startPaused(request: request) == pause) }
            let selection = try local.selection
            func admit() throws -> Reply {
                try local.submit(.admit(.init(expected: local.expected, selection: selection.id,
                                              revision: selection.revision, grant: grant)))
            }
            let first = try admit()
            try #require(first.kind == .committed)
            try #require(local.submit(local.assignment()).kind == .committed)
            let uses = try local.records.uses
            #expect(try admit().reference == first.reference)
            #expect(try local.records.uses == uses)
            try #require(local.submit(.revoke(.init(grant: grant))).kind == .committed)
            let snapshot = try local.capture(501)
            #expect(snapshot.reportViews.choice == .fallback(includeJSON: true))
            #expect(snapshot.reviews.count == 1 && !snapshot.dispatchPaused)
        }
    }

    @Test func emptyAndIndependentlyResampledPrerequisitesAreValid() throws {
        var empty = try AdmissionFixture()
        empty.supplyPrerequisites([])
        try empty.admit()
        #expect(try empty.task.prerequisites.isEmpty)
        #expect(try empty.capture(101).reportViews.choice == .fallback(includeJSON: true))
        var local = try AdmissionFixture()
        try local.admitWithDelivery()
        let check = try #require(local.task.prerequisites.first)
        #expect(check.proofReadOrder == 10 && check.delivery?.merge == nil)
        #expect(try local.capture(101).reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func aSameSecondReversionStillNeedsAssessmentUntilReviewed() throws {
        for finding: Assessment.Finding in [.noImpact, .material] {
            var local = try AdmissionFixture()
            try local.admit()
            local.repository = AdmissionFixture.stub(title: "Changed")
            try local.refresh()
            local.repository = AdmissionFixture.stub()
            try local.refresh()
            let pending = try local.capture(100)
            #expect(pending.report.rows.first?.obligations.count == 1)
            let relay = try local.relay(finding)
            try local.fixture.reference.retainTurn(relay.record)
            try #require(local.submit(.recordAssessment(relay)).kind == .committed)
            try local.loseSelection(at: 110)
            let after = try local.capture(130, previous: pending)
            let row = try #require(after.report.rows.first)
            #expect(row.obligations.count == (finding == .material ? 2 : 1))
            #expect(row.obligations.values.allSatisfy { $0.progress == nil })
            #expect(try after.selectionCheck(local.task).gap?.elapsed == 20.0)
            #expect(after.reportViews.choice == .fallback(includeJSON: true))
        }
    }
}

@Suite struct ReportingAdmissionRecoveryControls {
    @Test func authorityMustMatchTheCompleteSequenceAtFirstUse() throws {
        for field in ["high", "next", "grant", "missing", "unpaired", "launch", "counter"] {
            let local = try AdmissionFixture()
            try local.admit()
            let initial = try local.capture(100)
            let key = "revision=\(initial.revision)"
            try local.portfolio.database.write { db in
                switch field {
                case "high", "next":
                    try db.replaceField("normalized", in: "receipts", where: key,
                                        from: #""authority":1"#, to: field == "high" ? #""authority":999"# : #""authority":2"#)
                case "grant":
                    try db.replaceField("normalized", in: "receipts", where: "revision=\(initial.revision - 1)",
                                        from: #""authority":0"#, to: #""authority":1"#)
                    try db.replaceField("body", in: "grants", where: "1", from: #""authority":0"#, to: #""authority":1"#)
                case "missing", "unpaired":
                    try db.changeOneRow("DELETE FROM evidence WHERE revision=2")
                    if field == "missing" { try db.changeOneRow("DELETE FROM receipts WHERE revision=2") }
                case "launch":
                    try db.changeOneRow("UPDATE receipts SET normalized=? WHERE revision=1",
                                        arguments: [try Wire.encode(Launch.paused(local.fixture.reference))])
                default: try db.changeOneRow("UPDATE portfolio SET authorityRevision=authorityRevision+1")
                }
            }
            #expect(throws: DuskError.incompatible, "Changed \(field)") { _ = try local.capture(101, previous: initial) }
        }
    }

    @Test func prerequisitesMustIdentifyTheSameIssueAndDelivery() throws {
        for field in ["missing", "duplicate", "requirement", "issue", "pull", "merge", "evidence"] {
            var local = try AdmissionFixture()
            try local.admitWithDelivery()
            let initial = try local.capture(100)
            let key = "revision=\(initial.revision)"
            try local.portfolio.database.write { db in
                let row = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE \(key)")
                let bytes = try #require(row)
                let proof = try JSONDecoder().decode(Evidence.self, from: bytes)
                let check = try #require(proof.observations.first?.prerequisites.first)
                try #require(check.proofReadOrder == 20 && check.delivery?.merge == AdmissionFixture.tree)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                encoder.userInfo[Check.Delivery.storing] = true
                let body = String(decoding: try encoder.encode(check), as: UTF8.self)
                let edit: (String, String)
                switch field {
                case "missing": edit = (body, "")
                case "duplicate": edit = (body, "\(body),\(body)")
                case "requirement": edit = ("example/review#22", "example/review#23")
                case "issue": edit = ("issue-22", "issue-23")
                case "pull": edit = ("pull-8", "pull-9")
                case "merge": edit = (AdmissionFixture.tree, AdmissionFixture.head)
                default: edit = ("merged as", "merged into")
                }
                try db.replaceField("body", in: "evidence", where: key, from: edit.0, to: edit.1)
            }
            #expect(throws: DuskError.incompatible, "Changed \(field)") { _ = try local.capture(101) }
        }
    }

    @Test func onlyApplicableCommandsCanReportSelectionEvidence() throws {
        for field in ["pause", "revoke", "registration", "permission", "history", "committed", "reference"] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            try local.submit(.pause)
            local.time = 120
            local.missSelections([7])
            let resume = try local.submit(.resume(local.expected))
            let revision = try #require(resume.revision)
            try local.loseSelection(at: 130)
            let initial = try local.capture(150)
            #expect(try initial.selectionCheck(task).gap?.elapsed == 30.0)
            let key = "revision=\(revision)"
            try local.portfolio.database.write { db in
                switch field {
                case "history":
                    try db.replaceField("normalized", in: "receipts", where: key,
                                        from: initial.history.uuidString, to: UUID().uuidString)
                case "committed":
                    try db.replaceField("reply", in: "receipts", where: "revision=\(initial.revision)",
                                        from: "refused", to: "committed")
                case "reference":
                    try db.replaceField("reply", in: "receipts", where: key, from: "{",
                                        to: #"{"reference":"\#(task.selection)","#)
                default:
                    let change: Change
                    switch field {
                    case "pause": change = .pause
                    case "revoke": change = .revoke(.init(grant: task.admissionGrant))
                    case "registration":
                        change = .register(.init(history: initial.history, revision: 1, path: "/settings.json",
                                                 settings: AdmissionFixture.settings))
                    default:
                        let scope = SelectionScope(project: "review", candidates: [AdmissionFixture.item], exclusions: [])
                        change = .authorizeSelection(.init(expected: .init(history: initial.history, settings: 1, authority: 3),
                                                           scope: scope, validUntil: 500, useLimit: 1))
                    }
                    try db.changeOneRow("UPDATE receipts SET normalized=? WHERE \(key)", arguments: [try Wire.encode(change)])
                }
            }
            #expect(throws: DuskError.incompatible, "Changed \(field)") { _ = try local.capture(110) }
        }
    }

    @Test func aRequiredReassessmentMustSurviveKeyAndScopeChecks() throws {
        for field in ["missing", "verified", "swapped", "scope", "key"] {
            var local = try AdmissionFixture()
            try local.admit()
            local.repository = AdmissionFixture.stub(title: "Changed")
            try local.refresh()
            let initial = try local.capture(100)
            try #require(initial.report.rows.first?.obligations.count == 1)
            let key = "kind='reassessment'"
            try local.portfolio.database.write { db in
                switch field {
                case "missing": try db.changeOneRow("DELETE FROM obligations WHERE \(key)")
                case "verified":
                    try db.replaceField("body", in: "obligations", where: key, from: "required", to: "verified")
                case "swapped":
                    try db.changeOneRow("UPDATE obligations SET kind='other' WHERE \(key)")
                    try db.changeOneRow("UPDATE obligations SET kind='reassessment' WHERE kind='review'")
                    try db.changeOneRow("UPDATE obligations SET kind='review' WHERE kind='other'")
                case "scope":
                    try db.replaceField("body", in: "obligations", where: key, from: "pull-7", to: "pull-9")
                default: try db.changeOneRow("UPDATE obligations SET kind='other' WHERE \(key)")
                }
            }
            #expect(throws: DuskError.incompatible, "Changed \(field)") { _ = try local.capture(101, previous: initial) }
        }
    }
}

private enum RevocationStage: CaseIterable {
    case beforeGrant, beforeUse, afterUse
}

private extension AdmissionFixture {
    /// Issue two permissions for one selection and a third for another PR at the
    /// same head. All decisions share a clock sample, so only receipt order matters.
    func admitAroundRevocation(_ stage: RevocationStage, sameSelection: Bool) throws {
        try register()
        try select()
        try select(Candidate(item: "example/review#9", requirements: []))
        let first = try selection
        let peer = try #require(records.selections.last)
        try #require(first.id != peer.id && first.target.head == peer.target.head)
        func offer(_ choice: Selection, id: UUID) throws -> Reply {
            let scope = AdmissionScope(selection: choice.id, revision: choice.revision,
                                       head: choice.target.head.commit, agreement: Self.agreement)
            let permission = try Permission(expected: expected, scope: scope, validUntil: 500, useLimit: 1)
            return try submit(.authorizeAdmission(permission), newID: id)
        }
        let other = UUID(), earlier = UUID(), later = UUID()
        try #require(offer(peer, id: other).kind == .committed)
        try #require(offer(first, id: earlier).kind == .committed)
        func revoke() throws {
            let reply = try submit(.revoke(.init(grant: sameSelection ? earlier : other)))
            try #require(reply.kind == .committed)
        }
        if stage == .beforeGrant { try revoke() }
        let grant = try offer(first, id: later)
        if stage == .beforeUse { try revoke() }
        let denied = sameSelection && stage != .afterUse
        if sameSelection && stage == .beforeGrant {
            try #require(grant.kind == .refused && grant.message == DuskError.authority.rawValue)
        } else {
            try #require(grant.kind == .committed)
            let use = try Admission(expected: expected, selection: first.id, revision: first.revision, grant: later)
            let reply = try submit(.admit(use))
            try #require(reply.kind == (denied ? .refused : .committed))
            if denied { try #require(reply.message == DuskError.authority.rawValue) }
        }
        if stage == .afterUse { try revoke() }
        let final = try records
        try #require(final.uses.count == (denied ? 0 : 1))
        try #require(final.tasks.count == final.uses.count)
    }

    /// Move the recorded revocation to the other unused grant. Keep the request,
    /// reply and stored permissions consistent without changing either counter.
    func redirectRevocation() throws {
        let current = try records
        let admitted = try task
        var other = try #require(current.grants.first { $0.revokedAt != nil })
        let peerID = other.id
        var earlier = try #require(current.grants.first { $0.id != peerID && $0.id != admitted.admissionGrant })
        earlier.revokedAt = other.revokedAt
        other.revokedAt = nil
        try portfolio.database.write { db in
            let key = "instr(normalized, '\(other.id)') > 0"
            try db.replaceField("reply", in: "receipts", where: key, from: other.id.uuidString, to: earlier.id.uuidString)
            try db.replaceField("normalized", in: "receipts", where: key, from: other.id.uuidString, to: earlier.id.uuidString)
            for grant in [other, earlier] {
                try db.changeOneRow("UPDATE grants SET body=? WHERE id=?",
                                    arguments: [try Wire.encode(grant), grant.id.uuidString])
            }
        }
    }

    /// Start a second loss after a successful read. A later hold can hide a
    /// damaged restoration if the report checks only the current selection.
    mutating func recurAfterRefresh(at second: Int64, pending: Bool = false) throws -> Int {
        try admit()
        try loseSelection(at: 120, reason: .identity)
        time = second
        repository = Self.stub(verified: !pending)
        try refresh()
        let revision = try records.revision
        try loseSelection(at: 130)
        return revision
    }
}

@Suite struct ReportingAdmissionProvenance {
    @Test func directCauseSurvivesASeparateRefusalAndReopening() throws {
        let disk: Fixture
        let snapshot: ReportingSnapshot
        let before: ReportViews
        do {
            var local = try AdmissionFixture()
            try local.admit()
            disk = local.fixture
            try local.loseSelection(at: 120)
            let loss = try local.records.revision
            snapshot = try local.capture(121)
            before = snapshot.reportViews
            let reason = DuskError.observation.rawValue
            #expect(String(decoding: try #require(before.fallback), as: UTF8.self).contains(reason))
            #expect(String(decoding: try #require(before.json), as: UTF8.self).contains(reason))
            local.time = 125
            local.repository = AdmissionFixture.stub()
            let declined = try local.submit(.admit(.init(expected: local.expected, selection: local.task.selection,
                                                         revision: local.selection.revision, grant: UUID())))
            try #require(declined.kind == .refused && declined.message == DuskError.conflict.rawValue)
            let after = try local.capture(126, previous: snapshot)
            let check = try after.selectionCheck(local.task)
            #expect(check.events.count == 2 && check.gap == nil)
            #expect(check.events.last?.evidence.contains("refused") == true)
            #expect(after.reportViews.choice == .fallback(includeJSON: true))
            try local.portfolio.database.write { db in
                try db.replaceField("body", in: "evidence", where: "revision=\(loss)",
                                    from: reason, to: DuskError.identity.rawValue)
            }
        }
        let reopened = try AdmissionFixture(disk)
        #expect(throws: DuskError.incompatible) { _ = try reopened.capture(130) }
        #expect(snapshot.reportViews.json == before.json && snapshot.reportViews.fallback == before.fallback)
    }

    @Test func theNextEpisodeStartsOnlyAfterTheRightPullWasChecked() throws {
        for second: Int64 in [110, 120, 125] {
            var local = try AdmissionFixture()
            let revision = try local.recurAfterRefresh(at: second, pending: true)
            let task = try local.task
            let before = try local.capture(129)
            #expect(try before.selectionCheck(task).events.count == 2)
            let early = try local.capture(3720, previous: before)
            let history = try early.selectionCheck(task)
            #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120, Double(second), 130])
            #expect(history.gap?.elapsed == 3590)
            #expect(history.gap?.checks(after: nil, gap: true) == [.investigateGap])
            let due = try local.capture(3730, previous: early).selectionCheck(task)
            #expect(due.gap?.checks(after: early.report.cutoff, gap: true) == [.verifyCause])
            let views = early.reportViews
            #expect(String(decoding: try #require(views.fallback), as: UTF8.self).contains("Gap age 3590.0 s"))
            #expect(String(decoding: try #require(views.json), as: UTF8.self).contains(#""gapAgeSeconds":3590"#))
            try local.portfolio.database.write { db in
                try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                    from: task.target.pullID, to: "pull-9")
            }
            #expect(throws: DuskError.incompatible, "Restoration at \(second)") { _ = try local.capture(3720) }
            #expect(early.reportViews.json == views.json && early.reportViews.fallback == views.fallback)
        }
    }

    @Test func incompleteConfirmationLeavesTheDurationUnknown() throws {
        for second: Int64 in [110, 125] {
            for field in ["confirmation", "start", "reused"] {
                var local = try AdmissionFixture()
                let revision = try local.recurAfterRefresh(at: second)
                let task = try local.task
                let initial = try local.capture(3720)
                try local.portfolio.database.write { db in
                    func evidence(_ revision: Int) throws -> Evidence {
                        let bytes = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [revision])
                        return try JSONDecoder().decode(Evidence.self, from: #require(bytes))
                    }
                    var read = try evidence(revision)
                    let key = task.selection
                    try #require(read.confirmations?[key]?.fetchStarted != nil)
                    switch field {
                    case "confirmation": read.confirmations = nil
                    case "start": read.confirmations?[key]?.fetchStarted = nil
                    default:
                        let admission = try evidence(revision - 2)
                        read.confirmations?[key]?.fetchStarted = try #require(admission.confirmations?[key]?.fetchStarted)
                    }
                    try db.changeOneRow("UPDATE evidence SET body=? WHERE revision=?",
                                        arguments: [try Wire.encode(read), revision])
                }
                let snapshot = try local.capture(3720)
                let history = try snapshot.selectionCheck(task)
                #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120, 130])
                #expect(history.gap == nil, "Disputed \(field) at \(second)")
                let text = String(decoding: try #require(snapshot.reportViews.fallback), as: UTF8.self)
                let json = String(decoding: try #require(snapshot.reportViews.json), as: UTF8.self)
                #expect(text.contains("Gap age Unknown") && !text.contains("Observation restored"))
                #expect(json.contains(#""gapAgeSeconds":null"#) && !json.contains("restoredCoverage"))
                let action = "Refresh selection \(task.selection). \(DuskError.observation.rawValue)"
                #expect(text.contains(action) && json.contains(action))
                #expect(try initial.selectionCheck(task).gap?.elapsed == 3590)
                local.time = 3731
                local.repository = AdmissionFixture.stub()
                try local.refresh()
                try local.loseSelection(at: 3732)
                #expect(try local.capture(3740).selectionCheck(task).gap?.elapsed == 8)
            }
        }
    }

    @Test func aPartialReadCannotSettleTheLastKnownHold() throws {
        for alias in [false, true] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            try local.loseSelection(at: 120)
            local.repository = AdmissionFixture.stub()
            local.time = 130
            if alias { try local.select() } else { try local.refresh() }
            let revision = try local.records.revision
            try local.portfolio.database.write { db in
                try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                    from: "fetchStarted", to: "unknownStart")
            }
            let unresolved = try local.capture(140)
            let history = try unresolved.selectionCheck(task)
            #expect(history.events.count == 1 && history.gap == nil)
            #expect(history.events.first?.evidence.contains(DuskError.observation.rawValue) == true)
            let views = unresolved.reportViews
            #expect(String(decoding: try #require(views.fallback), as: UTF8.self).contains("Gap age Unknown"))
            #expect(String(decoding: try #require(views.json), as: UTF8.self).contains(#""gapAgeSeconds":null"#))
            local.time = 150
            try local.refresh()
            let recovered = try local.capture(151, previous: unresolved).selectionCheck(task)
            #expect(recovered.events.map { $0.verified.timeIntervalSince1970 } == [120, 150])
        }
    }

    @Test func theWriterRestrictsOnlyTheRevokedSelectionInReceiptOrder() throws {
        for stage in RevocationStage.allCases {
            for same in [false, true] {
                var local = try AdmissionFixture()
                try local.admitAroundRevocation(stage, sameSelection: same)
                let original = try local.capture(100)
                #expect(original.reportViews.choice == .fallback(includeJSON: true))
                if same && stage != .afterUse {
                    #expect(original.report.rows.isEmpty)
                    continue
                }
                let task = try local.task
                let uses = try local.records.uses
                local.time = 501
                let again = try Admission(expected: local.expected, selection: task.selection,
                                          revision: local.selection.revision, grant: task.admissionGrant)
                try #require(local.submit(.admit(again)).reference == task.id.uuidString)
                #expect(try local.records.uses == uses)
                let later = try local.capture(501, previous: original)
                #expect(later.report.rows.count == 1 && later.reportViews.choice == .fallback(includeJSON: true))
                if !same && stage == .beforeUse {
                    try local.redirectRevocation()
                    #expect(throws: DuskError.incompatible) { _ = try local.capture(501) }
                }
            }
        }
    }
}

@Suite struct ReportingAdmissionProvenanceControls {
    @Test func aCurrentGapMustMatchTheDirectRefusal() throws {
        for reason in [DuskError.identity, .observation] {
            for edit in ["reply", "gap", "gap and storage", "removed", "source"] {
                var local = try AdmissionFixture()
                try local.admit()
                try local.loseSelection(at: 120, reason: reason)
                let loss = try local.records.revision
                let key = "revision=\(loss)"
                let replacement = reason == .identity ? DuskError.observation : .identity
                let initial = try local.capture(125)
                try #require(initial.reportViews.choice == .fallback(includeJSON: true))
                try local.portfolio.database.write { db in
                    switch edit {
                    case "reply":
                        try db.replaceField("reply", in: "receipts", where: key,
                                            from: reason.rawValue, to: replacement.rawValue)
                    case "removed":
                        try db.replaceField("body", in: "evidence", where: key,
                                            from: #""gap":"\#(reason.rawValue)","#, to: "")
                    case "source":
                        try db.replaceField("body", in: "evidence", where: key,
                                            from: #""sourceRevision":\#(loss - 1)"#, to: #""sourceRevision":\#(loss - 2)"#)
                    default:
                        try db.replaceField("body", in: "evidence", where: key,
                                            from: reason.rawValue, to: replacement.rawValue)
                        if edit == "gap and storage" {
                            try db.replaceField("body", in: "selections", where: "1",
                                                from: reason.rawValue, to: replacement.rawValue)
                        }
                    }
                }
                #expect(throws: DuskError.incompatible, "Current \(reason) changed \(edit)") { _ = try local.capture(125) }
            }
        }
    }

    @Test func laterLossCannotHideAnImpossibleRefreshBetweenHolds() throws {
        for edit in ["reply", "gap", "removed", "refused", "refused with gap", "stale", "target"] {
            var local = try AdmissionFixture()
            try local.admit()
            try local.submit(.pause)
            local.missSelections([7])
            try #require(local.submit(.resume(local.expected)).kind == .committed)
            try local.loseSelection(at: 110)
            let loss = try local.records.revision
            local.time = 120
            local.repository = AdmissionFixture.stub()
            let success = try local.submit(.refresh(.init(selection: local.task.selection)))
            let revision = try #require(success.revision)
            try #require(success.kind == .committed)
            try local.loseSelection(at: 130)
            let clean = try local.capture(150)
            try #require(clean.selectionCheck(local.task).events.count == 4)
            let failure = DuskError.observation.rawValue
            let other = DuskError.identity.rawValue
            try local.portfolio.database.write { db in
                let key = "revision=\(revision)"
                switch edit {
                case "reply":
                    try db.replaceField("reply", in: "receipts", where: "revision=\(loss)", from: failure, to: other)
                case "gap":
                    try db.replaceField("body", in: "evidence", where: "revision=\(loss)", from: failure, to: other)
                case "removed":
                    try db.replaceField("body", in: "evidence", where: "revision=\(loss)",
                                        from: #""gap":"\#(failure)","#, to: "")
                case "stale":
                    try db.replaceField("body", in: "evidence", where: key,
                                        from: #""sourceRevision":\#(loss)"#, to: #""sourceRevision":\#(loss - 1)"#)
                case "target":
                    try db.replaceField("normalized", in: "receipts", where: key,
                                        from: try #require(success.reference), to: UUID().uuidString)
                default:
                    let reply = Reply(.refused, other, requestID: success.requestID, revision: revision)
                    try db.changeOneRow("UPDATE receipts SET reply=? WHERE \(key)", arguments: [try Wire.encode(reply)])
                    if edit == "refused with gap" {
                        try db.replaceField("body", in: "evidence", where: key, from: "{", to: #"{"gap":"\#(other)","#)
                    }
                }
            }
            #expect(throws: DuskError.incompatible, "Changed historical \(edit)") { _ = try local.capture(150) }
        }
    }

    @Test func successfulDirectReadsNeedOneExactTargetAndLinkedIssue() throws {
        for point in ["grant", "charge", "restoration", "healthy"] {
            for edit in ["pull", "issue", "number", "observation", "empty", "duplicate"] {
                var local = try AdmissionFixture()
                let restored = try local.recurAfterRefresh(at: 125)
                let task = try local.task
                local.repository = AdmissionFixture.stub()
                local.time = 140
                try local.refresh()
                try local.refresh()
                let clean = try local.capture(150)
                try #require(clean.reportViews.choice == .fallback(includeJSON: true))
                let charge = try #require(clean.evidence.first { $0.task == task.id })
                let revision: Int
                switch point {
                case "grant": revision = charge.revision - 1
                case "charge": revision = charge.revision
                case "restoration": revision = restored
                default: revision = clean.revision
                }
                try local.select(.init(item: "example/review#9", requirements: []))
                let peer = try #require(local.records.selections.last).observation
                try #require(peer.target.head == task.target.head && peer.target.pullID != task.target.pullID)
                try local.portfolio.database.write { db in
                    let key = "revision=\(revision)"
                    let storedBody = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE \(key)")
                    let bytes = try #require(storedBody)
                    let reads = try JSONDecoder().decode(Evidence.self, from: bytes).observations
                    let read = try #require(reads.first)
                    try #require(reads.count == 1 && read.target == task.target)
                    let issue = try #require(read.issue)
                    let other = try #require(peer.issue)
                    func stored<T: Encodable>(_ value: T) throws -> String {
                        String(decoding: try Wire.encode(value), as: UTF8.self)
                    }
                    let change: (String, String)
                    switch edit {
                    case "pull": change = (task.target.pullID, peer.target.pullID)
                    case "issue": change = try (stored(issue), stored(other))
                    case "number": change = (#""number":\#(issue.number)"#, #""number":\#(other.number)"#)
                    case "observation": change = try (stored(reads), stored([peer]))
                    case "empty": change = (try stored(reads), "[]")
                    default: change = try (stored(reads), stored([read, read]))
                    }
                    try db.replaceField("body", in: "evidence", where: key, from: change.0, to: change.1)
                }
                #expect(throws: DuskError.incompatible, "\(point) changed \(edit)") { _ = try local.capture(150) }
            }
        }
    }

    @Test func anEarlierRevocationOfAnotherGrantRestrictsTheSameSelection() throws {
        for stage in RevocationStage.allCases {
            let local = try AdmissionFixture()
            try local.admitAroundRevocation(stage, sameSelection: false)
            let clean = try local.capture(100)
            try #require(clean.reportViews.choice == .fallback(includeJSON: true))
            let expired = try local.capture(501)
            try local.redirectRevocation()
            if stage == .afterUse {
                let preserved = try local.capture(100)
                #expect(preserved.report.rows.map(\.id) == clean.report.rows.map(\.id))
                #expect(clean.pending.map(\.reason) == ["Missing admission permission."])
                #expect(preserved.pending.map(\.reason) == ["Ready for admission."])
                #expect(preserved.reportViews.choice == .fallback(includeJSON: true))
                let afterExpiry = try local.capture(501)
                #expect(afterExpiry.reportViews.fallback == expired.reportViews.fallback)
                #expect(afterExpiry.reportViews.json == expired.reportViews.json)
            } else {
                #expect(throws: DuskError.incompatible, "Revoked \(stage)") { _ = try local.capture(100) }
            }
        }
    }
}

private extension AdmissionFixture {
    /// Leave the selection, receipts and permission use in place when a task row is lost.
    func removeReviews(_ tasks: [ReviewTask]) throws {
        try portfolio.database.write { db in
            for task in tasks {
                try db.changeOneRow("DELETE FROM obligations WHERE task=?", arguments: [task.id.uuidString])
                try db.changeOneRow("DELETE FROM tasks WHERE id=?", arguments: [task.id.uuidString])
            }
        }
    }

    func replaceChoice(_ choice: Choice, at revision: Int) throws {
        try portfolio.database.write { db in
            try db.changeOneRow("UPDATE receipts SET normalized=? WHERE revision=?",
                                arguments: [try Wire.encode(Change.select(choice)), revision])
        }
    }

    /// The resume checks one review and one pending selection. A third selection
    /// appears later, before the second loss of the original review.
    mutating func resumeBetweenLosses() throws -> Int {
        try admit()
        try select(.init(item: "example/review#9", requirements: []))
        try loseSelection(at: 120)
        try #require(submit(.pause).kind == .committed)
        time = 125
        repository = Self.stub()
        let reply = try submit(.resume(expected))
        try #require(reply.kind == .committed)
        let revision = try #require(reply.revision)
        try select(.init(item: "example/review#11", requirements: []))
        try loseSelection(at: 130)
        return revision
    }
}

@Suite struct ReportingAdmissionContinuity {
    @Test func firstReadAfterReopeningRetainsEveryChargedAdmissionOnce() throws {
        for (count, lost) in [(1, 1), (2, 1), (2, 2)] {
            let disk: Fixture
            let previous: ReportingSnapshot
            let before: ReportViews
            let missing: [ReviewTask]
            do {
                var local = try AdmissionFixture()
                if count == 1 { try local.admit() } else { _ = try local.admitPair() }
                let first = try local.task
                local.time = 510
                let again = try Admission(expected: local.expected, selection: first.selection,
                                          revision: local.selection.revision, grant: first.admissionGrant)
                try #require(local.submit(.admit(again)).reference == first.id.uuidString)
                try #require(local.records.uses.count == count)
                disk = local.fixture
                previous = try local.capture(510)
                before = previous.reportViews
                missing = Array(try local.records.tasks.prefix(lost))
                try local.removeReviews(missing)
            }
            let reopened = try AdmissionFixture(disk)
            let current = try reopened.capture(520)
            let withPrior = try reopened.capture(520, previous: previous)
            #expect(current.coverage.tasks == previous.coverage.tasks)
            #expect(current.report.provisional && current.report.unverified == count)
            #expect(current.report.rows.count == count && current.reviews.count == count - lost)
            let views = current.reportViews
            #expect(views.choice == .fallback(includeJSON: true))
            #expect(views.json == withPrior.reportViews.json && views.fallback == withPrior.reportViews.fallback)
            for task in missing {
                let id = Report.TaskID(project: "review", task: task.id)
                let rows = current.report.rows.filter { $0.id == id }
                #expect(rows.count == 1)
                if let row = rows.first {
                    #expect(row.state == .unverified && row.age == nil && row.obligations.isEmpty)
                    #expect(row.facts.aliases.isEmpty && row.facts.lastVerified == nil && row.facts.events.isEmpty)
                    #expect(row.facts.next?.contains("Reconcile") == true)
                }
                let note = try #require(current.pending.first { $0.selection.id == task.selection })
                #expect(note.next.contains("Reconcile") && !note.reason.contains("Ready"))
                for body in [views.json, views.fallback] {
                    let text = String(decoding: try #require(body), as: UTF8.self)
                    #expect(text.contains(task.id.uuidString))
                    #expect(!text.contains("authorize admission") && !text.contains("Admit this selection"))
                }
            }
            #expect(previous.reportViews.json == before.json && previous.reportViews.fallback == before.fallback)
        }
    }

    @Test func failedRepeatAndIndependentDenialKeepTheirOwnResults() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        local.time = 120
        local.missSelections([7])
        let repeatOrder = try Admission(expected: local.expected, selection: task.selection,
                                       revision: local.selection.revision, grant: task.admissionGrant)
        let failed = try local.submit(.admit(repeatOrder))
        try #require(failed.kind == .refused && failed.message == DuskError.observation.rawValue)
        let revision = try #require(failed.revision)
        let previous = try local.capture(120)
        let bytes = previous.reportViews
        local.time = 125
        local.repository = AdmissionFixture.stub()
        let other = try Admission(expected: local.expected, selection: task.selection,
                                  revision: local.selection.revision, grant: UUID())
        let denied = try local.submit(.admit(other))
        try #require(denied.kind == .refused && denied.message == DuskError.conflict.rawValue)
        let recovered = try local.capture(130, previous: previous)
        let history = try recovered.selectionCheck(task)
        #expect(history.gap == nil && history.events.count == 2)
        #expect(history.events.first?.evidence.contains(failed.message) == true)
        #expect(recovered.reportViews.choice == .fallback(includeJSON: true))
        try local.portfolio.database.write { db in
            try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                from: failed.message, to: DuskError.identity.rawValue)
        }
        #expect(throws: DuskError.incompatible) { _ = try local.capture(130, previous: previous) }
        #expect(previous.reportViews.json == bytes.json && previous.reportViews.fallback == bytes.fallback)
    }

    @Test func onlyTheSelectionsPresentAtResumeCanSettleTheFirstLoss() throws {
        let disk: Fixture
        let revision: Int
        do {
            var local = try AdmissionFixture()
            revision = try local.resumeBetweenLosses()
            disk = local.fixture
        }
        let local = try AdmissionFixture(disk)
        let task = try local.task
        let early = try local.capture(3720)
        let resume = try #require(early.evidence.first { $0.revision == revision })
        try #require(early.pending.count == 2 && early.report.rows.count == 1)
        #expect(resume.rechecked == [task.selection, early.pending[0].selection.id])
        let history = try early.selectionCheck(task)
        #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120, 125, 130])
        #expect(history.gap?.elapsed == 3590 && history.gap?.checks(after: nil, gap: true) == [.investigateGap])
        let due = try local.capture(3730, previous: early).selectionCheck(task)
        #expect(due.gap?.checks(after: early.report.cutoff, gap: true) == [.verifyCause])
        let views = early.reportViews
        #expect(String(decoding: try #require(views.json), as: UTF8.self).contains(#""gapAgeSeconds":3590"#))
        #expect(String(decoding: try #require(views.fallback), as: UTF8.self).contains("Gap age 3590.0 s"))
        try local.portfolio.database.write { db in
            try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                from: #""rechecked":["\#(task.selection)","#, to: #""rechecked":["#)
        }
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        #expect(early.reportViews.json == views.json && early.reportViews.fallback == views.fallback)
    }

    @Test func issueAndPullAliasesMustDescribeTheSameReview() throws {
        var local = try AdmissionFixture()
        let (task, _) = try local.admitPair()
        try local.loseSelection(at: 120)
        local.time = 125
        local.repository = AdmissionFixture.stub()
        let alias = Candidate(item: "https://github.com/example/review/issues/17",
                              pullRequest: "https://github.com/example/review/pull/7", requirements: [])
        try local.select(alias)
        let revision = try local.records.revision
        try local.select(.init(item: "https://github.com/example/review/pull/7", requirements: []))
        let current = try local.capture(150)
        let check = try current.selectionCheck(task)
        #expect(check.events.count == 2 && check.gap == nil && current.pending.isEmpty)
        #expect(current.reportViews.choice == .fallback(includeJSON: true))
        let other = Candidate(item: "example/review#19", pullRequest: "example/review#7", requirements: [])
        try local.replaceChoice(.init(expected: local.expected, project: "review", candidate: other), at: revision)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(150) }
    }

    @Test func aDelegatedReadCanRestoreOneSelectionWhileAnotherWins() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let peer = Candidate(item: "example/review#9", requirements: [])
        let excluded = Candidate(item: "example/review#11", requirements: [])
        let revoked = try local.delegate([excluded])
        try #require(local.submit(.revoke(.init(grant: revoked))).kind == .committed)
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let typed = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
        let charged = try local.delegate([peer, typed, excluded], id: ids[0], limit: 2)
        let named = try local.delegate([AdmissionFixture.item, peer, excluded], id: ids[1], limit: 2)
        try local.loseSelection(at: 120)
        local.repository = AdmissionFixture.stub()
        local.time = 125
        let expected = try local.expected
        let winner = try local.submit(local.delegated(named))
        try #require(winner.kind == .committed)
        let revision = try #require(winner.revision)
        let choice = try #require(local.records.selections.last)
        #expect(choice.target.number == 9 && choice.grant == charged)
        #expect(try local.records.uses.last == GrantUse(grant: charged, operation: choice.id, at: 125))
        try #require(local.submit(.revoke(.init(grant: named))).kind == .committed)
        let intact = try local.capture(600)
        #expect(try intact.selectionCheck(task).events.count == 2)
        #expect(try intact.selectionCheck(task).gap == nil)
        #expect(intact.reportViews.choice == .fallback(includeJSON: true))
        try local.replaceChoice(.init(expected: expected, project: "review", grant: revoked), at: revision)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(600) }
    }
}

@Suite struct ReportingAdmissionContinuityControls {
    @Test func missingReviewsStillNeedTheirOriginalPermissionAndCharge() throws {
        for edit in ["no charge", "time", "revision", "grant", "target", "identity", "second charge", "reference"] {
            let local = try AdmissionFixture()
            let (task, peer) = try local.admitPair()
            let initial = try local.capture(100)
            let anchor = try #require(initial.evidence.first { $0.task == task.id })
            let key = "revision=\(anchor.revision)"
            let grant = task.admissionGrant.uuidString
            try local.removeReviews([task])
            try local.portfolio.database.write { db in
                switch edit {
                case "no charge":
                    try db.changeOneRow("DELETE FROM grantUses WHERE permission=?", arguments: [grant])
                case "time":
                    try db.replaceField("body", in: "grantUses", where: "permission='\(grant)'",
                                        from: #""at":100"#, to: #""at":99"#)
                case "revision":
                    try db.replaceField("normalized", in: "receipts", where: key,
                                        from: #""revision":1"#, to: #""revision":2"#)
                case "grant":
                    try db.replaceField("normalized", in: "receipts", where: key,
                                        from: grant, to: peer.admissionGrant.uuidString)
                case "target":
                    try db.replaceField("body", in: "evidence", where: key,
                                        from: task.target.pullID, to: peer.target.pullID)
                case "identity":
                    try db.replaceField("body", in: "evidence", where: key,
                                        from: task.id.uuidString, to: peer.id.uuidString)
                    try db.replaceField("reply", in: "receipts", where: key,
                                        from: task.id.uuidString, to: peer.id.uuidString)
                case "second charge":
                    let use = GrantUse(grant: task.admissionGrant, operation: UUID(), at: task.acceptedAt)
                    try db.changeOneRow("INSERT INTO grantUses(permission,operation,body) VALUES(?,?,?)",
                                        arguments: [grant, use.operation.uuidString, try Wire.encode(use)])
                default:
                    try db.replaceField("reply", in: "receipts", where: key, from: task.id.uuidString, to: UUID().uuidString)
                }
            }
            #expect(throws: DuskError.incompatible, "Missing task, changed \(edit)") { _ = try local.capture(110) }
        }
    }

    @Test func eachDirectFailureMustAgreeWithItsRefusalEvenAfterRecovery() throws {
        for action in ["repeat", "permission", "assignment", "assessment"] {
            for edit in ["cause", "reply", "removed", "current"] {
                var local = try AdmissionFixture()
                try local.admit()
                let task = try local.task
                local.time = 120
                let change: Change
                switch action {
                case "repeat":
                    change = try .admit(.init(expected: local.expected, selection: task.selection,
                                             revision: local.selection.revision, grant: task.admissionGrant))
                case "permission":
                    let scope = try AdmissionScope(selection: task.selection, revision: local.selection.revision,
                                                   head: task.target.head.commit, agreement: task.agreement)
                    change = try .authorizeAdmission(.init(expected: local.expected, scope: scope, validUntil: 500, useLimit: 1))
                case "assignment":
                    change = try local.assignment()
                default:
                    let relay = try local.relay(.noImpact)
                    try local.fixture.reference.retainTurn(relay.record)
                    change = .recordAssessment(relay)
                }
                local.missSelections([7])
                let refused = try local.submit(change)
                try #require(refused.kind == .refused && refused.message == DuskError.observation.rawValue)
                let revision = try #require(refused.revision)
                let key = "revision=\(revision)"
                if edit != "current" {
                    local.time = 125
                    local.repository = AdmissionFixture.stub()
                    try local.refresh()
                }
                let original = try local.capture(140)
                #expect(try original.selectionCheck(task).events.count == (edit == "current" ? 1 : 2))
                #expect(original.reportViews.choice == .fallback(includeJSON: true))
                try local.portfolio.database.write { db in
                    let other = DuskError.identity.rawValue
                    if edit == "reply" {
                        try db.replaceField("reply", in: "receipts", where: key, from: refused.message, to: other)
                    } else if edit == "removed" {
                        try db.replaceField("body", in: "evidence", where: key, from: "gap", to: "unknownGap")
                    } else {
                        try db.replaceField("body", in: "evidence", where: key, from: refused.message, to: other)
                        if edit == "current" {
                            try db.replaceField("body", in: "selections", where: "1", from: refused.message, to: other)
                        }
                    }
                }
                #expect(throws: DuskError.incompatible, "Failed \(action), changed \(edit)") { _ = try local.capture(140) }
            }
        }
    }

    @Test func missingResumeMembersAndOptionalProofHaveDifferentConsequences() throws {
        for edit in ["pending", "empty", "duplicate", "extra", "substitute", "earlier", "stale", "partial", "both"] {
            var local = try AdmissionFixture()
            let revision = try local.resumeBetweenLosses()
            let key = "revision=\(revision)"
            let initial = try local.capture(3720)
            let task = try local.task
            let selections = try local.records.selections.map(\.id)
            try #require(selections.count == 3)
            let a = selections[0], b = selections[1], later = selections[2]
            try local.portfolio.database.write { db in
                if edit == "partial" || edit == "both" {
                    try db.replaceField("body", in: "evidence", where: key, from: "confirmations", to: "missing")
                }
                if edit == "partial" { return }
                if edit == "earlier" || edit == "stale" {
                    let source = edit == "earlier" ? 2 : revision - 2
                    try db.replaceField("body", in: "evidence", where: key,
                                        from: #""sourceRevision":\#(revision - 1)"#, to: #""sourceRevision":\#(source)"#)
                    return
                }
                let replacements: [UUID]
                switch edit {
                case "pending": replacements = [a]
                case "duplicate": replacements = [a, b, a]
                case "extra": replacements = [a, b, later]
                case "substitute": replacements = [a, later]
                case "both": replacements = [b]
                default: replacements = []
                }
                let list = String(decoding: try Wire.encode(replacements), as: UTF8.self)
                try db.replaceField("body", in: "evidence", where: key,
                                    from: #""rechecked":["\#(a)","\#(b)"]"#, to: #""rechecked":\#(list)"#)
            }
            if edit == "partial" {
                let uncertain = try local.capture(3720)
                let check = try uncertain.selectionCheck(task)
                #expect(check.events.count == 2 && check.gap == nil)
                #expect(uncertain.reportViews.choice == .fallback(includeJSON: true))
            } else {
                #expect(throws: DuskError.incompatible, "Resume changed \(edit)") { _ = try local.capture(3720) }
            }
            #expect(try initial.selectionCheck(task).gap?.elapsed == 3590)
        }
    }

    @Test func firstSelectionAndLaterAliasRequireTheDesignatedProjectAndObject() throws {
        for first in [true, false] {
            for edit in ["project", "repository", "peer", "unknown", "typed issue", "pair", "empty", "reference"] {
                var local = try AdmissionFixture()
                try local.register()
                let original = try local.expected
                try local.select()
                let created = try local.records.revision
                let order = try local.allowAdmission()
                try #require(local.submit(.admit(order)).kind == .committed)
                try local.select(.init(item: "example/review#9", requirements: []))
                try local.loseSelection(at: 120)
                local.repository = AdmissionFixture.stub()
                local.time = 125
                try local.select()
                let initial = try local.capture(130)
                let revision = first ? created : initial.revision
                try #require(initial.reportViews.choice == .fallback(includeJSON: true))
                let expected = try first ? original : local.expected
                var choice = Choice(expected: expected, project: edit == "project" ? "missing" : "review",
                                    candidate: AdmissionFixture.item)
                switch edit {
                case "repository": choice.candidate = .init(item: "other/review#7", requirements: [])
                case "peer": choice.candidate = .init(item: "example/review#9", requirements: [])
                case "unknown": choice.candidate = .init(item: "example/review#123", requirements: [])
                case "typed issue": choice.candidate = .init(item: "https://github.com/example/review/issues/7", requirements: [])
                case "pair": choice.candidate = .init(item: "example/review#17", pullRequest: "example/review#9", requirements: [])
                case "empty": choice.candidate = nil
                case "reference":
                    let other = try #require(initial.pending.first)
                    try local.portfolio.database.write { db in
                        try db.replaceField("reply", in: "receipts", where: "revision=\(revision)",
                                            from: order.selection.uuidString, to: other.selection.id.uuidString)
                    }
                default: break
                }
                if edit != "reference" { try local.replaceChoice(choice, at: revision) }
                #expect(throws: DuskError.incompatible, "First \(first), changed \(edit)") { _ = try local.capture(130) }
            }
        }
    }

    @Test func aDelegatedWinnerNeedsAnEligibleGrantAndItsOwnUse() throws {
        for edit in ["other", "later", "excluded", "time", "charge", "order", "terms"] {
            let local = try AdmissionFixture()
            try local.register()
            let first = AdmissionFixture.item
            let peer = Candidate(item: "example/review#9", requirements: [])
            let other = try local.delegate([peer])
            let excluded = try local.delegate([first, peer], exclusions: [first.item])
            let grant = try local.delegate([first, peer])
            let expected = try local.expected
            let result = try local.submit(local.delegated(grant))
            let revision = try #require(result.revision)
            let selected = try local.selection
            try #require(selected.target.number == 7 && selected.grant == grant)
            let later = try local.delegate([first, peer])
            let initial = try local.capture(120)
            try #require(initial.report.rows.isEmpty && initial.pending.count == 1)
            switch edit {
            case "other", "later", "excluded":
                let id = edit == "later" ? later : edit == "excluded" ? excluded : other
                try local.replaceChoice(.init(expected: expected, project: "review", grant: id), at: revision)
            default:
                try local.portfolio.database.write { db in
                    switch edit {
                    case "time":
                        try db.replaceField("body", in: "grantUses", where: "1", from: #""at":100"#, to: #""at":99"#)
                    case "charge":
                        try db.changeOneRow("DELETE FROM grantUses")
                    case "order":
                        try db.replaceField("body", in: "selections", where: "1", from: #""selectedAt":100"#,
                                            to: #""selectedAt":99"#)
                    default:
                        try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                            from: #""number":9"#, to: #""number":11"#)
                    }
                }
            }
            #expect(throws: DuskError.incompatible, "Delegated choice changed \(edit)") { _ = try local.capture(120) }
        }
    }
}

private extension AdmissionFixture {
    static func pull(_ number: Int) -> Candidate {
        Candidate(item: "example/review#\(number)", requirements: [])
    }

    /// Sample discovery, decision and commit separately. A short lease can
    /// expire between reads even when the clock moves back before commit.
    mutating func attemptChoice(
        _ numbers: [Int], missing: Set<Int> = [], until: Int64 = 500,
        discover: Int64 = 123, decide: Int64 = 125, commit: Int64 = 125
    ) throws -> (grant: UUID, result: Reply) {
        time = 121
        let grant = try delegate(numbers.map(Self.pull), until: until)
        time = discover
        missSelections(missing)
        let request = try prepare(delegated(grant))
        let proposal = Prepared(instruction: request.instruction, current: request.current,
                                findings: request.findings, time: decide,
                                newID: request.newID, operation: request.operation).decide()
        guard case .recorded(let reply, _) = try portfolio.commit(proposal, now: { commit })
        else { throw DuskError.stale }
        return (grant, reply)
    }

    static let pairAlias = Candidate(item: "https://github.com/example/review/issues/17",
                                     pullRequest: "https://github.com/example/review/pull/7", requirements: [])
    static let pullAlias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
    static let otherTerms = [Requirement(issue: "example/review#41", result: "Independent review")]

    /// A successful read can precede a refusal of the requested permission.
    mutating func checkAgain(_ action: String) throws -> Reply {
        time = 125
        repository = Self.stub(verified: action != "pending")
        let review = try task
        switch action {
        case "repeat", "conflict":
            let grant = action == "repeat" ? review.admissionGrant : UUID()
            return try submit(.admit(.init(expected: expected, selection: review.selection,
                                           revision: selection.revision, grant: grant)))
        case "permission":
            let scope = try AdmissionScope(selection: review.selection, revision: selection.revision,
                                           head: review.target.head.commit, agreement: review.agreement)
            return try submit(.authorizeAdmission(.init(expected: expected, scope: scope, validUntil: 500, useLimit: 1)))
        case "pair", "pull", "changed":
            var candidate = action == "pull" ? Self.pullAlias : Self.pairAlias
            if action == "changed" { candidate.requirements = Self.otherTerms }
            return try submit(.select(.init(expected: expected, project: "review", candidate: candidate)))
        case "refresh", "pending":
            return try submit(.refresh(.init(selection: review.selection)))
        default: throw DuskError.invalidInput
        }
    }
}

@Suite struct ReportingAdmissionChoices {
    @Test func theNextHourlyCheckDependsOnEveryPeer() throws {
        let attempts: [([Int], Set<Int>)] = [([7, 8], []), ([8, 7], []), ([7, 9, 8], []), ([7, 9], []), ([7, 9, 8], [8])]
        for (numbers, missing) in attempts {
            let disk: Fixture
            let previous: ReportingSnapshot
            let revision: Int
            do {
                var local = try AdmissionFixture()
                _ = try local.admitPair()
                try local.loseSelection(at: 120)
                previous = try local.capture(120)
                let (grant, result) = try local.attemptChoice(numbers, missing: missing)
                revision = try #require(result.revision)
                let wins = numbers.contains(8) && missing.isEmpty
                #expect(result.kind == (wins ? .committed : .refused))
                if !wins {
                    #expect(result.message == (missing.isEmpty ? DuskError.held : .observation).rawValue)
                }
                #expect(try local.records.uses.filter { $0.grant == grant }.count == (wins ? 1 : 0))
                try local.loseSelection(at: 130)
                disk = local.fixture
            }
            let local = try AdmissionFixture(disk)
            let task = try local.task
            let views = previous.reportViews
            let early = try local.capture(3720, previous: previous)
            let history = try early.selectionCheck(task)
            #expect(history.events.map { $0.verified.timeIntervalSince1970 } == [120, 125, 130])
            #expect(history.gap?.elapsed == 3590 && history.gap?.checks(after: nil, gap: true) == [.investigateGap])
            let due = try local.capture(3730, previous: early).selectionCheck(task)
            #expect(due.gap?.checks(after: early.report.cutoff, gap: true) == [.verifyCause])
            #expect(early.reportViews.choice == .fallback(includeJSON: true))
            let receipt = try #require(early.evidence.first { $0.revision == revision })
            try #require(receipt.rechecked.first == task.selection)
            try local.portfolio.database.write { db in
                let rest = String(decoding: try Wire.encode(Array(receipt.rechecked.dropFirst())), as: UTF8.self)
                let all = String(decoding: try Wire.encode(receipt.rechecked), as: UTF8.self)
                try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                    from: #""rechecked":\#(all)"#, to: #""rechecked":\#(rest)"#)
            }
            #expect(throws: DuskError.incompatible, "Dropped first check in \(numbers), missing \(missing)") {
                _ = try local.capture(3720)
            }
            #expect(previous.reportViews.json == views.json && previous.reportViews.fallback == views.fallback)
        }
    }

    @Test func anInterruptedChoiceKeepsBothReadsAcrossExpiryAndRollback() throws {
        for decision: Int64 in [125, 119, 120, 124] {
            var local = try AdmissionFixture()
            let (task, peer) = try local.admitPair()
            try local.loseSelection(at: 120)
            let (grant, reply) = try local.attemptChoice([7, 9, 8], missing: [8], until: 125,
                                                         decide: decision, commit: 124)
            try #require(reply.kind == .refused && reply.message == DuskError.observation.rawValue)
            #expect(try local.records.uses.allSatisfy { $0.grant != grant })
            try #require(local.selection.gap == nil)
            try local.loseSelection(at: 130)
            do {
                let early = try local.capture(3720)
                let receipt = try #require(early.evidence.first { $0.request == reply.requestID })
                #expect(receipt.observedAt == decision && receipt.rechecked == [task.selection, peer.selection])
                let check = try early.selectionCheck(task)
                #expect(check.events.map { $0.verified.timeIntervalSince1970 } == [120, Double(decision), 130])
                #expect(check.gap?.elapsed == 3590)
                #expect(early.reportViews.choice == .fallback(includeJSON: true))
            } catch {
                Issue.record("Lost two completed reads at decision \(decision), commit 124. \(error)")
            }
        }
    }

    @Test func denialAndCommitTimeRefusalsKeepTheEarlierLoss() throws {
        for (start, decision, end, partial) in [(125, 125, 124, true), (123, 125, 125, true),
                                               (123, 125, 125, false), (123, 125, 124, false),
                                               (123, 124, 125, false), (123, 124, 125, true)] {
            var local = try AdmissionFixture()
            let (task, _) = try local.admitPair()
            try local.loseSelection(at: 120)
            let (grant, reply) = try local.attemptChoice([7, 9, 8], missing: partial ? [8] : [], until: 125,
                                                         discover: Int64(start), decide: Int64(decision), commit: Int64(end))
            try #require(reply.kind == .refused && reply.message == DuskError.authority.rawValue)
            #expect(try local.records.uses.allSatisfy { $0.grant != grant })
            try local.loseSelection(at: 130)
            let snapshot = try local.capture(3720)
            let receipt = try #require(snapshot.evidence.first { $0.request == reply.requestID })
            #expect(receipt.rechecked.isEmpty)
            #expect(try snapshot.selectionCheck(task).gap?.elapsed == 3600)
        }
    }

    @Test func aStaleReadCanKeepAnIssueEditWithoutClearingTheHold() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        try local.loseSelection(at: 120)
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pull(8)])
        local.time = 125
        local.repository = AdmissionFixture.stub(body: "Updated scope")
        let delayed = try local.prepare(local.delegated(grant)).decide()
        try #require(local.submit(.revoke(.init(grant: grant))).kind == .committed)
        guard case .recorded(let reply, _) = try local.environment.persist(delayed) else {
            throw DuskError.stale
        }
        try #require(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
        let current = try local.capture(3720)
        let last = try #require(current.evidence.last)
        #expect(last.rechecked == [task.selection] && last.sourceRevision == last.revision - 2)
        #expect(try local.task.needsAssessment(local.selection))
        #expect(try current.selectionCheck(task).gap?.elapsed == 3600)
        #expect(try local.records.uses.allSatisfy { $0.grant != grant })
        #expect(current.reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func onlyAChangedAliasKeepsTheHoldAfterACompleteRead() throws {
        for action in ["repeat", "conflict", "permission", "pair", "pull", "changed", "refresh", "pending"] {
            var local = try AdmissionFixture()
            let (task, _) = try local.admitPair()
            let uses = try local.records.uses
            try local.loseSelection(at: 120)
            let previous = try local.capture(120)
            let reply = try local.checkAgain(action)
            switch action {
            case "conflict": #expect(reply.message == DuskError.conflict.rawValue)
            case "permission": #expect(reply.message == DuskError.stale.rawValue)
            case "changed": #expect(reply.message == DuskError.identity.rawValue)
            case "repeat": #expect(reply.reference == task.id.uuidString)
            default: #expect(reply.kind == .committed)
            }
            #expect(try local.records.uses == uses)
            try local.loseSelection(at: 130)
            let current = try local.capture(3720, previous: previous)
            #expect(try current.selectionCheck(task).gap?.elapsed == (action == "changed" ? 3600 : 3590))
            #expect(current.reportViews.choice == .fallback(includeJSON: true))
            #expect(try previous.selectionCheck(task).gap?.elapsed == 0)
        }
    }

    @Test func aPendingDeliveryCanGainProofBeforeAdmissionAndLoseItLater() throws {
        var local = try AdmissionFixture()
        let issue = "example/review#22"
        let delivery = "example/review#8"
        let head = AdmissionFixture.head, merge = AdmissionFixture.tree
        let pending = Check.pendingDelivery(issue, issueID: "issue-22", reason: "Missing proof")
        local.supplyPrerequisites([pending])
        try local.register()
        try local.select()
        try local.select(AdmissionFixture.pullAlias)
        let selection = try local.selection
        let proof = Requirement(issue: issue, outcome: .mergedDelivery, delivery: delivery, head: head)
        var check = Check(requirement: issue, result: "Linked merged delivery", verified: true,
                          evidence: Check.Delivery.evidence(item: delivery, head: head, merge: merge),
                          next: "Verify delivery.", outcome: .mergedDelivery, issueID: "issue-22",
                          delivery: .init(item: delivery, id: "pull-8", head: head, merge: merge), proofReadOrder: 10)
        local.supplyPrerequisites([check])
        let update = Refresh(selection: selection.id, revision: selection.revision, requirements: [proof])
        try #require(local.submit(.refresh(update)).kind == .committed)
        let order = try local.allowAdmission()
        try #require(local.submit(.admit(order)).kind == .committed)
        let task = try local.task
        try local.loseSelection(at: 120)
        local.time = 125
        let blocker = Check.pendingDelivery("example/review#23", issueID: "issue-23", reason: "New blocker")
        local.supplyPrerequisites([blocker, .pendingDelivery(issue, issueID: nil, reason: "Lookup pending")])
        try local.refresh()
        let current = try local.capture(126)
        #expect(try current.selectionCheck(task).gap == nil)
        #expect(try !local.selection.ready)
        check.proofReadOrder = 30
        local.supplyPrerequisites([check, blocker])
        try local.refresh()
        local.supplyPrerequisites([blocker])
        let failed = try local.submit(.refresh(.init(selection: selection.id)))
        try #require(failed.kind == .refused && failed.message == DuskError.observation.rawValue)
        #expect(try local.capture(130, previous: current).selectionCheck(task).gap?.elapsed == 5)
    }
}

@Suite struct ReportingAdmissionChoicesControls {
    @Test func lossOfConfirmationAloneMakesTheIntervalUnknown() throws {
        for missing: Set<Int> in [[], [8]] {
            for dropPeer in [false, true] {
                var local = try AdmissionFixture()
                let (task, peer) = try local.admitPair()
                try local.loseSelection(at: 120)
                let (_, reply) = try local.attemptChoice([7, 9, 8], missing: missing)
                let revision = try #require(reply.revision)
                try local.loseSelection(at: 130)
                let original = try local.capture(3720)
                #expect(try original.selectionCheck(task).gap?.elapsed == 3590)
                try local.portfolio.database.write { db in
                    let key = "revision=\(revision)"
                    try db.replaceField("body", in: "evidence", where: key, from: "confirmations", to: "missing")
                    if dropPeer {
                        try db.replaceField("body", in: "evidence", where: key,
                                            from: #""rechecked":["\#(task.selection)","\#(peer.selection)"]"#,
                                            to: #""rechecked":["\#(peer.selection)"]"#)
                    }
                }
                if dropPeer {
                    #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
                } else {
                    let uncertain = try local.capture(3720).selectionCheck(task)
                    #expect(uncertain.events.count == 2 && uncertain.gap == nil)
                }
            }
        }
    }

    @Test func aFailedLookupStillNeedsAnApplicableChoice() throws {
        for route in ["bare", "alias", "first", "second"] {
            for edit in ["project", "repository", "unknown", "none", "both", "other"] {
                var local = try AdmissionFixture()
                let (task, _) = try local.admitPair()
                let original: Choice
                if route == "first" || route == "second" {
                    local.time = 121
                    let grant = try local.delegate((route == "first" ? [7, 8] : [9, 7, 8]).map(AdmissionFixture.pull))
                    original = try Choice(expected: local.expected, project: "review", grant: grant)
                } else {
                    original = try Choice(expected: local.expected, project: "review",
                                          candidate: route == "bare" ? AdmissionFixture.item : AdmissionFixture.pullAlias)
                }
                local.missSelections([7])
                local.time = 125
                let reply = try local.submit(.select(original))
                try #require(reply.kind == .refused && reply.message == DuskError.observation.rawValue)
                let revision = try #require(reply.revision)
                let initial = try local.capture(3720)
                #expect(try initial.selectionCheck(task).gap?.elapsed == 3595)
                var replacement = Choice(expected: original.expected, project: "review")
                switch edit {
                case "project":
                    replacement = Choice(expected: original.expected, project: "unregistered",
                                         candidate: original.candidate, grant: original.grant)
                case "repository":
                    replacement.candidate = .init(item: "https://github.com/different/project/pull/7", requirements: [])
                case "unknown": replacement.grant = UUID()
                case "both":
                    replacement.grant = original.grant ?? UUID()
                    replacement.candidate = AdmissionFixture.item
                case "other": replacement.candidate = AdmissionFixture.pull(11)
                default: break
                }
                // The same invalid request can be refused before discovery.
                if edit != "other" {
                    let empty = try local.submit(.select(replacement))
                    try #require(empty.kind == .refused)
                    let clean = try local.capture(3720, previous: initial)
                    #expect(clean.evidence.last?.rechecked.isEmpty == true)
                    #expect(try clean.selectionCheck(task).events.count == 1)
                }
                try local.replaceChoice(replacement, at: revision)
                #expect(throws: DuskError.incompatible, "Refusal via \(route), changed \(edit)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func aChargeNeedsBothTheNamedAndEquivalentGrantAtUse() throws {
        for editNamed in [false, true] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            try local.loseSelection(at: 120)
            local.time = 121
            let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            let next = AdmissionFixture.pull(8)
            let excluded = AdmissionFixture.pull(9)
            let charged = try local.delegate([next, AdmissionFixture.pullAlias, excluded], until: 125, id: ids[0],
                                              exclusions: [excluded.item], limit: 2)
            let first = try local.records.revision
            let named = try local.delegate([excluded, AdmissionFixture.item, next], until: 125, id: ids[1],
                                            exclusions: [excluded.item], limit: 2)
            let second = try local.records.revision
            local.time = 124
            local.repository = AdmissionFixture.stub()
            let result = try local.submit(local.delegated(named))
            try #require(result.kind == .committed)
            #expect(try local.records.uses.last?.grant == charged)
            try local.loseSelection(at: 130)
            try #require(local.submit(.revoke(.init(grant: named))).kind == .committed)
            let intact = try local.capture(3720)
            #expect(try intact.selectionCheck(task).gap?.elapsed == 3590)
            try local.portfolio.database.write { db in
                let id = editNamed ? named : charged
                let revision = editNamed ? second : first
                try db.replaceField("normalized", in: "receipts", where: "revision=\(revision)",
                                    from: #""validUntil":125"#, to: #""validUntil":124"#)
                try db.replaceField("body", in: "grants", where: "id='\(id)'",
                                    from: #""validUntil":125"#, to: #""validUntil":124"#)
            }
            #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        }
    }

    @Test func aHealthyRepeatCannotChangeItsDecisionOrSpendAgain() throws {
        for (action, edit) in [("conflict", "grant"), ("conflict", "reason"), ("permission", "reason"),
                               ("repeat", "grant")] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            try #require(local.submit(.revoke(.init(grant: task.admissionGrant))).kind == .committed)
            try local.loseSelection(at: 120)
            let expected = try local.expected
            let prior = try local.selection.revision
            let reply = try local.checkAgain(action)
            let revision = try #require(reply.revision)
            let initial = try local.capture(600)
            #expect(try initial.selectionCheck(task).gap == nil)
            #expect(try local.records.uses.count == 1)
            try local.portfolio.database.write { db in
                if edit == "grant" {
                    let grant = action == "conflict" ? task.admissionGrant : UUID()
                    let repeatOrder = Admission(expected: expected, selection: task.selection, revision: prior, grant: grant)
                    try db.changeOneRow("UPDATE receipts SET normalized=? WHERE revision=?",
                                        arguments: [try Wire.encode(Change.admit(repeatOrder)), revision])
                } else {
                    try db.replaceField("reply", in: "receipts", where: "revision=\(revision)",
                                        from: reply.message, to: DuskError.authority.rawValue)
                }
            }
            #expect(throws: DuskError.incompatible, "Changed \(action) \(edit)") { _ = try local.capture(600) }
        }
    }

    @Test func aCheckCannotBorrowAnAliasWithDifferentTerms() throws {
        for action in ["pair", "pull", "delegated", "refused"] {
            var local = try AdmissionFixture()
            let (task, _) = try local.admitPair()
            try local.loseSelection(at: 120)
            var altered = action == "pair" ? AdmissionFixture.pairAlias : AdmissionFixture.pullAlias
            altered.requirements = AdmissionFixture.otherTerms
            var replacement: Choice?
            let result: Reply
            var issued: (grant: UUID, revision: Int)?
            if action == "delegated" || action == "refused" {
                let other = AdmissionFixture.pull(action == "delegated" ? 8 : 9)
                let named = try local.delegate([AdmissionFixture.pullAlias, other])
                local.repository = AdmissionFixture.stub()
                local.time = 125
                issued = try (named, local.records.revision)
                result = try local.submit(local.delegated(named))
            } else {
                replacement = try Choice(expected: local.expected, project: "review", candidate: altered)
                result = try local.checkAgain(action)
            }
            let revision = try #require(result.revision)
            try local.loseSelection(at: 130)
            #expect(try local.capture(3720).selectionCheck(task).gap?.elapsed == 3590)
            if let issued {
                // Keep the grant and its authorizing request in agreement.
                let old = String(decoding: try Wire.encode(AdmissionFixture.pullAlias), as: UTF8.self)
                let new = String(decoding: try Wire.encode(altered), as: UTF8.self)
                try local.portfolio.database.write { db in
                    try db.replaceField("normalized", in: "receipts", where: "revision=\(issued.revision)", from: old, to: new)
                    try db.replaceField("body", in: "grants", where: "id='\(issued.grant)'", from: old, to: new)
                }
            } else {
                try local.replaceChoice(#require(replacement), at: revision)
            }
            #expect(throws: DuskError.incompatible, "Changed \(action) terms") { _ = try local.capture(3720) }
        }
    }

    @Test func aPeerCanFailOnTermsWhileAnotherCandidateWins() throws {
        var local = try AdmissionFixture()
        let (task, _) = try local.admitPair()
        var changed = AdmissionFixture.pullAlias
        changed.requirements = AdmissionFixture.otherTerms
        let id = try local.delegate([changed, AdmissionFixture.pull(8)])
        local.time = 125
        let result = try local.submit(local.delegated(id))
        try #require(result.kind == .committed)
        let snapshot = try local.capture(3720)
        #expect(try local.selection.gap == .identity)
        #expect(try snapshot.selectionCheck(task).gap?.elapsed == 3595)
        #expect(snapshot.pending.first?.selection.grant == id)
        let revision = try #require(result.revision)
        try local.portfolio.database.write { db in
            try db.replaceField("body", in: "evidence", where: "revision=\(revision)",
                                from: #""holds":{"\#(task.selection)":"\#(DuskError.identity.rawValue)"}"#,
                                to: #""holds":{}"#)
        }
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
    }

    @Test func aSuccessfulReadMustAccountForEachAcceptedPrerequisiteOnce() throws {
        for action in ["refresh", "pending", "repeat", "conflict", "pair", "pull", "delegated", "resume"] {
            for edit in ["omit", "swap", "duplicate"] {
                var local = try AdmissionFixture()
                try local.admit()
                let task = try local.task
                try local.loseSelection(at: 120)
                let result: Reply
                switch action {
                case "delegated":
                    result = try local.attemptChoice([7, 8]).result
                case "resume":
                    try #require(local.submit(.pause).kind == .committed)
                    local.time = 125
                    local.repository = AdmissionFixture.stub()
                    result = try local.submit(.resume(local.expected))
                default: result = try local.checkAgain(action)
                }
                let revision = try #require(result.revision)
                let read = try local.selection.observation.prerequisites
                try #require(read.count == 1)
                try local.loseSelection(at: 130)
                let intact = try local.capture(3720)
                #expect(try intact.selectionCheck(task).gap?.elapsed == 3590)
                try local.portfolio.database.write { db in
                    let key = "revision=\(revision)"
                    if edit == "swap" {
                        try db.replaceField("body", in: "evidence", where: key,
                                            from: read[0].requirement, to: "example/review#23")
                    } else {
                        let original = String(decoding: try Wire.encode(read), as: UTF8.self)
                        let replacement = String(decoding: try Wire.encode(edit == "omit" ? [] : read + read), as: UTF8.self)
                        try db.replaceField("body", in: "evidence", where: key, from: original, to: replacement)
                    }
                }
                #expect(throws: DuskError.incompatible, "\(action) prerequisite \(edit)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func aResampledDeliveryMustKeepItsIssuePullHeadAndMerge() throws {
        for action in ["direct", "alias"] {
            for edit in ["identity", "item", "pull", "head", "merge", "proof"] {
                var local = try AdmissionFixture()
                try local.admitWithDelivery()
                let task = try local.task
                var proof = try #require(task.prerequisites.first)
                proof.proofReadOrder = 31
                proof.delivery?.merge = AdmissionFixture.tree
                local.supplyPrerequisites([proof])
                local.time = 125
                if action == "direct" {
                    try local.refresh()
                } else {
                    let alias = AdmissionFixture.pullAlias
                    try local.select(Candidate(item: alias.item, pullRequest: alias.pullRequest,
                                               requirements: [AdmissionFixture.amendment(22).proof]))
                }
                let intact = try local.capture(130)
                #expect(intact.reportViews.choice == .fallback(includeJSON: true))
                try local.portfolio.database.write { db in
                    let key = "revision=\(intact.revision)"
                    let other = String(repeating: "c", count: 64)
                    let (original, change): (String, String)
                    switch edit {
                    case "identity": (original, change) = ("issue-22", "issue-23")
                    case "item": (original, change) = ("example/review#8", "example/review#9")
                    case "pull": (original, change) = ("pull-8", "pull-9")
                    case "head": (original, change) = (#""head":"\#(AdmissionFixture.head)""#, #""head":"\#(other)""#)
                    case "merge": (original, change) = (#""merge":"\#(AdmissionFixture.tree)""#, #""merge":"\#(other)""#)
                    default: (original, change) = ("merged as \(AdmissionFixture.tree)", "merged as \(other)")
                    }
                    try db.replaceField("body", in: "evidence", where: key, from: original, to: change)
                }
                #expect(throws: DuskError.incompatible, "Changed \(action) delivery \(edit)") {
                    _ = try local.capture(130)
                }
            }
        }
    }
}

extension ReportingAdmissionChoices {
    @Test func aRetryCanKeepTheLookupErrorWhenTheGrantExpiresAtCommit() throws {
        var local = try AdmissionFixture()
        let (first, second) = try local.admitPair()
        try local.loseSelection(at: 120)
        local.time = 121
        let grant = try local.delegate([7, 9, 8].map(AdmissionFixture.pull), until: 125)
        let choice = try Choice(expected: local.expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        local.time = 123
        local.repository = AdmissionFixture.stub()
        let writer = try local.environment
        guard case .observed(let input) = try writer.prepare(job) else { throw DuskError.storage }
        let proposal = job.decide(input)
        let intervening = try local.submit(.refresh(.init(selection: second.selection)))
        try #require(intervening.kind == .committed)
        guard case .stale = try writer.persist(proposal) else { throw DuskError.storage }

        // The second lookup fails. Expiry at commit discards the first
        // peer's recovery while the second peer retains its new hold.
        local.time = 124
        local.missSelections([9])
        let retry = job.retrying(proposal)
        guard case .observed(let fresh) = try local.environment.prepare(retry) else { throw DuskError.storage }
        let attempt = retry.decide(fresh)
        try #require(attempt.retryReads[second.selection] != nil && attempt.rechecked.count == 2)
        guard case .recorded(let reply, let saved) = try local.portfolio.commit(attempt, now: { 125 })
        else { throw DuskError.storage }
        try #require(reply.kind == .refused && reply.message == DuskError.observation.rawValue)
        #expect(saved.uses.allSatisfy { $0.grant != grant })
        let revision = try #require(reply.revision)
        let bytes = try local.portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [revision])
        }
        let evidence = try JSONDecoder().decode(Evidence.self, from: #require(bytes))
        try #require(evidence.rechecked == [second.selection])
        try #require(evidence.confirmations?[first.selection]?.fingerprint != nil)
        #expect(evidence.confirmations?[first.selection]?.fetchStarted == nil)
        let current = try local.capture(3720)
        #expect(try current.selectionCheck(first).gap?.elapsed == 3600)
        #expect(try current.selectionCheck(second).gap?.elapsed == 3596)
        #expect(current.reportViews.choice == .fallback(includeJSON: true))
    }
}

private extension AdmissionFixture {
    static func retryRepository(unlinked: Bool, missing: Int? = nil, edit: Bool = false) -> RepositoryClient {
        let client = edit ? stub(body: "Edited during discovery") : stub()
        return RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
            let read = try client.observe(project, candidate, projects, &progress)
            let target = read.target
            if target.number == missing { throw DuskError.observation }
            guard unlinked && target.number == 7 else { return read }
            let pull = Target(repository: target.repository, pullID: target.pullID, number: target.number,
                              base: target.base, head: target.head, checkout: target.checkout,
                              issueID: nil, state: target.state)
            return ReviewObservation(target: pull, created: read.created, issue: nil, prerequisites: read.prerequisites)
        })
    }

    func choiceEvidence(_ reply: Reply) throws -> Evidence {
        let revision = try #require(reply.revision)
        let data = try portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [revision])
        }
        return try JSONDecoder().decode(Evidence.self, from: #require(data))
    }

    /// Lose the first decision to a concurrent write or to expiry of the
    /// grant that would have paid for it. Only the retry gets a receipt.
    mutating func retryChoice(unlinked: Bool, missing: Int?, decision: Int64, commit: Int64,
                              earlier: [Candidate]? = nil, edit: Bool = false) throws -> Reply {
        let candidates = [7, 9, 8].map(Self.pull)
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        time = 121
        let equivalent = earlier != nil
        if let earlier {
            _ = try delegate(earlier, until: 124, id: ids[0], limit: 2)
        }
        let grant = try delegate(candidates, until: 125, id: ids[1], limit: equivalent ? 2 : 1)
        let input = try Choice(expected: expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(input), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        time = 123
        repository = Self.retryRepository(unlinked: unlinked)
        guard case .observed(let first) = try environment.prepare(job) else { throw DuskError.storage }
        let proposal = job.decide(first)
        try #require(proposal.use?.grant == (equivalent ? ids[0] : grant))
        if !equivalent {
            if unlinked {
                try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused)
            } else {
                let peer = try #require(records.tasks.last)
                try #require(submit(.refresh(.init(selection: peer.selection))).kind == .committed)
            }
        }
        guard case .stale = try portfolio.commit(proposal, now: { equivalent ? 124 : 123 })
        else { throw DuskError.storage }

        let retry = job.retrying(proposal)
        repository = Self.retryRepository(unlinked: unlinked, missing: missing, edit: edit)
        guard case .observed(let next) = try environment.prepare(retry) else { throw DuskError.storage }
        let attempt = retry.decide(Prepared(instruction: next.instruction, current: next.current,
                                            findings: next.findings, time: decision,
                                            newID: next.newID, operation: next.operation))
        guard case .recorded(let reply, let saved) = try portfolio.commit(attempt, now: { commit })
        else { throw DuskError.storage }
        let spent = missing == nil && (121..<125).contains(decision) && (121..<125).contains(commit)
        try #require(reply.kind == (spent ? .committed : .refused))
        #expect(saved.uses.filter { ids.contains($0.grant) }.count == (spent ? 1 : 0))
        #expect(try portfolio.lookup(next.instruction)?.revision == reply.revision)
        return reply
    }

    func replaceRefresh(_ request: Refresh, at revision: Int) throws {
        try portfolio.database.write { db in
            try db.changeOneRow("UPDATE receipts SET normalized=? WHERE revision=?",
                                arguments: [try Wire.encode(Change.refresh(request)), revision])
        }
    }
}

@Suite struct ReportingAdmissionOutcomes {
    @Test func retryKeepsEachLossOnItsOwnClock() throws {
        let clocks: [(Int64, Int64)] = [(124, 124), (124, 125), (124, 120), (120, 124), (125, 124)]
        for unlinked in [true, false] {
            for (decision, commit) in clocks {
                for missing: Int? in [nil, 7, 9, 8] {
                    var local = try AdmissionFixture()
                    local.repository = AdmissionFixture.retryRepository(unlinked: unlinked)
                    let (first, peer) = try local.admitPair()
                    try local.loseSelection(at: 120)
                    let prior = try local.capture(120)
                    let views = prior.reportViews
                    let reply = try local.retryChoice(unlinked: unlinked, missing: missing,
                                                      decision: decision, commit: commit)
                    let item = try local.choiceEvidence(reply)
                    let outside = commit != 124
                    if unlinked && outside && missing == 9 {
                        try #require(reply.message == DuskError.observation.rawValue)
                        try #require(item.rechecked == [peer.selection] && item.priorComparison == nil)
                        try #require(item.holds[peer.selection.uuidString] == .observation)
                        try #require(item.confirmations?.count == 1)
                        let proof = try #require(item.confirmations?[peer.selection])
                        try #require(proof.fetchStarted == nil && proof.fingerprint != nil)
                        try #require(proof.samples?.count == 1 && proof.samples?.first?.supersededAt == nil)
                    }
                    do {
                        let after = try local.capture(126, previous: prior)
                        try local.loseSelection(at: 130)
                        let report = try local.capture(3720, previous: after)
                        let lost = outside || missing == 7 || (missing == nil && decision != 124)
                        let check = try report.selectionCheck(first)
                        #expect(check.gap?.elapsed == (lost ? 3600 : 3590))
                        let omitted = outside || (missing == nil && decision != 124)
                        let samples = omitted ? [120.0, 130] : [120, Double(decision), 130]
                        #expect(check.events.map { $0.verified.timeIntervalSince1970 } == samples)
                        if missing == 9 {
                            let other = try report.selectionCheck(peer)
                            let elapsed = !unlinked && decision == 120 ? nil : Double(3720 - decision)
                            #expect(other.gap?.elapsed == elapsed)
                        }
                        #expect(report.reportViews.choice == .fallback(includeJSON: true))
                        #expect(prior.reportViews.json == views.json && prior.reportViews.fallback == views.fallback)
                    } catch {
                        Issue.record("Retry failed. Unlinked \(unlinked), missing \(String(describing: missing)), decision \(decision), commit \(commit). \(error)")
                    }
                }
            }
        }
    }

    @Test func anEquivalentGrantCanExpireWithoutAnInterveningWrite() throws {
        var local = try AdmissionFixture()
        local.repository = AdmissionFixture.retryRepository(unlinked: true)
        let (first, peer) = try local.admitPair()
        try local.loseSelection(at: 120)
        let earlier = [AdmissionFixture.pull(8), AdmissionFixture.pullAlias, AdmissionFixture.pull(9)]
        let reply = try local.retryChoice(unlinked: true, missing: 9, decision: 124, commit: 125, earlier: earlier)
        let item = try local.choiceEvidence(reply)
        try #require(item.rechecked == [peer.selection])
        let prior = try local.capture(126)
        #expect(try prior.selectionCheck(first).gap?.elapsed == 6)
        #expect(try prior.selectionCheck(peer).gap?.elapsed == 2)
        local.time = 127
        local.repository = AdmissionFixture.retryRepository(unlinked: true)
        try local.refresh()
        try local.loseSelection(at: 130)
        let current = try local.capture(3720, previous: prior)
        let check = try current.selectionCheck(first)
        #expect(check.events.map { $0.verified.timeIntervalSince1970 } == [120, 127, 130])
        #expect(check.gap?.elapsed == 3590)
        let due = try local.capture(3730, previous: current).selectionCheck(first)
        #expect(due.gap?.checks(after: current.report.cutoff, gap: true) == [.verifyCause])
        #expect(try prior.selectionCheck(first).gap?.elapsed == 6)
    }

    @Test func aReducedChoiceRetainsTheEditAndTheOtherPeersRestriction() throws {
        var local = try AdmissionFixture()
        let (first, peer) = try local.admitPair()
        try local.loseSelection(at: 120)
        let reply = try local.retryChoice(unlinked: false, missing: 9, decision: 124, commit: 125, edit: true)
        let item = try local.choiceEvidence(reply)
        try #require(item.confirmations?[first.selection]?.fingerprint != nil)
        #expect(item.confirmations?[first.selection]?.fetchStarted == nil)
        #expect(try local.task.needsAssessment(local.selection))
        let report = try local.capture(3720)
        #expect(try report.selectionCheck(first).gap?.elapsed == 3600)
        #expect(try report.selectionCheck(peer).gap?.elapsed == 3596)
        #expect(report.reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func aLaterBlockerCanRestrictAConfirmedResume() throws {
        for reason in [DuskError.identity, .prerequisiteLimit] {
            var local = try AdmissionFixture()
            try local.admitWithDelivery()
            let task = try local.task
            let client = local.repository
            try #require(local.submit(.pause).kind == .committed)
            local.time = 125
            local.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                let value = try client.observe(project, candidate, projects, &progress)
                var read = ObservationProgress(repository: value.target.repository, pullID: value.target.pullID,
                                               number: value.target.number)
                if let issue = value.issue { read.record(issue) }
                let keys = reason == .identity ? [22] : Array(30..<(30 + Requirement.limit))
                for number in keys { read.blockers["example/review#\(number)"] = "listed-\(number)" }
                progress = read
                return value
            })
            let reply = try local.submit(.resume(local.expected))
            let item = try local.choiceEvidence(reply)
            try #require(reply.kind == .committed && item.holds[task.selection.uuidString] == reason)
            try #require(item.confirmations?[task.selection]?.fetchStarted != nil)
            let report = try local.capture(130)
            #expect(try report.selectionCheck(task).gap?.elapsed == 5)
            #expect(report.reportViews.choice == .fallback(includeJSON: true))
        }
    }

    @Test func onlyTheNewBlockerCanAcquireAnotherProof() throws {
        let issue = "example/review#23", delivery = "example/review#8"
        let head = AdmissionFixture.head, merge = AdmissionFixture.tree
        let proof = Requirement(issue: "https://github.com/example/review/issues/23", outcome: .mergedDelivery,
                                delivery: "https://github.com/example/review/pull/8", head: head)
        let verified = Check(requirement: issue, result: "Linked merged delivery", verified: true,
                             evidence: Check.Delivery.evidence(item: delivery, head: head, merge: merge),
                             next: "Verify delivery.", outcome: .mergedDelivery, issueID: "issue-23",
                             delivery: .init(item: delivery, id: "pull-8", head: head, merge: merge), proofReadOrder: 40)
        for edit in ["duplicate", "key", "delivery", "head", "outcome", "pin", "malformed"] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            let pending = Check.pendingDelivery(issue, issueID: "issue-23", reason: "New blocker")
            local.time = 115
            local.supplyPrerequisites(task.prerequisites + [pending])
            try local.refresh()
            try local.loseSelection(at: 120)
            let prior = try local.capture(120)
            let choice = try local.selection
            let update = Refresh(selection: choice.id, revision: choice.revision, requirements: [proof])
            local.time = 125
            local.supplyPrerequisites(task.prerequisites + [verified])
            let reply = try local.submit(.refresh(update))
            try #require(reply.kind == .committed)
            let revision = try #require(reply.revision)
            #expect(try local.selection.candidate.requirements.isEmpty)
            let report = try local.capture(126, previous: prior)
            #expect(try report.selectionCheck(task).gap == nil)
            #expect(try local.task.prerequisites == task.prerequisites)
            var altered = update
            switch edit {
            case "duplicate":
                altered.requirements = [proof, Requirement(issue: issue, outcome: .mergedDelivery,
                                                            delivery: delivery, head: head)]
            case "key":
                altered.requirements = [Requirement(issue: "example/review#24", outcome: .mergedDelivery,
                                                     delivery: delivery, head: head)]
            case "delivery": altered.requirements?[0].delivery = "example/review#10"
            case "head": altered.requirements?[0].head = merge
            case "outcome": altered.requirements = [Requirement(issue: issue, result: "Check this issue")]
            case "pin": altered.requirements = [Requirement(issue: issue, outcome: .mergedDelivery)]
            default: altered.requirements?[0].delivery = "https://github.com/example/review/issues/8"
            }
            try local.replaceRefresh(altered, at: revision)
            #expect(throws: DuskError.incompatible, "Altered proof \(edit)") {
                _ = try local.capture(126, previous: prior)
            }
        }
    }
}

@Suite struct ReportingAdmissionOutcomesControls {
    @Test func aLookupFailureCannotKeepTheSameFetch() throws {
        let choices: [([Int], Set<Int>)] = [([7, 8], []), ([8, 7], []), ([7, 9, 8], []),
                                            ([7, 9], []), ([7, 9, 8], [8]), ([], [])]
        for (numbers, missing) in choices {
            var local = try AdmissionFixture()
            let (task, _) = try local.admitPair()
            try local.loseSelection(at: 120)
            let prior = try local.capture(120)
            let reply: Reply
            if numbers.isEmpty {
                try #require(local.submit(.pause).kind == .committed)
                local.time = 125
                local.repository = AdmissionFixture.stub()
                reply = try local.submit(.resume(local.expected))
            } else {
                reply = try local.attemptChoice(numbers, missing: missing).result
            }
            let revision = try #require(reply.revision)
            let item = try local.choiceEvidence(reply)
            try #require(item.holds.isEmpty && item.confirmations?[task.selection]?.fetchStarted != nil)
            try local.loseSelection(at: 130)
            let clean = try local.capture(3720, previous: prior)
            let views = clean.reportViews
            #expect(try clean.selectionCheck(task).gap?.elapsed == 3590)
            try local.portfolio.database.write { db in
                try db.replaceField("body", in: "evidence", where: "revision=\(revision)", from: #""holds":{}"#,
                                    to: #""holds":{"\#(task.selection)":"\#(DuskError.observation.rawValue)"}"#)
            }
            #expect(throws: DuskError.incompatible, "Hold with fetch for \(numbers), missing \(missing)") {
                _ = try local.capture(3720, previous: prior)
            }
            #expect(clean.reportViews.json == views.json && clean.reportViews.fallback == views.fallback)
        }
    }

    @Test func acceptedKeysCannotReturnAsPendingAmendments() throws {
        for action in ["refresh", "pending", "native"] {
            var local = try AdmissionFixture()
            if action == "native" { try local.admitWithDelivery() } else { _ = try local.admitPair() }
            let task = try local.task
            let client = local.repository
            try local.loseSelection(at: 120)
            let prior = try local.capture(120)
            let choice = try local.selection
            let issue = action == "native" ? "https://github.com/example/review/issues/22" : "example/review#22"
            let proof = Requirement(issue: issue, outcome: .mergedDelivery,
                                    delivery: "example/review#8", head: AdmissionFixture.head)
            let update = Refresh(selection: task.selection, revision: choice.revision, requirements: [proof])
            let reply: Reply
            if action == "native" {
                local.repository = client
                local.time = 125
                reply = try local.submit(.refresh(.init(selection: task.selection)))
            } else {
                reply = try local.checkAgain(action)
            }
            try #require(reply.kind == .committed)
            let revision = try #require(reply.revision)
            try local.loseSelection(at: 130)
            let clean = try local.capture(3720, previous: prior)
            #expect(try clean.selectionCheck(task).gap?.elapsed == 3590)
            // At its actual revision the same amendment stops before any read.
            var invalid = update
            invalid.revision = try local.selection.revision
            let refusal = try local.submit(.refresh(invalid))
            let item = try local.choiceEvidence(refusal)
            try #require(refusal.kind == .refused && item.selection == nil && item.observations.isEmpty)
            #expect(try local.capture(3720, previous: clean).selectionCheck(task).gap?.elapsed == 3590)
            try local.replaceRefresh(update, at: revision)
            #expect(throws: DuskError.incompatible, "Reused accepted proof on \(action)") {
                _ = try local.capture(3720)
            }
        }
    }

    @Test func aRefusalCannotReplaceADecisiveChoice() throws {
        for action in ["partial", "return", "pair", "pull"] {
            var local = try AdmissionFixture()
            let (task, _) = try local.admitPair()
            try local.loseSelection(at: 120)
            let prior = try local.capture(120)
            let reply: Reply
            if action == "partial" || action == "return" {
                reply = try local.attemptChoice([7, 9, 8], missing: [8], until: 125,
                                                decide: action == "return" ? 125 : 124, commit: 124).result
                try #require(reply.kind == .refused && reply.message == DuskError.observation.rawValue)
            } else {
                reply = try local.checkAgain(action)
                try #require(reply.kind == .committed && reply.reference == task.selection.uuidString)
            }
            let revision = try #require(reply.revision)
            try local.loseSelection(at: 130)
            let clean = try local.capture(3720, previous: prior)
            #expect(try clean.selectionCheck(task).gap?.elapsed == 3590)
            let changed = Reply(.refused, DuskError.held.rawValue, requestID: reply.requestID, revision: revision)
            try local.portfolio.database.write { db in
                try db.changeOneRow("UPDATE receipts SET reply=? WHERE revision=?",
                                    arguments: [try Wire.encode(changed), revision])
            }
            #expect(throws: DuskError.incompatible, "Substituted refusal for \(action)") {
                _ = try local.capture(3720, previous: prior)
            }
        }
    }

    @Test func anUnroutedRecoveryCanLeaveTheFirstIntervalUnknown() throws {
        var local = try AdmissionFixture()
        local.repository = AdmissionFixture.retryRepository(unlinked: true)
        let (first, peer) = try local.admitPair()
        try local.loseSelection(at: 120)
        let prior = try local.capture(120)
        let reply = try local.retryChoice(unlinked: true, missing: 9, decision: 124, commit: 124)
        let revision = try #require(reply.revision)
        let item = try local.choiceEvidence(reply)
        try #require(item.confirmations?[first.selection]?.fetchStarted != nil)
        try #require(item.confirmations?[peer.selection]?.samples?.count == 1)
        try local.loseSelection(at: 130)
        let clean = try local.capture(3720, previous: prior)
        #expect(try clean.selectionCheck(first).gap?.elapsed == 3590)
        try local.portfolio.database.write { db in
            let key = "revision=\(revision)"
            try db.replaceField("body", in: "evidence", where: key, from: "fetchStarted", to: "unknownStart")
            try db.replaceField("body", in: "evidence", where: key,
                                from: #""rechecked":["\#(first.selection)","\#(peer.selection)"]"#,
                                to: #""rechecked":["\#(peer.selection)"]"#)
        }
        let disputed = try local.capture(3720, previous: prior)
        let history = try disputed.selectionCheck(first)
        #expect(history.gap == nil && history.events.count == 2)
        #expect(try disputed.selectionCheck(peer).gap?.elapsed == 3596)
        #expect(disputed.reportViews.choice == .fallback(includeJSON: true))
        local.repository = AdmissionFixture.retryRepository(unlinked: true)
        local.time = 132
        try local.refresh()
        try local.loseSelection(at: 135)
        let current = try local.capture(3720)
        #expect(try current.selectionCheck(first).gap?.elapsed == 3585)
        #expect(try clean.selectionCheck(first).gap?.elapsed == 3590)
    }

    @Test func anOrdinaryInterruptionStillRequiresEveryPeer() throws {
        for mode in ["fresh", "new", "no sample", "single use", "same lease", "different scope"] {
            var local = try AdmissionFixture()
            let (first, peer) = try local.admitPair()
            try local.loseSelection(at: 120)
            let candidates = [7, 9, 8].map(AdmissionFixture.pull)
            let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            local.time = 121
            if ["single use", "same lease", "different scope"].contains(mode) {
                let list = mode == "different scope" ? [7, 9, 11].map(AdmissionFixture.pull) : candidates
                _ = try local.delegate(list, until: mode == "same lease" ? 125 : 124, id: ids[0], limit: 2)
            }
            let limit = mode == "same lease" || mode == "different scope" ? 2 : 1
            let named = try local.delegate(candidates, until: 125, id: ids[1], limit: limit)
            if mode == "fresh" || mode == "no sample" {
                try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
            }
            local.time = 124
            local.missSelections([8])
            let reply = try local.submit(local.delegated(named))
            try #require(reply.message == DuskError.observation.rawValue)
            let revision = try #require(reply.revision)
            try local.loseSelection(at: 130)
            #expect(try local.capture(3720).selectionCheck(first).gap?.elapsed == 3590)
            try local.portfolio.database.write { db in
                let key = "revision=\(revision)"
                if mode == "no sample" {
                    try db.replaceField("body", in: "evidence", where: key, from: "confirmations", to: "missing")
                } else if mode != "fresh" {
                    for _ in 0..<2 {
                        try db.replaceField("body", in: "evidence", where: key, from: "fetchStarted", to: "unknownStart")
                    }
                }
                try db.replaceField("body", in: "evidence", where: key,
                                    from: #""rechecked":["\#(first.selection)","\#(peer.selection)"]"#,
                                    to: #""rechecked":["\#(peer.selection)"]"#)
            }
            #expect(throws: DuskError.incompatible, "Missing peer on \(mode)") {
                _ = try local.capture(3720)
            }
        }
    }
}

extension ReportingAdmissionOutcomes {
    @Test func theRetryCanStopBeforeAnEarlierTypedDesignation() throws {
        for number in [8, 9] {
            var local = try AdmissionFixture()
            local.repository = AdmissionFixture.retryRepository(unlinked: true)
            let (first, peer) = try local.admitPair()
            try local.loseSelection(at: 120)
            let earlier = [7, 9, 8].map { value in
                value == number ? Candidate(item: "https://github.com/example/review/pull/\(value)", requirements: [])
                    : AdmissionFixture.pull(value)
            }
            let reply = try local.retryChoice(unlinked: true, missing: 9, decision: 124, commit: 125, earlier: earlier)
            let item = try local.choiceEvidence(reply)
            try #require(item.rechecked == [peer.selection] && item.observations.count == 1)
            do {
                let report = try local.capture(3720)
                #expect(try report.selectionCheck(first).gap?.elapsed == 3600)
                #expect(try report.selectionCheck(peer).gap?.elapsed == 3596)
            } catch {
                Issue.record("Lost the interrupted retry with an earlier typed PR \(number). \(error)")
            }
        }
    }
}

private extension AdmissionFixture {
    /// The retry can lose its only linked issue sample when that selection
    /// still has no task. Check both the retry receipt and the next loss.
    static func retryHistory(pending: Bool, unlinked: Bool, typed: Int?) throws {
        let earlier = typed.map { explicit in
            [8, 7, 9].map { number in
                number == explicit ? Candidate(item: "https://github.com/example/review/pull/\(number)", requirements: [])
                    : pull(number)
            }
        }
        let clocks: [(Int64, Int64)] = [(124, 124), (124, 125), (124, 120), (120, 124), (125, 124)]
        for (decision, commit) in clocks {
            for missing: Int? in [nil, 7, 9, 8] {
                var local = try AdmissionFixture()
                local.repository = retryRepository(unlinked: unlinked)
                if pending {
                    try local.admit()
                    try local.select(pull(9))
                } else {
                    _ = try local.admitPair()
                }
                let first = try local.task
                let peer = try #require(local.records.selections.last)
                try local.loseSelection(at: 120)
                let before = try local.capture(120)
                let frozen = before.reportViews
                let reply = try local.retryChoice(unlinked: unlinked, missing: missing, decision: decision,
                                                  commit: commit, earlier: earlier)
                let item = try local.choiceEvidence(reply)
                let reduced = commit != 124
                if pending && reduced && (missing == 7 || missing == 9) {
                    try #require(reply.message == DuskError.observation.rawValue && item.gap == .observation)
                    try #require(item.selection == nil && item.priorComparison == nil)
                    try #require(item.confirmations?.isEmpty != false)
                    try #require(item.observations.count == (missing == 7 ? 0 : 1))
                    try #require(!item.rechecked.contains(first.selection))
                    try #require(local.records.selections.count == 2)
                }
                do {
                    let after = try local.capture(126, previous: before)
                    try local.loseSelection(at: 130)
                    let report = try local.capture(3720, previous: after)
                    let gap = try report.selectionCheck(first).gap
                    let continuous = reduced || missing == 7 || (missing == nil && decision != 124)
                    #expect(gap?.elapsed == (continuous ? 3600 : 3590))
                    #expect(report.report.rows.count == (pending ? 1 : 2))
                    #expect(report.pending.contains { $0.selection.id == peer.id } == pending)
                    #expect(report.reportViews.choice == .fallback(includeJSON: true))
                    if pending && reduced && (missing == 7 || missing == 9) {
                        let json = String(decoding: try #require(report.reportViews.json), as: UTF8.self)
                        let text = String(decoding: try #require(report.reportViews.fallback), as: UTF8.self)
                        #expect(json.contains(#""gapAgeSeconds":3600"#))
                        #expect(text.contains("Gap age 60 min"))
                    }
                    if !continuous {
                        let due = try local.capture(3730, previous: report).selectionCheck(first)
                        #expect(due.gap?.checks(after: report.report.cutoff, gap: true) == [.verifyCause])
                    }
                    #expect(before.reportViews.json == frozen.json && before.reportViews.fallback == frozen.fallback)
                } catch {
                    Issue.record("Missing \(String(describing: missing)), decision \(decision), commit \(commit), typed \(String(describing: typed)). \(error)")
                }
            }
        }
    }

    mutating func resumePair(pending: Bool, peerFails: Bool) throws -> Reply {
        if pending {
            try admit()
            try select(Self.pull(9))
        } else {
            _ = try admitPair()
        }
        try loseSelection(at: 120)
        time = 123
        try #require(submit(.pause).kind == .committed)
        time = 125
        missSelections(peerFails ? [9] : [])
        let reply = try submit(.resume(expected))
        try #require(reply.kind == .committed)
        try loseSelection(at: 130)
        return reply
    }

    /// Keep the writer's other fields intact when removing a read or
    /// changing the outcome claimed for one member of a resume.
    func changeResume(_ reply: Reply, reads: [ReviewObservation]? = nil, omit: UUID? = nil,
                      hold: (UUID, DuskError)? = nil) throws {
        let saved = try choiceEvidence(reply)
        var holds = saved.holds
        if let (id, reason) = hold { holds[id.uuidString] = reason }
        var item = Evidence(observedAt: saved.observedAt, sourceRevision: saved.sourceRevision,
                            observations: reads ?? saved.observations, nativeBlockers: saved.nativeBlockers,
                            deliveryConflicts: saved.deliveryConflicts, priorComparison: saved.priorComparison,
                            earlierComparison: saved.earlierComparison, confirmations: saved.confirmations,
                            interruptedIssues: saved.interruptedIssues, gap: saved.gap, rechecked: saved.rechecked,
                            holds: holds, selection: saved.selection, task: saved.task)
        if let omit { item.confirmations?[omit] = nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[Check.Delivery.storing] = true
        let data = try encoder.encode(item)
        let revision = try #require(reply.revision)
        try portfolio.database.write { db in
            try db.changeOneRow("UPDATE evidence SET body=? WHERE revision=?", arguments: [data, revision])
        }
    }

    static func amendment(_ number: Int) -> (pending: Check, proof: Requirement, verified: Check) {
        let issue = "\(name)#\(number)", delivery = "\(name)#8"
        let proof = Requirement(issue: "https://github.com/\(name)/issues/\(number)", outcome: .mergedDelivery,
                                delivery: "https://github.com/\(name)/pull/8", head: head)
        let verified = Check(requirement: issue, result: "Linked merged delivery", verified: true,
                             evidence: Check.Delivery.evidence(item: delivery, head: head, merge: tree),
                             next: "Verify delivery.", outcome: .mergedDelivery, issueID: "issue-\(number)",
                             delivery: .init(item: delivery, id: "pull-8", head: head, merge: tree), proofReadOrder: 40)
        return (.pendingDelivery(issue, issueID: "issue-\(number)", reason: "New blocker"), proof, verified)
    }
}

@Suite struct ReportingAdmissionLimits {
    @Test func aPendingPeerCanSupplyTheDiscardedBatch() throws {
        try AdmissionFixture.retryHistory(pending: true, unlinked: true, typed: nil)
    }

    @Test func theShorterGrantCanLapseWithAPendingPeer() throws {
        for number in [7, 9, 8] {
            try AdmissionFixture.retryHistory(pending: true, unlinked: true, typed: number)
        }
    }

    @Test func aFailedTargetCannotConfirmItsFetch() throws {
        let reasons: [DuskError] = [.invalidInput, .unsafePath, .busy, .incompatible, .wrongHistory, .unsafeOpen,
                                    .unavailable, .launchOutput, .unauthorized, .uncertain, .conflict, .notFound,
                                    .storage, .stale, .observation, .authority, .held]
        for peerFails in [false, true] {
            for reason in reasons {
                var local = try AdmissionFixture()
                let reply = try local.resumePair(pending: false, peerFails: peerFails)
                let id = try local.task.selection
                let item = try local.choiceEvidence(reply)
                try #require(item.confirmations?[id]?.fetchStarted != nil && item.holds.count == (peerFails ? 1 : 0))
                try local.changeResume(reply, hold: (id, reason))
                #expect(throws: DuskError.incompatible, "Confirmed fetch with \(reason), peer failed \(peerFails)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func aLaterLossCannotSupplyTheMissingResumeResult() throws {
        for peerFails in [false, true] {
            for omitProof in [false, true] {
                var local = try AdmissionFixture()
                let reply = try local.resumePair(pending: false, peerFails: peerFails)
                let id = try local.task.selection
                let reads = try local.choiceEvidence(reply).observations.filter { $0.target.number != 7 }
                try local.changeResume(reply, reads: reads, omit: omitProof ? id : nil)
                #expect(throws: DuskError.incompatible, "Missing PR7, peer failed \(peerFails), omit proof \(omitProof)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func aProofNeedsRoomForTheBlockerAndLaterChanges() throws {
        let blocker = AdmissionFixture.amendment(23)
        for history in ["pending", "root", "rollback", "again"] {
            let required = history == "pending" ? 2 : 3
            let final = required + (history == "again" ? 2 : 1)
            for submitted in (required - 1)...final {
                var local = try AdmissionFixture()
                try local.admit()
                let task = try local.task
                local.time = 115
                local.supplyPrerequisites(task.prerequisites + [blocker.pending])
                try local.refresh()
                if history != "pending" { try local.loseSelection(at: 120) }
                let prior = try local.capture(120)
                try #require(local.selection.revision == required)
                var change = Refresh(selection: task.selection, revision: required, requirements: [blocker.proof])
                local.time = history == "rollback" ? 119 : 125
                local.supplyPrerequisites(task.prerequisites + [blocker.verified])
                let reply = try local.submit(.refresh(change))
                try #require(reply.kind == .committed)
                let revision = try #require(reply.revision)
                let after = try local.capture(126, previous: prior)
                if history == "again" { try local.loseSelection(at: 130) }
                try #require(local.selection.revision == final)
                if submitted == required {
                    let current = try local.capture(3720, previous: after)
                    if history == "again" {
                        #expect(try current.selectionCheck(task).gap?.elapsed == 3590)
                    } else if history != "pending" {
                        #expect(try current.selectionCheck(task).gap == nil)
                    }
                    #expect(try local.task.prerequisites == task.prerequisites)
                } else {
                    change.revision = submitted
                    try local.replaceRefresh(change, at: revision)
                    #expect(throws: DuskError.incompatible, "\(history) submitted revision \(submitted)") {
                        _ = try local.capture(3720, previous: prior)
                    }
                }
            }
        }
    }
}

@Suite struct ReportingAdmissionLimitsControls {
    @Test func admittedPeersKeepTheirRetryHistory() throws {
        try AdmissionFixture.retryHistory(pending: false, unlinked: false, typed: nil)
        for number: Int? in [nil, 7, 9, 8] {
            try AdmissionFixture.retryHistory(pending: false, unlinked: true, typed: number)
        }
    }

    @Test func anUnlinkedOrLaterPeerCannotSupplyAnEarlierRead() throws {
        for later in [false, true] {
            var local = try AdmissionFixture()
            local.repository = AdmissionFixture.retryRepository(unlinked: true)
            try local.admit()
            let first = try local.task
            try local.loseSelection(at: 120)
            local.time = 121
            let grant = try local.delegate([7, 9, 8].map(AdmissionFixture.pull), until: 125)
            if later {
                try local.select(AdmissionFixture.pull(9))
            } else {
                try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
            }
            local.time = 124
            local.repository = AdmissionFixture.retryRepository(unlinked: true, missing: 9)
            let reply = try local.submit(local.delegated(grant))
            try #require(reply.message == DuskError.observation.rawValue)
            let item = try local.choiceEvidence(reply)
            try #require(item.rechecked.first == first.selection)
            try #require(item.confirmations?[first.selection]?.fetchStarted != nil)
            try local.loseSelection(at: 130)
            #expect(try local.capture(3720).selectionCheck(first).gap?.elapsed == 3590)
            let revision = try #require(reply.revision)
            try local.portfolio.database.write { db in
                let key = "revision=\(revision)"
                try db.replaceField("body", in: "evidence", where: key, from: "confirmations", to: "unknown")
                let field = #""rechecked":["#
                let member = #""\#(first.selection)""#
                try db.replaceField("body", in: "evidence", where: key, from: field + member + (later ? "," : ""), to: field)
            }
            #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        }
    }

    @Test func aResumeNeedsOneResultForEachPeerEvenWithoutATask() throws {
        for pending in [false, true] {
            for edit in ["missing", "duplicate", "substitute", "fetch", "hold", "limit"] {
                var local = try AdmissionFixture()
                let reply = try local.resumePair(pending: pending, peerFails: false)
                let peer = try #require(local.records.selections.last)
                let item = try local.choiceEvidence(reply)
                let first = try #require(item.observations.first { $0.target.number == 7 })
                try #require(item.confirmations?[peer.id]?.fetchStarted != nil)
                let clean = try local.capture(3720)
                #expect(try clean.selectionCheck(local.task).gap?.elapsed == 3590)
                switch edit {
                case "missing": try local.changeResume(reply, reads: [first], omit: peer.id)
                case "duplicate": try local.changeResume(reply, reads: item.observations + [first])
                case "substitute": try local.changeResume(reply, reads: [first, first], omit: peer.id)
                case "fetch": try local.changeResume(reply, reads: [first])
                case "limit": try local.changeResume(reply, hold: (peer.id, .prerequisiteLimit))
                default: try local.changeResume(reply, hold: (peer.id, .held))
                }
                #expect(throws: DuskError.incompatible, "\(edit) on PR9, pending \(pending)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func removingOnlyTheConfirmationLeavesTheAgeUnknown() throws {
        for peerFails in [false, true] {
            let disk: Fixture
            let task: ReviewTask
            let clean: ReportingSnapshot
            do {
                var local = try AdmissionFixture()
                let reply = try local.resumePair(pending: false, peerFails: peerFails)
                task = try local.task
                disk = local.fixture
                clean = try local.capture(3720)
                #expect(try clean.selectionCheck(task).gap?.elapsed == 3590)
                try local.changeResume(reply, omit: task.selection)
            }
            let reopened = try AdmissionFixture(disk)
            let current = try reopened.capture(3720)
            #expect(try current.selectionCheck(task).gap?.elapsed == nil)
            #expect(current.reportViews.choice == .fallback(includeJSON: true))
            #expect(try clean.selectionCheck(task).gap?.elapsed == 3590)
        }
    }

    @Test func aMissingReasonCanLeaveAnOutstandingRestriction() throws {
        for earlier in [false, true] {
            var local = try AdmissionFixture()
            let (task, _) = try local.admitPair()
            if earlier { try local.loseSelection(at: 110) }
            try local.submit(.pause)
            local.time = 120
            local.missSelections([7])
            let reply = try local.submit(.resume(local.expected))
            let clean = try local.capture(180)
            #expect(try clean.selectionCheck(task).gap?.elapsed == (earlier ? 70 : 60))
            #expect(clean.reportViews.choice == .fallback(includeJSON: true))
            try local.removeHold(reply, recipient: task.selection, reason: .observation)
            let edited = try local.choiceEvidence(reply)
            try #require(edited.holds[task.selection.uuidString] == nil)
            try #require(edited.rechecked.contains(task.selection))
            #expect(throws: DuskError.incompatible) { _ = try local.capture(180) }
        }
    }

    @Test func onlyALinkedBlockerCanRestrictAConfirmedPeer() throws {
        for reason in [DuskError.identity, .prerequisiteLimit] {
            var local = try AdmissionFixture()
            try local.admitWithDelivery()
            let task = try local.task
            let normal = local.repository
            try local.submit(.pause)
            local.time = 125
            local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
                let value = try normal.observe(project, candidate, projects, &progress)
                var read = ObservationProgress(repository: value.target.repository, pullID: value.target.pullID,
                                               number: value.target.number)
                if let issue = value.issue { read.record(issue) }
                let keys = reason == .identity ? [22] : Array(30..<(30 + Requirement.limit))
                for key in keys { read.blockers["example/review#\(key)"] = "new-\(key)" }
                progress = read
                return value
            })
            let reply = try local.submit(.resume(local.expected))
            let item = try local.choiceEvidence(reply)
            try #require(item.confirmations?[task.selection]?.fetchStarted != nil)
            try #require(item.holds[task.selection.uuidString] == reason)
            #expect(try local.capture(130).selectionCheck(task).gap?.elapsed == 5)

            var unlinked = try AdmissionFixture()
            unlinked.repository = AdmissionFixture.retryRepository(unlinked: true)
            try unlinked.admit()
            let id = try unlinked.task.selection
            try unlinked.submit(.pause)
            let clean = try unlinked.submit(.resume(unlinked.expected))
            try #require(unlinked.choiceEvidence(clean).confirmations?[id]?.fetchStarted != nil)
            try unlinked.loseSelection(at: 130, reason: reason)
            try unlinked.changeResume(clean, hold: (id, reason))
            #expect(throws: DuskError.incompatible) { _ = try unlinked.capture(180) }
        }
    }

    @Test func oneRefreshCanClearALossAndAddAnotherBlocker() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let first = AdmissionFixture.amendment(23), second = AdmissionFixture.amendment(24)
        try local.loseSelection(at: 110)
        local.time = 115
        local.supplyPrerequisites(task.prerequisites + [first.pending])
        try local.refresh()
        try local.refresh()
        try #require(local.selection.revision == 3)
        let update = Refresh(selection: task.selection, revision: 3, requirements: [first.proof])
        local.supplyPrerequisites(task.prerequisites + [first.verified, second.pending])
        try #require(local.submit(.refresh(update)).kind == .committed)
        try #require(local.selection.revision == 4)
        try #require(local.submit(.refresh(update)).kind == .refused)
        let before = try local.capture(120)
        local.time = 119
        local.supplyPrerequisites(task.prerequisites + [first.verified, second.verified])
        let next = Refresh(selection: task.selection, revision: 4, requirements: [second.proof])
        try #require(local.submit(.refresh(next)).kind == .committed)
        try #require(local.selection.revision == 5)
        try local.loseSelection(at: 130)
        try local.loseSelection(at: 131)
        #expect(try local.selection.revision == 6)
        let report = try local.capture(3720, previous: before)
        #expect(try report.selectionCheck(task).gap?.elapsed == 3590)
        #expect(try before.selectionCheck(task).gap == nil)
    }
}

private extension AdmissionFixture {
    /// Change one recorded outcome after the writer commits. Keep the other
    /// fields, including the original proof pins and comparison order.
    func replaceVisit(_ reply: Reply, reads: [ReviewObservation]? = nil, skipping: UUID? = nil,
                      holding: (UUID, DuskError)? = nil, edit: (inout Evidence) -> Void = { _ in }) throws {
        let saved = try choiceEvidence(reply)
        var holds = saved.holds
        if let (id, reason) = holding { holds[id.uuidString] = reason }
        var item = Evidence(observedAt: saved.observedAt, sourceRevision: saved.sourceRevision,
                            observations: reads ?? saved.observations, nativeBlockers: saved.nativeBlockers,
                            deliveryConflicts: saved.deliveryConflicts, priorComparison: saved.priorComparison,
                            earlierComparison: saved.earlierComparison, confirmations: saved.confirmations,
                            interruptedIssues: saved.interruptedIssues, gap: saved.gap,
                            rechecked: saved.rechecked.filter { $0 != skipping }, holds: holds,
                            selection: saved.selection, task: saved.task)
        if let skipping { item.confirmations?[skipping] = nil }
        edit(&item)
        let storage = JSONEncoder()
        storage.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        storage.userInfo[Check.Delivery.storing] = true
        let data = try storage.encode(item)
        let revision = try #require(reply.revision)
        try portfolio.database.write { db in
            try db.changeOneRow("UPDATE evidence SET body=? WHERE revision=?", arguments: [data, revision])
        }
    }

    /// PR7 has no linked issue. PR8 can read the issue behind a pending
    /// selection in another repository before discovering that it is open.
    static func mappedReader(account: String = "example", missing: Int? = nil,
                             listing: Bool = false, stopAfterLink: Bool = false) -> RepositoryClient {
        let support = Project(id: "support", repository: Repository(id: 100, name: "example/support", defaultBranch: "main"),
                              primaryBranch: "main", account: account,
                              checkout: Checkout(host: "Mac", root: "/support", gitDirectory: "/support/.git",
                                                 commonDirectory: "/support/.git", branch: "topic",
                                                 origin: "https://github.com/example/support", commit: head, tree: tree),
                              routing: project.routing)
        let normal = retryRepository(unlinked: true)
        return RepositoryClient(register: { _, _ in [project, support] }, observe: { mapped, candidate, all, progress in
            var read = try normal.observe(mapped, candidate, all, &progress)
            let number = read.target.number
            if number == missing && !stopAfterLink { throw DuskError.observation }
            if mapped.id == "support" {
                let base = PullSide(repository: 100, name: "example/support", branch: "main", commit: head, tree: tree)
                let topic = PullSide(repository: 100, name: "example/support", branch: "topic", commit: head, tree: tree)
                let target = Target(repository: 100, pullID: "pull-9", number: 9, base: base, head: topic,
                                    checkout: mapped.checkout, issueID: "issue-19", state: .open)
                return ReviewObservation(target: target, created: read.created, issue: read.issue, prerequisites: [])
            }
            guard number == 8 else { return read }
            var partial = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            if let issue = read.issue { partial.record(issue) }
            progress = partial
            if number == missing { throw DuskError.observation }
            let key = "example/support#19"
            let issue = IssueDigest(id: "issue-19", number: 19, digest: IssueDigest.fingerprint(title: "Review", body: "Terms"))
            if listing { partial.blockers[key] = issue.id }
            let detail = ObservationProgress.Dependency(issueID: issue.id, closed: false)
            partial.dependencies[key] = detail
            partial.dependencyIssues = [IssueRead(repository: 100, issue: issue, order: detail.readOrder)]
            read.prerequisites = [.pendingDelivery(key, issueID: issue.id, reason: "Blocking issue is open.")]
            progress = partial
            return read
        })
    }

    mutating func registerSupport(account: String = "example") throws {
        let project = ProjectSettings(id: "support", repository: "example/support", checkout: "/support", account: account)
        let settings = Settings(format: 1, account: "example", projects: Self.settings.projects + [project])
        repository = Self.mappedReader(account: account)
        let change = try Registration(history: fixture.reference.history, revision: records.settingsRevision,
                                      path: "/settings.json", settings: settings)
        try #require(submit(.register(change)).kind == .committed)
    }

    func selectSupport() throws {
        let pull = Candidate(item: "example/support#9", requirements: [])
        let order = try Choice(expected: expected, project: "support", candidate: pull)
        try #require(submit(.select(order)).kind == .committed)
    }

    mutating func admitUnlinked() throws {
        try select()
        let order = try allowAdmission()
        try #require(submit(.admit(order)).kind == .committed)
        try #require(task.target.issueID == nil)
    }

    mutating func mappedRetry(missing: Int?, decision: Int64, commit: Int64, equivalent: Bool = false,
                              listing: Bool = false, winner: Bool = true) throws {
        try registerSupport()
        try admitUnlinked()
        try selectSupport()
        let first = try task
        let peer = try #require(records.selections.last)
        let requirement = Requirement(issue: equivalent ? "https://github.com/example/support/issues/19" : "example/support#19",
                                      outcome: .mergedDelivery)
        let next = Candidate(item: "example/review#8", requirements: listing ? [] : [requirement])
        if listing {
            repository = Self.mappedReader(listing: true)
            try select(next)
        }
        try loseSelection(at: 120)
        let prior = try capture(120)
        let views = prior.reportViews
        let candidates = [Self.item, next] + (winner ? [Self.pull(10)] : [])
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        time = 121
        if equivalent {
            _ = try delegate([Self.pull(10), next, Self.pullAlias], until: 124, id: ids[0], limit: 2)
        }
        let named = try delegate(candidates, until: 125, id: ids[1], limit: equivalent ? 2 : 1)
        let input = try Choice(expected: expected, project: "review", grant: named)
        let request = try OwnerRequest(command: .select, input: Wire.encode(input), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        time = 123
        repository = Self.mappedReader(listing: listing)
        guard case .observed(let start) = try environment.prepare(job) else { throw DuskError.storage }
        let initial = job.decide(start)
        let retry = job.retrying(initial)
        try #require(retry.retryReads[peer.id]?.samples.first?.issue.id == "issue-19")
        try #require(initial.use?.grant == (winner ? (equivalent ? ids[0] : named) : nil))
        if !equivalent { try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused) }
        guard case .stale = try portfolio.commit(initial, now: { equivalent ? 124 : 123 }) else { throw DuskError.storage }
        repository = Self.mappedReader(missing: missing, listing: listing, stopAfterLink: listing)
        guard case .observed(let fresh) = try environment.prepare(retry) else { throw DuskError.storage }
        let proposal = retry.decide(Prepared(instruction: fresh.instruction, current: fresh.current,
                                             findings: fresh.findings, time: decision,
                                             newID: fresh.newID, operation: fresh.operation))
        guard case .recorded(let reply, let saved) = try portfolio.commit(proposal, now: { commit })
        else { throw DuskError.storage }
        let spent = winner && missing == nil && decision == 124 && commit == 124
        try #require(reply.kind == (spent ? .committed : .refused))
        try #require(saved.uses.filter { ids.contains($0.grant) }.count == (spent ? 1 : 0))
        try #require(portfolio.lookup(fresh.instruction)?.revision == reply.revision)
        if commit != 124 && (missing == 7 || missing == 8) {
            let item = try choiceEvidence(reply)
            try #require(reply.message == DuskError.observation.rawValue && item.selection == nil)
            try #require(item.confirmations?[peer.id] == nil && !item.rechecked.contains(first.selection))
            try #require(selection.revision == 2)
        }
        do {
            let after = try capture(126, previous: prior)
            try loseSelection(at: 130)
            let current = try capture(3720, previous: after)
            let continuous = commit != 124 || missing == 7 || (missing == nil && decision != 124)
            let gap = try current.selectionCheck(first).gap
            #expect(gap?.elapsed == (continuous ? 3600 : 3590))
            #expect(current.pending.contains { $0.selection.id == peer.id })
            #expect(current.report.rows.count == 1 && current.reportViews.choice == .fallback(includeJSON: true))
            if continuous {
                let json = String(decoding: try #require(current.reportViews.json), as: UTF8.self)
                let text = String(decoding: try #require(current.reportViews.fallback), as: UTF8.self)
                #expect(json.contains(#""gapAgeSeconds":3600"#) && text.contains("Gap age 60 min"))
            }
            #expect(prior.reportViews.json == views.json && prior.reportViews.fallback == views.fallback)
        } catch {
            Issue.record("Mapped retry missing \(String(describing: missing)), decision \(decision), commit \(commit), equivalent \(equivalent), listing \(listing), winner \(winner). \(error)")
        }
    }

    /// One refresh can verify an existing blocker and introduce another.
    /// A later failed lookup leaves the first proof in place.
    mutating func amendChain(_ history: String, substitution: String? = nil) throws {
        let first = Self.amendment(23)
        var second = Self.amendment(24)
        second.proof.delivery = "https://github.com/example/review/pull/11"
        second.verified = Check(requirement: "example/review#24", result: "Linked merged delivery", verified: true,
                                evidence: Check.Delivery.evidence(item: "example/review#11", head: Self.head, merge: Self.tree),
                                next: "Verify delivery.", outcome: .mergedDelivery, issueID: "issue-24",
                                delivery: .init(item: "example/review#11", id: "pull-11", head: Self.head, merge: Self.tree),
                                proofReadOrder: 44)
        try admit()
        let original = try task
        time = 110
        supplyPrerequisites(original.prerequisites + [first.pending])
        try refresh()
        time = 115
        let update = try Refresh(selection: original.selection, revision: selection.revision, requirements: [first.proof])
        supplyPrerequisites(original.prerequisites + [first.verified, second.pending])
        try #require(submit(.refresh(update)).kind == .committed)
        let regressed = history.hasPrefix("pending")
        if regressed || history == "checked" || history == "conflict" {
            time = 117
            supplyPrerequisites(original.prerequisites + [regressed ? first.pending : first.verified, second.pending])
            if history.hasSuffix("conflict") {
                let request = try Admission(expected: expected, selection: original.selection,
                                            revision: selection.revision, grant: UUID())
                try #require(submit(.admit(request)).message == DuskError.conflict.rawValue)
            } else {
                try refresh()
            }
        }
        try loseSelection(at: 120)
        let prior = try capture(120)
        let retained = try #require(selection.observation.prerequisites.first { $0.requirement == "example/review#23" })
        try #require(retained.verified == !regressed && retained.delivery?.head == Self.head)
        let requests = history == "pending-first" || history == "pending-conflict" ? [first.proof]
            : history == "pending-both" ? [first.proof, second.proof] : [second.proof]
        let provesSecond = history != "pending-first" && history != "pending-conflict"
        var proof = try Refresh(selection: original.selection, revision: selection.revision, requirements: requests)
        time = 125
        supplyPrerequisites(original.prerequisites + [first.verified,
                                                     provesSecond ? second.verified : second.pending])
        let reply = try submit(.refresh(proof))
        try #require(reply.kind == .committed)
        let completed = try #require(choiceEvidence(reply).observations.first)
        try #require(completed.prerequisites.first { $0.requirement == first.pending.requirement }?.verified == true)
        try #require(completed.prerequisites.first { $0.requirement == second.pending.requirement }?.verified
                     == provesSecond)
        let revision = try #require(reply.revision)
        let after = try capture(126, previous: prior)
        try loseSelection(at: 130)
        let clean = try capture(3720, previous: after)
        #expect(try clean.selectionCheck(original).gap?.elapsed == 3590)
        #expect(try prior.selectionCheck(original).gap?.elapsed == 0)
        guard let substitution else { return }
        if substitution == "head" || substitution == "delivery" {
            var altered = first.proof
            if substitution == "head" { altered.head = Self.tree }
            if substitution == "delivery" { altered.delivery = "example/review#12" }
            let read = try #require(choiceEvidence(reply).observations.first)
            var changed = read
            let delivery = substitution == "delivery" ? "example/review#12" : "example/review#8"
            let pin = try #require(altered.head)
            let replacement = Check(requirement: "example/review#23", result: "Linked merged delivery", verified: true,
                                    evidence: Check.Delivery.evidence(item: delivery, head: pin, merge: Self.tree),
                                    next: "Verify delivery.", outcome: .mergedDelivery, issueID: "issue-23",
                                    delivery: .init(item: delivery, id: substitution == "delivery" ? "pull-12" : "pull-8",
                                                    head: pin, merge: Self.tree), proofReadOrder: 45)
            let slot = try #require(changed.prerequisites.firstIndex { $0.requirement == first.pending.requirement })
            changed.prerequisites[slot] = replacement
            try replaceVisit(reply, reads: [changed])
            proof.requirements = [altered]
        } else {
            proof.requirements = substitution == "both" ? [first.proof, second.proof] : [first.proof]
        }
        try replaceRefresh(proof, at: revision)
        #expect(throws: DuskError.incompatible, "\(substitution) after \(history)") {
            _ = try capture(3720, previous: prior)
        }
    }

    /// A native listing and a detail request can report two edits in one
    /// visit. A later assessment can settle the work without undoing the edit.
    mutating func relatedUpdate(_ path: String, submitted: Int? = nil) throws {
        let blocker = Self.amendment(23)
        try admit()
        let first = try task
        time = 110
        supplyPrerequisites(first.prerequisites + [blocker.pending])
        try refresh()
        try loseSelection(at: 120)
        let before = try capture(120)
        try #require(selection.revision == 3)
        var amendment = Refresh(selection: first.selection, revision: 3, requirements: [blocker.proof])
        time = path == "rollback" ? 119 : 125
        let checked = first.prerequisites + [blocker.verified]
        supplyPrerequisites(checked)
        let reply = try submit(.refresh(amendment))
        try #require(reply.kind == .committed)
        try #require(selection.revision == 4)
        let revision = try #require(reply.revision)
        let after = try capture(126, previous: before)
        time = 127
        let key = "example/review#17"
        let dependency = Requirement(issue: key, outcome: .mergedDelivery)
        let other = Candidate(item: "example/review#10", requirements: [dependency])
        let normal = Self.stub()
        let old = try #require(selection.observation.issue)
        let new = IssueDigest(id: old.id, number: old.number, digest: IssueDigest.fingerprint(title: "Review", body: "Edited"))
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            var read = try normal.observe(project, candidate, projects, &progress)
            var detail = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
            if let issue = read.issue { detail.record(issue) }
            if path == "return" {
                detail.blockers[key] = new.id
                detail.dependencyIssues.append(IssueRead(repository: 99, issue: new, order: DispatchTime.now().uptimeNanoseconds))
            }
            let sample = ObservationProgress.Dependency(issueID: old.id, closed: false)
            detail.dependencies[key] = sample
            let digest = path == "same" || path == "return" ? old : new
            detail.dependencyIssues.append(IssueRead(repository: 99, issue: digest, order: sample.readOrder))
            read.prerequisites = [.pendingDelivery(key, issueID: old.id, reason: "Blocking issue is open.")]
            progress = detail
            return read
        })
        let choice = try Choice(expected: expected, project: "review", candidate: other)
        let selected = try submit(.select(choice))
        let sample = try #require(choiceEvidence(selected).confirmations?[first.selection])
        try #require(sample.fetchStarted == nil && sample.samples?.count == (path == "return" ? 2 : 1))
        try #require(selection.revision == (path == "same" ? 4 : 5))
        if path == "return" {
            try #require(selection.observation.issue == old)
            try #require(task.needsAssessment(selection))
            time = 128
            supplyPrerequisites(checked)
            let relay = try relay(.noImpact)
            try fixture.reference.retainTurn(relay.record)
            try #require(submit(.recordAssessment(relay)).kind == .committed)
            try #require(selection.revision == 5)
        }
        let edited = try capture(129, previous: after)
        try loseSelection(at: 130)
        try #require(selection.revision == (path == "same" ? 5 : 6))
        let clean = try capture(3720, previous: edited)
        #expect(try clean.selectionCheck(first).gap?.elapsed == 3590)
        #expect(try after.selectionCheck(first).gap == nil)
        guard let submitted else { return }
        amendment.revision = submitted
        try replaceRefresh(amendment, at: revision)
        #expect(throws: DuskError.incompatible, "Revision \(submitted) before \(path)") {
            _ = try capture(3720)
        }
    }
}

@Suite struct ReportingAdmissionUpdates {
    @Test func aPendingIssueInAnotherProjectCanSupplyTheRetry() throws {
        let clocks: [(Int64, Int64)] = [(124, 124), (124, 125), (124, 120), (120, 124), (125, 124)]
        for (decision, commit) in clocks {
            for missing: Int? in [nil, 7, 8, 10] {
                var local = try AdmissionFixture()
                try local.mappedRetry(missing: missing, decision: decision, commit: commit)
            }
        }
    }

    @Test func distinctOpportunitiesCanDiscardAMappedRead() throws {
        for commit: Int64 in [120, 125] {
            var expired = try AdmissionFixture()
            try expired.mappedRetry(missing: 8, decision: 124, commit: commit, equivalent: true)
            var listed = try AdmissionFixture()
            try listed.mappedRetry(missing: 8, decision: 124, commit: commit, listing: true)
            var held = try AdmissionFixture()
            try held.mappedRetry(missing: 8, decision: 124, commit: commit, winner: false)
        }
    }

    @Test func failedVisitsKeepTheVerifiedDelivery() throws {
        for history in ["proof", "checked", "conflict"] {
            for substitution: String? in [nil, "original", "both"] {
                var local = try AdmissionFixture()
                try local.amendChain(history, substitution: substitution)
            }
        }
    }

    @Test func aVerifiedProofCanRegressWithoutLosingItsPin() throws {
        for history in ["pending", "pending-first", "pending-both", "pending-conflict"] {
            var local = try AdmissionFixture()
            try local.amendChain(history)
        }
    }

    @Test func laterIssueChangesReserveTheirOwnRevision() throws {
        for history in ["edit", "rollback", "same", "return"] {
            for revision: Int? in [nil, 2, 4, 5] {
                var local = try AdmissionFixture()
                try local.relatedUpdate(history, submitted: revision)
            }
        }
    }

    @Test func aResumeCannotFinishAndInterruptTheSameVisit() throws {
        for peerFails in [true, false] {
            for number in [7, 9] {
                let failed = number == 9 && peerFails
                let variants = failed ? ["original", "partial"]
                    : ["original", "optional", "nofetch", "full-conflict", "full-held", "partial-held",
                       "partial-held-identity", "partial-nofetch", "partial-unheld"]
                for variant in variants {
                    var local = try AdmissionFixture()
                    let reply = try local.resumePair(pending: false, peerFails: peerFails)
                    let first = try local.task
                    let id = try #require(local.records.selections.first { $0.target.number == number }?.id)
                    let interrupted = variant.hasPrefix("partial") || variant.hasPrefix("full")
                    let held = ["full-held", "partial-held", "partial-held-identity", "partial-nofetch"].contains(variant)
                    let cause: DuskError = variant == "partial-held-identity" ? .identity : .observation
                    if variant != "original" {
                        try local.replaceVisit(reply, holding: held ? (id, cause) : nil) { item in
                            if !variant.hasPrefix("full") {
                                if variant.hasSuffix("nofetch") { item.confirmations?[id]?.fetchStarted = nil }
                                else { item.confirmations?[id] = nil }
                            }
                            if interrupted {
                                item.interruptedIssues = [id: ObservationProgress(repository: 99, pullID: "pull-\(number)", number: number)]
                            }
                        }
                    }
                    if interrupted && !failed {
                        #expect(throws: DuskError.incompatible, "\(variant) on \(number), peer failure \(peerFails)") {
                            _ = try local.capture(3720)
                        }
                    } else {
                        let current = try local.capture(3720)
                        let unknown = number == 7 && variant != "original"
                        #expect(try current.selectionCheck(first).gap?.elapsed == (unknown ? nil : 3590))
                        #expect(current.reportViews.choice == .fallback(includeJSON: true))
                    }
                }
            }
        }
    }
}

@Suite struct ReportingAdmissionUpdatesControls {
    @Test func anUnrelatedOrResampledIssueCannotExcuseAMissingCheck() throws {
        for path in ["independent", "wrong", "unmapped", "account", "late", "nomination", "resampled", "single"] {
            var local = try AdmissionFixture()
            let same = path == "independent"
            let late = path == "late" || path == "unmapped"
            let account = path == "account" ? "another" : "example"
            if same || late {
                local.repository = AdmissionFixture.retryRepository(unlinked: true)
                try local.register()
            } else {
                try local.registerSupport(account: account)
            }
            try local.admitUnlinked()
            let first = try local.task
            if same { try local.select(AdmissionFixture.pull(9)) }
            else if !late { try local.selectSupport() }
            try local.loseSelection(at: 120)
            let dependency: Requirement
            switch path {
            case "independent": dependency = Requirement(issue: "example/review#19", result: "Independent review")
            case "nomination":
                dependency = Requirement(issue: "example/support#20", outcome: .mergedDelivery,
                                         delivery: "example/support#19", head: AdmissionFixture.head)
            case "wrong": dependency = Requirement(issue: "example/support#20", outcome: .mergedDelivery)
            default: dependency = Requirement(issue: "example/support#19", outcome: .mergedDelivery)
            }
            let next = Candidate(item: "example/review#8", requirements: [dependency])
            local.time = 121
            let named = try local.delegate([AdmissionFixture.item, next, AdmissionFixture.pull(10)], until: 125)
            if path != "single" { try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused) }
            local.time = 124
            local.repository = AdmissionFixture.mappedReader(account: account, missing: path == "resampled" ? 10 : 8)
            let reply = try local.submit(local.delegated(named))
            try #require(reply.message == DuskError.observation.rawValue)
            try #require(local.choiceEvidence(reply).confirmations?[first.selection]?.fetchStarted != nil)
            if path == "late" {
                try local.registerSupport()
                try local.selectSupport()
            }
            try local.loseSelection(at: 130)
            #expect(try local.capture(3720).selectionCheck(first).gap?.elapsed == 3590)
            try local.replaceVisit(reply, skipping: first.selection)
            #expect(throws: DuskError.incompatible, "Omitted peer with \(path)") { _ = try local.capture(3720) }
        }
    }

    @Test func changingTheReturnedProofCannotRewriteAnEarlierPin() throws {
        for edit in ["delivery", "head"] {
            var local = try AdmissionFixture()
            try local.amendChain("pending-first", substitution: edit)
        }
    }

    @Test func anInterruptedDirectVisitCannotAlsoReturnARead() throws {
        for resume in [false, true] {
            var local = try AdmissionFixture()
            try local.admit()
            let task = try local.task
            let read = try local.selection.observation
            if resume { try local.submit(.pause) }
            local.time = 120
            let client = local.repository
            local.repository = RepositoryClient(register: client.register, observe: { _, _, _, progress in
                progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                throw DuskError.observation
            })
            let action = try resume ? Change.resume(local.expected) : .refresh(.init(selection: task.selection))
            let reply = try local.submit(action)
            let item = try local.choiceEvidence(reply)
            try #require(item.interruptedIssues?[task.selection] != nil && item.observations.isEmpty)
            let before = try local.capture(180)
            #expect(try before.selectionCheck(task).gap?.elapsed == 60)
            try local.replaceVisit(reply, reads: [read])
            #expect(throws: DuskError.incompatible, "Extra result on resume \(resume)") {
                _ = try local.capture(180)
            }
        }
    }

    @Test func separateAliasPositionsCanCompleteAndFail() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        try local.loseSelection(at: 120)
        local.time = 121
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pairAlias, AdmissionFixture.pull(10)])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            if candidate.pullRequest != nil {
                progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                throw DuskError.observation
            }
            return try normal.observe(project, candidate, projects, &progress)
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let item = try local.choiceEvidence(reply)
        try #require(item.observations.count == 1 && item.interruptedIssues?[task.selection] != nil)
        try #require(item.holds[task.selection.uuidString] == .observation)
        try #require(item.confirmations?[task.selection]?.fetchStarted == nil)
        let current = try local.capture(3720)
        #expect(try current.selectionCheck(task).gap?.elapsed == 3600)
        #expect(current.reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func anAmendmentCannotIntroduceItsOwnPrerequisite() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = AdmissionFixture.amendment(23), second = AdmissionFixture.amendment(24)
        let task = try local.task
        local.supplyPrerequisites(task.prerequisites + [first.pending])
        try local.refresh()
        local.supplyPrerequisites(task.prerequisites + [first.verified, second.pending])
        var update = try Refresh(selection: task.selection, revision: local.selection.revision, requirements: [first.proof])
        let reply = try local.submit(.refresh(update))
        try #require(reply.kind == .committed)
        let revision = try #require(reply.revision)
        #expect(try local.capture(120).report.rows.count == 1)
        update.requirements = [second.proof]
        try local.replaceRefresh(update, at: revision)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(120) }
    }

    @Test func aSupersededSampleDoesNotReplaceTheLastEdit() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let blocker = AdmissionFixture.amendment(23)
        local.supplyPrerequisites(task.prerequisites + [blocker.pending])
        try local.refresh()
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pull(10)])
        local.time = 110
        let delayed = try local.prepare(local.delegated(grant)).decide()
        local.time = 115
        let changed = AdmissionFixture.stub(body: "New description")
        local.repository = RepositoryClient(register: changed.register, observe: { project, candidate, projects, progress in
            var read = try changed.observe(project, candidate, projects, &progress)
            read.prerequisites = task.prerequisites + [blocker.verified]
            return read
        })
        let update = Refresh(selection: task.selection, revision: 2, requirements: [blocker.proof])
        try #require(local.submit(.refresh(update)).kind == .committed)
        try #require(local.selection.revision == 3)
        let fresh = try local.selection.observation.issue
        try #require(local.submit(.revoke(.init(grant: grant))).kind == .committed)
        guard case .recorded(let reply, _) = try local.environment.persist(delayed) else { throw DuskError.storage }
        let proof = try #require(local.choiceEvidence(reply).confirmations?[task.selection])
        try #require(proof.samples?.first?.supersededAt != nil)
        try #require(local.selection.observation.issue == fresh)
        try local.refresh()
        #expect(try local.capture(180).report.rows.count == 1)
    }

    @Test func separateAliasUpdatesConsumeSeparateRevisions() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let blocker = AdmissionFixture.amendment(23)
        local.supplyPrerequisites(task.prerequisites + [blocker.pending])
        try local.refresh()
        local.supplyPrerequisites(task.prerequisites + [blocker.verified])
        var proof = Refresh(selection: task.selection, revision: 2, requirements: [blocker.proof])
        let reply = try local.submit(.refresh(proof))
        try #require(reply.kind == .committed)
        let revision = try #require(reply.revision)
        let normal = AdmissionFixture.stub()
        let changed = AdmissionFixture.stub(body: "Changed on first lookup")
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            let client = candidate.item == AdmissionFixture.item.item ? changed : normal
            var read = try client.observe(project, candidate, projects, &progress)
            if read.target.number == 7 { read.prerequisites = task.prerequisites + [blocker.verified] }
            return read
        })
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pairAlias, AdmissionFixture.pull(10)])
        let choice = try local.submit(local.delegated(grant))
        let item = try local.choiceEvidence(choice)
        try #require(item.observations.count == 3 && item.holds[task.selection.uuidString] == .observation)
        try #require(local.selection.revision == 5)
        #expect(try local.capture(180).selectionCheck(task).gap?.elapsed == 80)
        proof.revision = 3
        try local.replaceRefresh(proof, at: revision)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(180) }
    }

    @Test func aPartialListingCanAddAPendingProof() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let issue = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.amendment(23)
        local.time = 115
        local.repository = RepositoryClient(register: local.repository.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(issue)
            partial.blockers["example/review#23"] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
            detail.delivery = .init(item: "example/review#8", id: "pull-8", head: nil)
            partial.dependencies["example/review#23"] = detail
            progress = partial
            throw DuskError.observation
        })
        try #require(local.submit(.refresh(.init(selection: task.selection))).kind == .refused)
        try #require(local.selection.revision == 2)
        try #require(local.selection.observation.prerequisites.last?.delivery?.id == "pull-8")
        let prior = try local.capture(120)
        local.time = 125
        local.supplyPrerequisites(task.prerequisites + [blocker.verified])
        let update = Refresh(selection: task.selection, revision: 2, requirements: [blocker.proof])
        try #require(local.submit(.refresh(update)).kind == .committed)
        try local.loseSelection(at: 130)
        let current = try local.capture(3720, previous: prior)
        #expect(try current.selectionCheck(task).gap?.elapsed == 3590)
    }

    @Test func anInterruptedDependencyCanResampleTheIssue() throws {
        for listed in [true, false] {
            var local = try AdmissionFixture()
            try local.registerSupport()
            try local.admitUnlinked()
            try local.selectSupport()
            let key = "example/support#19"
            let next = Candidate(item: "example/review#8", requirements: [.init(issue: key, outcome: .mergedDelivery)])
            try local.select(next)
            let first = try local.task
            try local.loseSelection(at: 120)
            let grant = try local.delegate([AdmissionFixture.item, next, AdmissionFixture.pull(10)])
            try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
            let normal = AdmissionFixture.mappedReader(listing: listed)
            local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
                let read = try normal.observe(project, candidate, projects, &progress)
                if read.target.number == 8 {
                    if listed { progress?.dependencies = [:] }
                    throw DuskError.observation
                }
                return read
            })
            let reply = try local.submit(local.delegated(grant))
            let item = try local.choiceEvidence(reply)
            try #require(item.interruptedIssues?.count == 1 && item.observations.count == 1)
            try #require(item.confirmations?[first.selection]?.fetchStarted != nil)
            try local.loseSelection(at: 130)
            #expect(try local.capture(3720).selectionCheck(first).gap?.elapsed == 3590)
            try local.replaceVisit(reply, skipping: first.selection)
            #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        }
    }
}

private extension AdmissionFixture {
    func checkVisitAge(_ seconds: Int, after prior: ReportingSnapshot) throws {
        let views = prior.reportViews
        let snapshot = try capture(3720, previous: prior)
        #expect(try snapshot.selectionCheck(task).gap?.elapsed == Double(seconds))
        let json = String(decoding: try #require(snapshot.reportViews.json), as: UTF8.self)
        let text = String(decoding: try #require(snapshot.reportViews.fallback), as: UTF8.self)
        #expect(json.contains("\"gapAgeSeconds\":\(seconds)"))
        #expect(text.contains(seconds == 3600 ? "Gap age 60 min" : "Gap age 3590.0 s"))
        #expect(views.fallback == prior.reportViews.fallback && views.json == prior.reportViews.json)
    }

    /// PR8 has never been selected. Its first native listing is the only
    /// place the job can discover the issue belonging to pending PR9.
    mutating func retryNewListing(missing: Int?, decision: Int64, commit: Int64) throws {
        try registerSupport()
        try admitUnlinked()
        try selectSupport()
        let first = try task
        let peer = try #require(records.selections.last)
        try loseSelection(at: 120)
        let before = try capture(120)
        time = 121
        let grant = try delegate([Self.item, Self.pull(8), Self.pull(10)], until: 125)
        let command = try Choice(expected: expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(command), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        repository = Self.mappedReader(listing: true)
        time = 123
        guard case .observed(let initial) = try environment.prepare(job) else { throw DuskError.storage }
        let proposal = job.decide(initial)
        let retry = job.retrying(proposal)
        try #require(proposal.use?.grant == grant && retry.retryReads.count == 1)
        try #require(retry.retryReads[peer.id]?.samples.first?.issue.id == "issue-19")
        try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .stale = try portfolio.commit(proposal, now: { 123 }) else { throw DuskError.storage }
        repository = Self.mappedReader(missing: missing, listing: true)
        guard case .observed(let fresh) = try environment.prepare(retry) else { throw DuskError.storage }
        let attempt = retry.decide(Prepared(instruction: fresh.instruction, current: fresh.current,
                                            findings: fresh.findings, time: decision,
                                            newID: fresh.newID, operation: fresh.operation))
        guard case .recorded(let reply, let saved) = try portfolio.commit(attempt, now: { commit })
        else { throw DuskError.storage }
        let charged = missing == nil && decision == 124 && commit == 124
        try #require(reply.kind == (charged ? .committed : .refused))
        try #require(saved.uses.filter { $0.grant == grant }.count == (charged ? 1 : 0))
        try #require(saved.tasks.count == 1 && saved.tasks.first?.id == first.id)
        if commit != 124 && (missing == 7 || missing == 8) {
            let item = try choiceEvidence(reply)
            try #require(item.rechecked.isEmpty && item.confirmations == nil && item.selection == nil)
            try #require(selection.revision == 2 && saved.selections.count == 2)
        }
        do {
            let after = try capture(126, previous: before)
            #expect(after.pending.contains { $0.selection.id == peer.id })
            try loseSelection(at: 130)
            let continuous = commit != 124 || missing == 7 || (missing == nil && decision != 124)
            try checkVisitAge(continuous ? 3600 : 3590, after: after)
        } catch {
            Issue.record("First listing, missing \(String(describing: missing)), decision \(decision), commit \(commit). \(error)")
        }
    }

    /// The delivery is a different PR from either lookup of the shared issue.
    static var visitBlocker: (pending: Check, proof: Requirement, verified: Check) {
        let key = "example/review#23"
        let delivery = "example/review#11"
        let proof = Requirement(issue: "https://github.com/example/review/issues/23", outcome: .mergedDelivery,
                                delivery: "https://github.com/example/review/pull/11", head: head)
        let verified = Check(requirement: key, result: "Linked merged delivery", verified: true,
                             evidence: Check.Delivery.evidence(item: delivery, head: head, merge: tree),
                             next: "Verify delivery.", outcome: .mergedDelivery, issueID: "issue-23",
                             delivery: .init(item: delivery, id: "pull-11", head: head, merge: tree), proofReadOrder: 40)
        return (.pendingDelivery(key, issueID: "issue-23", reason: "New blocker"), proof, verified)
    }

    mutating func prepareVisitBlocker(repeatRead: Bool = false) throws {
        try admit()
        time = 110
        supplyPrerequisites(try task.prerequisites + [Self.visitBlocker.pending])
        try refresh()
        if repeatRead {
            time = 112
            try refresh()
        }
        try #require(selection.revision == 2)
    }

    mutating func proveVisitBlocker(at second: Int64, confirm: Bool = false) throws -> Reply {
        time = second
        let original = try task
        let blocker = Self.visitBlocker
        let current = try selection
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            var read = try normal.observe(project, candidate, projects, &progress)
            read.prerequisites = original.prerequisites + [blocker.verified]
            if confirm, let issue = current.observation.issue {
                var entry = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                entry.record(issue)
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.delivery = blocker.verified.delivery
                detail.pullReadOrder = DispatchTime.now().uptimeNanoseconds
                detail.linkReadOrder = DispatchTime.now().uptimeNanoseconds
                entry.dependencies[blocker.verified.requirement] = detail
                progress = entry
            }
            return read
        })
        let request = Refresh(selection: original.selection, revision: current.revision, requirements: [blocker.proof])
        let reply = try submit(.refresh(request))
        try #require(reply.kind == .committed)
        return reply
    }

    /// The first visit can change a prerequisite even when a later visit
    /// removes the fetch confirmation for the same target.
    mutating func interruptedVisit(_ next: Candidate, pending: Bool = false,
                                   mappingFailure: Bool = false) throws -> Reply {
        let original = try task
        time = 121
        let grant = try delegate([Self.item, next], until: 500)
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            guard candidate.item == Self.item.item else {
                if mappingFailure {
                    var partial = ObservationProgress(repository: 99, pullID: nil, number: nil)
                    partial.mappingFailure = .branch
                    progress = partial
                } else if next.numbers.contains(7) || next.numbers.contains(17) {
                    progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                }
                throw DuskError.observation
            }
            var read = try normal.observe(project, candidate, projects, &progress)
            if pending {
                var regressed = Self.visitBlocker.pending
                regressed.delivery = Self.visitBlocker.verified.delivery
                read.prerequisites = original.prerequisites + [regressed]
            }
            return read
        })
        time = 125
        let reply = try submit(delegated(grant))
        try #require(reply.kind == .refused && reply.message == DuskError.observation.rawValue)
        try #require(choiceEvidence(reply).observations.count == 1)
        return reply
    }

    /// PR8 acquires the same linked issue as PR7. Its own independent
    /// requirement stays with PR8, including on a rejected refresh.
    mutating func shareListing(_ path: String, conflicting: Bool = false) throws {
        try admit()
        let first = try task
        let linked = try #require(selection.observation.issue)
        try loseSelection(at: 105)
        let other = Requirement(issue: "example/review#24", result: "Other nomination")
        let candidate = Candidate(item: "https://github.com/example/review/pull/8", requirements: [other])
        let independent = Check(requirement: other.issue, result: "Other nomination", verified: true,
                                evidence: "Different agreement", next: "Check after review.")
        let normal = Self.stub()
        let plain = Target(repository: 99, pullID: "pull-8", number: 8,
                           base: first.target.base, head: first.target.head, checkout: first.target.checkout,
                           issueID: nil, state: .open)
        let before = ReviewObservation(target: plain, created: "2026-02-01T00:00:00Z", issue: nil,
                                       prerequisites: [independent])
        repository = RepositoryClient(register: normal.register, observe: { _, _, _, _ in before })
        time = 107
        try select(candidate)
        let second = try #require(records.selections.last)
        let listed = path != "nomination"
        let changed = Target(repository: 99, pullID: "pull-8", number: 8, base: plain.base, head: plain.head,
                             checkout: plain.checkout, issueID: linked.id, state: .open)
        let blocker = Self.visitBlocker.pending
        repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            partial.record(linked)
            if listed { partial.blockers[blocker.requirement] = "issue-23" }
            progress = partial
            if path == "partial" { throw DuskError.observation }
            return ReviewObservation(target: changed, created: before.created, issue: linked,
                                     prerequisites: listed ? [independent, blocker] : [independent])
        })
        time = 110
        let refusal = try submit(.refresh(.init(selection: second.id)))
        try #require(refusal.kind == .refused)
        let item = try choiceEvidence(refusal)
        try #require(item.rechecked.contains(first.selection) && item.confirmations?[first.selection]?.fetchStarted == nil)
        let retained = try selection.observation.prerequisites
        try #require(retained.contains { $0.requirement == blocker.requirement } == listed)
        try #require(!retained.contains { $0.requirement == independent.requirement })
        let prior = try capture(120)
        #expect(try prior.selectionCheck(first).gap?.elapsed == 15)
        if listed {
            _ = try proveVisitBlocker(at: 125)
            if conflicting {
                try replaceVisit(refusal) { copy in
                    if path == "partial" {
                        copy.interruptedIssues?[second.id]?.issue = IssueDigest(
                            id: linked.id, number: linked.number + 1, digest: linked.digest)
                    } else {
                        copy.nativeBlockers = [0]
                    }
                }
                #expect(throws: DuskError.incompatible, "Unattributed blocker, \(path)") { _ = try capture(126) }
                return
            }
        } else {
            time = 125
            repository = normal
            try refresh()
        }
        do {
            let after = try capture(126, previous: prior)
            try loseSelection(at: 130)
            try checkVisitAge(3590, after: after)
        } catch {
            Issue.record("Shared issue, \(path). \(error)")
        }
    }

    mutating func refusedEdits(returning: Bool, submitted: Int? = nil) throws {
        try prepareVisitBlocker(repeatRead: true)
        let first = try task
        try loseSelection(at: 120)
        let prior = try capture(120)
        try #require(selection.revision == 3)
        let amendment = try proveVisitBlocker(at: 125)
        try #require(selection.revision == 4)
        let revision = try #require(amendment.revision)
        let recovered = try capture(126, previous: prior)
        time = 129
        let grant = try delegate([Self.item, Self.pairAlias])
        let normal = Self.stub()
        let changed = Self.stub(body: "Edited on the first visit")
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            let reader = returning && candidate.pullRequest != nil ? normal : changed
            var read = try reader.observe(project, candidate, projects, &progress)
            read.prerequisites = first.prerequisites + [Self.visitBlocker.verified]
            return read
        })
        time = 130
        let reply = try submit(delegated(grant))
        try #require(reply.kind == .refused && reply.message == DuskError.held.rawValue)
        let item = try choiceEvidence(reply)
        try #require(item.observations.count == 2 && item.confirmations?[first.selection]?.samples?.count == 2)
        try #require(selection.revision == (returning ? 6 : 5))
        if returning {
            try checkVisitAge(3590, after: recovered)
        } else {
            #expect(try capture(3720, previous: recovered).selectionCheck(first).gap == nil)
        }
        if let submitted {
            let altered = Refresh(selection: first.selection, revision: submitted, requirements: [Self.visitBlocker.proof])
            try replaceRefresh(altered, at: revision)
            #expect(throws: DuskError.incompatible, "Submitted \(submitted) before refused aliases") {
                _ = try capture(3720)
            }
        }
    }

    /// Keep the real confirmation and stored selection independent of
    /// the returned check. Each alteration changes only one source.
    mutating func firstVisitProof(_ variant: String, confirm: Bool) throws {
        try prepareVisitBlocker()
        let first = try task
        let key = Self.visitBlocker.verified.requirement
        try loseSelection(at: 120)
        let prior = try capture(120)
        let reply = try proveVisitBlocker(at: 125, confirm: confirm)
        let item = try choiceEvidence(reply)
        let proof = item.confirmations?[first.selection]?.deliveries?[key]
        try #require((proof != nil) == confirm)
        let read = try #require(item.observations.first)
        let index = try #require(read.prerequisites.firstIndex { $0.requirement == key })
        let pin = try #require(read.prerequisites[index].delivery)
        try #require(pin.id == "pull-11" && pin.merge == Self.tree)
        try #require(selection.observation.prerequisites[index].delivery == pin)
        try loseSelection(at: 130)
        try checkVisitAge(3590, after: prior)
        var changed = read
        if variant == "returnID" || variant == "returnMerge" {
            changed.prerequisites[index].delivery = .init(item: pin.item, id: variant == "returnID" ? "pull-12" : pin.id,
                                                         head: pin.head, merge: variant == "returnMerge" ? Self.head : pin.merge)
        }
        if variant == "legacy" {
            changed.prerequisites[index].delivery?.merge = nil
            changed.prerequisites[index].proofReadOrder = 99
        }
        try replaceVisit(reply, reads: [changed]) { altered in
            guard let proof else { return }
            let delivery = Check.Delivery(item: variant == "confirmItem" ? "example/review#12" : pin.item,
                                          id: variant == "confirmID" ? "pull-12" : pin.id,
                                          head: variant == "confirmHead" ? Self.tree : pin.head,
                                          merge: variant == "confirmMerge" ? Self.head : pin.merge)
            let value = Evidence.Confirmation.Proof(issueID: variant == "confirmIssue" ? "issue-24" : proof.issueID,
                                                    delivery: delivery, issue: proof.issue, pull: proof.pull, link: proof.link)
            altered.confirmations?[first.selection]?.deliveries?[key] = value
        }
        if variant == "legacy" {
            try checkVisitAge(3590, after: prior)
        } else {
            #expect(throws: DuskError.incompatible, "\(variant), confirmation \(confirm)") { _ = try capture(3720) }
        }
    }
}

@Suite struct ReportingAdmissionVisits {
    @Test func aRetryCanLoseTheFirstNativeListing() throws {
        let clocks: [(Int64, Int64)] = [(124, 124), (124, 125), (124, 120), (120, 124), (125, 124)]
        for (decision, commit) in clocks {
            for missing: Int? in [nil, 7, 8, 10] {
                var local = try AdmissionFixture()
                try local.retryNewListing(missing: missing, decision: decision, commit: commit)
            }
        }
    }

    @Test func aCompletedAliasCanRegressBeforeTheInterruption() throws {
        var local = try AdmissionFixture()
        try local.prepareVisitBlocker()
        _ = try local.proveVisitBlocker(at: 115)
        try local.loseSelection(at: 120)
        let prior = try local.capture(120)
        let first = try local.task
        let refused = try local.interruptedVisit(AdmissionFixture.pairAlias, pending: true)
        let item = try local.choiceEvidence(refused)
        try #require(item.interruptedIssues?[first.selection]?.number == 7 && item.holds[first.selection.uuidString] != nil)
        try #require(item.confirmations?[first.selection]?.fetchStarted == nil)
        let retained = try #require(local.selection.observation.prerequisites.last)
        try #require(!retained.verified && retained.delivery == AdmissionFixture.visitBlocker.verified.delivery)
        let beforeProof = try local.capture(126, previous: prior)
        #expect(try beforeProof.selectionCheck(first).gap?.elapsed == 6)
        _ = try local.proveVisitBlocker(at: 127)
        try local.loseSelection(at: 130)
        try local.checkVisitAge(3590, after: beforeProof)
    }

    @Test func aRefusalCanRetainTheSharedIssuesNativeBlocker() throws {
        for path in ["native", "partial", "nomination"] {
            var local = try AdmissionFixture()
            try local.shareListing(path)
        }
    }

    @Test func refusedAliasEditsNeedBothRevisions() throws {
        for submitted: Int? in [nil, 2, 4] {
            var local = try AdmissionFixture()
            try local.refusedEdits(returning: true, submitted: submitted)
        }
        var once = try AdmissionFixture()
        try once.refusedEdits(returning: false)
    }

    @Test func eachAliasKeepsItsOwnVisit() throws {
        let bare = Candidate(item: "example/review#17", requirements: [])
        for next in [AdmissionFixture.pairAlias, AdmissionFixture.pullAlias, bare] {
            for early in [true, false] {
                var local = try AdmissionFixture()
                try local.admit()
                try local.loseSelection(at: 120)
                let prior = try local.capture(120)
                let reply = try local.interruptedVisit(next, mappingFailure: early)
                let first = try local.task
                let item = try local.choiceEvidence(reply)
                try #require(item.interruptedIssues?[first.selection] != nil)
                try local.loseSelection(at: 130)
                try local.checkVisitAge(3600, after: prior)
            }
        }
    }

    @Test func legacyMergeAndFreshReadOrderRemainUsable() throws {
        for confirm in [true, false] {
            var local = try AdmissionFixture()
            try local.firstVisitProof("legacy", confirm: confirm)
        }
    }
}

@Suite struct ReportingAdmissionVisitsControls {
    @Test func interruptedPullTenCannotAccountForPullSeven() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        try local.loseSelection(at: 120)
        let prior = try local.capture(120)
        let next = Candidate(item: "https://github.com/example/review/pull/10", requirements: [])
        let reply = try local.interruptedVisit(next)
        let item = try local.choiceEvidence(reply)
        try #require(item.confirmations?[first.selection]?.fetchStarted != nil && item.interruptedIssues == nil)
        try local.loseSelection(at: 130)
        try local.checkVisitAge(3590, after: prior)
        try local.replaceVisit(reply, holding: (first.selection, .observation)) { copy in
            copy.confirmations?[first.selection]?.fetchStarted = nil
            copy.interruptedIssues = [first.selection: ObservationProgress(repository: 99, pullID: "pull-7", number: 7)]
        }
        #expect(throws: DuskError.incompatible, "Interrupted explicit pull ten") { _ = try local.capture(3720) }
    }

    @Test func theFirstProofMustMatchTheRetainedDelivery() throws {
        for confirm in [true, false] {
            var local = try AdmissionFixture()
            try local.firstVisitProof("returnID", confirm: confirm)
        }
        var changed = try AdmissionFixture()
        try changed.firstVisitProof("returnMerge", confirm: true)
    }

    @Test func theFirstProofMustMatchItsConfirmation() throws {
        for variant in ["confirmID", "confirmHead", "confirmIssue", "confirmItem", "confirmMerge"] {
            var local = try AdmissionFixture()
            try local.firstVisitProof(variant, confirm: true)
        }
    }

    @Test func aDiscardedListingCannotExplainAStoredRecovery() throws {
        var local = try AdmissionFixture()
        try local.registerSupport()
        try local.admitUnlinked()
        try local.selectSupport()
        let first = try local.task
        try local.loseSelection(at: 120)
        let before = try local.capture(120)
        local.time = 121
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pull(8), AdmissionFixture.pull(10)],
                                       until: 125)
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        local.time = 124
        local.repository = AdmissionFixture.mappedReader(missing: 8, listing: true)
        let reply = try local.submit(local.delegated(grant))
        try #require(local.choiceEvidence(reply).confirmations?[first.selection]?.fetchStarted != nil)
        try local.loseSelection(at: 130)
        try #require(local.selection.revision == 4)
        try local.checkVisitAge(3590, after: before)
        try local.replaceVisit(reply, skipping: first.selection)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
    }

    @Test func relatedBlockersNeedTheSameIssueAndListing() throws {
        for path in ["native", "partial"] {
            var local = try AdmissionFixture()
            try local.shareListing(path, conflicting: true)
        }
    }
}

private extension AdmissionFixture {
    /// The native read precedes the capacity check. An independent term
    /// can name the same issue without supplying a delivery or a winner.
    static func independentListing(missing: Int? = nil) -> RepositoryClient {
        let mapped = mappedReader(missing: missing, listing: true)
        return RepositoryClient(register: mapped.register, observe: { project, candidate, projects, progress in
            var read = try mapped.observe(project, candidate, projects, &progress)
            guard read.target.number == 8 else { return read }
            progress?.dependencies = [:]
            let key = "example/support#19"
            let overlap = candidate.requirements.contains { $0.issue == key }
            if !overlap && candidate.requirements.count == Requirement.limit { throw DuskError.observation }
            let blockers = progress?.blockers
            read.prerequisites = candidate.requirements.map { term in
                Check(requirement: term.issue, result: term.result ?? "Independent QA", verified: false,
                      evidence: "Independent result unverified.", next: "Check the independent evidence.",
                      issueID: blockers?[term.issue])
            }
            return read
        })
    }

    mutating func retryIndependentListing(full: Bool, overflow: Bool, missing: Int?,
                                          decision: Int64, commit: Int64) throws {
        try registerSupport()
        try admitUnlinked()
        try selectSupport()
        let first = try task
        let peer = try #require(records.selections.last)
        try loseSelection(at: 120)
        let before = try capture(120)
        var terms = [Requirement(issue: overflow ? "example/support#132" : "example/support#19", result: "QA")]
        if full {
            terms += (101...131).map { Requirement(issue: "example/support#\($0)", result: "Additional QA") }
            try #require(terms.count == Requirement.limit)
        }
        time = 121
        let next = Candidate(item: "example/review#8", requirements: terms)
        let grant = try delegate([Self.item, next], until: 125)
        let input = try Choice(expected: expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(input), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        time = 123
        repository = Self.independentListing()
        guard case .observed(let start) = try environment.prepare(job) else { throw DuskError.storage }
        let initial = job.decide(start)
        let retry = job.retrying(initial)
        try #require(initial.use == nil && retry.priorComparison == nil && retry.retryReads.count == 1)
        try #require(retry.retryReads[peer.id]?.samples.first?.issue.id == "issue-19")
        try #require(start.findings.observed.count == (overflow ? 1 : 2))
        try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .stale = try portfolio.commit(initial, now: { 123 }) else { throw DuskError.storage }
        repository = Self.independentListing(missing: missing)
        guard case .observed(let fresh) = try environment.prepare(retry) else { throw DuskError.storage }
        let attempt = retry.decide(Prepared(instruction: fresh.instruction, current: fresh.current,
                                            findings: fresh.findings, time: decision,
                                            newID: fresh.newID, operation: fresh.operation))
        guard case .recorded(let reply, let saved) = try portfolio.commit(attempt, now: { commit })
        else { throw DuskError.storage }
        try #require(reply.kind == .refused && !saved.uses.contains { $0.grant == grant })
        try #require(saved.tasks.count == 1 && saved.tasks.first?.id == first.id && saved.selections.count == 2)
        let item = try choiceEvidence(reply)
        if commit != 124 && missing != nil {
            try #require(item.rechecked.isEmpty && item.confirmations == nil && item.priorComparison == nil)
            try #require(selection.revision == 2)
            try #require(selection.gap == .observation)
        }
        do {
            let after = try capture(126, previous: before)
            #expect(after.pending.contains { $0.selection.id == peer.id })
            #expect(after.report.rows.count == 1)
            let continuous = commit != 124 || missing == 7 || (missing == nil && decision != 124)
            try loseSelection(at: 130)
            try checkVisitAge(continuous ? 3600 : 3590, after: after)
        } catch {
            let path = "Listing with \(terms.count) terms, overflow \(overflow), missing \(String(describing: missing))"
            Issue.record("\(path), decision \(decision), commit \(commit). \(error)")
        }
    }

    /// Only the original issue designation resolves the reverse link.
    static func reverseReader(_ extra: [Check]) -> RepositoryClient {
        let normal = stub()
        return RepositoryClient(register: normal.register, observe: { project, _, projects, progress in
            var read = try normal.observe(project, Self.item, projects, &progress)
            var link = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            link.resolvedPull = ("pull-7", 7)
            link.reverseReadOrder = DispatchTime.now().uptimeNanoseconds
            progress = link
            read.prerequisites += extra
            return read
        })
    }

    mutating func reverseHold(regression: Bool, substitute: Bool = false) throws {
        repository = Self.reverseReader([])
        try register()
        try select(Candidate(item: "example/review#17", requirements: []))
        let admission = try allowAdmission()
        try #require(submit(.admit(admission)).kind == .committed)
        let first = try task
        let blocker = Self.visitBlocker
        time = 110
        repository = Self.reverseReader([blocker.pending])
        try refresh()
        time = 115
        repository = Self.reverseReader([blocker.verified])
        let initial = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try #require(submit(.refresh(initial)).kind == .committed)
        time = 120
        missSelections([17])
        let action = Refresh(selection: first.selection)
        try #require(submit(.refresh(action)).kind == .refused)
        let prior = try capture(120)
        time = 125
        let check = regression ? blocker.pending : blocker.verified
        supplyPrerequisites(first.prerequisites + [check])
        let alias = try Choice(expected: expected, project: "review", candidate: Self.item)
        let reply = try submit(.select(alias))
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && item.holds[first.selection.uuidString] == .observation)
        try #require(item.observations.count == 1 && item.confirmations?[first.selection]?.fetchStarted == nil)
        let held = try selection
        try #require(held.reverseIssueNumber == 17 && held.revision == (regression ? 5 : 4))
        try #require(held.observation.prerequisites.last?.verified == !regression)
        try #require(held.observation.prerequisites.last?.delivery == blocker.verified.delivery)
        let before = try capture(126, previous: prior)
        #expect(try before.selectionCheck(first).gap?.elapsed == 6)
        time = 127
        repository = Self.reverseReader([blocker.verified])
        let amendment = Refresh(selection: first.selection, revision: held.revision, requirements: [blocker.proof])
        let restored = try submit(.refresh(regression ? amendment : action))
        try #require(restored.kind == .committed)
        try #require(selection.gap == nil)
        if substitute {
            var other = blocker.proof
            other.head = Self.tree
            let changed = Refresh(selection: first.selection, revision: held.revision, requirements: [other])
            let revision = try #require(restored.revision)
            try replaceRefresh(changed, at: revision)
            #expect(throws: DuskError.incompatible) { _ = try capture(128) }
            return
        }
        let recovered = try capture(128, previous: before)
        #expect(try recovered.selectionCheck(first).gap == nil)
        time = 130
        missSelections([17])
        try #require(submit(.refresh(action)).kind == .refused)
        try checkVisitAge(3590, after: recovered)
    }

    /// A rejected refresh can still deliver the native list for issue 17.
    /// PR8's separate QA requirement must never replace PR7's delivery check.
    mutating func retainedListing(shared: Bool, listed: Bool = true, partial: Bool = false) throws -> Reply {
        try admit()
        let first = try task
        let issue = try #require(selection.observation.issue)
        try loseSelection(at: 105)
        let normal = Self.stub()
        let key = Self.visitBlocker.pending.requirement
        let qa = Check(requirement: key, result: "Independent QA", verified: false,
                       evidence: "Independent result unverified.", next: "Check the independent evidence.")
        let original = first.target
        let other = Target(repository: 99, pullID: "pull-8", number: 8, base: original.base,
                           head: original.head, checkout: original.checkout, issueID: nil, state: .open)
        let before = ReviewObservation(target: other, created: "2026-02-01T00:00:00Z", issue: nil, prerequisites: [qa])
        if shared {
            repository = RepositoryClient(register: normal.register, observe: { _, _, _, _ in before })
            time = 107
            try select(Candidate(item: "https://github.com/example/review/pull/8",
                                 requirements: [Requirement(issue: key, result: qa.result)]))
        }
        let subject = try #require(records.selections.last)
        let base = PullSide(repository: 99, name: Self.name, branch: "main",
                            commit: String(repeating: "c", count: 64), tree: Self.tree)
        let target = Target(repository: 99, pullID: subject.target.pullID, number: subject.target.number,
                            base: shared ? other.base : base, head: original.head, checkout: original.checkout,
                            issueID: issue.id, state: .open)
        repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var read = ObservationProgress(repository: 99, pullID: target.pullID, number: target.number)
            read.record(issue)
            var term = qa
            if listed {
                read.blockers[key] = "issue-23"
                term.issueID = "issue-23"
            }
            progress = read
            if partial { throw DuskError.observation }
            let checks = first.prerequisites + (listed ? [Self.visitBlocker.pending] : [])
            return ReviewObservation(target: target, created: before.created, issue: issue,
                                     prerequisites: shared ? [term] : checks)
        })
        time = 110
        let reply = try submit(.refresh(.init(selection: subject.id)))
        try #require(reply.kind == .refused)
        let evidence = try choiceEvidence(reply)
        try #require(evidence.nativeBlockers == nil && evidence.confirmations?[first.selection]?.fetchStarted == nil)
        let own = try selection
        try #require(own.target == original && own.gap == (shared ? .observation : .identity))
        let retained = own.observation.prerequisites.first { $0.requirement == key }
        try #require((retained != nil) == listed)
        if let retained {
            try #require(!retained.verified && retained.outcome == .mergedDelivery && retained.issueID == "issue-23")
            try #require(retained.delivery == nil && retained.result != qa.result)
        }
        return reply
    }

    mutating func amendListing(shared: Bool, listed: Bool = true, partial: Bool = false, lost: Bool = false) throws {
        _ = try retainedListing(shared: shared, listed: listed, partial: partial)
        let first = try task
        let before = try capture(120)
        #expect(try before.selectionCheck(first).gap?.elapsed == 15)
        if lost {
            time = 125
            missSelections([7])
            let update = try Refresh(selection: first.selection, revision: selection.revision,
                                     requirements: [Self.visitBlocker.proof])
            let reply = try submit(.refresh(update))
            try #require(reply.kind == .refused)
            try #require(choiceEvidence(reply).selection == first.selection)
        } else if listed {
            _ = try proveVisitBlocker(at: 125)
        } else {
            time = 125
            repository = Self.stub()
            try refresh()
        }
        do {
            let after = try capture(126, previous: before)
            #expect(try after.selectionCheck(first).gap?.elapsed == (lost ? 21 : nil))
            #expect(after.reportViews.choice == .fallback(includeJSON: true))
            try loseSelection(at: 130)
            if lost {
                let current = try capture(3720, previous: after)
                #expect(try current.selectionCheck(first).gap?.elapsed == 3615)
                #expect(current.reportViews.choice == .fallback(includeJSON: true))
            } else {
                try checkVisitAge(3590, after: after)
            }
        } catch {
            Issue.record("Retained listing, shared \(shared), listed \(listed), partial \(partial), lost \(lost). \(error)")
        }
    }

    /// An unchanged refresh leaves room in the upper bound before the
    /// amendment. Only subsequent changes can rule out a late input.
    mutating func aliasChecks(edit: Bool, repeatProof: Bool = false, bothKeys: Bool = false,
                              submitted: Int? = nil) throws {
        try prepareVisitBlocker(repeatRead: true)
        let first = try task
        try loseSelection(at: 120)
        let prior = try capture(120)
        try #require(selection.revision == 3)
        let amendment = try proveVisitBlocker(at: 125)
        try #require(selection.revision == 4)
        let recovered = try capture(126, previous: prior)
        time = 129
        let grant = try delegate([Self.item, Self.pairAlias])
        let normal = Self.stub()
        let updated = Self.stub(body: "Another issue edit")
        let unverified = Self.stub(verified: false)
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            let initial = candidate.pullRequest == nil
            let client = initial && edit ? updated : normal
            var read = try client.observe(project, candidate, projects, &progress)
            if bothKeys && initial {
                read.prerequisites = try unverified.observe(project, candidate, projects, &progress).prerequisites
            }
            let blocker = Self.visitBlocker
            var check = initial && !repeatProof ? blocker.pending : blocker.verified
            check.delivery = blocker.verified.delivery
            check.proofReadOrder = initial ? 42 : 44
            read.prerequisites.append(check)
            var link = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            link.issue = read.issue
            link.issueReadOrder = 60
            progress = link
            return read
        })
        time = 130
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && item.observations.count == 2)
        try #require(item.confirmations?[first.selection]?.samples?.map(\.order) == [60, 60])
        try #require(selection.revision == (repeatProof ? 4 : 6))
        if repeatProof {
            #expect(try capture(3720, previous: recovered).selectionCheck(first).gap == nil)
        } else {
            try checkVisitAge(3590, after: recovered)
        }
        guard let submitted else { return }
        let update = Refresh(selection: first.selection, revision: submitted, requirements: [Self.visitBlocker.proof])
        let revision = try #require(amendment.revision)
        try replaceRefresh(update, at: revision)
        #expect(throws: DuskError.incompatible, "Input \(submitted), digest edit \(edit), both keys \(bothKeys)") {
            _ = try capture(3720)
        }
    }

    /// PR7 completes before PR10 fails. Discovery copies the partial read to
    /// both selections only when the failed lookup reached their shared issue.
    mutating func splitLookup(shared: Bool, alteration: String? = nil) throws {
        try admit()
        let first = try task
        let linked = try #require(selection.observation.issue)
        let explicit = Candidate(item: "https://github.com/example/review/pull/10", requirements: [])
        time = 108
        try select(explicit)
        let tenth = try #require(records.selections.last)
        let other = try #require(tenth.observation.issue)
        try loseSelection(at: 120)
        let before = try capture(120)
        time = 124
        let grant = try delegate([Self.item, explicit])
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            if candidate == explicit {
                var missed = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                missed.record(shared ? linked : other)
                progress = missed
                throw DuskError.observation
            }
            return try normal.observe(project, candidate, projects, &progress)
        })
        time = 125
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        let partial = try #require(item.interruptedIssues?[tenth.id])
        try #require(item.interruptedIssues?.count == (shared ? 2 : 1))
        try #require((item.holds[first.selection.uuidString] != nil) == shared)
        try #require((item.confirmations?[first.selection]?.fetchStarted == nil) == shared)
        try loseSelection(at: 130)
        try checkVisitAge(shared ? 3600 : 3590, after: before)
        let clean = try capture(3720)
        let age = try #require(clean.selectionCheck(first).gap)
        #expect(age.checks(after: nil, gap: true).contains(.verifyCause) == shared)
        if !shared {
            let due = try capture(3730, previous: clean)
            #expect(try due.selectionCheck(first).gap?.checks(after: clean.report.cutoff, gap: true) == [.verifyCause])
        }
        guard let alteration else { return }
        if shared {
            try replaceVisit(reply) { copy in
                var changed = partial
                switch alteration {
                case "pull": changed.pullID = "pull-9"
                case "issue": changed.issue = other
                case "digest": changed.issue = IssueDigest(id: linked.id, number: linked.number, digest: Self.tree)
                case "time": changed.issueReadOrder = 10
                case "blocker": changed.blockers["example/review#23"] = "issue-23"
                default: changed.dependencies["example/review#23"] = .init(issueID: "issue-23", closed: false)
                }
                copy.interruptedIssues?[tenth.id] = changed
            }
        } else {
            try replaceVisit(reply, holding: (first.selection, .observation)) { copy in
                var extra = partial
                extra.issue = linked
                copy.interruptedIssues?[first.selection] = extra
                var proof = Evidence.Confirmation()
                proof.samples = copy.confirmations?[first.selection]?.samples
                proof.fingerprint = proof.samples?.last?.order
                if alteration == "timed", let sample = extra.linkedIssue { proof.record(sample) }
                copy.confirmations?[first.selection] = proof
            }
        }
        #expect(throws: DuskError.incompatible, "Conflicting interruption, \(alteration)") { _ = try capture(3720) }
        if alteration == "dual" {
            // Swap the two UUID/value pairs in the stored body. The reader
            // must reach the same conclusion in either order.
            let revision = try #require(reply.revision)
            try portfolio.database.write { db in
                let stored = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                               arguments: [revision])
                let bytes = try #require(stored)
                var body = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                let pairs = try #require(body["interruptedIssues"] as? [Any])
                try #require(pairs.count == 4)
                body["interruptedIssues"] = Array(pairs.suffix(2)) + Array(pairs.prefix(2))
                let edited = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
                try db.changeOneRow("UPDATE evidence SET body=? WHERE revision=?", arguments: [edited, revision])
            }
            #expect(throws: DuskError.incompatible, "Reversed interruption") { _ = try capture(3720) }
        }
    }
}

@Suite struct ReportingAdmissionOverlap {
    @Test func anIndependentTermCanShareTheDiscardedListing() throws {
        let clocks: [(Int64, Int64)] = [(124, 124), (124, 125), (124, 120), (120, 124), (125, 124)]
        for (decision, commit) in clocks {
            for missing: Int? in [nil, 7, 8] {
                var local = try AdmissionFixture()
                try local.retryIndependentListing(full: false, overflow: false, missing: missing,
                                                  decision: decision, commit: commit)
            }
        }
    }

    @Test func aFullListCanRecordTheReadBeforeCheckingCapacity() throws {
        for overflow in [false, true] {
            for commit: Int64 in [124, 120, 125] {
                for missing in [7, 8] {
                    var local = try AdmissionFixture()
                    try local.retryIndependentListing(full: true, overflow: overflow, missing: missing,
                                                      decision: 124, commit: commit)
                }
            }
        }
    }

    @Test func theReverseLinkHoldCanOutliveACompletedCheck() throws {
        for regression in [false, true] {
            var local = try AdmissionFixture()
            try local.reverseHold(regression: regression)
        }
    }

    @Test func aChangedBaseCanStillRevealANativeBlocker() throws {
        var clean = try AdmissionFixture()
        try clean.amendListing(shared: false, listed: false)
        for lost in [false, true] {
            var local = try AdmissionFixture()
            try local.amendListing(shared: false, lost: lost)
        }
    }

    @Test func theSharedIssueKeepsOnlyTheListing() throws {
        var unlisted = try AdmissionFixture()
        try unlisted.amendListing(shared: true, listed: false)
        var partial = try AdmissionFixture()
        try partial.amendListing(shared: true, partial: true)
        for lost in [false, true] {
            var local = try AdmissionFixture()
            try local.amendListing(shared: true, lost: lost)
        }
    }

    @Test func eachChangedVisitCountsOnce() throws {
        for edit in [false, true] {
            var local = try AdmissionFixture()
            try local.aliasChecks(edit: edit)
        }
        var both = try AdmissionFixture()
        try both.aliasChecks(edit: false, bothKeys: true)
        var repeated = try AdmissionFixture()
        try repeated.aliasChecks(edit: false, repeatProof: true)
    }

    @Test func aSharedInterruptionKeepsTheEarlierGap() throws {
        for shared in [true, false] {
            let disk: Fixture
            do {
                var local = try AdmissionFixture()
                try local.splitLookup(shared: shared)
                disk = local.fixture
            }
            let reopened = try AdmissionFixture(disk)
            let snapshot = try reopened.capture(3720)
            #expect(try snapshot.selectionCheck(reopened.task).gap?.elapsed == (shared ? 3600 : 3590))
        }
    }
}

@Suite struct ReportingAdmissionOverlapControls {
    @Test func aHeldRegressionPreservesTheOriginalPin() throws {
        var local = try AdmissionFixture()
        try local.reverseHold(regression: true, substitute: true)
    }

    @Test func aRefusedRefreshNeedsAnAttributableListing() throws {
        for shared in [true, false] {
            for edit in ["mask", "identity", "link"] {
                var local = try AdmissionFixture()
                let reply = try local.retainedListing(shared: shared)
                let item = try local.choiceEvidence(reply)
                var read = try #require(item.observations.first)
                let last = read.prerequisites.count - 1
                _ = try local.proveVisitBlocker(at: 125)
                if edit == "identity" { read.prerequisites[last].issueID = "issue-24" }
                if edit == "link", let old = read.issue {
                    read.issue = IssueDigest(id: old.id, number: 18, digest: old.digest)
                }
                try local.replaceVisit(reply, reads: [read]) { copy in
                    if edit == "mask" { copy.nativeBlockers = [0] }
                }
                #expect(throws: DuskError.incompatible, "Listing \(edit), shared \(shared)") {
                    _ = try local.capture(126)
                }
            }
        }
    }

    @Test func returningToVerifiedNeedsBothRevisions() throws {
        for edit in [false, true] {
            for submitted in [2, 4] {
                var local = try AdmissionFixture()
                try local.aliasChecks(edit: edit, submitted: submitted)
            }
        }
        var both = try AdmissionFixture()
        try both.aliasChecks(edit: false, bothKeys: true, submitted: 4)
    }

    @Test func oneFailedPositionCannotReadTwoIssues() throws {
        for change in ["dual", "timed"] {
            var local = try AdmissionFixture()
            try local.splitLookup(shared: false, alteration: change)
        }
    }

    @Test func allRecipientsMustDescribeTheSamePartialRead() throws {
        for change in ["pull", "issue", "digest", "time", "blocker", "detail"] {
            var local = try AdmissionFixture()
            try local.splitLookup(shared: true, alteration: change)
        }
    }

    @Test func aRepeatedNativeReadCannotExcuseAnOmittedPeer() throws {
        var local = try AdmissionFixture()
        try local.registerSupport()
        try local.admitUnlinked()
        try local.selectSupport()
        let first = try local.task
        let extra = Requirement(issue: "example/support#19", result: "Independent QA")
        let next = Candidate(item: "example/review#8", requirements: [extra])
        local.time = 121
        let grant = try local.delegate([AdmissionFixture.item, next, AdmissionFixture.pull(10)])
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        local.time = 124
        local.repository = AdmissionFixture.independentListing(missing: 10)
        let reply = try local.submit(local.delegated(grant))
        let item = try local.choiceEvidence(reply)
        try #require(item.observations.count == 2 && item.observations.last?.prerequisites.first?.issueID == "issue-19")
        try #require(item.nativeBlockers == nil && item.confirmations?[first.selection]?.fetchStarted != nil)
        try #require(local.selection.revision == 1)
        #expect(try local.capture(126).reportViews.choice == .fallback(includeJSON: true))
        try local.replaceVisit(reply, skipping: first.selection)
        #expect(throws: DuskError.incompatible, "Resampled independent term") { _ = try local.capture(126) }
    }

    @Test func clearingAndRestoringOnlyTheHoldConsumesTwoRevisions() throws {
        var local = try AdmissionFixture()
        try local.prepareVisitBlocker(repeatRead: true)
        let first = try local.task
        try local.loseSelection(at: 120)
        let amendment = try local.proveVisitBlocker(at: 125)
        try local.loseSelection(at: 126)
        try #require(local.selection.revision == 5)
        let before = try local.capture(127)
        local.time = 129
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pairAlias])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            if candidate.pullRequest != nil {
                progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                throw DuskError.observation
            }
            var read = try normal.observe(project, candidate, all, &progress)
            read.prerequisites = first.prerequisites + [AdmissionFixture.visitBlocker.verified]
            return read
        })
        local.time = 130
        let reply = try local.submit(local.delegated(grant))
        try #require(reply.kind == .refused)
        try #require(local.selection.revision == 7)
        let after = try local.capture(131, previous: before)
        #expect(try after.selectionCheck(first).gap?.elapsed == 5)
        let wrong = Refresh(selection: first.selection, revision: 4, requirements: [AdmissionFixture.visitBlocker.proof])
        let revision = try #require(amendment.revision)
        try local.replaceRefresh(wrong, at: revision)
        #expect(throws: DuskError.incompatible, "Two changes to the hold") { _ = try local.capture(131) }
    }
}

private extension AdmissionFixture {
    /// The PR can verify a delivery while only the original issue can
    /// resolve the reverse link. Repeating that proof keeps its first sample.
    mutating func repeatHeldProof(at times: [Int64], reopened: Bool = true, recover: Bool = false) throws {
        repository = Self.reverseReader([])
        try register()
        try select(Candidate(item: "example/review#17", requirements: []))
        let admission = try allowAdmission()
        try #require(submit(.admit(admission)).kind == .committed)
        let first = try task
        let blocker = Self.visitBlocker
        time = 110
        repository = Self.reverseReader([blocker.pending])
        try refresh()
        time = 115
        repository = Self.reverseReader([blocker.verified])
        let proof = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try #require(submit(.refresh(proof)).kind == .committed)
        if reopened {
            time = 116
            repository = Self.reverseReader([blocker.pending])
            try refresh()
            try #require(selection.observation.prerequisites.last?.verified == false)
        }
        let original = Change.refresh(Refresh(selection: first.selection))
        time = 120
        missSelections([17])
        try #require(submit(original).kind == .refused)
        try #require(selection.gap == .observation)
        let before = try capture(120)
        for (index, moment) in times.enumerated() {
            time = moment
            var fresh = blocker.verified
            fresh.proofReadOrder = UInt64(50 + index)
            supplyPrerequisites(first.prerequisites + [fresh])
            let alias = try Choice(expected: expected, project: "review", candidate: Self.item)
            let reply = try submit(.select(alias))
            let item = try choiceEvidence(reply)
            let held = try selection
            let installed = try #require(held.observation.prerequisites.last)
            try #require(reply.kind == .refused && item.holds[first.selection.uuidString] == .observation)
            try #require(item.confirmations?[first.selection]?.fetchStarted == nil)
            try #require(held.revision == (reopened ? 6 : 4) && held.gap == .observation)
            try #require(installed.verified && installed.delivery == blocker.verified.delivery)
            try #require(installed.proofReadOrder == (reopened ? 50 : blocker.verified.proofReadOrder))
        }
        if recover {
            time = 128
            repository = Self.reverseReader([blocker.verified])
            try refresh()
            try #require(selection.gap == nil)
            time = 130
            missSelections([17])
            try #require(submit(original).kind == .refused)
            try #require(selection.revision == 8)
        }
        do {
            try checkVisitAge(recover ? 3590 : 3600, after: before)
        } catch {
            Issue.record("Held proof at \(times), reopened \(reopened), recovered \(recover). \(error)")
        }
    }

    /// The retry sees PR8 without a link. Its independent QA term remains,
    /// but the retry no longer reads the issue behind the pending selection.
    static func retryWithoutLink(missing: Int?) -> RepositoryClient {
        let client = independentListing(missing: missing)
        return RepositoryClient(register: client.register, observe: { project, candidate, all, progress in
            var read = try client.observe(project, candidate, all, &progress)
            let old = read.target
            guard old.number == 8 else { return read }
            let target = Target(repository: old.repository, pullID: old.pullID, number: old.number,
                                base: old.base, head: old.head, checkout: old.checkout, issueID: nil, state: old.state)
            progress = ObservationProgress(repository: old.repository, pullID: old.pullID, number: old.number)
            read.prerequisites[0].issueID = nil
            return ReviewObservation(target: target, created: read.created, issue: nil, prerequisites: read.prerequisites)
        })
    }

    mutating func retryAfterLinkChange(missing: Int?, unlink: Bool, decision: Int64, commit: Int64) throws {
        try registerSupport()
        try admitUnlinked()
        try selectSupport()
        let peer = try #require(records.selections.last)
        try loseSelection(at: 120)
        let prior = try capture(120)
        time = 121
        let term = Requirement(issue: "example/support#19", result: "Independent QA")
        let next = Candidate(item: "example/review#8", requirements: [term])
        let grant = try delegate([next, Self.item], until: 125)
        let order = try Choice(expected: expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(order), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        time = 123
        repository = Self.independentListing()
        guard case .observed(let start) = try environment.prepare(job) else { throw DuskError.storage }
        let initial = job.decide(start)
        let retry = job.retrying(initial)
        try #require(initial.use == nil && retry.priorComparison == nil && retry.retryReads.count == 1)
        try #require(start.findings.observed.first?.value.issue?.number == 18)
        try #require(retry.retryReads[peer.id]?.samples.first?.issue.id == "issue-19")
        try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .stale = try portfolio.commit(initial, now: { 123 }) else { throw DuskError.storage }
        repository = unlink ? Self.retryWithoutLink(missing: missing) : Self.independentListing(missing: missing)
        guard case .observed(let fresh) = try environment.prepare(retry) else { throw DuskError.storage }
        let attempt = retry.decide(Prepared(instruction: fresh.instruction, current: fresh.current,
                                            findings: fresh.findings, time: decision,
                                            newID: fresh.newID, operation: fresh.operation))
        guard case .recorded(let reply, let saved) = try portfolio.commit(attempt, now: { commit })
        else { throw DuskError.storage }
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && !saved.uses.contains { $0.grant == grant })
        try #require(saved.tasks.count == 1 && saved.selections.count == 2)
        if missing != 8 {
            let read = try #require(item.observations.first)
            try #require(read.target.number == 8 && (read.issue == nil) == unlink)
            try #require((attempt.retryReads[peer.id] != nil) == unlink)
        }
        if unlink && missing == 7 && commit != 124 {
            try #require(item.rechecked.isEmpty && item.confirmations == nil && item.priorComparison == nil)
            let held = try selection
            try #require(held.revision == 2 && held.gap == .observation)
        }
        do {
            let after = try capture(126, previous: prior)
            #expect(after.pending.contains { $0.selection.id == peer.id })
            if missing != 7 { try loseSelection(at: 130) }
            let restored = missing == nil && decision == 124 && commit == 124
            try checkVisitAge(restored ? 3590 : 3600, after: after)
        } catch {
            let details = "Retry missing \(String(describing: missing)), unlink \(unlink)"
            Issue.record("\(details), decision \(decision), commit \(commit). \(error)")
        }
    }

    /// A refused alias can mention a new delivery without making it a
    /// prerequisite. This pull has no linked issue to supply a native list.
    mutating func offerUnlinkedTerm(verified: Bool) throws {
        let normal = Self.retryRepository(unlinked: true)
        repository = normal
        try register()
        try admitUnlinked()
        let blocker = Self.visitBlocker
        let extra = verified ? blocker.verified : blocker.pending
        let other = Candidate(item: Self.item.item, requirements: [blocker.proof])
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            read.prerequisites.append(extra)
            return read
        })
        time = 120
        let alias = try Choice(expected: expected, project: "review", candidate: other)
        let reply = try submit(.select(alias))
        let item = try choiceEvidence(reply)
        let held = try selection
        try #require(reply.kind == .refused && reply.message == DuskError.identity.rawValue)
        try #require(item.observations.first?.prerequisites.last == extra && item.nativeBlockers == nil)
        try #require(held.revision == 2 && held.gap == .identity && held.observation.issue == nil)
        try #require(!held.observation.prerequisites.contains { $0.requirement == extra.requirement })
    }

    enum Followup {
        case ordinary, refused, substituted, stale
    }

    /// Exercise the writer's actual refusal separately. A substituted
    /// command leaves the ordinary refresh response and evidence intact.
    mutating func followPrerequisite(_ path: Followup, missing: Bool) throws {
        let first = try task
        let held = try selection
        let linked = held.target.issueID != nil
        let blocker = Self.visitBlocker
        try #require(held.revision == (linked ? 6 : 2))
        if linked {
            try #require(held.observation.prerequisites.last?.verified == true && held.gap == .observation)
        }
        time = linked ? 135 : 125
        let before = try capture(Int(time - 1))
        if missing {
            missSelections([7])
        } else if linked {
            supplyPrerequisites(first.prerequisites + [blocker.verified])
        } else {
            repository = Self.retryRepository(unlinked: true)
        }
        let submitted = held.revision - (path == .stale ? 1 : 0)
        let proof = Refresh(selection: first.selection, revision: submitted, requirements: [blocker.proof])
        let ordinary = Refresh(selection: first.selection)
        let reply = try submit(.refresh(path == .refused ? proof : ordinary))
        let evidence = try choiceEvidence(reply)
        if path == .refused {
            try #require(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            try #require(evidence.selection == nil && evidence.observations.isEmpty && evidence.gap == nil)
            try #require(selection == held)
        } else {
            try #require(evidence.selection == first.selection && evidence.observations.count == (missing ? 0 : 1))
            try #require(reply.kind == (missing ? .refused : .committed))
        }
        let clean = try capture(3720, previous: before)
        if missing || path == .refused {
            try checkVisitAge(linked ? 3590 : 3600, after: before)
        } else {
            #expect(try clean.selectionCheck(first).gap == nil)
        }
        if path == .substituted || path == .stale {
            let revision = try #require(reply.revision)
            try replaceRefresh(proof, at: revision)
            #expect(throws: DuskError.incompatible, "Proof input \(submitted), linked \(linked), missing \(missing)") {
                _ = try capture(3720)
            }
        }
    }

    /// The first alias repeats the proof. The second returns it to pending
    /// and preserves the pin for an amendment through the original selection.
    mutating func finishWithPendingProof() throws {
        try prepareVisitBlocker()
        _ = try proveVisitBlocker(at: 115)
        let first = try task
        let blocker = Self.visitBlocker
        let grant = try delegate([Self.pairAlias, Self.item])
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            read.prerequisites.append(candidate.pullRequest == nil ? blocker.pending : blocker.verified)
            return read
        })
        time = 120
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        try #require(item.observations.map { $0.prerequisites.last?.verified } == [true, false])
        let held = try selection
        try #require(held.gap == .observation && held.revision == 4)
        try #require(held.observation.prerequisites.last?.delivery == blocker.verified.delivery)
        let prior = try capture(121)
        _ = try proveVisitBlocker(at: 125)
        let current = try capture(126, previous: prior)
        #expect(try current.selectionCheck(first).gap == nil)
        try loseSelection(at: 130)
        try checkVisitAge(3590, after: current)
    }

    /// A lookup of PR10 can fail after reading the issue it shares with
    /// PR7. The writer then sends the same progress to both selections.
    mutating func failedChoice(shared: Bool) throws -> (Reply, Selection) {
        try admit()
        let first = try task
        let linked = try #require(selection.observation.issue)
        let explicit = Candidate(item: "https://github.com/example/review/pull/10", requirements: [])
        time = 108
        try select(explicit)
        let tenth = try #require(records.selections.last)
        let other = try #require(tenth.observation.issue)
        try loseSelection(at: 120)
        let before = try capture(120)
        time = 124
        let grant = try delegate([Self.item, explicit])
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            if candidate == explicit {
                var failed = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                failed.record(shared ? linked : other)
                progress = failed
                throw DuskError.observation
            }
            return try normal.observe(project, candidate, all, &progress)
        })
        time = 125
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        try #require(item.interruptedIssues?.count == (shared ? 2 : 1))
        try #require((item.confirmations?[first.selection]?.fetchStarted == nil) == shared)
        try loseSelection(at: 130)
        try checkVisitAge(shared ? 3600 : 3590, after: before)
        let snapshot = try capture(3720)
        let check = try snapshot.selectionCheck(first)
        let gap = try #require(check.gap)
        #expect(gap.checks(after: nil, gap: true).contains(.verifyCause) == shared)
        return (reply, tenth)
    }
}

@Suite struct ReportingAdmissionPrerequisites {
    @Test func repeatedVerificationKeepsTheOriginalReverseHold() throws {
        for times: [Int64] in [[125], [125, 126], [125, 126, 127], [125, 125], [125, 124]] {
            var local = try AdmissionFixture()
            try local.repeatHeldProof(at: times)
        }
        for times: [Int64] in [[125], [125, 126]] {
            var local = try AdmissionFixture()
            try local.repeatHeldProof(at: times, reopened: false)
        }
    }

    @Test func theOriginalDesignationCanStillRecover() throws {
        var local = try AdmissionFixture()
        try local.repeatHeldProof(at: [125, 126], recover: true)
    }

    @Test func aRetryCanLoseTheUnselectedPullsLink() throws {
        let clocks: [(Int64, Int64)] = [(124, 124), (124, 125), (124, 120), (120, 124), (125, 124)]
        for missing: Int? in [nil, 7, 8] {
            for (decision, commit) in clocks {
                var local = try AdmissionFixture()
                try local.retryAfterLinkChange(missing: missing, unlink: true, decision: decision, commit: commit)
            }
            var linked = try AdmissionFixture()
            try linked.retryAfterLinkChange(missing: missing, unlink: false, decision: 124, commit: 125)
        }
    }

    @Test func theLastVerifiedAliasSurvivesARefusal() throws {
        for (edit, missing) in [(false, false), (true, false), (false, true)] {
            for path: AdmissionFixture.Followup in [.ordinary, .refused] {
                var local = try AdmissionFixture()
                try local.aliasChecks(edit: edit)
                try local.followPrerequisite(path, missing: missing)
            }
        }
    }

    @Test func aLaterPendingCheckCanStillUseTheOriginalPin() throws {
        var local = try AdmissionFixture()
        try local.finishWithPendingProof()
    }

    @Test func aConflictingTermCannotChangeUnlinkedPrerequisites() throws {
        for verified in [false, true] {
            for missing in [false, true] {
                for path: AdmissionFixture.Followup in [.ordinary, .refused] {
                    var local = try AdmissionFixture()
                    try local.offerUnlinkedTerm(verified: verified)
                    try local.followPrerequisite(path, missing: missing)
                }
            }
        }
    }

    @Test func onlyASharedInterruptionKeepsTheFirstDeadline() throws {
        for shared in [false, true] {
            var local = try AdmissionFixture()
            _ = try local.failedChoice(shared: shared)
        }
    }
}

@Suite struct ReportingAdmissionPrerequisitesControls {
    @Test func aVerifiedLastVisitRetiresThePendingAmendment() throws {
        for (edit, missing) in [(false, false), (true, false), (false, true)] {
            for path: AdmissionFixture.Followup in [.substituted, .stale] {
                var local = try AdmissionFixture()
                try local.aliasChecks(edit: edit)
                try local.followPrerequisite(path, missing: missing)
            }
        }
    }

    @Test func anUnlinkedNominationCannotCreateAnAmendment() throws {
        for verified in [false, true] {
            for missing in [false, true] {
                for path: AdmissionFixture.Followup in [.substituted, .stale] {
                    var local = try AdmissionFixture()
                    try local.offerUnlinkedTerm(verified: verified)
                    try local.followPrerequisite(path, missing: missing)
                }
            }
        }
    }

    @Test func aSharedIssueRequiresItsOtherRecipient() throws {
        var local = try AdmissionFixture()
        let (reply, tenth) = try local.failedChoice(shared: false)
        let issue = try #require(local.selection.observation.issue)
        let item = try local.choiceEvidence(reply)
        try #require(item.interruptedIssues?[tenth.id]?.issueReadOrder != nil)
        try local.replaceVisit(reply) { copy in
            copy.interruptedIssues?[tenth.id]?.issue = issue
        }
        #expect(throws: DuskError.incompatible, "Missing linked recipient") { _ = try local.capture(3720) }
    }

    @Test func theFailedPullAlsoNeedsItsOwnProgress() throws {
        var local = try AdmissionFixture()
        let (reply, tenth) = try local.failedChoice(shared: true)
        try local.replaceVisit(reply) { copy in
            copy.interruptedIssues?[tenth.id] = nil
        }
        #expect(throws: DuskError.incompatible, "Missing pull recipient") { _ = try local.capture(3720) }
    }
}

private extension AdmissionFixture {
    static var unlinkedCandidate: Candidate {
        let term = Requirement(issue: "example/support#19", result: "Independent QA")
        return Candidate(item: "example/review#8", requirements: [term])
    }

    /// PR8 still had a link when the first discovery read the support issue.
    /// The direct selection records its later state before the retry begins.
    mutating func retryPastSelection(writes: Int, before: Bool, reverse: Bool, missing: Int?, commit: Int64) throws {
        try registerSupport()
        try admitUnlinked()
        try selectSupport()
        let peer = try #require(records.selections.last)
        try loseSelection(at: 120)
        let prior = try capture(120)
        time = 121
        let next = Self.unlinkedCandidate
        let grant = try delegate([next, Self.item], until: 125)
        let order = try Choice(expected: expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(order), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        time = 123
        repository = Self.independentListing()
        guard case .observed(let start) = try environment.prepare(job) else { throw DuskError.storage }
        let initial = job.decide(start)
        let retry = job.retrying(initial)
        try #require(initial.use == nil && retry.priorComparison == nil)
        try #require(start.findings.observed.first?.value.issue?.number == 18)
        try #require(retry.retryReads[peer.id]?.samples.first?.issue.id == "issue-19")
        if before { try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused) }
        repository = Self.retryWithoutLink(missing: nil)
        try select(next)
        let eighth = try #require(records.selections.last)
        try #require(eighth.target.number == 8 && eighth.target.issueID == nil)
        for index in 0..<writes {
            if reverse { time = 121 - Int64(index) }
            try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused)
        }
        try #require(expected == start.current.expected)
        guard case .stale = try portfolio.commit(initial, now: { 123 }) else { throw DuskError.storage }
        time = 124
        repository = Self.retryWithoutLink(missing: missing)
        guard case .observed(let fresh) = try environment.prepare(retry) else { throw DuskError.storage }
        let attempt = retry.decide(fresh)
        guard case .recorded(let reply, let saved) = try portfolio.commit(attempt, now: { commit })
        else { throw DuskError.storage }
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && !saved.uses.contains { $0.grant == grant })
        try #require(saved.tasks.count == 1 && saved.selections.count == 3)
        try #require(item.sourceRevision == start.current.revision + writes + (before ? 2 : 1))
        if missing == 7 && commit == 125 {
            try #require(item.rechecked.isEmpty && item.confirmations == nil)
            let held = try selection
            try #require(held.revision == 2 && held.gap == .observation)
        }
        do {
            let after = try capture(126, previous: prior)
            #expect(after.pending.contains { $0.selection.id == peer.id })
            if missing != 7 { try loseSelection(at: 130) }
            try checkVisitAge(missing == nil && commit == 124 ? 3590 : 3600, after: after)
        } catch {
            Issue.record("Retry after \(writes) refusals, before \(before), reversed \(reverse), missing \(String(describing: missing)). \(error)")
        }
    }

    /// A viable link, peer and grant must coincide. A later read of the
    /// same support issue also rules out carrying its old batch.
    mutating func omitWindowCheck(late: Bool, changedAuthority: Bool, resampled: Bool) throws {
        try registerSupport()
        try admitUnlinked()
        if !late { try selectSupport() }
        let first = try task
        let next = Self.unlinkedCandidate
        let candidates = [Self.item, next] + (resampled ? [Self.pull(10)] : [])
        time = 121
        let grant = try delegate(candidates)
        repository = Self.retryWithoutLink(missing: nil)
        try select(next)
        if late { try selectSupport() }
        if changedAuthority { _ = try delegate([Self.pull(12)]) }
        try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused)
        time = 124
        repository = resampled ? Self.independentListing(missing: 10) : Self.retryWithoutLink(missing: 8)
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && item.confirmations?[first.selection]?.fetchStarted != nil)
        if resampled { try #require(item.observations.last?.prerequisites.first?.issueID == "issue-19") }
        #expect(try capture(126).reportViews.choice == .fallback(includeJSON: true))
        try replaceVisit(reply, skipping: first.selection)
        #expect(throws: DuskError.incompatible, "Late \(late), changed authority \(changedAuthority), reread \(resampled)") {
            _ = try capture(126)
        }
    }

    /// The reverse lookup at 128 recovered the review. The subsequent
    /// loss at 130 must keep its own hourly boundary after reopening.
    mutating func recoveredBlocker() throws -> Reply {
        try repeatHeldProof(at: [125, 126], recover: true)
        let current = try capture(3720)
        let first = try task
        let gap = try #require(current.selectionCheck(first).gap)
        #expect(!gap.checks(after: nil, gap: true).contains(.verifyCause))
        let due = try capture(3730, previous: current)
        #expect(try due.selectionCheck(first).gap?.checks(after: current.report.cutoff, gap: true) == [.verifyCause])
        let revision = current.revision - 1
        let stored = try portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT reply FROM receipts WHERE revision=?", arguments: [revision])
        }
        let reply = try Wire.decode(Reply.self, from: #require(stored))
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .committed && item.observedAt == 128)
        return reply
    }

    func alterMembership(_ reply: Reply, edit: String) throws {
        let item = try choiceEvidence(reply)
        var read = try #require(item.observations.first)
        let old = try #require(read.prerequisites.last)
        try #require(old.requirement == Self.visitBlocker.pending.requirement)
        read.prerequisites.removeLast()
        switch edit {
        case "omit": break
        case "borrow": read.prerequisites.append(try #require(item.observations.first?.prerequisites.first))
        case "repeat": read.prerequisites += [old, old]
        case "other":
            read.prerequisites.append(Check(requirement: "example/review#24", result: old.result,
                verified: old.verified, evidence: old.evidence, next: old.next, outcome: old.outcome,
                issueID: old.issueID, delivery: old.delivery, proofReadOrder: old.proofReadOrder))
        case "identity":
            var changed = old
            changed.issueID = "issue-24"
            read.prerequisites.append(changed)
        default: throw DuskError.invalidInput
        }
        try replaceVisit(reply, reads: [read])
        #expect(throws: DuskError.incompatible, "Acquired blocker \(edit)") { _ = try capture(3720) }
    }

    /// A changed base prevents one alias from installing its check.
    /// The other visit can verify the blocker on either side of that failure.
    mutating func conflictingAliases(pending: Bool, reversed: Bool = false, interrupted: Bool = false) throws {
        try prepareVisitBlocker()
        _ = try proveVisitBlocker(at: 115)
        let first = try task
        let blocker = Self.visitBlocker
        var reopened = blocker.pending
        reopened.delivery = blocker.verified.delivery
        let checks = first.prerequisites + [reopened]
        time = 116
        supplyPrerequisites(checks)
        try refresh()
        try #require(selection.revision == 4)
        let before = try capture(120)
        time = 129
        let aliases = reversed ? [Self.pairAlias, Self.item] : [Self.item, Self.pairAlias]
        let grant = try delegate(aliases)
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, projects, progress in
            var result = try normal.observe(project, candidate, projects, &progress)
            if candidate.pullRequest == nil {
                result.prerequisites = first.prerequisites + [blocker.verified]
                return result
            }
            if interrupted {
                progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                throw DuskError.observation
            }
            let base = PullSide(repository: 99, name: Self.name, branch: "main",
                                commit: String(repeating: "c", count: 64), tree: Self.tree)
            let previous = result.target
            let target = Target(repository: previous.repository, pullID: previous.pullID, number: previous.number,
                                base: base, head: previous.head, checkout: previous.checkout,
                                issueID: previous.issueID, state: previous.state)
            return ReviewObservation(target: target, created: result.created, issue: result.issue,
                                     prerequisites: pending ? checks : first.prerequisites + [blocker.verified])
        })
        time = 130
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        let held = try selection
        try #require(reply.kind == .refused && item.observations.count == (interrupted ? 1 : 2))
        try #require(item.confirmations?[first.selection]?.fetchStarted == nil)
        try #require(held.revision == 6 && held.gap == (interrupted ? .observation : .identity))
        try #require(held.observation.prerequisites.last?.verified == true)
        try #require(held.observation.prerequisites.last?.delivery == blocker.verified.delivery)
        let after = try capture(132, previous: before)
        #expect(try after.selectionCheck(first).gap?.elapsed == 2)
    }

    mutating func afterConflict(missing: Bool, request: Bool, substitute: Int? = nil) throws {
        let first = try task
        let prior = try capture(132)
        time = 135
        if missing { missSelections([7]) }
        else { supplyPrerequisites(first.prerequisites + [Self.visitBlocker.verified]) }
        let proof = Refresh(selection: first.selection, revision: 6, requirements: [Self.visitBlocker.proof])
        let reply = try submit(.refresh(request ? proof : Refresh(selection: first.selection)))
        let saved = try choiceEvidence(reply)
        if request {
            try #require(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            try #require(saved.selection == nil && saved.gap == nil && saved.observations.isEmpty)
        } else {
            try #require(saved.selection == first.selection && reply.kind == (missing ? .refused : .committed))
        }
        if missing || request {
            try checkVisitAge(3590, after: prior)
        } else {
            let recovered = try capture(3720, previous: prior)
            #expect(try recovered.selectionCheck(first).gap == nil)
            #expect(recovered.reportViews.choice == .fallback(includeJSON: true))
        }
        if let substitute {
            var altered = proof
            altered.revision = substitute
            try replaceRefresh(altered, at: #require(reply.revision))
            #expect(throws: DuskError.incompatible, "Alias amendment \(substitute), missing \(missing)") {
                _ = try capture(3720)
            }
        }
    }

    enum ProofState: CaseIterable {
        case absent, pending, requested
    }

    /// A failed lookup at 130 can reach the writer after another refresh.
    /// Only the earlier state determines whether the request reached discovery.
    mutating func delayedProof(_ state: ProofState, failure: DuskError = .identity,
                               immediate: Bool = false, invalid: Bool = false, proveLater: Bool = false) throws -> Reply {
        if state == .absent { try admit() }
        else { try prepareVisitBlocker() }
        let first = try task
        let prior = try capture(120)
        let revision = try selection.revision
        let proof = Refresh(selection: first.selection, revision: invalid ? 99 : revision,
                            requirements: [Self.visitBlocker.proof])
        let change = Change.refresh(invalid || state == .requested ? proof : Refresh(selection: first.selection))
        time = 130
        missSelections([7], reason: failure)
        let prepared = try prepare(change)
        let proposal = prepared.decide()
        if !immediate {
            time = 140
            supplyPrerequisites(first.prerequisites + (state == .absent ? [] : [Self.visitBlocker.pending]))
            try refresh()
            if proveLater { _ = try proveVisitBlocker(at: 145) }
        }
        time = 150
        let reply: Reply
        switch try portfolio.commit(proposal, now: { 150 }) {
        case .recorded(let saved, _): reply = saved
        case .stale:
            try #require(invalid && !immediate)
            time = 151
            reply = try submit(change, id: prepared.instruction.request)
        case .recovered: throw DuskError.conflict
        }
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && item.observations.isEmpty)
        let snapshot = try capture(3720, previous: prior)
        #expect(snapshot.reportViews.choice == .fallback(includeJSON: true))
        let row = try #require(snapshot.report.rows.first { $0.id.task == first.id })
        let history = row.obligations.first { $0.key.contains(first.target.pullID) }?.value
        if invalid {
            try #require(item.gap == nil && item.selection == nil && item.rechecked.isEmpty)
            #expect(history == nil)
        } else {
            try #require(item.gap == failure && item.sourceRevision == prepared.current.revision)
            if immediate {
                #expect(history?.gap?.elapsed == 3590)
            } else {
                try #require(item.selection == nil && reply.message == DuskError.stale.rawValue)
                if failure == .identity && !proveLater {
                    try #require(item.holds[first.selection.uuidString] == .identity)
                    let retained = try #require(history)
                    #expect(retained.gap == nil)
                    #expect(retained.events.first?.evidence.contains(failure.rawValue) == true)
                } else {
                    #expect(history == nil)
                }
            }
        }
        return reply
    }

    func changeInterruption(_ reply: Reply, recipients: [UUID], reason: DuskError?) throws {
        let saved = try choiceEvidence(reply)
        let revision = try #require(reply.revision)
        var holds = saved.holds
        for id in recipients {
            try #require(holds[id.uuidString] == .observation)
            holds[id.uuidString] = reason
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let original = String(decoding: try encoder.encode(saved.holds), as: UTF8.self)
        let changed = String(decoding: try encoder.encode(holds), as: UTF8.self)
        try portfolio.database.write { db in
            try db.replaceField("body", in: "evidence", where: "revision=\(revision)", from: original, to: changed)
        }
    }

    /// Rewrite the complete hold map so removing one recipient leaves valid evidence.
    func removeHold(_ reply: Reply, recipient: UUID, reason: DuskError) throws {
        let saved = try choiceEvidence(reply)
        let revision = try #require(reply.revision)
        var holds = saved.holds
        try #require(holds[recipient.uuidString] == reason)
        holds[recipient.uuidString] = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let original = String(decoding: try encoder.encode(saved.holds), as: UTF8.self)
        let changed = String(decoding: try encoder.encode(holds), as: UTF8.self)
        try portfolio.database.write { db in
            try db.replaceField("body", in: "evidence", where: "revision=\(revision)", from: original, to: changed)
        }
        try #require(choiceEvidence(reply).holds == holds)
    }
}

@Suite struct ReportingAdmissionWindow {
    @Test func unrelatedWritesCanFollowTheOriginalDiscovery() throws {
        let intervals = [(0, false, false), (1, false, false), (2, false, false), (6, false, false),
                         (19, false, false), (1, true, false), (2, false, true)]
        for missing: Int? in [nil, 7, 8] {
            for (count, before, reverse) in intervals {
                var local = try AdmissionFixture()
                try local.retryPastSelection(writes: count, before: before, reverse: reverse, missing: missing, commit: 125)
            }
            var current = try AdmissionFixture()
            try current.retryPastSelection(writes: 1, before: false, reverse: false, missing: missing, commit: 124)
        }
    }

    @Test func anEquivalentGrantCanStillExpireFirst() throws {
        var local = try AdmissionFixture()
        try local.mappedRetry(missing: 8, decision: 124, commit: 125, equivalent: true)
    }

    @Test func recoveryRetainsTheAcquiredBlockerAfterReopening() throws {
        let disk: Fixture
        do {
            var local = try AdmissionFixture()
            _ = try local.recoveredBlocker()
            disk = local.fixture
        }
        let reopened = try AdmissionFixture(disk)
        let first = try reopened.task
        let snapshot = try reopened.capture(3720)
        #expect(try snapshot.selectionCheck(first).gap?.elapsed == 3590)
        #expect(snapshot.reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func aConflictingAliasLeavesTheInstalledProofInPlace() throws {
        for (pending, missing) in [(false, false), (true, false), (false, true)] {
            for request in [false, true] {
                var local = try AdmissionFixture()
                try local.conflictingAliases(pending: pending)
                try local.afterConflict(missing: missing, request: request)
            }
        }
    }

    @Test func aLaterRegressionCanReopenThePinnedProof() throws {
        for reversed in [true, false] {
            var local = try AdmissionFixture()
            try local.conflictingAliases(pending: true, reversed: reversed, interrupted: !reversed)
            let first = try local.task
            local.time = 134
            local.supplyPrerequisites(first.prerequisites + [AdmissionFixture.visitBlocker.pending])
            try local.refresh()
            let check = try #require(local.selection.observation.prerequisites.last)
            #expect(!check.verified && check.delivery == AdmissionFixture.visitBlocker.verified.delivery)
            _ = try local.proveVisitBlocker(at: 135)
            #expect(try local.capture(136).selectionCheck(first).gap == nil)
        }
    }

    @Test func aLaterVerificationCannotInvalidateAnEarlierRequest() throws {
        for failure: DuskError in [.identity, .observation] {
            for later in [false, true] {
                var local = try AdmissionFixture()
                _ = try local.delayedProof(.requested, failure: failure, proveLater: later)
            }
            var ordinary = try AdmissionFixture()
            _ = try ordinary.delayedProof(.absent, failure: failure)
        }
        var pending = try AdmissionFixture()
        _ = try pending.delayedProof(.pending)
        var immediate = try AdmissionFixture()
        _ = try immediate.delayedProof(.absent, immediate: true)
    }

    @Test func invalidRequestsCanStopBeforeTheLookup() throws {
        for (pending, immediate) in [(false, true), (false, false), (true, false)] {
            var local = try AdmissionFixture()
            _ = try local.delayedProof(pending ? .pending : .absent, immediate: immediate, invalid: true)
        }
    }

    @Test func missingReasonsAndSeparateResumeFailuresRemainDistinct() throws {
        var shared = try AdmissionFixture()
        let (reply, _) = try shared.failedChoice(shared: true)
        let first = try shared.task
        let intact = try shared.capture(3720)
        let intactHistory = try intact.selectionCheck(first)
        #expect(intactHistory.gap?.elapsed == 3600)
        #expect(intactHistory.events.last?.evidence.contains(DuskError.observation.rawValue) == true)
        #expect(intact.reportViews.choice == .fallback(includeJSON: true))
        try shared.changeInterruption(reply, recipients: [first.selection], reason: nil)
        #expect(throws: DuskError.incompatible) { _ = try shared.capture(3720) }

        var local = try AdmissionFixture()
        let (a, b) = try local.admitPair()
        try local.submit(.pause)
        local.time = 125
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, candidate, _, _ in
            throw candidate.item == AdmissionFixture.item.item ? DuskError.unsafePath : DuskError.observation
        })
        let resumed = try local.submit(.resume(local.expected))
        let item = try local.choiceEvidence(resumed)
        try #require(item.holds[a.selection.uuidString] == .unsafePath && item.holds[b.selection.uuidString] == .observation)
        let snapshot = try local.capture(3725)
        #expect(try snapshot.selectionCheck(a).gap?.elapsed == 3600)
        #expect(try snapshot.selectionCheck(b).gap?.elapsed == 3600)
    }
}

@Suite struct ReportingAdmissionWindowControls {
    @Test func aSingleEarlierSourceMustExplainTheOmission() throws {
        for (late, changed, resampled) in [(true, false, false), (false, true, false), (false, false, true)] {
            var local = try AdmissionFixture()
            try local.omitWindowCheck(late: late, changedAuthority: changed, resampled: resampled)
        }
    }

    @Test func aSuccessfulRecoveryNeedsEachAcquiredKeyOnce() throws {
        for edit in ["omit", "borrow", "other", "repeat", "identity"] {
            var local = try AdmissionFixture()
            let reply = try local.recoveredBlocker()
            try local.alterMembership(reply, edit: edit)
        }
    }

    @Test func aSuccessfulPeerMustCarryItsOwnBlocker() throws {
        for resume in [false, true] {
            var local = try AdmissionFixture()
            try local.prepareVisitBlocker()
            let first = try local.task
            try local.loseSelection(at: 120)
            local.time = 125
            local.supplyPrerequisites(first.prerequisites + [AdmissionFixture.visitBlocker.pending])
            let reply: Reply
            if resume {
                try local.submit(.pause)
                reply = try local.submit(.resume(local.expected))
            } else {
                let choice = try Choice(expected: local.expected, project: "review", candidate: AdmissionFixture.item)
                reply = try local.submit(.select(choice))
            }
            let item = try local.choiceEvidence(reply)
            try #require(item.confirmations?[first.selection]?.fetchStarted != nil)
            #expect(try local.capture(126).selectionCheck(first).gap == nil)
            try local.alterMembership(reply, edit: "omit")
        }
    }

    @Test func aConflictingVisitCannotAuthorizeAnAmendment() throws {
        for (pending, missing) in [(false, false), (true, false), (false, true)] {
            for revision in [5, 6, 99] {
                var local = try AdmissionFixture()
                try local.conflictingAliases(pending: pending)
                try local.afterConflict(missing: missing, request: false, substitute: revision)
            }
        }
        var reversed = try AdmissionFixture()
        try reversed.conflictingAliases(pending: true, reversed: true)
        try reversed.afterConflict(missing: false, request: false, substitute: 6)
    }

    @Test func aReducedFailureNeedsAnEligibleSourceRevision() throws {
        for state in AdmissionFixture.ProofState.allCases {
            for revision: Int? in [1, nil, 99] {
                var local = try AdmissionFixture()
                let reply = try local.delayedProof(state)
                let changed = try Refresh(selection: local.task.selection, revision: revision,
                                          requirements: [AdmissionFixture.visitBlocker.proof])
                try local.replaceRefresh(changed, at: #require(reply.revision))
                #expect(throws: DuskError.incompatible, "Reduced \(state), input \(String(describing: revision))") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func aReducedLookupNeedsAPendingKeyAtDiscovery() throws {
        var local = try AdmissionFixture()
        let reply = try local.delayedProof(.pending)
        let other = try Refresh(selection: local.task.selection, revision: 2,
                                requirements: [AdmissionFixture.amendment(24).proof])
        try local.replaceRefresh(other, at: #require(reply.revision))
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }

        // A real regression after discovery cannot qualify the earlier request.
        for input in [3, 4] {
            var later = try AdmissionFixture()
            try later.prepareVisitBlocker()
            _ = try later.proveVisitBlocker(at: 115)
            let first = try later.task
            later.time = 130
            later.missSelections([7], reason: .identity)
            let proposal = try later.prepare(.refresh(.init(selection: first.selection))).decide()
            later.time = 140
            later.supplyPrerequisites(first.prerequisites + [AdmissionFixture.visitBlocker.pending])
            try later.refresh()
            try #require(later.selection.revision == 4)
            guard case .recorded(let refused, _) = try later.portfolio.commit(proposal, now: { 150 })
            else { throw DuskError.storage }
            try #require(later.choiceEvidence(refused).gap == .identity)
            #expect(try later.capture(3720).reportViews.choice == .fallback(includeJSON: true))
            let changed = Refresh(selection: first.selection, revision: input,
                                  requirements: [AdmissionFixture.visitBlocker.proof])
            try later.replaceRefresh(changed, at: #require(refused.revision))
            #expect(throws: DuskError.incompatible, "Later regression \(input)") { _ = try later.capture(3720) }
        }
    }

    @Test func aSharedFailureCannotInventAPathError() throws {
        for side in ["first", "peer", "both"] {
            var local = try AdmissionFixture()
            let (reply, peer) = try local.failedChoice(shared: true)
            let first = try local.task.selection
            let recipients = side == "both" ? [first, peer.id] : [side == "first" ? first : peer.id]
            try local.changeInterruption(reply, recipients: recipients, reason: .unsafePath)
            #expect(throws: DuskError.incompatible, "Changed reason for \(side)") { _ = try local.capture(3720) }
        }
    }
}

private extension AdmissionFixture {
    enum DeliveryRead: CaseIterable {
        case open, noHead, linked, priorHold, missingMerge, otherMerge
    }

    /// Two issues can name one delivery. The writer compares the observed
    /// heads in memory, then saves only the pending nomination and its ID.
    mutating func checkSharedDelivery(_ response: DeliveryRead, shared: Bool, reversed: Bool = false) throws {
        let original = Self.amendment(22)
        let blocker = shared ? Self.amendment(23) : Self.visitBlocker
        let direct = Candidate(item: Self.item.item, requirements: [original.proof])
        let alias = Candidate(item: Self.pairAlias.item, pullRequest: Self.pairAlias.pullRequest,
                              requirements: [original.proof])
        supplyPrerequisites([original.verified])
        try register()
        try select(direct)
        try #require(submit(.admit(allowAdmission())).kind == .committed)
        let first = try task
        let issue = try #require(selection.observation.issue)
        time = 110
        supplyPrerequisites(first.prerequisites + [blocker.pending])
        try refresh()
        time = 115
        supplyPrerequisites(first.prerequisites + [blocker.verified])
        let proof = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try #require(submit(.refresh(proof)).kind == .committed)
        try #require(selection.revision == 3)
        if response == .priorHold { try loseSelection(at: 120) }
        let before = try capture(120)
        let views = before.reportViews
        time = 129
        let grant = try delegate(reversed ? [alias, direct] : [direct, alias])
        let normal = Self.stub()
        let pin = try #require(blocker.verified.delivery)
        let pending = Check(requirement: blocker.pending.requirement, result: blocker.verified.result,
                            verified: false, evidence: "Recheck required.", next: "Verify delivery.",
                            outcome: .mergedDelivery, issueID: "issue-23",
                            delivery: .init(item: pin.item, id: pin.id, head: nil), proofReadOrder: 42)
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == direct.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.record(issue)
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.delivery = pending.delivery
                detail.pullReadOrder = DispatchTime.now().uptimeNanoseconds
                if response != .noHead { detail.observedHead = Self.head }
                switch response {
                case .open, .priorHold: detail.mergeFailure = .notMerged
                case .linked: detail.merge = Self.tree
                case .otherMerge: detail.merge = String(repeating: "d", count: 64)
                case .noHead, .missingMerge: break
                }
                partial.dependencies[pending.requirement] = detail
                progress = partial
                read.prerequisites = first.prerequisites + [pending]
                return read
            }
            let base = PullSide(repository: 99, name: Self.name, branch: "main",
                                commit: String(repeating: "c", count: 64), tree: Self.tree)
            let target = Target(repository: 99, pullID: "pull-7", number: 7, base: base, head: first.target.head,
                                checkout: project.checkout, issueID: issue.id, state: .open)
            return ReviewObservation(target: target, created: read.created, issue: issue,
                                     prerequisites: first.prerequisites + [blocker.verified])
        })
        time = 130
        let reply = try submit(delegated(grant))
        let current = try selection
        let kept = shared && [.open, .priorHold, .missingMerge].contains(response)
        try #require(reply.kind == .refused && current.gap == .identity)
        try #require(current.observation.prerequisites.last?.verified == kept)
        try #require(current.revision == (response == .priorHold ? 5 : 4) + (kept ? 0 : 1))
        let after = try capture(130, previous: before)
        try checkVisitAge(response == .priorHold ? 3600 : 3590, after: after)
        #expect(before.reportViews.json == views.json && before.reportViews.fallback == views.fallback)
    }

    static func reopenDelivery(_ response: DeliveryRead, shared: Bool, reversed: Bool = false) throws {
        let disk: Fixture
        do {
            var local = try AdmissionFixture()
            try local.checkSharedDelivery(response, shared: shared, reversed: reversed)
            disk = local.fixture
        } catch DuskError.incompatible {
            Issue.record("Delivery \(response), shared \(shared), reversed \(reversed). Incompatible history.")
            return
        }
        let reopened = try AdmissionFixture(disk)
        let gap = try reopened.capture(3720).selectionCheck(reopened.task).gap
        #expect(gap?.elapsed == (response == .priorHold ? 3600 : 3590))
    }

    enum ListingSource: CaseIterable { case direct, resume, peer }
    enum ListingResult: CaseIterable { case pending, proved, skipped, again, empty, foreign, detail }

    /// An interrupted lookup can list a blocker for a different selection.
    /// Only the linked issue owns that listing. A detail alone adds no key.
    mutating func partialRecovery(_ source: ListingSource, _ result: ListingResult, loseAgain: Bool) throws -> Reply {
        try admit()
        let first = try task
        let issue = try #require(selection.observation.issue)
        if source == .peer {
            time = 106
            try select(Self.pull(8))
        }
        let subject = try #require(records.selections.last)
        let blocker = Self.visitBlocker
        time = loseAgain ? 120 : 110
        repository = RepositoryClient(register: repository.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: result == .foreign ? 101 : 99,
                                              pullID: subject.target.pullID, number: subject.target.number)
            partial.record(issue)
            if result == .detail {
                partial.dependencies[blocker.pending.requirement] = .init(issueID: "issue-23", closed: true)
            } else if result != .empty {
                partial.blockers[blocker.pending.requirement] = "issue-23"
            }
            progress = partial
            throw DuskError.observation
        })
        let interrupted = try submit(source == .resume ? .resume(expected) : .refresh(.init(selection: subject.id)))
        try #require(interrupted.kind == (source == .resume ? .committed : .refused))
        let member = result != .foreign && result != .empty && result != .detail
        let retained = try selection.observation.prerequisites.contains { $0.requirement == blocker.pending.requirement }
        try #require(retained == member)
        if result == .foreign {
            #expect(throws: DuskError.incompatible) { _ = try capture(Int(time)) }
            return interrupted
        }
        let before = try capture(Int(time))
        time = loseAgain ? 125 : 120
        let reply: Reply
        if result == .proved {
            reply = try proveVisitBlocker(at: time)
        } else {
            supplyPrerequisites(first.prerequisites + (member && result != .skipped ? [blocker.pending] : []))
            reply = try submit(result == .again ? .resume(expected) : .refresh(.init(selection: first.selection)))
        }
        try #require(reply.kind == (result == .skipped ? .refused : .committed))
        let after = try capture(Int(time), previous: before)
        #expect(after.reportViews.choice == .fallback(includeJSON: true))
        if loseAgain {
            try loseSelection(at: 130)
            let seconds = result == .skipped ? (source == .peer ? 3595 : 3600) : 3590
            let snapshot = try capture(3720, previous: after)
            let gap = try #require(snapshot.selectionCheck(first).gap)
            #expect(gap.elapsed == Double(seconds))
            #expect(gap.checks(after: nil, gap: true).contains(.verifyCause) == (seconds == 3600))
            let json = String(decoding: try #require(snapshot.reportViews.json), as: UTF8.self)
            let text = String(decoding: try #require(snapshot.reportViews.fallback), as: UTF8.self)
            #expect(json.contains("\"gapAgeSeconds\":\(seconds)"))
            #expect(text.contains(seconds == 3600 ? "Gap age 60 min" : "Gap age \(seconds).0 s"))
        }
        return reply
    }

    static func reopenRecovery(_ source: ListingSource, _ result: ListingResult) throws -> (AdmissionFixture, Reply) {
        let disk: Fixture
        let reply: Reply
        do {
            var local = try AdmissionFixture()
            reply = try local.partialRecovery(source, result, loseAgain: true)
            disk = local.fixture
        }
        let reopened = try AdmissionFixture(disk)
        let seconds = result == .skipped ? (source == .peer ? 3595 : 3600) : 3590
        let gap = try reopened.capture(3720).selectionCheck(reopened.task).gap
        #expect(gap?.elapsed == Double(seconds))
        return (reopened, reply)
    }

    func omitListedBlocker(_ reply: Reply, label: String) throws {
        var reads = try choiceEvidence(reply).observations
        let position = try #require(reads.firstIndex { $0.target.number == 7 })
        try #require(reads[position].prerequisites.last?.requirement == Self.visitBlocker.pending.requirement)
        reads[position].prerequisites.removeLast()
        try replaceVisit(reply, reads: reads)
        #expect(throws: DuskError.incompatible, "Missing listed key \(label)") { _ = try capture(3720) }
    }

    enum RequestPath { case refresh, admission, assignment }

    /// The intervening reads leave the selection unchanged. The writer may
    /// still record the earlier failure after those reads have committed.
    mutating func delayedTransition(
        _ state: ProofState, reason: DuskError, clock: Int64, keyed: Bool = true,
        path: RequestPath = .refresh, repeats: Int = 1
    ) throws -> (revision: Int, first: UUID, second: UUID) {
        let (first, second) = try admitPair()
        let request = Change.refresh(Refresh(selection: first.selection))
        let issue = try #require(selection.observation.issue)
        if state != .absent {
            supplyPrerequisites(first.prerequisites + [Self.visitBlocker.pending])
            time = 110
            try refresh()
            for _ in 0..<repeats {
                time = 112
                try refresh()
            }
            try #require(selection.revision == 2)
        }
        let before = try capture(122)
        let original = try selection
        time = 130
        repository = RepositoryClient(register: repository.register, observe: { _, _, _, progress in
            if keyed {
                var entry = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                entry.record(issue)
                progress = entry
            }
            throw reason
        })
        let change: Change
        switch path {
        case .refresh:
            change = state == .requested
                ? .refresh(Refresh(selection: first.selection, revision: 2, requirements: [Self.visitBlocker.proof]))
                : request
        case .admission:
            change = try .admit(Admission(expected: expected, selection: first.selection, revision: original.revision,
                                          grant: first.admissionGrant))
        case .assignment: change = try assignment()
        }
        let prepared = try prepare(change)
        let proposal = prepared.decide()
        time = clock
        supplyPrerequisites(original.observation.prerequisites)
        for _ in 0..<repeats { try refresh() }
        try #require(selection.revision == original.revision)
        guard case .recorded(let reply, _) = try portfolio.commit(proposal, now: { 150 })
        else { throw DuskError.storage }
        let saved = try choiceEvidence(reply)
        try #require(saved.sourceRevision == prepared.current.revision && saved.selection == nil)
        try #require(reply.kind == .refused && saved.gap == reason && saved.observations.isEmpty)
        try #require((saved.interruptedIssues?[first.selection] != nil) == keyed)
        let after = try capture(3720, previous: before)
        #expect(after.reportViews.choice == .fallback(includeJSON: true))
        #expect(after.report.rows.count == 2)
        if keyed {
            try #require(saved.holds[first.selection.uuidString] == reason)
            try #require(selection.revision == original.revision + 1)
            let check = try after.selectionCheck(first)
            #expect(check.gap == nil)
            #expect(check.events.last?.evidence.contains(reason.rawValue) == true)
        }
        return (try #require(reply.revision), path == .assignment ? first.id : first.selection,
                path == .assignment ? second.id : second.selection)
    }

    /// Related issue samples can survive a retry without changing the
    /// error returned by the lookup that actually failed.
    mutating func sharedInterruption(writes: Int, shared: Bool) throws -> (Reply, UUID, UUID) {
        try admit()
        let first = try task
        let linked = try #require(selection.observation.issue)
        let candidate = Candidate(item: "https://github.com/example/review/pull/10", requirements: [])
        time = 108
        try select(candidate)
        let peer = try #require(records.selections.last)
        let other = try #require(peer.observation.issue)
        try loseSelection(at: 120)
        let earlier = try capture(120)
        time = 124
        let grant = try delegate([Self.item, candidate])
        for _ in 0..<writes { try #require(submit(.revoke(.init(grant: UUID()))).kind == .refused) }
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, input, all, progress in
            if input.item == candidate.item {
                var entry = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                entry.record(shared ? linked : other)
                progress = entry
                throw DuskError.observation
            }
            return try normal.observe(project, input, all, &progress)
        })
        time = 125
        let reply = try submit(delegated(grant))
        let item = try choiceEvidence(reply)
        try #require(reply.kind == .refused && item.gap == .observation)
        try #require(item.interruptedIssues?.count == (shared ? 2 : 1))
        try #require(item.holds[peer.id.uuidString] == .observation)
        try #require((item.holds[first.selection.uuidString] == .observation) == shared)
        try loseSelection(at: 130)
        try checkVisitAge(shared ? 3600 : 3590, after: earlier)
        return (reply, first.selection, peer.id)
    }

    /// A confirmed resume can encounter a conflicting listing on its
    /// own read or on a different pull with the same linked issue.
    mutating func resumeListing(verified: Bool, cause: String) throws -> Reply {
        try prepareVisitBlocker()
        if verified { _ = try proveVisitBlocker(at: 112) }
        let first = try task
        let issue = try #require(selection.observation.issue)
        if cause == "later" {
            time = 114
            try select(Candidate(item: Self.pull(8).item, requirements: [Self.visitBlocker.proof]))
        }
        let before = try capture(115)
        let normal = Self.stub()
        let blocker = Self.visitBlocker
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            let number = read.target.number
            var partial = ObservationProgress(repository: 99, pullID: read.target.pullID, number: number)
            partial.record(issue)
            partial.blockers[blocker.pending.requirement] = number == 8 || cause == "conflict" ? "other-23" : "issue-23"
            progress = partial
            if number == 8 { throw DuskError.observation }
            read.prerequisites = first.prerequisites + [verified ? blocker.verified : blocker.pending]
            return read
        })
        time = 120
        let reply = try submit(.resume(expected))
        let saved = try choiceEvidence(reply)
        try #require(reply.kind == .committed && saved.confirmations?[first.selection]?.fetchStarted != nil)
        try #require(saved.holds[first.selection.uuidString] == (cause == "clean" ? nil : DuskError.identity))
        let after = try capture(3720, previous: before)
        #expect(after.reportViews.choice == .fallback(includeJSON: true))
        if cause != "clean" { #expect(try after.selectionCheck(first).gap?.elapsed == 3600) }
        return reply
    }
}

@Suite struct ReportingAdmissionTransitions {
    @Test func aSharedDeliveryCanLeaveTheEarlierProofIntact() throws {
        for shared in [true, false] {
            for response in AdmissionFixture.DeliveryRead.allCases {
                try AdmissionFixture.reopenDelivery(response, shared: shared)
            }
        }
    }

    @Test func aBaseConflictCanPrecedeTheDeliveryRead() throws {
        for response in [AdmissionFixture.DeliveryRead.open, .linked, .priorHold] {
            try AdmissionFixture.reopenDelivery(response, shared: true, reversed: true)
        }
    }

    @Test func anIncompleteListingAndADetailHaveDifferentEffects() throws {
        for source in AdmissionFixture.ListingSource.allCases {
            for result in AdmissionFixture.ListingResult.allCases {
                var local = try AdmissionFixture()
                _ = try local.partialRecovery(source, result, loseAgain: false)
            }
        }
    }

    @Test func onlyTheSuccessfulRecoveryMovesTheHourlyCheck() throws {
        for source in AdmissionFixture.ListingSource.allCases {
            for result in [AdmissionFixture.ListingResult.pending, .again, .skipped] {
                _ = try AdmissionFixture.reopenRecovery(source, result)
            }
        }
    }

    @Test func theListingFillsOnlyTheRemainingSlots() throws {
        for total in [31, 32, 33] {
            var local = try AdmissionFixture()
            try local.admit()
            let first = try local.task
            let issue = try #require(local.selection.observation.issue)
            let numbers = Array(100..<(100 + total - first.prerequisites.count))
            local.time = 120
            local.repository = RepositoryClient(register: local.repository.register, observe: { _, _, _, progress in
                var entry = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                entry.record(issue)
                for n in numbers.reversed() { entry.blockers["example/review#\(n)"] = "issue-\(n)" }
                progress = entry
                throw DuskError.observation
            })
            let request = Change.refresh(Refresh(selection: first.selection))
            try #require(local.submit(request).kind == .refused)
            let held = try local.selection
            let keys = first.prerequisites.map(\.requirement) + numbers.map { "example/review#\($0)" }
            try #require(held.observation.prerequisites.map(\.requirement) == Array(keys.prefix(Requirement.limit)))
            let overflow = total > Requirement.limit
            try #require(held.gap == (overflow ? DuskError.prerequisiteLimit : .observation))
            let before = try local.capture(120)
            local.time = 125
            local.supplyPrerequisites(held.observation.prerequisites)
            let reply = try local.submit(request)
            try #require(reply.kind == (overflow ? .refused : .committed))
            let after = try local.capture(3720, previous: before)
            #expect(try after.selectionCheck(first).gap?.elapsed == (overflow ? 3600.0 : nil))
            #expect(after.reportViews.choice == .fallback(includeJSON: true))
        }
    }

    @Test func theSavedKeySurvivesDelayedFailureAndClockChanges() throws {
        for (reason, clock) in [(DuskError.identity, Int64(140)), (.observation, 140), (.identity, 130)] {
            for state in AdmissionFixture.ProofState.allCases {
                var local = try AdmissionFixture()
                _ = try local.delayedTransition(state, reason: reason, clock: clock)
            }
            var absent = try AdmissionFixture()
            _ = try absent.delayedTransition(.absent, reason: reason, clock: clock, keyed: false)
        }
        var earlier = try AdmissionFixture()
        _ = try earlier.delayedTransition(.requested, reason: .identity, clock: 119, repeats: 4)
        _ = try earlier.proveVisitBlocker(at: 151)
        #expect(try earlier.capture(3720).selectionCheck(earlier.task).gap == nil)
    }

    @Test func aStaleListingCanRetainAnEarlierRestriction() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        try local.loseSelection(at: 115, reason: .unsafePath)
        let prior = try local.capture(115)
        let issue = try #require(local.selection.observation.issue)
        local.time = 120
        local.repository = RepositoryClient(register: local.repository.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(issue)
            partial.blockers["example/review#23"] = "issue-23"
            progress = partial
            throw DuskError.observation
        })
        let proposal = try local.prepare(.refresh(.init(selection: first.selection))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let reply, _) = try local.portfolio.commit(proposal, now: { 124 })
        else { throw DuskError.storage }
        let item = try local.choiceEvidence(reply)
        try #require(item.gap == .observation && item.holds[first.selection.uuidString] == .unsafePath)
        try #require(local.selection.observation.prerequisites.last?.issueID == "issue-23")
        let held = try local.capture(125, previous: prior)
        #expect(try held.selectionCheck(first).gap?.elapsed == 10)
        local.time = 130
        local.supplyPrerequisites(first.prerequisites + [AdmissionFixture.visitBlocker.pending])
        try local.refresh()
        #expect(try local.capture(131, previous: held).selectionCheck(first).gap == nil)
    }

    @Test func unrelatedRefusalsLeaveTheSharedLookupIntact() throws {
        for shared in [true, false] {
            for writes in [0, 1, 2, 9] {
                var local = try AdmissionFixture()
                _ = try local.sharedInterruption(writes: writes, shared: shared)
            }
        }
    }

    @Test func aLaterHoldCanFollowAConfirmedResume() throws {
        for verified in [false, true] {
            for cause in ["clean", "conflict", "later"] {
                var local = try AdmissionFixture()
                _ = try local.resumeListing(verified: verified, cause: cause)
            }
        }
    }
}

@Suite struct ReportingAdmissionTransitionsControls {
    @Test func aSuccessfulVisitCannotDropAnInterruptedListing() throws {
        for source in AdmissionFixture.ListingSource.allCases {
            for result in [AdmissionFixture.ListingResult.pending, .again, .proved] {
                var local = try AdmissionFixture()
                let reply = try local.partialRecovery(source, result, loseAgain: false)
                try local.omitListedBlocker(reply, label: "\(source) \(result)")
            }
        }
    }

    @Test func aLaterLossCannotConcealAnUnsupportedRecovery() throws {
        for source in AdmissionFixture.ListingSource.allCases {
            for result in [AdmissionFixture.ListingResult.pending, .again] {
                let (local, reply) = try AdmissionFixture.reopenRecovery(source, result)
                try local.omitListedBlocker(reply, label: "Later loss \(source) \(result)")
            }
        }
    }

    @Test func aSharedHoldDoesNotExcuseMissingResumeProof() throws {
        for verified in [false, true] {
            for cause in ["clean", "conflict", "later"] {
                for edit in ["omit", "repeat", "identity"] {
                    var local = try AdmissionFixture()
                    let reply = try local.resumeListing(verified: verified, cause: cause)
                    try local.alterMembership(reply, edit: edit)
                }
            }
        }
    }

    @Test func aDelayedRefreshCannotChangeItsRecipient() throws {
        for state in [AdmissionFixture.ProofState.absent, .pending] {
            for (reason, clock) in [(DuskError.identity, Int64(140)), (.observation, 140), (.identity, 130)] {
                var local = try AdmissionFixture()
                let saved = try local.delayedTransition(state, reason: reason, clock: clock)
                try local.replaceRefresh(.init(selection: saved.second), at: saved.revision)
                #expect(throws: DuskError.incompatible, "Swapped \(state) \(reason) \(clock)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func aDirectInterruptionMustAddressTheRecordedReview() throws {
        for path in [AdmissionFixture.RequestPath.admission, .assignment] {
            var local = try AdmissionFixture()
            let saved = try local.delayedTransition(.absent, reason: .identity, clock: 140, path: path)
            try local.portfolio.database.write { db in
                try db.replaceField("normalized", in: "receipts", where: "revision=\(saved.revision)",
                                    from: saved.first.uuidString, to: saved.second.uuidString)
            }
            #expect(throws: DuskError.incompatible, "Swapped \(path)") { _ = try local.capture(3720) }
        }
    }

    @Test func anAmendmentCannotBorrowItsResultingHold() throws {
        for (reason, clock) in [(DuskError.identity, Int64(140)), (.observation, 140), (.identity, 130)] {
            for revision in [3, 4] {
                var local = try AdmissionFixture()
                let saved = try local.delayedTransition(.requested, reason: reason, clock: clock)
                let changed = Refresh(selection: saved.first, revision: revision,
                                      requirements: [AdmissionFixture.visitBlocker.proof])
                try local.replaceRefresh(changed, at: saved.revision)
                #expect(throws: DuskError.incompatible, "Result \(revision) \(reason) \(clock)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }

    @Test func unchangedReadsCannotPayForALaterVerification() throws {
        var local = try AdmissionFixture()
        let saved = try local.delayedTransition(.requested, reason: .identity, clock: 119, repeats: 4)
        _ = try local.proveVisitBlocker(at: 151)
        try local.loseSelection(at: 155)
        #expect(try local.capture(3720).selectionCheck(local.task).gap?.elapsed == 3565)
        let changed = Refresh(selection: saved.first, revision: 3, requirements: [AdmissionFixture.visitBlocker.proof])
        try local.replaceRefresh(changed, at: saved.revision)
        #expect(throws: DuskError.incompatible, "Repeated reads") { _ = try local.capture(3720) }
    }

    @Test func anEarlierOpportunityCannotSubstituteAPathError() throws {
        for writes in [0, 1, 2, 9] {
            for side in ["first", "peer", "both"] {
                var local = try AdmissionFixture()
                let (reply, first, peer) = try local.sharedInterruption(writes: writes, shared: true)
                let recipients = side == "both" ? [first, peer] : [side == "first" ? first : peer]
                try local.changeInterruption(reply, recipients: recipients, reason: .unsafePath)
                #expect(throws: DuskError.incompatible, "Substituted \(side) after \(writes)") {
                    _ = try local.capture(3720)
                }
            }
        }
    }
}

private extension AdmissionFixture {
    /// Check both deliverable views and keep the cutoff independent of the writer clock.
    func checkReceiptViews(at cutoff: Int = 3720, lossAt: Int? = nil) throws {
        let snapshot = try capture(cutoff)
        let json = try #require(snapshot.reportViews.json)
        let fallback = try #require(snapshot.reportViews.fallback)
        try snapshot.coverageJSON.validate(json)
        try snapshot.fallbackText.validate(fallback)
        if let lossAt {
            let elapsed = cutoff - lossAt
            #expect(try snapshot.selectionCheck(task).gap?.elapsed == Double(elapsed))
            #expect(String(decoding: json, as: UTF8.self).contains("\"gapAgeSeconds\":\(elapsed)"))
            let age = elapsed == 3600 ? "60 min" : "\(elapsed).0 s"
            #expect(String(decoding: fallback, as: UTF8.self).contains("Gap age \(age)"))
        }
    }

    mutating func recordPendingReasonAndLoss(changed: Bool, initialLoss: Bool) throws -> Reply? {
        try admit()
        let first = try task
        let blocker = Self.visitBlocker
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        let closed = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                           reason: "Closure alone does not verify delivery.")
        time = 110
        supplyPrerequisites(first.prerequisites + [open])
        try refresh()
        try #require(selection.revision == 2)
        time = 112
        supplyPrerequisites(first.prerequisites + [changed ? closed : open])
        try refresh()
        let revision = try selection.revision
        try #require(revision == (changed ? 3 : 2))
        let request = Refresh(selection: first.selection, revision: revision, requirements: [blocker.proof])
        if initialLoss {
            time = 120
            let observe = RepositoryClient(register: repository.register, observe: { _, _, _, _ in
                throw DuskError.observation
            })
            repository = observe
            let result = try submit(.refresh(request))
            try #require(result.kind == .refused && result.message == DuskError.observation.rawValue)
            let held = try selection
            try loseSelection(at: 125)
            #expect(try selection == held)
            return result
        }
        try loseSelection(at: 125)
        return nil
    }

    mutating func recordInterruptedSharedListing(conflict: Bool, expired: Bool) throws -> (Reply, UUID) {
        try admit()
        let first = try task
        let blocker = Self.visitBlocker.pending
        if conflict {
            supplyPrerequisites(first.prerequisites + [blocker])
            try refresh()
        }
        let linked = try #require(selection.observation.issue)
        let peer = Self.pull(10)
        time = 108
        try select(peer)
        try loseSelection(at: 120)
        time = 124
        let grant = try delegate([Self.item, peer], until: expired ? 126 : 500)
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            if candidate.item == peer.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                partial.record(linked)
                partial.blockers[blocker.requirement] = conflict ? "other-23" : "issue-23"
                progress = partial
                throw DuskError.observation
            }
            return try normal.observe(project, candidate, all, &progress)
        })
        time = 125
        let prepared = try prepare(delegated(grant))
        guard case .recorded(let reply, _) = try portfolio.commit(prepared.decide(), now: { expired ? 126 : 125 })
        else { throw DuskError.stale }
        let saved = try choiceEvidence(reply)
        try #require(reply.kind == .refused && saved.sourceRevision == prepared.current.revision)
        try #require(reply.revision == prepared.current.revision + 1)
        try #require(saved.interruptedIssues?[first.selection]?.blockers[blocker.requirement] != nil)
        let expectedHold: DuskError? = conflict ? (expired ? nil : .identity) : .observation
        try #require(saved.holds[first.selection.uuidString] == expectedHold)
        try loseSelection(at: 130)
        return (reply, first.selection)
    }
}

@Suite struct ReportingReceiptReconciliation {
    @Test(arguments: [false, true])
    func aRetainedPendingCheckDoesNotAdvanceOnAnIdenticalRead(expired: Bool) throws {
        var local = try AdmissionFixture()
        local.supplyPrerequisites([])
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.amendment(22)
        try #require(local.selection.revision == 1)
        let grant = try local.delegate([AdmissionFixture.item], until: expired ? 111 : 500)
        local.time = 110
        local.supplyPrerequisites([blocker.pending])
        let proposal = try local.prepare(local.delegated(grant)).decide()
        if !expired { _ = try local.delegate([AdmissionFixture.pull(9)]) }
        guard case .recorded(let reply, _) = try local.portfolio.commit(proposal, now: { 111 })
        else { throw DuskError.stale }
        let expected = expired ? DuskError.authority : .stale
        try #require(reply.kind == .refused && reply.message == expected.rawValue)
        let pending = try local.selection
        try #require(pending.revision == 2 && pending.observation.prerequisites == [blocker.pending])
        try local.checkReceiptViews(at: 111)

        local.time = 112
        try local.refresh()
        try #require(local.selection.revision == 2)
        try local.checkReceiptViews(at: 112)

        local.time = 115
        local.supplyPrerequisites([blocker.verified])
        let proof = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try #require(local.submit(.refresh(proof)).kind == .committed)
        try #require(local.selection.revision == 3)
        #expect(throws: Never.self, "Proof after the identical read") { try local.checkReceiptViews(at: 115) }
    }

    @Test(arguments: [30, 31], [false, true])
    func theDirectVisitCanFillTheLastSlotBeforeTheRelatedListing(count: Int, peerFirst: Bool) throws {
        var local = try AdmissionFixture()
        if peerFirst {
            try local.register()
            try local.select(AdmissionFixture.pull(8))
            try local.select()
            let selected = try #require(local.records.selections.last)
            let scope = AdmissionScope(selection: selected.id, revision: selected.revision,
                                       head: selected.target.head.commit, agreement: AdmissionFixture.agreement)
            let grant = UUID()
            let permit = try Permission(expected: local.expected, scope: scope, validUntil: 500, useLimit: 1)
            try #require(local.submit(.authorizeAdmission(permit), newID: grant).kind == .committed)
            let request = try Admission(expected: local.expected, selection: selected.id,
                                        revision: selected.revision, grant: grant)
            try #require(local.submit(.admit(request)).kind == .committed)
        } else {
            try local.admit()
        }
        let first = try local.task
        let linked = try #require(local.records.selection(first.selection).observation.issue)
        let initial = first.prerequisites + (101..<(101 + count - first.prerequisites.count)).map {
            Check.pendingDelivery("example/review#\($0)", issueID: "issue-\($0)", reason: "Blocking issue is open.")
        }
        local.time = 110
        local.supplyPrerequisites(initial)
        try #require(local.submit(.refresh(.init(selection: first.selection))).kind == .committed)
        if !peerFirst {
            local.time = 114
            try local.select(AdmissionFixture.pull(8))
        }
        let blocker = AdmissionFixture.visitBlocker
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            let number = read.target.number
            var listing = ObservationProgress(repository: 99, pullID: read.target.pullID, number: number)
            listing.record(linked)
            listing.blockers[number == 7 ? blocker.pending.requirement : "example/review#24"] =
                number == 7 ? "issue-23" : "issue-24"
            progress = listing
            if number == 8 { throw DuskError.observation }
            let base = PullSide(repository: 99, name: AdmissionFixture.name, branch: "main",
                                commit: String(repeating: "c", count: 64), tree: AdmissionFixture.tree)
            let target = Target(repository: 99, pullID: "pull-7", number: 7, base: base, head: first.target.head,
                                checkout: project.checkout, issueID: linked.id, state: .open)
            return ReviewObservation(target: target, created: read.created, issue: linked,
                                     prerequisites: initial + [blocker.pending])
        })
        local.time = 120
        try #require(local.submit(.resume(local.expected)).kind == .committed)
        let held = try local.records.selection(first.selection)
        let keys = held.observation.prerequisites.map(\.requirement)
        try #require(keys.contains(blocker.pending.requirement))
        try #require(keys.contains("example/review#24") == (count == 30))
        try #require((held.gap == .prerequisiteLimit) == (count == 31))
        local.time = 125
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var entry = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            entry.record(linked)
            progress = entry
            throw DuskError.observation
        })
        let proof = Refresh(selection: first.selection, revision: held.revision, requirements: [blocker.proof])
        let reply = try local.submit(.refresh(proof))
        let saved = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && saved.interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews()
    }

    @Test(arguments: [true, false], [true, false])
    func pendingChangesAndRepeatedFailuresKeepTheirOwnLossTimes(changed: Bool, initialLoss: Bool) throws {
        var local = try AdmissionFixture()
        _ = try local.recordPendingReasonAndLoss(changed: changed, initialLoss: initialLoss)
        try local.checkReceiptViews(lossAt: initialLoss ? 120 : 125)
    }

    @Test func expiryCanReduceARequestAtTheSamePortfolioRevision() throws {
        var local = try AdmissionFixture()
        _ = try local.recordInterruptedSharedListing(conflict: false, expired: true)
        try local.checkReceiptViews()
    }
}

@Suite struct ReportingReceiptReconciliationControls {
    @Test func verifiedDisputedDeliveryCannotSupplyPendingEligibility() throws {
        for (response, revision) in [(AdmissionFixture.DeliveryRead.open, 4), (.linked, 5)] {
            var local = try AdmissionFixture()
            try local.checkSharedDelivery(response, shared: true)
            let current = try local.selection
            try #require(current.revision == revision)
            local.time = 135
            local.repository = RepositoryClient(register: local.repository.register, observe: { _, _, _, _ in
                throw DuskError.observation
            })
            let blocker = AdmissionFixture.amendment(23)
            let proof = Refresh(selection: current.id, revision: revision, requirements: [blocker.proof])
            let reply = try local.submit(.refresh(revision == 5 ? proof : .init(selection: current.id)))
            try #require(reply.kind == .refused && reply.message == DuskError.observation.rawValue)
            try local.checkReceiptViews()
            if revision == 4 {
                try local.replaceRefresh(proof, at: #require(reply.revision))
                #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
            }
        }
    }

    @Test func aKeyedLookupMustUseItsOwnHistorySettingsAndAuthority() throws {
        for path in [AdmissionFixture.RequestPath.admission, .assignment] {
            for field in ["history", "settings", "authority"] {
                var local = try AdmissionFixture()
                let expected = try local.expected
                let saved = try local.delayedTransition(.absent, reason: .observation, clock: 140, path: path)
                try local.checkReceiptViews()
                let data = try local.portfolio.database.read { db in
                    try Data.fetchOne(db, sql: "SELECT normalized FROM receipts WHERE revision=?", arguments: [saved.revision])
                }
                let change = try Wire.decode(Change.self, from: #require(data))
                let source = try #require(change.expected)
                #expect(source.history == expected.history)
                let alternate = Preconditions(history: field == "history" ? UUID() : source.history,
                                               settings: source.settings + (field == "settings" ? 1 : 0),
                                               authority: source.authority + (field == "authority" ? 1 : 0))
                let edited: Change
                switch change {
                case .admit(let request):
                    edited = .admit(.init(expected: alternate, selection: request.selection,
                                          revision: request.revision, grant: request.grant))
                case .authorizeAssignment(let request):
                    edited = .authorizeAssignment(.init(expected: alternate, scope: request.scope,
                                                        validUntil: request.validUntil, useLimit: request.useLimit))
                default: throw DuskError.invalidInput
                }
                try local.portfolio.database.write { db in
                    try db.changeOneRow("UPDATE receipts SET normalized=? WHERE revision=?",
                                        arguments: [try Wire.encode(edited), saved.revision])
                }
                #expect(throws: DuskError.incompatible, "\(path) \(field)") { _ = try local.capture(3720) }
            }
        }
    }

    @Test func aChangedPendingReasonRulesOutTheEarlierAmendmentRevision() throws {
        var local = try AdmissionFixture()
        let result = try local.recordPendingReasonAndLoss(changed: true, initialLoss: true)
        let reply = try #require(result)
        try local.checkReceiptViews(lossAt: 120)
        let stale = Refresh(selection: try local.task.selection, revision: 2,
                            requirements: [AdmissionFixture.visitBlocker.proof])
        try local.replaceRefresh(stale, at: #require(reply.revision))
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
    }

    @Test(arguments: [false, true])
    func anIdentityHoldNeedsAConflictingSharedBlocker(expired: Bool) throws {
        var local = try AdmissionFixture()
        let (reply, selection) = try local.recordInterruptedSharedListing(conflict: false, expired: expired)
        try local.checkReceiptViews()
        try local.changeInterruption(reply, recipients: [selection], reason: .identity)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        var conflict = try AdmissionFixture()
        _ = try conflict.recordInterruptedSharedListing(conflict: true, expired: expired)
        try conflict.checkReceiptViews()
    }
}

private extension AdmissionFixture {
    func receiptCommand(_ reply: Reply) throws -> Change {
        let revision = try #require(reply.revision)
        let data = try portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT normalized FROM receipts WHERE revision=?", arguments: [revision])
        }
        return try Wire.decode(Change.self, from: #require(data))
    }

    func replaceReceiptCommand(_ reply: Reply, with change: Change) throws {
        let revision = try #require(reply.revision)
        try portfolio.database.write { db in
            try db.changeOneRow("UPDATE receipts SET normalized=? WHERE revision=?",
                                arguments: [try Wire.encode(change), revision])
        }
    }

    mutating func interruptReceipt(_ change: Change, issue: IssueDigest?, at second: Int64) throws -> Reply {
        let current = try selection
        let normal = Self.stub()
        repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            if let issue {
                var read = ObservationProgress(repository: current.target.repository,
                                               pullID: current.target.pullID, number: current.target.number)
                read.record(issue)
                progress = read
            }
            throw DuskError.observation
        })
        time = second
        return try submit(change)
    }

    static func receiptRead(_ read: ReviewObservation, changingBase: Bool, issue: IssueDigest,
                            checks: [Check]) -> ReviewObservation {
        let original = read.target
        let base = changingBase
            ? PullSide(repository: original.repository, name: name, branch: original.base.branch,
                       commit: String(repeating: "c", count: 64), tree: tree)
            : original.base
        let target = Target(repository: original.repository, pullID: original.pullID, number: original.number,
                            base: base, head: original.head, checkout: original.checkout, issueID: issue.id,
                            state: original.state)
        return ReviewObservation(target: target, created: read.created, issue: issue, prerequisites: checks)
    }

    mutating func resumeWithRelatedBlockers(_ existing: [Check], direct: Bool, lastSlot: Bool) throws -> Reply {
        let selected = try selection
        let linked = try #require(selected.observation.issue)
        let normal = Self.stub()
        let first = Self.visitBlocker.pending
        let second = Self.amendment(24).pending
        time = 115
        try select(Self.pull(8))
        repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == selected.target.number {
                if direct {
                    var listing = ObservationProgress(repository: 99, pullID: read.target.pullID, number: read.target.number)
                    listing.record(linked)
                    listing.blockers[first.requirement] = "issue-23"
                    progress = listing
                }
                return Self.receiptRead(read, changingBase: lastSlot, issue: linked,
                                        checks: existing + (direct ? [first] : []))
            }
            var listing = ObservationProgress(repository: 99, pullID: read.target.pullID, number: read.target.number)
            listing.record(linked)
            listing.blockers[direct ? second.requirement : first.requirement] = direct ? "issue-24" : "issue-23"
            progress = listing
            throw DuskError.observation
        })
        time = 117
        return try submit(.resume(expected))
    }
}

@Suite struct ReportingReceiptEvidence {
    @Test(arguments: [false, true])
    func relistingAnUnmappedBlockerPreservesItsRetainedIssueID(omitID: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let key = "example/unmapped#22"
        let pending = Check.pendingDelivery(key, issueID: "unmapped-22", reason: "Missing verified project mapping.")
        let normal = AdmissionFixture.stub()
        for (index, listed) in [true, !omitID, true].enumerated() {
            local.time = 110 + Int64(index)
            local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
                var read = try normal.observe(project, candidate, all, &progress)
                var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                listing.record(linked)
                if listed { listing.blockers[key] = "unmapped-22" }
                var check = pending
                if !listed { check.issueID = nil }
                read.prerequisites = first.prerequisites + [check]
                progress = listing
                return read
            })
            let receipt = try local.submit(.refresh(.init(selection: first.selection)))
            let evidence = try local.choiceEvidence(receipt)
            try #require(receipt.kind == .committed)
            try #require(evidence.observations.first?.prerequisites.last?.issueID == (listed ? "unmapped-22" : nil))
            try #require(local.selection.revision == 2)
            try #require(local.selection.observation.prerequisites.last == pending)
        }
        let term = Requirement(issue: key, outcome: .mergedDelivery,
                               delivery: "example/unmapped#23", head: AdmissionFixture.head)
        let receipt = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 2,
                                                               requirements: [term])), issue: linked, at: 120)
        let evidence = try local.choiceEvidence(receipt)
        try #require(evidence.interruptedIssues?[first.selection] != nil && evidence.gap == .observation)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test(arguments: [30, 31])
    func aListingThatExceedsCapacityCannotSupplyAnAmendment(initialCount: Int) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let existing = first.prerequisites + (101..<(101 + initialCount - first.prerequisites.count)).map {
            Check.pendingDelivery("example/review#\($0)", issueID: "issue-\($0)", reason: "Blocking issue is open.")
        }
        local.time = 110
        local.supplyPrerequisites(existing)
        try local.refresh()
        let resume = try local.resumeWithRelatedBlockers(existing, direct: true, lastSlot: true)
        let resumeEvidence = try local.choiceEvidence(resume)
        try #require(resume.kind == .committed && resumeEvidence.nativeBlockers == nil)
        let stored = try local.selection
        let retained = Set(stored.observation.prerequisites.map(\.requirement))
        let fits = initialCount == 30
        let firstTerm = AdmissionFixture.visitBlocker
        let secondTerm = AdmissionFixture.amendment(24)
        try #require(retained.contains(firstTerm.pending.requirement))
        try #require(retained.contains(secondTerm.pending.requirement) == fits)
        try #require((stored.gap == .prerequisiteLimit) == !fits)
        let firstRequest = Refresh(selection: first.selection, revision: stored.revision, requirements: [firstTerm.proof])
        let secondRequest = Refresh(selection: first.selection, revision: stored.revision, requirements: [secondTerm.proof])
        let reach = try local.interruptReceipt(.refresh(fits ? secondRequest : firstRequest), issue: linked, at: 120)
        try #require(local.choiceEvidence(reach).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews()
        if !fits {
            let rejected = try local.prepare(.refresh(secondRequest))
            try #require(rejected.findings.rejection == .stale && rejected.findings.interruptedIssues.isEmpty)
            try local.replaceRefresh(secondRequest, at: #require(reach.revision))
            #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        }
    }

    @Test(arguments: [false, true])
    func aDisputedVisitMustInstallPendingProofBeforeItCanBeAmended(reversed: Bool) throws {
        for (response, revision) in [(AdmissionFixture.DeliveryRead.open, 4), (.linked, 5)] {
            var local = try AdmissionFixture()
            try local.checkSharedDelivery(response, shared: true, reversed: reversed)
            let stored = try local.selection
            let verified = response == .open
            try #require(stored.revision == revision && stored.observation.prerequisites.last?.verified == verified)
            let term = AdmissionFixture.amendment(23)
            let request = Refresh(selection: stored.id, revision: revision, requirements: [term.proof])
            let change = Change.refresh(verified ? .init(selection: stored.id) : request)
            let rejected = try local.prepare(.refresh(request))
            if verified { try #require(rejected.findings.rejection == .stale) }
            let reply = try local.interruptReceipt(change, issue: nil, at: 135)
            try #require(local.choiceEvidence(reply).gap == .observation)
            try local.checkReceiptViews()
            if verified {
                try local.replaceRefresh(request, at: #require(reply.revision))
                #expect(throws: DuskError.incompatible, "Reversed visits: \(reversed)") { _ = try local.capture(3720) }
            }
        }
    }

    @Test(arguments: [false, true])
    func reducedDiscoveryMustUseTheAuthorityAtItsSource(resume: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let normal = AdmissionFixture.stub()
        local.time = 120
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            if resume {
                var read = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                read.record(linked)
                read.blockers["example/review#23"] = "issue-23"
                progress = read
            }
            throw DuskError.observation
        })
        let source = try local.records
        let stored = try local.selection
        let change = resume ? Change.resume(source.expected) :
            .admit(.init(expected: source.expected, selection: first.selection, revision: stored.revision,
                         grant: first.admissionGrant))
        let stale = try local.prepare(change).decide()
        _ = try local.delegate([AdmissionFixture.pull(9)])
        guard case .recorded(let reply, _) = try local.portfolio.commit(stale, now: { 125 })
        else { throw DuskError.stale }
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.sourceRevision == source.revision)
        try #require(evidence.selection == nil && evidence.observations.isEmpty)
        try #require((evidence.interruptedIssues?[first.selection] != nil) == resume)
        try #require(resume || evidence.gap == .observation)
        try #require(local.selection.gap == .observation)
        try local.checkReceiptViews()
        let changed = try local.expected
        let alternate = resume ? Change.resume(changed) :
            .admit(.init(expected: changed, selection: first.selection, revision: stored.revision,
                         grant: first.admissionGrant))
        try #require(changed.authority != source.expected.authority)
        let generic = try local.prepare(change)
        try #require(generic.findings.rejection == .stale && generic.findings.interruptedIssues.isEmpty)
        let early = try local.submit(change)
        let earlyEvidence = try local.choiceEvidence(early)
        try #require(early.kind == .refused && earlyEvidence.gap == nil && earlyEvidence.observations.isEmpty)
        try local.checkReceiptViews()
        try local.replaceReceiptCommand(reply, with: alternate)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
    }

    @Test(arguments: [false, true])
    func aRepeatedKeyedFailureKeepsTheFirstSupportedLossTime(firstLoss: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let resume = try local.resumeWithRelatedBlockers(first.prerequisites, direct: false, lastSlot: false)
        let placeholder = try local.selection
        try #require(resume.kind == .committed && placeholder.revision == 2)
        let term = AdmissionFixture.visitBlocker
        let listed = try #require(placeholder.observation.prerequisites.last)
        try #require(listed.requirement == term.pending.requirement)
        try #require(listed.evidence == "Listed blocker needs delivery evidence.")
        let open = Check.pendingDelivery(term.pending.requirement, issueID: "issue-23", reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        let updated = try local.selection
        try #require(updated.revision == 3 && updated.observation.prerequisites.last == open && updated.gap == nil)
        let amendment = Refresh(selection: first.selection, revision: 3, requirements: [term.proof])
        let attempted = firstLoss ? try local.interruptReceipt(.refresh(amendment), issue: linked, at: 120) : nil
        let beforeRepeat = try local.selection
        let repeated = try local.interruptReceipt(.refresh(.init(selection: first.selection)), issue: linked, at: 125)
        let next = try local.choiceEvidence(repeated)
        try #require(next.interruptedIssues?[first.selection] != nil && next.gap == .observation)
        let afterRepeat = try local.selection
        try #require(afterRepeat.revision == 4 && afterRepeat.gap == .observation)
        if let attempted {
            let previous = try local.choiceEvidence(attempted)
            try #require(previous.interruptedIssues?[first.selection]?.issue == next.interruptedIssues?[first.selection]?.issue)
            try #require(afterRepeat == beforeRepeat)
        }
        try local.checkReceiptViews(lossAt: firstLoss ? 120 : 125)
        if let attempted {
            let stale = Refresh(selection: first.selection, revision: 2, requirements: [term.proof])
            try #require(local.prepare(.refresh(stale)).findings.rejection == .stale)
            try local.replaceRefresh(stale, at: #require(attempted.revision))
            #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        }
    }

    @Test(arguments: [false, true])
    func theLastApplicableVisitDeterminesTheIdentityHold(conflictingBlocker: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        if conflictingBlocker {
            local.time = 105
            local.supplyPrerequisites(first.prerequisites + [blocker])
            try local.refresh()
        }
        local.time = 108
        let peer = AdmissionFixture.pull(10)
        try local.select(peer)
        try local.loseSelection(at: 120)
        local.time = 124
        let grant = try local.delegate([AdmissionFixture.item, peer])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == peer.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                partial.record(linked)
                partial.blockers[blocker.requirement] = conflictingBlocker ? "other-23" : "issue-23"
                progress = partial
                throw DuskError.observation
            }
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                 checks: first.prerequisites + (conflictingBlocker ? [blocker] : []))
        })
        local.time = 125
        let receipt = try local.submit(local.delegated(grant))
        let saved = try local.choiceEvidence(receipt)
        let expected = conflictingBlocker ? DuskError.identity : .observation
        try #require(saved.observations.count == 1 && saved.observations.first?.target.base != first.target.base)
        try #require(saved.holds[first.selection.uuidString] == expected && saved.gap == .observation)
        try #require(local.selection.gap == expected)
        try local.loseSelection(at: 130)
        try local.checkReceiptViews()
        if !conflictingBlocker {
            try local.changeInterruption(receipt, recipients: [first.selection], reason: .identity)
            #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
        }
    }
}

@Suite struct ReportingListingEvidence {
    @Test(arguments: [30, 31])
    func aCompletedPeerListingCanPrecedeAnInterruptedDirectListing(initialCount: Int) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let earlier = AdmissionFixture.visitBlocker
        let later = AdmissionFixture.amendment(24)
        let existing = first.prerequisites + (101..<(101 + initialCount - first.prerequisites.count)).map {
            Check.pendingDelivery("example/review#\($0)", issueID: "issue-\($0)", reason: "Blocking issue is open.")
        }
        local.time = 110
        local.supplyPrerequisites(existing)
        try local.refresh()
        local.time = 115
        let peer = AdmissionFixture.pull(8)
        let grant = try local.delegate([peer, AdmissionFixture.item])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: read.target.pullID, number: read.target.number)
            listing.record(linked)
            if candidate.item == peer.item {
                listing.blockers[earlier.pending.requirement] = "issue-23"
                progress = listing
                return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked, checks: [earlier.pending])
            }
            listing.blockers[later.pending.requirement] = "issue-24"
            progress = listing
            throw DuskError.observation
        })
        local.time = 117
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.map(\.target.number) == [8])
        try #require(evidence.interruptedIssues?[first.selection]?.number == 7)
        let stored = try local.selection
        let keys = stored.observation.prerequisites.dropFirst(existing.count).map(\.requirement)
        try #require(keys.count == (initialCount == 30 ? 2 : 1))
        #expect(keys.contains(earlier.pending.requirement), "Writer retained \(keys)")
        #expect(keys.contains(later.pending.requirement) == (initialCount == 30), "Writer retained \(keys)")
        #expect((stored.gap == .prerequisiteLimit) == (initialCount == 31))
        let accepted = keys.contains(earlier.pending.requirement) ? earlier : later
        let attempted = try local.interruptReceipt(.refresh(.init(selection: stored.id, revision: stored.revision,
                                                                 requirements: [accepted.proof])), issue: linked, at: 120)
        try #require(local.choiceEvidence(attempted).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews()
    }
}

/// Exercise admission histories through the production writer. Check each
/// saved observation before comparing views or altering a receipt.
@Suite struct ReportingAdmissionConsistency {
    @Test(arguments: [false, true])
    func reducedRetentionKeepsTheIssueIDThroughAnOmittedRead(reduced: Bool) throws {
        var local = try AdmissionFixture()
        local.supplyPrerequisites([])
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let key = "example/unmapped#22"
        let pending = Check.pendingDelivery(key, issueID: "unmapped-22",
                                            reason: "Missing verified project mapping.")
        local.time = 110
        if reduced {
            let grant = try local.delegate([AdmissionFixture.item], until: 111)
            local.supplyPrerequisites([pending])
            let proposal = try local.prepare(local.delegated(grant)).decide()
            guard case .recorded(let reply, _) = try local.portfolio.commit(proposal, now: { 111 })
            else { throw DuskError.stale }
            let retained = try local.selection
            #expect(reply.kind == .refused)
            #expect(retained.revision == 2)
        } else {
            local.supplyPrerequisites([pending])
            try local.refresh()
            try #require(local.selection.revision == 2)
        }
        var omitted = pending
        omitted.issueID = nil
        local.time = 112
        local.supplyPrerequisites([omitted])
        try local.refresh()
        let afterOmission = try local.selection
        #expect(afterOmission.revision == 2 && afterOmission.observation.prerequisites == [pending])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[key] = "unmapped-22"
            read.prerequisites = [pending]
            progress = listing
            return read
        })
        local.time = 115
        try local.refresh()
        let afterRelisting = try local.selection
        #expect(afterRelisting.revision == 2 && afterRelisting.observation.prerequisites == [pending])
        let proof = Requirement(issue: key, outcome: .mergedDelivery,
                                delivery: "example/unmapped#23", head: AdmissionFixture.head)
        let reply = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 2,
                                                              requirements: [proof])), issue: linked, at: 120)
        try #require(local.choiceEvidence(reply).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test func laterPendingProofCannotChangeTheEarlierDispute() throws {
        var control = try AdmissionFixture()
        try control.checkSharedDelivery(.linked, shared: true)
        try #require(control.selection.revision == 5)
        do { try control.checkReceiptViews() }
        catch { Issue.record("Linked dispute control: \(error)"); return }

        var local = try AdmissionFixture()
        try local.checkSharedDelivery(.open, shared: true)
        let first = try local.task
        let disputed = try local.selection
        #expect(disputed.revision == 4 && disputed.observation.prerequisites.last?.verified == true)
        local.time = 135
        local.supplyPrerequisites(first.prerequisites + [AdmissionFixture.amendment(23).pending])
        do { try local.refresh() }
        catch { Issue.record("Pending recovery writer: \(error)"); return }
        let recovered = try local.selection
        try #require(recovered.revision == 5 && recovered.gap == nil)
        try #require(recovered.observation.prerequisites.last?.verified == false)
        try local.checkReceiptViews()
    }

    @Test func unkeyedResumeFailureStillUsesItsDiscoveryAuthority() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let normal = AdmissionFixture.stub()
        local.time = 120
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, _ in
            throw DuskError.observation
        })
        let source = try local.records
        let change = Change.resume(source.expected)
        let proposal = try local.prepare(change).decide()
        _ = try local.delegate([AdmissionFixture.pull(9)])
        guard case .recorded(let reply, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.sourceRevision == source.revision)
        try #require(evidence.gap == nil && evidence.observations.isEmpty)
        try #require(evidence.interruptedIssues?.isEmpty != false)
        try #require(evidence.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.gap == .observation)
        try local.checkReceiptViews()
        let early = try local.submit(change)
        let earlyEvidence = try local.choiceEvidence(early)
        #expect(early.kind == .refused && earlyEvidence.holds.isEmpty)
        try local.checkReceiptViews()
        let later = try local.expected
        try #require(later.authority != source.expected.authority)
        try local.replaceReceiptCommand(reply, with: .resume(later))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func repeatedOpenDetailCannotFinanceAnEarlierAmendment(firstLoss: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        let normal = AdmissionFixture.stub()
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            guard read.target.number == 8 else { return read }
            var listing = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                              number: read.target.number)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        local.time = 115
        try #require(local.submit(.resume(local.expected)).kind == .committed)
        let placeholder = try local.selection
        try #require(placeholder.revision == 2)
        try #require(placeholder.observation.prerequisites.last?.evidence ==
                     "Listed blocker needs delivery evidence.")
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        let updated = try local.selection
        #expect(updated.revision == 3 && updated.observation.prerequisites.last == open)
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.pending.requirement] = "issue-23"
            partial.dependencies[blocker.pending.requirement] = .init(issueID: "issue-23", closed: false)
            progress = partial
            throw DuskError.observation
        })
        let amendment = Refresh(selection: first.selection, revision: 3, requirements: [blocker.proof])
        var attempted: Reply?
        if firstLoss {
            local.time = 120
            attempted = try local.submit(.refresh(amendment))
            try #require(attempted?.kind == .refused)
        }
        let beforeRepeat = try local.selection
        local.time = 125
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        let evidence = try local.choiceEvidence(repeated)
        try #require(evidence.interruptedIssues?[first.selection]?.dependencies[blocker.pending.requirement] != nil)
        let afterRepeat = try local.selection
        #expect(afterRepeat.revision == 4 && afterRepeat.gap == .observation)
        if firstLoss { try #require(local.selection == beforeRepeat) }
        try local.checkReceiptViews(lossAt: firstLoss ? 120 : 125)
        if let attempted {
            let stale = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
            try #require(local.prepare(.refresh(stale)).findings.rejection == .stale)
            try local.replaceRefresh(stale, at: #require(attempted.revision))
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        }
    }

    @Test(arguments: [false, true])
    func completedListingCanReinstateAConflictingIssueID(conflict: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        local.time = 105
        local.supplyPrerequisites(first.prerequisites + [blocker])
        try local.refresh()
        local.time = 108
        let peer = AdmissionFixture.pull(10)
        try local.select(peer)
        try local.loseSelection(at: 120)
        local.time = 124
        let grant = try local.delegate([AdmissionFixture.item, peer])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == peer.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                partial.record(linked)
                progress = partial
                throw DuskError.observation
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            let observedID = conflict ? "other-23" : "issue-23"
            listing.blockers[blocker.requirement] = observedID
            progress = listing
            var completed = blocker
            completed.issueID = observedID
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                checks: first.prerequisites + [completed])
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.count == 1)
        try #require(evidence.interruptedIssues?.values.first?.blockers.isEmpty == true)
        let completed = try #require(evidence.observations.first)
        let index = try #require(completed.prerequisites.firstIndex { $0.requirement == blocker.requirement })
        #expect(completed.prerequisites[index].issueID == (conflict ? "other-23" : "issue-23"))
        // This delegated receipt keeps the completed check but no listing mask.
        #expect(evidence.nativeBlockers == nil)
        let reason = conflict ? DuskError.identity : .observation
        let held = try local.selection
        #expect(evidence.holds[first.selection.uuidString] == reason && held.gap == reason)
        try local.checkReceiptViews()
    }

    @Test func unkeyedAliasFailureCannotPreserveAnInventedIdentityHold() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        try local.loseSelection(at: 120)
        local.time = 124
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pairAlias])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            if candidate.item == AdmissionFixture.pairAlias.item { throw DuskError.observation }
            let read = try normal.observe(project, candidate, all, &progress)
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                checks: first.prerequisites)
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.count == 1)
        try #require(evidence.interruptedIssues?.isEmpty != false)
        try #require(evidence.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.gap == .observation)
        try local.loseSelection(at: 130)
        try local.checkReceiptViews()
        try local.changeInterruption(reply, recipients: [first.selection], reason: .identity)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }
}

@Suite struct ReportingAdmissionAdjacentHistories {
    @Test func anotherCompletedCandidateCannotEraseRetainedBlockerIdentity() throws {
        var local = try AdmissionFixture()
        local.supplyPrerequisites([])
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let key = "example/unmapped#22"
        let pending = Check.pendingDelivery(key, issueID: "unmapped-22",
                                            reason: "Missing verified project mapping.")
        local.time = 110
        let grant = try local.delegate([AdmissionFixture.item, AdmissionFixture.pull(9)], until: 111)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 { read.prerequisites = [pending] }
            return read
        })
        let proposal = try local.prepare(local.delegated(grant)).decide()
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 111 })
        else { throw DuskError.stale }
        let firstEvidence = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && firstEvidence.observations.map(\.target.number) == [7, 9])
        let retained = try local.selection
        try #require(retained.revision == 2 && retained.observation.prerequisites == [pending])

        var omitted = pending
        omitted.issueID = nil
        local.time = 112
        local.supplyPrerequisites([omitted])
        try local.refresh()
        let omittedRead = try local.selection
        try #require(omittedRead.revision == 2 && omittedRead.observation.prerequisites == [pending])
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[key] = "unmapped-22"
            read.prerequisites = [pending]
            progress = listing
            return read
        })
        local.time = 115
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: key, outcome: .mergedDelivery,
                                delivery: "example/unmapped#23", head: AdmissionFixture.head)
        let attempt = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 2,
                                                               requirements: [proof])), issue: linked, at: 120)
        try #require(local.choiceEvidence(attempt).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test(arguments: [false, true])
    func aFailedIssueLookupBindsOnlyItsResolvedPull(firstResolvesElsewhere: Bool) throws {
        var local = try AdmissionFixture()
        local.repository = AdmissionFixture.reverseReader([])
        try local.register()
        try local.select(.init(item: "example/review#17", requirements: []))
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        let linked = try #require(local.selection.observation.issue)
        local.time = 110
        local.repository = AdmissionFixture.reverseReader([blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)

        let nominated = Check.Delivery(item: "example/review#11", id: "pull-11", head: nil)
        let normal = AdmissionFixture.stub()
        func failedReader(_ number: Int) -> RepositoryClient {
            RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var partial = ObservationProgress(repository: 99, pullID: "pull-\(number)", number: number)
                partial.resolvedPull = ("pull-\(number)", number)
                partial.reverseReadOrder = DispatchTime.now().uptimeNanoseconds
                partial.record(linked)
                partial.blockers[blocker.pending.requirement] = "issue-23"
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.delivery = nominated
                partial.dependencies[blocker.pending.requirement] = detail
                progress = partial
                throw DuskError.observation
            })
        }
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: nominated.item, head: AdmissionFixture.head)
        local.repository = failedReader(firstResolvesElsewhere ? 10 : 7)
        local.time = 120
        let earlier = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                      requirements: [proof])))
        let afterFirst = try local.selection
        try #require(earlier.kind == .refused && afterFirst.revision == 3)
        local.repository = failedReader(7)
        local.time = 125
        let later = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                    requirements: [proof])))
        try #require(later.kind == .refused)
        let firstRead = try #require(local.choiceEvidence(earlier).interruptedIssues?[first.selection])
        let secondRead = try #require(local.choiceEvidence(later).interruptedIssues?[first.selection])
        #expect(firstRead.number == (firstResolvesElsewhere ? 10 : 7))
        #expect(secondRead.number == 7)
        let afterSecond = try local.selection
        #expect(afterSecond.revision == (firstResolvesElsewhere ? 4 : 3))
        #expect(afterSecond.observation.prerequisites.last?.delivery?.item == nominated.item)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test func aShorterRepeatedFailureCannotAuthorizeAnEarlierProof() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            guard read.target.number == 8 else { return read }
            var listing = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        local.time = 115
        try #require(local.submit(.resume(local.expected)).kind == .committed)
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        func failingReader(withDetail: Bool) -> RepositoryClient {
            RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.record(linked)
                partial.blockers[blocker.pending.requirement] = "issue-23"
                if withDetail {
                    partial.dependencies[blocker.pending.requirement] = .init(issueID: "issue-23", closed: false)
                }
                progress = partial
                throw DuskError.observation
            })
        }
        local.repository = failingReader(withDetail: true)
        local.time = 120
        let attempted = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                        requirements: [blocker.proof])))
        let afterFirst = try local.selection
        try #require(attempted.kind == .refused && afterFirst.revision == 4)
        local.repository = failingReader(withDetail: false)
        local.time = 125
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        let partial = try #require(local.choiceEvidence(repeated).interruptedIssues?[first.selection])
        try #require(partial.dependencies.isEmpty && partial.blockers[blocker.pending.requirement] == "issue-23")
        try #require(local.choiceEvidence(attempted).gap == .observation)
        try #require(local.choiceEvidence(repeated).gap == .observation)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews(lossAt: 120)
        let stale = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try local.replaceRefresh(stale, at: #require(attempted.revision))
        if let unsupported = try? local.capture(3720) {
            let age = try unsupported.selectionCheck(first).gap?.elapsed
            #expect(age == 3595)
        }
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func aStaleProofRetainsOnlyItsNominatedPull(changeDelivery: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [verified])
        let request = Refresh(selection: first.selection, revision: 2, requirements: [proof])
        let proposal = try local.prepare(.refresh(request)).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let retained = try local.selection
        try #require(refused.kind == .refused && retained.revision == 3)
        try #require(retained.observation.prerequisites.last?.verified == false)
        try #require(retained.observation.prerequisites.last?.delivery?.item == "example/review#11")
        try #require(retained.observation.prerequisites.last?.delivery?.head == nil)
        let linked = try #require(retained.observation.issue)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try #require(local.choiceEvidence(followup).interruptedIssues?[first.selection] != nil)
        if changeDelivery {
            let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                    delivery: "example/review#8", head: AdmissionFixture.head)
            let altered = Refresh(selection: first.selection, revision: 3, requirements: [other])
            try local.replaceRefresh(altered, at: #require(followup.revision))
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        } else {
            try local.checkReceiptViews()
        }
    }

    @Test(arguments: [false, true])
    func aDifferentAliasCannotNominateTheOriginalBlocker(differentIssue: Bool) throws {
        var local = try AdmissionFixture()
        let blocker = AdmissionFixture.amendment(22)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [blocker.proof])
        local.supplyPrerequisites([blocker.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let otherProof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                     delivery: "example/review#9", head: AdmissionFixture.head)
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: [otherProof])
        local.time = 120
        let grant = try local.delegate([alias])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            var detail = ObservationProgress.Dependency(issueID: differentIssue ? "other-22" : "issue-22",
                                                        closed: true)
            detail.delivery = .init(item: "example/review#9", id: "pull-9", head: nil)
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            throw DuskError.observation
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        let reason: DuskError = differentIssue ? .identity : .observation
        try #require(reply.kind == .refused && evidence.holds[first.selection.uuidString] == reason)
        let failed = try #require(evidence.interruptedIssues?[first.selection])
        #expect(failed.dependencies[blocker.pending.requirement]?.delivery?.item == "example/review#9")
        #expect(failed.dependencies[blocker.pending.requirement]?.issueID ==
                (differentIssue ? "other-22" : "issue-22"))
        try #require(local.selection.gap == reason)
        try #require(local.selection.observation.prerequisites.first?.delivery?.item == "example/review#8")
        try local.checkReceiptViews()
        if !differentIssue {
            local.time = 130
            local.supplyPrerequisites([blocker.verified])
            try local.refresh()
            try local.changeInterruption(reply, recipients: [first.selection], reason: .identity)
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        }
    }

    enum AliasVisit: CaseIterable, Sendable {
        case missingMerge, verifiedOnly, pendingSecond, changedBaseThird
    }

    @Test(arguments: AliasVisit.allCases)
    func anAliasRecheckUsesTheSelectionsCompleteProof(visit: AliasVisit) throws {
        var local = try AdmissionFixture()
        let original = AdmissionFixture.amendment(22)
        let blocker = AdmissionFixture.amendment(23)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [original.proof])
        let issueAlias = Candidate(item: AdmissionFixture.pairAlias.item,
                                   pullRequest: AdmissionFixture.pairAlias.pullRequest,
                                   requirements: [original.proof])
        let pullAlias = Candidate(item: AdmissionFixture.pullAlias.item, requirements: [original.proof])
        local.supplyPrerequisites([original.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let initial = try local.selection
        let linked = try #require(initial.observation.issue)
        let originalChecks = initial.observation.prerequisites
        try #require(first.prerequisites.first?.delivery?.merge == nil)
        try #require(originalChecks.first?.delivery?.merge == AdmissionFixture.tree)
        local.time = 110
        local.supplyPrerequisites(originalChecks + [blocker.pending])
        try local.refresh()
        local.time = 115
        local.supplyPrerequisites(originalChecks + [blocker.verified])
        try #require(local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                requirements: [blocker.proof]))).kind == .committed)
        let proofAtThree = try local.selection
        try #require(proofAtThree.revision == 3)
        try #require(proofAtThree.observation.prerequisites.allSatisfy { $0.delivery?.merge == AdmissionFixture.tree })
        let pin = try #require(blocker.verified.delivery)
        let pending = Check(requirement: blocker.pending.requirement, result: blocker.verified.result,
                            verified: false, evidence: "Recheck required.", next: "Verify delivery.",
                            outcome: .mergedDelivery, issueID: "issue-23",
                            delivery: .init(item: pin.item, id: pin.id, head: nil), proofReadOrder: 42)
        let base = visit == .missingMerge ? first.prerequisites : Array(proofAtThree.observation.prerequisites.dropLast())
        let verified = visit == .missingMerge ? first.prerequisites + [blocker.verified]
                                              : proofAtThree.observation.prerequisites
        let candidates: [Candidate]
        switch visit {
        case .verifiedOnly: candidates = [direct]
        case .pendingSecond: candidates = [direct, pullAlias]
        case .changedBaseThird, .missingMerge: candidates = [direct, pullAlias, issueAlias]
        }
        local.time = 129
        let grant = try local.delegate(candidates)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == pullAlias.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.record(linked)
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.delivery = pending.delivery
                detail.pullReadOrder = DispatchTime.now().uptimeNanoseconds
                detail.observedHead = AdmissionFixture.head
                detail.merge = AdmissionFixture.tree
                partial.dependencies[pending.requirement] = detail
                progress = partial
                return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                    checks: base + [pending])
            }
            return AdmissionFixture.receiptRead(read, changingBase: candidate.item == issueAlias.item,
                                                issue: linked, checks: verified)
        })
        local.time = 130
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(evidence.observations.count == candidates.count)
        #expect(evidence.observations.map { $0.prerequisites.last?.verified } ==
                candidates.map { $0.item != pullAlias.item })
        #expect(evidence.observations.first?.prerequisites.first?.delivery?.merge ==
                (visit == .missingMerge ? nil : AdmissionFixture.tree))
        let held = try local.selection
        switch visit {
        case .missingMerge:
            try #require(held.revision == 5 && held.gap == .identity)
            try #require(held.observation.prerequisites.last?.verified == true)
            try local.checkReceiptViews()
        case .verifiedOnly:
            try #require(held.revision == 3 && held.gap == nil)
            try #require(held.observation.prerequisites.last?.verified == true)
            try local.checkReceiptViews()
        case .pendingSecond:
            try #require(held.revision == 4 && held.observation.prerequisites.last?.verified == false)
            #expect(held.gap == .observation)
            try local.checkReceiptViews()
        case .changedBaseThird:
            try #require(held.revision == 5 && held.gap == .identity)
            try #require(held.observation.prerequisites.last?.verified == false)
            let attempted = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 5,
                                                                     requirements: [blocker.proof])), issue: linked,
                                                     at: 135)
            try #require(local.choiceEvidence(attempted).interruptedIssues?[first.selection] != nil)
            try local.checkReceiptViews()
        }
    }

    @Test(arguments: [false, true])
    func anUnmaskedCompletedListingCanConflictWithAClaimedPeerID(conflict: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        local.time = 108
        let peer = AdmissionFixture.pull(10)
        try local.select(peer)
        local.time = 124
        let grant = try local.delegate([AdmissionFixture.item, peer])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == peer.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                partial.record(linked)
                partial.blockers[blocker.requirement] = conflict ? "other-23" : "issue-23"
                progress = partial
                throw DuskError.observation
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[blocker.requirement] = "issue-23"
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                checks: first.prerequisites + [blocker])
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.count == 1)
        try #require(evidence.nativeBlockers == nil)
        #expect(evidence.observations.first?.prerequisites.last?.issueID == "issue-23")
        let partial = try #require(evidence.interruptedIssues?[first.selection])
        #expect(partial.blockers[blocker.requirement] == (conflict ? "other-23" : "issue-23"))
        let reason: DuskError = conflict ? .identity : .observation
        let held = try local.selection
        #expect(held.gap == reason && evidence.holds[first.selection.uuidString] == reason)
        #expect(held.observation.prerequisites.contains { $0.requirement == blocker.requirement
            && $0.issueID == "issue-23" })
        try local.checkReceiptViews()
    }
}

/// Check report reconstruction after completed reads, interrupted reads, and later recovery.
@Suite struct ReportingAdmissionFurtherHistories {
    @Test func aFailedListingDoesNotRestartAnExistingGap() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            guard read.target.number == 8 else { return read }
            var listing = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        local.time = 115
        try #require(local.submit(.resume(local.expected)).kind == .committed)
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        func failedRead(listed: Bool) -> RepositoryClient {
            RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.record(linked)
                if listed {
                    partial.blockers[blocker.pending.requirement] = "issue-23"
                    partial.dependencies[blocker.pending.requirement] = .init(issueID: "issue-23", closed: false)
                }
                progress = partial
                throw DuskError.observation
            })
        }
        local.repository = failedRead(listed: true)
        local.time = 120
        let attempt = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                      requirements: [blocker.proof])))
        try #require(attempt.kind == .refused)
        try #require(local.selection.revision == 4)
        local.repository = failedRead(listed: false)
        local.time = 125
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        let partial = try #require(local.choiceEvidence(repeated).interruptedIssues?[first.selection])
        try #require(partial.blockers.isEmpty && partial.dependencies.isEmpty)
        let afterRepeated = try local.selection
        try #require(afterRepeated.revision == 4 && afterRepeated.gap == .observation)
        try local.checkReceiptViews(lossAt: 120)
        let stale = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try local.replaceRefresh(stale, at: #require(attempt.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func aStalePeerProofRetainsItsNominatedPull(changeDelivery: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        let resume = try local.resumeWithRelatedBlockers(first.prerequisites, direct: false, lastSlot: false)
        try #require(resume.kind == .committed)
        try #require(local.selection.revision == 2)
        try #require(local.selection.observation.prerequisites.last?.requirement == blocker.pending.requirement)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [verified])
        let proposal = try local.prepare(.refresh(.init(selection: first.selection, revision: 2,
                                                         requirements: [proof]))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let retained = try local.selection
        try #require(refused.kind == .refused && retained.revision == 3)
        try #require(retained.observation.prerequisites.last?.delivery?.item == "example/review#11")
        try #require(retained.observation.prerequisites.last?.delivery?.head == nil)
        let linked = try #require(retained.observation.issue)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        if changeDelivery {
            let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                    delivery: "example/review#12", head: AdmissionFixture.head)
            try local.replaceRefresh(.init(selection: first.selection, revision: 3,
                                           requirements: [other]), at: #require(followup.revision))
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        } else {
            try local.checkReceiptViews()
        }
    }

    @Test(arguments: [false, true])
    func aMatchingDesignationKeepsAnInstalledProof(useIssueAlias: Bool) throws {
        var local = try AdmissionFixture()
        let original = AdmissionFixture.amendment(22)
        let blocker = AdmissionFixture.amendment(23)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [original.proof])
        local.supplyPrerequisites([original.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        local.time = 110
        local.supplyPrerequisites([original.verified, blocker.pending])
        try local.refresh()
        local.time = 115
        local.supplyPrerequisites([original.verified, blocker.verified])
        let proof = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        try #require(local.submit(.refresh(proof)).kind == .committed)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == AdmissionFixture.head)
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: [original.proof])
        local.time = 120
        try local.select(useIssueAlias ? alias : direct)
        try #require(local.selection.observation.prerequisites.last?.verified == true)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == AdmissionFixture.head)
        try local.checkReceiptViews()
    }

    @Test func anEarlierPendingAliasCannotSurviveLaterVerification() throws {
        var local = try AdmissionFixture()
        let original = AdmissionFixture.amendment(22)
        let blocker = AdmissionFixture.amendment(23)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [original.proof])
        let issueAlias = Candidate(item: AdmissionFixture.pairAlias.item,
                                   pullRequest: AdmissionFixture.pairAlias.pullRequest,
                                   requirements: [original.proof])
        let pullAlias = Candidate(item: AdmissionFixture.pullAlias.item, requirements: [original.proof])
        local.supplyPrerequisites([original.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let originalChecks = try local.selection.observation.prerequisites
        local.time = 110
        local.supplyPrerequisites(originalChecks + [blocker.pending])
        try local.refresh()
        local.time = 115
        local.supplyPrerequisites(originalChecks + [blocker.verified])
        try #require(local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                requirements: [blocker.proof]))).kind == .committed)
        let verified = try local.selection.observation.prerequisites
        try #require(local.selection.revision == 3)
        try #require(verified.allSatisfy { $0.delivery?.merge == AdmissionFixture.tree })
        let pin = try #require(blocker.verified.delivery)
        let pending = Check(requirement: blocker.pending.requirement, result: blocker.verified.result,
                            verified: false, evidence: "Recheck required.", next: "Verify delivery.",
                            outcome: .mergedDelivery, issueID: "issue-23",
                            delivery: .init(item: pin.item, id: pin.id, head: nil), proofReadOrder: 42)
        local.time = 129
        let grant = try local.delegate([pullAlias, direct, issueAlias])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == pullAlias.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.record(linked)
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.delivery = pending.delivery
                detail.pullReadOrder = DispatchTime.now().uptimeNanoseconds
                detail.observedHead = AdmissionFixture.head
                detail.merge = AdmissionFixture.tree
                partial.dependencies[pending.requirement] = detail
                progress = partial
                return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                    checks: Array(verified.dropLast()) + [pending])
            }
            return AdmissionFixture.receiptRead(read, changingBase: candidate.item == issueAlias.item,
                                                issue: linked, checks: verified)
        })
        local.time = 130
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        let held = try local.selection
        try #require(evidence.observations.count == 3 && held.revision == 6 && held.gap == .identity)
        try #require(evidence.observations.map { $0.prerequisites.last?.verified } == [false, true, true])
        try #require(held.observation.prerequisites.last?.verified == true)
        try local.checkReceiptViews()
        let interrupted = try local.interruptReceipt(.refresh(.init(selection: first.selection)), issue: linked, at: 135)
        try #require(local.choiceEvidence(interrupted).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews()
        try local.replaceRefresh(.init(selection: first.selection, revision: 6,
                                       requirements: [blocker.proof]), at: #require(interrupted.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func anIndependentListingCanConflictWithAPeerClaim(conflict: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        local.time = 108
        let peer = AdmissionFixture.pull(10)
        try local.select(peer)
        let independent = Candidate(item: AdmissionFixture.item.item,
                                    requirements: [.init(issue: blocker.requirement, result: "Independent review")])
        local.time = 124
        let grant = try local.delegate([independent, peer])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == peer.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                partial.record(linked)
                partial.blockers[blocker.requirement] = conflict ? "other-23" : "issue-23"
                progress = partial
                throw DuskError.observation
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[blocker.requirement] = "issue-23"
            progress = listing
            let check = Check(requirement: blocker.requirement, result: "Independent review", verified: false,
                              evidence: "Independent result unverified.", next: "Verify independent result.",
                              issueID: "issue-23")
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                checks: first.prerequisites + [check])
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.count == 1 && evidence.nativeBlockers == nil)
        try #require(evidence.observations.first?.prerequisites.last?.outcome == nil)
        try #require(evidence.observations.first?.prerequisites.last?.issueID == "issue-23")
        try #require(evidence.interruptedIssues?[first.selection]?.blockers[blocker.requirement] ==
                     (conflict ? "other-23" : "issue-23"))
        let reason: DuskError = conflict ? .identity : .observation
        try #require(local.selection.gap == reason && evidence.holds[first.selection.uuidString] == reason)
        try local.checkReceiptViews()
    }

    @Test func aCompletedDifferentTermsAliasCannotInventAnIdentityHold() throws {
        var local = try AdmissionFixture()
        let blocker = AdmissionFixture.amendment(22)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [blocker.proof])
        local.supplyPrerequisites([blocker.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let otherProof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                     delivery: "example/review#9", head: AdmissionFixture.head)
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: [otherProof])
        let other = Check(requirement: blocker.verified.requirement, result: blocker.verified.result,
                          verified: true,
                          evidence: Check.Delivery.evidence(item: "example/review#9", head: AdmissionFixture.head,
                                                            merge: AdmissionFixture.tree),
                          next: blocker.verified.next, outcome: blocker.verified.outcome,
                          issueID: blocker.verified.issueID,
                          delivery: .init(item: "example/review#9", id: "pull-9",
                                          head: AdmissionFixture.head, merge: AdmissionFixture.tree),
                          proofReadOrder: blocker.verified.proofReadOrder)
        let completedOther = other
        local.time = 120
        let grant = try local.delegate([alias, direct])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == alias.item {
                var observed = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                                   number: read.target.number)
                observed.record(linked)
                observed.blockers[blocker.pending.requirement] = "issue-22"
                var detail = ObservationProgress.Dependency(issueID: "issue-22", closed: true)
                detail.delivery = completedOther.delivery
                detail.observedHead = AdmissionFixture.head
                detail.merge = AdmissionFixture.tree
                detail.pullReadOrder = DispatchTime.now().uptimeNanoseconds
                detail.linkReadOrder = DispatchTime.now().uptimeNanoseconds
                observed.dependencies[blocker.pending.requirement] = detail
                progress = observed
                return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked, checks: [completedOther])
            }
            throw DuskError.observation
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.count == 1)
        try #require(evidence.observations.first?.prerequisites.last?.delivery?.item == "example/review#9")
        try #require(evidence.observations.first?.prerequisites.last?.evidence
                     == Check.Delivery.evidence(item: "example/review#9", head: AdmissionFixture.head,
                                                 merge: AdmissionFixture.tree))
        try #require(evidence.observations.first?.prerequisites.last?.issueID == "issue-22")
        try #require(evidence.interruptedIssues == nil)
        try #require(evidence.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.gap == .observation)
        try #require(local.selection.observation.prerequisites.first?.delivery?.item == "example/review#8")
        try #require(local.selection.observation.prerequisites.first?.evidence == blocker.verified.evidence)
        try #require(local.selection.observation.prerequisites.first?.issueID == "issue-22")
        try local.checkReceiptViews()
        local.time = 130
        local.supplyPrerequisites([blocker.verified])
        try local.refresh()
        try #require(local.selection.gap == nil)
        try #require(local.selection.observation.prerequisites.first?.delivery?.item == "example/review#8")
        try #require(local.selection.observation.prerequisites.first?.issueID == "issue-22")
        try local.checkReceiptViews()
        try local.changeInterruption(reply, recipients: [first.selection], reason: .identity)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func twoMatchingAliasesPreserveARetainedUnmappedIssue() throws {
        var local = try AdmissionFixture()
        local.supplyPrerequisites([])
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let key = "example/unmapped#22"
        let pending = Check.pendingDelivery(key, issueID: "unmapped-22",
                                            reason: "Missing verified project mapping.")
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: AdmissionFixture.item.requirements)
        local.time = 110
        let grant = try local.delegate([AdmissionFixture.item, alias], until: 111)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            read.prerequisites = [pending]
            return read
        })
        let proposal = try local.prepare(local.delegated(grant)).decide()
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 111 })
        else { throw DuskError.stale }
        let evidence = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && evidence.observations.count == 2)
        try #require(evidence.observations.allSatisfy { $0.target.number == 7 && $0.prerequisites == [pending] })
        let retained = try local.selection
        try #require(retained.revision == 2 && retained.observation.prerequisites == [pending])
        var omitted = pending
        omitted.issueID = nil
        local.time = 112
        local.supplyPrerequisites([omitted])
        try local.refresh()
        let afterOmission = try local.selection
        try #require(afterOmission.revision == 2 && afterOmission.observation.prerequisites == [pending])
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[key] = "unmapped-22"
            read.prerequisites = [pending]
            progress = listing
            return read
        })
        local.time = 115
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: key, outcome: .mergedDelivery,
                                delivery: "example/unmapped#23", head: AdmissionFixture.head)
        let attempt = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 2,
                                                               requirements: [proof])), issue: linked, at: 120)
        try #require(local.choiceEvidence(attempt).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test(arguments: [false, true])
    func recoveryKeepsTheCompletedListingIdentity(conflict: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        local.time = 108
        let peer = AdmissionFixture.pull(10)
        try local.select(peer)
        local.time = 124
        let grant = try local.delegate([AdmissionFixture.item, peer])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if candidate.item == peer.item {
                var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                partial.record(linked)
                partial.blockers[blocker.requirement] = conflict ? "other-23" : "issue-23"
                progress = partial
                throw DuskError.observation
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[blocker.requirement] = "issue-23"
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                checks: first.prerequisites + [blocker])
        })
        local.time = 125
        let held = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(held)
        try #require(held.kind == .refused && evidence.observations.count == 1)
        let reason: DuskError = conflict ? .identity : .observation
        try #require(local.selection.gap == reason && evidence.holds[first.selection.uuidString] == reason)
        try #require(local.selection.observation.prerequisites.last?.issueID == "issue-23")
        try local.checkReceiptViews()
        local.time = 130
        local.supplyPrerequisites(first.prerequisites + [blocker])
        try local.refresh()
        try #require(local.selection.gap == nil)
        try #require(local.selection.observation.prerequisites.last?.issueID == "issue-23")
        try local.checkReceiptViews()
    }
}

/// Compare retained writer facts with the receipt history used by both report views.
@Suite struct ReportingAdmissionRetainedHistories {
    @Test(arguments: [false, true])
    func aFailedLinkLookupCannotFinanceAnEarlierAmendment(beforeIssue: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            guard read.target.number == 8 else { return read }
            var listing = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        local.time = 115
        try #require(local.submit(.resume(local.expected)).kind == .committed)
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.pending.requirement] = "issue-23"
            partial.dependencies[blocker.pending.requirement] = .init(issueID: "issue-23", closed: false)
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let attempted = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                        requirements: [blocker.proof])))
        try #require(attempted.kind == .refused)
        try #require(local.selection.revision == 4)
        let target = try local.selection.target
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.pullReadOrder = DispatchTime.now().uptimeNanoseconds
            partial.pull = ((target.base.repository, target.base.name, target.base.branch, target.base.commit),
                            (target.head.repository, target.head.name, target.head.branch, target.head.commit),
                            target.state)
            partial.linkReadOrder = DispatchTime.now().uptimeNanoseconds
            if !beforeIssue { partial.record(linked) }
            progress = partial
            throw DuskError.observation
        })
        local.time = 125
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        let failed = try #require(local.choiceEvidence(repeated).interruptedIssues?[first.selection])
        let after = try local.selection
        try #require(failed.samePull(as: after))
        #expect(failed.issue == (beforeIssue ? nil : linked))
        try #require(failed.blockers.isEmpty && failed.dependencies.isEmpty)
        try #require(after.revision == 4 && after.gap == .observation)
        try local.checkReceiptViews(lossAt: 120)
        try local.replaceRefresh(.init(selection: first.selection, revision: 2,
                                       requirements: [blocker.proof]), at: #require(attempted.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func aStaleProofKeepsANominationFromEitherPeerListing(completedPeer: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 115
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 {
                return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                    checks: first.prerequisites)
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            progress = listing
            if !completedPeer { throw DuskError.observation }
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        let resume = try local.submit(.resume(local.expected))
        let resumeEvidence = try local.choiceEvidence(resume)
        let stored = try local.selection
        try #require(resume.kind == .committed && stored.revision == 2)
        try #require(stored.observation.prerequisites.last?.issueID == "issue-23")
        #expect(resumeEvidence.observations.count == (completedPeer ? 2 : 1))
        if completedPeer { try #require(resumeEvidence.nativeBlockers == nil) }
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [verified])
        let proposal = try local.prepare(.refresh(.init(selection: first.selection, revision: 2,
                                                         requirements: [proof]))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let reduced = try local.choiceEvidence(refused)
        let retained = try local.selection
        try #require(refused.kind == .refused && reduced.observations.count == 1 && retained.revision == 3)
        try #require(retained.observation.prerequisites.last?.delivery?.item == "example/review#11")
        try #require(retained.observation.prerequisites.last?.delivery?.head == nil)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try local.checkReceiptViews()
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 3,
                                       requirements: [other]), at: #require(followup.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func anInterruptedProofRetainsItsObjectAcrossAConcurrentRefusal(stale: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.pending.requirement] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
            detail.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
            detail.pullReadOrder = DispatchTime.now().uptimeNanoseconds
            detail.observedHead = AdmissionFixture.head
            detail.linkReadOrder = DispatchTime.now().uptimeNanoseconds
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(.refresh(.init(selection: first.selection, revision: 2,
                                                         requirements: [proof]))).decide()
        if stale { try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused) }
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { stale ? 125 : 120 })
        else { throw DuskError.stale }
        let evidence = try local.choiceEvidence(refused)
        let retained = try local.selection
        try #require(refused.kind == .refused && retained.revision == 3)
        try #require(evidence.observations.isEmpty && evidence.interruptedIssues?[first.selection] != nil)
        try #require(evidence.rechecked.contains(first.selection) == stale)
        #expect(evidence.selection == (stale ? nil : first.selection))
        try #require(retained.observation.prerequisites.last?.delivery?.item == "example/review#11")
        try #require(retained.observation.prerequisites.last?.delivery?.head == nil)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try local.checkReceiptViews()
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 3,
                                       requirements: [other]), at: #require(followup.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func aProofRequestMustNameTheDeliveryThatWasRead(staleCompleted: Bool) throws {
        var local = try AdmissionFixture()
        let blocker = AdmissionFixture.visitBlocker
        if staleCompleted {
            try local.admit()
        } else {
            local.repository = AdmissionFixture.reverseReader([])
            try local.register()
            try local.select(.init(item: "example/review#17", requirements: []))
            try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        }
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        local.time = 110
        if staleCompleted {
            local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        } else {
            local.repository = AdmissionFixture.reverseReader([blocker.pending])
        }
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let original = Refresh(selection: first.selection, revision: 2, requirements: [proof])
        let firstReply: Reply
        if staleCompleted {
            var verified = blocker.verified
            verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                      head: AdmissionFixture.head, merge: AdmissionFixture.tree)
            local.time = 120
            local.supplyPrerequisites(first.prerequisites + [verified])
            let proposal = try local.prepare(.refresh(original)).decide()
            try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
            guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 125 })
            else { throw DuskError.stale }
            firstReply = reduced
            let read = try #require(local.choiceEvidence(reduced).observations.first)
            try #require(read.prerequisites.last?.delivery?.item == "example/review#11")
        } else {
            let normal = AdmissionFixture.stub()
            local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.resolvedPull = ("pull-7", 7)
                partial.reverseReadOrder = DispatchTime.now().uptimeNanoseconds
                partial.record(linked)
                partial.blockers[blocker.pending.requirement] = "issue-23"
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
                partial.dependencies[blocker.pending.requirement] = detail
                progress = partial
                throw DuskError.observation
            })
            local.time = 120
            firstReply = try local.submit(.refresh(original))
            let detail = try #require(local.choiceEvidence(firstReply)
                .interruptedIssues?[first.selection]?.dependencies[blocker.pending.requirement])
            try #require(detail.delivery?.item == "example/review#11")
        }
        let retained = try local.selection
        try #require(firstReply.kind == .refused && retained.revision == 3)
        try #require(retained.observation.prerequisites.last?.delivery?.item == "example/review#11")
        local.time = 130
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try #require(followup.kind == .refused)
        try local.checkReceiptViews()
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 2,
                                       requirements: [other]), at: #require(firstReply.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func anOverwrittenAliasConflictCannotBecomeTheFinalHold(conflictingObject: Bool) throws {
        var local = try AdmissionFixture()
        let blocker = AdmissionFixture.amendment(22)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [blocker.proof])
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: [blocker.proof])
        local.supplyPrerequisites([blocker.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        var observed = blocker.verified
        observed.delivery = .init(item: "example/review#8",
                                  id: conflictingObject ? "other-pull-8" : "pull-8",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        let completed = observed
        local.time = 120
        let grant = try local.delegate([alias, direct])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            guard candidate.item == alias.item else { throw DuskError.observation }
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.pending.requirement] = "issue-22"
            var detail = ObservationProgress.Dependency(issueID: "issue-22", closed: true)
            detail.delivery = completed.delivery
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked, checks: [completed])
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.count == 1)
        try #require(evidence.observations.first?.prerequisites.first?.delivery?.id ==
                     (conflictingObject ? "other-pull-8" : "pull-8"))
        try #require(evidence.interruptedIssues == nil)
        try #require(evidence.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.gap == .observation)
        try #require(local.selection.observation.prerequisites.first?.delivery?.id == "pull-8")
        try local.checkReceiptViews()
        local.time = 130
        local.supplyPrerequisites([blocker.verified])
        try local.refresh()
        try #require(local.selection.gap == nil)
        try #require(local.selection.observation.prerequisites.first?.delivery?.id == "pull-8")
        try local.checkReceiptViews()
        try local.changeInterruption(reply, recipients: [first.selection], reason: .identity)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func conflictingReducedAliasesKeepTheFirstListedIssue(conflict: Bool) throws {
        var local = try AdmissionFixture()
        local.supplyPrerequisites([])
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let key = "example/unmapped#22"
        let pending = Check.pendingDelivery(key, issueID: "unmapped-22",
                                            reason: "Missing verified project mapping.")
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: AdmissionFixture.item.requirements)
        local.time = 110
        let grant = try local.delegate([AdmissionFixture.item, alias], until: 111)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            let id = conflict && candidate.item == alias.item ? "other-22" : "unmapped-22"
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[key] = id
            var check = pending
            check.issueID = id
            read.prerequisites = [check]
            progress = listing
            return read
        })
        let proposal = try local.prepare(local.delegated(grant)).decide()
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 111 })
        else { throw DuskError.stale }
        let evidence = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && evidence.observations.count == 2)
        try #require(evidence.observations.map { $0.prerequisites.first?.issueID } ==
                     ["unmapped-22", conflict ? "other-22" : "unmapped-22"])
        let held = try local.selection
        try #require(held.revision == 2 && held.observation.prerequisites == [pending])
        #expect(held.gap == (conflict ? .identity : nil))
        var omitted = pending
        omitted.issueID = nil
        local.time = 112
        local.supplyPrerequisites([omitted])
        try local.refresh()
        let afterOmission = try local.selection
        let revision = conflict ? 3 : 2
        try #require(afterOmission.revision == revision && afterOmission.gap == nil)
        try #require(afterOmission.observation.prerequisites == [pending])
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            var listing = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            listing.record(linked)
            listing.blockers[key] = "unmapped-22"
            read.prerequisites = [pending]
            progress = listing
            return read
        })
        local.time = 115
        try local.refresh()
        try #require(local.selection.revision == revision)
        let proof = Requirement(issue: key, outcome: .mergedDelivery,
                                delivery: "example/unmapped#23", head: AdmissionFixture.head)
        let attempt = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: revision,
                                                               requirements: [proof])), issue: linked, at: 120)
        try #require(local.choiceEvidence(attempt).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test(arguments: [false, true])
    func aDelegatedInterruptionRequiresItsRecipientHold(omitHold: Bool) throws {
        var local = try AdmissionFixture()
        let blocker = AdmissionFixture.amendment(22)
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [blocker.proof])
        local.supplyPrerequisites([blocker.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let otherProof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                     delivery: "example/review#9", head: AdmissionFixture.head)
        let alias = Candidate(item: AdmissionFixture.pairAlias.item,
                              pullRequest: AdmissionFixture.pairAlias.pullRequest,
                              requirements: [otherProof])
        local.time = 120
        let grant = try local.delegate([alias])
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            var detail = ObservationProgress.Dependency(issueID: "issue-22", closed: true)
            detail.delivery = .init(item: "example/review#9", id: "pull-9", head: nil)
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            throw DuskError.observation
        })
        local.time = 125
        let reply = try local.submit(local.delegated(grant))
        let evidence = try local.choiceEvidence(reply)
        try #require(reply.kind == .refused && evidence.observations.isEmpty)
        try #require(evidence.rechecked == [first.selection] && evidence.gap != nil)
        try #require(evidence.interruptedIssues?[first.selection] != nil)
        try #require(evidence.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.gap == .observation)
        try local.checkReceiptViews(lossAt: 125)
        local.time = 130
        local.supplyPrerequisites([blocker.verified])
        try local.refresh()
        try #require(local.selection.gap == nil)
        try local.checkReceiptViews()
        if omitHold {
            try local.changeInterruption(reply, recipients: [first.selection], reason: nil)
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        }
    }
}

/// Check the reasons a reader must retain across interrupted admission decisions.
@Suite struct ReportingAdmissionReasonControls {
    @Test func anUnrelatedInterruptedAliasLeavesTheConfirmedSelectionUnheld() throws {
        var local = try AdmissionFixture()
        let (reply, _) = try local.failedChoice(shared: false)
        let first = try local.task
        let evidence = try local.choiceEvidence(reply)
        try #require(evidence.holds[first.selection.uuidString] == nil)
        try #require(evidence.interruptedIssues?[first.selection] == nil)
        let snapshot = try local.capture(3720)
        #expect(try snapshot.selectionCheck(first).gap?.elapsed == 3590)
        #expect(snapshot.reportViews.choice == .fallback(includeJSON: true))
    }

    @Test func anIndependentResumeCannotLoseOnlyOneFailedRecipientsReason() throws {
        var local = try AdmissionFixture()
        let (first, second) = try local.admitPair()
        try local.submit(.pause)
        local.time = 125
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, candidate, _, _ in
            throw candidate.item == AdmissionFixture.item.item ? DuskError.unsafePath : DuskError.observation
        })
        let reply = try local.submit(.resume(local.expected))
        let evidence = try local.choiceEvidence(reply)
        try #require(evidence.observations.isEmpty)
        try #require(Set(evidence.rechecked) == [first.selection, second.selection])
        try #require(evidence.holds[first.selection.uuidString] == .unsafePath)
        try #require(evidence.holds[second.selection.uuidString] == .observation)
        let intact = try local.capture(3725)
        #expect(try intact.selectionCheck(first).gap?.elapsed == 3600)
        #expect(try intact.selectionCheck(second).gap?.elapsed == 3600)
        #expect(intact.reportViews.choice == .fallback(includeJSON: true))
        try local.removeHold(reply, recipient: first.selection, reason: .unsafePath)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3725) }
    }

    @Test(arguments: [0, 1], [false, true])
    func aRetryCannotEraseASharedFailedRecipientsHold(writes: Int, removePeer: Bool) throws {
        var local = try AdmissionFixture()
        let (reply, first, peer) = try local.sharedInterruption(writes: writes, shared: true)
        let removed = removePeer ? peer : first
        let evidence = try local.choiceEvidence(reply)
        try #require(evidence.holds[first.uuidString] == .observation)
        try #require(evidence.holds[peer.uuidString] == .observation)
        try #require(evidence.interruptedIssues?[first] != nil)
        try local.changeInterruption(reply, recipients: [removed], reason: nil)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
    }

    @Test(arguments: [0, 1])
    func anUnsharedFailureDoesNotHoldTheOtherSelection(writes: Int) throws {
        var local = try AdmissionFixture()
        let (reply, first, peer) = try local.sharedInterruption(writes: writes, shared: false)
        let evidence = try local.choiceEvidence(reply)
        try #require(evidence.holds[first.uuidString] == nil)
        try #require(evidence.holds[peer.uuidString] == .observation)
        try #require(evidence.interruptedIssues?[first] == nil)
        let snapshot = try local.capture(3720)
        #expect(try snapshot.selectionCheck(try local.task).gap?.elapsed == 3590)
        #expect(snapshot.reportViews.choice == .fallback(includeJSON: true))
        try local.changeInterruption(reply, recipients: [peer], reason: nil)
        #expect(throws: DuskError.incompatible) { _ = try local.capture(3720) }
    }

    @Test func aResolvedPeerCannotRewriteTheRequestedDelivery() throws {
        var local = try AdmissionFixture()
        local.repository = AdmissionFixture.reverseReader([])
        try local.register()
        try local.select(.init(item: "example/review#17", requirements: []))
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.repository = AdmissionFixture.reverseReader([blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let normal = AdmissionFixture.stub()
        func interrupted(_ number: Int) -> RepositoryClient {
            RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var partial = ObservationProgress(repository: 99, pullID: "pull-\(number)", number: number)
                partial.issue = linked
                partial.issueReadOrder = 10
                partial.resolvedPull = ("pull-\(number)", number)
                partial.reverseReadOrder = 5
                partial.blockers[blocker.pending.requirement] = "issue-23"
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
                detail.readOrder = 20
                detail.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
                partial.dependencies[blocker.pending.requirement] = detail
                progress = partial
                throw DuskError.observation
            })
        }
        local.time = 120
        local.repository = interrupted(10)
        let firstReply = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                         requirements: [proof])))
        try #require(firstReply.kind == .refused)
        try #require(local.selection.revision == 3)
        let firstRead = try #require(local.choiceEvidence(firstReply).interruptedIssues?[first.selection])
        try #require(firstRead.number == 10 && firstRead.dependencies[blocker.pending.requirement]?.delivery?.item == proof.delivery)
        local.time = 125
        local.repository = interrupted(7)
        let secondReply = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                          requirements: [proof])))
        try #require(secondReply.kind == .refused)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews(lossAt: 120)
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 2,
                                       requirements: [other]), at: #require(firstReply.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
    }

    @Test func aChangedBaseReadCannotRewriteItsProofRequest() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        let confirmed = verified
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.issue = linked
            partial.issueReadOrder = 10
            partial.blockers[blocker.pending.requirement] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
            detail.readOrder = 20
            detail.pullReadOrder = 30
            detail.linkReadOrder = 40
            detail.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
            detail.observedHead = AdmissionFixture.head
            detail.merge = AdmissionFixture.tree
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            return AdmissionFixture.receiptRead(read, changingBase: true, issue: linked,
                                                checks: first.prerequisites + [confirmed])
        })
        local.time = 120
        let refused = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                      requirements: [proof])))
        let saved = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && saved.observations.count == 1)
        try #require(saved.observations[0].target.base.commit != first.target.base.commit)
        try #require(saved.observations[0].prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.revision == 3)
        try #require(local.selection.gap == .identity)
        try #require(local.selection.observation.prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == nil)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try local.checkReceiptViews()
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 2,
                                       requirements: [other]), at: #require(refused.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        try #require(local.choiceEvidence(followup).interruptedIssues?[first.selection] != nil)
    }

    @Test func aReducedProofCannotChangeItsRecipient() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        local.time = 108
        try local.select(AdmissionFixture.pull(9))
        let peer = try #require(local.records.selections.last)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        local.time = 115
        let peerRefresh = try local.submit(.refresh(.init(selection: peer.id)))
        try #require(peerRefresh.kind == .committed)
        let peerAtTwo = try #require(local.records.selections.last)
        try #require(peerAtTwo.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [verified])
        let proposal = try local.prepare(.refresh(.init(selection: first.selection, revision: 2,
                                                        requirements: [proof]))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let reduced = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && reduced.selection == nil)
        try #require(reduced.observations.count == 1 && reduced.observations[0].target.number == 7)
        try #require(reduced.rechecked.contains(first.selection))
        try #require(local.selection.revision == 3)
        try #require(local.selection.observation.prerequisites.last?.delivery?.item == proof.delivery)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try local.checkReceiptViews()
        try local.replaceRefresh(.init(selection: peer.id, revision: peerAtTwo.revision,
                                       requirements: [proof]), at: #require(refused.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
        try #require(local.choiceEvidence(followup).interruptedIssues?[first.selection] != nil)
    }

    @Test(arguments: [false, true])
    func aCompletedPendingReadKeepsItsDeliveryNomination(verifyLater: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var pending = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                            reason: "The expected linked delivery is unverified.")
        pending.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
        let nominated = pending
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            var read = try normal.observe(project, candidate, all, &progress)
            read.prerequisites = first.prerequisites + [nominated]
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.issue = linked
            partial.issueReadOrder = 10
            partial.blockers[blocker.pending.requirement] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
            detail.readOrder = 20
            detail.pullReadOrder = 30
            detail.linkReadOrder = 40
            detail.delivery = nominated.delivery
            detail.observedHead = AdmissionFixture.head
            detail.merge = AdmissionFixture.tree
            detail.rejectedHead = AdmissionFixture.head
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            return read
        })
        local.time = 120
        let refused = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                      requirements: [proof])))
        let completed = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && completed.observations.count == 1)
        try #require(completed.observations[0].prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.revision == 3)
        try #require(local.selection.observation.prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == nil)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        if verifyLater {
            var verified = blocker.verified
            verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                      head: AdmissionFixture.head, merge: AdmissionFixture.tree)
            local.time = 135
            local.supplyPrerequisites(first.prerequisites + [verified])
            try #require(local.submit(.refresh(.init(selection: first.selection,
                                                      revision: local.selection.revision,
                                                      requirements: [proof]))).kind == .committed)
            try #require(local.selection.observation.prerequisites.last?.verified == true)
        }
        try local.checkReceiptViews()
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 3,
                                       requirements: [other]), at: #require(followup.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func aLaterVerificationCannotRewriteAStalePendingRequest(verifyLater: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [verified])
        let proposal = try local.prepare(.refresh(.init(selection: first.selection, revision: 2,
                                                        requirements: [proof]))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let reduced = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && reduced.observations.count == 1)
        try #require(local.selection.revision == 3)
        try #require(local.selection.observation.prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == nil)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        if verifyLater {
            local.time = 135
            local.supplyPrerequisites(first.prerequisites + [verified])
            try #require(local.submit(.refresh(.init(selection: first.selection,
                                                      revision: local.selection.revision,
                                                      requirements: [proof]))).kind == .committed)
            try #require(local.selection.observation.prerequisites.last?.verified == true)
        }
        try local.checkReceiptViews()
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 3,
                                       requirements: [other]), at: #require(followup.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func anUnmaskedPeerNominationSurvivesLaterVerification(verifyLater: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 {
                var direct = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                direct.record(linked)
                progress = direct
                return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                    checks: first.prerequisites)
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            listing.listingReadOrder = DispatchTime.now().uptimeNanoseconds
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        local.time = 115
        let resume = try local.submit(.resume(local.expected))
        let peerRead = try local.choiceEvidence(resume)
        try #require(resume.kind == .committed && peerRead.observations.count == 2)
        try #require(peerRead.nativeBlockers == nil)
        try #require(peerRead.observations.contains(where: { $0.target.number == 8
            && $0.prerequisites.last?.issueID == "issue-23" }))
        let confirmation = try #require(peerRead.confirmations?[first.selection])
        let samples = try #require(confirmation.samples)
        try #require(samples.count == 2 && samples[0].order < samples[1].order)
        try #require(#require(confirmation.fetchStarted) <= samples[0].order)
        try #require(confirmation.issue == samples[0].order && confirmation.fingerprint == samples[1].order)
        try #require(local.selection.revision == 2)
        try #require(local.selection.observation.prerequisites.last?.issueID == "issue-23")
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [verified])
        let proposal = try local.prepare(.refresh(.init(selection: first.selection, revision: 2,
                                                        requirements: [proof]))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let reduced = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && reduced.observations.count == 1)
        try #require(local.selection.revision == 3)
        try #require(local.selection.observation.prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == nil)
        let followup = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                requirements: [proof])), issue: linked, at: 130)
        try #require(local.choiceEvidence(followup).interruptedIssues?[first.selection] != nil)
        var completion: Reply?
        if verifyLater {
            local.time = 135
            local.supplyPrerequisites(first.prerequisites + [verified])
            let verifiedReply = try local.submit(.refresh(.init(selection: first.selection,
                                                                 revision: local.selection.revision,
                                                                 requirements: [proof])))
            try #require(verifiedReply.kind == .committed)
            completion = verifiedReply
            let final = try local.selection
            try #require(final.revision == 5)
            try #require(final.observation.prerequisites.last?.verified == true && final.gap == nil)
            try #require(final.observation.prerequisites.last?.delivery?.item == proof.delivery)
        }
        try local.checkReceiptViews()
        if let completion {
            let original = try local.receiptCommand(completion)
            let ordinary = Change.refresh(.init(selection: first.selection))
            try local.replaceReceiptCommand(completion, with: ordinary)
            let decoded = try Wire.encode(local.receiptCommand(completion))
            let expected = try Wire.encode(ordinary)
            try #require(decoded == expected)
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
            try local.replaceReceiptCommand(completion, with: original)
            try local.checkReceiptViews()
        }
        let other = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#12", head: AdmissionFixture.head)
        try local.replaceRefresh(.init(selection: first.selection, revision: 3,
                                       requirements: [other]), at: #require(followup.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func repeatedReadsOfAnAcceptedBlockerDoNotAdvanceTheSelection(detailFirst: Bool) throws {
        var local = try AdmissionFixture()
        let accepted = AdmissionFixture.amendment(22)
        let added = AdmissionFixture.visitBlocker
        let direct = Candidate(item: AdmissionFixture.item.item, requirements: [accepted.proof])
        local.supplyPrerequisites([accepted.verified])
        try local.register()
        try local.select(direct)
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let checks = try local.selection.observation.prerequisites
        let normal = AdmissionFixture.stub()
        func failure(withDetail: Bool) -> RepositoryClient {
            RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.issue = linked
                partial.issueReadOrder = 10
                if withDetail {
                    partial.blockers[accepted.pending.requirement] = "issue-22"
                    var detail = ObservationProgress.Dependency(issueID: "issue-22", closed: true)
                    detail.readOrder = 20
                    detail.pullReadOrder = 30
                    detail.failedItem = "example/review#8"
                    detail.rejectedHead = AdmissionFixture.head
                    partial.dependencies[accepted.pending.requirement] = detail
                }
                progress = partial
                throw DuskError.observation
            })
        }
        local.time = 110
        local.repository = failure(withDetail: detailFirst)
        let earlier = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(earlier.kind == .refused)
        try #require(local.selection.revision == 2)
        local.time = 115
        local.repository = failure(withDetail: !detailFirst)
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(repeated.kind == .refused)
        try #require(local.selection.revision == 2)
        try #require(local.selection.observation.prerequisites == checks)
        local.time = 118
        local.supplyPrerequisites(checks + [added.pending])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let attempted = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                 requirements: [added.proof])), issue: linked, at: 120)
        try #require(local.selection.revision == 4)
        try #require(local.selection.gap == .observation)
        try #require(local.choiceEvidence(attempted).interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews(lossAt: 120)
    }

    @Test(arguments: [false, true])
    func aShallowerRepeatedFailureCannotFinanceAnEarlierProof(laterIdentifiesPull: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            guard read.target.number == 8 else {
                var direct = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                direct.record(linked)
                progress = direct
                return read
            }
            var listing = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
            listing.record(linked)
            listing.blockers[blocker.pending.requirement] = "issue-23"
            listing.listingReadOrder = DispatchTime.now().uptimeNanoseconds
            progress = listing
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [blocker.pending])
        })
        local.time = 115
        let resumed = try local.submit(.resume(local.expected))
        try #require(resumed.kind == .committed)
        let confirmation = try #require(local.choiceEvidence(resumed).confirmations?[first.selection])
        let samples = try #require(confirmation.samples)
        try #require(samples.count == 2 && samples[0].order < samples[1].order)
        try #require(#require(confirmation.fetchStarted) <= samples[0].order)
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        local.time = 120
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, _ in
            throw DuskError.observation
        })
        let attempted = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                        requirements: [proof])))
        try #require(attempted.kind == .refused)
        try #require(local.selection.revision == 4)
        let target = try local.selection.target
        local.time = 125
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            if laterIdentifiesPull {
                var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                partial.pullReadOrder = 10
                partial.pull = ((target.base.repository, target.base.name, target.base.branch, target.base.commit),
                                (target.head.repository, target.head.name, target.head.branch, target.head.commit),
                                target.state)
                partial.linkReadOrder = 20
                progress = partial
            }
            throw DuskError.observation
        })
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        let after = try local.selection
        try #require(repeated.kind == .refused && after.revision == 4 && after.gap == .observation)
        let evidence = try local.choiceEvidence(repeated)
        #expect(evidence.interruptedIssues?[first.selection]?.issue == nil)
        try local.checkReceiptViews(lossAt: 120)
        try local.replaceRefresh(.init(selection: first.selection, revision: 2,
                                       requirements: [proof]), at: #require(attempted.revision))
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
    }
}

@Suite struct ReportingAdmissionRequestBoundaries {
    @Test func anEmptyFailedResumeCannotFinanceAnEarlierProof() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let peer = try #require(local.records.selections.first { $0.target.number == 8 })
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.record(linked)
            if read.target.number == 8 { sample.blockers[blocker.pending.requirement] = "issue-23" }
            progress = sample
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + (read.target.number == 8 ? [blocker.pending] : []))
        })
        local.time = 115
        let listing = try local.submit(.resume(local.expected))
        let listed = try local.choiceEvidence(listing)
        try #require(listing.kind == .committed && listed.observations.count == 2)
        try #require(listed.nativeBlockers == nil)
        try #require(local.selection.revision == 2)
        let samples = try #require(listed.confirmations?[first.selection]?.samples)
        try #require(samples.count == 2 && samples[0].order < samples[1].order)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let failed = RepositoryClient(register: normal.register, observe: { _, _, _, _ in
            throw DuskError.observation
        })
        local.time = 120
        local.repository = failed
        let attempted = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                        requirements: [proof])))
        let firstFailure = try local.choiceEvidence(attempted)
        try #require(attempted.kind == .refused)
        try #require(firstFailure.interruptedIssues?[first.selection] == nil)
        try #require(local.selection.revision == 4)
        try #require(local.selection.gap == .observation)
        local.time = 125
        local.missSelections([7, 8])
        let resumed = try local.submit(.resume(local.expected))
        let secondFailure = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && secondFailure.rechecked.contains(first.selection))
        try #require(secondFailure.rechecked.contains(peer.id))
        try #require(secondFailure.interruptedIssues?[first.selection] == nil)
        try #require(secondFailure.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews(lossAt: 120)
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [proof]))
        try local.replaceReceiptCommand(attempted, with: changed)
        let stored = try Wire.encode(local.receiptCommand(attempted))
        let expectedCommand = try Wire.encode(changed)
        try #require(stored == expectedCommand)
        try #require(local.choiceEvidence(attempted).observations == firstFailure.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
    }

    @Test func aSuccessfulPeerCannotFinanceAnotherSelectionRevision() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        try local.select(AdmissionFixture.pull(8))
        let peer = try #require(local.records.selections.first { $0.target.number == 8 })
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.record(linked)
            if read.target.number == 8 { sample.blockers[blocker.pending.requirement] = "issue-23" }
            progress = sample
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + (read.target.number == 8 ? [blocker.pending] : []))
        })
        local.time = 115
        let listing = try local.submit(.resume(local.expected))
        let listed = try local.choiceEvidence(listing)
        try #require(listing.kind == .committed && listed.observations.count == 2)
        try #require(listed.nativeBlockers == nil)
        try #require(local.selection.revision == 2)
        let samples = try #require(listed.confirmations?[first.selection]?.samples)
        try #require(samples.count == 2 && samples[0].order < samples[1].order)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let failed = RepositoryClient(register: normal.register, observe: { _, _, _, _ in
            throw DuskError.observation
        })
        local.time = 120
        local.repository = failed
        let attempted = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                        requirements: [proof])))
        let firstFailure = try local.choiceEvidence(attempted)
        try #require(attempted.kind == .refused)
        try #require(firstFailure.interruptedIssues?[first.selection] == nil)
        try #require(local.selection.revision == 4)
        try #require(local.selection.gap == .observation)
        local.time = 125
        local.missSelections([7])
        let resumed = try local.submit(.resume(local.expected))
        let secondFailure = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && secondFailure.rechecked.contains(first.selection))
        try #require(secondFailure.rechecked.contains(peer.id))
        try #require(secondFailure.observations.count == 1)
        try #require(secondFailure.observations[0].target.number == 8)
        try #require(secondFailure.confirmations?[peer.id]?.fetchStarted != nil)
        try #require(secondFailure.interruptedIssues?[first.selection] == nil)
        try #require(secondFailure.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews(lossAt: 120)
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [proof]))
        try local.replaceReceiptCommand(attempted, with: changed)
        let stored = try Wire.encode(local.receiptCommand(attempted))
        let expectedCommand = try Wire.encode(changed)
        try #require(stored == expectedCommand)
        try #require(local.choiceEvidence(attempted).observations == firstFailure.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
    }

    @Test func anUnchangedResumeFailureCannotSupplyAProofRevision() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        let linked = try #require(local.selection.observation.issue)
        local.time = 108
        try local.select(AdmissionFixture.pull(9))
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let attempted = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                                 requirements: [proof])), issue: linked, at: 120)
        try #require(attempted.kind == .refused)
        try #require(local.selection.revision == 4)
        try #require(local.selection.gap == .observation)
        local.time = 125
        local.missSelections([7, 9])
        let resumed = try local.submit(.resume(local.expected))
        let saved = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed)
        try #require(saved.rechecked.contains(first.selection))
        try #require(saved.holds[first.selection.uuidString] == .observation)
        try #require(saved.interruptedIssues?[first.selection] == nil)
        try #require(local.selection.revision == 4)
        try #require(local.selection.gap == .observation)
        try local.checkReceiptViews(lossAt: 120)
        let original = try local.choiceEvidence(attempted)
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [proof]))
        try local.replaceReceiptCommand(attempted, with: changed)
        let stored = try Wire.encode(local.receiptCommand(attempted))
        let expectedCommand = try Wire.encode(changed)
        try #require(stored == expectedCommand)
        try #require(local.choiceEvidence(attempted).observations == original.observations)
        try #require(local.choiceEvidence(attempted).holds == original.holds)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
    }

    @Test func aHeadlessNominationNeedsAProofCommandBeforeVerification() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        let linked = try #require(local.selection.observation.issue)
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let proof = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                delivery: "example/review#11", head: AdmissionFixture.head)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.pending.requirement] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
            detail.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let refused = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                      requirements: [proof])))
        try #require(refused.kind == .refused)
        try #require(local.selection.revision == 3)
        try #require(local.selection.observation.prerequisites.last?.delivery?.item == proof.delivery)
        try #require(local.selection.observation.prerequisites.last?.delivery?.head == nil)
        _ = try local.interruptReceipt(.refresh(.init(selection: first.selection, revision: 3,
                                                     requirements: [proof])), issue: linked, at: 125)
        var verified = blocker.verified
        verified.delivery = .init(item: "example/review#11", id: "pull-11",
                                  head: AdmissionFixture.head, merge: AdmissionFixture.tree)
        local.time = 135
        local.supplyPrerequisites(first.prerequisites + [verified])
        let revision = try local.selection.revision
        let completion = try local.submit(.refresh(.init(selection: first.selection, revision: revision,
                                                        requirements: [proof])))
        let completed = try local.choiceEvidence(completion)
        try #require(completion.kind == .committed)
        try #require(local.selection.observation.prerequisites.last?.verified == true)
        try #require(completed.observations.count == 1)
        try local.checkReceiptViews()
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(repeated.kind == .committed)
        try local.checkReceiptViews()
        let changed = Change.refresh(.init(selection: first.selection))
        try local.replaceReceiptCommand(completion, with: changed)
        let stored = try Wire.encode(local.receiptCommand(completion))
        let expectedCommand = try Wire.encode(changed)
        try #require(stored == expectedCommand)
        try #require(local.choiceEvidence(completion).observations == completed.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test(arguments: [false, true])
    func aStaleDetailFailureKeepsOnlyItsRetainedEffect(advanceSelection: Bool) throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let listed = AdmissionFixture.visitBlocker.pending
        let independent = AdmissionFixture.amendment(24).pending
        local.time = 115
        let grant = try local.delegate([AdmissionFixture.item], until: 500)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[listed.requirement] = "issue-23"
            partial.failedDetails[listed.requirement] = (issueID: "issue-23",
                                                         order: DispatchTime.now().uptimeNanoseconds)
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(local.delegated(grant)).decide()
        if advanceSelection {
            local.time = 125
            local.supplyPrerequisites(first.prerequisites + [independent])
            try local.refresh()
            try #require(local.selection.revision == 2)
        } else {
            try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
            try #require(local.selection.revision == 1)
        }
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && saved.rechecked.contains(first.selection))
        try #require(saved.interruptedIssues?[first.selection]?.blockers[listed.requirement] == "issue-23")
        try #require(local.selection.observation.prerequisites.contains { $0.requirement == listed.requirement })
        if advanceSelection {
            try #require(local.selection.observation.prerequisites.contains { $0.requirement == independent.requirement })
            try #require(saved.holds[first.selection.uuidString] == nil)
            #expect(throws: Never.self, "A stale reduced listing retains the pending issue without a hold") {
                try local.checkReceiptViews()
            }
            try local.loseSelection(at: 140)
            try #require(local.selection.gap == .observation)
            #expect(throws: Never.self, "A later loss cannot invalidate the earlier reduced listing") {
                try local.checkReceiptViews(lossAt: 140)
            }
            let proof = AdmissionFixture.visitBlocker
            var checks = try local.selection.observation.prerequisites
            let slot = try #require(checks.firstIndex { $0.requirement == listed.requirement })
            checks[slot] = proof.verified
            local.time = 145
            local.supplyPrerequisites(checks)
            let current = try local.selection.revision
            let restored = try local.submit(.refresh(.init(selection: first.selection, revision: current,
                                                           requirements: [proof.proof])))
            try #require(restored.kind == .committed)
            try #require(local.selection.observation.prerequisites[slot].verified)
            #expect(throws: Never.self, "A proved blocker can recover after the later loss") {
                try local.checkReceiptViews()
            }
        } else {
            try #require(saved.holds[first.selection.uuidString] == .observation)
            try local.checkReceiptViews(lossAt: 120)
            try local.removeHold(refused, recipient: first.selection, reason: .observation)
            #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
        }
    }

    @Test func aCompletedForeignPullCannotNominateTheSelectedPull() throws {
        var local = try AdmissionFixture()
        local.repository = AdmissionFixture.reverseReader([])
        try local.register()
        try local.select(.init(item: "example/review#17", requirements: []))
        try #require(local.submit(.admit(local.allowAdmission())).kind == .committed)
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.repository = AdmissionFixture.reverseReader([blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let original = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                   delivery: "example/review#11", head: AdmissionFixture.head)
        var nominated = blocker.pending
        nominated.delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
        let returned = nominated
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, _, all, progress in
            var read = try normal.observe(project, AdmissionFixture.pull(10), all, &progress)
            var partial = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
            partial.resolvedPull = ("pull-10", 10)
            partial.reverseReadOrder = DispatchTime.now().uptimeNanoseconds
            partial.record(linked)
            partial.blockers[blocker.pending.requirement] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true)
            detail.delivery = returned.delivery
            partial.dependencies[blocker.pending.requirement] = detail
            progress = partial
            read = AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + [returned])
            return read
        })
        local.time = 120
        let refused = try local.submit(.refresh(.init(selection: first.selection, revision: 2,
                                                      requirements: [original])))
        let completed = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && completed.observations.count == 1)
        try #require(completed.observations[0].target.number == 10)
        try #require(local.selection.revision == 3)
        try #require(local.selection.gap == .identity)
        let replacement = Requirement(issue: blocker.pending.requirement, outcome: .mergedDelivery,
                                      delivery: "example/review#12", head: AdmissionFixture.head)
        local.time = 125
        local.repository = AdmissionFixture.reverseReader([blocker.pending])
        let next = try local.submit(.refresh(.init(selection: first.selection, revision: 3,
                                                   requirements: [replacement])))
        try #require(next.kind == .refused)
        let submitted = try Wire.encode(local.receiptCommand(next))
        let expectedRequest = try Wire.encode(Change.refresh(.init(selection: first.selection,
                                                                   revision: 3, requirements: [replacement])))
        try #require(submitted == expectedRequest)
        try #require(local.choiceEvidence(next).interruptedIssues?[first.selection] == nil)
        try #require(local.choiceEvidence(next).observations.first?.target.number == 7)
        try #require(local.selection.observation.prerequisites.last?.delivery == nil)
        #expect(throws: Never.self, "A completed foreign pull cannot nominate the selected pull") {
            try local.checkReceiptViews()
        }
    }

    @Test func anUnlinkedExplicitRefreshKeepsItsRecipient() throws {
        var local = try AdmissionFixture()
        let normal = AdmissionFixture.stub()
        func unlinked(_ changeBase: Bool) -> RepositoryClient {
            RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
                let read = try normal.observe(project, candidate, all, &progress)
                let target = read.target
                let base = changeBase && target.number == 7
                    ? PullSide(repository: target.repository, name: AdmissionFixture.name,
                               branch: target.base.branch, commit: String(repeating: "c", count: 64),
                               tree: AdmissionFixture.tree)
                    : target.base
                let changed = Target(repository: target.repository, pullID: target.pullID,
                                     number: target.number, base: base, head: target.head,
                                     checkout: target.checkout, issueID: nil, state: target.state)
                return ReviewObservation(target: changed, created: read.created,
                                         issue: nil, prerequisites: read.prerequisites)
            })
        }
        local.repository = unlinked(false)
        try local.admit()
        let first = try local.task
        local.time = 110
        try local.select(AdmissionFixture.pull(9))
        let peer = try #require(local.records.selections.first { $0.target.number == 9 })
        try #require(local.selection.observation.issue == nil)
        try #require(peer.observation.issue == nil)
        local.repository = unlinked(true)
        local.time = 120
        let proposal = try local.prepare(.refresh(.init(selection: first.selection))).decide()
        try #require(local.submit(.revoke(.init(grant: UUID()))).kind == .refused)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 125 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused && saved.selection == nil)
        try #require(saved.observations.count == 1 && saved.observations[0].target.number == 7)
        try #require(local.selection.gap == .identity)
        try local.checkReceiptViews()
        let changed = Change.refresh(.init(selection: peer.id))
        try local.replaceReceiptCommand(refused, with: changed)
        let stored = try Wire.encode(local.receiptCommand(refused))
        let expectedCommand = try Wire.encode(changed)
        try #require(stored == expectedCommand)
        try #require(local.choiceEvidence(refused).observations == saved.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }
}

@Suite struct ReportingAdmissionProofInputs {
    @Test func aNewVerifiedBlockerNeedsItsOwnProofTerms() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let first = AdmissionFixture.amendment(23)
        let second = AdmissionFixture.amendment(24)
        local.time = 110
        local.supplyPrerequisites(task.prerequisites + [first.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let unsolicited = Check(requirement: second.verified.requirement, result: second.verified.result,
                                verified: true,
                                evidence: Check.Delivery.evidence(item: "example/review#9",
                                                                  head: AdmissionFixture.head,
                                                                  merge: AdmissionFixture.tree),
                                next: second.verified.next, outcome: second.verified.outcome,
                                issueID: second.verified.issueID,
                                delivery: .init(item: "example/review#9", id: "pull-9",
                                                head: AdmissionFixture.head, merge: AdmissionFixture.tree),
                                proofReadOrder: second.verified.proofReadOrder)
        local.time = 120
        local.supplyPrerequisites(task.prerequisites + [first.verified, unsolicited])
        let request = Refresh(selection: task.selection, revision: 2, requirements: [first.proof])
        let result = try local.submit(.refresh(request))
        let saved = try local.choiceEvidence(result)
        try #require(result.kind == .committed && saved.observations.count == 1)
        try #require(saved.observations[0].prerequisites.contains {
            $0.requirement == first.pending.requirement && $0.verified
        })
        try #require(saved.observations[0].prerequisites.contains {
            $0.requirement == second.pending.requirement && $0.verified
        })
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == second.pending.requirement && $0.verified
        })
        let stored = try Wire.encode(local.receiptCommand(result))
        let expected = try Wire.encode(Change.refresh(request))
        try #require(stored == expected)
        // This injected success has no native proof for the additional key.
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func anUnlistedKeyCannotReplaceAnInterruptedProof() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let task = try local.task
        let linked = try #require(local.selection.observation.issue)
        let first = AdmissionFixture.amendment(23)
        let second = AdmissionFixture.amendment(24)
        local.time = 110
        local.supplyPrerequisites(task.prerequisites + [first.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let original = Refresh(selection: task.selection, revision: 2, requirements: [first.proof])
        let attempted = try local.interruptReceipt(.refresh(original), issue: linked, at: 120)
        let evidence = try local.choiceEvidence(attempted)
        try #require(attempted.kind == .refused)
        try #require(evidence.interruptedIssues?[task.selection] != nil)
        try #require(local.selection.observation.prerequisites.allSatisfy { $0.requirement != second.pending.requirement })
        try local.checkReceiptViews(lossAt: 120)
        let changed = Change.refresh(.init(selection: task.selection, revision: 2,
                                           requirements: [second.proof]))
        try local.replaceReceiptCommand(attempted, with: changed)
        let stored = try Wire.encode(local.receiptCommand(attempted))
        let expected = try Wire.encode(changed)
        try #require(stored == expected)
        try #require(local.choiceEvidence(attempted).observations == evidence.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 120) }
    }
}

@Suite struct ReportingAdmissionHistoricalBoundaries {
    @Test func aNewerAdmissionAssessmentCanSupersedeAnInterruptedListing() throws {
        var local = try AdmissionFixture()
        try local.register()
        try local.select()
        let first = try local.selection
        let linked = try #require(first.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        let grant = try local.delegate([AdmissionFixture.item], until: 500)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.requirement] = "issue-23"
            partial.failedDetails[blocker.requirement] = (issueID: "issue-23",
                                                          order: try #require(partial.issueReadOrder))
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(local.delegated(grant)).decide()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.record(try #require(read.issue))
            progress = sample
            return read
        })
        local.time = 125
        let admission = try local.submit(.admit(local.allowAdmission()))
        try #require(admission.kind == .committed)
        guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(reduced)
        try #require(reduced.kind == .refused && saved.rechecked.contains(first.id))
        try #require(saved.interruptedIssues?[first.id]?.blockers[blocker.requirement] == "issue-23")
        try #require(saved.holds[first.id.uuidString] == nil)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == blocker.requirement && !$0.verified
        })
        try local.checkReceiptViews()
    }

    @Test func aCompletedPeerCanAdvanceBeforeAnInterruptedListingCommits() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let listed = AdmissionFixture.visitBlocker.pending
        let independent = AdmissionFixture.amendment(24).pending
        local.time = 115
        try local.select(AdmissionFixture.pull(8))
        let grant = try local.delegate([AdmissionFixture.item], until: 500)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[listed.requirement] = "issue-23"
            partial.failedDetails[listed.requirement] = (issueID: "issue-23",
                                                         order: try #require(partial.issueReadOrder))
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(local.delegated(grant)).decide()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            let peer = read.target.number == 8
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.record(linked)
            if peer { sample.blockers[independent.requirement] = "issue-24" }
            progress = sample
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + (peer ? [independent] : []))
        })
        local.time = 125
        let resumed = try local.submit(.resume(local.expected))
        let peerRead = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && peerRead.observations.count == 2)
        try #require(peerRead.nativeBlockers == nil)
        try #require(local.selection.revision == 2)
        guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(reduced)
        try #require(reduced.kind == .refused && saved.interruptedIssues?[first.selection] != nil)
        try #require(saved.holds[first.selection.uuidString] == nil)
        let retained = try local.selection.observation.prerequisites
        try #require(retained.contains { $0.requirement == listed.requirement && !$0.verified })
        try #require(retained.contains { $0.requirement == independent.requirement && !$0.verified })
        try local.checkReceiptViews()
    }

    @Test func aPreadmissionPeerAdvanceCanSupersedeAnInterruptedListing() throws {
        var local = try AdmissionFixture()
        try local.register()
        try local.select()
        let first = try local.selection
        let linked = try #require(first.observation.issue)
        let listed = AdmissionFixture.visitBlocker.pending
        let independent = AdmissionFixture.amendment(24).pending
        local.time = 115
        let normal = AdmissionFixture.stub()
        local.repository = normal
        try local.select(AdmissionFixture.pull(8))
        let grant = try local.delegate([AdmissionFixture.item], until: 500)
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.issue = linked
            partial.issueReadOrder = 110
            partial.blockers[listed.requirement] = "issue-23"
            partial.failedDetails[listed.requirement] = (issueID: "issue-23", order: 111)
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(local.delegated(grant)).decide()
        local.repository = normal
        local.time = 121
        let admission = try local.allowAdmission()
        try #require(local.submit(.admit(admission)).kind == .committed)
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            let peer = read.target.number == 8
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.issue = linked
            sample.issueReadOrder = peer ? 121 : 120
            if peer { sample.blockers[independent.requirement] = "issue-24" }
            progress = sample
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.observation.prerequisites + (peer ? [independent] : []))
        })
        local.time = 125
        let resumed = try local.submit(.resume(local.expected))
        let peerRead = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && peerRead.observations.count == 2)
        try #require(peerRead.nativeBlockers == nil)
        try #require(local.selection.revision == 2)
        guard case .recorded(let reduced, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(reduced)
        try #require(reduced.kind == .refused && saved.interruptedIssues?[first.id] != nil)
        try #require(saved.holds[first.id.uuidString] == nil)
        let retained = try local.selection.observation.prerequisites
        try #require(retained.contains { $0.requirement == listed.requirement && !$0.verified })
        try #require(retained.contains { $0.requirement == independent.requirement && !$0.verified })
        try local.checkReceiptViews()
    }

    @Test func aReducedListingMustPreserveAnInterveningLoss() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker.pending
        local.time = 115
        let grant = try local.delegate([AdmissionFixture.item], until: 500)
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(linked)
            partial.blockers[blocker.requirement] = "issue-23"
            partial.failedDetails[blocker.requirement] = (issueID: "issue-23",
                                                          order: try #require(partial.issueReadOrder))
            progress = partial
            throw DuskError.observation
        })
        local.time = 120
        let proposal = try local.prepare(local.delegated(grant)).decide()
        try local.loseSelection(at: 125)
        try #require(local.selection.gap == .observation)
        guard case .recorded(let refused, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(refused)
        try #require(refused.kind == .refused)
        try #require(saved.rechecked.contains(first.selection))
        try #require(saved.interruptedIssues?[first.selection]?.blockers[blocker.requirement] == "issue-23")
        try #require(saved.holds[first.selection.uuidString] == .observation)
        try #require(local.selection.gap == .observation)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == blocker.requirement && $0.issueID == "issue-23" && !$0.verified
        })
        try local.checkReceiptViews(lossAt: 125)
        try local.removeHold(refused, recipient: first.selection, reason: .observation)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews(lossAt: 125) }
    }

    @Test func aDelayedProofNeedsTermsFromItsOwnDiscovery() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        let next = AdmissionFixture.amendment(24).pending
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [blocker.verified, next])
        let original = Refresh(selection: first.selection, revision: 2, requirements: [blocker.proof])
        let proposal = try local.prepare(.refresh(original)).decide()
        local.time = 125
        local.supplyPrerequisites(first.prerequisites + [blocker.verified])
        let competing = try local.submit(.refresh(original))
        try #require(competing.kind == .committed)
        try #require(local.selection.revision == 3)
        guard case .recorded(let delayed, _) = try local.portfolio.commit(proposal, now: { 130 })
        else { throw DuskError.stale }
        let saved = try local.choiceEvidence(delayed)
        try #require(delayed.kind == .refused && saved.observations.count == 1)
        try #require(saved.observations[0].prerequisites.contains {
            $0.requirement == next.requirement && !$0.verified
        })
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == next.requirement && !$0.verified
        })
        try local.checkReceiptViews()
        let altered = Change.refresh(.init(selection: first.selection))
        try local.replaceReceiptCommand(delayed, with: altered)
        try #require(try Wire.encode(local.receiptCommand(delayed)) == Wire.encode(altered))
        try #require(local.choiceEvidence(delayed).observations == saved.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func aHeadlessBlockerCannotVerifyThroughResume() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [blocker.verified])
        let resumed = try local.submit(.resume(local.expected))
        let saved = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && saved.observations.count == 1)
        try #require(saved.observations[0].prerequisites.last?.verified == true)
        try #require(local.selection.observation.prerequisites.last?.verified == true)
        // The scripted observation stores a proof the native observer could not obtain without terms.
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func anInstalledProofSurvivesAStandingCapacityHold() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let existing = first.prerequisites + (101..<(101 + 31 - first.prerequisites.count)).map {
            Check.pendingDelivery("example/review#\($0)", issueID: "issue-\($0)",
                                  reason: "Blocking issue is open.")
        }
        local.time = 110
        local.supplyPrerequisites(existing)
        try local.refresh()
        let limited = try local.resumeWithRelatedBlockers(existing, direct: true, lastSlot: true)
        try #require(limited.kind == .committed)
        try #require(local.selection.gap == .prerequisiteLimit)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == AdmissionFixture.visitBlocker.pending.requirement && !$0.verified
        })
        try local.checkReceiptViews()
        let proof = AdmissionFixture.visitBlocker
        let before = try local.selection
        var checks = before.observation.prerequisites
        let slot = try #require(checks.firstIndex { $0.requirement == proof.pending.requirement })
        checks[slot] = proof.verified
        local.time = 120
        local.supplyPrerequisites(checks)
        let amended = try local.submit(.refresh(.init(selection: first.selection,
                                                       revision: before.revision,
                                                       requirements: [proof.proof])))
        let amendmentEvidence = try local.choiceEvidence(amended)
        try #require(amended.kind == .refused)
        try #require(amendmentEvidence.observations.count == 1)
        try #require(local.selection.gap == .prerequisiteLimit)
        try #require(local.selection.observation.prerequisites[slot].verified)
        #expect(throws: Never.self, "The held proof must remain reportable") {
            try local.checkReceiptViews()
        }
        local.time = 125
        let repeated = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(repeated.kind == .refused)
        try #require(local.selection.gap == .prerequisiteLimit)
        try #require(local.selection.observation.prerequisites[slot].verified)
        #expect(throws: Never.self, "The ordinary recheck must retain the held proof") {
            try local.checkReceiptViews()
        }
    }

    @Test func aPeerListedBlockerDoesNotGainARevisionFromAnUnchangedResume() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 108
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            let peer = read.target.number == 8
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.record(linked)
            if peer { sample.blockers[blocker.pending.requirement] = "issue-23" }
            progress = sample
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + (peer ? [blocker.pending] : []))
        })
        local.time = 115
        let listing = try local.submit(.resume(local.expected))
        let listed = try local.choiceEvidence(listing)
        try #require(listing.kind == .committed && listed.observations.count == 2)
        try #require(listed.nativeBlockers == nil)
        try #require(local.selection.revision == 2)
        let samples = try #require(listed.confirmations?[first.selection]?.samples)
        try #require(samples.count == 2 && samples[0].order < samples[1].order)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Refresh(selection: first.selection, revision: 3, requirements: [blocker.proof])
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [blocker.verified])
        let completed = try local.submit(.refresh(proof))
        let source = try local.choiceEvidence(completed)
        try #require(completed.kind == .committed)
        try #require(local.selection.revision == 4)
        let installed = try local.selection.observation.prerequisites
        local.time = 125
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 {
                var retained = read
                retained.prerequisites = installed
                return retained
            }
            return read
        })
        let resumed = try local.submit(.resume(local.expected))
        let saved = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && saved.observations.count == 2)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews()
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [blocker.proof]))
        try local.replaceReceiptCommand(completed, with: changed)
        try #require(try Wire.encode(local.receiptCommand(completed)) == Wire.encode(changed))
        try #require(local.choiceEvidence(completed).observations == source.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func aPeerListedProofCannotBorrowAKeyedPeerFailure() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let blocker = AdmissionFixture.visitBlocker
        local.time = 108
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            let peer = read.target.number == 8
            var sample = ObservationProgress(repository: 99, pullID: read.target.pullID,
                                             number: read.target.number)
            sample.issue = linked
            sample.issueReadOrder = peer ? 111 : 110
            if peer { sample.blockers[blocker.pending.requirement] = "issue-23" }
            progress = sample
            return AdmissionFixture.receiptRead(read, changingBase: false, issue: linked,
                                                checks: first.prerequisites + (peer ? [blocker.pending] : []))
        })
        local.time = 115
        let listing = try local.submit(.resume(local.expected))
        let listed = try local.choiceEvidence(listing)
        try #require(listing.kind == .committed && listed.observations.count == 2)
        try #require(listed.nativeBlockers == nil)
        try #require(local.selection.revision == 2)
        let samples = try #require(listed.confirmations?[first.selection]?.samples)
        try #require(samples.count == 2 && samples[0].order < samples[1].order)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Refresh(selection: first.selection, revision: 3, requirements: [blocker.proof])
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [blocker.verified])
        let completed = try local.submit(.refresh(proof))
        let source = try local.choiceEvidence(completed)
        try #require(completed.kind == .committed)
        try #require(local.selection.revision == 4)
        let installed = try local.selection.observation.prerequisites
        local.time = 125
        let peer = try #require(local.records.selections.first { $0.target.number == 8 })
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            if try GitHubItem(candidate.pullRequest ?? candidate.item).number == 8 {
                progress = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
                throw DuskError.observation
            }
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 {
                var retained = read
                retained.prerequisites = installed
                return retained
            }
            return read
        })
        let resumed = try local.submit(.resume(local.expected))
        let saved = try local.choiceEvidence(resumed)
        try #require(resumed.kind == .committed && saved.observations.count == 1 && saved.interruptedIssues?[peer.id] != nil)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews()
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [blocker.proof]))
        try local.replaceReceiptCommand(completed, with: changed)
        try #require(try Wire.encode(local.receiptCommand(completed)) == Wire.encode(changed))
        try #require(local.choiceEvidence(completed).observations == source.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func anUnchangedSuccessfulPeerCannotPayForAnEarlierProof() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        local.time = 108
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Refresh(selection: first.selection, revision: 3, requirements: [blocker.proof])
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [blocker.verified])
        let completed = try local.submit(.refresh(proof))
        let original = try local.choiceEvidence(completed)
        try #require(completed.kind == .committed)
        try #require(local.selection.revision == 4)
        let installed = try local.selection.observation.prerequisites
        local.time = 125
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 {
                var retained = read
                retained.prerequisites = installed
                return retained
            }
            return read
        })
        let resume = try local.submit(.resume(local.expected))
        let saved = try local.choiceEvidence(resume)
        try #require(resume.kind == .committed && saved.observations.count == 2)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews()
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [blocker.proof]))
        try local.replaceReceiptCommand(completed, with: changed)
        try #require(try Wire.encode(local.receiptCommand(completed)) == Wire.encode(changed))
        try #require(local.choiceEvidence(completed).observations == original.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func anUnchangedRecipientCannotBorrowAKeyedPeerFailure() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let blocker = AdmissionFixture.visitBlocker
        local.time = 108
        try local.select(AdmissionFixture.pull(8))
        let normal = AdmissionFixture.stub()
        let peer = try #require(local.records.selections.first { $0.target.number == 8 })
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [blocker.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let open = Check.pendingDelivery(blocker.pending.requirement, issueID: "issue-23",
                                         reason: "Blocking issue is open.")
        local.time = 118
        local.supplyPrerequisites(first.prerequisites + [open])
        try local.refresh()
        try #require(local.selection.revision == 3)
        let proof = Refresh(selection: first.selection, revision: 3, requirements: [blocker.proof])
        local.time = 120
        local.supplyPrerequisites(first.prerequisites + [blocker.verified])
        let completed = try local.submit(.refresh(proof))
        let original = try local.choiceEvidence(completed)
        try #require(completed.kind == .committed)
        try #require(local.selection.revision == 4)
        let installed = try local.selection.observation.prerequisites
        local.time = 125
        local.repository = RepositoryClient(register: normal.register, observe: { project, candidate, all, progress in
            if try GitHubItem(candidate.pullRequest ?? candidate.item).number == 8 {
                progress = ObservationProgress(repository: 99, pullID: "pull-8", number: 8)
                throw DuskError.observation
            }
            let read = try normal.observe(project, candidate, all, &progress)
            if read.target.number == 7 {
                var retained = read
                retained.prerequisites = installed
                return retained
            }
            return read
        })
        let resume = try local.submit(.resume(local.expected))
        let saved = try local.choiceEvidence(resume)
        try #require(resume.kind == .committed && saved.observations.count == 1 && saved.interruptedIssues?[peer.id] != nil)
        try #require(local.selection.revision == 4)
        try local.checkReceiptViews()
        let changed = Change.refresh(.init(selection: first.selection, revision: 2,
                                           requirements: [blocker.proof]))
        try local.replaceReceiptCommand(completed, with: changed)
        try #require(try Wire.encode(local.receiptCommand(completed)) == Wire.encode(changed))
        try #require(local.choiceEvidence(completed).observations == original.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }

    @Test func aLaterBlockerCannotAuthorizeAnEarlierInterruptedProof() throws {
        var local = try AdmissionFixture()
        try local.admit()
        let first = try local.task
        let linked = try #require(local.selection.observation.issue)
        let old = AdmissionFixture.amendment(23)
        let later = AdmissionFixture.amendment(24)
        local.time = 110
        local.supplyPrerequisites(first.prerequisites + [old.pending])
        try local.refresh()
        try #require(local.selection.revision == 2)
        let request = Refresh(selection: first.selection, revision: 2, requirements: [old.proof])
        let attempted = try local.interruptReceipt(.refresh(request), issue: linked, at: 120)
        let saved = try local.choiceEvidence(attempted)
        try #require(attempted.kind == .refused && saved.interruptedIssues?[first.selection] != nil)
        try local.checkReceiptViews(lossAt: 120)
        local.time = 125
        local.supplyPrerequisites(first.prerequisites + [old.pending, later.pending])
        let addition = try local.submit(.refresh(.init(selection: first.selection)))
        try #require(addition.kind == .committed)
        try #require(local.selection.observation.prerequisites.contains {
            $0.requirement == later.pending.requirement && !$0.verified
        })
        try local.checkReceiptViews()
        let altered = Change.refresh(.init(selection: first.selection, revision: 2,
                                            requirements: [later.proof]))
        try local.replaceReceiptCommand(attempted, with: altered)
        try #require(try Wire.encode(local.receiptCommand(attempted)) == Wire.encode(altered))
        try #require(local.choiceEvidence(attempted).observations == saved.observations)
        #expect(throws: DuskError.incompatible) { try local.checkReceiptViews() }
    }
}
