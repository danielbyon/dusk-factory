import ComposableArchitecture
import CustomDump
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct Transactions {
    private enum Interruption: Error { case beforeCommit }

    private func interrupt(_ fixture: AdmissionFixture, _ change: Change) async throws -> Prepared {
        let input = try fixture.prepare(change)
        let before = await fixture.snapshot()
        let proposed = input.decide()
        #expect(proposed.refusal == nil)
        #expect(throws: Interruption.beforeCommit) {
            try fixture.portfolio.commit(proposed, now: { fixture.time }) { throw Interruption.beforeCommit }
        }
        let after = await fixture.snapshot()
        expectNoDifference(after, before)
        #expect(try fixture.portfolio.receipt(input.instruction.request) == nil)
        return input
    }

    @Test func rollbackAndResumeEveryBoundary() async throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let selectionGrant = try fixture.delegate([AdmissionFixture.item])
        let choice = try await interrupt(fixture, fixture.delegated(selectionGrant))
        #expect(try fixture.records.selections.isEmpty)
        #expect(try fixture.records.uses.isEmpty)
        guard case .recorded(let receipt, let saved) = try fixture.environment.persist(choice.decide()) else {
            Issue.record("Selection did not commit")
            return
        }
        #expect(saved.uses.count == 1)
        #expect(saved.uses.first?.operation == saved.selections.first?.id)
        #expect(try fixture.portfolio.lookup(choice.instruction) == receipt)
        let admission = try await interrupt(fixture, .admit(fixture.allowAdmission()))
        #expect(try fixture.records.tasks.isEmpty)
        #expect(try fixture.records.obligations.isEmpty)
        #expect(try fixture.selection.id == saved.selections.first?.id)
        _ = try fixture.environment.persist(admission.decide())
        let beforeAssignment = try fixture.records
        #expect(beforeAssignment.obligations.count == 1)
        #expect(beforeAssignment.uses.count == 2)
        let assignment = try await interrupt(fixture, fixture.assignment())
        #expect(try fixture.records.intents.isEmpty)
        #expect(try fixture.records.grants == beforeAssignment.grants)
        _ = try fixture.environment.persist(assignment.decide())
        let final = try fixture.records
        #expect(final.intents.count == 1)
        #expect(final.uses.count == 3)
        #expect(final.intents.first?.operation == final.uses.last?.operation)
        #expect(final.intents.first?.permission == final.grants.last?.id)
    }

    @Test func deadlinePassedBetweenObservationAndCommit() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let permission = try fixture.delegate([AdmissionFixture.item], until: 101)
        let prepared = try fixture.prepare(fixture.delegated(permission))
        let before = try fixture.records
        guard case .stale = try fixture.portfolio.commit(prepared.decide(), now: { 101 }) else {
            Issue.record("Selection used a permission after expiry")
            return
        }
        expectNoDifference(try fixture.records, before)
        #expect(try fixture.portfolio.receipt(prepared.instruction.request) == nil)
        var later = fixture
        later.time = 101
        #expect(try later.submit(prepared.instruction.change, id: prepared.instruction.request).kind == .refused)
        #expect(try later.records.uses.isEmpty)
        #expect(try later.records.selections.isEmpty)
    }

    @Test func aliasesAndConcurrentProposals() throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let first = try fixture.prepare(.select(Choice(
            expected: fixture.expected, project: "review", candidate: AdmissionFixture.item)))
        let linked = Candidate(
            item: "https://github.com/example/review/issues/17",
            pullRequest: "https://github.com/example/review/pull/7", requirements: [])
        let second = try fixture.prepare(.select(Choice(expected: fixture.expected, project: "review", candidate: linked)))
        _ = try fixture.environment.persist(first.decide())
        guard case .stale = try fixture.environment.persist(second.decide()) else {
            Issue.record("An obsolete projection overwrote the winning selection")
            return
        }
        let replay = try fixture.submit(second.instruction.change)
        #expect(replay.reference == first.newID.uuidString)
        #expect(try fixture.records.selections.count == 1)
        let admission = try fixture.allowAdmission()
        let proposals = try (0...1).map { _ in try fixture.prepare(.admit(admission)) }
        _ = try fixture.environment.persist(proposals[0].decide())
        guard case .stale = try fixture.environment.persist(proposals[1].decide()) else {
            Issue.record("Two admission proposals committed")
            return
        }
        let duplicate = try Admission(
            expected: fixture.expected, selection: admission.selection, revision: admission.revision,
            grant: admission.grant)
        #expect(try fixture.submit(.admit(duplicate)).reference == fixture.task.id.uuidString)
        #expect(try fixture.records.tasks.count == 1)
        #expect(try fixture.records.obligations.count == 1)
        #expect(try fixture.records.uses.count == 1)
        #expect(try fixture.records.intents.isEmpty)
    }

    @Test func pendingAndWithheldPermissionSurviveRestart() throws {
        let disk: Fixture
        let original: Records
        do {
            var fixture = try AdmissionFixture()
            disk = fixture.fixture
            fixture.repository = AdmissionFixture.stub(verified: false)
            try fixture.register()
            try fixture.select()
            let request = try fixture.allowAdmission()
            #expect(try fixture.submit(.admit(request)).kind == .refused)
            let view = try Inspection(fixture.records, id: nil, time: 100)
            #expect(view.managedCount == 0)
            #expect(view.pending.count == 1)
            #expect(view.pending.first?.reason.contains("delivery missing") == true)
            #expect(try fixture.records.uses.isEmpty)
            fixture.repository = AdmissionFixture.stub()
            let refresh = try Refresh(selection: fixture.selection.id)
            #expect(try fixture.submit(.refresh(refresh)).kind == .committed)
            #expect(try fixture.submit(.admit(request)).kind == .refused)
            let current = try fixture.allowAdmission()
            #expect(try fixture.submit(.admit(current)).kind == .committed)
            original = try fixture.records
        }
        let reopened = try AdmissionFixture(disk)
        expectNoDifference(try reopened.records, original)
        let view = try Inspection(reopened.records, id: nil, time: 100)
        #expect(view.pending.isEmpty)
        #expect(view.reviews.first?.authorized.evidence == "Missing assignment grant.")
        #expect(view.reviews.first?.obligations.first?.disposition == .required)
        #expect(try reopened.records.intents.isEmpty)
        let obligation = try #require(reopened.records.obligations.first)
        #expect(!obligation.trigger.isEmpty && !obligation.nextCheck.isEmpty && !obligation.gatedAction.isEmpty)
        #expect(obligation.responsible == AdmissionFixture.owner)
        #expect(!obligation.dependencies.isEmpty)
        #expect(obligation.evidence == AdmissionFixture.agreement.evidence)
        #expect(obligation.scope == (try reopened.task.target))
    }

    @Test func lostReplyThenRevocation() async throws {
        let disk: Fixture
        let original: Reply
        let id = UUID()
        let request: OwnerRequest
        do {
            let fixture = try AdmissionFixture()
            disk = fixture.fixture
            try fixture.admit()
            let change = try fixture.assignment()
            guard case .authorizeAssignment(let permit) = change else { return }
            request = try OwnerRequest(command: .authorizeAssignment, input: Wire.encode(permit), requestID: id)
            original = try fixture.submit(change, id: id)
            let grant = try #require(fixture.records.intents.first?.permission)
            #expect(try fixture.submit(.revoke(Revocation(grant: grant))).kind == .committed)
        }
        var restarted = try AdmissionFixture(disk)
        restarted.time = 800
        restarted.repository = RepositoryClient(
            register: { _, _ in throw DuskError.observation },
            observe: { _, _, _, _ in
                Issue.record("An identical replay must not consult GitHub")
                throw DuskError.observation
            })
        let job = Job(id: UUID(), caller: OwnerID.current, request: request, reply: { _ in })
        let before = await restarted.snapshot()
        guard case .reply(let recovered) = try restarted.environment.prepare(job) else {
            Issue.record("Lost receipt was not recovered")
            return
        }
        expectNoDifference(recovered, original)
        #expect(try restarted.portfolio.receipt(id) == original)
        let changed = try Instruction(caller: OwnerID.current, request: id, change: .pause)
        #expect(throws: DuskError.conflict) { try restarted.portfolio.lookup(changed) }
        #expect(throws: DuskError.unauthorized) {
            try Instruction(caller: "worker", request: id, change: .pause)
        }
        #expect(try !restarted.gate().verified)
        #expect(try restarted.records.intents.count == 1)
        #expect(try restarted.records.uses.count == 2)
        let after = await restarted.snapshot()
        expectNoDifference(after, before)
    }

    @Test @MainActor func reducerPublishesOnlyCommittedRevisions() async throws {
        let fixture = try AdmissionFixture()
        let initial = try fixture.records
        let store = TestStore(initialState: Engine.State(committed: initial), useMainSerialExecutor: false) {
            Engine()
        } withDependencies: {
            fixture.install(in: &$0)
        }
        let request = OwnerRequest(command: .pause, input: Data(), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { reply in
            #expect(reply.kind == .committed)
        }
        await store.send(.submitted(job, retries: 2)) { $0.pending.insert(job.id) }
        await store.receive(\.observed)
        await store.receive(\.finished) {
            $0.pending.remove(job.id)
            $0.committed = (try? fixture.records) ?? initial
        }
        #expect(store.state.committed.paused)
        await store.send(.finished(UUID(), initial))
        #expect(store.state.committed.revision == 2)
        await store.finish()
    }
}

