import DuskInterface
@testable import DuskService
import Foundation
import Testing

extension IssueChanges {
    @Test(arguments: ["title", "body", "other winner", "unavailable", "direct conflict"])
    func observationsSurviveSelectionFiltering(_ scenario: String) throws {
        let disk: Fixture
        let receipt: Reply
        let request = UUID()
        let command: Change
        let before: Records
        do {
            var fixture = try AdmissionFixture()
            try fixture.admit()
            try fixture.submit(fixture.assignment())
            try #require(fixture.gate().verified)
            disk = fixture.fixture
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            let other = Candidate(item: "example/review#8", requirements: [])
            if scenario == "direct conflict" {
                var conflicting = alias
                conflicting.requirements = [Requirement(issue: "example/review#23", result: "Independent report")]
                command = try .select(Choice(expected: fixture.expected, project: "review", candidate: conflicting))
            } else {
                let additional = scenario == "other winner" || scenario == "unavailable"
                command = try fixture.delegated(fixture.delegate(additional ? [alias, other] : [alias]))
            }
            before = try fixture.records
            let updated = AdmissionFixture.stub(
                title: scenario == "body" ? "Review" : "Changed private title",
                body: scenario == "body" ? "Changed private body" : "Terms")
            fixture.repository = RepositoryClient(register: updated.register, observe: { project, candidate, projects in
                if scenario == "unavailable", candidate == other { throw DuskError.observation }
                return try updated.observe(project, candidate, projects)
            })
            fixture.time = 120
            receipt = try fixture.submit(command, id: request)
            let accepted = scenario == "other winner"
            #expect(receipt.kind == (accepted ? .committed : .refused))
            #expect(try fixture.records.uses.count == before.uses.count + (accepted ? 1 : 0))
            #expect(try fixture.records.selections.count == (accepted ? 2 : 1))
            if accepted { #expect(try fixture.records.selections.last?.target.number == 8) }
        }
        let resumed = try AdmissionFixture(disk)
        let committed = try resumed.records
        #expect(try !resumed.gate().verified)
        #expect(try resumed.task.revision == 2)
        #expect(try resumed.task.baseline?.changes == 1)
        #expect(try resumed.task.baseline?.lastChangeAt == 120)
        #expect(committed.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
        #expect(committed.tasks.first?.agreement == before.tasks.first?.agreement)
        #expect(committed.tasks.first?.baseline?.issue == before.tasks.first?.baseline?.issue)
        #expect(committed.selections.first?.candidate == before.selections.first?.candidate)
        #expect(committed.intents == before.intents)
        #expect(committed.uses.starts(with: before.uses))
        #expect(try resumed.submit(command, id: request) == receipt)
        #expect(try resumed.records == committed)
        let raw = try Data(contentsOf: disk.file)
        #expect(raw.range(of: Data("Changed private".utf8)) == nil)
    }

    @Test func unavailableAliasHoldsThePreviouslySelectedTask() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        let alias = Candidate(item: "https://github.com/example/review/issues/17", requirements: [])
        let permission = try fixture.delegate([alias])
        let before = try fixture.records
        let command = try fixture.delegated(permission)
        fixture.repository = RepositoryClient(register: fixture.repository.register, observe: { _, _, _ in
            throw DuskError.observation
        })
        let request = UUID()
        let held = try fixture.submit(command, id: request)
        #expect(held.kind == .refused && held.message == DuskError.observation.rawValue)
        #expect(try !fixture.gate().verified)
        #expect(try fixture.selection.gap == .observation)
        #expect(try fixture.records.tasks == before.tasks)
        #expect(try fixture.records.uses == before.uses)
        fixture.repository = AdmissionFixture.stub()
        try fixture.refresh()
        #expect(try fixture.gate().verified)
        let recovered = try fixture.records
        #expect(recovered.intents == before.intents)
        #expect(try fixture.submit(command, id: request) == held)
        #expect(try fixture.records == recovered)
    }

