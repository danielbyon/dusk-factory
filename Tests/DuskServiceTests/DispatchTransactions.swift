import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

extension AdmissionFixture {
    func plan(capacity: Int = 1) throws -> DispatchPlan {
        let plan = try records.nextClaim(at: time, id: UUID(), capacity: capacity, supports: { _ in true })
        return try #require(plan)
    }

    func claim(capacity: Int = 1) throws -> Attempt {
        let before = try plan(capacity: capacity)
        let after = try portfolio.claim(before, capacity: capacity, supports: { _ in true }, request: UUID(), now: { time })
        return try #require(after.dispatch.attempts.last)
    }

    func explicitPermission(until: Int64, scratch: ScratchScope? = nil) throws -> Permission<AssignmentScope> {
        let task = try task
        let scope = AssignmentScope(
            task: task.id, revision: task.revision, head: task.target.head.commit,
            recipient: task.agreement.responsible, responsibility: scratch == nil ? .readOnlyReview : .controlledAppend,
            evidence: task.agreement.evidence, scratch: scratch)
        return try Permission(expected: expected, scope: scope, validUntil: until, useLimit: 1)
    }

    func controlled(_ change: Change, scope: ScratchScope) throws -> Reply {
        var input = try prepare(change)
        input.permittedScratch = scope
        guard case .recorded(let reply, _) = try environment.persist(input.decide()) else { throw DuskError.stale }
        return reply
    }
}

extension Attempt {
    func report(
        _ disposition: ReceiverReport.Disposition = .accepted,
        active: Bool = false, terminal: ReceiverReport.Result? = nil,
        closed: Bool = false, stopped: Bool = false, sequence: Int = 0,
        gap: Bool = false, events: [MaterialEvent] = []
    ) throws -> ReceiverReport {
        try ReceiverReport(major: 1, key: order.identity, disposition: disposition,
                           active: active, result: terminal, launchClosed: closed, stopped: stopped,
                           highWater: sequence, stream: closed ? .ended : .open,
                           observationGap: gap, events: events)
    }

    func proof(_ effect: EffectObservation.Effect, _ writers: EffectObservation.Writers) throws -> EffectObservation {
        try EffectObservation(key: order.identity, effect: effect, writers: writers,
                              reference: "independent observation", targetMatches: true)
    }
}

