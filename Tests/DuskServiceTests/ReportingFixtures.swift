import Foundation
import Testing

/// Synthetic facts for one cutoff. The expected rows below are written separately
/// so a missing observation can't silently remove a task from both sides.
enum ReportingFixture {
    static let timeZone = "America/Los_Angeles"
    static let cutoff = at(12)
    static let priorDelivery = (id: "report-0800", confirmed: at(8))

    static func at(_ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        // Midnight on December 26, 2026 in Pacific Standard Time.
        Date(timeIntervalSince1970: 1_798_272_000 + TimeInterval(hour * 3600 + minute * 60 + second))
    }

    static let projects = [
        "P01": "Atlas", "P02": "Birch", "P03": "Cedar", "P04": "Delta", "P05": "Elm",
        "P06": "Flint", "P07": "Grove", "P08": "Harbor", "P09": "Iris", "P10": "Jade",
    ]
    static let observed: [(project: String, task: String, name: String)] = [
        ("P01", "A", "Parse"), ("P01", "B", "Encode"), ("P02", "C", "Review"),
        ("P02", "D", "Guide"), ("P03", "E", "Capture"), ("P03", "F", "Export"),
        ("P04", "G", "Import"), ("P04", "H", "Sync"), ("P05", "I", "Archive"),
        ("P05", "J", "Restore"), ("P06", "K", "Index"), ("P07", "L", "Validate"),
        ("P08", "M", "Verify"),
    ]
    static let priorOnly = (
        project: "P09", task: "N", name: "Audit", lastVerified: at(8), gapBegan: at(10, 30),
        next: "Reconcile the missing audit observation with the last confirmed report."
    )
    static let pending = (project: "P10", selection: "selection-15", reason: "Awaiting prerequisite proof")
    static let advancing = [
        "A": (since: at(9, 30), progress: at(11, 55), evidence: "Parsed batch 4"),
        "B": (since: at(9, 40), progress: at(11, 50), evidence: "Encoded segment 6"),
    ]
    static let scheduling = ["D": "Resume when the editor slot opens", "J": "Ready for the next restore slot"]
    static let accepted = ["F": "Export job 21 accepted", "L": "Validation job 42 started"]
    static let obstacles = ["H": "Sync volume verified offline", "M": "Verification input failed its checksum"]
    static let ledger = (
        task: "K", eligible: "index-check", before: ["index-build"], reconciled: ["index-build", "index-check"],
        repaired: at(11, 40), independentlyVerified: at(11, 52), progress: "Checked shard 2"
    )

    static let aliases = ["issue/17": "C", "pull/7": "C"]
    static let closure = (
        task: "C", delivered: at(8, 55), verified: at(9),
        dispositions: ["Registration removed", "Worktree removed", "Branch removed", "Scratch removed"]
    )
    static let guide = (task: "D", closed: at(9, 10), reopened: at(10, 15))
    static let decision = (
        id: "DEC-01", revision: 2, status: "Open", evidence: "Three actions reference input 8.",
        limit: "Only the Owner can permit reuse of input 8.",
        options: ["Reuse after approval to save time", "Collect separate inputs to avoid sharing"],
        recommendation: "Collect separate inputs until reuse is approved.",
        affected: ["E": "Capture", "G": "Import", "I": "Archive"],
        independent: "Parse and encode can continue."
    )

    // These two obligations have different origins. The intervening events
    // provide no evidence of progress or restored coverage.
    static let lastProgress = at(7)
    static let gapDetected = at(7, 30)
    static let nonResets = (poll: at(7, 45), reassignment: at(7, 50), report: at(8))
    static let intervention = (occurred: at(10), verified: at(10, 1), responded: at(10, 3))

    struct Binding: Equatable {
        let repository: String
        let pullRequest, revision: Int
        let commit, tree, receipt, operation, assignment, attempt, turn: String
    }

    struct Verdict: Equatable {
        let source: Binding
        let text: String
    }

    struct Evidence: Equatable {
        let source: Binding
        let id, command: String
        let verifiedExit: Int
    }

    struct Review: Equatable {
        var verdict: Verdict
        var evidence: Evidence
    }