    @Test func expiredWinningGrantStillRecordsAnObservedEdit() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        let before = try fixture.records
        let other = Candidate(item: "example/review#8", requirements: [])
        let permission = try fixture.delegate([AdmissionFixture.item, other], until: 101)
        fixture.repository = AdmissionFixture.stub(title: "Changed before expiration")
        let prepared = try fixture.prepare(fixture.delegated(permission))
        let proposal = prepared.decide()
        try #require(proposal.use?.grant == permission)
        guard case .recorded(let receipt, let saved) = try fixture.portfolio.commit(proposal, now: { 101 }) else {
            Issue.record("Expiry discarded evidence for an existing task.")
            return
        }
        #expect(receipt.kind == .refused)
        #expect(saved.selections.count == 1)
        #expect(saved.uses == before.uses && saved.intents == before.intents)
        #expect(try fixture.task.baseline?.changes == 1)
        #expect(try !fixture.gate().verified)
    }

    @Test func returningToAnEarlierDigestStillNeedsAssessment() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        let issued = try fixture.records.intents
        let grant = try fixture.delegate([AdmissionFixture.item])
        fixture.repository = AdmissionFixture.stub(body: "Temporary edit")
        #expect(try fixture.submit(fixture.delegated(grant)).kind == .refused)
        try #require(!fixture.gate().verified)
        try fixture.submit(.pause)
        fixture.repository = AdmissionFixture.stub()
        try fixture.submit(.resume(fixture.expected))
        #expect(try fixture.task.baseline?.changes == 2)
        #expect(try fixture.task.baseline?.issue == fixture.selection.observation.issue)
        #expect(try !fixture.gate().verified)
        #expect(try fixture.records.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
        let assessment = try fixture.relay(.noImpact)
        try fixture.fixture.reference.retainTurn(assessment.record)
        #expect(try fixture.submit(.recordAssessment(assessment)).kind == .committed)
        #expect(try fixture.gate().verified)
        #expect(try fixture.records.intents == issued)
        #expect(try fixture.records.uses.count == 2)
    }

    @Test func pauseReleaseNeedsFreshEvidence() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        let before = try fixture.records
        try #require(fixture.gate().verified)
        try fixture.submit(.pause)
        let edited = AdmissionFixture.stub(body: "Changed during pause")
        fixture.repository = RepositoryClient(register: edited.register, observe: { _, _, _ in
            throw DuskError.observation
        })
        #expect(try fixture.submit(.resume(fixture.expected)).kind == .committed)
        #expect(try !fixture.records.paused)
        #expect(try !fixture.gate().verified)
        let query = try Refresh(selection: fixture.selection.id)
        #expect(try fixture.submit(.refresh(query)).kind == .refused)
        #expect(try !fixture.gate().verified)
        fixture.repository = edited
        try fixture.refresh()
        #expect(try fixture.task.baseline?.changes == 1)
        #expect(try !fixture.gate().verified)
        #expect(try fixture.records.uses == before.uses)
        #expect(try fixture.records.intents == before.intents)
    }

    @Test func plausibleReferenceAloneCannotProveAuthorship() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        fixture.repository = AdmissionFixture.stub(title: "Changed")
        try fixture.refresh()
        let current = try fixture.task
        let draft = try fixture.relay(.noImpact)
        #expect(try fixture.submit(.recordAssessment(draft)).kind == .refused)
        #expect(try fixture.task == current)
        #expect(try fixture.records.assessments.isEmpty)
        #expect(try !fixture.gate().verified)
    }
}