extension Transactions {
    @Test @MainActor func recoveredReceiptSurvivesAnUnavailableProjection() async throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        try fixture.select()
        let input = try fixture.prepare(.pause)
        let request = OwnerRequest(command: .pause, input: Data(), requestID: input.instruction.request)
        let original = try fixture.submit(.pause, id: input.instruction.request)
        let committed = try fixture.records
        let body = try await fixture.portfolio.database.write { db in
            let body = try Data.fetchOne(db, sql: "SELECT body FROM settings WHERE revision=1")
            let saved = try #require(body)
            try db.execute(sql: "UPDATE settings SET body=X'00' WHERE revision=1")
            return saved
        }
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { reply in
            #expect(reply == original)
        }
        let store = TestStore(initialState: Engine.State(committed: input.current, pending: [job.id]), useMainSerialExecutor: false) {
            Engine()
        } withDependencies: {
            fixture.install(in: &$0)
        }
        await store.send(.observed(job, input, retries: 2))
        await store.receive(\.finished) { $0.pending.remove(job.id) }
        await store.finish()
        #expect(store.state.committed == input.current)
        let status = OwnerRequest(command: .status, input: Data())
        #expect(throws: (any Error).self) {
            try fixture.portfolio.inspect(status, caller: OwnerID.current, time: 100)
        }
        let receipt = try OwnerRequest(command: .receipt, input: Wire.encode(input.instruction.request))
        #expect(try fixture.portfolio.inspect(receipt, caller: OwnerID.current, time: 100) == original)
        let other = try Instruction(caller: OwnerID.current, request: UUID(), change: .pause)
        let missing = Prepared(instruction: other, current: input.current, findings: Findings(), time: 100,
                               newID: UUID(), operation: UUID())
        #expect(throws: DuskError.uncertain) { try fixture.environment.persist(missing.decide()) }

        try await fixture.portfolio.database.write { db in
            try db.execute(sql: "UPDATE settings SET body=? WHERE revision=1", arguments: [body])
        }
        let controller = try withDependencies(fixture.install) { try Controller(facts: fixture.records) }
        #expect(await controller.submit(request, caller: OwnerID.current) == original)
        #expect(try fixture.records == committed)
        try await controller.reconcile()
        #expect(try fixture.records.revision == committed.revision + 1)
        #expect(try fixture.records.paused)

        // Two controllers here represent successive startup attempts. The
        // second sees the reconciler's receipt, but still has the old facts.
        let id = UUID()
        func startup(_ facts: Records) throws -> Controller {
            try withDependencies {
                fixture.install(in: &$0)
                $0.uuid = .constant(id)
            } operation: { try Controller(facts: facts) }
        }
        let prior = try fixture.records
        try await startup(prior).reconcile()
        let latest = try fixture.records
        await #expect(throws: DuskError.storage) { try await startup(prior).reconcile() }
        try await startup(latest).reconcile()
        #expect(try fixture.records == latest)
    }
}