    static let older = Binding(
        repository: "example/birch", pullRequest: 7, revision: 1,
        commit: String(repeating: "a", count: 64), tree: String(repeating: "b", count: 64),
        receipt: "grant-1", operation: "review-1", assignment: "assignment-1", attempt: "attempt-1", turn: "turn-1"
    )
    static let current = Binding(
        repository: "example/birch", pullRequest: 7, revision: 2,
        commit: String(repeating: "c", count: 64), tree: String(repeating: "d", count: 64),
        receipt: "grant-2", operation: "review-2", assignment: "assignment-2", attempt: "attempt-2", turn: "turn-2"
    )
    static let previousReview = Review(
        verdict: Verdict(source: older, text: "Approved"),
        evidence: Evidence(source: older, id: "evidence-1", command: "swift test", verifiedExit: 0)
    )
    static let verifiedReview = Review(
        verdict: Verdict(source: current, text: "Approved"),
        evidence: Evidence(source: current, id: "evidence-2", command: "swift test", verifiedExit: 0)
    )

    enum View: CaseIterable { case human, json, fallback }
    enum Substitution: CaseIterable { case verdict, evidence }

    static func substituting(_ field: Substitution, in view: View) -> [View: Review] {
        var samples: [View: Review] = [.human: verifiedReview, .json: verifiedReview, .fallback: verifiedReview]
        switch field {
        case .verdict: samples[view]?.verdict = previousReview.verdict
        case .evidence: samples[view]?.evidence = previousReview.evidence
        }
        return samples
    }

    static let missedHours = [at(9), at(10), at(11)]
    enum Interruption: Hashable { case crashBeforePublication, replyLostAfterPublication }
    // The client has no confirmation in either case. Only the second report is already in the inbox.
    static let deliveryFaults: [(id: String, fault: Interruption, inbox: [String: String])] = [
        ("catch-up-1", .crashBeforePublication, [:]),
        ("catch-up-2", .replyLostAfterPublication, ["catch-up-2": "noon-snapshot"]),
    ]
}

enum ExpectedReport {
    typealias F = ReportingFixture

    enum State: String, CaseIterable {
        case closed = "Task closed"
        case paused = "Paused"
        case running = "Running"
        case queued = "Queued"
        case decision = "Owner Decision Required"
        case blocked = "Blocked"
        case waiting = "Waiting"
        case unverified = "Unverified"
    }

    struct Row: Hashable {
        let project, task: String
        let state: State
        let decision: String?
        let closed, reopened: Date?

        init(
            _ project: String, _ task: String, _ state: State,
            decision: String? = nil, closed: Date? = nil, reopened: Date? = nil
        ) {
            self.project = project
            self.task = task
            self.state = state
            self.decision = decision
            self.closed = closed
            self.reopened = reopened
        }
    }

    static let projects = ["P01", "P02", "P03", "P04", "P05", "P06", "P07", "P08", "P09", "P10"]
    static let rows = [
        Row("P01", "A", .running), Row("P01", "B", .running),
        Row("P02", "C", .closed, closed: F.at(9)),
        Row("P02", "D", .queued, closed: F.at(9, 10), reopened: F.at(10, 15)),
        Row("P03", "E", .decision, decision: "DEC-01"), Row("P03", "F", .waiting),
        Row("P04", "G", .decision, decision: "DEC-01"), Row("P04", "H", .blocked),
        Row("P05", "I", .decision, decision: "DEC-01"), Row("P05", "J", .queued),
        Row("P06", "K", .running), Row("P07", "L", .waiting),
        Row("P08", "M", .blocked), Row("P09", "N", .unverified),
    ]
    static let counts: [State: Int] = [
        .closed: 1, .paused: 0, .running: 3, .queued: 2, .decision: 3, .blocked: 2, .waiting: 2,
    ]
    static let unverified = 1
    static let provisional = true
    static let agesInMinutes = (stateA: 150, progressA: 5, gapN: 90)

    enum Check { case verifyCause, reassessHealthAndAlternatives, correctOrJustify, reassessHourly }
    static let boundaries: [(nonProgress: Date, gap: Date, elapsed: Int, due: Check?)] = [
        (F.at(7, 59, 59), F.at(8, 29, 59), 3599, nil),
        (F.at(8), F.at(8, 30), 3600, .verifyCause),
        (F.at(8, 59, 59), F.at(9, 29, 59), 7199, nil),
        (F.at(9), F.at(9, 30), 7200, .reassessHealthAndAlternatives),
        (F.at(9, 59, 59), F.at(10, 29, 59), 10799, nil),
        (F.at(10), F.at(10, 30), 10800, .correctOrJustify),
        (F.at(10, 59, 59), F.at(11, 29, 59), 14399, nil),
        (F.at(11), F.at(11, 30), 14400, .reassessHourly),
    ]

