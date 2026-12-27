import CustomDump
import DuskInterface
@testable import DuskService
import Foundation
import Testing

@Suite struct Permissions {
    let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
    let unrelated = Candidate(item: "example/review#8", requirements: [])

    @Test func scopedRevocationLeavesOtherCandidatesEligible() throws {
        let disk: Fixture
        let winner: UUID
        let receipt: Reply
        let request = UUID()
        let order: Change
        do {
            let fixture = try AdmissionFixture()
            disk = fixture.fixture
            try fixture.register()
            let revoked = try fixture.delegate([AdmissionFixture.item])
            let linked = Candidate(item: "example/review#17", pullRequest: "example/review#7", requirements: [])
            let exact = try fixture.delegate([alias])
            winner = try fixture.delegate([alias, linked, unrelated], limit: 2)
            #expect(try fixture.submit(.revoke(Revocation(grant: revoked))).kind == .committed)
            #expect(try fixture.submit(fixture.delegated(exact)).kind == .refused)
            #expect(try fixture.submit(fixture.delegated(revoked)).kind == .refused)
            order = try fixture.delegated(winner)
            receipt = try fixture.submit(order, id: request)
            #expect(receipt.kind == .committed)
            #expect(try fixture.selection.target.number == 8)
        }
        let again = try AdmissionFixture(disk)
        expectNoDifference(try again.submit(order, id: request), receipt)
        #expect(try again.records.uses.map(\.grant) == [winner])
        #expect(try again.selection.grant == winner)
        #expect(try again.submit(again.delegated(winner)).kind == .refused)
    }

