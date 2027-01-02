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

/// The service can turn an error from a test peer into an observation. Keep
/// the first callback failure for the test that owns the two competing calls.
private final class ObservationWindow: Sendable {
    struct Failure: Error {
        let sample: String
        let phase: String
        let expected: String
        let line: Int
    }

    private typealias Driver = @MainActor @Sendable () async throws -> Void
    private struct State {
        var driver: Task<Void, Never>?
        var entered = false
        var released = false
        var completed = false
        var phase = "setup"
        var failure: Error?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let start = AsyncStream<Driver>.makeStream()
    private let resume = DispatchSemaphore(value: 0)
    private let finished = DispatchSemaphore(value: 0)
    private let sample: String

    init(_ sample: String) { self.sample = sample }

    private func fail(_ error: Error) {
        let driver = state.withLock {
            if $0.failure == nil { $0.failure = error }
            return $0.driver
        }
        resume.signal()
        finished.signal()
        driver?.cancel()
    }

    func callback<T>(_ work: () throws -> T) throws -> T {
        do { return try work() }
        catch {
            fail(error)
            throw error
        }
    }

    func check(_ valid: Bool, _ expected: String = "callback", line: Int = #line) throws {
        guard valid else {
            let error = Failure(sample: sample, phase: state.withLock { $0.phase }, expected: expected, line: line)
            fail(error)
            throw error
        }
    }

    func reached(_ phase: String) { state.withLock { $0.phase = phase } }

    func enter(_ drive: @escaping @MainActor @Sendable () async throws -> Void) throws {
        let first = state.withLock {
            guard !$0.entered, $0.failure == nil else { return false }
            $0.entered = true
            $0.phase = "ordinary callback"
            return true
        }
        try check(first, "single entry")
        start.continuation.yield(drive)
        try check(resume.wait(timeout: .now() + .seconds(10)) == .success, "release")
        try check(state.withLock { $0.released && $0.failure == nil })
    }

    func release() throws {
        let first = state.withLock {
            guard $0.entered, !$0.released, $0.failure == nil else { return false }
            $0.released = true
            $0.phase = "released"
            return true
        }
        try check(first, "single release")
        resume.signal()
    }

    func waitForCompletion() throws {
        try check(finished.wait(timeout: .now() + .seconds(10)) == .success, "completion")
        try check(state.withLock { $0.completed && $0.failure == nil })
    }

    // Wait for the main actor before starting either watchdog. The ordinary
    // callback submits the work only after its own preconditions hold.
    private func arm() async {
        await withCheckedContinuation { ready in
            let driver = Task { @MainActor in
                ready.resume()
                for await drive in start.stream {
                    do {
                        try Task.checkCancellation()
                        reached("driver entered")
                        try await drive()
                        try check(state.withLock { $0.released }, "driver release")
                    } catch { fail(error) }
                }
            }
            state.withLock { $0.driver = driver }
        }
    }

    func run<T: Sendable>(_ inspect: @escaping @Sendable () throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            await arm()
            let result: Result<T, Error> = await withCheckedContinuation { continuation in
                // The parked inspection must not occupy a worker that the
                // Engine needs to schedule its competing scan or control.
                Thread.detachNewThread {
                    let result = Result { try inspect() }
                    if case .failure(let error) = result { self.fail(error) }
                    self.state.withLock {
                        $0.completed = true
                        $0.phase = "inspection returned"
                    }
                    self.finished.signal()
                    self.start.continuation.finish()
                    continuation.resume(returning: result)
                }
            }
            let driver = state.withLock { $0.driver }
            await driver?.value
            if let error = state.withLock({ $0.failure }) { throw error }
            try check(state.withLock { $0.entered && $0.released }, "entry")
            return try result.get()
        } onCancel: { self.fail(CancellationError()) }
    }
}

@Suite struct DispatchJourney {
    /// Supply a recorded reply and let another observation finish while the
    /// independent check is in flight. No receiver process is involved.
    private func inspection(
        _ f: AdmissionFixture, returning report: ReceiverReport, time: Int64 = 103,
        request: UUID = UUID(), supportsStop: Bool = true, window: ObservationWindow? = nil,
        observe: @escaping @Sendable () throws -> EffectObservation
    ) -> DispatchEffects {
        let peer = Peer().client
        let client = ExecutionClient(capacity: 1, supports: peer.supports, permitsScratch: peer.permitsScratch,
                                     connect: { order in
            let supported = ReceiverCapabilities(major: 1, host: order.host,
                                                 features: ReceiverCapabilities.Feature.allCases.filter { supportsStop || $0 != .stop },
                                                 responsibilities: [.readOnlyReview])
            return .init(capabilities: supported, initiate: { _ in Issue.record("Unexpected start") }) { data in
                let input = try Wire.decode(ReceiverRequest.self, from: data)
                try input.validate(supported, order: order)
                let expected: ReceiverRequest.Action = report.stopped ? .stop : .inspect
                if let window {
                    try window.check(input.action == expected && input.key == report.key, "matching receiver request")
                    if expected == .stop { window.reached("Stop exchange") }
                } else { #expect(input.action == expected) }
                return try Wire.encode(report)
            }
        }, observe: { _ in try window?.callback(observe) ?? observe() })
        let next = OSAllocatedUnfairLock(initialState: request)
        let ids = UUIDGenerator {
            next.withLock { id in
                defer { id = UUID() }
                return id
            }
        }
        return DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                               now: { time }, uuid: ids)
    }

    private func gappedEvents(stop: Bool = true) -> [MaterialEvent] {
        (1...13).map { MaterialEvent(id: UUID(), sequence: $0, kind: .progress, reference: "work") }
            + [MaterialEvent(id: UUID(), sequence: 15, kind: stop ? .stop : .progress, reference: "after gap")]
    }

    @Test(arguments: ["unchanged", "present", "unknown"], [EffectObservation.Writers.clear, .isolated])
    func controlOvertakesInitialWriterClearance(_ sample: String, _ writers: EffectObservation.Writers) throws {
        for time: Int64 in [103, 104] {
            let file: Fixture
            let saved: Records
            let claim: Attempt
            do {
                let f = try AdmissionFixture()
                try f.admit()
                try f.submit(f.assignment())
                claim = try f.claim()
                let report = try claim.report(.excluded, closed: true)
                let seed = try claim.proof(.unknown, .present)
                let initial = AttemptObservation(report: report, proof: seed, prior: claim)
                let before = try f.portfolio.observe(claim.id, initial, request: UUID(), time: 101)
                let first = try #require(before.dispatch.latest(claim.operation))
                try #require(first.releasedSlot && !first.cleared && before.dispatch.freeSlot(capacity: 1) == 0)
                let recent = sample == "unchanged" ? seed : EffectObservation(
                    key: seed.key, effect: .unknown, writers: sample == "present" ? .present : .unknown,
                    reference: "control observation", targetMatches: true)
                let stopped = try claim.report(.excluded, closed: true, stopped: true)
                let control = inspection(f, returning: stopped) { recent }
                let earlier = inspection(f, returning: report, time: time) {
                    try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
                    let during = try control.reconcile(claim.id, controlOnly: true)
                    #expect(during.dispatch.reservations == before.dispatch.reservations)
                    return try claim.proof(.absent, writers)
                }
                saved = try earlier.reconcile(claim.id)
                let last = try #require(saved.dispatch.latest(claim.operation))
                #expect(last.controlDelivered && saved.dispatch.stopped.contains(claim.operation))
                #expect(last.observer == recent && !last.cleared && saved.dispatch.needsInspection(last))
                #expect(saved.dispatch.reservations == before.dispatch.reservations)
                file = f.fixture
            }
            var f = try AdmissionFixture(file)
            f.time = 105
            #expect(try f.records == saved)
            let next = try f.assignAnotherReview()
            #expect(try f.records.nextClaim(at: 105, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
            let fresh = try inspection(f, returning: claim.report(.excluded, closed: true), time: 106) {
                try claim.proof(.absent, writers)
            }.reconcile(claim.id)
            #expect(fresh.dispatch.reservations.isEmpty)
            #expect(try f.plan().attempt.operation == next)
        }
    }

    @Test(arguments: ["unavailable", "verified", "partial"])
    @MainActor func scheduledControlProtectsWritersDuringInspection(_ sample: String) async throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let closed = try claim.report(.excluded, closed: true)
        let seed = try EffectObservation(key: claim.order.identity, effect: .unknown, writers: .present,
                                         reference: "fixture observation", targetMatches: true)
        let initial = AttemptObservation(report: closed, proof: seed, prior: claim)
        let before = try f.portfolio.observe(claim.id, initial, request: UUID(), time: 101)
        let prior = try #require(before.dispatch.latest(claim.operation))
        let effect = EffectObservation.Effect(rawValue: sample) ?? .absent
        var earlier = try before.dispatch.observation(for: prior, proof: claim.proof(effect, .clear))
        earlier.report = closed
        try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
        var state = Engine.State(committed: try f.records)
        state.observing = [claim.id]
        let peer = Peer()
        peer.lost.withLock { $0 = sample == "unavailable" }
        peer.writers.withLock { $0 = .present }
        peer.effect.withLock { $0 = .unknown }
        let store = Store(initialState: state) { Engine() } withDependencies: {
            f.install(in: &$0)
            $0.uuid = UUIDGenerator { UUID() }
            $0.executionClient = peer.client
        }
        await store.send(.discover).finish()
        #expect(peer.requests.withLock { $0.map(\.action) } == [.stop])
        let after = try f.portfolio.observe(claim.id, earlier, request: UUID(), time: 104)
        let attempt = try #require(after.dispatch.latest(claim.operation))
        #expect(after.requiresControl(attempt) == (sample == "unavailable"))
        #expect(!attempt.cleared && after.dispatch.reservations == before.dispatch.reservations)
        if sample == "verified" { #expect(attempt.independentEffect == earlier.proof) }
        if sample == "partial" { #expect(attempt.partialEffect == earlier.proof) }
    }

    @Test(arguments: [EffectObservation.Effect.unknown, .ambiguous], [EffectObservation.Writers.clear, .isolated])
    func recurringEffectDoubtOutlivesEarlierClearance(_ effect: EffectObservation.Effect,
                                                     _ writers: EffectObservation.Writers) throws {
        for time: Int64 in [103, 104] {
            let file: Fixture
            let first: Attempt
            let next: Attempt
            let held: Records
            do {
                let f = try AdmissionFixture()
                try f.admit()
                try f.submit(f.assignment())
                first = try f.exclude(f.claim())
                next = try f.claim()
                let doubt = try first.proof(effect, writers)
                let absent = try #require(first.observer)
                func record(_ proof: EffectObservation, at time: Int64) throws -> Records {
                    let facts = try f.records
                    let current = try #require(facts.dispatch.attempts.first)
                    let input = facts.dispatch.observation(for: current, proof: proof)
                    return try f.portfolio.observe(current.id, input, request: UUID(), time: time)
                }
                let before = try record(doubt, at: 101)
                let prior = try #require(before.dispatch.attempts.first)
                let delayed = before.dispatch.observation(for: prior, proof: absent)
                #expect(try record(doubt, at: 101) == before)
                #expect(try record(absent, at: 102).allowsHandoff(next, at: 102))
                let renewed = try record(doubt, at: 103)
                try #require(renewed.dispatch.attempts.first == prior && !renewed.allowsHandoff(next, at: 103))
                held = try f.portfolio.observe(first.id, delayed, request: UUID(), time: time)
                #expect(!held.allowsHandoff(next, at: 104))
                #expect(held.dispatch.reservations == before.dispatch.reservations)
                #expect(throws: DuskError.held) {
                    try f.portfolio.initiate(next, request: UUID(), now: { 104 }) {
                        Issue.record("Stale proof reached initiation")
                        throw DuskError.unavailable
                    }
                }
                file = f.fixture
            }
            var f = try AdmissionFixture(file)
            f.time = 105
            #expect(try f.records == held)
            #expect(try !f.records.allowsHandoff(next, at: 105))
            let fresh = try Peer().effects(f).reconcile(first.id)
            #expect(fresh.allowsHandoff(next, at: 106))
            #expect(fresh.dispatch.reservations == held.dispatch.reservations)
        }
    }

