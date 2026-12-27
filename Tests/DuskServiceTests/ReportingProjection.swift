import DuskInterface
@testable import DuskService
import Foundation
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
        var affected: [Report.TaskID: String] = [:]
        for (task, action) in choice.affected {
            let key = keys[task]!
            affected[key] = action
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

@Suite struct ReportingProjection {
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
        #expect(report.decisions["DEC-01"]?.affected[id] == "Capture")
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
            .init(kind: .response, occurred: nil, verified: timing.responded, evidence: "Narrowed scope"),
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
