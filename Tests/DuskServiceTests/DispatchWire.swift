import Darwin
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct DispatchWire {
    @Test func weakerObservationCannotRollBackAStop() throws {
        let file: Fixture
        let claim: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            claim = try f.claim()
            let known = try AttemptObservation(report: claim.report(active: true),
                                               proof: claim.proof(.verified, .present))
            try f.portfolio.observe(claim.id, known, request: UUID(), time: 100)
            let batch = (1...13).map { MaterialEvent(id: UUID(), sequence: $0, kind: .progress, reference: "checked") }
            let stop = MaterialEvent(id: UUID(), sequence: 15, kind: .stop, reference: "immediate")
            let restriction = try AttemptObservation(
                report: claim.report(active: true, sequence: 15, events: batch + [stop]),
                proof: claim.proof(.unknown, .unknown))
            let saved = try f.portfolio.observe(claim.id, restriction, request: UUID(), time: 101)
            let last = try #require(saved.dispatch.latest(claim.operation))
            #expect(last.verifiedAt == 100 && last.stopObserved && last.acknowledged == 13 && last.hasGap)
            #expect(saved.requiresControl(last) && saved.dispatch.reservations.count == 2)
            file = f.fixture
        }
        let open = try Portfolio(file.reference)
        let facts = try open.load()
        #expect(facts.dispatch.stopped.contains(claim.operation) && facts.dispatch.success(claim.operation))
        #expect(facts.dispatch.latest(claim.operation)?.acknowledged == 13)
    }

    @Test func reconstructedHistoryCannotFinishALiveTurn() throws {
        let file: Fixture
        let claim: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            claim = try f.claim()
            let live = try AttemptObservation(report: claim.report(active: true), proof: claim.proof(.unknown, .present))
            try f.portfolio.observe(claim.id, live, request: UUID(), time: 101)
            var history = try claim.report(terminal: .interrupted, closed: true)
            history.interruption = .reconstructed
            let retained = try f.portfolio.observe(claim.id, AttemptObservation(report: history), request: UUID(), time: 102)
            let current = try #require(retained.dispatch.latest(claim.operation))
            #expect(current.active && !current.launchClosed && current.terminal == nil)
            #expect(current.interruption == .reconstructed && !current.controlDelivered)
            #expect(!current.stopObserved && !current.mayRetry && !current.releasedSlot)
            #expect(retained.dispatch.reservations.count == 2)
            #expect(try !OperationInspection(retained, operation: claim.operation, at: 102).clarificationRequired)
            let stop = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "intervention")
            for stopped in [true, false] {
                var mixed = try claim.report(terminal: .interrupted, closed: true, stopped: stopped,
                                             sequence: 1, events: stopped ? [] : [stop])
                mixed.interruption = .reconstructed
                #expect(throws: DuskError.identity) {
                    try f.portfolio.observe(claim.id, AttemptObservation(report: mixed), request: UUID(), time: 102)
                }
            }
            #expect(try f.records == retained)
            file = f.fixture
        }
        let reopened = try Portfolio(file.reference)
        let final = try AttemptObservation(report: claim.report(terminal: .succeeded, closed: true),
                                           proof: claim.proof(.verified, .clear))
        let saved = try reopened.observe(claim.id, final, request: UUID(), time: 103)
        #expect(saved.dispatch.success(claim.operation))
        #expect(saved.dispatch.attempts.count == 1 && saved.dispatch.reservations.isEmpty)
        #expect(saved.dispatch.latest(claim.operation)?.terminal == .succeeded)
        #expect(saved.dispatch.latest(claim.operation)?.sawReconstructedInterruption == true)
    }

    @Test func privateSocketCarriesTheOriginalInspectionKey() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let attempt = try f.claim()
        let path = f.fixture.root.path + "/peer"
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        try #require(listener >= 0)
        defer { close(listener) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let name = path.utf8CString
        try #require(name.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name.map(UInt8.init(bitPattern:))) }
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        try #require(bound == 0 && chmod(path, 0o600) == 0 && listen(listener, 1) == 0)
        try #require(fcntl(listener, F_SETFL, O_NONBLOCK) == 0)
        let request = try ReceiverRequest(.inspect, for: attempt.order)
        let body = try Wire.encode(request)
        let hello = ReceiverCapabilities(major: 1, host: attempt.order.host, features: [.inspect, .events],
                                         responsibilities: [])
        let reply = try attempt.report(.unknown)
        // Connect first. The peer can accept a queued connection without a
        // background server, a timeout-based readiness guess or a worker.
        let client = try LocalReceiver(path: path)
        let peer = accept(listener, nil, nil)
        try #require(peer >= 0)
        defer { close(peer) }
        let greeting = try Wire.encode(hello) + Data([10])
        try #require(greeting.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) } == greeting.count)
        let channel = try client.channel()
        try request.validate(channel.capabilities, order: attempt.order)
        let response = try Wire.encode(reply) + Data([10])
        try #require(response.withUnsafeBytes { Darwin.write(peer, $0.baseAddress, $0.count) } == response.count)
        let received = try channel.exchange(body)
        #expect(try Wire.decode(ReceiverReport.self, from: received) == reply)
        var bytes = Data(count: body.count + 1)
        let count = bytes.withUnsafeMutableBytes { recv(peer, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        #expect(count == body.count + 1 && bytes == body + Data([10]))
    }

    @Test func onlyTheBoundMajorCapabilitiesAndInstructionsCanStart() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let order = claim.order
        let capabilities = ReceiverCapabilities(major: 1, host: order.host, features: ReceiverCapabilities.Feature.allCases,
                                                responsibilities: [.readOnlyReview], annotation: "informational")
        let request = try ReceiverRequest(.start, for: order)
        try request.validate(capabilities, order: order)
        let body = try Wire.encode(request)
        #expect(try Wire.decode(ReceiverRequest.self, from: body) == request)
        var object = try #require(try JSONSerialization.jsonObject(with: body) as? [String: Any])
        object["grant"] = "not an Owner"
        let injection = try JSONSerialization.data(withJSONObject: object)
        #expect(throws: DuskError.invalidInput) { try Wire.decode(ReceiverRequest.self, from: injection) }
        object.removeValue(forKey: "grant")
        var changed = try #require(object["order"] as? [String: Any])
        var instructions = try #require(changed["agreement"] as? [String: Any])
        instructions["objective"] = "Changed after acceptance"
        changed["agreement"] = instructions
        object["order"] = changed
        let mixed = try Wire.decode(ReceiverRequest.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(throws: DuskError.incompatible) { try mixed.validate(capabilities, order: order) }
        let wrongMajor = ReceiverCapabilities(major: 2, host: order.host, features: capabilities.features,
                                             responsibilities: [.readOnlyReview])
        #expect(throws: DuskError.incompatible) { try request.validate(wrongMajor, order: order) }
        let inspection = ReceiverCapabilities(major: 1, host: order.host, features: [.inspect, .events],
                                             responsibilities: [])
        #expect(throws: DuskError.incompatible) { try request.validate(inspection, order: order) }
        try ReceiverRequest(.inspect, for: order).validate(inspection, order: order)
        let wrongHost = ReceiverCapabilities(major: 1, host: "different", features: capabilities.features,
                                            responsibilities: [.readOnlyReview])
        #expect(throws: DuskError.incompatible) { try request.validate(wrongHost, order: order) }
        #expect(throws: DuskError.unauthorized) {
            try Instruction(caller: OwnerID.dispatcher, request: UUID(), change: .pause)
        }
    }

    @Test func outOfOrderStopIsEffectiveBeforeTheGapCloses() throws {
        let file: Fixture
        let claim: Attempt
        let batch = (1...13).map { MaterialEvent(id: UUID(), sequence: $0, kind: .progress, reference: "checked") }
        let stop = MaterialEvent(id: UUID(), sequence: 15, kind: .stop, reference: "bounded scope")
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            claim = try f.claim()
            let input = try AttemptObservation(report: claim.report(active: true, sequence: 15, events: batch + [stop]))
            let saved = try f.portfolio.observe(claim.id, input, request: UUID(), time: 101)
            let received = try #require(saved.dispatch.latest(claim.operation))
            #expect(received.acknowledged == 13 && received.highWater == 15 && received.hasGap)
            #expect(saved.requiresControl(received))
            #expect(saved.dispatch.stopped.contains(claim.operation))
            #expect(try !f.gate().verified)
            let repeated = try f.portfolio.observe(claim.id, input, request: UUID(), time: 102)
            #expect(repeated == saved)
            let conflicting = MaterialEvent(id: stop.id, sequence: 15, kind: .progress, reference: "other")
            let changed = try AttemptObservation(report: claim.report(active: true, sequence: 15, events: [conflicting]))
            #expect(throws: DuskError.conflict) {
                try f.portfolio.observe(claim.id, changed, request: UUID(), time: 103)
            }
            let final = try AttemptObservation(
                report: claim.report(terminal: .succeeded, closed: true, stopped: true, sequence: 15),
                proof: claim.proof(.verified, .clear))
            let known = try f.portfolio.observe(claim.id, final, request: UUID(), time: 104)
            #expect(known.dispatch.success(claim.operation))
            #expect(known.dispatch.latest(claim.operation)?.acknowledged == 13)
            file = f.fixture
        }
        let open = try Portfolio(file.reference)
        let saved = try open.load()
        let history = try #require(saved.dispatch.latest(claim.operation))
        #expect(history.controlDelivered && history.hasGap && !history.observationGap)
        #expect(history.acknowledged == 13 && history.verified)
        let envelope = try ReceiverRequest(.inspect, for: claim.order, through: history.acknowledged)
        #expect(envelope.acknowledged == 13)
        let missing = MaterialEvent(id: UUID(), sequence: 14, kind: .evidence, reference: "late observation")
        let input = try AttemptObservation(
            report: claim.report(terminal: .succeeded, closed: true, stopped: true,
                                 sequence: 15, events: [missing, stop]))
        let recovered = try open.observe(claim.id, input, request: UUID(), time: 105)
        #expect(recovered.dispatch.latest(claim.operation)?.acknowledged == 15)
        #expect(recovered.dispatch.stopped.contains(claim.operation))
        #expect(!recovered.dispatch.canStart(claim.operation, at: 106))
    }

    @Test func missingTailAndObservationBeforeNumberingAreIndependent() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let attempt = try f.claim()
        let report = try attempt.report(terminal: .succeeded, closed: true, sequence: 1, gap: true)
        let saved = try f.portfolio.observe(attempt.id, AttemptObservation(report: report), request: UUID(), time: 103)
        let pending = try #require(saved.dispatch.latest(attempt.operation))
        #expect(pending.hasGap && pending.observationGap && !pending.verified)
        #expect(pending.activityAt == nil && pending.acceptedAt != nil)
        let event = MaterialEvent(id: UUID(), sequence: 1, kind: .outcome, reference: "terminal")
        let input = try AttemptObservation(
            report: attempt.report(terminal: .succeeded, closed: true, sequence: 1, events: [event]),
            proof: attempt.proof(.verified, .present))
        let confirmed = try f.portfolio.observe(attempt.id, input, request: UUID(), time: 104)
        let final = try #require(confirmed.dispatch.latest(attempt.operation))
        #expect(!final.hasGap && final.observationGap && final.verified)
        #expect(final.releasedSlot && !final.cleared)
        #expect(confirmed.dispatch.reservations.count == 1)
    }

    @Test func writerClearanceMustFollowTheEndOfTheTurn() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let attempt = try f.claim()
        let prior = try AttemptObservation(report: attempt.report(active: true),
                                           proof: attempt.proof(.absent, .clear))
        try f.portfolio.observe(attempt.id, prior, request: UUID(), time: 101)
        let event = MaterialEvent(id: UUID(), sequence: 1, kind: .outcome, reference: "result")
        let terminal = try attempt.report(terminal: .succeeded, closed: true, sequence: 1, events: [event, event])
        let receipt = try f.portfolio.observe(attempt.id, AttemptObservation(report: terminal),
                                              request: UUID(), time: 102)
        let ended = try #require(receipt.dispatch.latest(attempt.operation))
        #expect(ended.releasedSlot && !ended.cleared)
        #expect(receipt.dispatch.reservations.count == 1)
        #expect(ended.acknowledged == 1 && ended.reportedThrough == 0)
        let proof = try AttemptObservation(proof: attempt.proof(.verified, .clear), prior: ended)
        let verified = try f.portfolio.observe(attempt.id, proof, request: UUID(), time: 103)
        #expect(verified.dispatch.reservations.isEmpty)
        #expect(verified.dispatch.latest(attempt.operation)?.needsInspection == true)
        let invalid = AttemptObservation(report: terminal, reportedThrough: 2)
        #expect(throws: DuskError.conflict) {
            try f.portfolio.observe(attempt.id, invalid, request: UUID(), time: 104)
        }
        let sent = AttemptObservation(report: terminal, reportedThrough: 1)
        let final = try f.portfolio.observe(attempt.id, sent, request: UUID(), time: 105)
        #expect(final.dispatch.latest(attempt.operation)?.needsInspection == false)
    }

    @Test func interruptionAloneCannotProveAnOwnerStop() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let attempt = try f.claim()
        for reason in [ReceiverReport.Interruption.worker, .reconstructed, .unexplained, .owner] {
            var report = try attempt.report(terminal: .interrupted, closed: true, stopped: reason == .owner)
            report.interruption = reason
            var local = attempt
            try local.receive(report, at: 100)
            #expect(local.interruption == reason && !local.cleared && !local.mayRetry)
            #expect(local.controlDelivered == (reason == .owner))
            #expect(!local.stopObserved)
            #expect(local.needsClarification == (reason == .unexplained))
        }
        var forged = try attempt.report(terminal: .interrupted, closed: true)
        forged.interruption = .owner
        #expect(throws: DuskError.identity) { try forged.validate(for: attempt.order) }
    }

    @Test func mixedAttemptCannotReleaseClaimsOrCreditResults() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let unrelated = AttemptKey(history: f.fixture.reference.history, operation: claim.operation,
                                   attempt: UUID(), digest: try claim.order.identity.digest)
        let proof = EffectObservation(key: unrelated, effect: .verified, writers: .clear,
                                      reference: "other observation", targetMatches: true)
        let input = try AttemptObservation(report: claim.report(terminal: .succeeded, closed: true), proof: proof)
        let before = try f.records
        #expect(throws: DuskError.identity) {
            try f.portfolio.observe(claim.id, input, request: UUID(), time: 103)
        }
        #expect(try f.records == before)
    }
}