    static let binding = F.Binding(
        repository: "example/birch", pullRequest: 7, revision: 2,
        commit: String(repeating: "c", count: 64), tree: String(repeating: "d", count: 64),
        receipt: "grant-2", operation: "review-2", assignment: "assignment-2", attempt: "attempt-2", turn: "turn-2"
    )
    static let rendering: [(primaryValid: Bool, fallbackValid: Bool, publish: F.View?, baseline: Date)] = [
        (false, true, .fallback, F.at(12)),
        (false, false, nil, F.at(8)),
    ]
    static let confirmedInbox = [
        "catch-up-1": ["catch-up-1": "noon-snapshot"],
        "catch-up-2": ["catch-up-2": "noon-snapshot"],
    ]
    static let recovery = (
        untilConfirmed: F.at(8), catchUp: F.at(12), reportsPerID: 1, reexecutions: 0, extraCompletions: 0
    )
}

private func multiplicities<Key: Hashable>(_ values: [Key]) -> [Key: Int] {
    Dictionary(grouping: values, by: { $0 }).mapValues(\.count)
}

private func coversEachFallbackOutcomeOnce(_ outcomes: [Bool]) -> Bool {
    multiplicities(outcomes) == [true: 1, false: 1]
}

@Suite struct ReportingFixtureIntegrity {
    typealias F = ReportingFixture
    typealias E = ExpectedReport

    @Test func managedInventory() {
        let observed = F.observed.map { "\($0.project)/\($0.task)" }
        let known = observed + ["\(F.priorOnly.project)/\(F.priorOnly.task)"]
        #expect(multiplicities(known) == multiplicities(E.rows.map { "\($0.project)/\($0.task)" }))
        #expect(Set(E.rows.map(\.task)).count == 14)
        #expect(E.rows.count == 14)
        #expect(F.projects.keys.sorted() == E.projects)
        #expect(E.projects.count == 10)
        #expect(F.projects["P10"] == "Jade")
        #expect(Set(E.projects).subtracting(E.rows.map(\.project)) == ["P10"])
        #expect(!E.rows.map(\.task).contains(F.pending.selection))
        #expect(F.pending.project == "P10")
        #expect(!F.observed.map(\.task).contains(F.priorOnly.task))
        #expect(E.provisional == (known.count > observed.count))
    }

    @Test func stateEvidenceAndTotals() {
        let tasks = Dictionary(grouping: E.rows, by: \.state).mapValues { Set($0.map(\.task)) }
        #expect(tasks[.closed] == [F.closure.task])
        #expect(tasks[.running] == Set(F.advancing.keys).union([F.ledger.task]))
        #expect(tasks[.queued] == Set(F.scheduling.keys))
        #expect(tasks[.decision] == Set(F.decision.affected.keys))
        #expect(tasks[.blocked] == Set(F.obstacles.keys))
        #expect(tasks[.waiting] == Set(F.accepted.keys))
        #expect(tasks[.unverified] == [F.priorOnly.task])
        let tally = multiplicities(E.rows.map(\.state))
        #expect(E.counts.count == 7)
        for state in E.State.allCases where state != .unverified {
            #expect(E.counts[state] == tally[state, default: 0])
        }
        #expect(tally[.unverified] == E.unverified)
        #expect(E.counts.values.reduce(0, +) + E.unverified == E.rows.count)
    }

