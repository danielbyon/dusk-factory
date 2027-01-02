import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

extension AdmissionFixture {
    /// A different pull request still shares the checkout. Register a second
    /// repository when the test needs an independent writer.
    mutating func registerOtherCheckout() throws -> Project {
        let repo = Repository(id: 100, name: "example/other", defaultBranch: "main")
        let checkout = Checkout(host: "Mac", root: "/other", gitDirectory: "/other/.git", commonDirectory: "/other/.git",
                                branch: "topic", origin: "https://github.com/" + repo.name, commit: Self.head, tree: Self.tree)
        let other = Project(id: "other", repository: repo, primaryBranch: "main", account: "example",
                            checkout: checkout, routing: Self.project.routing)
        let original = repository
        repository = RepositoryClient(register: { _, _ in [Self.project, other] }, observe: { project, item, all, progress in
            guard project == other else { return try original.observe(project, item, all, &progress) }
            let number = try GitHubItem(item.item).number
            let target = Target(
                repository: repo.id, pullID: "other-\(number)", number: number,
                base: PullSide(repository: repo.id, name: repo.name, branch: "main", commit: Self.head, tree: Self.tree),
                head: PullSide(repository: repo.id, name: repo.name, branch: "topic", commit: Self.head, tree: Self.tree),
                checkout: checkout, issueID: nil, state: .open)
            return ReviewObservation(target: target, created: "2026-02-01T00:00:00Z", prerequisites: [])
        })
        let mapping = ProjectSettings(id: other.id, repository: repo.name, checkout: checkout.root)
        let settings = Settings(format: 1, account: "example", projects: Self.settings.projects + [mapping])
        let change = try Registration(history: fixture.reference.history, revision: records.settingsRevision,
                                      path: "/settings.json", settings: settings)
        try #require(submit(.register(change)).kind == .committed)
        return other
    }

    func assignAnotherReview(priority: Int = 0, project: Project = project, number: Int = 8,
                             operation: UUID? = nil) throws -> UUID {
        let candidate = Candidate(item: project.repository.name + "#\(number)", requirements: [], priority: priority)
        let selection = try Choice(expected: expected, project: project.id, candidate: candidate)
        try #require(submit(.select(selection)).kind == .committed)
        let choice = try #require(records.selections.last)
        let admission = AdmissionScope(selection: choice.id, revision: choice.revision, head: choice.target.head.commit,
                                       agreement: Self.agreement)
        let grant = UUID()
        try submit(.authorizeAdmission(Permission(expected: expected, scope: admission, validUntil: 500, useLimit: 1)),
                   newID: grant)
        try submit(.admit(Admission(expected: expected, selection: choice.id, revision: choice.revision, grant: grant)))
        let task = try #require(records.tasks.last)
        try #require(task.selection == choice.id)
        let scope = AssignmentScope(task: task.id, revision: task.revision, head: task.target.head.commit,
                                    recipient: task.agreement.responsible, responsibility: .readOnlyReview,
                                    evidence: task.agreement.evidence)
        let request = try Permission(expected: expected, scope: scope, validUntil: 500, useLimit: 1)
        if let operation {
            let input = try prepare(.authorizeAssignment(request))
            let fixed = Prepared(instruction: input.instruction, current: input.current, findings: input.findings,
                                 time: time, newID: input.newID, operation: operation)
            guard case .recorded(let reply, _) = try environment.persist(fixed.decide()) else { throw DuskError.stale }
            try #require(reply.kind == .committed)
        } else {
            try #require(submit(.authorizeAssignment(request)).kind == .committed)
        }
        return try #require(try records.currentIntent(for: task.id)).operation
    }

    @discardableResult
    func exclude(_ claim: Attempt, stream: ReceiverReport.Stream = .open) throws -> Attempt {
        let report = try ReceiverReport(major: 1, key: claim.order.identity, disposition: .excluded,
                                        active: false, result: nil, launchClosed: true, stopped: false,
                                        highWater: 0, stream: stream, observationGap: false, events: [])
        let closed = try AttemptObservation(report: report, proof: claim.proof(.absent, .clear))
        let facts = try portfolio.observe(claim.id, closed, request: UUID(), time: time)
        let prior = try #require(facts.dispatch.latest(claim.operation))
        try #require(prior.id == claim.id && prior.provenUnsent)
        return prior
    }

    func retry(_ claim: Attempt, until expiry: Int64, acknowledge: Bool = true) throws -> RetryPermission {
        try RetryPermission(expected: expected, operation: claim.operation, attempt: claim.id,
                            validUntil: expiry, acknowledgeDuplicate: acknowledge)
    }

    func ambiguousAttempt(requirements: [Int] = []) throws -> Attempt {
        if requirements.isEmpty {
            try admit()
        } else {
            try register()
            let terms = requirements.map { number in
                Requirement(issue: "example/review#\(number)", outcome: .mergedDelivery,
                            delivery: "example/review#8", head: Self.head)
            }
            try select(Candidate(item: Self.item.item, requirements: terms))
            let admission = try allowAdmission()
            try #require(submit(.admit(admission)).kind == .committed)
        }
        try submit(assignment())
        let first = try claim()
        let input = try AttemptObservation(report: first.report(terminal: .succeeded, closed: true),
                                           proof: first.proof(.ambiguous, .clear))
        try portfolio.observe(first.id, input, request: UUID(), time: time)
        return first
    }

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
    @Test func freshWriterDoubtSuspendsAnUnusedRetry() throws {
        let file: Fixture
        let accepted: Attempt
        do {
            let f = try AdmissionFixture()
            let claim = try f.ambiguousAttempt()
            accepted = try #require(f.records.dispatch.latest(claim.operation))
            try f.submit(.authorizeRetry(f.retry(accepted, until: 150)))
            try #require(f.records.dispatch.canStart(claim.operation, at: 101))
            let adverse = try AttemptObservation(proof: accepted.proof(.ambiguous, .present), prior: accepted)
            let held = try f.portfolio.observe(claim.id, adverse, request: UUID(), time: 102)
            #expect(!held.dispatch.canStart(claim.operation, at: 102))
            #expect(held.dispatch.eligibleSince[claim.operation] == nil)
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        #expect(try !f.records.dispatch.canStart(accepted.operation, at: 103))
        let input = try f.records.dispatch.observation(for: accepted, proof: accepted.observer)
        let restored = try f.portfolio.observe(accepted.id, input, request: UUID(), time: 104)
        #expect(restored.dispatch.eligibleSince[accepted.operation] == 104)
        #expect(restored.dispatch.canStart(accepted.operation, at: 104))
        #expect(restored.dispatch.retries[accepted.id]?.consumedBy == nil)
    }

    @Test func expiredUnusedRetryNeedsFreshExplicitPermission() throws {
        let file: Fixture
        let original: Attempt
        let expired: RetryPermission
        let first: Reply
        let replacement: RetryPermission
        let second: Reply
        let claim: Attempt
        do {
            let f = try AdmissionFixture()
            original = try f.ambiguousAttempt()
            expired = try f.retry(original, until: 120)
            first = try f.submit(.authorizeRetry(expired))
            try #require(first.kind == .committed)
            #expect(try f.submit(.authorizeRetry(f.retry(original, until: 180))).kind == .refused)
            file = f.fixture
        }
        do {
            var f = try AdmissionFixture(file)
            f.time = 130
            #expect(try !f.records.dispatch.canStart(original.operation, at: f.time))
            #expect(try f.submit(.authorizeRetry(expired)).kind == .refused)
            #expect(try f.submit(.authorizeRetry(f.retry(original, until: 160, acknowledge: false))).kind == .refused)
            replacement = try f.retry(original, until: 160)
            second = try f.submit(.authorizeRetry(replacement))
            try #require(second.kind == .committed)
            #expect(try f.submit(.authorizeRetry(expired), id: #require(first.requestID)) == first)
            #expect(try f.submit(.authorizeRetry(replacement), id: #require(second.requestID)) == second)
            #expect(throws: DuskError.conflict) {
                try f.submit(.authorizeRetry(replacement), id: #require(first.requestID))
            }
            #expect(try f.records.dispatch.eligibleSince[original.operation] == 130)
        }
        do {
            var f = try AdmissionFixture(file)
            f.time = 131
            let other = try f.plan()
            claim = try f.claim()
            #expect(claim.order.retryRevision == second.revision && claim.order.validUntil == 160)
            #expect(throws: DuskError.stale) {
                try f.portfolio.claim(other, capacity: 1, supports: { _ in true }, request: UUID(), now: { 131 })
            }
            #expect(try f.records.allowsHandoff(claim, at: 159))
            #expect(try !f.records.allowsHandoff(claim, at: 160))
            #expect(try f.submit(.authorizeRetry(f.retry(original, until: 200))).kind == .refused)
        }
        let f = try AdmissionFixture(file)
        let facts = try f.records
        let view = try OperationInspection(facts, operation: original.operation, at: 132)
        #expect(view.retryPermissions == [expired, replacement] && view.possibleDuplication)
        #expect(facts.dispatch.retries[original.id]?.consumedBy == claim.id)
        #expect(try f.portfolio.receipt(#require(first.requestID)) == first)
        #expect(try f.portfolio.receipt(#require(second.requestID)) == second)
        let success = try AttemptObservation(proof: original.proof(.verified, .clear))
        let saved = try f.portfolio.observe(original.id, success, request: UUID(), time: 133)
        #expect(!saved.allowsHandoff(claim, at: 133))
    }

    @Test func retryCannotOutliveItsAssignmentOrBypassARestriction() throws {
        var f = try AdmissionFixture()
        let original = try f.ambiguousAttempt()
        try f.submit(.authorizeRetry(f.retry(original, until: 120)))
        f.time = 130
        let stale = try f.retry(original, until: 180)
        try f.submit(.pause)
        #expect(try f.submit(.authorizeRetry(f.retry(original, until: 180))).kind == .refused)
        try f.submit(.resume(f.expected))
        #expect(try f.submit(.authorizeRetry(stale)).kind == .refused)
        f.time = 500
        #expect(try f.submit(.authorizeRetry(f.retry(original, until: 700))).kind == .refused)
        #expect(try f.submit(.authorizeAssignment(f.explicitPermission(until: 700))).kind == .refused)
    }

    @Test func retryWaitStartsWhenPermissionRestoresEligibility() throws {
        let file: Fixture
        let waiting: UUID
        let first: Attempt
        do {
            var f = try AdmissionFixture()
            first = try f.ambiguousAttempt()
            #expect(try f.records.dispatch.eligibleSince[first.operation] == nil)
            f.time = 110
            waiting = try f.assignAnotherReview()
            f.time = 120
            try #require(f.submit(.authorizeRetry(f.retry(first, until: 150))).kind == .committed)
            #expect(try f.records.dispatch.eligibleSince[first.operation] == 120)
            #expect(try f.records.dispatch.eligibleSince[waiting] == 110)
            file = f.fixture
        }
        var f = try AdmissionFixture(file)
        f.time = 125
        #expect(try f.plan().attempt.operation == waiting)
        f.time = 155
        try #require(f.submit(.authorizeRetry(f.retry(first, until: 200))).kind == .committed)
        #expect(try f.records.dispatch.eligibleSince[first.operation] == 155)
        #expect(try f.plan().attempt.operation == waiting)
    }