    @Test(arguments: [ReceiverReport.Disposition.accepted, .excluded],
          ["open", "ended", "unchangedProof", "readOnly", "eventConflict", "terminalConflict"])
    func delayedStopKeepsTheClosedStream(_ disposition: ReceiverReport.Disposition, _ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let proof = try claim.proof(.unknown, .present)
            let terminal: ReceiverReport.Result? = disposition == .accepted ? .succeeded : nil
            func report(_ stream: ReceiverReport.Stream, events: [MaterialEvent] = [],
                        stopped: Bool = false) -> ReceiverReport {
                ReceiverReport(major: 1, key: proof.key, disposition: disposition, active: false, result: terminal,
                               launchClosed: true, stopped: stopped, highWater: events.isEmpty ? 0 : 15,
                               stream: stream, observationGap: false, events: events)
            }
            let seed = AttemptObservation(report: report(.open), proof: proof, prior: claim)
            let before = try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let events = gappedEvents()
            var prefix = Array(events.prefix(13))
            if sample == "eventConflict" {
                prefix.append(MaterialEvent(id: UUID(), sequence: 15, kind: .progress, reference: "other event"))
            }
            let controlled = report(.ended, events: prefix, stopped: true)
            let recent = try sample == "unchangedProof" ? proof : claim.proof(.ambiguous, .present)
            let control = inspection(f, returning: controlled) { recent }
            let reply: ReceiverReport
            if sample == "terminalConflict" {
                reply = try claim.report(terminal: .failed, closed: true, sequence: 15, events: events)
            } else {
                reply = report(sample == "ended" ? .ended : .open, events: events)
            }
            let request = UUID()
            let earlier = inspection(f, returning: reply, time: 102, request: request) {
                try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
                let during = try control.reconcile(claim.id, controlOnly: true)
                #expect(during.dispatch.latest(claim.operation)?.controlDelivered == true)
                if sample == "readOnly" {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                if sample == "unchangedProof" { return proof }
                return try claim.proof(.absent, .clear)
            }
            let gate = f.portfolio.handoff
            let rejected = sample == "eventConflict" || sample == "terminalConflict"
            if sample == "readOnly" {
                #expect(throws: DatabaseError.self) { try earlier.reconcile(claim.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
                #expect(!gate.available && gate.pendingStops.count == 1)
            } else {
                _ = try earlier.reconcile(claim.id)
            }
            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingStops.isEmpty)
            let last = try #require(saved.dispatch.latest(claim.operation))
            #expect(last.stopObserved && last.controlDelivered && saved.dispatch.stopped.contains(claim.operation))
            #expect(last.launchClosed && last.stream == .ended && last.terminal == terminal)
            #expect(last.acknowledged == 13 && last.highWater == 15 && last.hasGap)
            #expect(last.observer == recent && saved.dispatch.reservations == before.dispatch.reservations)
            try f.portfolio.database.read { db in
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE caller=? AND request=?
                    """, arguments: [OwnerID.dispatcher, request.uuidString]))
                let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                let evidence = try row.body(DispatchEvidence.self)
                #expect(record.time == 102 && record.key == proof.key)
                #expect(evidence.report == reply)
                if sample == "terminalConflict" {
                    // The request already knew a different outcome. Only the
                    // independent proof qualifies as stale.
                    #expect(evidence.retainedLateReply == nil && evidence.proof == nil)
                    let check = try #require(try Row.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                                               arguments: [saved.revision]))
                    let separate = try check.body(DispatchEvidence.self)
                    #expect(separate.report == nil && separate.retainedLateReply == true)
                    #expect(try separate.proof == claim.proof(.absent, .clear))
                } else {
                    #expect(evidence.retainedLateReply == true)
                }
                if rejected {
                    #expect(last.contact == .incompatible && evidence.reportedThrough == nil)
                    let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents ORDER BY sequence")
                    #expect(try rows.map { try $0.body(MaterialEvent.self) } == prefix)
                } else {
                    #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM workerEvents") == 14)
                }
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(arguments: ["accepted", "unknown", "lostInspect", "wrongMajor", "noEvents", "exclude", "lostExclude"])
    func uncertainClaimUsesNegotiatedInspection(_ sample: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let peer = Peer()
        let exclusion = sample == "exclude" || sample == "lostExclude"
        let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                     connect: { order in
            let features: [ReceiverCapabilities.Feature] = exclusion ? [.inspect, .events, .excludeLaunch]
                : sample == "noEvents" ? [.inspect] : [.inspect, .events]
            let caps = ReceiverCapabilities(major: sample == "wrongMajor" ? 2 : 1, host: order.host,
                                            features: features, responsibilities: [])
            return .init(capabilities: caps, initiate: { _ in Issue.record("Unexpected start") }) { bytes in
                let request = try Wire.decode(ReceiverRequest.self, from: bytes)
                try request.validate(caps, order: order)
                peer.requests.withLock { $0.append(request) }
                if sample == "lostInspect" || sample == "lostExclude" { throw DuskError.uncertain }
                if sample == "unknown" { return try Wire.encode(claim.report(.unknown)) }
                if sample == "exclude" { return try Wire.encode(claim.report(.excluded, closed: true)) }
                let event = MaterialEvent(id: UUID(), sequence: 1, kind: .acceptance, reference: "accepted")
                return try Wire.encode(claim.report(terminal: .succeeded, closed: true, sequence: 1, events: [event]))
            }
        }, observe: { _ in throw DuskError.unavailable })
        let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                      now: { 101 }, uuid: UUIDGenerator { UUID() })
        let saved = try effects.reconcile(claim.id)
        let attempt = try #require(saved.dispatch.latest(claim.operation))
        let incompatible = sample == "wrongMajor" || sample == "noEvents"
        let actions: [ReceiverRequest.Action] = incompatible ? [] : [exclusion ? .exclude : .inspect]
        #expect(peer.requests.withLock { $0.map(\.action) } == actions)
        #expect(!attempt.verified && !attempt.provenUnsent && !attempt.cleared)
        #expect(claim.order.writerKeys.allSatisfy { saved.dispatch.reservations[$0] == claim.id })
        if sample == "accepted" {
            #expect(attempt.delivery == .accepted && attempt.acknowledged == 1 && attempt.terminal == .succeeded)
        } else if sample == "exclude" {
            #expect(attempt.delivery == .excluded && attempt.launchClosed)
        } else {
            #expect(attempt.delivery == .uncertain && attempt.acknowledged == 0 && !attempt.launchClosed)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func receiverStopAllowsAnUnrelatedClaimedRetry(_ stop: Bool, _ repeated: Bool) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try f.exclude(f.claim())
        let other = try f.assignAnotherReview(priority: 10)
        let accepted = try f.claim()
        try #require(accepted.operation == other)
        let ambiguous = try AttemptObservation(report: accepted.report(terminal: .succeeded, closed: true),
                                               proof: accepted.proof(.ambiguous, .clear))
        try f.portfolio.observe(accepted.id, ambiguous, request: UUID(), time: 101)
        try f.submit(.authorizeRetry(f.retry(accepted, until: 150)))
        let retry = try f.claim()
        let report = try first.report(.excluded, closed: true, sequence: 15, events: gappedEvents(stop: stop))
        if repeated {
            let input = AttemptObservation(report: report, proof: first.observer, prior: first)
            try f.portfolio.observe(first.id, input, request: UUID(), time: 102)
        }
        let before = try f.records
        try #require(retry.possiblyDuplicated && before.allowsHandoff(retry, at: 103))
        try #require(before.dispatch.retries[accepted.id]?.consumedBy == retry.id)
        let entries = OSAllocatedUnfairLock(initialState: 0)
        let effects = inspection(f, returning: report) {
            // Interrupt the test at the final boundary without sending anything.
            #expect(throws: DuskError.unavailable) {
                try f.portfolio.initiate(retry, request: UUID(), now: { 103 }) {
                    entries.withLock { $0 += 1 }
                    throw DuskError.unavailable
                }
            }
            return try first.proof(.absent, .clear)
        }
        let saved = try effects.reconcile(first.id)
        #expect(entries.withLock { $0 } == 1)
        #expect(saved.dispatch.stopped.contains(first.operation) == stop)
        #expect(saved.dispatch.attempts.first?.acknowledged == 13)
        #expect(saved.allowsHandoff(retry, at: 104) && saved.dispatch.retries == before.dispatch.retries)
        #expect(saved.dispatch.reservations == before.dispatch.reservations)
    }

    @Test func observedStopBlocksOnlyTheAffectedPermission() throws {
        var owner = try AdmissionFixture()
        try owner.admit()
        try owner.submit(.authorizeAssignment(owner.explicitPermission(until: 101)))
        let first = try owner.exclude(owner.claim())
        owner.time = 102
        let f = owner
        let renewal = try f.prepare(f.assignment()).decide()
        try #require(renewal.use?.operation == first.operation)
        let report = try first.report(.excluded, closed: true, sequence: 15, events: gappedEvents())
        let effects = inspection(f, returning: report) {
            #expect(throws: DuskError.storage) { try f.portfolio.commit(renewal, now: { 102 }) }
            #expect(throws: Never.self) { try f.assignAnotherReview() }
            return try first.proof(.absent, .clear)
        }
        let after = try effects.reconcile(first.id)
        #expect(after.intents.count == 2 && after.dispatch.renewals.isEmpty)
        #expect(after.dispatch.stopped == [first.operation])
    }

    @Test @MainActor func discoverySkipsOnlyTheOperationWithAnObservedStop() async throws {
        let (f, first, other, leading, before) = try await blocking {
            var owner = try AdmissionFixture()
            try owner.admit()
            try owner.submit(owner.assignment())
            let first = try owner.exclude(owner.claim())
            owner.time = 101
            let other = try owner.assignAnotherReview()
            return try (owner, first, other, owner.plan(), owner.records)
        }
        try #require(leading.attempt.operation == first.operation)
        let report = try first.report(.excluded, closed: true, sequence: 15, events: gappedEvents())
        let window = ObservationWindow("observed Stop before unrelated claim")
        let initiated = OSAllocatedUnfairLock(initialState: [UUID]())
        let observer = DispatchObserver { point, operation, attempt in
            guard point == .initiated else { return }
            try window.check(operation == other && attempt != nil)
            if let attempt { initiated.withLock { $0.append(attempt) } }
            try window.release()
        }
        var state = Engine.State(committed: before)
        state.observing = [first.id]
        let peer = Peer()
        let store = Store(initialState: state) { Engine() } withDependencies: {
            f.install(in: &$0)
            $0.uuid = UUIDGenerator { UUID() }
            $0.executionClient = peer.client
            $0.dispatchObserver = observer
        }
        let discover: @MainActor @Sendable () async -> Void = { await store.send(.discover).finish() }
        let effects = inspection(f, returning: report, window: window) {
            do {
                _ = try f.portfolio.claim(leading, capacity: 1, supports: { _ in true }, request: UUID(), now: { 101 })
                try window.check(false)
            } catch DuskError.held {}
            try window.enter(discover)
            let committed = try f.records.dispatch.latest(other)
            try window.check(committed?.delivery == .dispatched && initiated.withLock { $0 } == [committed?.id])
            return try first.proof(.absent, .clear)
        }
        let saved = try await window.run { try effects.reconcile(first.id) }
        #expect(initiated.withLock { $0.count } == 1)
        #expect(peer.requests.withLock { $0.map(\.key.operation) } == [other])
        #expect(saved.dispatch.latest(other)?.delivery == .dispatched)
        #expect(saved.dispatch.stopped == [first.operation])
    }

    @Test(arguments: [EffectObservation.Effect.unknown, .ambiguous],
          [EffectObservation.Writers.unknown, .present])
    func freshDoubtBlocksAClaimAfterValidation(_ effect: EffectObservation.Effect,
                                               _ writers: EffectObservation.Writers) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try f.exclude(f.claim())
        try f.exclude(f.claim())
        let plan = try f.plan()
        let peer = Peer()
        let observer = DispatchObserver { boundary, _, _ in
            guard case .validated = boundary else { return }
            let input = try AttemptObservation(proof: first.proof(effect, writers), prior: first)
            let saved = try f.portfolio.observe(first.id, input, request: UUID(), time: f.time)
            #expect(saved.revision == plan.source + 2)
            #expect(plan.attempt.resources.allSatisfy { saved.dispatch.reservations[$0] == plan.attempt.id })
            #expect(!saved.allowsHandoff(plan.attempt, at: f.time))
            #expect(try f.portfolio.observe(first.id, input, request: UUID(), time: f.time) == saved)
        }
        let held = try peer.effects(f, observer: observer).start(plan)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude])
        #expect(!held.dispatch.canStart(first.operation, at: f.time))
    }

    @Test @MainActor func doubtAfterExclusionRestartsInspectionOnReopen() async throws {
        let file: Fixture
        let first: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            first = try f.exclude(claim, stream: .ended)
            let adverse = try first.proof(.unknown, .present)
            let beforeClosure = AttemptObservation(proof: adverse, prior: claim)
            try f.portfolio.observe(first.id, beforeClosure, request: UUID(), time: 101)
            #expect(try f.records.dispatch.provenUnsent(first.operation))
            let input = AttemptObservation(proof: adverse, prior: first)
            let held = try f.portfolio.observe(first.id, input, request: UUID(), time: 102)
            #expect(held.dispatch.eligibleSince[first.operation] == nil)
            let mismatch = try EffectObservation(key: first.order.identity, effect: .unknown, writers: .clear,
                                                 reference: "other target", targetMatches: false)
            try f.portfolio.observe(first.id, AttemptObservation(proof: mismatch, prior: first), request: UUID(), time: 103)
            file = f.fixture
        }
        var f = try AdmissionFixture(file)
        f.time = 104
        let held = try f.records
        #expect(!held.dispatch.provenUnsent(first.operation))
        let peer = Peer()
        let store = Store(initialState: Engine.State(committed: held)) { Engine() } withDependencies: {
            f.install(in: &$0)
            $0.uuid = UUIDGenerator { UUID() }
            $0.executionClient = peer.client
        }
        await store.send(.discover).finish()
        #expect(peer.requests.withLock { $0.map(\.action) } == [.inspect])
        #expect(try f.records.dispatch.canStart(first.operation, at: 104))
        #expect(try f.records.revision == held.revision + 1)
        #expect(try f.records.dispatch.eligibleSince[first.operation] == 104)
    }

    @Test(arguments: ["verified", "missing", "unknown", "writer", "ambiguous"])
    func retryPreflightChecksEveryUnresolvedAcceptance(_ earlier: String) throws {
        let f = try AdmissionFixture()
        let first = try f.ambiguousAttempt()
        try f.submit(.authorizeRetry(f.retry(first, until: 150)))
        let excluded = try f.exclude(f.claim())
        try f.submit(.authorizeRetry(f.retry(excluded, until: 150)))
        let second = try f.claim()
        let completed = try AttemptObservation(report: second.report(terminal: .succeeded, closed: true),
                                               proof: second.proof(.ambiguous, .clear))
        try f.portfolio.observe(second.id, completed, request: UUID(), time: 101)
        try f.submit(.authorizeRetry(f.retry(second, until: 150)))
        let plan = try f.plan()
        let peer = Peer()
        let checked = OSAllocatedUnfairLock(initialState: [WorkOrder]())
        let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                     connect: peer.client.connect) { order in
            checked.withLock { $0.append(order) }
            if order == first.order {
                if earlier == "missing" { throw DuskError.unavailable }
                if earlier == "writer" { return try first.proof(.ambiguous, .present) }
                return try first.proof(#require(EffectObservation.Effect(rawValue: earlier)), .clear)
            }
            if order == second.order { return try second.proof(.ambiguous, .clear) }
            return try peer.client.observe(order)
        }
        let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                      now: { 102 }, uuid: UUIDGenerator { UUID() })
        let saved = try effects.start(plan)
        let orders = checked.withLock { $0 }
        #expect(orders.contains(first.order) && !orders.contains(excluded.order))
        let permitted = earlier == "ambiguous"
        if permitted { #expect(orders.contains(second.order)) }
        #expect(peer.requests.withLock { $0.map(\.action) } == (permitted ? [.start] : [.exclude]))
        #expect(saved.dispatch.success(first.operation) == (earlier == "verified"))
        #expect(saved.dispatch.retries[second.id]?.consumedBy == plan.attempt.id)
        #expect(saved.dispatch.retryPermissions.count == 3 && saved.intents.count == 1)
    }

    @Test(arguments: ["inspect", "noEvents", "lostStop", "stop"])
    func pendingStopStillNegotiatesInspection(_ support: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        try f.submit(.stop(StopOperation(operation: claim.operation)))
        let calls = OSAllocatedUnfairLock(initialState: [ReceiverRequest.Action]())
        let peer = Peer()
        let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                     connect: { order in
            let features: [ReceiverCapabilities.Feature] = switch support {
            case "inspect": [.inspect, .events]
            case "noEvents": [.inspect]
            default: [.inspect, .events, .stop]
            }
            let caps = ReceiverCapabilities(major: 1, host: order.host, features: features, responsibilities: [])
            return .init(capabilities: caps, initiate: { _ in Issue.record("Unexpected initiation") }) { data in
                let request = try Wire.decode(ReceiverRequest.self, from: data)
                try request.validate(caps, order: order)
                calls.withLock { $0.append(request.action) }
                if support == "lostStop" { throw DuskError.uncertain }
                let event = MaterialEvent(id: UUID(), sequence: 1, kind: .acceptance, reference: "accepted")
                return try Wire.encode(claim.report(stopped: request.action == .stop, sequence: 1, events: [event]))
            }
        }, observe: peer.client.observe)
        let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                      now: { 101 }, uuid: UUIDGenerator { UUID() })
        let saved = try effects.reconcile(claim.id, controlOnly: true)
        let expected: [ReceiverRequest.Action] = support == "inspect" ? [.inspect] : support == "noEvents" ? [] : [.stop]
        #expect(calls.withLock { $0 } == expected)
        let attempt = try #require(saved.dispatch.latest(claim.operation))
        #expect(attempt.acknowledged == (support == "inspect" || support == "stop" ? 1 : 0))
        #expect(attempt.controlDelivered == (support == "stop"))
        #expect(saved.requiresControl(attempt) == (support != "stop"))
    }

    @Test(arguments: [EffectObservation.Writers.clear, .present, .unknown])
    @MainActor func automaticRecoveryKeepsNewerEvidenceAndFreesIndependentWork(
        _ writers: EffectObservation.Writers
    ) async throws {
        func recover(_ shared: Bool) async throws -> (Fixture, Records) {
            var setup = try AdmissionFixture()
            try setup.admit()
            try setup.submit(setup.assignment())
            let prior = try setup.exclude(setup.claim())
            let project = try shared ? AdmissionFixture.project : setup.registerOtherCheckout()
            let f = setup
            let other = try f.assignAnotherReview(priority: 10, project: project)
            let claim = try f.claim()
            try #require(claim.operation == other)
            try #require(Set(prior.order.writerKeys).isDisjoint(with: claim.order.writerKeys) == !shared)
            let stop = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "receiver control")
            let report = try prior.report(.excluded, closed: true, sequence: 1, events: [stop])
            let input = AttemptObservation(report: report, proof: prior.observer, prior: prior)
            let request = UUID()
            try await f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) {
                try f.portfolio.observe(prior.id, input, request: request, time: 101)
            }
            try await f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
            #expect(throws: DuskError.held) {
                try f.portfolio.initiate(claim, request: UUID(), now: { 102 }) { throw DuskError.unavailable }
            }
            let effect: EffectObservation.Effect = writers == .unknown ? .unknown : .ambiguous
            let latest = try AttemptObservation(proof: prior.proof(effect, writers), prior: prior)
            let before = try f.portfolio.observe(prior.id, latest, request: UUID(), time: 102)
            if writers != .clear { #expect(before.dispatch.latest(prior.operation) == prior) }
            let store = Store(initialState: Engine.State(committed: before)) { Engine() } withDependencies: {
                f.install(in: &$0)
            }
            await store.send(.discover).finish()
            let saved = try f.records
            #expect(store.committed == saved)
            if writers == .clear { #expect(saved.dispatch.latest(prior.operation)?.observer == latest.proof) }
            #expect(!saved.dispatch.provenUnsent(prior.operation))
            #expect(saved.dispatch.proofHolds == before.dispatch.proofHolds)
            #expect(saved.dispatch.stopped.contains(prior.operation))
            #expect(f.portfolio.handoff.available)
            #expect(saved.allowsHandoff(claim, at: 103) == (!shared || writers == .clear))
            #expect(saved.dispatch.reservations == before.dispatch.reservations)
            #expect(try f.environment.scan() == saved)
            return (f.fixture, saved)
        }
        for shared in [false, true] {
            let (file, saved) = try await recover(shared)
            #expect(try Portfolio(file.reference).load() == saved)
        }
    }

    @Test(arguments: ["present", "unknown", "repeated"])
    func delayedClearanceCannotLiftANewerHold(_ kind: String) throws {
        let writers: EffectObservation.Writers = kind == "unknown" ? .unknown : .present
        let file: Fixture
        let first: Attempt
        let next: Attempt
        let held: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            first = try f.exclude(f.claim())
            next = try f.claim()
            let proof = try first.proof(writers == .present ? .ambiguous : .unknown, writers)
            let input = AttemptObservation(proof: proof, prior: first)
            if kind == "repeated" {
                let original = try f.portfolio.observe(first.id, input, request: UUID(), time: 100)
                let current = original.dispatch.observation(for: first, proof: first.observer)
                let restored = try f.portfolio.observe(first.id, current, request: UUID(), time: 101)
                #expect(restored.allowsHandoff(next, at: 101))
                let renewed = try f.portfolio.observe(first.id, input, request: UUID(), time: 101)
                #expect(renewed.dispatch.proofHolds[first.id]?.revision == restored.revision + 1)
            }
            let peer = Peer()
            let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                         connect: peer.client.connect) { order in
                try #require(order == first.order)
                let sample = try #require(first.observer)
                if kind == "repeated" {
                    let warning = try f.records.dispatch.proofHolds[first.id]
                    let current = try f.records.dispatch.observation(for: first, proof: sample)
                    let contested = try f.portfolio.observe(first.id, current, request: UUID(), time: 101)
                    #expect(!contested.allowsHandoff(next, at: 101))
                    #expect(contested.dispatch.proofHolds[first.id] == warning)
                }
                let newer = try f.portfolio.observe(first.id, input, request: UUID(), time: 101)
                #expect(newer.dispatch.attempts.first == first)
                #expect(!newer.allowsHandoff(next, at: 101))
                return sample
            }
            let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                          now: { 102 }, uuid: UUIDGenerator { UUID() })
            held = try effects.reconcile(first.id)
            #expect(!held.allowsHandoff(next, at: 102))
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        #expect(try f.records == held)
        #expect(try !f.records.allowsHandoff(next, at: 103))
        let restored = try Peer().effects(f).reconcile(first.id)
        #expect(restored.allowsHandoff(next, at: 104))
        #expect(restored.dispatch.reservations == held.dispatch.reservations)
    }

    @Test(arguments: ["event", "failedWrite", "observerUnavailable", "acknowledgment"])
    func receiverStopProtectsTheGapDuringObservationAndRecovery(_ sample: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let prior = try f.exclude(f.claim())
        let next = try f.claim()
        let before = try f.records
        let material = sample != "acknowledgment"
        let stop = MaterialEvent(id: UUID(), sequence: 15, kind: material ? .stop : .progress, reference: "after gap")
        let batch = (1...13).map { MaterialEvent(id: UUID(), sequence: $0, kind: .progress, reference: "work") }
        let report = try prior.report(.excluded, closed: true, stopped: !material, sequence: 15, events: batch + [stop])
        let actions = OSAllocatedUnfairLock(initialState: [ReceiverRequest.Action]())
        let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
        let request = UUID()
        let peer = Peer()
        let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                     connect: { order in
            let channel = try peer.client.connect(order)
            return .init(capabilities: channel.capabilities, initiate: channel.initiate) { data in
                let input = try Wire.decode(ReceiverRequest.self, from: data)
                try input.validate(channel.capabilities, order: order)
                actions.withLock { $0.append(input.action) }
                return try Wire.encode(report)
            }
        }, observe: { order in
            clock.withLock { $0 = 104 }
            let gate = f.portfolio.handoff
            let current = try f.records
            #expect((gate.available && current.allowsHandoff(next, at: 104)) == !material)
            if material {
                #expect(throws: DuskError.held) {
                    try f.portfolio.initiate(next, request: UUID(), now: { 104 }) { throw DuskError.unavailable }
                }
            }
            if sample == "observerUnavailable" { throw DuskError.observation }
            if sample == "failedWrite" {
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
            }
            return try prior.proof(.absent, .clear)
        })
        let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                      now: { clock.withLock { $0 } }, uuid: UUIDGenerator { request })
        if sample == "failedWrite" {
            #expect(throws: DatabaseError.self) { try effects.reconcile(prior.id) }
            try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
            #expect(try f.records == before)
            #expect(!f.portfolio.handoff.available)
        } else {
            _ = try effects.reconcile(prior.id)
        }
        let saved = try f.environment.scan()
        #expect(try f.environment.scan() == saved)
        #expect(f.portfolio.handoff.available)
        #expect(saved.revision == before.revision + 1)
        #expect(saved.dispatch.stopped.contains(prior.operation) == material)
        #expect(saved.allowsHandoff(next, at: 105) == !material)
        #expect(saved.dispatch.reservations == before.dispatch.reservations)
        #expect(actions.withLock { $0 } == [.inspect] && peer.requests.withLock { $0.isEmpty })
        let first = try #require(saved.dispatch.attempts.first)
        #expect(first.acknowledged == 13 && first.highWater == 15 && first.hasGap)
        try f.portfolio.database.read { db in
            let row = try #require(try Row.fetchOne(db, sql: """
                SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE caller=? AND request=?
                """, arguments: [OwnerID.dispatcher, request.uuidString]))
            let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
            let evidence = try row.body(DispatchEvidence.self)
            #expect(record.key == report.key && evidence.report == report)
            #expect(record.time == 103 && evidence.proof == nil && evidence.proofAfterClosure == nil)
            #expect(first.observer == prior.observer && first.cleared)
            let original = try #require(try Row.fetchOne(db, sql: """
                SELECT body FROM receipts JOIN evidence USING(revision)
                WHERE caller=? AND revision=?
                """, arguments: [OwnerID.dispatcher, before.revision - 1]))
            #expect(try original.body(DispatchEvidence.self).proof == prior.observer)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM workerEvents") == 14)
        }
    }

    @Test(arguments: [EffectObservation.Writers.clear, .isolated])
    func onlyMatchingObservationsReleaseWriters(_ writers: EffectObservation.Writers) throws {
        let file: Fixture
        let first: Attempt
        let mismatch: EffectObservation
        let other: UUID
        do {
            let f = try AdmissionFixture()
            try f.admit()
            let scratch = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 128)
            let change = try Change.authorizeAssignment(f.explicitPermission(until: 500, scratch: scratch))
            try #require(f.controlled(change, scope: scratch).kind == .committed)
            first = try f.claim()
            other = try f.assignAnotherReview()
            mismatch = try EffectObservation(key: first.order.identity, effect: .unknown, writers: writers,
                                             reference: "different target", targetMatches: false)
            let sample = try AttemptObservation(report: first.report(terminal: .succeeded, closed: true), proof: mismatch)
            let saved = try f.portfolio.observe(first.id, sample, request: UUID(), time: 101)
            #expect(saved.dispatch.freeSlot(capacity: 1) == 0)
            #expect(saved.dispatch.reservations.count == 2)
            #expect(first.order.writerKeys.allSatisfy { saved.dispatch.reservations[$0] == first.id })
            file = f.fixture
        }
        do {
            let f = try AdmissionFixture(file)
            let prior = try #require(f.records.dispatch.latest(first.operation))
            #expect(prior.releasedSlot && !prior.cleared)
            #expect(try f.records.nextClaim(at: 102, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
            let matching = try AttemptObservation(proof: first.proof(.verified, writers), prior: prior)
            let released = try f.portfolio.observe(first.id, matching, request: UUID(), time: 103)
            #expect(released.dispatch.reservations.isEmpty)
            let next = try f.claim()
            #expect(next.operation == other)
            let late = AttemptObservation(proof: mismatch, prior: prior)
            let facts = try f.portfolio.observe(first.id, late, request: UUID(), time: 104)
            #expect(facts.dispatch.latest(first.operation)?.observer == matching.proof)
            #expect(next.resources.allSatisfy { facts.dispatch.reservations[$0] == next.id })
        }
        let final = try Portfolio(file.reference).load()
        #expect(final.dispatch.latest(first.operation)?.cleared == true)
        #expect(final.dispatch.reservations.count == 2)
    }

    @Test(arguments: [EffectObservation.Effect.absent, .unknown, .ambiguous, .partial, .verified, .duplicate])
    func finalSendRechecksEveryOrdinaryPredecessor(_ effect: EffectObservation.Effect) throws {
        let file: Fixture
        let prior: Attempt
        let final: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            prior = try f.exclude(f.claim(), stream: effect == .unknown ? .ended : .open)
            let middle = try f.exclude(f.claim())
            let next = try f.plan()
            #expect(next.attempt.order.predecessor == middle.id && next.attempt.order.retryRevision == nil)
            let peer = Peer()
            let observer = DispatchObserver { boundary, _, _ in
                guard case .validated = boundary else { return }
                let sample = try AttemptObservation(proof: prior.proof(effect, .clear), prior: prior)
                try f.portfolio.observe(prior.id, sample, request: UUID(), time: f.time)
            }
            final = try peer.effects(f, observer: observer).start(next)
            let actions = peer.requests.withLock { $0.map(\.action) }
            if effect == .absent {
                #expect(actions == [.start])
            } else {
                #expect(actions == [.exclude])
                #expect(final.dispatch.latest(prior.operation)?.provenUnsent == true)
                #expect(try final.nextClaim(at: 102, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
            }
            #expect(final.dispatch.attempts.first?.observer?.effect == effect)
            file = f.fixture
        }
        let saved = try Portfolio(file.reference).load()
        #expect(saved == final)
    }

    @Test func recoveryRequiresACommittedWriteEvenAfterStop() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let independent = try f.assignAnotherReview()
        let gate = f.portfolio.handoff
        let stop = try f.prepare(.stop(StopOperation(operation: independent))).instruction
        gate.failed(stop)
        #expect(throws: DuskError.held) {
            try f.portfolio.initiate(claim, request: UUID(), now: { 100 }) { Issue.record("Pending Stop") }
        }
        let receipt = try f.submit(stop.change, id: stop.request)
        try #require(receipt.kind == .committed && gate.pending.isEmpty && !gate.available)
        let before = try f.records
        let check = try DatabaseQueue(path: f.fixture.file.path)
        func version() throws -> Int {
            try check.read { db in try #require(try Int.fetchOne(db, sql: "PRAGMA data_version")) }
        }
        let versionBefore = try version()
        try f.portfolio.database.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA query_only=ON")
            try #require(try Int.fetchOne(db, sql: "SELECT revision FROM portfolio") == before.revision)
        }
        #expect(throws: DatabaseError.self) { try f.environment.scan() }
        #expect(!gate.available)
        try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
        #expect(try version() == versionBefore)
        #expect(throws: DuskError.held) {
            try f.portfolio.initiate(claim, request: UUID(), now: { 101 }) { throw DuskError.unavailable }
        }
        let recovered = try f.environment.scan()
        #expect(gate.available && recovered == before)
        #expect(try f.portfolio.receipt(stop.request) == receipt)
        let committed = try version()
        #expect(committed != versionBefore)
        #expect(try f.environment.scan() == before)
        #expect(try version() == committed)
        var sent = 0
        _ = try f.portfolio.initiate(claim, request: UUID(), now: { 102 }) { sent += 1 }
        #expect(sent == 1)
    }

    @Test func newFailureDuringProbeKeepsTheGateClosed() throws {
        let f = try AdmissionFixture()
        try f.admit()
        let gate = f.portfolio.handoff
        let pending = try f.prepare(.pause).instruction
        let original = try f.records
        gate.failed()
        let other = try Fixture().create()
        #expect(throws: DuskError.wrongHistory) { try gate.reconciled(through: gate.generation, in: other) }
        f.portfolio.database.writeWithoutTransaction { db in
            db.afterNextTransaction { _ in gate.failed(pending) }
        }
        #expect(throws: DuskError.storage) { try f.environment.scan() }
        #expect(!gate.available && gate.pending.map(\.request) == [pending.request])
        #expect(try f.records == original)
        let permit = try f.prepare(f.assignment()).decide()
        #expect(throws: DuskError.storage) { try f.portfolio.commit(permit, now: { 100 }) }
        let recovered = try f.environment.scan()
        #expect(recovered.paused && recovered.revision == original.revision + 1 && gate.available)
        #expect(try f.portfolio.lookup(pending)?.revision == recovered.revision)
        #expect(try f.environment.scan() == recovered)
    }

    @Test func committedRestrictionsSurviveReopeningAndReplay() throws {
        let file: Fixture
        let instructions: [Instruction]
        let saved: Records
        let other: UUID
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let original = try #require(f.records.intents.first)
            other = try f.assignAnotherReview()
            instructions = try [Change.pause, .stop(StopOperation(operation: original.operation)),
                                .revoke(Revocation(grant: original.permission))].map { try f.prepare($0).instruction }
            for item in instructions { f.portfolio.handoff.failed(item) }
            #expect(throws: DuskError.held) { try f.claim() }
            saved = try f.environment.scan()
            #expect(saved.paused && saved.dispatch.stopped.contains(original.operation))
            #expect(saved.binding(original)?.revokedAt == 100)
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        #expect(try f.records == saved)
        for item in instructions {
            let original = try #require(try f.portfolio.lookup(item))
            #expect(try f.submit(item.change, id: item.request) == original)
        }
        #expect(try f.records == saved)
        try f.submit(.resume(f.expected))
        #expect(try f.plan().attempt.operation == other)
    }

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
        let failed = OSAllocatedUnfairLock(initialState: false)
        let observer = DispatchObserver { point, target, attempt in
            guard case .preparedClaim(let trigger, let revision) = point else { return }
            guard let attempt, target == operation, revision == before.revision + 1,
                  proposals.withLock({ seen in
                      guard seen.count < 2, seen[attempt] == nil else { return false }
                      seen[attempt] = trigger
                      return true
                  }) else {
                failed.withLock { $0 = true }
                throw DuskError.stale
            }
            contenders.leave()
            guard contenders.wait(timeout: .now() + 5) == .success else {
                failed.withLock { $0 = true }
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
        let replies = OSAllocatedUnfairLock(initialState: [Reply]())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { reply in
            replies.withLock { $0.append(reply) }
        }
        await store.send(.submitted(job, retries: 2)).finish()
        await store.send(.discover).finish()
        let reply = try #require(replies.withLock { $0.first })
        #expect(replies.withLock { $0.count } == 1)
        #expect(reply.kind == .committed && reply.requestID == id && reply.revision == before.revision + 1)
        try #require(store.pendingNotification == notification)
        let snapshot = try f.records
        await store.send(.scanned(snapshot, .monitor)).finish()
        let seen = proposals.withLock { $0 }
        #expect(!failed.withLock { $0 })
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
        let store = TestStore(initialState: Engine.State(committed: before), useMainSerialExecutor: false) { Engine() } withDependencies: {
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
        let current = try reopened.load()
        let closed = try #require(current.dispatch.latest(claim.operation))
        var clearance = try current.dispatch.observation(for: closed, proof: claim.proof(.absent, .clear))
        clearance.controlPending = current.requiresControl(closed)
        clearance.report = try claim.report(terminal: .interrupted, closed: true, stopped: true)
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
        let store = TestStore(initialState: Engine.State(committed: before), useMainSerialExecutor: false) {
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
        let store = TestStore(initialState: state, useMainSerialExecutor: false) { Engine() } withDependencies: {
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
        #expect(try gate.reconciled(through: before, in: f.portfolio) == nil)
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

extension DispatchJourney {
    @Test(.serialized, arguments: [EffectObservation.Writers.clear, .isolated], [false, true])
    func firstClosureKeepsTheNewerWriterObservation(
        _ clearance: EffectObservation.Writers, _ closesFirst: Bool
    ) async throws {
        for writers in [EffectObservation.Writers.unknown, .present] {
            for supportsStop in [false, true] {
                for changed in [false, true] {
                    for time: Int64 in [103, 104] {
                        try await overlapFirstClosure(clearance, closesFirst, writers, supportsStop, changed, time)
                    }
                }
            }
        }
    }

    private func overlapFirstClosure(
        _ clearance: EffectObservation.Writers, _ closesFirst: Bool, _ writers: EffectObservation.Writers,
        _ supportsStop: Bool, _ changed: Bool, _ time: Int64
    ) async throws {
        let file: Fixture
        let saved: Records
        let claim: Attempt
        do {
            var f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            claim = try f.claim()
            let seed = try claim.proof(.unknown, writers)
            let active = try AttemptObservation(report: claim.report(active: true), proof: seed, prior: claim)
            let before = try f.portfolio.observe(claim.id, active, request: UUID(), time: 101)
            let prior = try #require(before.dispatch.latest(claim.operation))
            try #require(before.dispatch.reservations.count == 2 && prior.active)
            let effect: EffectObservation.Effect = switch (supportsStop, changed) {
            case (false, false): .absent
            case (false, true): .partial
            case (true, false): .verified
            case (true, true): .duplicate
            }
            var earlier = try before.dispatch.observation(for: prior, proof: claim.proof(effect, clearance))
            earlier.report = try claim.report(terminal: .succeeded, closed: true)

            f.time = 103
            try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
            let stopped = try f.records
            let recent = changed ? EffectObservation(key: seed.key, effect: .unknown, writers: writers,
                                                     reference: "control", targetMatches: true) : seed
            let reply = try claim.report(active: !closesFirst, terminal: closesFirst ? .succeeded : nil,
                                         closed: closesFirst, stopped: supportsStop)
            let control = inspection(f, returning: reply, supportsStop: supportsStop) { recent }
            let owner = f
            await Task { @MainActor in
                var state = Engine.State(committed: stopped)
                state.observing = [claim.id]
                let store = Store(initialState: state) { Engine() } withDependencies: {
                    owner.install(in: &$0)
                    $0.uuid = UUIDGenerator { UUID() }
                    $0.executionClient = control.client
                }
                await store.send(.discover).finish()
            }.value
            let during = try f.records
            try #require(during.dispatch.reservations.count == (closesFirst ? 1 : 2))
            try #require(during.dispatch.latest(claim.operation)?.observer == recent)
            saved = try f.portfolio.observe(claim.id, earlier, request: UUID(), time: time)
            let last = try #require(saved.dispatch.latest(claim.operation))
            #expect(last.controlDelivered == supportsStop && saved.dispatch.stopped.contains(claim.operation))
            #expect(last.terminal == .succeeded && last.releasedSlot && last.activityAt == 101)
            #expect(last.observer == recent && !last.cleared && saved.dispatch.needsInspection(last))
            #expect(saved.dispatch.reservations.count == 1 && saved.dispatch.reservations.values.first == claim.id)
            if effect == .partial { #expect(last.partialEffect == earlier.proof) }
            if effect == .verified || effect == .duplicate { #expect(last.independentEffect == earlier.proof) }
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        let loaded = try f.records
        #expect(loaded == saved)
        let last = try #require(loaded.dispatch.latest(claim.operation))
        let report = try claim.report(terminal: .succeeded, closed: true, stopped: loaded.requiresControl(last))
        let fresh = try inspection(f, returning: report, time: 105) { try claim.proof(.absent, clearance) }
            .reconcile(claim.id)
        #expect(fresh.dispatch.reservations.isEmpty && fresh.dispatch.proofHolds.isEmpty)
        let poll = try inspection(f, returning: claim.report(terminal: .succeeded, closed: true), time: 106) {
            try claim.proof(.absent, clearance)
        }
        #expect(try poll.reconcile(claim.id) == fresh)
    }

    @Test func firstWriterHoldCanLeaveTheAttemptUnchanged() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let verified = try claim.proof(.verified, .present)
        let active = try AttemptObservation(report: claim.report(active: true), proof: verified, prior: claim)
        let running = try f.portfolio.observe(claim.id, active, request: UUID(), time: 101)
        var report = try claim.report(terminal: .interrupted, closed: true)
        report.interruption = .worker
        let closing = AttemptObservation(report: report, prior: running.dispatch.latest(claim.operation))
        let before = try f.portfolio.observe(claim.id, closing, request: UUID(), time: 102)
        let closed = try #require(before.dispatch.latest(claim.operation))
        try #require(closed.releasedSlot && !closed.cleared && before.dispatch.proofHolds.isEmpty)
        let clear = try claim.proof(.absent, .clear)
        let earlier = before.dispatch.observation(for: closed, proof: clear)
        let newer = try before.dispatch.observation(for: closed, proof: claim.proof(.unknown, .unknown))
        let held = try f.portfolio.observe(claim.id, newer, request: UUID(), time: 103)
        try #require(held.dispatch.latest(claim.operation) == closed && held.dispatch.proofHolds[claim.id] != nil)
        let after = try f.portfolio.observe(claim.id, earlier, request: UUID(), time: 103)
        #expect(after.dispatch.proofHolds == held.dispatch.proofHolds && after.dispatch.reservations.count == 1)
        let fresh = try inspection(f, returning: report, time: 104) { clear }.reconcile(claim.id)
        let last = try #require(fresh.dispatch.latest(claim.operation))
        #expect(last.interruption == .worker && last.independentEffect == verified)
        #expect(last.cleared && fresh.dispatch.reservations.isEmpty)
    }

    @Test(arguments: [false, true])
    func uncontestedClosureCanReleaseAfterIndependentChanges(_ proofAvailable: Bool) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        var input = try f.records.dispatch.observation(for: claim)
        input.report = try claim.report(terminal: .succeeded, closed: true)
        if proofAvailable { input.proof = try claim.proof(.absent, .clear) }
        _ = try f.assignAnotherReview()
        let after = try f.portfolio.observe(claim.id, input, request: UUID(), time: 102)
        #expect(after.dispatch.reservations.count == (proofAvailable ? 0 : 1))
        let last = try #require(after.dispatch.latest(claim.operation))
        #expect(last.cleared == proofAvailable && last.releasedSlot)
        let again = try inspection(f, returning: claim.report(terminal: .succeeded, closed: true)) {
            if !proofAvailable { throw DuskError.unavailable }
            return try claim.proof(.absent, .clear)
        }
        #expect(try again.reconcile(claim.id) == after)
    }

    @Test(arguments: [ReceiverReport.Disposition.accepted, .excluded], ["open", "ended", "recovery", "conflict"])
    func stopSurvivesAnOvertakingWatermark(_ disposition: ReceiverReport.Disposition, _ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let seed = try claim.proof(.unknown, .present)
            let result: ReceiverReport.Result? = disposition == .accepted ? .succeeded : nil
            func report(_ events: [MaterialEvent], control: Bool = false) -> ReceiverReport {
                ReceiverReport(major: 1, key: seed.key, disposition: disposition, active: false, result: result,
                               launchClosed: true, stopped: control, highWater: events.last?.sequence ?? 0,
                               stream: control && sample == "ended" ? .ended : .open, observationGap: false, events: events)
            }
            let initial = AttemptObservation(report: report([]), proof: seed, prior: claim)
            let before = try f.portfolio.observe(claim.id, initial, request: UUID(), time: 101)
            let events = gappedEvents()
            var overtaking = Array(events.prefix(13))
            if sample == "conflict" {
                overtaking.append(MaterialEvent(id: UUID(), sequence: 15, kind: .progress, reference: "different"))
            }
            overtaking.append(MaterialEvent(id: UUID(), sequence: 16, kind: .progress, reference: "later"))
            let recent = try claim.proof(.ambiguous, .present)
            let controls = OSAllocatedUnfairLock(initialState: 0)
            let control = inspection(f, returning: report(overtaking, control: true)) {
                controls.withLock { $0 += 1 }
                return recent
            }
            let request = UUID()
            let older = inspection(f, returning: report(events), time: 102, request: request) {
                try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
                let during = try control.reconcile(claim.id, controlOnly: true)
                #expect(during.dispatch.latest(claim.operation)?.highWater == 16)
                if sample == "recovery" {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                if sample == "ended" { return seed }
                throw DuskError.unavailable
            }
            let gate = f.portfolio.handoff
            if sample == "recovery" {
                #expect(throws: DatabaseError.self) { try older.reconcile(claim.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
                #expect(gate.pendingStops.first?.time == 102 && !gate.available)
            } else {
                _ = try older.reconcile(claim.id)
            }
            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingStops.isEmpty && controls.withLock { $0 } == 1)
            let final = try #require(saved.dispatch.latest(claim.operation))
            #expect(final.controlDelivered && final.stopObserved && final.terminal == result)
            #expect(final.highWater == 16 && final.acknowledged == 13 && final.hasGap)
            #expect(final.stream == (sample == "ended" ? .ended : .open))
            #expect(final.observer == recent && saved.dispatch.reservations == before.dispatch.reservations)
            try f.portfolio.database.read { db in
                let stored = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents ORDER BY sequence")
                let expected = sample == "conflict" ? overtaking : events + overtaking.suffix(1)
                #expect(try stored.map { try $0.body(MaterialEvent.self) } == expected)
                if sample == "conflict" { #expect(final.contact == .incompatible && final.reportedThrough == 0) }
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE caller=? AND request=?
                    """, arguments: [OwnerID.dispatcher, request.uuidString]))
                let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                let evidence = try row.body(DispatchEvidence.self)
                #expect(record.time == 102 && record.key == seed.key)
                #expect(evidence.retainedLateReply == true && evidence.report == report(events))
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(arguments: [EffectObservation.Effect.verified, .duplicate, .partial], [EffectObservation.Writers.unknown, .present])
    func effectProofCannotClearAnUnresolvedWriter(_ effect: EffectObservation.Effect,
                                                  _ writers: EffectObservation.Writers) throws {
        let file: Fixture
        let saved: Records
        let first: Attempt
        let next: Attempt
        let proof: EffectObservation
        do {
            let f = try AdmissionFixture()
            first = try f.ambiguousAttempt()
            let other = try f.assignAnotherReview()
            next = try f.claim()
            let before = try f.records
            try #require(next.operation == other && before.allowsHandoff(next, at: 101))
            try #require(first.order.writerKeys == next.order.writerKeys)
            proof = try first.proof(effect, writers)
            let closed = try first.report(terminal: .succeeded, closed: true)
            let poll = inspection(f, returning: closed) { proof }
            let held = try poll.reconcile(first.id)
            let original = try #require(held.dispatch.latest(first.operation))
            #expect(original.cleared && held.dispatch.reservations == before.dispatch.reservations)
            #expect(held.dispatch.needsInspection(original) && held.dispatch.proofHolds[first.id]?.proof == proof)
            if effect == .partial {
                #expect(original.partialEffect == proof && !original.verified)
            } else {
                #expect(original.independentEffect == proof && original.verified)
            }
            #expect(try poll.reconcile(first.id) == held)
            #expect(!held.allowsHandoff(next, at: 103))
            #expect(throws: DuskError.held) {
                try f.portfolio.initiate(next, request: UUID(), now: { 103 }) { throw DuskError.unavailable }
            }
            try f.submit(.stop(StopOperation(operation: first.operation, attempt: first.id)))
            saved = try f.records
            #expect(saved.requiresControl(original) == (writers == .present))
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        let before = try f.records
        #expect(before == saved && !before.allowsHandoff(next, at: 104))
        let prior = try #require(before.dispatch.latest(first.operation))
        let stale = before.dispatch.observation(for: prior, proof: proof)
        let report = try first.report(terminal: .succeeded, closed: true, stopped: writers == .present)
        let fresh = try inspection(f, returning: report, time: 105) { try first.proof(.absent, .isolated) }
            .reconcile(first.id)
        let last = try #require(fresh.dispatch.latest(first.operation))
        #expect(last.controlDelivered == (writers == .present) && !fresh.dispatch.needsInspection(last))
        #expect(last.independentEffect == prior.independentEffect && last.partialEffect == prior.partialEffect)
        #expect(fresh.dispatch.reservations == saved.dispatch.reservations && fresh.allowsHandoff(next, at: 105))
        let after = try f.portfolio.observe(first.id, stale, request: UUID(), time: 106)
        #expect(after.dispatch.proofHolds.isEmpty && after.allowsHandoff(next, at: 106))
    }