extension Permissions {
    @Test(arguments: [true, false])
    func reusableGrantPreservesTypedTarget(_ pullFirst: Bool) throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let issue = Candidate(item: "https://github.com/example/review/issues/7", requirements: [])
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let pull = try fixture.delegate([alias, unrelated], id: ids[pullFirst ? 0 : 1], limit: 2)
        let incompatible = try fixture.delegate([issue, unrelated], id: ids[pullFirst ? 1 : 0], limit: 2)
        let facts = try fixture.records
        for grant in [pull, incompatible] {
            #expect(try facts.selectionPermission(grant, project: "review", at: fixture.time).id == grant)
        }
        let choices = try fixture.prepare(fixture.delegated(incompatible))
        #expect(choices.findings.observed.first?.candidate == issue)
        #expect(try fixture.submit(fixture.delegated(pull)).kind == .committed)
        #expect(try fixture.records.uses.map(\.grant) == [pull])
        #expect(try fixture.selection.candidate == alias)
    }

    @Test func bareNumberUsesOnlyTheVerifiedObjectKind() throws {
        let source = try RepositoryFixture()
        var fixture = try AdmissionFixture()
        fixture.repository = try RepositoryClient.using(source.tools)
        let registration = Registration(history: fixture.fixture.reference.history, revision: 0,
                                        path: source.settingsFile.path, settings: source.settings)
        try #require(fixture.submit(.register(registration)).kind == .committed)
        let ids = [UUID(), UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let issue = Candidate(item: "https://github.com/example/review/issues/7", requirements: [])
        func permission(_ item: Candidate, _ index: Int) throws -> UUID {
            try fixture.delegate([item, unrelated], id: ids[index], exclusions: [unrelated.item], limit: 2)
        }
        let invalid = try permission(issue, 0)
        let verified = try permission(alias, 1)
        let bare = try permission(AdmissionFixture.item, 2)
        #expect(try fixture.submit(fixture.delegated(invalid)).kind == .refused)
        #expect(try fixture.records.uses.isEmpty)
        #expect(try fixture.submit(fixture.delegated(bare)).kind == .committed)
        #expect(try fixture.records.uses.map(\.grant) == [verified])
        #expect(try fixture.selection.candidate == AdmissionFixture.item)
        #expect(try fixture.selection.target.number == 7)
    }

    @Test func linkedGrantPreservesWhichObjectIsThePull() throws {
        let a = Candidate(item: "example/review#17", pullRequest: "example/review#7", requirements: [])
        let b = Candidate(item: "example/review#7", pullRequest: "example/review#17", requirements: [])
        let first = SelectionScope(project: "review", candidates: [a, unrelated], exclusions: [])
        let other = SelectionScope(project: "review", candidates: [b, unrelated], exclusions: [])
        #expect(!first.equivalent(to: other))
    }
}

extension Transactions {
    @Test(arguments: [true, false])
    func restrictionUsesTransactionCurrentFacts(_ revoke: Bool) throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let initial = try fixture.delegate([AdmissionFixture.item])
        let restriction: Change = revoke ? .revoke(Revocation(grant: initial)) : .pause
        let delayed = try fixture.prepare(restriction).decide()
        let expansion = try fixture.prepare(fixture.delegated(initial)).decide()
        let unrelated = try fixture.delegate([Candidate(item: "example/review#8", requirements: [])])
        for _ in 0..<3 {
            #expect(try fixture.submit(.revoke(Revocation(grant: UUID()))).kind == .refused)
        }
        if revoke { try fixture.submit(.pause) }
        let current = try fixture.records
        guard case .recorded(let receipt, let saved) = try fixture.environment.persist(delayed) else {
            Issue.record("Intervening receipts prevented a restriction.")
            return
        }
        #expect(receipt.kind == .committed)
        #expect(receipt.revision == current.revision + 1)
        #expect(saved.authorityRevision == current.authorityRevision + 1)
        #expect(saved.paused)
        #expect(saved.grants.contains { $0.id == unrelated && $0.revokedAt == nil })
        #expect(saved.grants.contains { $0.id == initial && ($0.revokedAt != nil) == revoke })
        #expect(try fixture.portfolio.lookup(delayed.input.instruction) == receipt)
        #expect(try fixture.submit(restriction, id: delayed.input.instruction.request) == receipt)
        if case .recorded = try fixture.environment.persist(expansion) {
            Issue.record("A stale expansion crossed an intervening restriction.")
        }
        #expect(try fixture.records == saved)
    }
}