    @Test(arguments: [0, 1])
    func capacityWaitKeepsPriorityAndStableTies(_ priority: Int) throws {
        var f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try #require(f.records.intents.first).operation
        let second = try f.assignAnotherReview(priority: priority)
        let winner = priority == 1 || second.uuidString < first.uuidString ? second : first
        let waiting = winner == first ? second : first
        let claim = try f.claim()
        #expect(claim.operation == winner)
        #expect(try f.records.dispatch.eligibleSince[winner] == nil)
        f.time = 130
        #expect(try f.records.nextClaim(at: f.time, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
        try f.exclude(claim)
        #expect(try f.records.dispatch.eligibleSince[waiting] == 100)
        #expect(try f.records.dispatch.eligibleSince[winner] == 130)
        #expect(try f.plan().attempt.operation == (priority == 1 ? winner : waiting))
    }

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
        let closed = try #require(pending.dispatch.latest(attempt.operation))
        let partial = try pending.dispatch.observation(for: closed, proof: attempt.proof(.partial, .clear))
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

extension DispatchTransactions {
    /// Keep the original assignment and each renewal on one operation. Change
    /// a single stored fact only after the Owner decisions have committed.
    private func renewedAssignment(_ history: String, changing field: String = "") throws -> AdmissionFixture {
        var f = try AdmissionFixture.scripted()
        try f.admit()
        let original = try f.submit(f.assignment())
        let intent = try #require(f.records.intents.first)
        let first = intent.permission
        f.time = 500
        let request = try f.explicitPermission(until: 750)
        let renewal = try f.submit(.authorizeAssignment(request))
        try #require(renewal.kind == .committed && renewal.reference == intent.operation.uuidString)
        let second = try #require(f.records.binding(intent)).id
        try #require(first != second)
        if history.hasPrefix("multiple") {
            f.time = 750
            try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 950))).kind == .committed)
        }
        let revoked = history.hasSuffix("original") ? first : second
        if history.hasSuffix("original") || history.hasSuffix("second") {
            f.time += 1
            try #require(f.submit(.revoke(Revocation(grant: revoked))).kind == .committed)
        } else if history == "paused" {
            try #require(f.submit(.pause).kind == .committed)
        } else if history == "refused" {
            try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 850))).kind == .refused)
        }
        if field == "claimExpiry" { _ = try f.claim() }
        guard !field.isEmpty else { return f }
        let base = try #require(original.revision)
        let next = try #require(renewal.revision)
        let last = try f.records.revision
        try f.portfolio.database.write { db in
            func change(_ sql: String, _ parameters: StatementArguments) throws {
                try db.execute(sql: sql, arguments: parameters)
                try #require(db.changesCount == 1)
            }
            switch field {
            case "authority", "requestLimit", "expiry", "priorExpiry", "originalExpiry", "overlappingTerms", "claimExpiry":
                let revision = field == "originalExpiry" ? base : field == "expiry" && history == "multiple" ? last : next
                let data = try #require(try Data.fetchOne(db, sql: "SELECT normalized FROM receipts WHERE revision=?",
                                                      arguments: [revision]))
                guard case .authorizeAssignment(let term) = try Wire.decode(Change.self, from: data)
                else { throw DuskError.incompatible }
                let prior = term.expected
                let expected = Preconditions(history: prior.history, settings: prior.settings,
                                             authority: field == "authority" ? prior.authority + 1 : prior.authority)
                let expiry: Int64 = switch field {
                case "authority", "requestLimit": term.validUntil
                case "overlappingTerms": 800  // Still valid when the next renewal was granted.
                case "claimExpiry": 700       // Shorter than the expiry on the saved claim.
                default: 510
                }
                let altered = Permission(expected: expected, scope: term.scope, validUntil: expiry,
                                         useLimit: field == "requestLimit" ? 2 : term.useLimit)
                let bytes = try Wire.encode(Change.authorizeAssignment(altered))
                try #require(bytes != data)
                try change("UPDATE receipts SET normalized=? WHERE revision=?", [bytes, revision])
                if field == "overlappingTerms" || field == "claimExpiry" {
                    try change("UPDATE grants SET body=CAST(json_set(CAST(body AS TEXT),'$.validUntil',?) AS BLOB) WHERE id=?",
                               [expiry, second.uuidString])
                }
            case "grantExpiry", "grantLimit", "issueTime", "invented", "time":
                let values = ["grantExpiry": ("validUntil", 751), "grantLimit": ("useLimit", 2),
                              "issueTime": ("issuedAt", 499), "invented": ("revokedAt", 500),
                              "time": ("revokedAt", 502)]
                let (key, number) = try #require(values[field])
                try change("UPDATE grants SET body=CAST(json_set(CAST(body AS TEXT),?,?) AS BLOB) WHERE id=?",
                           ["$." + key, number, revoked.uuidString])
            case "removed":
                try change("UPDATE grants SET body=CAST(json_remove(CAST(body AS TEXT),'$.revokedAt') AS BLOB) WHERE id=? AND json_extract(CAST(body AS TEXT),'$.revokedAt') IS NOT NULL",
                           [revoked.uuidString])
            case "replaced":
                let other = try Wire.encode(Change.revoke(Revocation(grant: second)))
                try change("UPDATE receipts SET normalized=? WHERE revision=?", [other, last])
            case "revision":
                try change("UPDATE renewals SET revision=? WHERE revision=?", [base, next])
            case "originalUse", "renewalUse":
                let table = field == "originalUse" ? "grantUses" : "renewals"
                let wrong = GrantUse(grant: field == "originalUse" ? first : second, operation: intent.operation, at: 499)
                try change("UPDATE \(table) SET body=? WHERE operation=?", [try Wire.encode(wrong), intent.operation.uuidString])
            case "swapped":
                let use = GrantUse(grant: second, operation: intent.operation, at: 500)
                let other = GrantUse(grant: first, operation: intent.operation, at: intent.preparedAt)
                try change("UPDATE grantUses SET permission=?, body=? WHERE operation=?",
                           [second.uuidString, try Wire.encode(use), intent.operation.uuidString])
                try change("UPDATE renewals SET permission=?, body=? WHERE revision=?",
                           [first.uuidString, try Wire.encode(other), next])
            default: throw DuskError.invalidInput
            }
        }
        return f
    }

    @Test func assignmentReceiptsBindEachUseAndRevocation() throws {
        let histories = [
            ("current", ["authority", "originalExpiry", "expiry", "invented", "grantExpiry", "grantLimit",
                         "issueTime", "originalUse", "requestLimit", "revision", "renewalUse", "swapped", "claimExpiry"]),
            ("expired", []), ("paused", []), ("refused", ["expiry"]),
            ("multiple", ["expiry", "priorExpiry", "overlappingTerms"]),
            ("revoked-original", ["removed", "replaced", "time"]), ("revoked-second", ["removed", "time"]),
            ("multiple-original", ["removed"]), ("multiple-second", ["removed"])
        ]
        for (history, changes) in histories {
            let file: Fixture
            let saved: Records
            do {
                let f = try renewedAssignment(history)
                file = f.fixture
                saved = try f.records
            }
            let good = try AdmissionFixture(file)
            let time: Int64 = history == "expired" ? 750 : history.hasPrefix("multiple") ? 761 : 511
            let plan = try good.records.nextClaim(at: time, id: UUID(), capacity: 1, supports: { _ in true })
            #expect(try good.records == saved)
            #expect((plan != nil) == ["current", "multiple", "refused"].contains(history))
            for change in changes {
                let altered = try renewedAssignment(history, changing: change).fixture
                #expect(throws: DuskError.incompatible, "\(history) \(change)") { try Portfolio(altered.reference) }
            }
        }
    }

    @Test func replacementUsesStayWithTheirOriginalOperations() throws {
        let file: Fixture
        do {
            let f = try AdmissionFixture()
            try f.admit()
            let a = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 128)
            let b = ScratchScope(run: a.run, resource: UUID(), maximumBytes: 128)
            let first = try Change.authorizeAssignment(f.explicitPermission(until: 200, scratch: a))
            try #require(f.controlled(first, scope: a).kind == .committed)
            let old = try #require(f.records.intents.first)
            let next = try Replacement(predecessor: old.operation, permission: f.explicitPermission(until: 250, scratch: b))
            try #require(f.controlled(.replaceAssignment(next), scope: b).kind == .committed)
            let records = try f.records
            let operations = Set(records.intents.map(\.operation))
            let uses = records.uses.filter { operations.contains($0.operation) }
            try #require(uses.count == 2)
            try f.portfolio.database.write { db in
                for (one, other) in zip(uses, uses.reversed()) {
                    try db.execute(sql: "UPDATE grantUses SET body=? WHERE operation=?",
                                   arguments: [try Wire.encode(other), one.operation.uuidString])
                    try #require(db.changesCount == 1)
                }
            }
            file = f.fixture
        }
        #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
    }

    @Test func recoveryCannotRestoreContradictedAssignmentAuthority() async throws {
        for (history, field) in [("current", "expiry"), ("multiple-original", "removed")] {
            let f = try renewedAssignment(history, changing: field)
            let gate = f.portfolio.handoff
            gate.failed()
            let before = await f.snapshot()
            #expect(throws: DuskError.incompatible) { try f.environment.scan() }
            #expect(!gate.available && gate.blockedStarts == nil)
            let after = await f.snapshot()
            #expect(before == after)
        }
    }

    @Test func claimsKeepThePermissionInForceWhenTheyWereMade() throws {
        let file: Fixture
        let saved: Records
        do {
            var f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let first = try f.claim()
            try f.exclude(first)
            f.time = 125
            f.repository = AdmissionFixture.stub(title: "Clarified issue")
            try f.refresh()
            let assessment = try f.relay(.noImpact)
            try f.fixture.reference.retainTurn(assessment.record)
            try #require(f.submit(.recordAssessment(assessment)).kind == .committed)
            f.time = 500
            let input = try f.prepare(.authorizeAssignment(f.explicitPermission(until: 750)))
            try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 750)),
                                  id: input.instruction.request).kind == .committed)
            try #require(f.portfolio.lookup(input.instruction)?.kind == .committed)
            try f.submit(.pause)
            try f.submit(.resume(f.expected))
            let next = try f.claim()
            #expect(next.order.assignment == first.order.assignment && next.order.permission != first.order.permission)
            #expect(next.order.validUntil == 750 && next.order.scope.revision > first.order.scope.revision)
            saved = try f.records
            file = f.fixture
        }
        #expect(try AdmissionFixture(file).records == saved)
    }
}