    @Test(arguments: [EffectObservation.Writers.unknown, .present, .clear, .isolated])
    func unresolvedWritersBlockOnlyOverlappingClaims(_ writers: EffectObservation.Writers) throws {
        var f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let prior = try f.exclude(f.claim(), stream: .ended)
        let project = try f.registerOtherCheckout()
        let shared = try f.assignAnotherReview(priority: 1)
        let disjoint = try f.assignAnotherReview(project: project)
        try #require(f.plan().attempt.operation == shared)
        let proof = try prior.proof(.ambiguous, writers)
        let mismatch = EffectObservation(key: proof.key, effect: .unknown, writers: .present,
                                         reference: "other target", targetMatches: false)
        let other = AttemptObservation(proof: mismatch, prior: prior)
        let initial = try f.portfolio.observe(prior.id, other, request: UUID(), time: 101)
        #expect(initial.dispatch.proofHolds.isEmpty)
        let input = initial.dispatch.observation(for: prior, proof: proof)
        let after = try f.portfolio.observe(prior.id, input, request: UUID(), time: 102)
        #expect(!after.dispatch.provenUnsent(prior.operation))
        f.time = 103
        let next = try f.claim()
        #expect(next.operation == (proof.clearsWriters ? shared : disjoint))
        #expect(try f.records.allowsHandoff(next, at: 103))
        if !proof.clearsWriters {
            #expect(try f.records.nextClaim(at: 103, id: UUID(), capacity: 2, supports: { _ in true }) == nil)
            let current = try f.records.dispatch.observation(for: prior, proof: prior.observer)
            let clear = try f.portfolio.observe(prior.id, current, request: UUID(), time: 104)
            #expect(clear.allowsHandoff(next, at: 104))
            #expect(try f.plan(capacity: 2).attempt.operation == shared)
        }
    }