    @Test func sharedDecisionAndTaskHistory() throws {
        let links = E.rows.compactMap(\.decision)
        #expect(multiplicities(links) == [F.decision.id: 3])
        #expect(F.decision.revision == 2)
        #expect(F.decision.status == "Open")
        #expect(E.rows.filter { $0.decision == F.decision.id }.map(\.task) == ["E", "G", "I"])
        #expect(F.aliases == ["issue/17": "C", "pull/7": "C"])
        let review = try #require(E.rows.first { $0.task == F.closure.task })
        #expect(review.closed == F.closure.verified)
        #expect(F.closure.delivered <= F.closure.verified && F.closure.verified <= F.cutoff)
        #expect(Set(F.closure.dispositions).count == 4)
        let guide = try #require(E.rows.first { $0.task == F.guide.task })
        #expect(guide.closed == F.guide.closed)
        #expect(guide.reopened == F.guide.reopened)
        #expect(guide.state == .queued)
        #expect(F.priorDelivery.confirmed < F.guide.closed && F.guide.closed < F.guide.reopened)
        #expect(F.guide.reopened < F.cutoff)
    }

    @Test func reconciliationPrecedesProgress() {
        let ledger = F.ledger
        #expect(!ledger.before.contains(ledger.eligible))
        #expect(multiplicities(ledger.reconciled) == multiplicities(ledger.before + [ledger.eligible]))
        #expect(ledger.repaired < ledger.independentlyVerified && ledger.independentlyVerified < F.cutoff)
        #expect(!ledger.progress.isEmpty)
        #expect(E.rows.contains(E.Row("P06", ledger.task, .running)))
    }

    @Test func cutoffAndAges() throws {
        let zone = try #require(TimeZone(identifier: F.timeZone))
        #expect(zone.secondsFromGMT(for: F.cutoff) == -8 * 3600)
        #expect(F.cutoff.ISO8601Format() == "2026-12-26T20:00:00Z")
        let parse = try #require(F.advancing["A"])
        #expect(F.cutoff.timeIntervalSince(parse.since) == Double(E.agesInMinutes.stateA * 60))
        #expect(F.cutoff.timeIntervalSince(parse.progress) == Double(E.agesInMinutes.progressA * 60))
        #expect(F.cutoff.timeIntervalSince(F.priorOnly.gapBegan) == Double(E.agesInMinutes.gapN * 60))
    }

    @Test func independentObligationClocks() {
        let probes = E.boundaries
        #expect(probes.map(\.due) == [nil, .verifyCause, nil, .reassessHealthAndAlternatives,
                                    nil, .correctOrJustify, nil, .reassessHourly])
        for (index, probe) in probes.enumerated() {
            let hour = (index / 2 + 1) * 3600
            #expect(probe.elapsed == (index.isMultiple(of: 2) ? hour - 1 : hour))
            #expect(probe.nonProgress.timeIntervalSince(F.lastProgress) == Double(probe.elapsed))
            #expect(probe.gap.timeIntervalSince(F.gapDetected) == Double(probe.elapsed))
        }
        for event in [F.nonResets.poll, F.nonResets.reassignment, F.nonResets.report] {
            #expect(F.lastProgress < event && F.gapDetected < event)
            #expect(event < F.intervention.occurred)
        }
        #expect(F.intervention.occurred.timeIntervalSince(F.lastProgress) == 3 * 3600)
        #expect(F.intervention.occurred < F.intervention.verified)
        #expect(F.intervention.verified < F.intervention.responded)
    }

    @Test func independentlyBoundReview() {
        let result = F.verifiedReview
        #expect(result.verdict.source == E.binding)
        #expect(result.evidence.source == E.binding)
        #expect(result.evidence.id == "evidence-2")
        #expect(result.evidence.verifiedExit == 0)
        #expect(result.verdict.text == F.previousReview.verdict.text)
        #expect(F.previousReview.evidence.source == F.previousReview.verdict.source)
        #expect(F.previousReview.evidence.id != result.evidence.id)
        #expect(F.older.repository == E.binding.repository && F.older.pullRequest == E.binding.pullRequest)
        #expect(F.older.revision < E.binding.revision)
        for key in [\F.Binding.commit, \.tree, \.receipt, \.operation, \.assignment, \.attempt, \.turn] {
            #expect(F.older[keyPath: key] != E.binding[keyPath: key])
        }
    }

    @Test func deliveryExpectations() throws {
        #expect(coversEachFallbackOutcomeOnce(E.rendering.map(\.fallbackValid)))
        for sample in E.rendering {
            #expect(!sample.primaryValid)
            #expect(sample.publish == (sample.fallbackValid ? F.View.fallback : nil))
            #expect(sample.baseline == (sample.publish == nil ? F.priorDelivery.confirmed : F.cutoff))
        }
        #expect(F.missedHours.map { $0.timeIntervalSince(F.priorDelivery.confirmed) } == [3600, 7200, 10800])
        #expect(E.recovery.untilConfirmed == F.priorDelivery.confirmed)
        #expect(E.recovery.catchUp == F.cutoff)
        #expect(F.deliveryFaults.map(\.id).sorted() == E.confirmedInbox.keys.sorted())
        #expect(Set(F.deliveryFaults.map(\.fault)) == [.crashBeforePublication, .replyLostAfterPublication])
        for sample in F.deliveryFaults {
            let confirmed = try #require(E.confirmedInbox[sample.id])
            #expect(sample.id != F.priorDelivery.id)
            #expect(confirmed.count == E.recovery.reportsPerID)
            #expect(confirmed[sample.id] == "noon-snapshot")
            switch sample.fault {
            case .crashBeforePublication: #expect(sample.inbox.isEmpty)
            case .replyLostAfterPublication: #expect(sample.inbox == confirmed)
            }
        }
        #expect(E.recovery.reexecutions == 0 && E.recovery.extraCompletions == 0)
    }
}