extension DispatchTransactions {
    /// Change only the historical evidence. Keep the current selection, task and grant intact.
    private func alterReceipt(
        _ f: AdmissionFixture, revision: Int, _ change: (Data) throws -> Data
    ) throws {
        try f.portfolio.database.write { db in
            let body = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [revision])
            let original = try #require(body)
            let altered = try change(original)
            try #require(altered != original)
            try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?", arguments: [altered, revision])
            try #require(db.changesCount == 1)
        }
    }

    private typealias Object = [String: Any]

    private func changeObservation(
        _ f: AdmissionFixture, revision: Int, _ change: (inout Object, inout [Object]) throws -> Void
    ) throws {
        try alterReceipt(f, revision: revision) { data in
            let source = try #require(JSONSerialization.jsonObject(with: data) as? Object)
            var body = source
            var observations = try #require(body["observations"] as? [Object])
            try #require(observations.count == 1)
            try change(&body, &observations)
            body["observations"] = observations
            let changed = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
            try #require(!NSDictionary(dictionary: body).isEqual(to: source))
            return changed
        }
    }

    /// Read requested deliveries and blockers listed on the target issue.
    private func deliveries(
        _ issues: [Int], pending: [Int] = [], title: String = "Review", interruptAfterReads: Bool = false
    ) -> RepositoryClient {
        let stub = AdmissionFixture.stub(title: title)
        return RepositoryClient(register: stub.register, observe: { project, candidate, projects, progress in
            var observation = try stub.observe(project, candidate, projects, &progress)
            let target = observation.target
            func reference(_ side: PullSide) -> ObservationProgress.Reference {
                (side.repository, side.name, side.branch, side.commit)
            }
            var read = ObservationProgress(repository: target.repository, pullID: target.pullID, number: target.number)
            read.repositoryReadOrder = RepositoryClient.nextRead()
            read.branchReadOrder = RepositoryClient.nextRead()
            if candidate.pullRequest == nil {
                let requested = try GitHubItem(candidate.item)
                if requested.kind == nil {
                    read.reverseIssue = (nil, requested.number)
                    read.reverseReadOrder = RepositoryClient.nextRead()
                    read.barePull = (requested.number, target.pullID)
                }
            }
            read.pullReadOrder = RepositoryClient.nextRead()
            read.pull = (base: reference(target.base), head: reference(target.head), state: target.state)
            read.linkReadOrder = RepositoryClient.nextRead()
            read.linkResolved = true
            if let issue = observation.issue { read.record(issue) }
            if observation.issue != nil {
                read.listingReadOrder = RepositoryClient.nextRead()
                for number in Set(pending).sorted() {
                    let key = "example/review#\(number)"
                    let id = "I\(number)"
                    read.blockers[key] = id
                    let digest = IssueDigest(id: id, number: number,
                                             digest: IssueDigest.fingerprint(title: "Issue \(number)", body: "Terms"))
                    read.dependencyIssues.append(IssueRead(repository: target.repository, issue: digest,
                                                           order: RepositoryClient.nextRead()))
                }
            } else if !pending.isEmpty {
                throw DuskError.observation
            }

            let verified = Set(issues).subtracting(pending)
            var requested = Set<String>()
            var checks = [Check]()
            for requirement in candidate.requirements {
                let item = try GitHubItem(requirement.issue)
                guard requested.insert(item.key).inserted else { throw DuskError.invalidInput }
                let issueID = read.blockers[item.key] ?? "I\(item.number)"
                guard requirement.outcome == .mergedDelivery, requirement.result == nil else {
                    guard let result = requirement.result else { throw DuskError.invalidInput }
                    checks.append(Check(requirement: item.key, result: result, verified: false,
                                        evidence: "Independent result unverified. A merge cannot establish this result.",
                                        next: "Keep this selection pending until independent evidence can be verified.",
                                        issueID: read.blockers[item.key]))
                    continue
                }

                let issueOrder = RepositoryClient.nextRead()
                let issue = IssueDigest(id: issueID, number: item.number,
                                        digest: IssueDigest.fingerprint(title: "Issue \(item.number)", body: "Terms"))
                read.dependencyIssues.append(IssueRead(repository: project.repository.id, issue: issue, order: issueOrder))
                var detail = ObservationProgress.Dependency(issueID: issueID, closed: verified.contains(item.number),
                                                            readOrder: issueOrder)
                if verified.contains(item.number), let requestedDelivery = requirement.delivery, let head = requirement.head {
                    let link = try GitHubItem(requestedDelivery, repository: item.repository)
                    let pullID = "pull-\(link.number)"
                    let delivery = Check.Delivery(item: link.key, id: pullID, head: head, merge: AdmissionFixture.tree)
                    detail.delivery = .init(item: link.key, id: pullID, head: nil, merge: nil)
                    detail.pullReadOrder = RepositoryClient.nextRead()
                    detail.observedHead = head
                    detail.merge = AdmissionFixture.tree
                    detail.linkReadOrder = RepositoryClient.nextRead()
                    checks.append(Check(requirement: item.key, result: "Linked merged delivery", verified: true,
                                        evidence: Check.Delivery.evidence(item: link.key, head: head,
                                                                          merge: AdmissionFixture.tree),
                                        next: "Recheck on refresh.", outcome: .mergedDelivery,
                                        issueID: issueID, delivery: delivery, proofReadOrder: issueOrder))
                } else {
                    checks.append(.pendingDelivery(item.key, issueID: issueID,
                                                   reason: verified.contains(item.number)
                                                    ? "Closure alone does not verify delivery." : "Blocking issue is open."))
                }
                read.dependencies[item.key] = detail
            }
            for number in Set(pending).sorted() where !requested.contains("example/review#\(number)") {
                let key = "example/review#\(number)"
                let id = "I\(number)"
                let issueOrder = RepositoryClient.nextRead()
                let issue = IssueDigest(id: id, number: number,
                                        digest: IssueDigest.fingerprint(title: "Issue \(number)", body: "Terms"))
                read.dependencies[key] = .init(issueID: id, closed: false, readOrder: issueOrder)
                read.dependencyIssues.append(IssueRead(repository: project.repository.id, issue: issue, order: issueOrder))
                checks.append(.pendingDelivery(key, issueID: id, reason: "Blocking issue is open."))
            }
            read.checkoutReadOrder = RepositoryClient.nextRead()
            observation.prerequisites = checks
            progress = read
            if interruptAfterReads { throw DuskError.observation }
            return observation
        })
    }

    func admitWithProofs(_ fixture: inout AdmissionFixture, _ issues: [Int]) throws {
        let requirements = issues.map { nomination($0) }
        fixture.repository = deliveries(issues)
        try fixture.register()
        try fixture.select(Candidate(item: AdmissionFixture.item.item, requirements: requirements))
        try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
    }

    private func omitStoredMerges(_ f: AdmissionFixture, at revision: Int) throws {
        try alterReceipt(f, revision: revision) { data in
            let receipt = try JSONDecoder().decode(Evidence.self, from: data)
            let pin = try #require(receipt.observations.first?.prerequisites.first?.delivery)
            try #require(pin.merge == AdmissionFixture.tree)
            #expect(throws: (any Error).self) { try Wire.decode(Evidence.self, from: data) }
            return try Wire.encode(receipt)
        }
    }

    @Test func storedDeliveryProofsSurviveReopeningAndRecovery() throws {
        for format in ["stored", "legacy", "noConfirmation", "dictionary"] {
            let file: Fixture
            let saved: Records
            var stage = "create fixture"
            do {
                var f = try AdmissionFixture.scripted()
                stage = "admit stored delivery proofs"
                try admitWithProofs(&f, [22, 23])
                f.repository = deliveries([22, 23])
                stage = "authorize assignment after confirmation"
                let reply = try f.submit(f.assignment())
                try #require(reply.kind == .committed)
                let revision = try #require(reply.revision)
                if format == "legacy" {
                    stage = "make legacy proof representation"
                    try omitStoredMerges(f, at: revision)
                } else if format != "stored" {
                    stage = "change confirmation representation"
                    try changeObservation(f, revision: revision) { body, _ in
                        let pairs = try #require(body.removeValue(forKey: "confirmations") as? [Any])
                        if format == "dictionary" {
                            body["confirmations"] = [UUID().uuidString, Object()] + pairs
                        }
                    }
                }
                stage = "capture committed state"
                saved = try f.records
                file = f.fixture
                let before = try f.portfolio.database.read { try Data.fetchAll($0, sql: "SELECT body FROM evidence ORDER BY revision") }
                f.portfolio.handoff.failed()
                stage = "scan after failed handoff"
                #expect(try f.environment.scan() == saved, "\(format)")
                #expect(f.portfolio.handoff.available)
                let after = try f.portfolio.database.read { try Data.fetchAll($0, sql: "SELECT body FROM evidence ORDER BY revision") }
                #expect(before == after)
            } catch {
                Issue.record(error, "\(format): \(stage)")
                throw error
            }
            stage = "reopen committed state"
            let reopened = try AdmissionFixture.scripted(file)
            #expect(try reopened.records == saved)
            #expect(try reopened.plan().attempt.order.scope.task == reopened.task.id)
        }
    }

    @Test func storedProofContradictionsBlockReopening() throws {
        for fault in ["extra", "duplicateMember", "duplicateConfirmation", "pin", "confirmation", "canonical",
                      "identity", "legacyCanonical"] {
            let file: Fixture
            do {
                var f = try AdmissionFixture.scripted()
                try admitWithProofs(&f, [22])
                let revision = try #require(f.submit(f.assignment()).revision)
                if fault == "duplicateMember" {
                    try alterReceipt(f, revision: revision) { Data(#"{"observedAt":100,"#.utf8) + $0.dropFirst() }
                } else if fault == "legacyCanonical" {
                    let saved = try f.records
                    let pin = try #require(saved.selections.first?.observation.prerequisites.first?.delivery)
                    let head = try #require(pin.head)
                    try #require(pin.merge == AdmissionFixture.tree)
                    try omitStoredMerges(f, at: revision)
                    f.portfolio.handoff.failed()
                    let recovered = try f.environment.scan()
                    try #require(recovered == saved && f.portfolio.handoff.available)

                    // Only the merge in the legacy evidence disagrees with the installed pin.
                    try changeObservation(f, revision: revision) { _, observations in
                        var checks = try #require(observations[0]["prerequisites"] as? [Object])
                        try #require(checks.count == 1)
                        let delivery = try #require(checks[0]["delivery"] as? Object)
                        try #require(delivery["merge"] == nil)
                        checks[0]["evidence"] = Check.Delivery.evidence(
                            item: pin.item, head: head, merge: String(repeating: "c", count: 64))
                        observations[0]["prerequisites"] = checks
                    }
                } else {
                    try changeObservation(f, revision: revision) { body, observations in
                        if fault == "extra" { observations[0]["unchecked"] = true; return }
                        var pairs = try #require(body["confirmations"] as? [Any])
                        if fault == "duplicateConfirmation" { body["confirmations"] = pairs + pairs; return }
                        let different = String(repeating: "c", count: 64)
                        if fault == "confirmation" {
                            var detail = try #require(pairs[1] as? Object)
                            var links = try #require(detail["deliveries"] as? [String: Object])
                            let key = try #require(links.keys.first)
                            var proof = try #require(links[key]?["delivery"] as? Object)
                            proof["merge"] = different
                            links[key]?["delivery"] = proof
                            detail["deliveries"] = links
                            pairs[1] = detail
                            body["confirmations"] = pairs
                        } else {
                            var checks = try #require(observations[0]["prerequisites"] as? [Object])
                            var proof = try #require(checks[0]["delivery"] as? Object)
                            if fault == "identity" { proof["id"] = "PR9" }
                            else { proof["merge"] = different }
                            if fault == "canonical" {
                                checks[0]["evidence"] = Check.Delivery.evidence(
                                    item: "example/review#8", head: AdmissionFixture.head, merge: different)
                            }
                            checks[0]["delivery"] = proof
                            observations[0]["prerequisites"] = checks
                            body["confirmations"] = nil
                        }
                    }
                }
                file = f.fixture
            }
            #expect(throws: DuskError.incompatible, "\(fault)") { try Portfolio(file.reference) }
        }
    }

    @Test func everyAssignmentNeedsItsOwnCompletedObservation() throws {
        for revision in 6...8 {
            for fault in ["missing", "duplicate", "pull", "issue", "head", "base", "removed", "unverified", "gap", "alias"] {
                let file: Fixture
                do {
                    let f = try renewedAssignment(revision == 8 ? "multiple" : "current")
                    try changeObservation(f, revision: revision) { body, observations in
                        switch fault {
                        case "missing": observations.removeAll()
                        case "duplicate": observations += observations
                        case "gap": body["gap"] = DuskError.observation.rawValue
                        case "issue":
                            var issue = try #require(observations[0]["issue"] as? Object)
                            issue["digest"] = IssueDigest.fingerprint(title: "Different", body: nil)
                            observations[0]["issue"] = issue
                        case "pull", "head", "base":
                            var target = try #require(observations[0]["target"] as? Object)
                            if fault == "pull" { target["pullID"] = "pull-8" }
                            else {
                                var side = try #require(target[fault] as? Object)
                                side["commit"] = AdmissionFixture.tree
                                target[fault] = side
                            }
                            observations[0]["target"] = target
                        default:
                            var checks = try #require(observations[0]["prerequisites"] as? [Object])
                            if fault == "removed" { checks.removeAll() }
                            else if fault == "unverified" { checks[0]["verified"] = false }
                            else {
                                var alias = checks[0]
                                alias["requirement"] = "https://github.com/example/review/issues/22"
                                checks.append(alias)
                            }
                            observations[0]["prerequisites"] = checks
                        }
                    }
                    if fault == "issue" {
                        f.portfolio.handoff.failed()
                        #expect(throws: DuskError.incompatible) { try f.environment.scan() }
                        #expect(!f.portfolio.handoff.available)
                    }
                    file = f.fixture
                }
                #expect(throws: DuskError.incompatible, "\(revision) \(fault)") { try Portfolio(file.reference) }
            }
        }
    }

    @Test func replacementsNeedFreshProofAndAssessmentsApplyInOrder() throws {
        let file: Fixture
        do {
            let f = try AdmissionFixture.scripted()
            try f.admit()
            let a = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 128)
            let b = ScratchScope(run: a.run, resource: UUID(), maximumBytes: 128)
            let initial = try Change.authorizeAssignment(f.explicitPermission(until: 200, scratch: a))
            try #require(f.controlled(initial, scope: a).kind == .committed)
            let prior = try #require(f.records.intents.first)
            let next = try Replacement(predecessor: prior.operation, permission: f.explicitPermission(until: 250, scratch: b))
            let reply = try f.controlled(.replaceAssignment(next), scope: b)
            try #require(reply.kind == .committed)
            let revision = try #require(reply.revision)
            try changeObservation(f, revision: revision) { _, observations in observations.removeAll() }
            file = f.fixture
        }
        #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }

        let amended: Fixture
        do {
            var f = try AdmissionFixture.scripted()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            f.time = 500
            f.repository = AdmissionFixture.stub(title: "Updated terms")
            try f.refresh()
            let assessment = try f.relay(.noImpact)
            try f.fixture.reference.retainTurn(assessment.record)
            try #require(f.submit(.recordAssessment(assessment)).kind == .committed)
            try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 750))).kind == .committed)
            f.repository = AdmissionFixture.stub(title: "Later terms")
            try f.refresh()
            amended = f.fixture
        }
        let reopened = try AdmissionFixture.scripted(amended)
        #expect(try reopened.records.dispatch.renewals.count == 1)
        #expect(try !reopened.gate().verified)
    }

    @Test func retryReceiptsBindAuthorityAtEachDecision() throws {
        for term in ["short", "long", "replaced"] {
            let replaced = term == "replaced"
            var cases = ["clean", "backwards", "early", "expiry", "settings", "stale", "future", "history", "duplicate", "source"]
            if term != "short" { cases.append("late") }
            if replaced { cases += ["firstEarly", "firstStale", "tooSoon", "exact"] }
            for fault in cases {
                let file: Fixture
                do {
                    var f = try AdmissionFixture.scripted()
                    try f.admit()
                    try #require(f.submit(f.assignment()).kind == .committed)
                    let first = try f.claim()
                    let sample = try AttemptObservation(report: first.report(terminal: .succeeded, closed: true),
                                                        proof: first.proof(.ambiguous, .clear))
                    try f.portfolio.observe(first.id, sample, request: UUID(), time: fault == "backwards" ? 119 : 100)
                    var permit = try f.retry(first, until: term == "long" ? 600 : 120)
                    var reply = try f.submit(.authorizeRetry(permit))
                    try #require(reply.kind == .committed)
                    if replaced {
                        f.time = fault == "exact" ? 120 : 130
                        let second = try f.retry(first, until: 600)
                        let renewal = try f.submit(.authorizeRetry(second))
                        try #require(renewal.kind == .committed)
                        if !fault.hasPrefix("first") { permit = second; reply = renewal }
                    }
                    let revision = try #require(reply.revision)
                    switch fault {
                    case "early", "firstEarly", "expiry", "tooSoon", "late", "source":
                        try alterReceipt(f, revision: revision) { data in
                            var body = try #require(JSONSerialization.jsonObject(with: data) as? Object)
                            let expiry = term == "short" ? 120 : 500
                            switch fault {
                            case "source": body["sourceRevision"] = revision
                            case "expiry": body["observedAt"] = expiry
                            case "late": body["observedAt"] = expiry + 1
                            case "tooSoon": body["observedAt"] = 119
                            default: body["observedAt"] = 99
                            }
                            return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
                        }
                    case "clean", "backwards", "exact": break
                    default:
                        let old = permit.expected
                        let delta = fault == "future" ? 1 : (fault == "stale" || fault == "firstStale" ? -1 : 0)
                        let expected = Preconditions(history: fault == "history" ? UUID() : old.history,
                                                     settings: fault == "settings" ? 0 : old.settings,
                                                     authority: old.authority + delta)
                        let changed = RetryPermission(expected: expected, operation: first.operation, attempt: first.id,
                                                      validUntil: permit.validUntil, acknowledgeDuplicate: fault != "duplicate")
                        try #require(changed != permit)
                        try f.portfolio.database.write { db in
                            try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?",
                                           arguments: [try Wire.encode(Change.authorizeRetry(changed)), revision])
                            try #require(db.changesCount == 1)
                            if fault != "firstStale" {
                                try db.execute(sql: "UPDATE retries SET body=? WHERE revision=?",
                                               arguments: [try Wire.encode(changed), revision])
                                try #require(db.changesCount == 1)
                            }
                        }
                    }
                    file = f.fixture
                }
                if ["clean", "backwards", "exact"].contains(fault) {
                    var f = try AdmissionFixture.scripted(file)
                    f.time = replaced ? 130 : 100
                    #expect(try f.plan().attempt.order.validUntil == (term == "short" ? 120 : 500))
                } else {
                    #expect(throws: DuskError.incompatible, "\(term) \(fault)") { try Portfolio(file.reference) }
                }
            }
        }
    }
}