    /// The observer can yield after reading Stop. Recovery must retain that
    /// timestamp while checking the queue at the time of the write.
    private func delayedStop(_ f: AdmissionFixture, claim: Attempt, recover: Bool,
                             writeAt: Int64 = 104, during: @escaping @Sendable () throws -> Void) throws -> Records {
        let active = try AttemptObservation(report: claim.report(active: true), prior: claim)
        try f.portfolio.observe(claim.id, active, request: UUID(), time: 101)
        let stop = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "receiver")
        let report = try claim.report(terminal: .succeeded, closed: true, sequence: 1, events: [stop])
        let clock = OSAllocatedUnfairLock(initialState: Int64(103))
        let request = UUID()
        let peer = inspection(f, returning: report, request: request) {
            clock.withLock { $0 = writeAt }
            try during()
            if recover {
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
            }
            return try claim.proof(.absent, .clear)
        }
        let effects = DispatchEffects(portfolio: f.portfolio, client: peer.client, observer: peer.observer,
                                      now: { clock.withLock { $0 } }, uuid: peer.uuid)
        if recover {
            #expect(throws: DatabaseError.self) { try effects.reconcile(claim.id) }
            try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
            let pending = try #require(f.portfolio.handoff.pendingStops.first)
            #expect(pending.request == request && pending.key == report.key && pending.time == 103)
            #expect(f.portfolio.handoff.blockedStarts == nil)
        } else {
            _ = try effects.reconcile(claim.id)
        }
        var owner = f
        owner.time = 105
        let saved = try owner.environment.scan()
        #expect(try owner.environment.scan() == saved)
        #expect(saved.dispatch.stopped.contains(claim.operation) && saved.dispatch.reservations.isEmpty)
        #expect(f.portfolio.handoff.available)
        try f.portfolio.database.read { db in
            let bytes = try #require(try Data.fetchOne(db, sql: """
                SELECT normalized FROM receipts WHERE caller=? AND request=?
                """, arguments: [OwnerID.dispatcher, request.uuidString]))
            let record = try Wire.decode(DispatchRecord.self, from: bytes)
            #expect(record.time == 103 && record.key == report.key)
        }
        return saved
    }

    @Test(arguments: [false, true])
    func delayedStopPreservesQueueSeniority(_ recover: Bool) throws {
        let first = try #require(UUID(uuidString: "FAAAAAAA-0000-0000-0000-000000000001"))
        let second = try #require(UUID(uuidString: "0BBBBBBB-0000-0000-0000-000000000002"))
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let after = try delayedStop(f, claim: f.claim(), recover: recover) {
                var owner = f
                owner.time = 104
                let waiting = try owner.assignAnotherReview(operation: first)
                #expect(waiting == first)
                let during = try owner.records
                #expect(during.dispatch.eligibleSince[first] == 104 && during.dispatch.freeSlot(capacity: 1) == nil)
            }
            #expect(after.dispatch.eligibleSince[first] == 104)
            var owner = f
            owner.time = 105
            _ = try owner.assignAnotherReview(number: 9, operation: second)
            saved = try owner.records
            #expect(saved.dispatch.eligibleSince[first] == 104 && saved.dispatch.eligibleSince[second] == 105)
            #expect(try owner.plan().attempt.operation == first)
            file = f.fixture
        }
        var f = try AdmissionFixture(file)
        f.time = 105
        #expect(try f.records == saved)
        #expect(try f.plan().attempt.operation == first)
    }

    @Test(arguments: [false, true], [false, true])
    func delayedStopRechecksExpiringPermissions(_ retry: Bool, _ recover: Bool) throws {
        let file: Fixture
        let saved: Records
        let waiting: UUID
        let earlier: Attempt?
        do {
            let f = try AdmissionFixture()
            if retry {
                let first = try f.ambiguousAttempt()
                earlier = first
                waiting = first.operation
                try #require(f.submit(.authorizeRetry(f.retry(first, until: 105))).kind == .committed)
            } else {
                earlier = nil
                try f.admit()
                try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 105))).kind == .committed)
                waiting = try #require(f.records.intents.first?.operation)
            }
            let other = try f.assignAnotherReview(priority: 10)
            let claim = try f.claim()
            try #require(claim.operation == other)
            saved = try delayedStop(f, claim: claim, recover: recover, writeAt: 105) {
                let since = try f.records.dispatch.eligibleSince[waiting]
                #expect(since == 100)
            }
            #expect(saved.dispatch.eligibleSince[waiting] == nil)
            #expect(try saved.nextClaim(at: 105, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
            file = f.fixture
        }
        var f = try AdmissionFixture(file)
        #expect(try f.records == saved)
        f.time = 106
        let renewal: Change
        if let earlier {
            renewal = try .authorizeRetry(f.retry(earlier, until: 150))
        } else {
            renewal = try .authorizeAssignment(f.explicitPermission(until: 150))
        }
        try #require(f.submit(renewal).kind == .committed)
        #expect(try f.records.dispatch.eligibleSince[waiting] == 106)
        #expect(try f.plan().attempt.operation == waiting)
    }
}

extension DispatchJourney {
    @Test(arguments: ["verified", "duplicate", "partial", "none", "same", "different"],
          ["older", "equal", "olderControl", "equalControl"])
    func inspectionRetainsAnOvertakenPage(_ sample: String, _ ordering: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let initial = try claim.proof(.unknown, .present)
            let seed = try AttemptObservation(report: claim.report(active: true), proof: initial, prior: claim)
            try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let events = gappedEvents(stop: false)
            let tail = MaterialEvent(id: UUID(), sequence: 16, kind: .progress, reference: "next page")
            let effect = EffectObservation.Effect(rawValue: sample)
            let ended = effect == nil
            let stopped = ordering.hasSuffix("Control")
            let water = ordering.hasPrefix("older") ? 15 : 16
            let page = try claim.report(active: true, sequence: water, gap: true, events: events)
            let latest = try claim.report(active: !ended, terminal: ended ? .succeeded : nil, closed: ended,
                                          stopped: stopped, sequence: 16, events: Array(events.prefix(13)) + [tail])
            let control = inspection(f, returning: latest, supportsStop: stopped) { initial }
            let proof = EffectObservation(key: initial.key, effect: effect ?? .unknown, writers: .present,
                                          reference: "other sample", targetMatches: true)
            let request = UUID()
            let ordinary = inspection(f, returning: page, time: 102, request: request) {
                try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
                let newer = try control.reconcile(claim.id, controlOnly: true)
                try #require(newer.dispatch.latest(claim.operation)?.highWater == 16)
                if sample == "none" { throw DuskError.unavailable }
                return sample == "same" ? initial : proof
            }
            let received = try ordinary.reconcile(claim.id)
            let last = try #require(received.dispatch.latest(claim.operation))
            #expect(last.highWater == 16 && last.acknowledged == 13 && last.hasGap && last.observationGap)
            #expect(last.terminal == latest.result && last.stream == latest.stream && last.active == latest.active)
            #expect(last.controlDelivered == stopped && !last.stopObserved && received.dispatch.stopped.contains(claim.operation))
            #expect(!last.cleared && claim.order.writerKeys.allSatisfy { received.dispatch.reservations[$0] == claim.id })
            if ended {
                #expect(received.dispatch.proofHolds[claim.id]?.proof == initial)
            } else if effect == .partial {
                #expect(last.partialEffect == proof)
            } else {
                #expect(last.independentEffect == proof && last.verifiedAt == 102)
            }
            let hole = MaterialEvent(id: UUID(), sequence: 14, kind: .progress, reference: "missing")
            let batch = try claim.report(active: !ended, terminal: latest.result, closed: ended, stopped: stopped,
                                         sequence: 16, events: [hole, try #require(events.last), tail])
            let input = AttemptObservation(report: batch, prior: last)
            saved = try f.portfolio.observe(claim.id, input, request: UUID(), time: 104)
            #expect(saved.dispatch.latest(claim.operation)?.acknowledged == 16)
            #expect(try f.portfolio.observe(claim.id, input, request: UUID(), time: 105) == saved)
            try f.portfolio.database.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents ORDER BY sequence")
                let expected = Array(events.prefix(13)) + [hole, try #require(events.last), tail]
                #expect(try rows.map { try $0.body(MaterialEvent.self) } == expected)
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE caller=? AND request=?
                    """, arguments: [OwnerID.dispatcher, request.uuidString]))
                let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                #expect(record.time == 102 && record.key == page.key)
                #expect(try row.body(DispatchEvidence.self).report == page)
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(arguments: [EffectObservation.Writers.clear, .isolated])
    func firstHoldRequiresSampledClearance(_ writers: EffectObservation.Writers) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let report = try claim.report(terminal: .succeeded, closed: true)
        let held = try f.portfolio.observe(claim.id, AttemptObservation(report: report, proof: claim.proof(.unknown, .present)),
                                           request: UUID(), time: 101)
        let closed = try #require(held.dispatch.latest(claim.operation))
        try #require(!closed.cleared && held.dispatch.proofHolds[claim.id] != nil)
        let proof = try claim.proof(.verified, writers)
        let bare = AttemptObservation(report: report, proof: proof)
        let after = try f.portfolio.observe(claim.id, bare, request: UUID(), time: 102)
        #expect(after.dispatch.proofHolds == held.dispatch.proofHolds)
        #expect(after.dispatch.reservations == held.dispatch.reservations)
        let prior = try #require(after.dispatch.latest(claim.operation))
        #expect(prior.verified && !prior.cleared)
        let fresh = after.dispatch.observation(for: prior, proof: proof)
        let saved = try f.portfolio.observe(claim.id, fresh, request: UUID(), time: 103)
        #expect(saved.dispatch.reservations.isEmpty && saved.dispatch.proofHolds.isEmpty)
    }

    @Test(arguments: [EffectObservation.Effect.verified, .duplicate, .partial],
          ["present", "unknown", "presentBefore", "unknownBefore", "presentScan", "unknownScan", "clear"])
    func sharedHandoffRechecksRecoveredProof(_ effect: EffectObservation.Effect, _ sample: String) throws {
        let writers: EffectObservation.Writers = sample.hasPrefix("present") ? .present
            : sample.hasPrefix("unknown") ? .unknown : .clear
        let failed = sample.hasSuffix("Scan") || sample.hasSuffix("Before")
        let file: Fixture
        let saved: Records
        let next: Attempt
        let first: Attempt
        do {
            let f = try AdmissionFixture()
            first = try f.ambiguousAttempt()
            let other = try f.assignAnotherReview()
            next = try f.claim()
            let before = try f.records
            try #require(other == next.operation && first.order.writerKeys == next.order.writerKeys)
            try #require(before.allowsHandoff(next, at: 102))
            let request = UUID()
            let proof = try first.proof(effect, writers)
            let closed = try first.report(terminal: .succeeded, closed: true)
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let poll = inspection(f, returning: closed, request: request) {
                checks.withLock { $0 += 1 }
                if failed {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                return proof
            }
            if failed {
                #expect(throws: DatabaseError.self) { try poll.reconcile(first.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
                try #require(!f.portfolio.handoff.available)
                #expect(try f.records == before)
            } else {
                _ = try poll.reconcile(first.id)
            }
            var recovery = f
            recovery.time = 104
            if sample.hasSuffix("Scan") { _ = try recovery.environment.scan() }
            var reached = false
            let expected: DuskError = writers == .clear ? .unavailable : .held
            #expect(throws: expected) {
                try f.portfolio.initiate(next, request: UUID(), now: { 105 }) {
                    reached = true
                    throw DuskError.unavailable
                }
            }
            #expect(reached == (writers == .clear))
            saved = try recovery.environment.scan()
            #expect(f.portfolio.handoff.available && checks.withLock { $0 } == 1)
            #expect(saved.dispatch.reservations == before.dispatch.reservations)
            #expect(saved.allowsHandoff(next, at: 106) == (writers == .clear))
            #expect(saved.dispatch.proofHolds[first.id]?.proof == (writers == .clear ? nil : proof))
            let prior = try #require(saved.dispatch.latest(first.operation))
            if effect == .partial {
                #expect(prior.partialEffect == proof && !prior.verified)
            } else {
                #expect(prior.independentEffect == proof && prior.independentEffectAt == 103 && prior.verified)
            }
            #expect(try recovery.environment.scan() == saved)
            try f.portfolio.database.read { db in
                let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request)
                #expect(receipt?.revision == before.revision + 1 && saved.revision == before.revision + 1)
            }
            file = f.fixture
        }
        let reopened = try AdmissionFixture(file)
        #expect(try reopened.records == saved)
        let current = try #require(saved.dispatch.latest(first.operation))
        let fresh = try saved.dispatch.observation(for: current, proof: first.proof(.absent, .clear))
        let cleared = try reopened.portfolio.observe(first.id, fresh, request: UUID(), time: 107)
        #expect(cleared.allowsHandoff(next, at: 107) && cleared.dispatch.reservations == saved.dispatch.reservations)
    }

    @Test func recoveryKeepsDistinctChecksAndStopInArrivalOrder() throws {
        let file: Fixture
        let saved: Records
        do {
            var setup = try AdmissionFixture()
            try setup.admit()
            try setup.submit(setup.assignment())
            let first = try setup.exclude(setup.claim())
            let other = try setup.registerOtherCheckout()
            let f = setup
            let disjoint = try f.assignAnotherReview(priority: 10, project: other)
            let otherClaim = try f.claim()
            let facts = try f.records
            try #require(otherClaim.operation == disjoint && facts.allowsHandoff(otherClaim, at: 101))
            try #require(Set(first.order.writerKeys).isDisjoint(with: otherClaim.order.writerKeys))
            let partial = try first.proof(.partial, .present)
            let duplicate = try first.proof(.duplicate, .unknown)
            let firstCheck = facts.dispatch.observation(for: first, proof: partial)
            let secondCheck = facts.dispatch.observation(for: first, proof: duplicate)
            var stop = facts.dispatch.observation(for: first, proof: first.observer)
            stop.report = try first.report(.excluded, closed: true, sequence: 15, events: gappedEvents())
            let items = [(firstCheck, UUID(), Int64(103)), (secondCheck, UUID(), 102), (stop, UUID(), 101)]
            let gate = f.portfolio.handoff
            for (input, request, time) in items {
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                #expect(throws: DatabaseError.self) {
                    try f.portfolio.observe(first.id, input, request: request, time: time)
                }
            }
            #expect(!gate.available && gate.pendingStops.count == 1)
            try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) { try f.environment.scan() }
            #expect(!gate.available)
            try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
            #expect(try f.records == facts)
            saved = try f.environment.scan()
            #expect(gate.available && gate.pendingStops.isEmpty)
            #expect(saved.dispatch.stopped.contains(first.operation) && saved.allowsHandoff(otherClaim, at: 104))
            #expect(saved.dispatch.reservations == facts.dispatch.reservations)
            #expect(saved.dispatch.proofHolds[first.id]?.writerKeys == first.order.writerKeys)
            let last = try #require(saved.dispatch.latest(first.operation))
            #expect(last.partialEffect == partial && last.independentEffect == duplicate)
            #expect(last.stopObserved && last.highWater == 15 && last.acknowledged == 13)
            #expect(try f.environment.scan() == saved)
            try f.portfolio.database.read { db in
                for (index, item) in items.enumerated() {
                    let (input, request, time) = item
                    let row = try #require(try Row.fetchOne(db, sql: """
                        SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE caller=? AND request=?
                        """, arguments: [OwnerID.dispatcher, request.uuidString]))
                    let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                    let evidence = try row.body(DispatchEvidence.self)
                    #expect(record.source == facts.revision + index && record.time == time && record.key == partial.key)
                    #expect(evidence.report == input.report && evidence.proof == input.proof)
                }
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test func storageHoldPausesNewInspectionUntilRecovery() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let peer = Peer()
        let before = try f.records
        f.portfolio.handoff.failed()
        #expect(try peer.effects(f).reconcile(claim.id) == before)
        #expect(peer.requests.withLock { $0.isEmpty })
        _ = try f.environment.scan()
        _ = try peer.effects(f).reconcile(claim.id)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude])
    }

    @Test func earlierClearanceCannotOvertakeAFailedWriterCheck() throws {
        try recoverWriterCheck(acknowledgedControl: false)
        try recoverWriterCheck(acknowledgedControl: true)
        try recoverWriterCheck(acknowledgedControl: true, clearanceFirst: true)
    }

    private func recoverWriterCheck(acknowledgedControl: Bool, clearanceFirst: Bool = false) throws {
        let f = try AdmissionFixture()
        let claim = try f.ambiguousAttempt()
        let other = try f.assignAnotherReview()
        let next = try f.claim()
        let start = try f.records
        try #require(next.operation == other && claim.order.writerKeys == next.order.writerKeys)
        try #require(start.allowsHandoff(next, at: 101))
        let prior = try #require(start.dispatch.latest(claim.operation))
        var earlier = try start.dispatch.observation(for: prior, proof: claim.proof(.absent, .clear))
        if acknowledgedControl { earlier.report = try claim.report(terminal: .succeeded, closed: true, stopped: true) }
        let proof = try claim.proof(.verified, .present)
        let later = start.dispatch.observation(for: prior, proof: proof)
        let request = UUID()
        if clearanceFirst {
            try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) {
                try f.portfolio.observe(claim.id, earlier, request: UUID(), time: 101)
            }
        }
        for _ in 0..<(clearanceFirst ? 1 : 2) {
            try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) {
                try f.portfolio.observe(claim.id, later, request: request, time: 102)
            }
        }
        try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
        if !clearanceFirst {
            #expect(throws: DuskError.storage) {
                try f.portfolio.observe(claim.id, earlier, request: UUID(), time: 101)
            }
        }
        #expect(try f.records == start)
        #expect(!f.portfolio.handoff.available)
        let saved = try f.environment.scan()
        #expect(saved.dispatch.proofHolds[claim.id]?.proof == proof)
        #expect(saved.revision == start.revision + 2)
        let last = try #require(saved.dispatch.latest(claim.operation))
        #expect(last.independentEffect == proof)
        #expect(last.controlDelivered == acknowledgedControl && !last.stopObserved)
        #expect(saved.dispatch.needsInspection(last))
        #expect(!saved.allowsHandoff(next, at: 104))
        #expect(try f.environment.scan() == saved)
        #expect(f.portfolio.handoff.available)
    }
}

extension DispatchJourney {
    private func poll(
        _ f: AdmissionFixture, observer: DispatchObserver = DispatchObserver(), window: ObservationWindow? = nil,
        now: @escaping @Sendable () -> Int64 = { 103 },
        receive: @escaping @Sendable () throws -> ReceiverReport,
        check: @escaping @Sendable () throws -> EffectObservation
    ) -> DispatchEffects {
        let peer = Peer().client
        let client = ExecutionClient(capacity: 1, supports: peer.supports, permitsScratch: peer.permitsScratch,
                                     connect: { order in
            let channel = try peer.connect(order)
            return .init(capabilities: channel.capabilities, initiate: { _ in Issue.record("Unexpected start") }) { data in
                let request = try Wire.decode(ReceiverRequest.self, from: data)
                try request.validate(channel.capabilities, order: order)
                if let window {
                    try window.check(request.action == .inspect)
                    return try Wire.encode(window.callback(receive))
                }
                #expect(request.action == .inspect)
                return try Wire.encode(receive())
            }
        }, observe: { _ in try window?.callback(check) ?? check() })
        return DispatchEffects(portfolio: f.portfolio, client: client, observer: observer,
                               now: now, uuid: UUIDGenerator { UUID() })
    }

    @Test(arguments: [EffectObservation.Effect.verified, .partial, .duplicate],
          [EffectObservation.Writers.clear, .unknown, .present])
    func independentProofSurvivesAContradictoryPage(_ effect: EffectObservation.Effect,
                                                     _ writers: EffectObservation.Writers) throws {
        for response in ["normal", "outcome", "excluded", "active", "advanced"] {
            let file: Fixture
            let saved: Records
            do {
                let f = try AdmissionFixture()
                let first = try f.ambiguousAttempt()
                let other = try f.assignAnotherReview()
                let second = try f.claim()
                let before = try f.records
                try #require(second.operation == other && second.order.writerKeys == first.order.writerKeys)
                try #require(before.allowsHandoff(second, at: 102))
                let page: ReceiverReport = switch response {
                case "outcome": try first.report(terminal: .failed, closed: true, stopped: true)
                case "excluded": try first.report(.excluded, closed: true)
                case "active": try first.report(active: true)
                case "advanced": try first.report(terminal: .succeeded, closed: true, sequence: 1)
                default: try first.report(terminal: .succeeded, closed: true)
                }
                let proof = try first.proof(effect, writers)
                let check = poll(f, receive: { page }, check: { proof })
                func refresh() throws -> Records {
                    do { return try check.reconcile(first.id) }
                    catch DuskError.conflict where response != "normal" { return try f.records }
                }
                saved = try refresh()
                let prior = try #require(saved.dispatch.attempts.first)
                #expect(prior.delivery == .accepted && prior.terminal == .succeeded && !prior.active)
                #expect(prior.stream == .ended && prior.highWater == 0 && prior.activityAt == nil)
                #expect(!prior.controlDelivered && !saved.dispatch.stopped.contains(first.operation))
                #expect(prior.contact == (response == "normal" ? .connected : .incompatible))
                if effect == .partial {
                    #expect(prior.partialEffect == proof && !prior.verified)
                } else {
                    #expect(prior.independentEffect == proof && prior.verifiedAt == 103)
                }
                #expect(saved.dispatch.reservations == before.dispatch.reservations)
                #expect(saved.dispatch.proofHolds[first.id]?.proof == (writers == .clear ? nil : proof))
                var reached = false
                let expected: DuskError = writers == .clear ? .unavailable : .held
                #expect(throws: expected) {
                    try f.portfolio.initiate(second, request: UUID(), now: { 104 }) {
                        reached = true
                        throw DuskError.unavailable
                    }
                }
                #expect(reached == (writers == .clear))
                #expect(try refresh() == saved)
                file = f.fixture
            }
            #expect(try Portfolio(file.reference).load() == saved)
        }
    }

    @Test(arguments: [EffectObservation.Effect.unknown, .verified, .partial],
          [EffectObservation.Writers.clear, .unknown, .present])
    func activityAndProofSurviveAnOvertakingControl(_ effect: EffectObservation.Effect,
                                                     _ writers: EffectObservation.Writers) throws {
        for stop in [false, true] {
            for water in [15, 16] {
                let file: Fixture
                let saved: Records
                let first: Attempt
                let other: UUID
                do {
                    let f = try AdmissionFixture()
                    try f.admit()
                    try f.submit(f.assignment())
                    first = try f.claim()
                    let seed = try AttemptObservation(report: first.report(), proof: first.proof(.unknown, .present))
                    try f.portfolio.observe(first.id, seed, request: UUID(), time: 101)
                    other = try f.assignAnotherReview()
                    let events = gappedEvents(stop: false)
                    let tail = MaterialEvent(id: UUID(), sequence: 16, kind: .progress, reference: "after gap")
                    let page = try first.report(active: true, sequence: water, events: events)
                    let terminal = try first.report(terminal: .succeeded, closed: true, stopped: stop, sequence: 16,
                                                    events: Array(events.prefix(13)) + [tail])
                    let control = inspection(f, returning: terminal, supportsStop: stop) {
                        try first.proof(.ambiguous, .clear)
                    }
                    let proof = try first.proof(effect, writers)
                    let check = poll(f, receive: {
                        try f.submit(.stop(StopOperation(operation: first.operation, attempt: first.id)))
                        let closed = try control.reconcile(first.id, controlOnly: true)
                        try #require(closed.dispatch.reservations.isEmpty && closed.dispatch.attempts[0].activityAt == nil)
                        return page
                    }, check: {
                        let closed = try f.records.dispatch.attempts[0]
                        try #require(closed.cleared && closed.terminal == .succeeded)
                        return proof
                    })
                    saved = try check.reconcile(first.id)
                    let view = try OperationInspection(saved, operation: first.operation, at: 104)
                    let last = try #require(view.attempts.first)
                    #expect(last.activityAt == 103 && !last.active && last.terminal == .succeeded)
                    #expect(view.stopped && last.controlDelivered == stop && !last.stopObserved)
                    #expect(last.acknowledged == 13 && last.reportedThrough == 0 && last.highWater == 16 && last.stream == .ended)
                    #expect(saved.dispatch.proofHolds[first.id]?.proof == (writers == .clear ? nil : proof))
                    #expect(saved.dispatch.reservations.isEmpty)
                    if effect == .partial { #expect(last.partialEffect == proof) }
                    if effect == .verified { #expect(last.independentEffect == proof && last.verified) }
                    try f.portfolio.database.read { db in
                        let event = try #require(try Row.fetchOne(db, sql: "SELECT body FROM workerEvents WHERE sequence=15"))
                        #expect(try event.body(MaterialEvent.self) == events.last)
                    }
                    file = f.fixture
                }
                let f = try AdmissionFixture(file)
                let reopened = try f.records
                #expect(reopened == saved)
                let view = try OperationInspection(reopened, operation: first.operation, at: 105)
                #expect(view.attempts.first?.activityAt == 103 && view.attempts.first?.active == false)
                let next = try reopened.nextClaim(at: 105, id: UUID(), capacity: 1, supports: { _ in true })
                #expect(next?.attempt.operation == (writers == .clear ? other : nil))
                let pending = reopened.requiresControl(reopened.dispatch.attempts[0])
                let page = try first.report(terminal: .succeeded, closed: true, stopped: pending, sequence: 16)
                let fresh = inspection(f, returning: page, time: 106) { try first.proof(.absent, .clear) }
                _ = try fresh.reconcile(first.id)
                #expect(try f.plan().attempt.operation == other)
            }
        }
    }

    @Test(arguments: [false, true])
    func writerSampleFollowsThePageAndPrecedesTheProof(_ changesDuringProof: Bool) throws {
        let f = try AdmissionFixture()
        let claim = try f.ambiguousAttempt()
        let page = try claim.report(terminal: .succeeded, closed: true)
        let trace = OSAllocatedUnfairLock(initialState: [String]())
        let doubt = try claim.proof(.unknown, .present)
        @Sendable func record(_ proof: EffectObservation) throws {
            let facts = try f.records
            let input = facts.dispatch.observation(for: facts.dispatch.attempts[0], proof: proof)
            try f.portfolio.observe(claim.id, input, request: UUID(), time: 103)
        }
        let check = poll(f, receive: {
            try record(doubt)
            trace.withLock { $0.append("receiver") }
            f.portfolio.database.writeWithoutTransaction { db in
                db.trace { event in
                    if case .statement(let statement) = event, statement.sql.contains("FROM attempts") {
                        trace.withLock { $0.append("sample") }
                    }
                }
            }
            return page
        }, check: {
            trace.withLock { $0.append("proof") }
            f.portfolio.database.writeWithoutTransaction { db in db.trace(options: []) }
            let clear = try claim.proof(.absent, .clear)
            if changesDuringProof {
                try record(clear)
                try record(doubt)
            }
            return clear
        })
        let saved = try check.reconcile(claim.id)
        #expect(trace.withLock { $0 } == ["receiver", "sample", "proof"])
        #expect(saved.dispatch.proofHolds[claim.id]?.proof == (changesDuringProof ? doubt : nil))
    }

    @Test(arguments: ["conflict", "overtaken"], ["rollback", "lostReply", "changedEvidence"])
    func recoveryPreservesTheObserverSample(_ page: String, _ failure: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let closed = try claim.report(terminal: .succeeded, closed: true)
            let release = try AttemptObservation(report: closed, proof: claim.proof(.ambiguous, .clear))
            let seed = try page == "conflict" ? release : AttemptObservation(report: claim.report())
            try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let proof = try claim.proof(.verified, .present)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let lost = DispatchObserver { point, _, _ in
                if point == .received && failure != "rollback" { throw DuskError.uncertain }
            }
            let check = poll(f, observer: lost, receive: {
                if page == "conflict" { return try claim.report(.excluded, closed: true) }
                try f.portfolio.observe(claim.id, release, request: UUID(), time: 102)
                return try claim.report(active: true)
            }, check: {
                calls.withLock { $0 += 1 }
                if failure == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                return proof
            })
            if failure == "rollback" {
                #expect(throws: DatabaseError.self) { try check.reconcile(claim.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
                #expect(try f.records.dispatch.attempts[0].independentEffect == nil)
            } else {
                #expect(throws: DuskError.uncertain) { try check.reconcile(claim.id) }
            }
            let gate = f.portfolio.handoff
            try #require(!gate.available && gate.pendingObservations.count == 1)
            let before = try f.records
            if failure == "changedEvidence" {
                try f.portfolio.database.write { db in
                    let row = try #require(try Row.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                                            arguments: [before.revision]))
                    var facts = try row.body(DispatchEvidence.self)
                    try #require(facts.proof == proof)
                    facts.proof = nil
                    try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?",
                                   arguments: [try Wire.encode(facts), before.revision])
                    try #require(db.changesCount == 1)
                }
                #expect(throws: DuskError.conflict) { try f.environment.scan() }
                #expect(!gate.available && calls.withLock { $0 } == 1)
                return
            }
            saved = try f.environment.scan()
            if failure != "rollback" { #expect(saved == before) }
            #expect(gate.available && gate.pendingObservations.isEmpty)
            #expect(try f.environment.scan() == saved)
            #expect(calls.withLock { $0 } == 1 && saved.dispatch.proofHolds[claim.id]?.proof == proof)
            let attempt = saved.dispatch.attempts[0]
            #expect(attempt.verified && attempt.independentEffect == proof && attempt.independentEffectAt == 103)
            #expect(attempt.activityAt == (page == "overtaken" ? 103 : nil) && !attempt.active)
            try f.portfolio.database.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM evidence JOIN receipts USING(revision) WHERE caller=?",
                                            arguments: [OwnerID.dispatcher])
                #expect(try rows.filter { try $0.body(DispatchEvidence.self).proof == proof }.count == 1)
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    // Make the ledger inconsistent for just the read before the observer.
    private static func setCurrent(_ current: Bool, for claim: Attempt, in f: AdmissionFixture) throws {
        try f.portfolio.database.write { db in
            try db.execute(sql: "UPDATE attempts SET current=? WHERE id=?", arguments: [current, claim.id.uuidString])
            try #require(db.changesCount == 1)
        }
    }

    @Test(arguments: ["badPage", "badSample", "noProof"])
    func incompleteChecksCannotReleaseAnExistingHold(_ failure: String) throws {
        let f = try AdmissionFixture()
        let claim = try f.ambiguousAttempt()
        let before = try f.records
        let doubt = try claim.proof(.unknown, .unknown)
        let held = try f.portfolio.observe(claim.id, before.dispatch.observation(for: before.dispatch.attempts[0], proof: doubt),
                                           request: UUID(), time: 101)
        let proof = try claim.proof(.verified, .clear)
        let check = poll(f, receive: {
            if failure == "badSample" { try Self.setCurrent(true, for: claim, in: f) }
            return try claim.report(active: failure == "badPage", terminal: .succeeded, closed: true)
        }, check: {
            if failure == "badSample" { try Self.setCurrent(false, for: claim, in: f) }
            if failure == "noProof" { throw DuskError.unavailable }
            return proof
        })
        _ = try check.reconcile(claim.id)
        let current = try f.environment.scan()
        #expect(current.dispatch.proofHolds == held.dispatch.proofHolds)
        #expect(current.dispatch.attempts[0].verified == (failure != "noProof"))
        #expect(!current.dispatch.attempts[0].active && current.dispatch.attempts[0].activityAt == nil)
    }

    @Test(arguments: ["ordinary", "stop", "overtaken", "rejected"], ["direct", "rollback", "lostReply"])
    func delayedProofUsesItsOwnObservationTime(_ page: String, _ write: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(.authorizeAssignment(f.explicitPermission(until: 110)))
            let waiting = try #require(f.records.intents.first?.operation)
            let other = try f.assignAnotherReview(priority: 10)
            let claim = try f.claim()
            try #require(claim.operation == other)
            #expect(try f.records.dispatch.eligibleSince[waiting] == 100)
            let ended = try claim.report(terminal: .succeeded, closed: true, sequence: 1)
            let closed = try AttemptObservation(report: ended, proof: claim.proof(.ambiguous, .clear))
            let seed = try page == "rejected" ? closed : AttemptObservation(report: claim.report())
            try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
            let calls = OSAllocatedUnfairLock(initialState: 0)
            let proof = try claim.proof(.verified, .present)
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: page == "stop" ? .stop : .progress, reference: "sample")
            let observer = DispatchObserver { point, _, _ in
                if point == .received && write == "lostReply" { throw DuskError.uncertain }
            }
            let effects = poll(f, observer: observer, now: { clock.withLock { $0 } }, receive: {
                if page == "overtaken" { try f.portfolio.observe(claim.id, closed, request: UUID(), time: 102) }
                if page == "rejected" { return try claim.report(terminal: .failed, closed: true, sequence: 1) }
                return try claim.report(active: true, sequence: 1, events: [event])
            }, check: {
                calls.withLock { $0 += 1 }
                #expect(f.portfolio.handoff.available == (page != "stop"))
                clock.withLock { $0 = 117 }
                if write == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                return proof
            })
            switch write {
            case "rollback":
                #expect(throws: DatabaseError.self) { try effects.reconcile(claim.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
            case "lostReply":
                #expect(throws: DuskError.uncertain) { try effects.reconcile(claim.id) }
            default: _ = try effects.reconcile(claim.id)
            }
            var recovery = f
            recovery.time = 120
            saved = try recovery.environment.scan()
            #expect(try recovery.environment.scan() == saved)
            #expect(f.portfolio.handoff.available && calls.withLock { $0 } == 1)
            let last = try #require(saved.dispatch.latest(other))
            #expect(last.activityAt == (page == "rejected" ? nil : 103))
            #expect(last.verifiedAt == 117 && last.independentEffectAt == 117 && last.independentEffect == proof)
            #expect(saved.dispatch.stopped.contains(other) == (page == "stop"))
            #expect(saved.dispatch.eligibleSince[waiting] == nil)
            try f.portfolio.database.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision)
                    WHERE caller=? ORDER BY revision DESC LIMIT 2
                    """, arguments: [OwnerID.dispatcher])
                try #require(rows.count == 2)
                let latest = try Wire.decode(DispatchRecord.self, from: rows[0]["normalized"])
                #expect(latest.key == proof.key && latest.time == 117)
                #expect(try rows[0].body(DispatchEvidence.self).proof == proof)
                if page != "rejected" {
                    let earlier = try Wire.decode(DispatchRecord.self, from: rows[1]["normalized"])
                    #expect(earlier.key == proof.key && earlier.time == 103 && earlier.source + 1 == latest.source)
                    #expect(try rows[1].body(DispatchEvidence.self).report?.events == [event])
                }
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(arguments: ["stop", "ack", "badSequence", "wrongAttempt", "wrongVersion"])
    func malformedStatusKeepsOnlyABoundStopAndIndependentProof(_ sample: String) throws {
        let f = try AdmissionFixture()
        let first = try f.ambiguousAttempt()
        let key = try first.order.identity
        let unrelated = AttemptKey(history: key.history, operation: key.operation, attempt: UUID(), digest: key.digest)
        let event = MaterialEvent(id: UUID(), sequence: sample == "badSequence" ? 2 : 1,
                                  kind: sample == "ack" ? .progress : .stop, reference: "control")
        let reply = ReceiverReport(major: sample == "wrongVersion" ? 2 : 1,
                                   key: sample == "wrongAttempt" ? unrelated : key,
                                   disposition: .accepted, active: true, result: .failed, launchClosed: true,
                                   stopped: true, highWater: 1, stream: .ended, observationGap: false, events: [event])
        let proof = try first.proof(.verified, .present)
        let gate = f.portfolio.handoff
        let check = poll(f, receive: { reply }, check: {
            #expect(gate.available == (sample != "stop"))
            return proof
        })
        let facts = try check.reconcile(first.id)
        #expect(try f.environment.scan() == facts)
        #expect(gate.available && gate.pendingStops.isEmpty)
        #expect(facts.dispatch.stopped.contains(first.operation) == (sample == "stop"))
        let attempt = try #require(facts.dispatch.latest(first.operation))
        #expect(attempt.independentEffect == proof && facts.dispatch.proofHolds[first.id]?.proof == proof)
        #expect(attempt.terminal == .succeeded && !attempt.controlDelivered && attempt.contact == .incompatible)
        #expect(attempt.stopObserved == (sample == "stop"))
        #expect(attempt.activityAt == nil && attempt.acknowledged == 0 && attempt.highWater == 0)
    }

    @Test(arguments: [Int64(103), 117])
    func aFailedResampleDoesNotMakeTheReceiverPageStale(_ completed: Int64) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let seed = try AttemptObservation(report: claim.report())
            try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
            let effects = poll(f, now: { clock.withLock { $0 } }, receive: {
                try Self.setCurrent(false, for: claim, in: f)
                return try claim.report(active: true)
            }, check: {
                #expect(!f.portfolio.handoff.available)
                try Self.setCurrent(true, for: claim, in: f)
                clock.withLock { $0 = completed }
                return try claim.proof(.verified, .clear)
            })
            _ = try effects.reconcile(claim.id)
            saved = try f.environment.scan()
            let latest = try #require(saved.dispatch.latest(claim.operation))
            #expect(latest.active && latest.activityAt == 103 && !latest.cleared)
            #expect(latest.independentEffectAt == completed && latest.verifiedAt == completed)
            #expect(f.portfolio.handoff.available)
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: [EffectObservation.Effect.unknown, .verified, .partial],
          [EffectObservation.Writers.clear, .unknown, .present])
    func writerChecksSurviveAnOvertakingClosure(_ effect: EffectObservation.Effect,
                                                 _ writers: EffectObservation.Writers) throws {
        for failed in [false, true] {
            for stop in [false, true] {
                for time: Int64 in [103, 117] {
                    let (file, saved, shared) = try checkWriters(
                        effect, writers, failed: failed, stop: stop, time: time)
                    let reopened = try AdmissionFixture(file)
                    #expect(try reopened.records == saved)
                    try checkRecoveredWriters(reopened, saved: saved, shared: shared)
                }
            }
        }
    }

    private func checkWriters(
        _ effect: EffectObservation.Effect, _ writers: EffectObservation.Writers, failed: Bool, stop: Bool, time: Int64
    ) throws -> (Fixture, Records, UUID) {
        var setup = try AdmissionFixture()
        try setup.admit()
        try setup.submit(setup.assignment())
        let claim = try setup.claim()
        let other = try setup.registerOtherCheckout()
        let f = setup
        let shared = try f.assignAnotherReview(priority: 10)
        let disjoint = try f.assignAnotherReview(project: other)
        let seed = try AttemptObservation(report: claim.report(), proof: claim.proof(.unknown, .present))
        try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
        let end = try claim.report(terminal: .succeeded, closed: true, stopped: stop)
        let control = inspection(f, returning: end, time: 102, supportsStop: stop) {
            try claim.proof(.ambiguous, .clear)
        }
        let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
        let proof = try claim.proof(effect, writers)
        let effects = poll(f, now: { clock.withLock { $0 } }, receive: {
            try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
            let closed = try control.reconcile(claim.id, controlOnly: true)
            try #require(closed.dispatch.attempts[0].cleared)
            if failed { try Self.setCurrent(true, for: claim, in: f) }
            return try claim.report(active: true)
        }, check: {
            if failed {
                try Self.setCurrent(false, for: claim, in: f)
                _ = try f.environment.scan()
                _ = try f.environment.scan()
                #expect(f.portfolio.handoff.blockedStarts == nil)
                let plan = try f.plan()
                try #require(plan.attempt.operation == shared)
                #expect(throws: DuskError.held) {
                    try f.portfolio.claim(plan, capacity: 1, supports: { _ in true }, request: UUID(),
                                          now: { 103 }, beforeCommit: { throw DuskError.unavailable })
                }
            }
            clock.withLock { $0 = time }
            return proof
        })
        _ = try effects.reconcile(claim.id)
        let saved = try f.environment.scan()
        #expect(f.portfolio.handoff.available && saved.dispatch.reservations.isEmpty)
        let last = saved.dispatch.attempts[0]
        #expect(last.activityAt == 103 && !last.active && last.cleared && last.controlDelivered == stop)
        if effect == .verified { #expect(last.independentEffect == proof && last.verifiedAt == time) }
        if effect == .partial { #expect(last.partialEffect == proof) }
        let hold = saved.dispatch.proofHolds[claim.id]
        #expect(hold?.proof == (writers == .clear ? nil : proof))
        if writers != .clear {
            #expect(saved.dispatch.needsInspection(last) && hold?.revision == saved.revision)
            try f.portfolio.database.read { db in
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE revision=?
                    """, arguments: [saved.revision]))
                let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                let evidence = try row.body(DispatchEvidence.self)
                #expect(record.time == time && record.key == proof.key)
                #expect(evidence.proof == proof && evidence.report == nil)
                #expect(evidence.proofAfterClosure == !failed && evidence.retainedLateReply == nil)
            }
        }
        let next = try saved.nextClaim(at: 118, id: UUID(), capacity: 1, supports: { _ in true })
        #expect(next?.attempt.operation == (writers == .clear ? shared : disjoint))
        return (f.fixture, saved, shared)
    }

    private func checkRecoveredWriters(_ f: AdmissionFixture, saved: Records, shared: UUID) throws {
        let last = saved.dispatch.attempts[0]
        let pending = saved.requiresControl(last)
        let page = try last.report(terminal: .succeeded, closed: true, stopped: pending)
        let fresh = inspection(f, returning: page, time: 119) { try last.proof(.verified, .clear) }
        let released = try fresh.reconcile(last.id)
        #expect(released.dispatch.proofHolds.isEmpty)
        #expect(try f.plan().attempt.operation == shared)
        let repeatPage = try last.report(terminal: .succeeded, closed: true)
        let quiet = inspection(f, returning: repeatPage, time: 120) { try last.proof(.verified, .clear) }
        #expect(try quiet.reconcile(last.id) == released)
    }

    @Test(.serialized, arguments: ["direct", "rollback", "lostReply"])
    func failedResampleProtectsAnExistingClaimUntilFreshClearance(_ write: String) throws {
        let file: Fixture
        let saved: Records
        let first: Attempt
        let next: Attempt
        do {
            let f = try AdmissionFixture()
            first = try f.ambiguousAttempt()
            _ = try f.assignAnotherReview()
            next = try f.claim()
            let before = try f.records
            try #require(before.allowsHandoff(next, at: 103))
            let observer = DispatchObserver { point, _, _ in
                if point == .received && write == "lostReply" { throw DuskError.uncertain }
            }
            let proof = try first.proof(.verified, .present)
            let check = poll(f, observer: observer, receive: {
                try Self.setCurrent(true, for: first, in: f)
                return try first.report(terminal: .succeeded, closed: true)
            }, check: {
                try Self.setCurrent(false, for: first, in: f)
                _ = try f.environment.scan()
                _ = try f.environment.scan()
                #expect(throws: DuskError.held) {
                    try f.portfolio.initiate(next, request: UUID(), now: { 103 }) { throw DuskError.unavailable }
                }
                if write == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                return proof
            })
            switch write {
            case "rollback":
                #expect(throws: DatabaseError.self) { try check.reconcile(first.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
            case "lostReply": #expect(throws: DuskError.uncertain) { try check.reconcile(first.id) }
            default: _ = try check.reconcile(first.id)
            }
            let recovered = try f.environment.scan()
            #expect(try f.environment.scan() == recovered)
            #expect(recovered.dispatch.attempts[0].independentEffect == proof)
            #expect(recovered.dispatch.proofHolds[first.id]?.proof == proof && f.portfolio.handoff.available)
            #expect(recovered.dispatch.reservations == before.dispatch.reservations)
            #expect(!recovered.allowsHandoff(next, at: 104))
            let weaker = try first.proof(.partial, .unknown)
            let second = poll(f, receive: {
                try Self.setCurrent(true, for: first, in: f)
                return try first.report(terminal: .succeeded, closed: true)
            }, check: {
                try Self.setCurrent(false, for: first, in: f)
                return weaker
            })
            _ = try second.reconcile(first.id)
            let current = try f.environment.scan()
            #expect(current.dispatch.proofHolds == recovered.dispatch.proofHolds)
            #expect(current.dispatch.attempts[0].partialEffect == weaker && current.dispatch.reservations == before.dispatch.reservations)
            let stale = try before.dispatch.observation(for: before.dispatch.attempts[0], proof: first.proof(.absent, .clear))
            saved = try f.portfolio.observe(first.id, stale, request: UUID(), time: 104)
            #expect(saved.dispatch.proofHolds == recovered.dispatch.proofHolds)
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        #expect(try f.records == saved)
        #expect(throws: DuskError.held) {
            try f.portfolio.initiate(next, request: UUID(), now: { 105 }) { throw DuskError.unavailable }
        }
        let last = saved.dispatch.attempts[0]
        let fresh = try saved.dispatch.observation(for: last, proof: first.proof(.verified, .clear))
        let cleared = try f.portfolio.observe(first.id, fresh, request: UUID(), time: 106)
        #expect(cleared.allowsHandoff(next, at: 106) && cleared.dispatch.reservations == saved.dispatch.reservations)
    }

    @Test(arguments: ["id", "sequence", "duplicate", "stop", "proof"])
    func aConflictingPageCannotStrandLaterControls(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture.scripted()
            try f.admit()
            try f.submit(f.assignment())
            let peer = Peer()
            let sent = try peer.effects(f).start(f.plan())
            let first = try #require(sent.dispatch.attempts.first)
            let duplicate = sample == "duplicate"
            let stop = sample == "stop"
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "first")
            let sibling = duplicate ? event : MaterialEvent(
                id: sample == "sequence" ? UUID() : event.id, sequence: sample == "sequence" ? 1 : 2,
                kind: stop ? .stop : .progress, reference: "second")
            let page = try first.report(active: true, sequence: sibling.sequence, events: [event, sibling])
            let proof = try first.proof(.verified, .present)
            let gate = f.portfolio.handoff
            let effects = poll(f, receive: { page }, check: {
                #expect(gate.blockedStarts?.contains(first.operation) == stop)
                // Fail the write after the receiver has returned the whole page.
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                guard sample == "proof" else { throw DuskError.observation }
                return proof
            })
            #expect(throws: DatabaseError.self) { try effects.reconcile(first.id) }
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            try #require(!gate.available)
            #expect(try f.records == sent)
            #expect(gate.pendingObservations.compactMap(\.input.report) == (duplicate || stop ? [page] : []))

            let recovered = try f.environment.scan()
            try #require(gate.available && gate.pendingObservations.isEmpty)
            let last = try #require(recovered.dispatch.latest(first.operation))
            #expect(last.acknowledged == (duplicate ? 1 : 0) && last.highWater == last.acknowledged)
            #expect((last.activityAt != nil) == duplicate)
            #expect(last.independentEffect == (sample == "proof" ? proof : nil))
            #expect(last.stopObserved == stop && recovered.dispatch.stopped.contains(first.operation) == stop)
            try f.portfolio.database.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents")
                #expect(try rows.map { try $0.body(MaterialEvent.self) } == (duplicate ? [event] : []))
            }
            if duplicate {
                saved = recovered
            } else {
                var later = f
                later.time = 104
                if !stop {
                    try #require(later.submit(.stop(StopOperation(operation: first.operation))).kind == .committed)
                }
                saved = try peer.effects(later).reconcile(first.id, controlOnly: true)
                #expect(peer.requests.withLock { $0.map(\.action) } == [.start, .stop])
                #expect(saved.dispatch.latest(first.operation)?.controlDelivered == true)
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(.serialized, arguments: ["invalid", "collision"], ["missing", "present", "clear"])
    func disputedPagesPreserveOnlyBoundRestrictionsAndProof(_ page: String, _ outcome: String) throws {
        for stop in [false, true] {
            let file: Fixture
            let saved: Records
            do {
                var setup = try AdmissionFixture()
                try setup.admit()
                try setup.submit(setup.assignment())
                let first = try setup.claim()
                let project = try setup.registerOtherCheckout()
                let f = setup
                let unrelated = try f.assignAnotherReview(project: project)
                let prior = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "original")
                let ended = try first.report(terminal: .succeeded, closed: true, sequence: 1, events: [prior])
                let seed = try AttemptObservation(report: ended, proof: first.proof(.ambiguous, .clear))
                let before = try f.portfolio.observe(first.id, seed, request: UUID(), time: 101)
                let changed = MaterialEvent(id: UUID(), sequence: 1, kind: stop ? .stop : .progress, reference: "replacement")
                let report = try first.report(active: page == "invalid", terminal: .succeeded, closed: true, stopped: true,
                                              sequence: 1, events: page == "invalid" && !stop ? [prior] : [changed])
                let gate = f.portfolio.handoff
                let proof = try first.proof(.verified, outcome == "clear" ? .clear : .present)
                let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
                let effects = poll(f, now: { clock.withLock { $0 } }, receive: { report }, check: {
                    #expect(gate.blockedStarts?.contains(first.operation) == stop)
                    clock.withLock { $0 = 117 }
                    if outcome == "missing" { throw DuskError.unavailable }
                    return proof
                })
                if !stop && page == "collision" && outcome == "missing" {
                    #expect(throws: DuskError.conflict) { try effects.reconcile(first.id) }
                } else {
                    _ = try effects.reconcile(first.id)
                }
                saved = try f.environment.scan()
                for _ in 1..<4 { #expect(try f.environment.scan() == saved) }
                #expect(gate.available && gate.pendingObservations.isEmpty)
                #expect(try f.plan().attempt.operation == unrelated)
                let last = saved.dispatch.attempts[0]
                #expect(last.stopObserved == stop && saved.dispatch.stopped.contains(first.operation) == stop)
                #expect(saved.authorityRevision == before.authorityRevision + (stop ? 1 : 0))
                #expect(last.reportedThrough == 0 && last.acknowledged == 1 && last.activityAt == nil && !last.controlDelivered)
                #expect(last.observer == before.dispatch.attempts[0].observer && last.terminalAt == 101)
                #expect(last.verifiedAt == (outcome == "missing" ? nil : Int64(117)))
                #expect(saved.dispatch.proofHolds[first.id]?.proof == (outcome == "present" ? proof : nil))
                if stop {
                    #expect(last.contact == .incompatible && saved.revision == before.revision + (outcome == "missing" ? 1 : 2))
                    try f.portfolio.database.read { db in
                        let row = try #require(try Row.fetchOne(db, sql: """
                            SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE revision=?
                            """, arguments: [before.revision + 1]))
                        let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                        let evidence = try row.body(DispatchEvidence.self)
                        #expect(record.time == 103 && record.key == proof.key)
                        #expect(evidence.report == report && evidence.proof == nil && evidence.reportedThrough == nil)
                        #expect(evidence.contact == .incompatible && evidence.acknowledged == 1)
                        let events = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents")
                        #expect(try events.map { try $0.body(MaterialEvent.self) } == [prior])
                    }
                    let repeatPage = AttemptObservation(report: report, contact: .incompatible, prior: last)
                    #expect(try f.portfolio.observe(first.id, repeatPage, request: UUID(), time: 118) == saved)
                }
                file = f.fixture
            }
            #expect(try Portfolio(file.reference).load() == saved)
        }
    }

    @Test(.serialized, arguments: ["rollback", "lostReply", "missingEvent", "changedProof", "wrongRestriction", "validPage"])
    func disputedStopRecoveryChecksTheOriginalEvidence(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        let damaged = sample != "rollback" && sample != "lostReply"
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let original = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "original")
            let seed = try AttemptObservation(report: claim.report(sequence: 1, events: [original]))
            let before = try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let stop = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "disputed")
            let sibling = MaterialEvent(id: UUID(), sequence: 2, kind: .progress, reference: "same page")
            let report = try claim.report(terminal: .succeeded, closed: true, stopped: true, sequence: 2, events: [sibling, stop])
            let proof = try claim.proof(.verified, .clear)
            let observer = DispatchObserver { point, _, _ in
                if point == .received && sample != "rollback" { throw DuskError.uncertain }
            }
            let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
            let check = poll(f, observer: observer, now: { clock.withLock { $0 } }, receive: { report }, check: {
                clock.withLock { $0 = 117 }
                if sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
                }
                return proof
            })
            if sample == "rollback" {
                #expect(throws: DatabaseError.self) { try check.reconcile(claim.id) }
                try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
                #expect(try f.records == before)
            } else {
                #expect(throws: DuskError.uncertain) { try check.reconcile(claim.id) }
            }
            let gate = f.portfolio.handoff
            let pending = try #require(gate.pendingStops.first)
            #expect(!gate.available && pending.time == 103 && pending.input.proofTime == 117)
            #expect(pending.input.report == report && pending.input.proof == proof)
            if damaged {
                try f.portfolio.database.write { db in
                    switch sample {
                    case "missingEvent": try db.execute(sql: "DELETE FROM workerEvents")
                    case "wrongRestriction":
                        try db.execute(sql: "UPDATE operations SET stopped=?", arguments: [before.revision])
                    case "changedProof":
                        var altered = try #require(pending.writes.last?.evidence)
                        altered.proof = try claim.proof(.partial, .clear)
                        try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?",
                                       arguments: [try Wire.encode(altered), before.revision + 2])
                    default:
                        var altered = try #require(pending.writes.first?.evidence)
                        let compatible = MaterialEvent(id: stop.id, sequence: 2, kind: .stop, reference: "compatible")
                        altered.report = try claim.report(sequence: 2, events: [compatible])
                        try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?",
                                       arguments: [try Wire.encode(altered), before.revision + 1])
                    }
                    try #require(db.changesCount == 1)
                }
                #expect(throws: DuskError.self) { try f.environment.scan() }
                #expect(!gate.available && gate.pendingStops == [pending])
                saved = before
            } else {
                saved = try f.environment.scan()
                #expect(try f.environment.scan() == saved)
                #expect(gate.available && gate.pendingObservations.isEmpty)
                let final = saved.dispatch.attempts[0]
                #expect(saved.revision == before.revision + 2 && saved.authorityRevision == before.authorityRevision + 1)
                #expect(final.stopObserved && final.contact == .incompatible && !final.controlDelivered)
                #expect(!final.launchClosed && final.terminal == nil && final.highWater == 1 && final.reportedThrough == 0)
                #expect(final.independentEffect == proof && final.verifiedAt == 117 && !final.observedAfterClosure)
                #expect(saved.dispatch.reservations == before.dispatch.reservations)
                try f.portfolio.database.read { db in
                    #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM workerEvents") == 1)
                    let rows = try Row.fetchAll(db, sql: """
                        SELECT request, normalized, body FROM receipts JOIN evidence USING(revision)
                        WHERE revision>? ORDER BY revision
                        """, arguments: [before.revision])
                    try #require(rows.count == 2)
                    #expect(try rows[0].id("request") == pending.request)
                    #expect(try rows[1].id("request") == pending.input.proofRequest)
                    #expect(try rows.map { try Wire.decode(DispatchRecord.self, from: $0["normalized"]).time } == [103, 117])
                    #expect(try rows[0].body(DispatchEvidence.self).report == report)
                    #expect(try rows[1].body(DispatchEvidence.self).proofAfterClosure == false)
                }
            }
            file = f.fixture
        }
        if damaged { #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) } }
        else { #expect(try Portfolio(file.reference).load() == saved) }
    }

    @Test func conflictingSiblingsCannotSupplyAResultOrAdvanceThePrefix() throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let a = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "work")
            let b = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "stop")
            let c = MaterialEvent(id: UUID(), sequence: 2, kind: .stop, reference: "later stop")
            let before = try f.records
            for events in [[a, b], [a, b], [a, b, c]] {
                let page = try claim.report(terminal: .succeeded, closed: true, sequence: 2, events: events)
                try f.portfolio.observe(claim.id, AttemptObservation(report: page), request: UUID(), time: 103)
            }
            saved = try f.records
            let last = saved.dispatch.attempts[0]
            #expect(saved.authorityRevision == before.authorityRevision + 1 && saved.revision == before.revision + 2)
            #expect(last.delivery == .uncertain && last.stopObserved && !last.controlDelivered && last.contact == .incompatible)
            #expect(!last.launchClosed && last.acceptedAt == nil && last.highWater == 0 && last.acknowledged == 0)
            #expect(saved.dispatch.reservations == before.dispatch.reservations)
            try f.portfolio.database.read { db in
                let count = try Int.fetchOne(db, sql: "SELECT count(*) FROM workerEvents")
                let revision = try Int.fetchOne(db, sql: "SELECT stopped FROM operations")
                #expect(count == 0 && revision == before.revision + 1)
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(.serialized, arguments: [EffectObservation.Effect.verified, .ambiguous], [false, true])
    func prefixChangesDoNotRedateAnExistingClearance(_ effect: EffectObservation.Effect, _ held: Bool) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "work")
            let page = try claim.report(terminal: .succeeded, closed: true, sequence: 1, events: [event])
            let proof = try claim.proof(effect, .clear)
            let initial = AttemptObservation(report: page, proof: proof)
            let first = try f.portfolio.observe(claim.id, initial, request: UUID(), time: 101)
            if held {
                let adverse = try first.dispatch.observation(for: first.dispatch.attempts[0], proof: claim.proof(.unknown, .present))
                try f.portfolio.observe(claim.id, adverse, request: UUID(), time: 102)
            }
            let before = try f.records
            let clock = OSAllocatedUnfairLock<Int64>(initialState: 103)
            let check = poll(f, now: { clock.withLock { $0 } }, receive: { page }, check: {
                clock.withLock { $0 = 117 }
                return proof
            })
            saved = try check.reconcile(claim.id)
            #expect(saved.revision == before.revision + (held ? 2 : 1))
            #expect(saved.dispatch.proofHolds.isEmpty && saved.dispatch.attempts[0].reportedThrough == 1)
            #expect(saved.dispatch.attempts[0].verifiedAt == first.dispatch.attempts[0].verifiedAt)
            try f.portfolio.database.read { db in
                let rows = try Row.fetchAll(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE revision>=? ORDER BY revision
                    """, arguments: [first.revision])
                let original = try rows[0].body(DispatchEvidence.self)
                #expect(original.proof == proof && original.proofAfterClosure == true)
                let changed = try rows[rows.count - (held ? 2 : 1)].body(DispatchEvidence.self)
                #expect(changed.report == page && changed.proof == nil && changed.proofAfterClosure == nil)
                if held {
                    let last = try #require(rows.last)
                    #expect(try last.body(DispatchEvidence.self).proof == proof)
                    #expect(try Wire.decode(DispatchRecord.self, from: last["normalized"]).time == 117)
                }
            }
            #expect(try check.reconcile(claim.id) == saved)
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: ["identical", "missing", "rollback", "lostReply", "controlRollback", "controlFirst", "ordered"])
    func overlappingControlKeepsTheLatestWriterWarning(_ sample: String) async throws {
        for claimed in [false, true] {
            let (file, saved, other) = try await overlapWriterChecks(sample, claimed: claimed)
            let f = try AdmissionFixture(file)
            try #require(try f.records == saved)
            let first = saved.dispatch.attempts[0]
            let next = saved.dispatch.latest(other)
            if let next {
                #expect(throws: DuskError.held) {
                    try f.portfolio.initiate(next, request: UUID(), now: { 110 }) { Issue.record("Shared writer started") }
                }
            } else {
                #expect(try saved.nextClaim(at: 110, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
            }
            let report = try first.report(terminal: .succeeded, closed: true)
            let clear = inspection(f, returning: report, time: 111) { try first.proof(.absent, .isolated) }
            let fresh = try clear.reconcile(first.id)
            #expect(fresh.dispatch.proofHolds.isEmpty && fresh.dispatch.reservations == saved.dispatch.reservations)
            if let next {
                #expect(fresh.allowsHandoff(next, at: 112))
            } else {
                #expect(try f.plan().attempt.operation == other)
            }
            #expect(try clear.reconcile(first.id) == fresh)
        }
    }

    /// Hold the ordinary reply while a direct control reconciliation samples clearance.
    private func overlapWriterChecks(_ sample: String, claimed: Bool) async throws -> (Fixture, Records, UUID) {
        let (f, first, other, before, held, warning) = try await blocking {
            var owner = try AdmissionFixture()
            let claim = try owner.ambiguousAttempt()
            let other = try owner.assignAnotherReview()
            if claimed { _ = try owner.claim() }
            let before = try owner.records
            let first = before.dispatch.attempts[0]
            let warning = try claim.proof(.unknown, .present)
            let held = try owner.portfolio.observe(first.id, before.dispatch.observation(for: first, proof: warning),
                                                   request: UUID(), time: 102)
            owner.time = 104
            return (owner, first, other, before, held, warning)
        }
        let failed = ["missing", "lostReply"].contains(sample)
        let adverse = try failed ? first.proof(sample == "missing" ? .partial : .verified, .unknown) : warning
        let time: Int64 = claimed ? 104 : 105
        let gate = f.portfolio.handoff
        let window = ObservationWindow("\(sample), claimed \(claimed)")
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let reply = try first.report(terminal: .succeeded, closed: true, stopped: true)
        let controlFinishesFirst = sample == "ordered" || sample == "controlFirst"
        // Keep the real control reconciliation inside the outstanding read callback.
        let startControl: @Sendable () throws -> Void = {
            let receipt = try f.submit(.stop(StopOperation(operation: first.operation, attempt: first.id)))
            try window.check(receipt.kind == .committed, "committed Stop")
            let stopped = try f.records
            try window.check(stopped.dispatch.attempts.contains { $0.id == first.id && stopped.requiresControl($0) },
                             "pending Stop for the inspected attempt")
            let control = self.inspection(f, returning: reply, window: window) {
                try window.check(calls.withLock { $0 += 1; return $0 == 1 })
                window.reached("control observer")
                let clear = try first.proof(.absent, .clear)
                if !controlFinishesFirst {
                    try window.release()
                    try window.waitForCompletion()
                    if sample == "rollback" || sample == "lostReply" {
                        try window.check(gate.pendingObservations.first?.input.proof == adverse)
                        _ = try f.environment.scan()
                    }
                    if !failed { try window.check(try f.records == stopped) }
                    if sample == "controlRollback" {
                        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                    }
                }
                return clear
            }
            try window.enter {
                let controlled: Records?
                do {
                    controlled = try control.reconcile(first.id, controlOnly: true)
                } catch is DatabaseError where sample == "controlRollback" {
                    controlled = nil
                }
                try window.check((controlled == nil) == (sample == "controlRollback"), "control outcome")
                if let controlled {
                    try window.check(controlled.dispatch.stopped.contains(first.operation)
                                     && controlled.dispatch.latest(first.operation)?.controlDelivered == true,
                                     "delivered Stop")
                }
                window.reached(controlled == nil ? "control write rolled back" : "control returned")
                if sample == "controlFirst" {
                    try window.check(try f.records.dispatch.proofHolds == held.dispatch.proofHolds, "retained hold")
                }
                if controlFinishesFirst { try window.release() }
            }
        }
        let observer = DispatchObserver { point, _, _ in
            if sample == "lostReply" && point == .received { throw DuskError.uncertain }
        }
        let check = poll(f, observer: observer, window: window, now: { time }, receive: {
            if sample != "controlFirst" { try startControl() }
            if failed { try Self.setCurrent(true, for: first, in: f) }
            return try first.report(terminal: .succeeded, closed: true)
        }, check: {
            if sample == "controlFirst" { try startControl() }
            if failed {
                try window.check(gate.blockedStarts == nil)
                try Self.setCurrent(false, for: first, in: f)
            }
            if sample == "rollback" {
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            }
            return adverse
        })
        try await window.run {
            do {
                _ = try check.reconcile(first.id)
                try window.check(sample != "rollback" && sample != "lostReply")
            } catch is DatabaseError where sample == "rollback" {
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            } catch DuskError.uncertain where sample == "lostReply" {}
        }
        if sample == "controlRollback" {
            try await f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            try #require(gate.pendingObservations.first?.input.report == reply)
        }
        let saved = try f.environment.scan()
        #expect(try f.environment.scan() == saved)
        let final = saved.dispatch.attempts[0]
        #expect(calls.withLock { $0 } == 1 && final.controlDelivered && saved.dispatch.stopped.contains(first.operation))
        #expect(gate.available && gate.pendingObservations.isEmpty)
        #expect(saved.dispatch.reservations == before.dispatch.reservations && saved.dispatch.needsInspection(final))
        #expect(saved.dispatch.proofHolds[first.id]?.proof == warning)
        if sample != "ordered" { #expect(saved.dispatch.proofHolds == held.dispatch.proofHolds) }
        if sample == "missing" { #expect(final.partialEffect == adverse) }
        if sample == "lostReply" { #expect(final.independentEffect == adverse && final.verifiedAt == time) }
        return (f.fixture, saved, other)
    }

    @Test(.serialized, arguments: [false, true])
    func returnedWarningProtectsOnlyItsWriterKeys(_ claimed: Bool) throws {
        var setup = try AdmissionFixture()
        let first = try setup.ambiguousAttempt()
        let project = try setup.registerOtherCheckout()
        let f = setup
        let shared = try f.assignAnotherReview(priority: 10)
        let disjoint = try f.assignAnotherReview(project: project)
        let plan = try f.plan(capacity: 2)
        try #require(plan.attempt.operation == shared)
        if claimed { _ = try f.portfolio.claim(plan, capacity: 2, supports: { _ in true }, request: UUID(), now: { 100 }) }
        let facts = try f.records
        let other = try #require(try facts.nextClaim(at: 103, id: UUID(), capacity: 2, supports: { $0.operation == disjoint }))
        let warning = try first.proof(.ambiguous, .present)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let check = poll(f, now: {
            // The second clock read follows the independent result and precedes the write.
            if calls.withLock({ $0 += 1; return $0 }) == 2 {
                #expect(throws: DuskError.held) {
                    if claimed {
                        _ = try f.portfolio.initiate(plan.attempt, request: UUID(), now: { 103 }) {
                            Issue.record("Shared writer reached initiation")
                        }
                    } else {
                        _ = try f.portfolio.claim(plan, capacity: 2, supports: { _ in true }, request: UUID(), now: { 103 })
                    }
                }
                do {
                    _ = try f.portfolio.claim(other, capacity: 2, supports: { _ in true }, request: UUID(), now: { 103 })
                } catch { Issue.record(error) }
            }
            return 103
        }, receive: { try first.report(terminal: .succeeded, closed: true) }, check: { warning })
        let saved = try check.reconcile(first.id)
        #expect(saved.dispatch.latest(disjoint) == other.attempt)
        #expect(saved.dispatch.proofHolds[first.id]?.proof == warning)
        #expect(saved.dispatch.latest(shared) == facts.dispatch.latest(shared))
    }

    @Test(.serialized, arguments: [ReceiverReport.Disposition.accepted, .excluded],
          ["open", "ended", "rollback", "lostReply", "noProof", "equal"])
    func stopPageMustFitTheRequestingWatermark(_ disposition: ReceiverReport.Disposition, _ sample: String) throws {
        for collision in [false, true] {
            let file: Fixture
            let saved: Records
            do {
                let f = try AdmissionFixture()
                try f.admit()
                try f.submit(f.assignment())
                let claim = try f.claim()
                let warning = try claim.proof(.unknown, .present)
                let result: ReceiverReport.Result? = disposition == .accepted ? .succeeded : nil
                let ended = sample == "ended"
                let eligible = sample == "equal" && !collision
                func page(_ high: Int, _ events: [MaterialEvent], control: Bool = false) -> ReceiverReport {
                    ReceiverReport(major: 1, key: warning.key, disposition: disposition, active: false, result: result,
                                   launchClosed: true, stopped: control, highWater: high, stream: control && ended ? .ended : .open,
                                   observationGap: false, events: events)
                }
                let start = AttemptObservation(report: page(16, []), proof: warning, prior: claim)
                let initial = try f.portfolio.observe(claim.id, start, request: UUID(), time: 101)
                let events = gappedEvents()
                let delayed = page(sample == "equal" ? 16 : 15, events)
                var current = Array(events.prefix(13))
                if collision { current.append(MaterialEvent(id: UUID(), sequence: 15, kind: .progress, reference: "other")) }
                current.append(MaterialEvent(id: UUID(), sequence: 16, kind: .progress, reference: "latest"))
                let control = inspection(f, returning: page(16, current, control: true)) { warning }
                let proof = try sample == "lostReply" ? claim.proof(.verified, .clear) : warning
                let lost = DispatchObserver { point, _, _ in
                    if point == .received && sample == "lostReply" { throw DuskError.uncertain }
                }
                let inspect = poll(f, observer: lost, now: { 104 }, receive: { delayed }, check: {
                    try f.submit(.stop(StopOperation(operation: claim.operation, attempt: claim.id)))
                    _ = try control.reconcile(claim.id, controlOnly: true)
                    if sample == "noProof" { throw DuskError.unavailable }
                    if sample == "rollback" {
                        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                    }
                    return proof
                })
                let gate = f.portfolio.handoff
                if sample == "rollback" {
                    #expect(throws: DatabaseError.self) { try inspect.reconcile(claim.id) }
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                    try #require(gate.pendingStops.first?.input.report == delayed)
                } else if sample == "lostReply" && disposition == .accepted {
                    #expect(throws: DuskError.uncertain) { try inspect.reconcile(claim.id) }
                } else {
                    _ = try inspect.reconcile(claim.id)
                }
                saved = try f.environment.scan()
                #expect(try f.environment.scan() == saved)
                #expect(gate.available && gate.pendingObservations.isEmpty)
                let last = saved.dispatch.attempts[0]
                #expect(last.highWater == 16 && last.acknowledged == 13 && last.hasGap)
                #expect(last.stopObserved && last.controlDelivered && last.stream == (ended ? .ended : .open))
                #expect(last.contact == (eligible ? .connected : .incompatible) && last.terminal == result)
                #expect(saved.dispatch.reservations == initial.dispatch.reservations)
                if sample == "lostReply" { #expect(last.independentEffect == proof && last.independentEffectAt == 104) }
                try f.portfolio.database.read { db in
                    let restricted = try Int.fetchOne(db, sql: "SELECT stopped FROM operations")
                    #expect(restricted == initial.revision + 1)
                    let stored = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents ORDER BY sequence")
                    #expect(try stored.map { try $0.body(MaterialEvent.self) } == (eligible ? events + current.suffix(1) : current))
                    let row = try #require(try Row.fetchOne(db, sql: """
                        SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE revision=?
                        """, arguments: [initial.revision + 3]))
                    let evidence = try row.body(DispatchEvidence.self)
                    #expect(try Wire.decode(DispatchRecord.self, from: row["normalized"]).time == 104)
                    #expect(evidence.report == delayed && evidence.contact == last.contact)
                    if sample != "equal" { #expect(evidence.retainedLateReply == nil && evidence.reportedThrough == nil) }
                }
                file = f.fixture
            }
            #expect(try Portfolio(file.reference).load() == saved)
        }
    }
}

extension DispatchJourney {
    // The callback is the last boundary before a send. Throwing here leaves
    // the claim unchanged so the same check can run again after reopening.
    private static func reachesInitiation(_ f: AdmissionFixture, _ claim: Attempt, at time: Int64 = 118) throws -> Bool {
        do {
            _ = try f.portfolio.initiate(claim, request: UUID(), now: { time }) { throw DuskError.unavailable }
            throw DuskError.conflict
        } catch DuskError.unavailable { return true }
          catch DuskError.held { return false }
    }

    @Test(.serialized, arguments: ["incompatible", "malformed", "missing", "rollback", "unavailable", "valid"],
          [false, true])
    func disputedEffectSurvivesContactAndRecovery(_ sample: String, _ retry: Bool) throws {
        let file: Fixture
        let saved: Records
        let first: Attempt
        let next: Attempt
        let page: ReceiverReport
        do {
            let f = try AdmissionFixture()
            if retry {
                let accepted = try f.ambiguousAttempt()
                try #require(f.submit(.authorizeRetry(f.retry(accepted, until: 150))).kind == .committed)
                first = try #require(try f.records.dispatch.latest(accepted.operation))
                page = try first.report(terminal: .succeeded, closed: true)
            } else {
                try f.admit()
                try f.submit(f.assignment())
                first = try f.exclude(f.claim())
                page = try first.report(.excluded, closed: true)
            }
            next = try f.claim()
            let before = try f.records
            try #require(try Self.reachesInitiation(f, next))
            let warning = try first.proof(retry ? .unknown : .ambiguous, .isolated)
            let returned = OSAllocatedUnfairLock(initialState: false)
            let callbacks = OSAllocatedUnfairLock(initialState: [Bool]())
            let scan = poll(f, now: {
                if returned.withLock({ $0 }) {
                    if callbacks.withLock({ $0.isEmpty }) {
                        let reached = try? Self.reachesInitiation(f, next)
                        callbacks.withLock { $0.append(reached ?? true) }
                        if sample == "rollback" {
                            do {
                                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                            } catch { Issue.record(error) }
                        }
                    }
                    return 117
                }
                return 103
            }, receive: {
                if sample == "incompatible" { throw DuskError.incompatible }
                if sample == "unavailable" { throw DuskError.unavailable }
                if sample == "malformed" { return try first.report(active: true, terminal: .succeeded, closed: true) }
                if sample == "missing" { try Self.setCurrent(false, for: next, in: f) }
                return page
            }, check: {
                if sample == "missing" {
                    try Self.setCurrent(true, for: next, in: f)
                    _ = try f.environment.scan()
                    _ = try f.environment.scan()
                    #expect(!f.portfolio.handoff.available)
                }
                returned.withLock { $0 = true }
                return warning
            })
            switch sample {
            case "rollback":
                #expect(throws: DatabaseError.self) { try scan.reconcile(first.id) }
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            default: _ = try scan.reconcile(first.id)
            }
            #expect(callbacks.withLock { $0 } == [false])
            if sample == "rollback" {
                let queued = try #require(f.portfolio.handoff.pendingObservations.first)
                #expect(queued.input.proof == warning && queued.input.proofTime == 117 && queued.time == 103)
                #expect(try !Self.reachesInitiation(f, next))
            }
            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(f.portfolio.handoff.available && f.portfolio.handoff.pendingObservations.isEmpty)
            #expect(saved.dispatch.reservations == before.dispatch.reservations)
            #expect(saved.dispatch.retries == before.dispatch.retries)
            #expect(saved.dispatch.disputedWriterKeys.isEmpty)
            try f.portfolio.database.read { db in
                let row = try #require(try Row.fetchOne(db, sql: """
                    SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE revision=?
                    """, arguments: [saved.revision]))
                let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
                let evidence = try row.body(DispatchEvidence.self)
                #expect(record.key == warning.key && record.time == 117 && evidence.proof == warning)
                #expect(evidence.proofAfterClosure == (sample != "missing") && evidence.retainedLateReply == nil)
            }
            #expect(try !Self.reachesInitiation(f, next))
            let original = saved.dispatch.attempts[0]
            let hold = saved.dispatch.proofHolds[first.id]
            #expect(hold?.proof == warning || original.observer == warning)
            if sample == "missing" {
                #expect(hold?.proof == warning && original.observer == first.observer)
            }
            if sample == "malformed" || sample == "incompatible" { #expect(original.contact == .incompatible) }
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        #expect(try f.records == saved)
        #expect(try !Self.reachesInitiation(f, next))
        let quiet = inspection(f, returning: page, time: 119) { throw DuskError.unavailable }
        _ = try quiet.reconcile(first.id)
        #expect(try !Self.reachesInitiation(f, next, at: 119))
        let fresh = inspection(f, returning: page, time: 120) { try first.proof(retry ? .ambiguous : .absent, .clear) }
        let final = try fresh.reconcile(first.id)
        #expect(final.dispatch.proofHolds.isEmpty && final.dispatch.retries == saved.dispatch.retries)
        #expect(try Self.reachesInitiation(f, next, at: 120))
    }

    @Test(.serialized, arguments: [false, true], [EffectObservation.Effect.unknown, .ambiguous])
    func overlappingEffectWarningsDefeatOldAbsence(_ inspect: Bool, _ effect: EffectObservation.Effect) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try f.exclude(f.claim(), stream: .ended)
        let next = try f.claim()
        let page = try first.report(.excluded, closed: true)
        let absence = try first.proof(.absent, .clear)
        let warning = try first.proof(effect, inspect ? .isolated : .clear)
        let read: @Sendable (EffectObservation) throws -> Records = { proof in
            if inspect {
                return try self.inspection(f, returning: page) { proof }.reconcile(first.id)
            }
            let state = try f.records
            let input = state.dispatch.observation(for: state.dispatch.attempts[0], proof: proof)
            return try f.portfolio.observe(first.id, input, request: UUID(), time: 103)
        }
        let firstHold = try read(warning)
        #expect(try !Self.reachesInitiation(f, next))
        let clear = try read(absence)
        #expect(try Self.reachesInitiation(f, next))
        let repeated = try read(warning)
        #expect(firstHold.revision < clear.revision && clear.revision < repeated.revision)
        #expect(firstHold.dispatch.attempts == repeated.dispatch.attempts)
        #expect(try !Self.reachesInitiation(f, next))
        let overlap = inspection(f, returning: page) {
            let withheld = try read(absence)
            #expect(withheld.dispatch.proofHolds == repeated.dispatch.proofHolds)
            #expect(try !Self.reachesInitiation(f, next))
            let same = try read(warning)
            #expect(same.dispatch.proofHolds == repeated.dispatch.proofHolds)
            return absence
        }
        let held = try overlap.reconcile(first.id)
        #expect(held.dispatch.proofHolds == repeated.dispatch.proofHolds)
        #expect(try !Self.reachesInitiation(f, next))
        _ = try read(absence)
        try #require(try Self.reachesInitiation(f, next))
        let older = inspection(f, returning: page) {
            _ = try read(warning)
            #expect(try !Self.reachesInitiation(f, next))
            return absence
        }
        let last = try older.reconcile(first.id)
        #expect(last.dispatch.proofHolds[first.id]?.proof == warning)
        #expect(try !Self.reachesInitiation(f, next))
        _ = try read(absence)
        #expect(try Self.reachesInitiation(f, next))
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: ["renew", "replace", "successor", "retry"])
    func pendingEffectDisputeGuardsTheAuthorityDecision(_ change: String) throws {
        var setup = try AdmissionFixture()
        let first: Attempt
        let proposal: Proposal
        let check: EffectObservation
        if change == "retry" {
            let accepted = try setup.ambiguousAttempt()
            first = try #require(try setup.records.dispatch.latest(accepted.operation))
            proposal = try setup.prepare(.authorizeRetry(setup.retry(first, until: 160))).decide()
            check = try first.proof(.absent, .clear)
        } else {
            try setup.admit()
            let original = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 256)
            let changed = ScratchScope(run: original.run, resource: UUID(), maximumBytes: 256)
            let assignment = try setup.explicitPermission(until: 110, scratch: original)
            try #require(setup.controlled(.authorizeAssignment(assignment), scope: original).kind == .committed)
            first = try setup.exclude(setup.claim())
            setup.time = 111
            let other = try setup.explicitPermission(until: 140, scratch: changed)
            let replacement = Change.replaceAssignment(Replacement(predecessor: first.operation, permission: other))
            if change == "successor" {
                try #require(setup.controlled(replacement, scope: changed).kind == .committed)
                setup.time = 141
            }
            let scope = change == "renew" ? original : changed
            let grant = try setup.explicitPermission(until: 200, scratch: scope)
            var prepared = try setup.prepare(change == "replace" ? replacement : .authorizeAssignment(grant))
            prepared.permittedScratch = scope
            proposal = prepared.decide()
            check = try first.proof(.unknown, .clear)
        }
        try #require(proposal.retry != nil || proposal.use != nil)
        let f = setup
        let before = try f.records
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let attempts = OSAllocatedUnfairLock(initialState: [Bool]())
        let read = poll(f, now: {
            if calls.withLock({ $0 += 1; return $0 }) == 2 {
                do {
                    _ = try f.portfolio.commit(proposal, now: { f.time })
                    attempts.withLock { $0.append(false) }
                } catch DuskError.storage { attempts.withLock { $0.append(true) } }
                  catch { attempts.withLock { $0.append(false) } }
            }
            return f.time
        }, receive: { throw DuskError.incompatible }, check: { check })
        let after = try read.reconcile(first.id)
        #expect(attempts.withLock { $0 } == [true])
        #expect(before.intents == after.intents && before.dispatch.retries == after.dispatch.retries)
        #expect(after.dispatch.renewals == before.dispatch.renewals && after.authorityRevision == before.authorityRevision)
        #expect(try after.nextClaim(at: f.time, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
    }

    @Test(.serialized, arguments: ["same", "replacement", "claimedReplacement"])
    func effectWarningFollowsTheOperationWithoutTakingItsCheckout(_ sample: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        let first: Attempt
        if sample == "same" {
            try f.submit(f.assignment())
            first = try f.exclude(f.claim())
        } else {
            let a = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 256)
            let b = ScratchScope(run: a.run, resource: UUID(), maximumBytes: 256)
            let initial = try f.explicitPermission(until: 150, scratch: a)
            try #require(f.controlled(.authorizeAssignment(initial), scope: a).kind == .committed)
            first = try f.exclude(f.claim())
            let grant = try f.explicitPermission(until: 180, scratch: b)
            let replacement = Replacement(predecessor: first.operation, permission: grant)
            try #require(f.controlled(.replaceAssignment(replacement), scope: b).kind == .committed)
        }
        let other = try f.assignAnotherReview()
        let records = try f.records
        let plan = try #require(try records.nextClaim(at: 101, id: UUID(), capacity: 1, supports: { $0.operation != other }))
        let claimed = sample == "claimedReplacement"
        if claimed {
            _ = try f.portfolio.claim(plan, capacity: 1, supports: { $0.operation != other }, request: UUID(), now: { 101 })
            try #require(try Self.reachesInitiation(f, plan.attempt))
        }
        let warning = try first.proof(.unknown, .clear)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let scan = poll(f, now: {
            if calls.withLock({ $0 += 1; return $0 }) == 2 {
                do {
                    if claimed {
                        #expect(try !Self.reachesInitiation(f, plan.attempt))
                    } else {
                        do {
                            _ = try f.portfolio.claim(plan, capacity: 1, supports: { $0.operation != other },
                                                      request: UUID(), now: { 103 })
                            Issue.record("Claim crossed a disputed predecessor")
                        } catch DuskError.held {} catch DuskError.stale {}
                        let gate = f.portfolio.handoff
                        let blocked = try #require(gate.blockedStarts)
                        let free = try #require(try records.nextClaim(at: 103, id: UUID(), capacity: 1, excluding: blocked,
                                                                  avoiding: gate.pendingWriters, supports: { _ in true }))
                        try #require(free.attempt.operation == other && gate.pendingWriters.isEmpty)
                        _ = try f.portfolio.claim(free, capacity: 1, supports: { _ in true }, request: UUID(), now: { 103 })
                    }
                } catch { Issue.record(error) }
            }
            return 103
        }, receive: { throw DuskError.incompatible }, check: { warning })
        let saved = try scan.reconcile(first.id)
        #expect(calls.withLock { $0 } >= 2)
        #expect(saved.dispatch.proofHolds[first.id]?.proof == warning)
        if claimed { #expect(try !Self.reachesInitiation(f, plan.attempt)) }
        else { #expect(saved.dispatch.attempts.last?.operation == other) }
    }
}

extension DispatchJourney {
    @Test func confirmedEffectAfterRetryClaimKeepsItsReceiptOnRecovery() throws {
        let f = try AdmissionFixture()
        let prior = try f.ambiguousAttempt()
        try #require(f.submit(.authorizeRetry(f.retry(prior, until: 160))).kind == .committed)
        let retry = try f.claim()
        let proof = try prior.proof(.verified, .clear)
        let lost = DispatchObserver { point, _, _ in
            if point == .received { throw DuskError.uncertain }
        }
        let returned = OSAllocatedUnfairLock(initialState: false)
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let scan = poll(f, observer: lost, now: {
            if !returned.withLock({ $0 }) { return 103 }
            if calls.withLock({ $0 += 1; return $0 }) == 1 {
                #expect(throws: DuskError.held) {
                    try f.portfolio.initiate(retry, request: UUID(), now: { 117 }) { throw DuskError.unavailable }
                }
            }
            return 117
        }, receive: { throw DuskError.incompatible }, check: {
            returned.withLock { $0 = true }
            return proof
        })
        #expect(throws: DuskError.uncertain) { try scan.reconcile(prior.id) }
        let queued = try #require(f.portfolio.handoff.pendingObservations.first)
        try #require(queued.didCommit && queued.input.proof == proof)
        let saved = try f.records
        #expect(saved.dispatch.attempts[0].verifiedAt == 117 && saved.dispatch.latest(prior.operation) == retry)
        #expect(try f.environment.scan() == saved)
        #expect(try f.environment.scan() == saved)
        #expect(f.portfolio.handoff.available && f.portfolio.handoff.pendingObservations.isEmpty)
        #expect(try !Self.reachesInitiation(f, retry))
    }
}

extension DispatchJourney {
    /// Check the receiver's encoded start request before saving an assignment that cannot fit it.
    @Test(.serialized, arguments: [1_000, 140_000])
    func assignmentChecksTheSerializedStartBeforeClaimingWork(_ evidenceBytes: Int) throws {
        let f = try AdmissionFixture.scripted()
        try f.register()
        try f.select()

        let evidence = String(repeating: "e", count: evidenceBytes)
        let selection = try f.selection
        let agreement = Agreement(
            objective: "Review the assigned target", exclusions: ["No changes"],
            criteria: ["Record the requested evidence"], evidence: [evidence],
            decisions: ["Read-only"], unresolvedDecisions: [], responsible: AdmissionFixture.owner)
        let admissionScope = AdmissionScope(
            selection: selection.id, revision: selection.revision, head: selection.target.head.commit,
            agreement: agreement)
        let admissionPermission = try Permission(
            expected: f.expected, scope: admissionScope, validUntil: 500, useLimit: 1)
        #expect(try Wire.encode(admissionPermission).count < Wire.inputLimit)

        let admissionGrant = UUID()
        #expect(try f.submit(.authorizeAdmission(admissionPermission), newID: admissionGrant).kind == .committed)
        let admission = try Admission(
            expected: f.expected, selection: selection.id, revision: selection.revision, grant: admissionGrant)
        #expect(try f.submit(.admit(admission)).kind == .committed)

        let change = try f.assignment(evidence: [evidence])
        guard case .authorizeAssignment(let assignmentPermission) = change else {
            Issue.record("The fixture did not create an assignment permission.")
            return
        }
        #expect(try Wire.encode(assignmentPermission).count < Wire.inputLimit)

        let assignmentID = UUID()
        let prepared = try f.prepare(change, newID: assignmentID)
        let task = try prepared.current.task(assignmentPermission.scope.task)
        let currentSelection = try prepared.current.selection(task.selection)
        let predictedOrder = WorkOrder(
            history: prepared.current.history, operation: prepared.operation, attempt: assignmentID,
            assignment: assignmentID, permission: assignmentID, validUntil: assignmentPermission.validUntil,
            project: currentSelection.project, host: task.target.checkout.host, target: task.target,
            scope: assignmentPermission.scope, agreement: task.agreement,
            agreementRevision: task.agreementRevision, taskRevision: task.revision,
            selectionRevision: currentSelection.revision, settingsRevision: prepared.current.settingsRevision,
            authorityRevision: prepared.current.authorityRevision + 1,
            routing: task.effectiveSettings.routing, predecessor: nil, retryRevision: nil)
        let predictedStart = try Wire.encode(ReceiverRequest(.start, for: predictedOrder))
        let beforeAssignment = try f.records
        guard case .recorded(let reply, _) = try f.environment.persist(prepared.decide()) else {
            throw DuskError.stale
        }

        if evidenceBytes == 140_000 {
            #expect(predictedStart.count > Wire.inputLimit)
            let projected = DispatchPlan(
                source: beforeAssignment.revision,
                attempt: Attempt(order: predictedOrder, claimedAt: f.time, slot: 0))
            #expect(throws: DuskError.startEnvelopeTooLarge) { _ = try Peer().effects(f).start(projected) }
            if reply.kind == .committed {
                let facts = try f.records
                let plan = try #require(try facts.nextClaim(
                    at: f.time, id: assignmentID, capacity: 1, supports: { _ in true }))
                #expect(plan.attempt.order == predictedOrder)
                let peer = Peer()
                do {
                    _ = try peer.effects(f).start(plan)
                    Issue.record("An oversized start request reached the peer.")
                } catch DuskError.startEnvelopeTooLarge {
                    let unclaimed = try f.records
                    #expect(unclaimed.dispatch.latest(plan.attempt.operation) == nil)
                    #expect(unclaimed.dispatch.reservations.isEmpty)
                } catch DuskError.invalidInput {
                    let claimed = try f.records
                    #expect(claimed.dispatch.latest(plan.attempt.operation)?.id == plan.attempt.id)
                    #expect(!claimed.dispatch.reservations.isEmpty)
                } catch {
                    Issue.record("The start failed for an unexpected reason: \(error)")
                }
            }
            #expect(reply.kind == .refused)
            #expect(reply.message == DuskError.startEnvelopeTooLarge.rawValue)
            let after = try f.records
            #expect(after.intents == beforeAssignment.intents)
            #expect(after.uses == beforeAssignment.uses)
            #expect(after.dispatch.attempts == beforeAssignment.dispatch.attempts)
            #expect(after.dispatch.reservations == beforeAssignment.dispatch.reservations)
        } else {
            #expect(reply.kind == .committed)
            #expect(predictedStart.count <= Wire.inputLimit)
            let facts = try f.records
            let plan = try #require(try facts.nextClaim(
                at: f.time, id: assignmentID, capacity: 1, supports: { _ in true }))
            #expect(plan.attempt.order == predictedOrder)
            let peer = Peer()
            _ = try peer.effects(f).start(plan)
            #expect(peer.requests.withLock { $0.map(\.action) } == [.start])
        }
    }
}

extension DispatchJourney {
    private func recoveryAgreement(_ evidence: String) -> Agreement {
        Agreement(
            objective: "Review the assigned target", exclusions: ["No changes"],
            criteria: ["Record the requested evidence"], evidence: [evidence],
            decisions: ["Read-only"], unresolvedDecisions: [], responsible: AdmissionFixture.owner)
    }

    private func recoveryTemplate(
        _ agreement: Agreement, fixture: AdmissionFixture, selection: Selection
    ) throws -> WorkOrder {
        let records = try fixture.records
        let scope = AssignmentScope(
            task: UUID(), revision: 1, head: selection.target.head.commit,
            recipient: agreement.responsible, responsibility: .readOnlyReview,
            evidence: agreement.evidence)
        return WorkOrder(
            history: fixture.fixture.reference.history, operation: UUID(), attempt: UUID(),
            assignment: UUID(), permission: UUID(), validUntil: 500, project: selection.project,
            host: selection.target.checkout.host, target: selection.target, scope: scope, agreement: agreement,
            agreementRevision: 1, taskRevision: 1, selectionRevision: selection.revision,
            settingsRevision: records.settingsRevision, authorityRevision: records.authorityRevision,
            routing: try records.project(selection.project).routing, predecessor: nil, retryRevision: nil)
    }

    private func admitRecoveryTask(
        _ fixture: AdmissionFixture, selection: Selection, agreement: Agreement
    ) throws -> ReviewTask {
        let scope = AdmissionScope(
            selection: selection.id, revision: selection.revision, head: selection.target.head.commit,
            agreement: agreement)
        let permission = try Permission(
            expected: fixture.expected, scope: scope, validUntil: 500, useLimit: 1)
        let grant = UUID()
        #expect(try fixture.submit(.authorizeAdmission(permission), newID: grant).kind == .committed)
        let admission = try Admission(
            expected: fixture.expected, selection: selection.id, revision: selection.revision, grant: grant)
        #expect(try fixture.submit(.admit(admission)).kind == .committed)
        return try #require(fixture.records.tasks.first { $0.selection == selection.id })
    }

    private func admitRecoveryTask(
        _ fixture: AdmissionFixture, number: Int, priority: Int, agreement: Agreement
    ) throws -> ReviewTask {
        let candidate = Candidate(
            item: AdmissionFixture.name + "#\(number)", requirements: [], priority: priority)
        let choice = try Choice(expected: fixture.expected, project: "review", candidate: candidate)
        #expect(try fixture.submit(.select(choice)).kind == .committed)
        let selection = try #require(fixture.records.selections.last)
        return try admitRecoveryTask(fixture, selection: selection, agreement: agreement)
    }

    private func recoveryAssignmentPermission(
        _ fixture: AdmissionFixture, task: ReviewTask
    ) throws -> Permission<AssignmentScope> {
        let scope = AssignmentScope(
            task: task.id, revision: task.revision, head: task.target.head.commit,
            recipient: task.agreement.responsible, responsibility: .readOnlyReview,
            evidence: task.agreement.evidence)
        return try Permission(expected: fixture.expected, scope: scope, validUntil: 500, useLimit: 1)
    }

    @Test
    func assignmentChecksMaximumRecoveryHeadroom() throws {
        let fixture = try AdmissionFixture.scripted()
        try fixture.register()
        try fixture.select(Candidate(item: AdmissionFixture.name + "#7", requirements: [], priority: 2))
        let firstSelection = try fixture.selection

        let smallest = try recoveryTemplate(recoveryAgreement("e"), fixture: fixture, selection: firstSelection)
        let smallestSize = try smallest.maximumRecoveryStartEnvelopeSize()
        #expect(smallestSize < Wire.inputLimit)
        let fittingEvidenceBytes = 1 + (Wire.inputLimit - smallestSize) / 2
        let fittingAgreement = recoveryAgreement(String(repeating: "e", count: fittingEvidenceBytes))
        let oversizedAgreement = recoveryAgreement(String(repeating: "e", count: fittingEvidenceBytes + 1))
        let fittingTemplate = try recoveryTemplate(fittingAgreement, fixture: fixture, selection: firstSelection)
        let oversizedTemplate = try recoveryTemplate(oversizedAgreement, fixture: fixture, selection: firstSelection)
        #expect(try fittingTemplate.maximumRecoveryStartEnvelopeSize() <= Wire.inputLimit)
        #expect(try oversizedTemplate.maximumRecoveryStartEnvelopeSize() > Wire.inputLimit)

        let oversizedTask = try admitRecoveryTask(fixture, selection: firstSelection, agreement: oversizedAgreement)
        let oversizedPermission = try recoveryAssignmentPermission(fixture, task: oversizedTask)
        #expect(try Wire.encode(oversizedPermission).count < Wire.inputLimit)
        let oversizedChange = Change.authorizeAssignment(oversizedPermission)
        let oversizedGrantID = UUID()
        let prepared = try fixture.prepare(oversizedChange, newID: oversizedGrantID)
        let legacyGrant = Grant(
            id: oversizedGrantID, project: firstSelection.project, issuer: prepared.current.owner,
            issuedAt: fixture.time, expected: oversizedPermission.expected, validUntil: oversizedPermission.validUntil,
            useLimit: oversizedPermission.useLimit, scope: .assignment(oversizedPermission.scope), revokedAt: nil)
        let legacyIntent = Intent(
            operation: prepared.operation, permission: oversizedGrantID, scope: oversizedPermission.scope,
            target: oversizedTask.target, agreementRevision: oversizedTask.agreementRevision,
            preparedAt: fixture.time, delivery: .unsent)
        let formerlyAdmissibleOrder = prepared.current.startOrder(
            for: legacyIntent, grant: legacyGrant, scope: oversizedPermission.scope, choice: firstSelection,
            task: oversizedTask, attempt: oversizedGrantID, authorityRevision: prepared.current.authorityRevision + 1)
        #expect(try Wire.encode(ReceiverRequest(.start, for: formerlyAdmissibleOrder)).count <= Wire.inputLimit)
        #expect(try formerlyAdmissibleOrder.maximumRecoveryStartEnvelopeSize() > Wire.inputLimit)

        let beforeRefusal = try fixture.records
        guard case .recorded(let refusal, _) = try fixture.environment.persist(prepared.decide()) else {
            throw DuskError.stale
        }
        #expect(refusal.kind == .refused)
        #expect(refusal.message == DuskError.startEnvelopeTooLarge.rawValue)
        let afterRefusal = try fixture.records
        #expect(afterRefusal.intents == beforeRefusal.intents)
        #expect(afterRefusal.uses == beforeRefusal.uses)
        #expect(afterRefusal.grants == beforeRefusal.grants)

        let middleTask = try admitRecoveryTask(
            fixture, number: 8, priority: 1, agreement: AdmissionFixture.agreement)
        let middlePermission = try recoveryAssignmentPermission(fixture, task: middleTask)
        #expect(try fixture.submit(.authorizeAssignment(middlePermission)).kind == .committed)
        let middleOperation = try #require(fixture.records.currentIntent(for: middleTask.id)).operation

        let fittingTask = try admitRecoveryTask(fixture, number: 9, priority: 0, agreement: fittingAgreement)
        let fittingPermission = try recoveryAssignmentPermission(fixture, task: fittingTask)
        let fittingOperation = UUID()
        let fittingPrepared = try fixture.prepare(.authorizeAssignment(fittingPermission), newID: fittingOperation)
        let fittingIntent = Intent(
            operation: fittingPrepared.operation, permission: fittingOperation, scope: fittingPermission.scope,
            target: fittingTask.target, agreementRevision: fittingTask.agreementRevision,
            preparedAt: fixture.time, delivery: .unsent)
        let fittingGrant = Grant(
            id: fittingOperation, project: fittingTask.effectiveSettings.id, issuer: fittingPrepared.current.owner,
            issuedAt: fixture.time, expected: fittingPermission.expected, validUntil: fittingPermission.validUntil,
            useLimit: fittingPermission.useLimit, scope: .assignment(fittingPermission.scope), revokedAt: nil)
        let fittingOrder = fittingPrepared.current.startOrder(
            for: fittingIntent, grant: fittingGrant, scope: fittingPermission.scope,
            choice: try fittingPrepared.current.selection(fittingTask.selection), task: fittingTask,
            attempt: fittingOperation, authorityRevision: fittingPrepared.current.authorityRevision + 1)
        #expect(try fittingOrder.maximumRecoveryStartEnvelopeSize() <= Wire.inputLimit)
        guard case .recorded(let accepted, _) = try fixture.environment.persist(fittingPrepared.decide()) else {
            throw DuskError.stale
        }
        #expect(accepted.kind == .committed)
        let fittingIntentID = try #require(fixture.records.currentIntent(for: fittingTask.id)).operation

        // Seed the persisted row shape that the former exact-size check admitted.
        // Bind it to the fixture's current revisions so headroom is the reason it is skipped.
        let queuedPermission = try recoveryAssignmentPermission(fixture, task: oversizedTask)
        let queuedGrantID = UUID()
        let queuedPrepared = try fixture.prepare(.authorizeAssignment(queuedPermission), newID: queuedGrantID)
        let queuedGrant = Grant(
            id: queuedGrantID, project: oversizedTask.effectiveSettings.id, issuer: queuedPrepared.current.owner,
            issuedAt: fixture.time, expected: queuedPermission.expected, validUntil: queuedPermission.validUntil,
            useLimit: queuedPermission.useLimit, scope: .assignment(queuedPermission.scope), revokedAt: nil)
        let queuedIntent = Intent(
            operation: queuedPrepared.operation, permission: queuedGrantID, scope: queuedPermission.scope,
            target: oversizedTask.target, agreementRevision: oversizedTask.agreementRevision,
            preparedAt: fixture.time, delivery: .unsent)
        let queuedOrder = queuedPrepared.current.startOrder(
            for: queuedIntent, grant: queuedGrant, scope: queuedPermission.scope,
            choice: try queuedPrepared.current.selection(oversizedTask.selection), task: oversizedTask,
            attempt: queuedGrantID, authorityRevision: queuedPrepared.current.authorityRevision + 1)
        #expect(try Wire.encode(ReceiverRequest(.start, for: queuedOrder)).count <= Wire.inputLimit)
        #expect(try queuedOrder.maximumRecoveryStartEnvelopeSize() > Wire.inputLimit)
        let queuedUse = GrantUse(grant: queuedGrantID, operation: queuedIntent.operation, at: fixture.time)
        try fixture.portfolio.database.write { db in
            try db.execute(sql: "INSERT INTO grants VALUES (?, ?, ?)", arguments: [
                queuedGrant.id.uuidString, queuedGrant.project, try Wire.encode(queuedGrant)])
            try db.execute(sql: "INSERT INTO grantUses VALUES (?, ?, ?)", arguments: [
                queuedUse.grant.uuidString, queuedUse.operation.uuidString, try Wire.encode(queuedUse)])
            try db.execute(sql: "INSERT INTO outbox VALUES (?, ?, ?, ?)", arguments: [
                queuedIntent.operation.uuidString, queuedIntent.scope.task.uuidString,
                queuedIntent.permission.uuidString, try Wire.encode(queuedIntent)])
            try db.execute(sql: "INSERT INTO operations(operation, task, eligibleSince) VALUES (?, ?, ?)",
                           arguments: [queuedIntent.operation.uuidString, queuedIntent.scope.task.uuidString,
                                       fixture.time])
        }
        let legacy = try fixture.records
        #expect(legacy.dispatchAllowed(queuedIntent.operation, at: fixture.time))
        #expect(legacy.dispatch.canStart(queuedIntent.operation, at: fixture.time))
        #expect(try OperationInspection(legacy, operation: queuedIntent.operation, at: fixture.time).eligible == false)
        #expect(try OperationInspection(legacy, operation: middleOperation, at: fixture.time).eligible)
        let planned = try legacy.nextClaim(at: fixture.time, id: UUID(), capacity: 1, supports: { _ in true })
        let plan = try #require(planned)
        #expect(plan.attempt.operation == middleOperation)
        #expect(plan.attempt.operation != fittingIntentID)
        #expect(legacy.uses.filter { $0.grant == queuedGrantID } == [queuedUse])
        #expect(!legacy.dispatch.attempts.contains { $0.operation == queuedIntent.operation })
        #expect(legacy.dispatch.attempts.isEmpty)
        #expect(legacy.dispatch.reservations.isEmpty)
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: [EffectObservation.Effect.absent, .ambiguous, .unknown, .partial, .verified, .duplicate],
          [EffectObservation.Writers.clear, .isolated])
    func onlyAbsenceKeepsAnExcludedPredecessorEligible(_ effect: EffectObservation.Effect,
                                                        _ writers: EffectObservation.Writers) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let first = try f.exclude(f.claim())
        let next = try f.claim()
        let proof = try first.proof(effect, writers)
        let clocks = OSAllocatedUnfairLock(initialState: 0)
        let observed = OSAllocatedUnfairLock(initialState: [Bool]())
        let check = poll(f, now: {
            if clocks.withLock({ $0 += 1; return $0 }) == 2 {
                do {
                    let entered = try Self.reachesInitiation(f, next)
                    observed.withLock { $0.append(entered) }
                } catch { Issue.record(error) }
            }
            return 118
        }, receive: { try first.report(.excluded, closed: true) }, check: { proof })
        let saved = try check.reconcile(first.id)
        #expect(observed.withLock { $0 } == [effect == .absent])
        #expect(try Self.reachesInitiation(f, next) == (effect == .absent))
        #expect(saved.dispatch.disputedWriterKeys.isEmpty)
        let current = saved.dispatch.attempts[0]
        let fresh = saved.dispatch.observation(for: current, proof: try first.proof(.absent, .clear))
        let final = try f.portfolio.observe(first.id, fresh, request: UUID(), time: 119)
        let irreversible = [.verified, .duplicate, .partial].contains(effect)
        #expect(try Self.reachesInitiation(f, next, at: 119) == !irreversible)
        #expect(final.dispatch.reservations == saved.dispatch.reservations)
    }
}

extension DispatchJourney {
    @Test func fillingAnEventGapCannotRestoreDisputedRetryEvidence() throws {
        let file: Fixture
        let saved: Records
        let first: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            first = try f.claim()
            let report = try first.report(terminal: .succeeded, closed: true, sequence: 1)
            let initial = try AttemptObservation(report: report, proof: first.proof(.ambiguous, .clear))
            let before = try f.portfolio.observe(first.id, initial, request: UUID(), time: 101)
            try #require(before.dispatch.attempts[0].hasGap && before.dispatch.attempts[0].cleared)
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .acceptance, reference: "accepted")
            let filled = try first.report(terminal: .succeeded, closed: true, sequence: 1, events: [event])
            let warning = try first.proof(.absent, .clear)
            let check = poll(f, receive: {
                try Self.setCurrent(true, for: first, in: f)
                return filled
            }, check: {
                try Self.setCurrent(false, for: first, in: f)
                return warning
            })
            _ = try check.reconcile(first.id)
            saved = try f.environment.scan()
            #expect(saved.dispatch.attempts[0].acknowledged == 1)
            #expect(saved.dispatch.proofHolds[first.id]?.proof == warning)
            #expect(saved.dispatch.retryBases(first.operation).isEmpty)
            #expect(try f.prepare(.authorizeRetry(f.retry(first, until: 150))).decide().retry == nil)
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        #expect(try f.records == saved)
        let current = try f.records
        let fresh = current.dispatch.observation(for: current.dispatch.attempts[0], proof: try first.proof(.ambiguous, .clear))
        _ = try f.portfolio.observe(first.id, fresh, request: UUID(), time: 110)
        #expect(try f.submit(.authorizeRetry(f.retry(first, until: 150))).kind == .committed)
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: ["inspectionFirst", "retryFirst", "sameTick", "excluded", "offline",
                                   "claimed", "rollback", "lostReply", "strongerHold"])
    func retryEffectCannotEraseACompetingWriterWarning(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        let shared: UUID
        let independent: UUID
        let warning: EffectObservation
        do {
            var owner = try AdmissionFixture()
            let accepted = try owner.ambiguousAttempt()
            let project = try owner.registerOtherCheckout()
            owner.time = 102
            var f = owner
            try #require(f.submit(.authorizeRetry(f.retry(accepted, until: 160))).kind == .committed)
            let retry = try f.claim()
            try #require(retry.possiblyDuplicated && retry.order.predecessor == accepted.id)
            shared = try f.assignAnotherReview(priority: 10)
            independent = try f.assignAnotherReview(project: project)
            let snapshot = try f.records
            let first = snapshot.dispatch.attempts[0]
            try #require(first.mayRetry && snapshot.allowsHandoff(retry, at: 103))
            let gate = f.portfolio.handoff
            let poll = UUID(), check = UUID()
            try gate.beginCheck(first.order, request: poll)
            try gate.beginCheck(first.order, request: check)
            let key = try first.order.identity
            let changed = EffectObservation(key: key, effect: .unknown, writers: .clear,
                                            reference: "retry check", targetMatches: true)
            let effect: EffectObservation.Effect = switch sample {
            case "offline": .partial
            case "claimed": .ambiguous
            case "rollback": .duplicate
            case "sameTick": .absent
            case "strongerHold": .unknown
            default: .verified
            }
            let writers: EffectObservation.Writers = sample == "retryFirst" || sample == "strongerHold" ? .unknown : .present
            warning = EffectObservation(key: key, effect: effect, writers: writers, reference: "ordinary inspection",
                                        targetMatches: true)
            var input = snapshot.dispatch.observation(for: first, proof: warning)
            input.receiverPrior = first
            input.proofTime = sample == "sameTick" || sample == "inspectionFirst" ? 104 : 105
            if sample == "offline" {
                input.contact = .unavailable
            } else {
                input.report = try first.report(terminal: .succeeded, closed: true)
                input.reportedThrough = first.acknowledged
                input.proofRequest = UUID()
            }
            func updateEffect() throws {
                defer { gate.endCheck(check) }
                gate.checked(changed, for: first, request: check)
                let result = try f.portfolio.observe(first.id, snapshot.dispatch.observation(for: first, proof: changed),
                                                     request: check, time: 104)
                if sample != "inspectionFirst" { #expect(result.dispatch.attempts[0].observer == changed) }
            }
            if sample != "inspectionFirst" { try updateEffect() }
            let excluded = ["excluded", "claimed", "offline", "rollback", "lostReply"].contains(sample)
            f.time = 104
            if excluded {
                try f.exclude(retry, stream: .ended)
                if sample == "claimed" { try #require(f.claim().operation == shared) }
            }
            let stronger = try first.proof(.ambiguous, .present)
            if sample == "strongerHold" {
                let current = try f.records.dispatch
                let hold = current.observation(for: current.attempts[0], proof: stronger)
                try f.portfolio.observe(first.id, hold, request: UUID(), time: 104)
            }
            let before = try f.records
            gate.checked(warning, for: first, request: poll)
            #expect(gate.pendingWriters == Set(first.order.writerKeys))
            if let claim = before.dispatch.latest(shared) {
                #expect(try !Self.reachesInitiation(f, claim))
            } else if excluded {
                let plan = try f.plan(capacity: 2)
                try #require(plan.attempt.operation == shared)
                #expect(throws: DuskError.held) {
                    try f.portfolio.claim(plan, capacity: 2, supports: { _ in true }, request: UUID(), now: { 105 })
                }
            }
            let observer = DispatchObserver { point, _, _ in
                if sample == "lostReply" && point == .received { throw DuskError.uncertain }
            }
            if sample == "rollback" {
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            }
            do {
                try f.portfolio.observe(first.id, input, request: poll, time: 104, observer: observer)
                #expect(sample != "rollback" && sample != "lostReply")
            } catch is DatabaseError where sample == "rollback" {
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                #expect(try f.records == before)
            } catch DuskError.uncertain where sample == "lostReply" {}
            gate.endCheck(poll)
            if sample == "rollback" || sample == "lostReply" {
                let pending = try #require(gate.pendingObservations.first)
                #expect(pending.request == poll && pending.input == input && !gate.available)
                #expect(pending.didCommit == (sample == "lostReply"))
            }
            if sample == "inspectionFirst" { try updateEffect() }
            f.time = 106
            let recovered = try f.environment.scan()
            #expect(try f.environment.scan() == recovered)
            #expect(gate.available && gate.pendingObservations.isEmpty && gate.pendingWriters.isEmpty)
            #expect(recovered.dispatch.reservations == before.dispatch.reservations)
            if !excluded { try f.exclude(retry, stream: .ended) }
            saved = try f.records
            let ledger = saved.dispatch
            #expect(ledger.retries[first.id]?.consumedBy == retry.id)
            #expect(ledger.proofHolds[first.id]?.proof == (sample == "strongerHold" ? stronger : warning))
            #expect(ledger.disputedWriterKeys == Set(first.order.writerKeys))
            #expect(ledger.needsInspection(ledger.attempts[0]))
            #expect(try saved.nextClaim(at: 110, id: UUID(), capacity: 2, supports: { $0.operation == shared }) == nil)
            if effect == .verified || effect == .duplicate {
                #expect(ledger.attempts[0].independentEffect == warning)
                #expect(ledger.attempts[0].independentEffectAt == input.proofTime)
            }
            if effect == .partial { #expect(ledger.attempts[0].partialEffect == warning) }
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        try #require(try f.records == saved)
        let first = saved.dispatch.attempts[0]
        #expect(saved.dispatch.disputedWriterKeys == Set(first.order.writerKeys))
        if let claim = saved.dispatch.latest(shared) { #expect(try !Self.reachesInitiation(f, claim)) }
        let plan = try #require(try saved.nextClaim(at: 112, id: UUID(), capacity: 2, supports: { $0.operation == independent }))
        let other = try f.portfolio.claim(plan, capacity: 2, supports: { $0.operation == independent }, request: UUID(), now: { 112 })
        #expect(try Self.reachesInitiation(f, plan.attempt))
        let clearance = try other.dispatch.observation(for: first, proof: first.proof(.verified, .isolated))
        let fresh = try f.portfolio.observe(first.id, clearance, request: UUID(), time: 115)
        #expect(fresh.dispatch.proofHolds.isEmpty && fresh.dispatch.reservations == other.dispatch.reservations)
        #expect(fresh.dispatch.retries == saved.dispatch.retries)
        if let claim = saved.dispatch.latest(shared) {
            #expect(try Self.reachesInitiation(f, claim))
        } else {
            let next = try fresh.nextClaim(at: 118, id: UUID(), capacity: 2, supports: { _ in true })
            #expect(next?.attempt.operation == shared)
        }
    }

    @Test func inspectionReturnsAfterRetryExclusion() throws {
        let f = try AdmissionFixture()
        let first = try f.ambiguousAttempt()
        try #require(f.submit(.authorizeRetry(f.retry(first, until: 160))).kind == .committed)
        let plan = try f.plan()
        let peer = Peer()
        let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                     connect: peer.client.connect) { order in
            if order == first.order { return try first.proof(.unknown, .clear) }
            return try peer.client.observe(order)
        }
        let retry = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                    now: { 104 }, uuid: UUIDGenerator { UUID() })
        let completed = OSAllocatedUnfairLock<Result<Records, Error>?>(initialState: nil)
        let warning = try first.proof(.verified, .present)
        let check = poll(f, now: { completed.withLock { $0 == nil ? 103 : 107 } }, receive: {
            try first.report(terminal: .succeeded, closed: true)
        }, check: {
            let result = Result { try retry.start(plan) }
            completed.withLock { $0 = result }
            _ = try result.get()
            return warning
        })
        let saved = try check.reconcile(first.id)
        let excluded = try #require(completed.withLock { $0 }).get()
        #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude])
        #expect(excluded.dispatch.latest(first.operation)?.provenUnsent == true)
        #expect(excluded.dispatch.attempts[0].observer?.effect == .unknown)
        #expect(saved.dispatch.retries[first.id]?.consumedBy == plan.attempt.id)
        #expect(saved.dispatch.attempts[0].independentEffectAt == 107)
        #expect(saved.dispatch.proofHolds[first.id]?.proof == warning && saved.dispatch.reservations.isEmpty)
        try f.submit(.stop(StopOperation(operation: first.operation, attempt: plan.attempt.id)))
        #expect(try f.records.requiresControl(saved.dispatch.attempts[0]))
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: [EffectObservation.Effect.verified, .duplicate, .partial, .ambiguous, .absent, .unknown],
          [EffectObservation.Writers.present, .unknown])
    func competingWriterWarningsKeepControlOnTheOriginalAttempt(
        _ effect: EffectObservation.Effect, _ writers: EffectObservation.Writers
    ) throws {
        for ordinaryFirst in [false, true] {
            for reply in [false, true] {
                for peer in [EffectObservation.Writers.present, .unknown] {
                    try checkWriterWarnings(effect, writers, peer, ordinaryFirst: ordinaryFirst, reply: reply)
                }
            }
        }
    }

    private func checkWriterWarnings(
        _ effect: EffectObservation.Effect, _ writers: EffectObservation.Writers, _ peer: EffectObservation.Writers,
        ordinaryFirst: Bool, reply: Bool
    ) throws {
        let file: Fixture
        let saved: Records
        let shared: UUID
        let first: Attempt
        let expected: EffectObservation
        do {
            var f = try AdmissionFixture()
            let initial = try f.ambiguousAttempt()
            f.time = 102
            try #require(f.submit(.authorizeRetry(f.retry(initial, until: 160))).kind == .committed)
            let retry = try f.claim()
            shared = try f.assignAnotherReview()
            let ledger = try f.records.dispatch
            first = ledger.attempts[0]
            let check = try first.proof(.unknown, peer)
            let warning = try EffectObservation(key: first.order.identity, effect: effect, writers: writers,
                                                reference: "ordinary writer check", targetMatches: true)
            var ordinary = ledger.observation(for: first, proof: warning)
            ordinary.receiverPrior = first
            ordinary.proofTime = ordinaryFirst ? 103 : 105
            if reply {
                ordinary.report = try first.report(terminal: .succeeded, closed: true)
                ordinary.reportedThrough = first.acknowledged
                ordinary.proofRequest = UUID()
            } else {
                ordinary.contact = .unavailable
            }
            let poll = UUID(), preflight = UUID()
            let gate = f.portfolio.handoff
            try gate.beginCheck(first.order, request: poll)
            try gate.beginCheck(first.order, request: preflight)
            let order = ordinaryFirst ? [poll, preflight] : [preflight, poll]
            for id in order {
                let input = id == poll ? ordinary : ledger.observation(for: first, proof: check)
                gate.checked(id == poll ? warning : check, for: first, request: id)
                try f.portfolio.observe(first.id, input, request: id, time: id == poll ? 103 : 104)
                gate.endCheck(id)
            }
            let (earlier, later) = ordinaryFirst ? (warning, check) : (check, warning)
            expected = earlier.writers == .unknown && later.writers == .present ? later : earlier
            let held = try f.records.dispatch
            #expect(held.proofHolds[first.id]?.proof == expected)
            #expect(held.reservations == ledger.reservations && held.needsInspection(held.attempts[0]))
            if effect == .verified || effect == .duplicate {
                #expect(held.attempts[0].independentEffect == warning)
                #expect(held.attempts[0].independentEffectAt == ordinary.proofTime)
            }
            if effect == .partial { #expect(held.attempts[0].partialEffect == warning) }
            f.time = 106
            try f.exclude(retry, stream: .ended)
            try #require(f.submit(.stop(StopOperation(operation: first.operation))).kind == .committed)
            saved = try f.records
            #expect(saved.dispatch.retries[first.id]?.consumedBy == retry.id && saved.dispatch.reservations.isEmpty)
            #expect(saved.dispatch.proofHolds == held.proofHolds)
            #expect(saved.requiresControl(saved.dispatch.attempts[0]) == (expected.writers == .present))
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        let reopened = try f.records
        try #require(reopened == saved)
        let pending = try OperationInspection(reopened, operation: first.operation, at: 108).pendingControls
        #expect(pending == (expected.writers == .present ? [first.id] : []))
        #expect(try reopened.nextClaim(at: 108, id: UUID(), capacity: 2, supports: { _ in true }) == nil)
        let current = reopened.dispatch.attempts[0]
        var clear = try reopened.dispatch.observation(for: current, proof: current.proof(.verified, .clear))
        clear.controlPending = reopened.requiresControl(current)
        let fresh = try f.portfolio.observe(first.id, clear, request: UUID(), time: 109)
        #expect(fresh.dispatch.proofHolds.isEmpty && fresh.dispatch.retries == saved.dispatch.retries)
        #expect(try fresh.nextClaim(at: 110, id: UUID(), capacity: 2, supports: { _ in true })?.attempt.operation == shared)
    }

    @Test(arguments: [false, true])
    func discoveryControlsTheWriterReportedDuringRetry(_ supportsStop: Bool) async throws {
        let f = try AdmissionFixture()
        let first = try f.ambiguousAttempt()
        try #require(f.submit(.authorizeRetry(f.retry(first, until: 160))).kind == .committed)
        let plan = try f.plan()
        let page = try first.report(terminal: .succeeded, closed: true)
        let ordinary = inspection(f, returning: page) { try first.proof(.unknown, .unknown) }
        let presence = try first.proof(.ambiguous, .present)
        let peer = Peer()
        let client = ExecutionClient(capacity: 1, supports: peer.client.supports, permitsScratch: peer.client.permitsScratch,
                                     connect: peer.client.connect) { order in
            guard order == first.order else { return try peer.client.observe(order) }
            _ = try ordinary.reconcile(first.id)
            return presence
        }
        let retry = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                    now: { 103 }, uuid: UUIDGenerator { UUID() })
        let result = try retry.start(plan)
        #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude])
        #expect(result.dispatch.proofHolds[first.id]?.proof == presence)
        #expect(result.dispatch.retries[first.id]?.consumedBy == plan.attempt.id)
        try #require(f.submit(.stop(StopOperation(operation: first.operation))).kind == .committed)
        let stopped = try f.records
        let requests = OSAllocatedUnfairLock(initialState: [ReceiverRequest]())
        let control = ExecutionClient(capacity: 1, supports: client.supports, permitsScratch: client.permitsScratch,
                                      connect: { order in
            let features = ReceiverCapabilities.Feature.allCases.filter { supportsStop || $0 != .stop }
            let caps = ReceiverCapabilities(major: 1, host: order.host, features: features, responsibilities: [.readOnlyReview])
            return .init(capabilities: caps, initiate: { _ in Issue.record("Unexpected initiation") }) { bytes in
                let input = try Wire.decode(ReceiverRequest.self, from: bytes)
                try input.validate(caps, order: order)
                requests.withLock { $0.append(input) }
                return try Wire.encode(first.report(terminal: .succeeded, closed: true, stopped: input.action == .stop))
            }
        }, observe: { _ in presence })
        await Task { @MainActor in
            var state = Engine.State(committed: stopped)
            state.observing = [first.id]
            let store = Store(initialState: state) { Engine() } withDependencies: {
                f.install(in: &$0)
                $0.executionClient = control
                $0.uuid = UUIDGenerator { UUID() }
            }
            await store.send(.discover).finish()
        }.value
        let key = try first.order.identity
        #expect(requests.withLock { $0.map(\.key) } == [key])
        #expect(requests.withLock { $0.map(\.action) } == (supportsStop ? [.stop] : [.inspect]))
        let final = try f.records
        #expect(final.dispatch.attempts[0].controlDelivered == supportsStop)
        #expect(final.requiresControl(final.dispatch.attempts[0]) == !supportsStop)
    }

    @Test(.serialized, arguments: ["direct", "rollback", "lostReply", "missing"])
    func aCompetingPresenceSurvivesRecovery(_ write: String) throws {
        let file: Fixture
        let held: Records
        let first: Attempt
        let shared: Attempt
        let presence: EffectObservation
        do {
            var setup = try AdmissionFixture()
            first = try setup.ambiguousAttempt()
            let project = try setup.registerOtherCheckout()
            let f = setup
            _ = try f.assignAnotherReview(priority: 10)
            shared = try f.claim()
            let other = try f.assignAnotherReview(project: project)
            let before = try f.records
            let page = try first.report(terminal: .succeeded, closed: true)
            let unknown = try first.proof(.unknown, .unknown)
            presence = try first.proof(.verified, .present)
            let observer = DispatchObserver { point, _, _ in
                if write == "lostReply" && point == .received { throw DuskError.uncertain }
            }
            let poll = poll(f, observer: observer, receive: {
                if write == "missing" { try Self.setCurrent(true, for: first, in: f) }
                return page
            }, check: {
                if write == "missing" { try Self.setCurrent(false, for: first, in: f) }
                let check = before.dispatch.observation(for: before.dispatch.attempts[0], proof: unknown)
                try f.portfolio.observe(first.id, check, request: UUID(), time: 103)
                if write == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                }
                return presence
            })
            switch write {
            case "rollback":
                #expect(throws: DatabaseError.self) { try poll.reconcile(first.id) }
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            case "lostReply": #expect(throws: DuskError.uncertain) { try poll.reconcile(first.id) }
            default: _ = try poll.reconcile(first.id)
            }
            let gate = f.portfolio.handoff
            if write == "rollback" || write == "lostReply" {
                let pending = try #require(gate.pendingObservations.first)
                #expect(!gate.available && pending.input.proof == presence && pending.didCommit == (write == "lostReply"))
            }
            let recovered = try f.environment.scan()
            #expect(try f.environment.scan() == recovered)
            #expect(gate.available && gate.pendingObservations.isEmpty && gate.pendingWriters.isEmpty)
            #expect(recovered.dispatch.reservations == before.dispatch.reservations)
            #expect(recovered.dispatch.attempts[0].independentEffect == presence)
            #expect(recovered.dispatch.proofHolds[first.id]?.proof == presence)
            #expect(try !Self.reachesInitiation(f, shared))
            let plan = try f.plan(capacity: 2)
            try #require(plan.attempt.operation == other)
            let claimed = try f.portfolio.claim(plan, capacity: 2, supports: { _ in true }, request: UUID(), now: { 104 })
            let independent = try #require(claimed.dispatch.latest(other))
            #expect(try Self.reachesInitiation(f, independent))
            try #require(f.submit(.stop(StopOperation(operation: first.operation))).kind == .committed)
            held = try f.records
            #expect(held.requiresControl(held.dispatch.attempts[0]))
            file = f.fixture
        }
        let f = try AdmissionFixture(file)
        let saved = try f.records
        try #require(saved == held)
        #expect(try !Self.reachesInitiation(f, shared))
        try #require(saved.dispatch.proofHolds[first.id]?.proof == presence)
        let current = saved.dispatch.attempts[0]
        var repeatCheck = saved.dispatch.observation(for: current, proof: presence)
        repeatCheck.controlPending = saved.requiresControl(current)
        let repeated = try f.portfolio.observe(first.id, repeatCheck, request: UUID(), time: 109)
        #expect(repeated == saved)
        repeatCheck.proof = try first.proof(.verified, .isolated)
        let fresh = try f.portfolio.observe(first.id, repeatCheck, request: UUID(), time: 110)
        #expect(fresh.dispatch.proofHolds.isEmpty && fresh.dispatch.reservations == held.dispatch.reservations)
        #expect(try Self.reachesInitiation(f, shared))
    }
}

extension DispatchJourney {
    @Test(.serialized, arguments: [EffectObservation.Effect.unknown, .absent], [EffectObservation.Writers.clear, .isolated])
    func retryDisputesUseTheEvidenceAtObservation(
        _ effect: EffectObservation.Effect, _ writers: EffectObservation.Writers
    ) throws {
        for timing in ["initial", "before", "overlap"] {
            for refresh in [EffectObservation.Writers.clear, .isolated] where timing != "initial" || refresh == .clear {
                for time: Int64 in [103, 105] {
                    try checkRetryDispute(effect, writers, refresh, timing, time)
                }
            }
        }
    }

    private func checkRetryDispute(
        _ effect: EffectObservation.Effect, _ writers: EffectObservation.Writers,
        _ refresh: EffectObservation.Writers, _ timing: String, _ time: Int64
    ) throws {
        let file: Fixture
        let saved: Records
        let first: Attempt
        do {
            let f = try AdmissionFixture()
            first = try f.ambiguousAttempt()
            try #require(f.submit(.authorizeRetry(f.retry(first, until: 160))).kind == .committed)
            let plan = try f.plan()
            let changed = try EffectObservation(key: first.order.identity, effect: .ambiguous, writers: refresh,
                                                reference: "refreshed ambiguity", targetMatches: true)
            let page = try first.report(terminal: .succeeded, closed: true)
            let ordinary = inspection(f, returning: page) { changed }
            let dispute = try first.proof(effect, writers)
            let calls = OSAllocatedUnfairLock(initialState: [UUID]())
            let peer = Peer()
            let client = ExecutionClient(capacity: 1, supports: peer.client.supports,
                                         permitsScratch: peer.client.permitsScratch, connect: peer.client.connect) { order in
                let count = calls.withLock { $0.append(order.attempt); return $0.count }
                if order == first.order {
                    if timing == "overlap" { _ = try ordinary.reconcile(first.id) }
                    return dispute
                }
                if timing == "before" && count == 1 {
                    let result = try ordinary.reconcile(first.id)
                    try #require(result.dispatch.attempts[0].observer == changed)
                }
                return try peer.client.observe(order)
            }
            let retry = DispatchEffects(portfolio: f.portfolio, client: client, observer: DispatchObserver(),
                                        now: { time }, uuid: UUIDGenerator { UUID() })
            saved = try retry.start(plan)
            #expect(calls.withLock { $0 } == [plan.attempt.id, first.id, plan.attempt.id])
            #expect(peer.requests.withLock { $0.map(\.action) } == [.exclude])
            #expect(saved.dispatch.retries[first.id]?.consumedBy == plan.attempt.id)
            #expect(saved.dispatch.reservations.isEmpty && saved.dispatch.attempts.last?.provenUnsent == true)
            #expect(saved.dispatch.retryBases(first.operation).isEmpty)
            #expect(saved.dispatch.attempts[0].observer == dispute || saved.dispatch.proofHolds[first.id]?.proof == dispute)
            file = f.fixture
        }
        var f = try AdmissionFixture(file)
        f.time = 108
        let reopened = try f.records
        try #require(reopened == saved)
        let last = try #require(reopened.dispatch.latest(first.operation))
        let permit = try f.retry(last, until: 180)
        #expect(!reopened.dispatch.permitsRetry(permit, at: 108))
        let refused = try f.submit(.authorizeRetry(permit))
        #expect(refused.kind == .refused)
        #expect(try f.records.nextClaim(at: 109, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
        let ledger = try f.records.dispatch
        let fresh = try ledger.observation(for: ledger.attempts[0], proof: first.proof(.ambiguous, .clear))
        let restored = try f.portfolio.observe(first.id, fresh, request: UUID(), time: 110)
        #expect(restored.dispatch.retryBases(first.operation).map(\.id) == [first.id])
        f.time = 111
        #expect(try !restored.dispatch.permitsRetry(f.retry(restored.dispatch.attempts[0], until: 180), at: 111))
        // A second grant requires the preceding refusal. An unexpected
        // commitment already spent this test's opportunity to request one.
        guard refused.kind == .refused else { return }
        try #require(f.submit(.authorizeRetry(f.retry(last, until: 180))).kind == .committed)
        let next = try f.claim()
        #expect(next.order.predecessor == last.id && next.possiblyDuplicated)
        #expect(try Self.reachesInitiation(f, next))
    }

    @Test(.serialized, arguments: ["stop", "read", "rollback", "lostReply", "partial"])
    func retryPreflightResamplesEachBasisAcrossExclusion(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            let first = try f.ambiguousAttempt()
            try f.submit(.authorizeRetry(f.retry(first, until: 150)))
            let excluded = try f.exclude(f.claim())
            try f.submit(.authorizeRetry(f.retry(excluded, until: 150)))
            let second = try f.claim()
            let page = try second.report(terminal: .succeeded, closed: true)
            let initial = try AttemptObservation(report: page, proof: second.proof(.ambiguous, .clear))
            try f.portfolio.observe(second.id, initial, request: UUID(), time: 101)
            try f.submit(.authorizeRetry(f.retry(second, until: 150)))
            let plan = try f.plan()
            let ordinary = inspection(f, returning: page) { try second.proof(.ambiguous, .isolated) }
            let effect: EffectObservation.Effect = sample == "lostReply" ? .verified : sample == "partial" ? .partial : .unknown
            let observation = try second.proof(effect, .clear)
            let checked = OSAllocatedUnfairLock(initialState: [UUID]())
            let peer = Peer()
            let client = ExecutionClient(capacity: 1, supports: peer.client.supports,
                                         permitsScratch: peer.client.permitsScratch, connect: peer.client.connect) { order in
                if order == plan.attempt.order { return try peer.client.observe(order) }
                checked.withLock { $0.append(order.attempt) }
                if order == first.order {
                    _ = try ordinary.reconcile(second.id)
                    if sample == "read" { try Self.setCurrent(false, for: plan.attempt, in: f) }
                    if sample == "stop" { try f.submit(.stop(StopOperation(operation: first.operation))) }
                    return try first.proof(.ambiguous, .clear)
                }
                if sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                }
                return observation
            }
            let observer = DispatchObserver { boundary, _, id in
                if sample == "lostReply" && boundary == .received && id == second.id { throw DuskError.uncertain }
            }
            let effects = DispatchEffects(portfolio: f.portfolio, client: client, observer: observer,
                                          now: { 105 }, uuid: UUIDGenerator { UUID() })
            let gate = f.portfolio.handoff
            switch sample {
            case "read":
                #expect(throws: DuskError.incompatible) { try effects.start(plan) }
                try Self.setCurrent(true, for: plan.attempt, in: f)
                #expect(!gate.available && gate.pendingObservations.isEmpty)
            case "rollback":
                #expect(throws: DatabaseError.self) { try effects.start(plan) }
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            case "lostReply": #expect(throws: DuskError.uncertain) { try effects.start(plan) }
            default: _ = try effects.start(plan)
            }
            if sample == "rollback" || sample == "lostReply" {
                let pending = try #require(gate.pendingObservations.first)
                #expect(!gate.available && pending.input.proof == observation && pending.didCommit == (sample == "lostReply"))
                #expect(pending.input.prior?.observer?.writers == .isolated && pending.time == 105)
            }
            let early = sample == "read" || sample == "stop"
            #expect(checked.withLock { $0 } == (early ? [first.id] : [first.id, second.id]))
            let recovered = try f.environment.scan()
            #expect(try f.environment.scan() == recovered)
            #expect(gate.available && gate.pendingObservations.isEmpty)
            let claim = try #require(recovered.dispatch.latest(first.operation))
            try #require(claim.id == plan.attempt.id)
            if sample != "read" { #expect(try !Self.reachesInitiation(f, claim)) }
            if claim.delivery == .uncertain { _ = try effects.reconcile(claim.id) }
            saved = try f.records
            #expect(peer.requests.withLock { $0.map(\.action) } == (sample == "stop" ? [.stop] : [.exclude]))
            #expect(saved.dispatch.retries[second.id]?.consumedBy == plan.attempt.id)
            #expect(saved.dispatch.reservations.isEmpty && saved.dispatch.attempts.last?.provenUnsent == true)
            if !early { #expect(saved.dispatch.retryBases(first.operation).isEmpty) }
            if sample == "partial" { #expect(saved.dispatch.attempts[2].partialEffect == observation) }
            if sample == "lostReply" { #expect(saved.dispatch.attempts[2].independentEffectAt == 105) }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }
}

extension DispatchJourney {
    @Test func repeatedPresenceKeepsPendingControlThroughRecovery() throws {
        for sample in ["tied", "reversed", "changed", "noPage", "rollback", "lostReply", "reverseOrder", "serial", "effectOnly"] {
            let mustControl = sample != "serial" && sample != "effectOnly"
            let file: Fixture
            let saved: Records
            let shared: UUID
            let disjoint: UUID
            do {
                var setup = try AdmissionFixture()
                let first = try setup.ambiguousAttempt()
                let other = try setup.registerOtherCheckout()
                shared = try setup.assignAnotherReview(priority: 10)
                disjoint = try setup.assignAnotherReview(project: other)
                setup.time = 104
                let f = setup
                let attempt = try f.records.dispatch.attempts[0]
                let warning = try first.proof(.unknown, .present)
                let held = try f.portfolio.observe(first.id, f.records.dispatch.observation(for: attempt, proof: warning),
                                                   request: UUID(), time: 102)
                let page = try first.report(terminal: .succeeded, closed: true)
                let peer: EffectObservation = switch sample {
                case "changed": try first.proof(.ambiguous, .present)
                case "effectOnly": try first.proof(.verified, .clear)
                default: warning
                }
                let effect: EffectObservation.Effect = switch sample {
                case "rollback": .partial
                case "lostReply": .verified
                case "tied": .duplicate
                case "reversed": .absent
                case "noPage": .ambiguous
                default: .unknown
                }
                let weaker = try first.proof(effect, .unknown)
                let reverse = sample == "reverseOrder"
                let calls = OSAllocatedUnfairLock(initialState: 0)
                let control: @Sendable () throws -> Void = {
                    let stop = try f.submit(.stop(StopOperation(operation: first.operation, attempt: first.id)))
                    try #require(stop.kind == .committed)
                    let before = try f.records
                    let check = self.inspection(f, returning: page, time: sample == "tied" ? 103 : 104,
                                                supportsStop: false) {
                        calls.withLock { $0 += 1 }
                        return reverse ? weaker : peer
                    }
                    let after = try check.reconcile(first.id, controlOnly: true)
                    if sample == "effectOnly" {
                        #expect(after.dispatch.attempts[0].independentEffect == peer)
                        #expect(after.dispatch.proofHolds == held.dispatch.proofHolds)
                    } else if !reverse {
                        #expect(after.requiresControl(after.dispatch.attempts[0]))
                        #expect(after.dispatch.proofHolds[first.id]?.proof == peer)
                        if peer == warning { #expect(after == before) }
                    }
                }
                let observer = DispatchObserver { point, _, _ in
                    if sample == "lostReply" && point == .received { throw DuskError.uncertain }
                }
                let clock: Int64 = sample == "reversed" ? 105 : 103
                let ordinary = poll(f, observer: observer, now: { clock }, receive: {
                    // A request can predate the Stop without its independent check overlapping.
                    if sample == "serial" { try control() }
                    if sample == "noPage" { throw DuskError.unavailable }
                    return page
                }, check: {
                    if sample != "serial" { try control() }
                    if sample == "rollback" {
                        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                    }
                    return reverse ? peer : weaker
                })
                let gate = f.portfolio.handoff
                do {
                    _ = try ordinary.reconcile(first.id)
                    #expect(sample != "rollback" && sample != "lostReply")
                } catch is DatabaseError where sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                } catch DuskError.uncertain where sample == "lostReply" {}
                #expect(calls.withLock { $0 } == 1)
                if sample == "rollback" || sample == "lostReply" {
                    try #require(gate.pendingObservations.first?.input.proof == weaker)
                    #expect(!gate.available)
                }
                saved = try f.environment.scan()
                #expect(try f.environment.scan() == saved)
                #expect(gate.available && gate.pendingObservations.isEmpty)
                let final = saved.dispatch.attempts[0]
                #expect(!final.controlDelivered && saved.dispatch.stopped.contains(first.operation))
                #expect(saved.dispatch.reservations == held.dispatch.reservations && saved.dispatch.needsInspection(final))
                #expect(saved.dispatch.proofHolds[first.id]?.proof == (mustControl ? peer : weaker), "\(sample)")
                if effect == .partial { #expect(final.partialEffect == weaker) }
                if effect == .verified || effect == .duplicate {
                    #expect(final.independentEffect == weaker && final.independentEffectAt == clock)
                }
                file = f.fixture
            }
            let f = try AdmissionFixture(file)
            let reopened = try f.records
            try #require(reopened == saved)
            let current = reopened.dispatch.attempts[0]
            #expect(reopened.requiresControl(current) == mustControl, "\(sample)")
            #expect(try reopened.nextClaim(at: 106, id: UUID(), capacity: 2, supports: { _ in true })?.attempt.operation == disjoint)
            if mustControl {
                let ack = try current.report(terminal: .succeeded, closed: true, stopped: true)
                let delivered = try inspection(f, returning: ack, time: 107) {
                    try current.proof(.unknown, .present)
                }.reconcile(current.id, controlOnly: true)
                #expect(delivered.dispatch.attempts[0].controlDelivered)
                #expect(delivered.dispatch.proofHolds[current.id]?.proof.writers == .present)
            }
            let fresh = try inspection(f, returning: current.report(terminal: .succeeded, closed: true), time: 108) {
                try current.proof(.verified, .clear)
            }.reconcile(current.id)
            #expect(fresh.dispatch.proofHolds.isEmpty && !fresh.requiresControl(fresh.dispatch.attempts[0]))
            #expect(try fresh.nextClaim(at: 109, id: UUID(), capacity: 2, supports: { _ in true })?.attempt.operation == shared)
        }
    }

    @Test func preflightSightingSurvivesAnOverlappingMissingSample() throws {
        let f = try AdmissionFixture()
        let first = try f.ambiguousAttempt()
        try #require(f.submit(.authorizeRetry(f.retry(first, until: 160))).kind == .committed)
        let retry = try f.claim()
        let gate = f.portfolio.handoff
        let before = try f.records.dispatch
        let prior = before.attempts[0]
        let warning = try first.proof(.unknown, .present)
        let held = try f.portfolio.observe(first.id, before.observation(for: prior, proof: warning),
                                           request: UUID(), time: 102)
        let preflight = UUID()
        try gate.beginCheck(first.order, request: preflight)
        let pending = poll(f, receive: {
            try Self.setCurrent(false, for: retry, in: f)
            return try first.report(terminal: .succeeded, closed: true)
        }, check: {
            try Self.setCurrent(true, for: retry, in: f)
            #expect(gate.blockedStarts == nil)
            gate.checked(warning, for: prior, request: preflight)
            try f.portfolio.observe(first.id, held.dispatch.observation(for: prior, proof: warning),
                                    request: preflight, time: 104)
            gate.endCheck(preflight)
            return try first.proof(.partial, .unknown)
        })
        let observed = try pending.reconcile(first.id)
        #expect(observed.dispatch.proofHolds == held.dispatch.proofHolds)
        #expect(observed.dispatch.attempts[0].partialEffect?.effect == .partial)
        #expect(observed.dispatch.reservations == before.reservations)
        #expect(try f.environment.scan() == observed)
        #expect(gate.available && gate.pendingWriters.isEmpty)
        #expect(try !Self.reachesInitiation(f, retry))
    }
}

extension DispatchJourney {
    @Test func pendingStopFollowsPresenceBeforeFirstClearance() throws {
        for sample in ["tied", "earlier", "noPage", "changed", "reverse", "lostReply", "rollback", "delivered", "serial"] {
            let file: Fixture
            let saved: Records
            let shared: UUID
            let disjoint: UUID
            let serial = sample == "serial"
            let delivered = sample == "delivered"
            let reverse = sample == "reverse"
            do {
                var setup = try AdmissionFixture()
                try setup.admit()
                try setup.submit(setup.assignment())
                let first = try setup.claim()
                let page = try first.report(terminal: .succeeded, closed: true)
                let sighting = try first.proof(.unknown, .present)
                let closed = try setup.portfolio.observe(first.id, AttemptObservation(report: page, proof: sighting),
                                                         request: UUID(), time: 101)
                let held = try #require(closed.dispatch.attempts.first)
                try #require(held.releasedSlot && !held.cleared && !held.order.writerKeys.isEmpty)
                let other = try setup.registerOtherCheckout()
                shared = try setup.assignAnotherReview(priority: 10)
                disjoint = try setup.assignAnotherReview(project: other)
                setup.time = 102
                let f = setup
                let present: EffectObservation = switch sample {
                case "changed": try first.proof(.partial, .present)
                case "lostReply": try first.proof(.verified, .present)
                default: sighting
                }
                let weak = try first.proof(sample == "tied" ? .verified : .unknown, .unknown)
                let control: @Sendable () throws -> Void = {
                    let stop = try f.submit(.stop(StopOperation(operation: first.operation, attempt: first.id)))
                    try #require(stop.kind == .committed)
                    try #require(f.records.requiresControl(held))
                    let reply = try first.report(terminal: .succeeded, closed: true, stopped: delivered)
                    let control = self.inspection(f, returning: reply, time: sample == "tied" ? 103 : 104,
                                                  supportsStop: delivered) { reverse || serial ? present : weak }
                    let result = try control.reconcile(first.id, controlOnly: true)
                    #expect(result.dispatch.attempts[0].controlDelivered == delivered)
                    #expect(result.dispatch.proofHolds[first.id]?.proof == (reverse || serial ? present : weak))
                }
                let observer = DispatchObserver { point, _, _ in
                    if sample == "lostReply" && point == .received { throw DuskError.uncertain }
                }
                let ordinary = poll(f, observer: observer, now: { sample == "earlier" ? 105 : 103 }, receive: {
                    if serial { try control() }
                    if sample == "noPage" { throw DuskError.unavailable }
                    return page
                }, check: {
                    if !serial { try control() }
                    if sample == "rollback" {
                        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                    }
                    return reverse || serial ? weak : present
                })
                let gate = f.portfolio.handoff
                do {
                    _ = try ordinary.reconcile(first.id)
                    #expect(sample != "rollback" && sample != "lostReply")
                } catch is DatabaseError where sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                } catch DuskError.uncertain where sample == "lostReply" {}
                if sample == "rollback" || sample == "lostReply" {
                    #expect(gate.pendingObservations.first?.input.proof == present)
                    #expect(!gate.available)
                }
                let beforeRecovery = try f.records
                saved = try f.environment.scan()
                if sample == "lostReply" {
                    #expect(saved == beforeRecovery)
                    #expect(saved.dispatch.attempts[0].independentEffect == present)
                    #expect(saved.dispatch.attempts[0].independentEffectAt == 103)
                }
                if sample == "rollback" {
                    #expect(beforeRecovery.dispatch.proofHolds[first.id]?.proof == weak)
                    #expect(saved.revision > beforeRecovery.revision)
                }
                #expect(try f.environment.scan() == saved)
                #expect(gate.available && gate.pendingObservations.isEmpty)
                let final = saved.dispatch.attempts[0]
                #expect(saved.dispatch.reservations == closed.dispatch.reservations)
                #expect(saved.dispatch.stopped.contains(first.operation) && final.controlDelivered == delivered)
                #expect(saved.dispatch.proofHolds[first.id]?.proof == (serial ? weak : present), "\(sample)")
                #expect(saved.requiresControl(final) == (!serial && !delivered), "\(sample)")
                if sample == "changed" { #expect(final.partialEffect == present) }
                if sample == "tied" { #expect(final.independentEffect == weak && final.independentEffectAt == 103) }
                file = f.fixture
            }
            let f = try AdmissionFixture(file)
            let restored = try f.records
            try #require(restored == saved)
            let attempt = restored.dispatch.attempts[0]
            #expect(restored.requiresControl(attempt) == (!serial && !delivered), "\(sample)")
            #expect(try restored.nextClaim(at: 105, id: UUID(), capacity: 2, supports: { _ in true })?.attempt.operation == disjoint)
            let reply = try attempt.report(terminal: .succeeded, closed: true)
            let clear = try inspection(f, returning: reply, time: 109, supportsStop: false) {
                try attempt.proof(.verified, .clear)
            }.reconcile(attempt.id)
            #expect(clear.dispatch.proofHolds.isEmpty && !clear.requiresControl(clear.dispatch.attempts[0]))
            #expect(try clear.nextClaim(at: 110, id: UUID(), capacity: 2, supports: { _ in true })?.attempt.operation == shared)
        }
    }
}

extension DispatchJourney {
    @Test func firstClosingPageKeepsAnUndeliveredStop() throws {
        for sample in ["earlier", "tied", "later", "active", "reverse",
                       "activeReverse", "delivered", "rollback", "lostReply", "serial"] {
            let file: Fixture
            let saved: Records
            let shared: UUID
            let disjoint: UUID
            let staysActive = sample == "active" || sample == "activeReverse"
            let delivered = sample == "delivered"
            let pending = !delivered && sample != "serial"
            do {
                var setup = try AdmissionFixture()
                try setup.admit()
                try #require(setup.submit(setup.assignment()).kind == .committed)
                let first = try setup.claim()
                let active = try first.report(active: true)
                let initial = try first.proof(.unknown, sample == "activeReverse" ? .present : .unknown)
                let seed = try setup.portfolio.observe(first.id, AttemptObservation(report: active, proof: initial),
                                                       request: UUID(), time: 101)
                try #require(seed.dispatch.attempts[0].active && !seed.dispatch.attempts[0].releasedSlot)
                let other = try setup.registerOtherCheckout()
                shared = try setup.assignAnotherReview(priority: 10)
                disjoint = try setup.assignAnotherReview(project: other)
                setup.time = 102
                let f = setup
                let closing = try first.report(terminal: .succeeded, closed: true)
                let present = try first.proof(sample == "lostReply" ? .verified : .unknown, .present)
                let weak = try first.proof(sample == "active" ? .partial : .unknown, .unknown)
                let reverse = sample == "reverse" || sample == "activeReverse"
                let clock: Int64 = sample == "earlier" ? 102 : (sample == "tied" ? 103 : 104)
                let observer = DispatchObserver { point, _, _ in
                    if sample == "lostReply" && point == .received { throw DuskError.uncertain }
                }
                // The ordinary page closes the turn, but its observer still sees an active snapshot.
                let ordinary = poll(f, observer: observer, now: { clock }, receive: { closing }, check: {
                    let stop = try f.submit(.stop(StopOperation(operation: first.operation, attempt: first.id)))
                    try #require(stop.kind == .committed)
                    let page = try first.report(terminal: .succeeded, closed: true, stopped: delivered)
                    let control = self.inspection(f, returning: staysActive ? active : page,
                                                  supportsStop: delivered) { reverse ? present : weak }
                    let during = try control.reconcile(first.id, controlOnly: true)
                    let attempt = during.dispatch.attempts[0]
                    #expect(attempt.releasedSlot == !staysActive)
                    #expect(attempt.controlDelivered == delivered && !attempt.cleared)
                    if sample == "rollback" {
                        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                    }
                    return reverse ? weak : present
                })
                do {
                    _ = try ordinary.reconcile(first.id)
                    #expect(sample != "rollback" && sample != "lostReply")
                } catch is DatabaseError where sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                } catch DuskError.uncertain where sample == "lostReply" {}
                let gate = f.portfolio.handoff
                if sample == "rollback" || sample == "lostReply" {
                    #expect(!gate.available && gate.pendingObservations.first?.input.proof == present)
                }
                let before = try f.records
                let result = try f.environment.scan()
                if sample == "rollback" { #expect(result.revision > before.revision) }
                if sample == "lostReply" {
                    #expect(result == before && result.dispatch.attempts[0].independentEffectAt == clock)
                }
                if sample == "active" { #expect(result.dispatch.attempts[0].partialEffect == weak) }
                #expect(gate.available && gate.pendingObservations.isEmpty)
                #expect(try f.environment.scan() == result)
                if sample == "activeReverse" {
                    #expect(result.dispatch.attempts[0].observer == present)
                } else {
                    #expect(result.dispatch.proofHolds[first.id]?.proof == present, "\(sample)")
                }
                #expect(result.requiresControl(result.dispatch.attempts[0]) == !delivered, "\(sample)")
                if sample == "serial" {
                    saved = try inspection(f, returning: closing, time: 105, supportsStop: false) { weak }
                        .reconcile(first.id)
                    #expect(saved.dispatch.proofHolds[first.id]?.proof == weak)
                } else { saved = result }
                file = f.fixture
            }
            let f = try AdmissionFixture(file)
            let reopened = try f.records
            try #require(reopened == saved)
            let attempt = reopened.dispatch.attempts[0]
            let view = try OperationInspection(reopened, operation: attempt.operation, at: 106)
            #expect(view.stopped && view.pendingControls == (pending ? [attempt.id] : []), "\(sample)")
            #expect(attempt.releasedSlot && !attempt.cleared && attempt.controlDelivered == delivered)
            #expect(attempt.order.writerKeys.allSatisfy { reopened.dispatch.reservations[$0] == attempt.id })
            #expect(try reopened.nextClaim(at: 106, id: UUID(), capacity: 1, supports: { _ in true })?.attempt.operation == disjoint)
            let page = try attempt.report(terminal: .succeeded, closed: true, stopped: !view.pendingControls.isEmpty)
            let follow = inspection(f, returning: page, time: 107) { try attempt.proof(.verified, .clear) }
            let cleared = try follow.reconcile(attempt.id)
            #expect(cleared.dispatch.attempts[0].controlDelivered == (delivered || pending))
            #expect(cleared.dispatch.attempts[0].cleared && cleared.dispatch.proofHolds.isEmpty)
            #expect(try follow.reconcile(attempt.id, controlOnly: true) == cleared)
            #expect(try cleared.nextClaim(at: 108, id: UUID(), capacity: 1, supports: { _ in true })?.attempt.operation == shared)
        }
    }
}

extension DispatchJourney {
    @Test func assessmentSurvivesClockRollbackAfterDiscovery() throws {
        let file: Fixture
        let saved: Records
        do {
            var f = try AdmissionFixture()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            f.time = 500
            f.repository = AdmissionFixture.stub(title: "Edited before discovery")
            try f.refresh()
            let relay = try f.relay(.noImpact)
            let digest = try f.fixture.reference.retainTurn(relay.record, verifiedAt: 501)
            let request = try OwnerRequest(command: .recordAssessment, input: Wire.encode(relay), requestID: UUID())
            let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
            let tick = OSAllocatedUnfairLock(initialState: 501)
            let effects = try withDependencies {
                f.install(in: &$0)
                $0.date = DateGenerator {
                    tick.withLock { sample in
                        defer { sample = 500 }
                        return Date(timeIntervalSince1970: Double(sample))
                    }
                }
            } operation: { try RequestEffects() }
            guard case .observed(let input) = try effects.prepare(job),
                  case .recorded(let receipt, let records) = try effects.persist(job.decide(input))
            else { throw DuskError.stale }
            try #require(receipt.kind == .committed && input.time == 500)
            let recorded = try #require(records.assessments.last)
            #expect(recorded.record.assessedAt == 500)
            #expect(recorded.verification?.checkedAt == 501 && recorded.verification?.digest == digest)
            try #require(f.submit(.authorizeAssignment(f.explicitPermission(until: 750))).kind == .committed)
            saved = try f.records
            file = f.fixture
        }
        var reopened = try AdmissionFixture(file)
        reopened.time = 511
        #expect(try reopened.records == saved)
        #expect(try reopened.plan().attempt.order.validUntil == 750)
    }
}

extension DispatchJourney {
    @Test func returnedWriterWarningsGuardDependentPermissions() throws {
        for path in ["retry", "earlier", "renew", "replace", "renewSuccessor", "replaceSuccessor"] {
            for writers in [EffectObservation.Writers.present, .unknown] {
                let (file, saved) = try checkPermissionWindow(path, writers: writers)
                let reopened = try AdmissionFixture(file)
                #expect(try reopened.records == saved)
            }
        }
    }

    private func checkPermissionWindow(
        _ path: String, writers: EffectObservation.Writers
    ) throws -> (Fixture, Records) {
        var f = try AdmissionFixture()
        let first: Attempt
        let input: Prepared
        let retry = path == "retry" || path == "earlier"
        if retry {
            let claim = try f.ambiguousAttempt()
            first = try #require(f.records.dispatch.latest(claim.operation))
            var basis = first
            if path == "earlier" {
                try #require(f.submit(.authorizeRetry(f.retry(first, until: 120))).kind == .committed)
                basis = try f.exclude(f.claim())
            }
            input = try f.prepare(.authorizeRetry(f.retry(basis, until: 200)))
        } else {
            try f.admit()
            let run = UUID()
            func scratch() -> ScratchScope { ScratchScope(run: run, resource: UUID(), maximumBytes: 128) }
            var scope = scratch()
            let grant = try f.explicitPermission(until: 110, scratch: scope)
            try #require(f.controlled(.authorizeAssignment(grant), scope: scope).kind == .committed)
            first = try f.exclude(f.claim())
            if path.hasSuffix("Successor") {
                scope = scratch()
                let permission = try f.explicitPermission(until: 130, scratch: scope)
                let change = Change.replaceAssignment(.init(predecessor: first.operation, permission: permission))
                try #require(f.controlled(change, scope: scope).kind == .committed)
            }
            f.time = 140
            let current = try #require(f.records.currentIntent(for: first.order.scope.task))
            let replace = path.hasPrefix("replace")
            if replace { scope = scratch() }
            let permission = try f.explicitPermission(until: 200, scratch: scope)
            var request = try f.prepare(replace
                ? .replaceAssignment(.init(predecessor: current.operation, permission: permission))
                : .authorizeAssignment(permission))
            request.permittedScratch = scope
            input = request
        }
        let before = try f.records
        let proposal = input.decide()
        try #require(proposal.refusal == nil && (proposal.use != nil || proposal.retry != nil))
        let gate = f.portfolio.handoff
        let request = UUID()
        let effect: EffectObservation.Effect = retry ? .ambiguous : .absent
        let proof = try first.proof(effect, writers)
        try proof.validate(for: first.order)
        try #require(!proof.disputesEffect(of: first))
        try gate.beginCheck(first.order, request: request)
        gate.checked(proof, for: first, request: request)
        #expect(throws: DuskError.storage, "\(path), \(writers)") {
            try f.portfolio.commit(proposal, now: { input.time })
        }
        #expect(try f.portfolio.receipt(input.instruction.request) == nil)
        let during = try f.records
        #expect(during.revision == before.revision)
        #expect(during.authorityRevision == before.authorityRevision)
        #expect(during.grants == before.grants)
        #expect(during.uses == before.uses)
        #expect(during.intents == before.intents)
        #expect(during.dispatch.retries == before.dispatch.retries)

        let pending = before.dispatch.observation(for: first, proof: proof)
        let held = try f.portfolio.observe(first.id, pending, request: request, time: 141)
        gate.endCheck(request)
        #expect(held.dispatch.proofHolds[first.id]?.proof == proof)
        #expect(try held.nextClaim(at: 142, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
        let stale = before.dispatch.observation(for: first, proof: first.observer)
        let stillHeld = try f.portfolio.observe(first.id, stale, request: UUID(), time: 142)
        #expect(stillHeld.dispatch.proofHolds == held.dispatch.proofHolds)
        let fresh = stillHeld.dispatch.observation(for: first, proof: first.observer)
        let clear = try f.portfolio.observe(first.id, fresh, request: UUID(), time: 143)
        #expect(clear.dispatch.proofHolds[first.id] == nil)
        #expect(try clear.nextClaim(at: 144, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
        return (f.fixture, clear)
    }

    @Test func permissionAndWarningKeepTheirCommitOrder() throws {
        for sample in ["waiting", "clear", "isolated", "saved", "rollback", "lostReply"] {
            let file: Fixture
            let saved: Records
            do {
                let f = try AdmissionFixture()
                let claim = try f.ambiguousAttempt()
                let original = try f.records
                let first = try #require(original.dispatch.latest(claim.operation))
                let request = UUID()
                let check = UUID()
                let gate = f.portfolio.handoff
                let proof = try first.proof(sample == "lostReply" ? .verified : .ambiguous, .present)
                let input = original.dispatch.observation(for: first, proof: proof)
                try gate.beginCheck(first.order, request: check)
                if sample == "clear" || sample == "isolated" {
                    let result = try first.proof(.ambiguous, sample == "clear" ? .clear : .isolated)
                    gate.checked(result, for: first, request: check)
                } else if sample != "waiting" {
                    gate.checked(proof, for: first, request: check)
                }
                let earlier = ["waiting", "clear", "isolated"].contains(sample)
                if earlier {
                    let permit = try f.retry(first, until: 200)
                    let proposal = try f.prepare(.authorizeRetry(permit), id: request).decide()
                    let granted = try f.submit(.authorizeRetry(permit), id: request)
                    try #require(granted.kind == .committed)
                    if sample != "waiting" {
                        gate.endCheck(check)
                        try gate.beginCheck(first.order, request: check)
                    }
                    gate.checked(proof, for: first, request: check)
                    guard case .recorded(let replay, let current) = try f.environment.persist(proposal)
                    else { throw DuskError.conflict }
                    #expect(replay == granted && current.revision == granted.revision)
                }
                if sample == "saved" {
                    let other = try f.assignAnotherReview()
                    #expect(try f.records.intents.contains(where: { $0.operation == other }))
                }
                let observer = DispatchObserver { point, _, _ in
                    if sample == "lostReply" && point == .received { throw DuskError.uncertain }
                }
                if sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                }
                do {
                    try f.portfolio.observe(first.id, input, request: check, time: 101, observer: observer)
                    #expect(sample != "rollback" && sample != "lostReply")
                } catch is DatabaseError where sample == "rollback" {
                    try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                } catch DuskError.uncertain where sample == "lostReply" {}
                gate.endCheck(check)
                if sample == "rollback" || sample == "lostReply" {
                    #expect(!gate.available && gate.pendingObservations.first?.request == check)
                    let blocked = try f.prepare(.authorizeRetry(f.retry(first, until: 200)), id: request).decide()
                    #expect(throws: DuskError.storage) { try f.portfolio.commit(blocked, now: { 102 }) }
                    #expect(throws: DuskError.uncertain) { try f.environment.persist(blocked) }
                    #expect(try f.portfolio.receipt(request) == nil)
                }
                let held = try f.environment.scan()
                #expect(try f.environment.scan() == held)
                #expect(gate.available && gate.pendingObservations.isEmpty && gate.pendingWriters.isEmpty)
                #expect(held.dispatch.proofHolds[first.id]?.proof == proof)
                #expect(!held.dispatch.canStart(first.operation, at: 102))
                if !earlier {
                    let refused = try f.submit(.authorizeRetry(f.retry(first, until: 200)), id: request)
                    #expect(refused.kind == .refused && refused.reference == nil)
                }
                let facts = try f.records
                let fresh = facts.dispatch.observation(for: facts.dispatch.attempts[0], proof: first.observer)
                saved = try f.portfolio.observe(first.id, fresh, request: UUID(), time: 103)
                #expect(try f.portfolio.receipt(request)?.kind == (earlier ? .committed : .refused))
                #expect((saved.dispatch.retries[first.id] != nil) == earlier)
                #expect(saved.dispatch.canStart(first.operation, at: 104) == earlier)
                if sample == "lostReply" {
                    #expect(saved.dispatch.attempts[0].independentEffectAt == 101)
                    #expect(held.revision == original.revision + 1)
                }
                file = f.fixture
            }
            #expect(try AdmissionFixture(file).records == saved)
        }
    }
}
