import ComposableArchitecture
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing
import os

/// The peer has no executable or writable target. Its return values exercise
/// the same claim, initiation, control and observation path as a transport.
private struct Peer: Sendable {
    let requests = OSAllocatedUnfairLock(initialState: [ReceiverRequest]())
    let effect = OSAllocatedUnfairLock<EffectObservation.Effect>(initialState: .absent)
    let writers = OSAllocatedUnfairLock<EffectObservation.Writers>(initialState: .clear)
    let lost = OSAllocatedUnfairLock(initialState: false)

    var client: ExecutionClient {
        ExecutionClient(capacity: 1, supports: { $0.scope.responsibility == .readOnlyReview },
                        permitsScratch: { _ in false }, connect: { order in
            let supported = ReceiverCapabilities(major: 1, host: order.host, features: ReceiverCapabilities.Feature.allCases,
                                                 responsibilities: [.readOnlyReview])
            return .init(capabilities: supported, initiate: { bytes in
                let start = try Wire.decode(ReceiverRequest.self, from: bytes)
                try start.validate(supported, order: order)
                requests.withLock { $0.append(start) }
            }, exchange: { bytes in
                let input = try Wire.decode(ReceiverRequest.self, from: bytes)
                try input.validate(supported, order: order)
                let started = requests.withLock { log in
                    log.append(input)
                    return log.contains { $0.key == input.key && $0.action == .start }
                }
                if lost.withLock({ $0 }) { throw DuskError.uncertain }
                let finished = effect.withLock { $0 == .verified }
                let stopped = input.action == .stop
                let closed = !started || finished || stopped
                let report = ReceiverReport(
                    major: 1, key: input.key, disposition: started ? .accepted : .excluded,
                    active: !closed, result: started && closed ? (stopped ? .interrupted : .succeeded) : nil,
                    launchClosed: closed, stopped: stopped, highWater: 0, stream: closed ? .ended : .open,
                    observationGap: false, events: [])
                return try Wire.encode(report)
            })
        }, observe: { order in
            try EffectObservation(key: order.identity, effect: effect.withLock { $0 }, writers: writers.withLock { $0 },
                                  reference: "fixture observation", targetMatches: true)
        })
    }

    func effects(_ f: AdmissionFixture, observer: DispatchObserver = DispatchObserver()) -> DispatchEffects {
        DispatchEffects(portfolio: f.portfolio, client: client, observer: observer, now: { f.time }, uuid: UUIDGenerator { UUID() })
    }
}