extension DispatchTransactions {
    @Test func renewalNeedsTheRecordedAssessment() throws {
        let records = ["finding", "rationale", "author", "timestamp", "issue", "agreement", "revision",
                       "absent", "verification", "checkedAt", "submitter", "source"]
        let observations = ["missing", "repeated", "gap", "task", "selection", "time", "target", "fingerprint",
                            "confirmation", "lastRead", "noConfirmation"]
        for fault in ["clean", "baseline"] + records + observations {
            let file: Fixture
            let valid = fault == "clean" || fault == "noConfirmation"
            do {
                var f = try AdmissionFixture.scripted()
                try f.admit()
                try #require(f.submit(f.assignment()).kind == .committed)
                f.time = 500
                f.repository = AdmissionFixture.stub(title: "Updated terms")
                try f.refresh()
                let relay = try f.relay(.noImpact)
                try f.fixture.reference.retainTurn(relay.record)
                let reply = try f.submit(.recordAssessment(relay))
                try #require(reply.kind == .committed)
                let revision = try #require(reply.revision)
                try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 750))).kind == .committed)
                if fault == "baseline" {
                    var task = try f.task
                    try #require(task.baseline?.assessedChanges == 1)
                    task.baseline?.assessedChanges = 0
                    try f.portfolio.database.write { db in
                        try db.execute(sql: "UPDATE tasks SET body=? WHERE id=?",
                                       arguments: [try Wire.encode(task), task.id.uuidString])
                        try #require(db.changesCount == 1)
                    }
                } else if records.contains(fault) {
                    try f.portfolio.database.write { db in
                        if fault == "absent" {
                            try db.execute(sql: "DELETE FROM assessments WHERE revision=?", arguments: [revision])
                        } else {
                            let data = try Data.fetchOne(db, sql: "SELECT body FROM assessments WHERE revision=?",
                                                         arguments: [revision])
                            let original = try #require(data)
                            var body = try #require(JSONSerialization.jsonObject(with: original) as? Object)
                            var record = try #require(body["record"] as? Object)
                            switch fault {
                            case "finding": record["finding"] = "material"
                            case "rationale": record["rationale"] = "Different conclusion."
                            case "author": record["author"] = ["orchestrator": "other", "roleReference": "other"]
                            case "timestamp": record["assessedAt"] = 499
                            case "issue": record["issue"] = ["id": "other", "digest": AdmissionFixture.tree, "number": 18]
                            case "agreement": record["agreementRevision"] = 2
                            case "revision": record["revision"] = 1
                            case "verification": body["verification"] = nil
                            case "checkedAt":
                                var proof = try #require(body["verification"] as? Object)
                                proof["checkedAt"] = 499
                                body["verification"] = proof
                            case "submitter": body["submittedBy"] = "someone else"
                            default: body["sourceDigest"] = ""
                            }
                            body["record"] = record
                            let changed = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
                            try #require(changed != original)
                            try db.execute(sql: "UPDATE assessments SET body=? WHERE revision=?", arguments: [changed, revision])
                        }
                        try #require(db.changesCount == 1)
                    }
                } else if observations.contains(fault) {
                    try changeObservation(f, revision: revision) { body, rows in
                        switch fault {
                        case "missing": rows.removeAll()
                        case "repeated": rows += rows
                        case "gap": body["gap"] = DuskError.observation.rawValue
                        case "task", "selection": body[fault] = UUID().uuidString
                        case "time": body["observedAt"] = 499
                        case "target":
                            var target = try #require(rows[0]["target"] as? Object)
                            target["pullID"] = "another"
                            rows[0]["target"] = target
                        case "fingerprint":
                            var issue = try #require(rows[0]["issue"] as? Object)
                            issue["digest"] = AdmissionFixture.tree
                            rows[0]["issue"] = issue
                        case "confirmation", "lastRead":
                            var pairs = try #require(body["confirmations"] as? [Any])
                            var read = try #require(pairs[1] as? Object)
                            if fault == "confirmation" {
                                read["assessment"] = 1
                            } else {
                                var samples = try #require(read["samples"] as? [Object])
                                samples[0]["digest"] = AdmissionFixture.tree
                                read["samples"] = samples
                            }
                            pairs[1] = read
                            body["confirmations"] = pairs
                        default: body["confirmations"] = nil
                        }
                    }
                }
                if fault == "finding" || fault == "missing" {
                    f.portfolio.handoff.failed()
                    #expect(throws: DuskError.incompatible, "\(fault)") { try f.environment.scan() }
                    #expect(!f.portfolio.handoff.available)
                }
                file = f.fixture
            }
            if valid {
                var reopened = try AdmissionFixture.scripted(file)
                reopened.time = 511
                #expect(try reopened.plan().attempt.order.validUntil == 750)
            } else {
                #expect(throws: DuskError.incompatible, "\(fault)") { try Portfolio(file.reference) }
            }
        }
    }

    @Test func assessmentUsesTheLastLinkedIssueRead() throws {
        let file: Fixture
        do {
            var f = try AdmissionFixture.scripted()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let task = try f.task
            let issue = try #require(task.baseline?.issue)
            let earlier = AdmissionFixture.stub(title: "Temporary edit")
            f.repository = RepositoryClient(register: earlier.register, observe: { project, item, projects, progress in
                let value = try earlier.observe(project, item, projects, &progress)
                var read = ObservationProgress(repository: value.target.repository)
                read.record(try #require(value.issue))
                read.dependencyIssues = [IssueRead(repository: value.target.repository, issue: issue,
                                                   order: RepositoryClient.nextRead())]
                progress = read
                return value
            })
            f.time = 500
            let record = Assessment(task: task.id, revision: task.revision + 2, agreementRevision: task.agreementRevision,
                                    issue: issue, author: task.agreement.responsible, assessmentReference: "review/turn/2",
                                    assessedAt: f.time, finding: .noImpact, rationale: "The edit was reverted.", affected: [.review])
            let draft = f.fixture.root.appendingPathComponent(UUID().uuidString)
            try Wire.encode(record).write(to: draft, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: draft.path)
            try f.fixture.reference.retainTurn(record)
            let reply = try f.submit(.recordAssessment(AssessmentRelay(path: draft.path, record: record)))
            try #require(reply.kind == .committed)
            try #require(f.task.baseline?.assessedChanges == 2)
            f.repository = AdmissionFixture.stub()
            try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 750))).kind == .committed)
            file = f.fixture
        }
        var reopened = try AdmissionFixture.scripted(file)
        reopened.time = 511
        #expect(try reopened.plan().attempt.order.validUntil == 750)
    }

    @Test func laterEditsKeepEarlierAssessmentDecisions() throws {
        for material in [true, false] {
            let file: Fixture
            let saved: Records
            do {
                var f = try AdmissionFixture.scripted()
                try f.admit()
                try #require(f.submit(f.assignment()).kind == .committed)
                for title in ["Revision", "Review"] {
                    f.time += 10
                    f.repository = AdmissionFixture.stub(title: title)
                    try f.refresh()
                    let record = try f.relay(material && title == "Review" ? .material : .noImpact)
                    try #require(f.submit(.recordAssessment(record)).kind == .refused)
                    try f.fixture.reference.retainTurn(record.record)
                    try #require(f.submit(.recordAssessment(record)).kind == .committed)
                }
                f.time = 500
                let renewed = try f.submit(.authorizeAssignment(f.explicitPermission(until: 750)))
                #expect(renewed.kind == (material ? .refused : .committed))
                f.repository = AdmissionFixture.stub(title: "Another edit")
                try f.refresh()
                saved = try f.records
                file = f.fixture
            }
            let f = try AdmissionFixture.scripted(file)
            #expect(try f.records == saved)
            #expect(try f.task.baseline?.materialHold == material)
            #expect(try f.task.baseline?.pendingChanges == true)
            #expect(saved.assessments.count == 2 && saved.intents.count == 1)
            #expect(saved.dispatch.renewals.count == (material ? 0 : 1))
        }
    }
}