@Suite struct ReportingFixtureCorruptions {
    typealias F = ReportingFixture
    typealias E = ExpectedReport

    @Test func sameProjectAndStateCanHideADuplicate() throws {
        var rows = E.rows
        let a = try #require(rows.first { $0.task == "A" })
        let b = try #require(rows.firstIndex { $0.task == "B" })
        rows[b] = a
        #expect(multiplicities(rows.map(\.state)) == multiplicities(E.rows.map(\.state)))
        #expect(multiplicities(rows.map(\.project)) == multiplicities(E.rows.map(\.project)))
        #expect(multiplicities(rows) != multiplicities(E.rows))
        #expect(multiplicities(rows)[a] == 2)
        #expect(!rows.map(\.task).contains("B"))
    }

    @Test func missingOrRepeatedFallbackOutcomes() {
        #expect(!coversEachFallbackOutcomeOnce([true]))
        #expect(!coversEachFallbackOutcomeOnce([false]))
        #expect(!coversEachFallbackOutcomeOnce([]))
        #expect(!coversEachFallbackOutcomeOnce([true, false, true]))
    }

    @Test func omittedZero() {
        var counts = E.counts
        counts.removeValue(forKey: .paused)
        #expect(counts.values.reduce(0, +) == E.counts.values.reduce(0, +))
        #expect(counts != E.counts)
    }

    @Test func mergedRows() {
        var rows = E.rows.filter { $0.project != "P01" }
        rows.append(E.Row("P01", "A+B", .running))
        #expect(rows.count == 13)
        #expect(multiplicities(rows) != multiplicities(E.rows))
    }

    @Test func missingEmptyProject() {
        let projects = E.projects.filter { $0 != "P10" }
        #expect(Set(E.rows.map(\.project)) == Set(projects))
        #expect(multiplicities(projects) != multiplicities(E.projects))
    }

    @Test func brokenDecisionLink() throws {
        var rows = E.rows
        let i = try #require(rows.firstIndex { $0.task == "G" })
        rows[i] = E.Row("P04", "G", .decision, decision: "DEC-02")
        #expect(rows.map(\.task) == E.rows.map(\.task))
        #expect(rows.map(\.state) == E.rows.map(\.state))
        #expect(multiplicities(rows.compactMap(\.decision)) != multiplicities(E.rows.compactMap(\.decision)))
    }

    @Test(arguments: F.View.allCases, F.Substitution.allCases)
    func earlierRevision(view: F.View, field: F.Substitution) throws {
        let samples = F.substituting(field, in: view)
        let changed = try #require(samples[view])
        #expect(samples.count == 3)
        #expect(Set(samples.filter { $0.value != F.verifiedReview }.keys) == [view])
        #expect(changed.verdict.text == F.verifiedReview.verdict.text)
        #expect((changed.verdict.source != E.binding) == (field == .verdict))
        #expect((changed.evidence.source != E.binding) == (field == .evidence))
        #expect(changed.verdict == (field == .verdict ? F.previousReview.verdict : F.verifiedReview.verdict))
        #expect(changed.evidence == (field == .evidence ? F.previousReview.evidence : F.verifiedReview.evidence))
    }
}