@Suite struct DispatchJourney {
    @Test @MainActor func notificationCompetesWithAnInFlightRecoveryScan() async throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let before = try f.records
        let operation = try #require(before.intents.first?.operation)
        let id = UUID()
        let request = try OwnerRequest(command: .refresh, input: Wire.encode(Refresh(selection: f.selection.id)),
                                       requestID: id)
        let notification = DiscoveryTrigger.notification(request: id, revision: before.revision + 1)
        let peer = Peer()
        let proposals = OSAllocatedUnfairLock(initialState: [UUID: DiscoveryTrigger]())
        let contenders = DispatchGroup()
        contenders.enter()
        contenders.enter()
        let observer = DispatchObserver { point, target, attempt in
            guard case .preparedClaim(let trigger, let revision) = point else { return }
            let attempt = try #require(attempt)
            try #require(target == operation && revision == before.revision + 1)
            try proposals.withLock { seen in
                try #require(seen.count < 2 && seen[attempt] == nil)
                seen[attempt] = trigger
            }
            contenders.leave()
            guard contenders.wait(timeout: .now() + 5) == .success else {
                Issue.record("The two proposals did not reach the writer together")
                throw DuskError.stale
            }
        }
        // The monitor has started a read. Commit the refresh before its
        // snapshot returns, then let both scans use the same revision.
        let state = Engine.State(committed: before, enabled: true, scanning: true)
        let store = Store(initialState: state) { Engine() } withDependencies: {
            f.install(in: &$0)
            $0.uuid = UUIDGenerator { UUID() }
            $0.executionClient = peer.client
            $0.dispatchObserver = observer
        }
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { reply in
            #expect(reply.kind == .committed && reply.requestID == id && reply.revision == before.revision + 1)
        }
        await store.send(.submitted(job, retries: 2)).finish()
        await store.send(.discover).finish()
        try #require(store.pendingNotification == notification)
        let snapshot = try f.records
        await store.send(.scanned(snapshot, .monitor)).finish()
        let seen = proposals.withLock { $0 }
        #expect(seen.count == 2 && seen.values.contains(.monitor) && seen.values.contains(notification))
        let after = try f.records
        let winner = try #require(after.dispatch.latest(operation))
        #expect(after.dispatch.attempts.count == 1 && seen[winner.id] != nil)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.start])
        #expect(after.uses == before.uses && store.pendingNotification == nil && !store.scanning)
    }

    @Test(arguments: [EffectObservation.Effect.unknown, .ambiguous], [EffectObservation.Effect.absent, .verified])
    @MainActor func exclusionStillNeedsAnEffectCheck(
        _ missing: EffectObservation.Effect, _ result: EffectObservation.Effect
    ) async throws {
        let file: Fixture
        let claim: Attempt
        let peer = Peer()
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            claim = try f.claim()
            peer.effect.withLock { $0 = missing }
            let saved = try peer.effects(f).reconcile(claim.id)
            let excluded = try #require(saved.dispatch.latest(claim.operation))
            #expect(excluded.delivery == .excluded && excluded.cleared && excluded.stream == .ended)
            #expect(!excluded.provenUnsent && !excluded.verified && !excluded.mayRetry)
            #expect(!saved.dispatch.canStart(claim.operation, at: 101))
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        let before = try f.records
        let excluded = try #require(before.dispatch.latest(claim.operation))
        try #require(excluded.needsInspection)
        peer.effect.withLock { $0 = result }
        let store = TestStore(initialState: Engine.State(committed: before)) { Engine() } withDependencies: {
            f.install(in: &$0)
            $0.uuid = UUIDGenerator { UUID() }
            $0.executionClient = peer.client
        }
        await store.send(.discover) { $0.scanning = true }
        await store.receive(\.scanned) {
            $0.scanning = false
            $0.cursor = 1
            $0.observing = [claim.id]
        }
        await store.receive(\.dispatched) {
            $0.observing = []
            $0.committed = (try? f.records) ?? before
        }
        await store.finish()
        let after = try f.records
        let resolved = try #require(after.dispatch.latest(claim.operation))
        #expect(resolved.id == claim.id && resolved.delivery == .excluded && !resolved.needsInspection)
        #expect(resolved.acceptedAt == nil && !resolved.verified && !resolved.mayRetry)
        #expect(resolved.provenUnsent == (result == .absent))
        #expect(after.dispatch.canStart(claim.operation, at: 101) == (result == .absent))
        #expect(after.uses == before.uses && after.dispatch.retries.isEmpty)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude, .inspect])
    }

    @Test(arguments: [EffectObservation.Effect.verified, .ambiguous, .absent])
    func writerClearanceAfterPartialEffect(_ effect: EffectObservation.Effect) throws {
        let file: Fixture
        let claim: Attempt
        let partial: EffectObservation
        let peer = Peer()
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let plan = try f.plan()
            claim = plan.attempt
            _ = try peer.effects(f).start(plan)
            partial = try claim.proof(.partial, .present)
            let input = try AttemptObservation(report: claim.report(terminal: .succeeded, closed: true), proof: partial)
            let held = try f.portfolio.observe(claim.id, input, request: UUID(), time: 101)
            #expect(held.dispatch.reservations == [claim.order.writerKeys[0]: claim.id])
            #expect(held.dispatch.latest(claim.operation)?.needsInspection == true)
            file = f.fixture
        }
        do {
            var f = try AdmissionFixture(file)
            f.time = 102
            peer.lost.withLock { $0 = effect != .verified }
            peer.effect.withLock { $0 = effect }
            let updated = try peer.effects(f).reconcile(claim.id)
            let latest = try #require(updated.dispatch.latest(claim.operation))
            #expect(latest.cleared && updated.dispatch.reservations.isEmpty)
            #expect(latest.observer?.writers == .clear && !latest.needsInspection)
            #expect(latest.partialEffect == partial && latest.observer?.effect == effect)
            #expect(latest.verified == (effect == .verified))
            #expect(!latest.mayRetry && !latest.provenUnsent)
            #expect(try peer.effects(f).reconcile(claim.id) == updated)
        }
        let saved = try Portfolio(file.reference).load()
        #expect(saved.dispatch.reservations.isEmpty)
        #expect(!saved.dispatch.canStart(claim.operation, at: 103))
        #expect(peer.requests.withLock { $0.filter { $0.action == .start }.count } == 1)
        #expect(saved.dispatch.latest(claim.operation)?.partialEffect == partial)
        #expect(saved.dispatch.success(claim.operation) == (effect == .verified))
    }

    @Test func retryPreflightChecksTheEarlierAmbiguityAcrossAnExcludedClaim() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try f.claim()
        let lost = try AttemptObservation(report: first.report(terminal: .succeeded, closed: true),
                                          proof: first.proof(.ambiguous, .clear))
        try f.portfolio.observe(first.id, lost, request: UUID(), time: 100)

        func permit(after id: UUID) throws {
            let permission = try RetryPermission(expected: f.expected, operation: first.operation, attempt: id,
                                                  validUntil: 150, acknowledgeDuplicate: true)
            try #require(f.submit(.authorizeRetry(permission)).kind == .committed)
        }
        try permit(after: first.id)
        let excluded = try f.claim()
        let absent = try AttemptObservation(report: excluded.report(.excluded, closed: true),
                                            proof: excluded.proof(.absent, .clear))
        try f.portfolio.observe(excluded.id, absent, request: UUID(), time: 100)
        try permit(after: excluded.id)
        let third = try f.plan()
        let peer = Peer()
        let observed = OSAllocatedUnfairLock(initialState: [UUID]())
        let client = ExecutionClient(
            capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
            connect: peer.client.connect, observe: { order in
                observed.withLock { $0.append(order.attempt) }
                if order.attempt == first.id { return try first.proof(.verified, .clear) }
                return try peer.client.observe(order)
            })
        let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                      now: { 101 }, uuid: UUIDGenerator { UUID() })
        let result = try effects.start(third)
        #expect(observed.withLock { $0 } == [third.attempt.id, first.id, third.attempt.id])
        #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude])
        #expect(result.dispatch.success(first.operation) && result.dispatch.reservations.isEmpty)
        #expect(result.dispatch.retries[first.id]?.consumedBy == excluded.id)
        #expect(result.dispatch.retries[excluded.id]?.consumedBy == third.attempt.id)
        #expect(!result.dispatch.canStart(first.operation, at: 102))
    }

    @Test func failingControlsCannotStarveLaterAttempts() throws {
        let f = try AdmissionFixture()
        var state = try Engine.State(committed: f.records)
        let waiting = (0..<32).map { _ in UUID() }
        var scheduled: [UUID] = []
        for _ in 0..<8 {
            let batch = state.controlBatch(waiting)
            #expect(batch.count == 4 && state.controlling == Set(batch))
            #expect(state.controlBatch(waiting).isEmpty)
            scheduled.append(contentsOf: batch)
            // Every send fails. All 32 requests remain pending for the next scan.
            state.controlling.removeAll()
        }
        #expect(scheduled == waiting)
        #expect(state.controlBatch(waiting) == Array(waiting.prefix(4)))
        state.controlling.remove(waiting[0])
        #expect(state.controlBatch(waiting) == [waiting[4]])
    }

    @Test func lateInspectionIsRecordedWithoutReopeningTheStoppedTurn() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let peer = Peer()
        let plan = try f.plan()
        let sent = try peer.effects(f).start(plan)
        let prior = try #require(sent.dispatch.latest(plan.attempt.operation))
        let reply = try prior.report(active: true)
        let client = ExecutionClient(
            capacity: 1, supports: { _ in true }, permitsScratch: { _ in false },
            connect: { order in
                let channel = try peer.client.connect(order)
                return .init(capabilities: channel.capabilities, initiate: channel.initiate) { _ in
                    try f.submit(.stop(StopOperation(operation: prior.operation, attempt: prior.id)))
                    _ = try peer.effects(f).reconcile(prior.id, controlOnly: true)
                    return try Wire.encode(reply)
                }
            }, observe: peer.client.observe)
        let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                      now: { 100 }, uuid: UUIDGenerator { UUID() })
        let saved = try effects.reconcile(prior.id)
        let last = try #require(saved.dispatch.latest(prior.operation))
        #expect(last.controlDelivered && !last.active && last.launchClosed && last.terminal == .interrupted)
        #expect(!saved.dispatch.canStart(prior.operation, at: 100))
        let evidence = try f.portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [saved.revision])
        }
        let bytes = try #require(evidence)
        let retained = try Wire.decode(DispatchEvidence.self, from: bytes)
        #expect(retained.retainedLateReply == true && retained.report == reply)
    }

    @Test func inspectionBeforeClosureCannotReleaseTheWritersClaim() throws {
        let file: Fixture
        let claim: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let peer = Peer()
            let plan = try f.plan()
            claim = plan.attempt
            _ = try peer.effects(f).start(plan)
            _ = try peer.effects(f).reconcile(claim.id)
            peer.lost.withLock { $0 = true }
            let client = ExecutionClient(
                capacity: 1, supports: { _ in true }, permitsScratch: { _ in false },
                connect: peer.client.connect, observe: { _ in
                    let sampled = try claim.proof(.absent, .clear)
                    // The control finishes while the older inspection is still returning.
                    try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
                    let stopped = try AttemptObservation(
                        report: claim.report(terminal: .interrupted, closed: true, stopped: true),
                        proof: claim.proof(.unknown, .present))
                    try f.portfolio.observe(claim.id, stopped, request: UUID(), time: 100)
                    return sampled
                })
            let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                          now: { 100 }, uuid: UUIDGenerator { UUID() })
            let saved = try effects.reconcile(claim.id)
            let last = try #require(saved.dispatch.latest(claim.operation))
            #expect(last.controlDelivered && last.releasedSlot && !last.cleared)
            #expect(saved.dispatch.reservations[claim.order.writerKeys[0]] == claim.id)
            file = f.fixture
        }
        let reopened = try Portfolio(file.reference)
        #expect(try reopened.load().dispatch.reservations.count == 1)
        let clearance = try AttemptObservation(
            report: claim.report(terminal: .interrupted, closed: true, stopped: true),
            proof: claim.proof(.absent, .clear))
        let saved = try reopened.observe(claim.id, clearance, request: UUID(), time: 101)
        #expect(saved.dispatch.reservations.isEmpty)
    }

    @Test(arguments: [EffectObservation.Effect.verified, .duplicate])
    func independentEvidenceBeforeAcceptance(_ effect: EffectObservation.Effect) throws {
        let file: Fixture
        let claim: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let peer = Peer()
            let plan = try f.plan()
            claim = plan.attempt
            _ = try peer.effects(f).start(plan)
            peer.lost.withLock { $0 = true }
            peer.effect.withLock { $0 = effect }
            let snapshot = try peer.effects(f).reconcile(claim.id)
            let observed = try #require(snapshot.dispatch.latest(claim.operation))
            #expect(observed.observer?.effect == effect)
            #expect(observed.delivery == .dispatched && observed.acceptedAt == nil && observed.terminal == nil)
            #expect(!observed.verified && !observed.cleared && !observed.mayRetry)
            #expect(!snapshot.dispatch.canStart(claim.operation, at: 101))
            file = f.fixture
        }
        let reopened = try Portfolio(file.reference)
        let facts = try reopened.load()
        #expect(facts.dispatch.latest(claim.operation)?.observer?.effect == effect)
        #expect(facts.dispatch.reservations.count == 2)
        let final = try AttemptObservation(
            report: claim.report(terminal: .succeeded, closed: true),
            proof: claim.proof(.unknown, .clear))
        let saved = try reopened.observe(claim.id, final, request: UUID(), time: 102)
        #expect(saved.dispatch.success(claim.operation))
        #expect(try OperationInspection(saved, operation: claim.operation, at: 102).confirmedDuplication
                == (effect == .duplicate))
        #expect(!saved.dispatch.canStart(claim.operation, at: 103))
    }

    @Test @MainActor func ordinaryDiscoveryRecoversAnOmittedNotification() async throws {
        let f = try AdmissionFixture()
        try f.admit()
        let before = try f.records
        let peer = Peer()
        let id = UUID(0)
        let ids = UUIDGenerator.incrementing
        let store = TestStore(initialState: Engine.State(committed: before)) {
            Engine()
        } withDependencies: {
            f.install(in: &$0)
            $0.uuid = ids
            $0.executionClient = peer.client
        }
        try f.submit(f.assignment())
        let recorded = try f.records
        await store.send(.discover) { $0.scanning = true }
        await store.receive(\.scanned) {
            $0.scanning = false
            $0.committed = recorded
            $0.observing = [id]
        }
        await store.receive(\.dispatched) {
            $0.observing = []
            $0.committed = (try? f.records) ?? before
        }
        await store.finish()
        let after = try f.records
        #expect(after.dispatch.attempts.count == 1)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.start])
        let claim = try #require(after.dispatch.attempts.first)
        #expect(claim.delivery == .dispatched && claim.acceptedAt == nil)
        let active = try peer.effects(f).reconcile(claim.id)
        #expect(active.dispatch.attempts[0].activityAt == 100)
        #expect(active.dispatch.attempts[0].acceptedAt == 100)
        #expect(!active.dispatch.attempts[0].verified)
        peer.effect.withLock { $0 = .verified }
        let completed = try peer.effects(f).reconcile(claim.id)
        #expect(completed.dispatch.success(claim.operation))
        #expect(completed.dispatch.reservations.isEmpty)
        #expect(try completed.nextClaim(at: 101, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
        #expect(peer.requests.withLock { $0.filter { $0.action == .start }.count } == 1)
    }

    @Test(arguments: [DispatchObserver.Boundary.beforeValidation, .validated, .initiated])
    func controlsOrderAgainstTheFirstSend(_ boundary: DispatchObserver.Boundary) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let peer = Peer()
        let plan = try f.plan()
        let observer = DispatchObserver { point, operation, attempt in
            guard point == boundary else { return }
            do {
                let reply = try f.submit(.stop(StopOperation(operation: operation, attempt: attempt)))
                #expect(reply.kind == .committed)
            } catch {
                Issue.record(error)
            }
        }
        let effects = peer.effects(f, observer: observer)
        _ = try effects.start(plan)
        let after = try effects.reconcile(plan.attempt.id)
        let current = try #require(after.dispatch.latest(plan.attempt.operation))
        let actions = peer.requests.withLock { $0.map(\.action) }
        #expect(actions.contains(.stop))
        #expect(after.dispatch.stopped.contains(current.operation))
        #expect(current.controlDelivered && current.cleared)
        if boundary == .initiated {
            #expect(actions.first == .start)
            #expect(current.delivery == .accepted && current.terminal == .interrupted)
        } else {
            #expect(!actions.contains(.start))
            #expect(current.provenUnsent)
        }
        #expect(!after.dispatch.canStart(current.operation, at: 101))
        #expect(try f.submit(.stop(StopOperation(operation: current.operation, attempt: UUID()))).kind == .refused)
    }

    @Test func transportLossIsNotTerminationOrPermissionToRestart() throws {
        let file: Fixture
        let attempt: Attempt
        let peer = Peer()
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let plan = try f.plan()
            let sent = try peer.effects(f).start(plan)
            attempt = try #require(sent.dispatch.attempts.first)
            peer.lost.withLock { $0 = true }
            peer.writers.withLock { $0 = .unknown }
            let missing = try peer.effects(f).reconcile(attempt.id)
            #expect(missing.dispatch.attempts[0].contact == .transportLost)
            #expect(missing.dispatch.reservations.count == 2)
            #expect(!missing.dispatch.canStart(attempt.operation, at: 101))
            #expect(!missing.dispatch.attempts[0].mayRetry)
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        peer.lost.withLock { $0 = false }
        peer.effect.withLock { $0 = .verified }
        peer.writers.withLock { $0 = .clear }
        let complete = try peer.effects(f).reconcile(attempt.id)
        #expect(complete.dispatch.attempts.count == 1)
        #expect(complete.dispatch.success(attempt.operation))
        #expect(complete.dispatch.attempts[0].id == attempt.id)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.start, .inspect, .inspect])
        let request = try OwnerRequest(command: .operation, input: Wire.encode(attempt.operation))
        let reply = try f.portfolio.inspect(request, caller: OwnerID.current, time: 102)
        let view = try Wire.decode(OperationInspection.self, from: #require(reply.payload))
        #expect(view.attempts == complete.dispatch.attempts)
        #expect(!view.eligible && !view.possibleDuplication)
        #expect(try f.records == complete)
    }

    @Test func writerRejectsExpiryAndShutdownAfterPreparation() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let attempt = try f.claim()
        #expect(throws: DuskError.held) {
            try f.portfolio.initiate(attempt, request: UUID(), now: { 500 }) { Issue.record("Expired start") }
        }
        f.portfolio.handoff.close()
        #expect(throws: DuskError.held) {
            try f.portfolio.initiate(attempt, request: UUID(), now: { 105 }) { Issue.record("Late start") }
        }
        #expect(try f.records.dispatch.attempts == [attempt])
    }

    @Test @MainActor func stopDoesNotWaitForAnOutstandingObservation() async throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let peer = Peer()
        let plan = try f.plan()
        let active = try peer.effects(f).start(plan)
        let claim = try #require(active.dispatch.attempts.first)
        try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
        var state = Engine.State(committed: try f.records)
        // The earlier inspect is still pending when the control commits.
        state.observing = [claim.id]
        let store = TestStore(initialState: state) { Engine() } withDependencies: {
            f.install(in: &$0)
            $0.executionClient = peer.client
        }
        await store.send(.discover) { $0.scanning = true }
        await store.receive(\.scanned) {
            $0.scanning = false
            $0.controlling = [claim.id]
        }
        await store.receive(\.controlled) {
            $0.controlling = []
            $0.committed = (try? f.records) ?? active
        }
        await store.finish()
        #expect(store.state.observing == [claim.id])
        #expect(peer.requests.withLock { $0.map(\.action) } == [.start, .stop])
        let closed = try f.records
        #expect(closed.dispatch.latest(claim.operation)?.controlDelivered == true)
        let late = try AttemptObservation(report: claim.report(active: true))
        #expect(throws: DuskError.conflict) {
            try f.portfolio.observe(claim.id, late, request: UUID(), time: 103)
        }
        #expect(try f.records == closed)
    }

    @Test func verificationIsCommittedBeforeCompletionReturns() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let peer = Peer()
        let plan = try f.plan()
        let seen = OSAllocatedUnfairLock(initialState: [UUID]())
        let watch = DispatchObserver { point, operation, id in
            guard point == .received, let id else { return }
            let snapshot = try f.records
            #expect(snapshot.dispatch.success(operation))
            #expect(snapshot.dispatch.latest(operation)?.id == id)
            #expect(snapshot.dispatch.latest(operation)?.verifiedAt == 100)
            seen.withLock { $0.append(id) }
        }
        let effects = peer.effects(f, observer: watch)
        _ = try effects.start(plan)
        _ = try effects.reconcile(plan.attempt.id)
        #expect(seen.withLock { $0.isEmpty })
        peer.effect.withLock { $0 = .verified }
        _ = try effects.reconcile(plan.attempt.id)
        _ = try effects.reconcile(plan.attempt.id)
        #expect(seen.withLock { $0 } == [plan.attempt.id])
    }

    @Test func earlierScanCannotLiftANewerStorageHold() throws {
        let f = try AdmissionFixture()
        let gate = f.portfolio.handoff
        let before = gate.generation
        gate.failed()
        gate.reconciled(through: before)
        #expect(!gate.available)
        _ = try f.environment.scan()
        #expect(gate.available)
    }

    @Test @MainActor func startupRefreshCannotClearAnUnconfirmedOwnerControl() async throws {
        let f = try AdmissionFixture()
        try f.admit()
        let pause = try f.prepare(.pause).instruction
        let gate = f.portfolio.handoff
        gate.failed(pause)
        let before = try f.records
        // Equal request IDs from different callers still have separate receipts.
        let controller = try withDependencies {
            f.install(in: &$0)
            $0.uuid = .constant(pause.request)
        } operation: { try Controller(facts: before) }
        try await controller.reconcile()
        let refreshed = try f.records
        #expect(refreshed.revision == before.revision + 1)
        #expect(refreshed.uses == before.uses && refreshed.intents.isEmpty)
        #expect(!gate.available && gate.pending.map(\.request) == [pause.request])
        #expect(try f.portfolio.lookup(pause) == nil)
        let permit = try f.prepare(f.assignment()).decide()
        #expect(throws: DuskError.storage) { try f.portfolio.commit(permit, now: { 100 }) }
        let recovered = try f.environment.scan()
        #expect(recovered.paused && gate.available && gate.pending.isEmpty)
        #expect(try f.portfolio.lookup(pause)?.kind == .committed)
    }

    @Test func storageHoldRecoversAnUnconfirmedRestrictionBeforeConsumption() throws {
        let f = try AdmissionFixture()
        try f.admit()
        let permit = try f.prepare(f.assignment()).decide()
        let control = try f.prepare(.pause).instruction
        f.portfolio.handoff.failed(control)
        #expect(throws: DuskError.storage) { try f.portfolio.commit(permit, now: { 100 }) }
        #expect(try f.records.intents.isEmpty)
        let saved = try f.environment.scan()
        #expect(saved.paused && f.portfolio.handoff.pending.isEmpty)
        #expect(try f.portfolio.lookup(control)?.kind == .committed)
        #expect(try f.environment.scan() == saved)
        #expect(try f.submit(f.assignment()).kind == .refused)
    }
}