extension DispatchTransactions {
    private func addedBlocker(
        through path: String, onInterrupted: ((Int) -> Void)? = nil
    ) throws -> AdmissionFixture {
        var f = try AdmissionFixture.scripted()
        f.repository = deliveries([])
        try f.admit()
        let scratch = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 128)
        if path == "replacement" {
            let initial = try Change.authorizeAssignment(f.explicitPermission(until: 500, scratch: scratch))
            try #require(f.controlled(initial, scope: scratch).kind == .committed)
        } else if path != "before" {
            try #require(f.submit(f.assignment()).kind == .committed)
        }
        let selection = try f.selection
        let pending = deliveries([], pending: [22])
        let interrupted = deliveries([], pending: [22], interruptAfterReads: true)
        f.repository = pending
        switch path {
        case "assessment":
            f.repository = deliveries([], title: "Edited")
            try f.refresh()
            f.repository = pending
            try f.refresh()
            let relay = try f.relay(.noImpact)
            try f.fixture.reference.retainTurn(relay.record)
            f.repository = deliveries([22])
            try #require(f.submit(.recordAssessment(relay)).kind == .committed)
        case "admit":
            let again = try Admission(expected: f.expected, selection: selection.id, revision: selection.revision,
                                      grant: f.task.admissionGrant)
            try #require(f.submit(.admit(again)).kind == .committed)
        case "resume":
            try #require(f.submit(.pause).kind == .committed)
            try #require(f.submit(.resume(f.expected)).kind == .committed)
        case "alias":
            try f.select(Candidate(item: "https://github.com/example/review/pull/7", requirements: []))
        case "refused":
            try #require(f.submit(f.assignment()).kind == .refused)
        case "before":
            f.repository = interrupted
            let reply = try f.submit(.refresh(Refresh(selection: selection.id)))
            try #require(reply.kind == .refused)
            try #require(f.selection.gap == .observation)
        case "replacement":
            try f.refresh()
        case "other":
            f.repository = deliveries([23])
            try f.select(Candidate(item: "example/review#9", requirements: [nomination(23)]))
            f.repository = pending
            try f.refresh()
        case "stale":
            f.repository = pending
            let old = try f.prepare(.refresh(Refresh(selection: selection.id)))
            f.repository = deliveries([])
            try f.refresh()
            guard case .recorded(let reply, _) = try f.environment.persist(old.decide()) else { throw DuskError.stale }
            try #require(reply.kind == .refused)
        case "interrupted":
            f.repository = interrupted
            try #require(f.submit(.refresh(Refresh(selection: selection.id))).kind == .refused)
            try #require(f.selection.gap == .observation)
            onInterrupted?(try f.records.revision)
        default:
            f.repository = pending
            try f.refresh()
            let choice = try f.selection
            try #require(!choice.ready)
            let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                    delivery: "example/review#8", head: AdmissionFixture.head)
            let refresh = Refresh(selection: choice.id, revision: choice.revision, requirements: [proof])
            f.repository = deliveries([22])
            try #require(f.submit(.refresh(refresh)).kind == .committed)
            if path == "restore" {
                f.repository = pending
                try f.refresh()
                try #require(!f.selection.ready)
                f.repository = deliveries([22], pending: [23])
                try f.refresh()
                let checks = try f.selection.observation.prerequisites
                let explicit = try #require(checks.first { $0.requirement == "example/review#22" })
                let listed = try #require(checks.first { $0.requirement == "example/review#23" })
                try #require(explicit.verified && explicit.delivery?.item == "example/review#8")
                try #require(!listed.verified && listed.issueID == "I23" && listed.delivery == nil)
            }
        }
        try #require(f.selection.observation.prerequisites.first?.issueID == "I22")
        let choice = try f.selection
        if !choice.ready || choice.gap != nil {
            if choice.gap == nil {
                let numbers = try choice.observation.prerequisites.map { try GitHubItem($0.requirement).number }
                f.repository = deliveries([], pending: numbers, interruptAfterReads: true)
                let reply = try f.submit(.refresh(Refresh(selection: choice.id)))
                try #require(reply.kind == .refused)
                try #require(f.selection.gap == .observation)
            } else {
                try #require(choice.gap == .observation)
            }
            let current = try f.selection
            if path == "restore" {
                f.repository = deliveries([22], pending: [23])
                let refreshed = try f.submit(.refresh(Refresh(selection: current.id)))
                try #require(refreshed.kind == .committed, "restore: ordinary refresh: \(refreshed.message)")
                let checks = try f.selection.observation.prerequisites
                let explicit = try #require(checks.first { $0.requirement == "example/review#22" })
                let listed = try #require(checks.first { $0.requirement == "example/review#23" })
                try #require(explicit.verified && explicit.delivery?.item == "example/review#8")
                try #require(!listed.verified && listed.issueID == "I23" && listed.delivery == nil)
                let restored = try f.selection
                try #require(restored.gap == nil && !restored.ready)
            } else {
                let requirements = try current.observation.prerequisites.map { check -> Requirement in
                    guard check.outcome == .mergedDelivery else { throw DuskError.incompatible }
                    return Requirement(issue: check.requirement, outcome: .mergedDelivery,
                                       delivery: check.delivery?.item ?? "example/review#8",
                                       head: check.delivery?.head ?? AdmissionFixture.head)
                }
                let numbers = try requirements.map { try GitHubItem($0.issue).number }
                f.repository = deliveries(numbers)
                let proof = Refresh(selection: current.id, revision: current.revision, requirements: requirements)
                let refreshed = try f.submit(.refresh(proof))
                try #require(refreshed.kind == .committed, "\(path): proof refresh: \(refreshed.message)")
                try #require(f.selection.ready, "The interrupted selection must be ready after its explicit proof refresh.")
            }
        }
        f.repository = deliveries([22], pending: path == "restore" ? [23] : [])
        f.time = 500
        if path == "replacement" {
            let prior = try #require(f.records.intents.first)
            let next = ScratchScope(run: scratch.run, resource: UUID(), maximumBytes: 128)
            let change = try Replacement(predecessor: prior.operation, permission: f.explicitPermission(until: 750, scratch: next))
            try #require(f.controlled(.replaceAssignment(change), scope: next).kind == .committed)
        } else {
            if path == "restore" {
                let before = try f.records
                let reply = try f.submit(.authorizeAssignment(f.explicitPermission(until: 750)))
                let after = try f.records
                try #require(reply.kind == .refused, "restore: a pending native blocker must refuse assignment")
                try #require(after.uses == before.uses && after.intents == before.intents,
                             "A refused assignment must not add a use or intent.")
            } else {
                try #require(f.selection.ready, "\(path): assignment requires the completed selection evidence.")
                let reply = try f.submit(.authorizeAssignment(f.explicitPermission(until: 750)))
                try #require(reply.kind == .committed, "\(path): \(reply.message)")
            }
        }
        return f
    }


    @Test func renewalRetainsAddedBlockerIdentity() throws {
        for fault in ["clean", "noConfirmation", "drop", "dropWithRead", "issue", "pull", "requirement", "delivery", "merge"] {
            let file: Fixture
            do {
                let f = try addedBlocker(through: "refresh")
                if fault != "clean" {
                    try changeObservation(f, revision: f.records.revision) { body, rows in
                        if fault == "dropWithRead" {
                            var pairs = try #require(body["confirmations"] as? [Any])
                            var read = try #require(pairs[1] as? Object)
                            read["deliveries"] = nil
                            pairs[1] = read
                            body["confirmations"] = pairs
                        } else {
                            body["confirmations"] = nil
                        }
                        var checks = try #require(rows[0]["prerequisites"] as? [Object])
                        try #require(checks.count == 1)
                        switch fault {
                        case "drop", "dropWithRead": checks.removeAll()
                        case "issue": checks[0]["issueID"] = "I23"
                        case "requirement": checks[0]["requirement"] = "example/review#23"
                        case "pull", "delivery", "merge":
                            var pin = try #require(checks[0]["delivery"] as? Object)
                            let item = fault == "delivery" ? "example/review#9" : "example/review#8"
                            let merge = fault == "merge" ? String(repeating: "c", count: 40) : AdmissionFixture.tree
                            if fault != "merge" { pin["id"] = "PR9" }
                            pin["item"] = item
                            pin["merge"] = merge
                            checks[0]["delivery"] = pin
                            checks[0]["evidence"] = Check.Delivery.evidence(item: item, head: AdmissionFixture.head, merge: merge)
                        default: break
                        }
                        rows[0]["prerequisites"] = checks
                    }
                }
                if fault == "drop" {
                    f.portfolio.handoff.failed()
                    #expect(throws: DuskError.incompatible) { try f.environment.scan() }
                    #expect(!f.portfolio.handoff.available)
                }
                file = f.fixture
            }
            if fault == "clean" || fault == "noConfirmation" {
                var reopened = try AdmissionFixture.scripted(file)
                reopened.time = 511
                #expect(try reopened.plan().attempt.order.validUntil == 750)
            } else {
                #expect(throws: DuskError.incompatible, "\(fault)") { try Portfolio(file.reference) }
            }
        }
    }

    @Test func assignmentCoversRetainedUpdates() throws {
        for path in ["before", "admit", "resume", "alias", "refused", "interrupted",
                     "assessment", "restore", "replacement", "other", "stale"] {
            for drop in [false, true] {
                let file: Fixture
                do {
                    let f = try addedBlocker(through: path)
                    if drop {
                        try changeObservation(f, revision: f.records.revision) { body, rows in
                            body["confirmations"] = nil
                            let checks = try #require(rows[0]["prerequisites"] as? [Object])
                            rows[0]["prerequisites"] = checks.filter { $0["issueID"] as? String != "I22" }
                        }
                    }
                    file = f.fixture
                }
                if drop {
                    #expect(throws: DuskError.incompatible, "\(path)") { try Portfolio(file.reference) }
                } else {
                    var reopened = try AdmissionFixture.scripted(file)
                    reopened.time = 511
                    if path == "restore" {
                        let selection = try reopened.selection
                        let explicit = try #require(selection.observation.prerequisites.first {
                            $0.requirement == "example/review#22"
                        })
                        let listed = try #require(selection.observation.prerequisites.first {
                            $0.requirement == "example/review#23"
                        })
                        #expect(explicit.verified && explicit.delivery?.item == "example/review#8")
                        #expect(!listed.verified && listed.issueID == "I23" && listed.delivery == nil)
                        #expect(selection.gap == nil && !selection.ready)
                        let records = try reopened.records
                        let plan = try records.nextClaim(at: reopened.time, id: UUID(), capacity: 1, supports: { _ in true })
                        #expect(plan == nil, "\(path): a pending native blocker must not produce a claim")
                    } else {
                        #expect(try reopened.plan().attempt.order.validUntil == 750, "\(path)")
                    }
                }
            }
        }
    }
}