    @Test func blockedIssueCannotBeSelectedThroughItsVerifiedPull() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let restricted = try fixture.delegate([Candidate(item: "example/review#17", requirements: [])])
        let broad = try fixture.delegate([alias, unrelated])
        _ = try fixture.submit(.revoke(Revocation(grant: restricted)))
        #expect(try fixture.submit(fixture.delegated(broad)).kind == .committed)
        #expect(try fixture.selection.target.number == 8)
        #expect(try fixture.records.uses.map(\.grant) == [broad])
    }

    @Test func revokingABoundedGrantCannotExpandItsScope() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let limited = try fixture.delegate([alias, unrelated], exclusions: ["example/review#17"])
        let broad = try fixture.delegate([alias, unrelated], limit: 2)
        _ = try fixture.submit(.revoke(Revocation(grant: limited)))
        #expect(try fixture.submit(fixture.delegated(broad)).kind == .committed)
        #expect(try fixture.selection.target.number == 7)
        #expect(try fixture.submit(fixture.delegated(broad)).kind == .refused)
        #expect(try fixture.records.uses.map(\.grant) == [broad])
    }

    @Test func equivalentReusableGrantsAndStableAttribution() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let ordered = (0..<4).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        let expired = try fixture.delegate([alias, unrelated], until: 101, id: ordered[0], limit: 2)
        let stable = try fixture.delegate([AdmissionFixture.item, unrelated], id: ordered[1], limit: 2)
        let named = try fixture.delegate([unrelated, alias], id: ordered[3], limit: 2)
        var later = fixture
        later.time = 102
        let inspection = try Inspection(later.records, id: nil, time: later.time)
        let matching = try #require(inspection.permissions.first { $0.grant == named })
        #expect(matching.selectionGrantAtCutoff == stable)
        #expect(matching.remainingUses == 2 && matching.holdsForNewUse.isEmpty)
        let inactive = try #require(inspection.permissions.first { $0.grant == expired })
        #expect(inactive.selectionGrantAtCutoff == nil)
        #expect(inactive.holdsForNewUse.contains("Outside validity interval"))
        #expect(try later.submit(later.delegated(expired)).kind == .refused)
        #expect(try later.submit(later.delegated(named)).kind == .committed)
        #expect(try later.selection.grant == stable)
        #expect(try later.records.uses.map(\.grant) == [stable])
        #expect(try later.submit(later.delegated(named)).kind == .committed)
        #expect(try later.records.uses.map(\.grant) == [stable, stable])
        #expect(try later.submit(later.delegated(stable)).kind == .refused)
    }

    @Test func orderingEligibilityAndExclusions() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        var first = AdmissionFixture.item
        first.priority = 100
        var ordered = unrelated
        ordered.order = 1
        let excluded = Candidate(item: "example/review#9", requirements: [], order: 0)
        let permission = try fixture.delegate(
            [first, ordered, excluded], exclusions: ["https://github.com/example/review/issues/19"])
        #expect(try fixture.submit(fixture.delegated(permission)).kind == .committed)
        #expect(try fixture.selection.target.number == 8)
        #expect(try fixture.submit(fixture.delegated(permission)).kind == .refused)
        var waiting = fixture
        waiting.repository = AdmissionFixture.stub(verified: false)
        let blocked = try waiting.delegate([first])
        #expect(try waiting.submit(waiting.delegated(blocked)).kind == .refused)
        #expect(try waiting.records.uses.count == 1)
    }

    @Test func mergedHeadRequiresExplicitChoiceAndCannotRetarget() throws {
        var fixture = try AdmissionFixture()
        let merge = String(repeating: "c", count: 64)
        fixture.repository = AdmissionFixture.stub(state: .merged(commit: merge))
        try fixture.register()
        let permission = try fixture.delegate([alias])
        #expect(try fixture.submit(fixture.delegated(permission)).kind == .refused)
        try fixture.select()
        #expect(try fixture.selection.target.state == .merged(commit: merge))
        #expect(try fixture.records.uses.isEmpty)
        #expect(try fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
        #expect(try fixture.records.intents.isEmpty)
        var open = try AdmissionFixture()
        try open.admit()
        let original = try open.task
        open.repository = fixture.repository
        #expect(try open.submit(open.assignment()).kind == .refused)
        #expect(try open.selection.gap == .identity)
        expectNoDifference(try open.task, original)
        #expect(try open.records.intents.isEmpty)
    }

    @Test func authorityIsSeparateAndBoundToHistory() throws {
        let fixture = try AdmissionFixture()
        try fixture.admit()
        let stale = try fixture.assignment()
        let wrong = RoleBinding(orchestrator: "someone-else", roleReference: "assignment/77")
        #expect(try fixture.submit(fixture.assignment(recipient: wrong)).kind == .refused)
        #expect(try fixture.submit(fixture.assignment(evidence: [])).kind == .refused)
        #expect(try fixture.records.intents.isEmpty)
        guard case .authorizeAssignment(let permission) = stale else { return }
        let old = permission.expected
        let anotherHistory = Preconditions(history: UUID(), settings: old.settings, authority: old.authority)
        let delayed = Permission(expected: anotherHistory, scope: permission.scope, validUntil: 500, useLimit: 1)
        #expect(try fixture.submit(.authorizeAssignment(delayed)).message == DuskError.wrongHistory.rawValue)
        #expect(try fixture.submit(.pause).kind == .committed)
        #expect(try fixture.submit(.resume(old)).kind == .refused)
        #expect(try fixture.submit(fixture.assignment()).kind == .refused)
        #expect(try fixture.submit(.resume(fixture.expected)).kind == .committed)
        #expect(try fixture.submit(stale).message == DuskError.stale.rawValue)
        #expect(try fixture.records.intents.isEmpty)
        #expect(try fixture.submit(fixture.assignment()).kind == .committed)
        #expect(try fixture.submit(fixture.assignment()).kind == .refused)
        #expect(try fixture.records.intents.count == 1)
    }

    @Test func pausesAllowDirectSelectionOnlyAndReplayCannotUndoResume() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let permission = try fixture.delegate([unrelated])
        let id = UUID()
        let pause = try fixture.portfolio.startPaused(request: id)
        #expect(try fixture.submit(fixture.delegated(permission)).kind == .refused)
        try fixture.select()
        #expect(try fixture.submit(.admit(fixture.allowAdmission())).kind == .refused)
        #expect(try fixture.records.uses.isEmpty)
        #expect(try fixture.submit(.resume(fixture.expected)).kind == .committed)
        #expect(try fixture.portfolio.startPaused(request: id) == pause)
        #expect(try !fixture.records.paused)
        #expect(try fixture.submit(fixture.delegated(permission)).kind == .committed)
    }
}