@Suite struct DispatchTransactions {
    @Test func unrelatedPermissionDoesNotStrandAnAuthorizedRetry() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let original = try f.claim()
        let unresolved = try AttemptObservation(report: original.report(terminal: .succeeded, closed: true),
                                                proof: original.proof(.ambiguous, .clear))
        try f.portfolio.observe(original.id, unresolved, request: UUID(), time: 100)
        let grant = try RetryPermission(expected: f.expected, operation: original.operation, attempt: original.id,
                                        validUntil: 150, acknowledgeDuplicate: true)
        #expect(try f.submit(.authorizeRetry(grant)).kind == .committed)
        let next = try f.claim()
        _ = try f.delegate([Candidate(item: AdmissionFixture.name + "#8", requirements: [])])
        #expect(try f.records.authorityRevision > next.order.authorityRevision)
        var sends = 0
        let saved = try f.portfolio.initiate(next, request: UUID(), now: { 101 }) { sends += 1 }
        #expect(sends == 1 && saved.dispatch.latest(next.operation)?.delivery == .dispatched)
        #expect(saved.dispatch.retries[original.id]?.consumedBy == next.id)
        #expect(!saved.dispatch.canStart(original.operation, at: 102))
    }

    @Test func excludedClaimRequiresFreshExplicitRetryAuthority() throws {
        let file: Fixture
        let first: Attempt
        let excluded: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            first = try f.claim()
            let ambiguous = try AttemptObservation(report: first.report(terminal: .succeeded, closed: true),
                                                   proof: first.proof(.ambiguous, .clear))
            try f.portfolio.observe(first.id, ambiguous, request: UUID(), time: 100)
            let initial = try RetryPermission(expected: f.expected, operation: first.operation, attempt: first.id,
                                              validUntil: 125, acknowledgeDuplicate: true)
            #expect(try f.submit(.authorizeRetry(initial)).kind == .committed)
            excluded = try f.claim()
            let noSend = try AttemptObservation(report: excluded.report(.excluded, closed: true),
                                                 proof: excluded.proof(.absent, .clear))
            try f.portfolio.observe(excluded.id, noSend, request: UUID(), time: 120)
            #expect(try !f.records.dispatch.canStart(first.operation, at: 121))
            file = f.fixture
        }
        var f = try AdmissionFixture(file)
        f.time = 130
        let stale = try RetryPermission(expected: f.expected, operation: first.operation, attempt: first.id,
                                        validUntil: 200, acknowledgeDuplicate: true)
        #expect(try f.submit(.authorizeRetry(stale)).kind == .refused)
        let permit = try RetryPermission(expected: f.expected, operation: first.operation, attempt: excluded.id,
                                         validUntil: 200, acknowledgeDuplicate: true)
        let request = UUID()
        let reply = try f.submit(.authorizeRetry(permit), id: request)
        try #require(reply.kind == .committed)
        #expect(try f.submit(.authorizeRetry(permit), id: request) == reply)
        let claim = try f.claim()
        #expect(claim.order.predecessor == excluded.id && claim.order.retryRevision == reply.revision)
        #expect(claim.possiblyDuplicated && claim.operation == first.operation)
        #expect(try f.records.dispatch.retries[first.id]?.consumedBy == excluded.id)
        #expect(try f.records.dispatch.retries[excluded.id]?.consumedBy == claim.id)
        #expect(try !f.records.allowsHandoff(claim, at: 200))
        #expect(try f.records.allowsHandoff(claim, at: 131))
        let confirmed = try AttemptObservation(proof: first.proof(.verified, .clear))
        let saved = try f.portfolio.observe(first.id, confirmed, request: UUID(), time: 132)
        #expect(!saved.allowsHandoff(claim, at: 132))
        #expect(!saved.dispatch.canStart(first.operation, at: 133))
    }

    @Test func renewalPreservesOriginalAndReplaysOnce() async throws {
        let fixture: Fixture
        let request = UUID()
        let original: Intent
        let first: Reply
        let next: Reply
        do {
            var f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment(), id: request)
            original = try #require(f.records.intents.first)
            first = try #require(try f.portfolio.receipt(request))
            #expect(try f.submit(f.assignment()).kind == .refused)
            f.time = 500
            #expect(try !f.gate().verified)
            let grant = try f.explicitPermission(until: 750)
            let prepared = try f.prepare(.authorizeAssignment(grant))
            let before = await f.snapshot()
            #expect(throws: DuskError.held) {
                try f.portfolio.commit(prepared.decide(), now: { 500 }) { throw DuskError.held }
            }
            let rolledBack = await f.snapshot()
            #expect(before == rolledBack)
            guard case .recorded(let receipt, _) = try f.environment.persist(prepared.decide()) else {
                throw DuskError.stale
            }
            next = receipt
            #expect(receipt.kind == .committed)
            #expect(receipt.reference == original.operation.uuidString)
            #expect(try f.portfolio.lookup(prepared.instruction) == next)
            #expect(try f.gate().verified)
            #expect(try f.records.intents == [original])
            #expect(try f.records.dispatch.renewals.count == 1)
            #expect(try f.records.uses.filter { $0.operation == original.operation }.count == 2)
            #expect(try f.records.binding(original)?.remaining(in: f.records) == 0)
            #expect(try f.portfolio.receipt(request) == first)
            #expect(try f.submit(.revoke(Revocation(grant: original.permission))).kind == .committed)
            #expect(try !f.gate().verified)
            f.time = 751
            #expect(try f.submit(.authorizeAssignment(f.explicitPermission(until: 850))).kind == .refused)
            fixture = f.fixture
        }
        let reopened = try Portfolio(fixture.reference)
        #expect(try reopened.receipt(request) == first)
        #expect(try reopened.receipt(#require(next.requestID)) == next)
        #expect(try reopened.load().intents == [original])
    }

    @Test func changedEffectNeedsANamedSuccessorAndSeparateAuthority() throws {
        let file: Fixture
        let old: Intent
        let replacement: Intent
        do {
            var f = try AdmissionFixture()
            try f.admit()
            let first = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 256)
            let other = ScratchScope(run: first.run, resource: UUID(), maximumBytes: 256)
            let initial = try Change.authorizeAssignment(f.explicitPermission(until: 125, scratch: first))
            #expect(try f.submit(initial).kind == .refused)
            #expect(try f.controlled(initial, scope: other).kind == .refused)
            #expect(try f.controlled(initial, scope: first).kind == .committed)
            old = try #require(f.records.intents.first)
            let stale = try f.plan()
            f.time = 126
            let changed = try f.explicitPermission(until: 200, scratch: other)
            #expect(try f.controlled(.authorizeAssignment(changed), scope: other).kind == .refused)
            let wrong = Replacement(predecessor: UUID(), permission: changed)
            #expect(try f.controlled(.replaceAssignment(wrong), scope: other).kind == .refused)
            let valid = Replacement(predecessor: old.operation, permission: changed)
            #expect(try f.controlled(.replaceAssignment(valid), scope: other).kind == .committed)
            #expect(throws: DuskError.stale) {
                try f.portfolio.claim(stale, capacity: 1, supports: { _ in true }, request: UUID(), now: { 126 })
            }
            replacement = try #require(try f.records.currentIntent(for: old.scope.task))
            #expect(old.operation != replacement.operation)
            #expect(try f.records.dispatch.successors == [old.operation: replacement.operation])
            #expect(try f.plan().attempt.operation == replacement.operation)
            file = f.fixture
        }
        let reopened = try Portfolio(file.reference)
        let facts = try reopened.load()
        #expect(facts.intents == [old, replacement])
        #expect(try OperationInspection(facts, operation: old.operation, at: 127).supersededBy == replacement.operation)
        #expect(try OperationInspection(facts, operation: replacement.operation, at: 127).replaces == old.operation)
        #expect(!facts.dispatchAllowed(old.operation, at: 127))
    }

    @Test func uncertainClaimHoldsRenewalReplacementAndResource() throws {
        var f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        f.time = 501
        let grant = try f.explicitPermission(until: 900)
        #expect(try f.submit(.authorizeAssignment(grant)).kind == .refused)
        let replacement = Replacement(predecessor: claim.operation, permission: grant)
        #expect(try f.submit(.replaceAssignment(replacement)).kind == .refused)
        #expect(try f.records.dispatch.reservations.count == 2)
        let absent = try AttemptObservation(report: claim.report(.unknown), proof: claim.proof(.absent, .clear))
        try f.portfolio.observe(claim.id, absent, request: UUID(), time: 502)
        #expect(try !f.records.dispatch.provenUnsent(claim.operation))
        let exclusion = try AttemptObservation(report: claim.report(.excluded, closed: true),
                                               proof: claim.proof(.absent, .clear))
        try f.portfolio.observe(claim.id, exclusion, request: UUID(), time: 503)
        #expect(try f.records.dispatch.provenUnsent(claim.operation))
        #expect(try f.records.dispatch.reservations.isEmpty)
        f.time = 504
        #expect(try f.submit(.authorizeAssignment(grant)).kind == .committed)
        let fresh = try f.claim()
        #expect(fresh.id != claim.id && fresh.operation == claim.operation)
        #expect(fresh.order.permission != claim.order.permission)
    }

    @Test func excludedRetryDoesNotRestoreTheOriginalAuthority() throws {
        let file: Fixture
        let accepted: Attempt
        let excluded: Attempt
        let permission: RetryPermission
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            accepted = try f.claim()
            let unresolved = try AttemptObservation(
                report: accepted.report(terminal: .succeeded, closed: true),
                proof: accepted.proof(.ambiguous, .clear))
            try f.portfolio.observe(accepted.id, unresolved, request: UUID(), time: 100)
            #expect(try !f.records.dispatch.canStart(accepted.operation, at: 100))
            permission = try RetryPermission(expected: f.expected, operation: accepted.operation, attempt: accepted.id,
                                             validUntil: 150, acknowledgeDuplicate: true)
            #expect(try f.submit(.authorizeRetry(permission)).kind == .committed)
            excluded = try f.claim()
            #expect(accepted.id != excluded.id && accepted.operation == excluded.operation)
            #expect(excluded.order.predecessor == accepted.id)
            #expect(excluded.order.retryRevision != nil)
            let noSend = try AttemptObservation(report: excluded.report(.excluded, closed: true),
                                                 proof: excluded.proof(.absent, .clear))
            try f.portfolio.observe(excluded.id, noSend, request: UUID(), time: 101)
            #expect(try !f.records.dispatch.canStart(accepted.operation, at: 101))
            #expect(try !f.gate().next.contains("No worker has been started"))
            file = f.fixture
        }
        let reopened = try Portfolio(file.reference)
        let facts = try reopened.load()
        let view = try OperationInspection(facts, operation: accepted.operation, at: 151)
        #expect(view.possibleDuplication && !view.eligible)
        #expect(view.retryPermissions == [permission])
        #expect(facts.dispatch.retries[accepted.id]?.consumedBy == excluded.id)
        #expect(facts.dispatch.latest(accepted.operation)?.provenUnsent == true)
        #expect(!facts.dispatch.provenUnsent(accepted.operation))
        #expect(try facts.nextClaim(at: 151, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
        let confirmed = try AttemptObservation(proof: accepted.proof(.verified, .clear))
        let settled = try reopened.observe(accepted.id, confirmed, request: UUID(), time: 152)
        #expect(settled.dispatch.success(accepted.operation))
        #expect(!settled.dispatch.canStart(accepted.operation, at: 152))
    }

    @Test func observationCancellationDoesNotReleaseAnActiveWriter() throws {
        let file: Fixture
        let attempt: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            attempt = try f.claim()
            let terminal = try AttemptObservation(
                report: attempt.report(terminal: .succeeded, closed: true),
                proof: attempt.proof(.unknown, .present))
            try f.portfolio.observe(attempt.id, terminal, request: UUID(), time: 101)
            let cancelling = ExecutionClient(
                capacity: 1, supports: { _ in false }, permitsScratch: { _ in false },
                connect: { _ in throw CancellationError() },
                observe: { _ in Issue.record("Observation continued after cancellation"); throw CancellationError() })
            let effects = DispatchEffects(portfolio: f.portfolio, client: cancelling, observer: DispatchObserver(),
                                          now: { 102 }, uuid: .init { UUID() })
            let lost = try effects.reconcile(attempt.id)
            #expect(lost.dispatch.latest(attempt.operation)?.contact == .cancelled)
            #expect(lost.dispatch.freeSlot(capacity: 1) == 0)
            #expect(lost.dispatch.reservations == [attempt.order.writerKeys[0]: attempt.id])
            file = f.fixture
        }
        let portfolio = try Portfolio(file.reference)
        let pending = try portfolio.load()
        #expect(pending.dispatch.reservations.count == 1)
        let partial = try AttemptObservation(proof: attempt.proof(.partial, .clear),
                                             prior: pending.dispatch.latest(attempt.operation))
        let revised = try portfolio.observe(attempt.id, partial, request: UUID(), time: 103)
        let original = try #require(revised.dispatch.latest(attempt.operation))
        #expect(original.terminal == .succeeded && original.observer?.effect == .partial)
        #expect(!original.verified && !original.mayRetry && !original.needsInspection)
        #expect(revised.dispatch.reservations.isEmpty)
        #expect(!revised.dispatch.canStart(attempt.operation, at: 104))
    }

    @Test func claimRollbackAndCompetingDiscoveries() async throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try f.plan()
        let other = try f.plan()
        let before = await f.snapshot()
        #expect(throws: DuskError.held) {
            try f.portfolio.claim(first, capacity: 1, supports: { _ in true }, request: UUID(), now: { 100 }) {
                throw DuskError.held
            }
        }
        let after = await f.snapshot()
        #expect(before == after)
        let wins = await withTaskGroup(of: Bool.self) { group in
            for plan in [first, other] {
                group.addTask {
                    (try? f.portfolio.claim(plan, capacity: 1, supports: { _ in true }, request: UUID(), now: { 100 })) != nil
                }
            }
            var count = 0
            for await won in group where won { count += 1 }
            return count
        }
        #expect(wins == 1)
        let facts = try f.records
        #expect(facts.dispatch.attempts.count == 1)
        #expect(facts.dispatch.reservations.count == 2)
        #expect(try facts.nextClaim(at: 100, id: UUID(), capacity: 2, supports: { _ in true }) == nil)
    }
}