extension DispatchTransactions {
    @Test func assignmentChecksEveryLinkedIssueSample() throws {
        for edit in ["initial", "renew", "replace", "revert", "first", "last", "descending",
                     "empty", "superseded", "assessment", "refresh", "direct", "refused", "repeated", "omit", "omitSamples"] {
            let file: Fixture
            do {
                var f: AdmissionFixture
                let revision: Int
                if edit == "replace" {
                    f = try addedBlocker(through: "replacement")
                    revision = try f.records.revision
                } else {
                    f = try AdmissionFixture.scripted()
                    try f.admit()
                    try #require(f.submit(f.assignment()).kind == .committed)
                    let initial = try f.records.revision
                    let priorRead = ["refresh", "direct", "refused"].contains(edit)
                    if edit == "refused" {
                        try #require(f.submit(f.assignment()).kind == .refused)
                    } else {
                        if !priorRead { f.repository = AdmissionFixture.stub(title: "Edited") }
                        try f.refresh()
                        if !priorRead {
                            let relay = try f.relay(.noImpact)
                            try f.fixture.reference.retainTurn(relay.record)
                            try #require(f.submit(.recordAssessment(relay)).kind == .committed)
                        }
                    }
                    f.time = 500
                    let grant = try f.explicitPermission(until: 750)
                    try #require(f.submit(.authorizeAssignment(grant)).kind == .committed)
                    let renewal = try f.records.revision
                    revision = edit == "initial" ? initial : (priorRead ? renewal - 1 : renewal)
                }
                try changeObservation(f, revision: revision) { body, rows in
                    if edit == "direct" {
                        var issue = try #require(rows[0]["issue"] as? Object)
                        issue["digest"] = AdmissionFixture.tree
                        rows[0]["issue"] = issue
                    }
                    if edit == "omit" || edit == "direct" {
                        body["confirmations"] = nil
                        return
                    }
                    var pairs = try #require(body["confirmations"] as? [Any])
                    var read = try #require(pairs[1] as? Object)
                    var samples = try #require(read["samples"] as? [Object])
                    try #require(samples.count == 1)
                    let order = try #require(samples[0]["order"] as? UInt64)
                    let digest = try #require(samples[0]["digest"] as? String)
                    let different = edit == "renew" ? IssueDigest.fingerprint(title: "Review", body: "Terms") : AdmissionFixture.tree
                    try #require(digest != different)
                    switch edit {
                    case "empty": samples.removeAll()
                    case "first": read["issue"] = order + 1
                    case "last": read["fingerprint"] = order + 1
                    case "superseded": samples[0]["supersededAt"] = order + 1
                    case "assessment": read["assessment"] = order
                    case "repeated", "revert", "refresh", "refused", "descending":
                        let middle = edit == "descending" ? order + 3 : order + 1
                        let same = edit == "repeated" || edit == "descending"
                        samples.append(["order": middle, "digest": same ? digest : different])
                        samples.append(["order": order + 2, "digest": digest])
                        read["fingerprint"] = order + 2
                    default: samples[0]["digest"] = different
                    }
                    read["samples"] = edit == "omitSamples" ? nil : samples
                    pairs[1] = read
                    body["confirmations"] = pairs
                }
                file = f.fixture
            }
            if ["repeated", "omit", "omitSamples"].contains(edit) {
                var reopened = try AdmissionFixture.scripted(file)
                reopened.time = 511
                #expect(try reopened.plan().attempt.order.validUntil == 750)
            } else {
                #expect(throws: DuskError.incompatible, "\(edit)") { try Portfolio(file.reference) }
            }
        }
    }

    func changeRefresh(
        _ f: AdmissionFixture, at revision: Int, _ transform: (inout Refresh) throws -> Void
    ) throws {
        try f.portfolio.database.write { db in
            let data = try Data.fetchOne(db, sql: "SELECT normalized FROM receipts WHERE revision=?", arguments: [revision])
            let original = try #require(data)
            guard case .refresh(var request) = try Wire.decode(Change.self, from: original) else { throw DuskError.stale }
            try transform(&request)
            let changed = try Wire.encode(Change.refresh(request))
            try #require(changed != original)
            try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?", arguments: [changed, revision])
            try #require(db.changesCount == 1)
        }
    }

    @Test func explicitRefreshBindsEachNominationToItsProof() throws {
        for edit in ["alias", "omit", "omitDelivery", "duplicate", "issue", "pull", "head", "case",
                     "kind", "revision", "empty", "selection", "reference", "missing", "unverified",
                     "borrowed", "duplicateProof", "wrongTask", "interrupted", "delivery", "confirmation", "merge"] {
            let file: Fixture
            do {
                let f = try addedBlocker(through: "refresh")
                let revision = try f.records.revision - 1
                switch edit {
                case "reference":
                    try f.portfolio.database.write { db in
                        let data = try Data.fetchOne(db, sql: "SELECT reply FROM receipts WHERE revision=?", arguments: [revision])
                        let reply = try Wire.decode(Reply.self, from: #require(data))
                        try #require(reply.reference != nil)
                        let changed = Reply(reply.kind, reply.message, requestID: reply.requestID, revision: reply.revision)
                        try db.execute(sql: "UPDATE receipts SET reply=? WHERE revision=?",
                                       arguments: [try Wire.encode(changed), revision])
                        try #require(db.changesCount == 1)
                    }
                case "omit", "omitDelivery", "missing", "unverified", "borrowed", "duplicateProof", "wrongTask",
                     "interrupted", "delivery", "confirmation", "merge":
                    try changeObservation(f, revision: revision) { body, rows in
                        var checks = try #require(rows[0]["prerequisites"] as? [Object])
                        try #require(checks.count == 1)
                        switch edit {
                        case "omit": body["confirmations"] = nil
                        case "missing": checks.removeAll()
                        case "unverified": checks[0]["verified"] = false
                        case "duplicateProof":
                            var other = checks[0]
                            other["requirement"] = "https://github.com/example/review/issues/22"
                            other["verified"] = false
                            checks.append(other)
                        case "borrowed": checks[0]["requirement"] = "example/review#23"
                        case "wrongTask": body["task"] = UUID().uuidString
                        case "interrupted": body["gap"] = DuskError.observation.rawValue
                        case "delivery", "merge":
                            var pin = try #require(checks[0]["delivery"] as? Object)
                            pin[edit == "merge" ? "merge" : "head"] = String(repeating: "c", count: 64)
                            checks[0]["delivery"] = pin
                        default:
                            var pairs = try #require(body["confirmations"] as? [Any])
                            var read = try #require(pairs[1] as? Object)
                            var links = try #require(read["deliveries"] as? [String: Object])
                            try #require(links["example/review#22"] != nil)
                            links["example/review#22"]?["issueID"] = "I23"
                            read["deliveries"] = edit == "omitDelivery" ? nil : links
                            pairs[1] = read
                            body["confirmations"] = pairs
                        }
                        rows[0]["prerequisites"] = checks
                    }
                default:
                    try changeRefresh(f, at: revision) { request in
                        let proof = try #require(request.requirements?.first)
                        let issue = "https://github.com/example/review/issues/22"
                        let delivery = "https://github.com/example/review/pull/8"
                        var link = Requirement(issue: issue, outcome: .mergedDelivery, delivery: delivery, head: proof.head)
                        switch edit {
                        case "selection": request = Refresh(selection: UUID(), revision: request.revision, requirements: [proof])
                        case "revision": request.revision = nil
                        case "empty": request.requirements = []
                        case "duplicate": request.requirements = [proof, link]
                        case "issue": request.requirements = [.init(issue: "example/review#23", outcome: .mergedDelivery,
                                                                    delivery: delivery, head: proof.head)]
                        default:
                            if edit == "pull" { link.delivery = "example/review#9" }
                            if edit == "case" { link.delivery = "Example/review#8" }
                            if edit == "head" { link.head = AdmissionFixture.tree }
                            if edit == "kind" { link.delivery = "https://github.com/example/review/issues/8" }
                            request.requirements = [link]
                        }
                    }
                }
                if edit == "head" {
                    f.portfolio.handoff.failed()
                    #expect(throws: DuskError.incompatible) { try f.environment.scan() }
                    #expect(!f.portfolio.handoff.available)
                }
                file = f.fixture
            }
            if ["alias", "omit", "omitDelivery"].contains(edit) {
                var reopened = try AdmissionFixture.scripted(file)
                reopened.time = 511
                #expect(try reopened.plan().attempt.order.validUntil == 750)
            } else {
                #expect(throws: DuskError.incompatible, "\(edit)") { try Portfolio(file.reference) }
            }
        }
    }

    @Test func refreshMayProveOnePendingLinkAtATime() throws {
        for changeAccepted in [false, true] {
            let file: Fixture
            do {
                var f = try AdmissionFixture.scripted()
                try admitWithProofs(&f, [22])
                let base = try f.selection
                func proof(_ number: Int) -> Requirement {
                    Requirement(issue: "example/review#\(number)", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: AdmissionFixture.head)
                }
                for number in [22, 23] {
                    f.repository = deliveries(Array(22...number), pending: Array((number + 1)...24))
                    if number == 22 {
                        try f.refresh()
                        let stale = Refresh(selection: base.id, revision: base.revision, requirements: [proof(23)])
                        try #require(f.submit(.refresh(stale)).kind == .refused)
                    } else {
                        let next = try Refresh(selection: base.id, revision: f.selection.revision, requirements: [proof(23)])
                        try #require(f.submit(.refresh(next)).kind == .committed)
                        try #require(!f.selection.ready)
                        if changeAccepted {
                            try changeRefresh(f, at: f.records.revision) { $0.requirements?.append(proof(22)) }
                        }
                    }
                }
                f.repository = deliveries([22, 23, 24])
                let last = try Refresh(selection: base.id, revision: f.selection.revision, requirements: [proof(24)])
                try #require(f.submit(.refresh(last)).kind == .committed)
                try #require(f.submit(f.assignment()).kind == .committed)
                file = f.fixture
            }
            if changeAccepted {
                #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
            } else {
                let reopened = try AdmissionFixture.scripted(file)
                #expect(try reopened.plan().attempt.order.validUntil == 500)
            }
        }
    }
}

extension DispatchTransactions {
    func nomination(_ issue: Int, link: Bool = false) -> Requirement {
        Requirement(issue: link ? "https://github.com/example/review/issues/\(issue)" : "example/review#\(issue)",
                    outcome: .mergedDelivery,
                    delivery: link ? "https://github.com/example/review/pull/8" : "example/review#8",
                    head: AdmissionFixture.head)
    }

    @Test func nominationUsesThePendingSelectionRevision() throws {
        for revision in [Int.min, -1, 0, 1, 2, 3, 6, Int.max] {
            for link in [false, true] {
                let file: Fixture
                do {
                    let f = try addedBlocker(through: "refresh")
                    try #require(f.selection.revision == 3)
                    if link || revision != 2 {
                        try changeRefresh(f, at: f.records.revision - 1) { request in
                            try #require(request.revision == 2)
                            request.revision = revision
                            request.requirements = [nomination(22, link: link)]
                        }
                    }
                    file = f.fixture
                }
                if revision == 2 {
                    var reopened = try AdmissionFixture.scripted(file)
                    reopened.time = 511
                    #expect(try reopened.plan().attempt.order.validUntil == 750)
                } else {
                    #expect(throws: DuskError.incompatible, "\(revision), link \(link)") { try Portfolio(file.reference) }
                }
            }
        }
    }

    func observedLinks(_ verified: [Int], pending: [Int]) -> RepositoryClient {
        deliveries(verified, pending: pending)
    }

    @Test func claimPinsTheRevisionBeforeALaterNomination() throws {
        for (shift, grouped) in [(-1, false), (0, false), (1, false), (0, true), (1, true)] {
            let file: Fixture
            do {
                var f = try AdmissionFixture.scripted()
                f.repository = deliveries([])
                try f.admit()
                try #require(f.submit(f.assignment()).kind == .committed)
                let id = try f.selection.id
                f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, _ in
                    throw DuskError.observation
                })
                try #require(f.submit(.refresh(Refresh(selection: id))).kind == .refused)
                f.repository = deliveries([])
                try f.refresh()
                let claim = try f.claim()
                try #require(claim.order.selectionRevision == 3)
                try f.exclude(claim)
                f.repository = observedLinks([], pending: [22])
                if grouped {
                    let other = Candidate(item: "example/review#9", requirements: [])
                    let grant = try f.delegate([AdmissionFixture.item, other])
                    let reply = try f.submit(f.delegated(grant))
                    try #require(reply.kind == .refused)
                } else {
                    try f.refresh()
                }
                let revision = try f.selection.revision
                try #require(revision == 4)
                let refresh = Refresh(selection: id, revision: revision, requirements: [nomination(22)])
                f.repository = deliveries([22])
                try #require(f.submit(.refresh(refresh)).kind == .committed)
                let receipt = try f.records.revision
                f.repository = observedLinks([], pending: [22])
                try f.refresh()
                f.repository = deliveries([22])
                try f.refresh()
                if shift != 0 { try changeRefresh(f, at: receipt) { $0.revision = revision + shift } }
                file = f.fixture
            }
            if shift == 0 {
                let reopened = try AdmissionFixture.scripted(file)
                #expect(try reopened.plan().attempt.order.selectionRevision == 7)
            } else {
                #expect(throws: DuskError.incompatible, "\(shift), grouped \(grouped)") { try Portfolio(file.reference) }
            }
        }
    }

    private func readThroughAliases(_ f: AdmissionFixture, interrupted: Bool = false) throws {
        let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
        let grant = try f.delegate([AdmissionFixture.item, alias])
        let prepared = try f.prepare(f.delegated(grant))
        try #require(prepared.findings.observed.count == (interrupted ? 1 : 2))
        if interrupted {
            let id = try f.selection.id
            try #require(prepared.findings.interruptedIssues[id]?.linkedIssue != nil)
        }
        guard case .recorded(let reply, _) = try f.environment.persist(prepared.decide()) else {
            throw DuskError.stale
        }
        try #require(reply.kind == .refused)
    }

    @Test func eachNominationNeedsAPendingLink() throws {
        for path in ["clean", "alias", "again", "later", "refused", "implicit", "hold", "repeat", "repeatLink",
                     "both", "earlier", "higher", "same", "advance", "implicitAlias", "backdated",
                     "pendingAlias", "conflictingAliases"] {
            let file: Fixture
            do {
                var f = try AdmissionFixture.scripted()
                try admitWithProofs(&f, [22])
                let selection = try f.selection
                f.repository = observedLinks([22], pending: [23, 24])
                try f.refresh()
                let pending = try f.selection.revision
                let first = Refresh(selection: selection.id, revision: pending, requirements: [nomination(23)])
                f.repository = observedLinks([22, 23], pending: [24])
                if path == "implicitAlias" {
                    try readThroughAliases(f)
                } else if path == "implicit" {
                    try f.refresh()
                } else {
                    try #require(f.submit(.refresh(first)).kind == .committed)
                }
                let receipt = try f.records.revision
                if path == "again" {
                    let admission = try Admission(expected: f.expected, selection: selection.id, revision: selection.revision,
                                                  grant: f.task.admissionGrant)
                    try #require(f.submit(.admit(admission)).kind == .committed)
                }
                var proofs = [nomination(24, link: path == "alias")]
                if path == "implicit" || path == "implicitAlias" {
                    proofs.append(nomination(23, link: true))
                }
                if ["later", "refused", "pendingAlias", "conflictingAliases", "backdated"].contains(path) {
                    let verified = f.repository
                    let pending = observedLinks([22], pending: [23, 24])
                    f.repository = pending
                    if path == "conflictingAliases" {
                        f.repository = RepositoryClient(register: pending.register, observe: { project, item, all, read in
                            let client = item.item == AdmissionFixture.item.item ? verified : pending
                            return try client.observe(project, item, all, &read)
                        })
                        try readThroughAliases(f)
                        try #require(f.selection.gap == .observation)
                    } else if path == "pendingAlias" {
                        try readThroughAliases(f)
                    } else if path == "refused" {
                        try #require(f.submit(f.assignment()).kind == .refused)
                    } else {
                        try f.refresh()
                    }
                    proofs.append(nomination(23, link: true))
                } else if path == "hold" {
                    f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, _ in
                        throw DuskError.observation
                    })
                    try #require(f.submit(.refresh(Refresh(selection: selection.id))).kind == .refused)
                }
                f.repository = deliveries([22, 23, 24])
                let current = try f.selection
                let pendingKeys = Set(current.observation.prerequisites.filter { !$0.verified }.map(\.requirement))
                let submittedProofs = try proofs.filter { pendingKeys.contains(try GitHubItem($0.issue).key) }
                let submittedKeys = try submittedProofs.map { try GitHubItem($0.issue).key }
                try #require(submittedKeys.count == pendingKeys.count && Set(submittedKeys) == pendingKeys,
                             "\(path): proof inputs must cover each pending delivery exactly once")
                let last = Refresh(selection: selection.id, revision: current.revision, requirements: submittedProofs)
                let lastReply = try f.submit(.refresh(last))
                let terms = current.candidate.requirements.map {
                    "\($0.issue)|\($0.delivery ?? "-")|\($0.head ?? "-")"
                }.joined(separator: ",")
                let checks = current.observation.prerequisites.map {
                    "\($0.requirement)|\($0.verified)|\($0.issueID ?? "-")|\($0.delivery?.item ?? "-")"
                }.joined(separator: ",")
                try #require(lastReply.kind == .committed,
                             "\(path): proof refresh at \(current.revision), gap \(String(describing: current.gap)), terms [\(terms)], checks [\(checks)]: \(lastReply.message)")
                let next = try f.records.revision
                try #require(f.selection.ready, "\(path): final proof refresh must leave the selection ready.")
                let assigned = try f.submit(f.assignment())
                try #require(assigned.kind == .committed, "\(path): \(assigned.message)")
                switch path {
                case "earlier", "higher":
                    try changeRefresh(f, at: receipt) { $0.revision = pending + (path == "earlier" ? -1 : 1) }
                case "backdated":
                    try changeRefresh(f, at: next) { $0.revision = pending + 1 }
                case "same", "advance":
                    try changeRefresh(f, at: next) { $0.revision = pending + (path == "same" ? 0 : 2) }
                case "both":
                    try changeRefresh(f, at: next) { $0.requirements?.append(nomination(23, link: true)) }
                case "repeat", "repeatLink", "hold", "implicit", "implicitAlias":
                    try changeRefresh(f, at: next) { $0.requirements = [nomination(23, link: path == "repeatLink")] }
                default: break
                }
                file = f.fixture
            }
            if ["clean", "alias", "again", "later", "refused", "pendingAlias", "conflictingAliases"].contains(path) {
                do {
                    let reopened = try AdmissionFixture.scripted(file)
                    #expect(try reopened.plan().attempt.order.validUntil == 500)
                } catch {
                    Issue.record(error, "\(path)")
                }
            } else {
                #expect(throws: DuskError.incompatible, "\(path)") { try Portfolio(file.reference) }
            }
        }
    }

    // A second pull can read the same issue in its blocker list and in the issue detail.
    private func listing(_ issue: IssueDigest, edited: IssueDigest) -> RepositoryClient {
        let source = AdmissionFixture.stub()
        return RepositoryClient(register: source.register, observe: { project, candidate, projects, progress in
            let observation = try source.observe(project, candidate, projects, &progress)
            var read = ObservationProgress(repository: project.repository.id)
            read.record(try #require(observation.issue))
            read.dependencyIssues = [
                IssueRead(repository: read.repository, issue: edited, order: RepositoryClient.nextRead()),
                IssueRead(repository: read.repository, issue: issue, order: RepositoryClient.nextRead()),
            ]
            progress = read
            return observation
        })
    }

    @Test func revertedIssuesRetainTheirAssessmentDuty() throws {
        for source in ["listing", "interrupted", "aliases"] {
            for edit in ["pending", "lost", "fewer", "credited", "obligation", "assessed", "material", "again"] {
                let file: Fixture
                do {
                    var f = try AdmissionFixture.scripted()
                    try f.admit()
                    try #require(f.submit(f.assignment()).kind == .committed)
                    let admitted = try f.task
                    let issue = try #require(admitted.baseline?.issue)
                    let changed = IssueDigest(id: issue.id, number: issue.number, digest: AdmissionFixture.tree)
                    if source == "listing" {
                        f.repository = listing(issue, edited: changed)
                        try f.select(Candidate(item: "example/review#8", requirements: []))
                    } else {
                        let original = f.repository
                        f.repository = RepositoryClient(register: original.register, observe: { project, item, projects, progress in
                            if source == "aliases", item.item == AdmissionFixture.item.item {
                                var observed = try original.observe(project, item, projects, &progress)
                                observed.issue = changed
                                return observed
                            }
                            var read = ObservationProgress(repository: project.repository.id)
                            read.record(source == "aliases" ? issue : changed)
                            progress = read
                            throw DuskError.observation
                        })
                        if source == "aliases" {
                            // The second alias restores the original issue before its listing fails.
                            try readThroughAliases(f, interrupted: true)
                            try changeObservation(f, revision: f.records.revision) { body, _ in
                                try #require(body["confirmations"] != nil)
                                body["confirmations"] = nil
                            }
                        } else {
                            try #require(f.submit(.refresh(Refresh(selection: admitted.selection))).kind == .refused)
                        }
                    }
                    f.repository = AdmissionFixture.stub()
                    try f.refresh()
                    var active = try f.task
                    try #require(active.baseline?.changes == 2 && active.revision == 3)
                    try #require(f.selection.observation.issue == issue)
                    try #require(!f.gate().verified)
                    switch edit {
                    case "pending": break
                    case "assessed", "material", "again":
                        let decision = try f.relay(edit == "material" ? .material : .noImpact)
                        try f.fixture.reference.retainTurn(decision.record)
                        try #require(f.submit(.recordAssessment(decision)).kind == .committed)
                        if edit == "again" {
                            f.repository = AdmissionFixture.stub(title: "A later edit")
                            try f.refresh()
                        }
                    case "obligation":
                        let duty = try #require(f.records.obligations.first { $0.kind == .reassessment })
                        try #require(duty.disposition == .required)
                        var row = try #require(JSONSerialization.jsonObject(with: Wire.encode(duty)) as? Object)
                        row["disposition"] = "verified"
                        let body = try JSONSerialization.data(withJSONObject: row)
                        try f.portfolio.database.write { db in
                            try db.execute(sql: "UPDATE obligations SET body=? WHERE task=? AND kind='reassessment'",
                                           arguments: [body, active.id.uuidString])
                            try #require(db.changesCount == 1)
                        }
                    default:
                        if edit == "lost" { active = admitted }
                        if edit == "credited" { active.baseline?.assessedChanges = 2 }
                        if edit == "fewer" {
                            active.revision = 2
                            active.baseline?.changes = 1
                        }
                        try f.portfolio.database.write { db in
                            try db.execute(sql: "UPDATE tasks SET body=? WHERE id=?",
                                           arguments: [try Wire.encode(active), active.id.uuidString])
                            try #require(db.changesCount == 1)
                        }
                    }
                    file = f.fixture
                }
                if ["pending", "assessed", "material", "again"].contains(edit) {
                    let reopened = try AdmissionFixture.scripted(file)
                    let claim = try reopened.records.nextClaim(at: 101, id: UUID(), capacity: 1, supports: { _ in true })
                    #expect(try reopened.gate().verified == (edit == "assessed"))
                    #expect((claim != nil) == (edit == "assessed"))
                } else {
                    #expect(throws: DuskError.incompatible, "\(source), \(edit)") { try Portfolio(file.reference) }
                }
            }
        }
    }

    @Test func interruptedIssueReadsSurviveMissingSamples() throws {
        for edit in ["changed", "order", "noConfirmation", "conflict", "misaligned", "same", "omit",
                     "repository", "id", "number"] {
            let file: Fixture
            var stage = "build interrupted writer history"
            do {
                var interruptionRevision: Int?
                let f = try addedBlocker(through: "interrupted") { interruptionRevision = $0 }
                stage = "verify intact interrupted history"
                let originalRecords = try f.records
                let reopenedRecords = try f.environment.scan()
                try #require(reopenedRecords == originalRecords)
                stage = "alter \(edit) receipt"
                try alterReceipt(f, revision: try #require(interruptionRevision)) { data in
                    var body = try #require(JSONSerialization.jsonObject(with: data) as? Object)
                    var pairs = try #require(body["interruptedIssues"] as? [Any])
                    var progress = try #require(pairs[1] as? Object)
                    var issue = try #require(progress["issue"] as? Object)
                    let order = try #require(progress["issueReadOrder"] as? UInt64)
                    if !["same", "omit", "misaligned", "repository", "id", "number"].contains(edit) {
                        issue["digest"] = AdmissionFixture.tree
                    }
                    if edit == "order" || edit == "misaligned" { progress["issueReadOrder"] = order - 1 }
                    if edit == "repository" { progress["repository"] = 101 }
                    if edit == "id" { issue["id"] = "other" }
                    if edit == "number" { issue["number"] = 18 }
                    progress["issue"] = issue
                    pairs[1] = progress
                    body["interruptedIssues"] = pairs
                    var confirmations = try #require(body["confirmations"] as? [Any])
                    var read = try #require(confirmations[1] as? Object)
                    if !["conflict", "misaligned", "changed", "order", "repository", "id", "number"].contains(edit) {
                        read["samples"] = nil
                    }
                    confirmations[1] = read
                    body["confirmations"] = edit == "omit" || edit == "noConfirmation" ? nil : confirmations
                    return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
                }
                stage = "save \(edit) fixture"
                file = f.fixture
            } catch {
                Issue.record(error, "\(edit): \(stage)")
                throw error
            }
            if ["same", "omit"].contains(edit) {
                var reopened = try AdmissionFixture.scripted(file)
                reopened.time = 511
                #expect(try reopened.plan().attempt.order.validUntil == 750)
            } else {
                #expect(throws: DuskError.incompatible, "\(edit)") { try Portfolio(file.reference) }
            }
        }
    }

    @Test func dispatchRequiresAnAssessedIssueAtEachDecision() throws {
        for decision in ["retry", "claim", "initiation"] {
            for moved in [false, true] {
                let file: Fixture
                let saved: Records
                do {
                    var f = try AdmissionFixture.scripted()
                    var attempt: Attempt?
                    if decision == "retry" {
                        attempt = try f.ambiguousAttempt()
                    } else {
                        try f.admit()
                        try #require(f.submit(f.assignment()).kind == .committed)
                        if decision == "initiation" { attempt = try f.claim() }
                    }
                    try f.refresh()
                    let before = try f.records.revision
                    switch decision {
                    case "retry":
                        let permission = try f.retry(#require(attempt), until: 200)
                        try #require(f.submit(.authorizeRetry(permission)).kind == .committed)
                    case "claim": _ = try f.claim()
                    default:
                        var calls = 0
                        _ = try f.portfolio.initiate(#require(attempt), request: UUID(), now: { 100 }) { calls += 1 }
                        try #require(calls == 1)
                    }
                    let issue = try #require(f.task.baseline?.issue)
                    f.repository = listing(issue, edited: IssueDigest(id: issue.id, number: issue.number,
                                                                      digest: AdmissionFixture.tree))
                    try f.refresh()
                    let after = try f.records.revision
                    try #require(f.task.baseline?.changes == 2)
                    f.repository = AdmissionFixture.stub()
                    let relay = try f.relay(.noImpact)
                    try f.fixture.reference.retainTurn(relay.record)
                    try #require(f.submit(.recordAssessment(relay)).kind == .committed)
                    saved = try f.records
                    if moved {
                        // Move the edit and reversion before the decision. The later
                        // assessment still covers both changes in the final task.
                        var early: Any?
                        try changeObservation(f, revision: before) { body, _ in
                            early = body["confirmations"]
                            body["confirmations"] = nil
                        }
                        var late: Any?
                        try changeObservation(f, revision: after) { body, _ in
                            late = body["confirmations"]
                            body["confirmations"] = early
                        }
                        try changeObservation(f, revision: before) { body, _ in body["confirmations"] = late }
                    }
                    file = f.fixture
                }
                if moved {
                    #expect(throws: DuskError.incompatible, "\(decision)") { try Portfolio(file.reference) }
                } else {
                    #expect(try AdmissionFixture.scripted(file).records == saved)
                }
            }
        }
    }
}
