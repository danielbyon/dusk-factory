import Darwin
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct DispatchWire {
    @Test(arguments: ["intact", "receipt", "event", "hold"])
    func uncertainReceiverStopChecksTheOriginalCommit(_ state: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let event = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "receiver control")
        let report = try claim.report(active: true, sequence: 1, events: [event])
        let input = try AttemptObservation(report: report, proof: claim.proof(.verified, .present), prior: claim)
        let request = UUID()
        let lost = DispatchObserver { point, _, _ in
            if point == .received { throw DuskError.uncertain }
        }
        #expect(throws: DuskError.uncertain) {
            try f.portfolio.observe(claim.id, input, request: request, time: 101, observer: lost)
        }
        #expect(!f.portfolio.handoff.available)
        let committed = try f.records
        #expect(committed.dispatch.stopped.contains(claim.operation))
        let terminal = try claim.report(terminal: .succeeded, closed: true, stopped: true, sequence: 1)
        let later = try AttemptObservation(report: terminal, proof: claim.proof(.verified, .clear))
        let closed = try f.portfolio.observe(claim.id, later, request: UUID(), time: 102)
        if state != "intact" {
            try f.portfolio.database.write { db in
                switch state {
                case "receipt":
                    let changed = DispatchRecord(key: report.key, source: committed.revision - 1, time: 102, kind: .observation)
                    try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?",
                                   arguments: [try Wire.encode(changed), committed.revision])
                case "event":
                    let changed = MaterialEvent(id: event.id, sequence: 1, kind: .progress, reference: "other")
                    try db.execute(sql: "UPDATE workerEvents SET body=? WHERE id=?",
                                   arguments: [try Wire.encode(changed), event.id.uuidString])
                default:
                    try db.execute(sql: "UPDATE operations SET stopped=NULL WHERE operation=?",
                                   arguments: [claim.operation.uuidString])
                }
                try #require(db.changesCount == 1)
            }
            #expect(throws: DuskError.conflict) { try f.environment.scan() }
            #expect(!f.portfolio.handoff.available)
            #expect(try f.records.revision == closed.revision)
            return
        }
        #expect(try f.environment.scan() == closed)
        #expect(try f.environment.scan() == closed)
        #expect(f.portfolio.handoff.available)
        #expect(try f.records.dispatch.latest(claim.operation)?.terminal == .succeeded)
        try f.portfolio.database.read { db in
            let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request)
            #expect(receipt?.revision == committed.revision)
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM workerEvents") == 1)
        }
    }

    @Test(arguments: [false, true])
    func failedReceiverStopCannotOverwriteAConflictingEvent(_ conflict: Bool) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let event = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "stop")
        let report = try claim.report(active: true, sequence: 1, events: [event])
        let input = AttemptObservation(report: report, prior: claim)
        try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=ON") }
        #expect(throws: DatabaseError.self) {
            try f.portfolio.observe(claim.id, input, request: UUID(), time: 101)
        }
        try f.portfolio.database.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA query_only=OFF") }
        let other = MaterialEvent(id: event.id, sequence: 1, kind: .progress, reference: "different event")
        let final = try claim.report(terminal: .succeeded, closed: true, sequence: 1, events: conflict ? [other] : [])
        let changed = try AttemptObservation(report: final, proof: claim.proof(.verified, .clear))
        let latest = try f.portfolio.observe(claim.id, changed, request: UUID(), time: 102)
        let saved = try f.environment.scan()
        #expect(try f.environment.scan() == saved)
        let attempt = try #require(saved.dispatch.latest(claim.operation))
        #expect(saved.dispatch.stopped.contains(claim.operation) && f.portfolio.handoff.available)
        if conflict {
            #expect(saved.revision == latest.revision + 1 && attempt.stopObserved && attempt.contact == .incompatible)
            #expect(attempt.terminal == .succeeded && attempt.verified && attempt.acknowledged == 1)
            #expect(saved.dispatch.reservations == latest.dispatch.reservations)
            let row = try f.portfolio.database.read { db in try Row.fetchOne(db, sql: "SELECT body FROM workerEvents") }
            #expect(try row?.body(MaterialEvent.self) == other)
        } else {
            #expect(attempt.stopObserved && attempt.acknowledged == 1)
            #expect(!attempt.active && attempt.terminal == .succeeded && attempt.verified)
            #expect(saved.dispatch.stopped.contains(claim.operation) && f.portfolio.handoff.available)
        }
    }

    @Test func wireLimitsCountUnicodeScalars() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let schema = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/execution.schema.json")
        let document = try JSONSerialization.jsonObject(with: Data(contentsOf: schema))
        let definitions = try #require((document as? [String: Any])?["$defs"] as? [String: [String: Any]])
        func containsRule(_ expected: [String: Any], in rules: [[String: Any]]) -> Bool {
            rules.contains { NSDictionary(dictionary: $0).isEqual(NSDictionary(dictionary: expected)) }
        }
        func property(_ message: String, _ field: String) throws -> [String: Any] {
            let properties = try #require(definitions[message]?["properties"] as? [String: [String: Any]])
            return try #require(properties[field])
        }
        func rules(_ message: String, _ field: String) throws -> [String: Any] {
            let property = try property(message, field)
            guard let reference = property["$ref"] as? String else { return property }
            #expect(reference == "#/$defs/reference")
            return try #require(definitions["reference"])
        }
        func limit(_ message: String, _ field: String) throws -> Int {
            try #require(rules(message, field)["maxLength"] as? Int)
        }
        func matches(_ pattern: String, _ value: String) throws -> Bool {
            let expression = try NSRegularExpression(pattern: pattern)
            let range = NSRange(value.startIndex..<value.endIndex, in: value)
            return expression.firstMatch(in: value, range: range)?.range == range
        }
        let report = try #require(definitions["report"])
        let reportRules = try #require(report["allOf"] as? [[String: Any]])
        #expect(containsRule([
            "if": ["required": ["active"], "properties": ["active": ["const": true]]],
            "then": ["properties": ["disposition": ["const": "accepted"]],
                     "not": ["required": ["result"]]],
        ], in: reportRules))
        #expect(containsRule([
            "if": ["required": ["result"]],
            "then": ["properties": ["disposition": ["const": "accepted"]]],
        ], in: reportRules))
        #expect(containsRule([
            "if": ["required": ["launchClosed"], "properties": ["launchClosed": ["const": true]]],
            "then": ["anyOf": [
                ["properties": ["disposition": ["const": "excluded"]]],
                ["required": ["result"]],
            ]],
        ], in: reportRules))
        #expect(containsRule([
            "if": ["required": ["disposition"], "properties": ["disposition": ["const": "excluded"]]],
            "then": ["properties": ["active": ["const": false], "launchClosed": ["const": true]],
                     "not": ["required": ["result"]]],
        ], in: reportRules))
        let proof = try #require(definitions["proof"])
        let proofRules = try #require(proof["allOf"] as? [[String: Any]])
        #expect(containsRule([
            "if": ["required": ["targetMatches"], "properties": ["targetMatches": ["const": false]]],
            "then": ["properties": ["effect": ["const": "unknown"]]],
        ], in: proofRules))
        let annotation = try limit("capabilities", "annotation")
        let reference = try limit("event", "reference")
        try #require(annotation == 128 && reference == 256)
        #expect(try property("event", "reference")["$ref"] as? String == "#/$defs/reference")
        #expect(try property("proof", "reference")["$ref"] as? String == "#/$defs/reference")
        #expect(try limit("proof", "reference") == reference)
        let referenceRules = try #require(definitions["reference"])
        #expect(referenceRules["$ref"] as? String == "#/$defs/meaningfulText")
        let meaningfulText = try #require(definitions["meaningfulText"])
        #expect(meaningfulText["maxLength"] == nil)
        let noNUL = try #require(meaningfulText["pattern"] as? String)
        let whitespaceOnly = try #require((meaningfulText["not"] as? [String: Any])?["pattern"] as? String)
        #expect(noNUL == "^[^\\u0000]*$")
        #expect(whitespaceOnly == "^[\\u0009-\\u000D\\u0020\\u0085\\u00A0\\u1680\\u2000-\\u200B\\u2028-\\u2029\\u202F\\u205F\\u3000]*$")
        #expect(try matches(noNUL, "ordinary reference"))
        #expect(!(try matches(noNUL, "embedded\u{0000}NUL")))
        #expect(try matches(whitespaceOnly, " \u{0085}\u{200B}"))
        #expect(!(try matches(whitespaceOnly, "\u{FEFF}")))
        let agreement = try #require(definitions["agreement"])
        let agreementProperties = try #require(agreement["properties"] as? [String: [String: Any]])
        #expect(agreementProperties["objective"]?["$ref"] as? String == "#/$defs/meaningfulText")
        for field in ["exclusions", "criteria", "evidence"] {
            #expect(agreementProperties[field]?["$ref"] as? String == "#/$defs/strings")
            #expect(agreementProperties[field]?["minItems"] as? Int == 1)
        }
        #expect(agreementProperties["decisions"]?["$ref"] as? String == "#/$defs/strings")
        #expect(agreementProperties["decisions"]?["minItems"] == nil)
        #expect(agreementProperties["unresolvedDecisions"]?["maxItems"] as? Int == 0)
        let stringItems = try #require(definitions["strings"]?["items"] as? [String: Any])
        #expect(stringItems["$ref"] as? String == "#/$defs/meaningfulText")
        let role = try #require(definitions["role"]?["properties"] as? [String: [String: Any]])
        #expect(role["orchestrator"]?["$ref"] as? String == "#/$defs/meaningfulText")
        #expect(role["roleReference"]?["$ref"] as? String == "#/$defs/meaningfulText")
        let referenceKey = try claim.order.identity
        for text in [" ", "\u{0085}", "\u{200B}", "\u{3000}", "\u{0000}", "a\u{0000}b"] {
            let sampleEvent = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: text)
            let sampleReport = try claim.report(sequence: 1, events: [sampleEvent])
            let sampleProof = EffectObservation(key: referenceKey, effect: .absent, writers: .clear,
                                                reference: text, targetMatches: true)
            #expect(throws: DuskError.identity) { try sampleReport.validate(for: claim.order) }
            #expect(throws: DuskError.identity) { try sampleProof.validate(for: claim.order) }
        }
        let preservedReference = "\u{FEFF}"
        let preservedEvent = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: preservedReference)
        let preservedReport = try claim.report(sequence: 1, events: [preservedEvent])
        let preservedProof = EffectObservation(key: referenceKey, effect: .absent, writers: .clear,
                                               reference: preservedReference, targetMatches: true)
        #expect(throws: Never.self) { try preservedReport.validate(for: claim.order) }
        #expect(throws: Never.self) { try preservedProof.validate(for: claim.order) }
        for unit in ["a", "é", "e\u{301}", "🌙"] {
            for extra in ["", "x"] {
                let note = String(repeating: unit, count: annotation / unit.unicodeScalars.count) + extra
                let caps = ReceiverCapabilities(major: 1, host: claim.order.host, features: [.inspect],
                                                responsibilities: [], annotation: note)
                #expect(caps.supports(claim.order, requiring: [.inspect]) == extra.isEmpty)
                let text = String(repeating: unit, count: reference / unit.unicodeScalars.count) + extra
                let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: text)
                let report = try claim.report(sequence: 1, events: [event])
                let proof = try EffectObservation(key: claim.order.identity, effect: .absent, writers: .clear,
                                                  reference: text, targetMatches: true)
                if extra.isEmpty {
                    #expect(throws: Never.self) { try report.validate(for: claim.order) }
                    #expect(throws: Never.self) { try proof.validate(for: claim.order) }
                } else {
                    #expect(throws: DuskError.identity) { try report.validate(for: claim.order) }
                    #expect(throws: DuskError.identity) { try proof.validate(for: claim.order) }
                }
            }
        }
    }

    @Test(arguments: [ReceiverReport.Interruption.worker, .unexplained])
    func stopPreservesTheOriginalInterruption(_ cause: ReceiverReport.Interruption) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        var report = try claim.report(terminal: .interrupted, closed: true)
        report.interruption = cause
        let held = try AttemptObservation(report: report, proof: claim.proof(.unknown, .present))
        try f.portfolio.observe(claim.id, held, request: UUID(), time: 101)
        try f.submit(.stop(StopOperation(operation: claim.operation)))
        var stopped = try claim.report(terminal: .interrupted, closed: true, stopped: true)
        stopped.interruption = .owner
        #expect(throws: DuskError.conflict) {
            try f.portfolio.observe(claim.id, AttemptObservation(report: stopped), request: UUID(), time: 102)
        }
        stopped.interruption = cause
        let current = try f.records
        let closed = try #require(current.dispatch.latest(claim.operation))
        var reply = try current.dispatch.observation(for: closed, proof: claim.proof(.unknown, .clear))
        reply.report = stopped
        reply.controlPending = current.requiresControl(closed)
        let saved = try f.portfolio.observe(claim.id, reply, request: UUID(), time: 103)
        let view = try OperationInspection(saved, operation: claim.operation, at: 103)
        let last = try #require(view.attempts.last)
        #expect(last.interruption == cause && last.controlDelivered && last.cleared)
        #expect(view.clarificationRequired == (cause == .unexplained))
        #expect(saved.dispatch.reservations.isEmpty && view.pendingControls.isEmpty)
    }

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

    @Test func nonblockingFrameWriteAdvancesOnlyThroughAcceptedBytes() throws {
        let frame = Data("inspection\n".utf8)
        var requested = [Int]()
        var received = Data()
        try LocalReceiver.sendFrame(frame) { pointer, remaining in
            let count = requested.isEmpty ? 3 : remaining
            requested.append(remaining)
            received.append(Data(bytes: pointer, count: count))
            return count
        }
        #expect(requested == [frame.count, frame.count - 3])
        #expect(received == frame)

        var fullWrites = 0
        try LocalReceiver.sendFrame(frame) { pointer, remaining in
            fullWrites += 1
            #expect(Data(bytes: pointer, count: remaining) == frame)
            return remaining
        }
        #expect(fullWrites == 1)
    }

    @Test(arguments: [0, -1, 100])
    func nonblockingFrameWriteStopsWhenSendCannotAdvance(_ result: Int) throws {
        let frame = Data("inspection\n".utf8)
        var calls = 0
        #expect(throws: DuskError.uncertain) {
            try LocalReceiver.sendFrame(frame) { _, _ in
                calls += 1
                return result
            }
        }
        #expect(calls == 1)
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

extension DispatchWire {
    @Test(arguments: ["accepted", "excluded", "unknown", "interrupted", "ended", "reconstructed"])
    func overlappingPagesKeepCompatibleFacts(_ order: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "earlier")
            let tail = MaterialEvent(id: UUID(), sequence: 2, kind: .evidence, reference: "later")
            let excluded = order == "excluded"
            let unknown = excluded || order == "accepted" || order == "unknown"
            let newer = try claim.report(excluded ? .excluded : order == "unknown" ? .unknown : .accepted,
                                         active: !unknown, closed: excluded, sequence: 2, events: [tail])
            let current = try f.portfolio.observe(claim.id, AttemptObservation(report: newer), request: UUID(), time: 101)
            let interrupted = order == "interrupted" || order == "reconstructed"
            let reconstructed = order == "reconstructed"
            let page = try ReceiverReport(
                major: 1, key: claim.order.identity, disposition: unknown ? .unknown : .accepted, active: false,
                result: interrupted ? .interrupted : nil, launchClosed: interrupted, stopped: false,
                highWater: order == "ended" ? 2 : 1, stream: order == "ended" ? .ended : .open,
                observationGap: true, events: reconstructed ? [] : [event],
                interruption: reconstructed ? .reconstructed : interrupted ? .worker : nil)
            let input = AttemptObservation(report: page, prior: claim)
            saved = try f.portfolio.observe(claim.id, input, request: UUID(), time: 102)
            let last = try #require(saved.dispatch.latest(claim.operation))
            #expect(last.delivery == current.dispatch.latest(claim.operation)?.delivery)
            #expect(last.highWater == 2 && last.acknowledged == (reconstructed ? 0 : 2))
            #expect(last.observationGap == !reconstructed && !last.controlDelivered && !last.stopObserved)
            #expect(last.stream == (order == "ended" || excluded ? .ended : .open))
            #expect(last.launchClosed == (excluded || order == "interrupted"))
            #expect(last.terminal == (order == "interrupted" ? .interrupted : nil))
            if interrupted {
                #expect(last.interruption == page.interruption && last.active == reconstructed)
                #expect(last.sawReconstructedInterruption == (reconstructed ? true : nil))
            }
            #expect(!last.cleared && !last.provenUnsent)
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test func olderPageNeedsAMatchingHistoryAndConsistentEvents() throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "batch")
        let page = try claim.report(active: true, sequence: 2, events: [event])
        let running = try f.portfolio.observe(claim.id, AttemptObservation(report: page), request: UUID(), time: 101)
        let prior = try #require(running.dispatch.latest(claim.operation))
        var terminal = try claim.report(terminal: .interrupted, closed: true, sequence: 3)
        terminal.interruption = .worker
        let closed = try f.portfolio.observe(claim.id, AttemptObservation(report: terminal), request: UUID(), time: 102)
        let last = try #require(closed.dispatch.latest(claim.operation))
        var cause = try claim.report(terminal: .interrupted, closed: true, stopped: true, sequence: 3)
        cause.interruption = .owner
        for report in [
            try claim.report(.excluded, closed: true, sequence: 3), try claim.report(terminal: .failed, sequence: 2),
            cause, try claim.report(active: true, sequence: 1), try claim.report(active: true, sequence: 4),
            try claim.report(terminal: .interrupted, closed: true, sequence: 2),
        ] {
            #expect(throws: DuskError.conflict) {
                try f.portfolio.observe(claim.id, AttemptObservation(report: report, prior: prior), request: UUID(), time: 103)
            }
        }
        for changed in [
            MaterialEvent(id: event.id, sequence: 1, kind: .progress, reference: "other"),
            MaterialEvent(id: UUID(), sequence: 1, kind: event.kind, reference: event.reference),
            MaterialEvent(id: event.id, sequence: 2, kind: event.kind, reference: event.reference),
        ] {
            let report = try claim.report(active: true, sequence: 2, events: [changed])
            #expect(throws: DuskError.conflict) {
                try f.portfolio.observe(claim.id, AttemptObservation(report: report, prior: prior), request: UUID(), time: 103)
            }
        }
        for captured in [nil, last] {
            #expect(throws: DuskError.conflict) {
                try f.portfolio.observe(claim.id, AttemptObservation(report: page, prior: captured), request: UUID(), time: 103)
            }
        }
        #expect(try f.records == closed)

        let missing = MaterialEvent(id: UUID(), sequence: 2, kind: .evidence, reference: "late")
        let older = try claim.report(active: true, sequence: 2, events: [missing])
        let request = UUID()
        let input = AttemptObservation(report: older, prior: prior)
        let saved = try f.portfolio.observe(claim.id, input, request: request, time: 104)
        try f.portfolio.database.read { db in
            let receipt = try #require(try Receipts.find(db, caller: OwnerID.dispatcher, id: request))
            let row = try #require(try Row.fetchOne(db, sql: """
                SELECT normalized, body FROM receipts JOIN evidence USING(revision) WHERE revision=?
                """, arguments: [saved.revision]))
            let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
            let facts = try row.body(DispatchEvidence.self)
            try #require(facts.report == older && facts.retainedLateReply == true)
            func replay(_ evidence: DispatchEvidence) throws {
                var ledger = closed.dispatch
                try record.validate(in: db, history: saved.history, revision: saved.revision, receipt: receipt,
                                    evidence: Wire.encode(evidence), prior: &ledger)
            }
            try replay(facts)
            var altered = facts
            altered.retainedLateReply = nil
            #expect(throws: DuskError.conflict) { try replay(altered) }
            altered = facts
            altered.report = try claim.report(terminal: .failed, sequence: 2, events: [missing])
            #expect(throws: DuskError.conflict) { try replay(altered) }
            let changed = MaterialEvent(id: missing.id, sequence: 2, kind: .evidence, reference: "changed")
            altered.report = try claim.report(active: true, sequence: 2, events: [changed])
            #expect(throws: DuskError.incompatible) { try replay(altered) }
        }
    }

    @Test(arguments: ["intact", "time", "report", "proof", "event"])
    func lostObservationReplyRequiresItsOwnReceipt(_ change: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let before = try f.records
        let prior = try #require(before.dispatch.latest(claim.operation))
        let proof = try claim.proof(.verified, .present)
        let event = MaterialEvent(id: UUID(), sequence: 1, kind: .evidence, reference: "effect")
        var input = before.dispatch.observation(for: prior, proof: proof)
        input.report = try prior.report(terminal: .succeeded, closed: true, sequence: 1, events: [event])
        let request = UUID()
        let lost = DispatchObserver { point, _, _ in
            if point == .received { throw DuskError.uncertain }
        }
        #expect(throws: DuskError.uncertain) {
            try f.portfolio.observe(claim.id, input, request: request, time: 101, observer: lost)
        }
        let committed = try f.records
        #expect(!f.portfolio.handoff.available && committed.dispatch.proofHolds[claim.id]?.proof == proof)
        if change != "intact" {
            try f.portfolio.database.write { db in
                if change == "event" {
                    let other = MaterialEvent(id: event.id, sequence: 1, kind: .evidence, reference: "different")
                    try db.execute(sql: "UPDATE workerEvents SET body=? WHERE id=?",
                                   arguments: [try Wire.encode(other), event.id.uuidString])
                } else if change == "time" {
                    let changed = DispatchRecord(key: proof.key, source: before.revision, time: 102, kind: .observation)
                    try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?",
                                   arguments: [try Wire.encode(changed), committed.revision])
                } else {
                    let bytes = try #require(try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                                              arguments: [committed.revision]))
                    var evidence = try Wire.decode(DispatchEvidence.self, from: bytes)
                    if change == "proof" { evidence.proof = try claim.proof(.partial, .present) }
                    else { evidence.report = try claim.report(terminal: .succeeded, closed: true) }
                    try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?",
                                   arguments: [try Wire.encode(evidence), committed.revision])
                }
                try #require(db.changesCount == 1)
            }
            #expect(throws: DuskError.conflict) { try f.environment.scan() }
            #expect(!f.portfolio.handoff.available)
        } else {
            #expect(try f.environment.scan() == committed)
            #expect(try f.environment.scan() == committed)
            #expect(f.portfolio.handoff.available && committed.revision == before.revision + 1)
        }
        #expect(try f.records.revision == committed.revision)
    }
}

extension DispatchWire {
    @Test(arguments: [false, true])
    func eventCollisionKeepsTheIndependentProof(_ stop: Bool) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "saved")
            let terminal = try claim.report(terminal: .succeeded, closed: true, sequence: 1, events: [event])
            let seed = try AttemptObservation(report: terminal, proof: claim.proof(.ambiguous, .clear))
            let before = try f.portfolio.observe(claim.id, seed, request: UUID(), time: 101)
            let changed = MaterialEvent(id: event.id, sequence: 1, kind: stop ? .stop : .progress, reference: "changed")
            let proof = try claim.proof(.verified, .present)
            var input = before.dispatch.observation(for: before.dispatch.attempts[0], proof: proof)
            input.report = try claim.report(terminal: .succeeded, closed: true, stopped: true, sequence: 1, events: [changed])
            input.reportedThrough = 1
            saved = try f.portfolio.observe(claim.id, input, request: UUID(), time: 102)
            #expect(try f.environment.scan() == saved)
            #expect(f.portfolio.handoff.available && f.portfolio.handoff.pendingStops.isEmpty)
            #expect(saved.dispatch.stopped.contains(claim.operation) == stop)
            let last = saved.dispatch.attempts[0]
            #expect(last.verified && last.independentEffect == proof && saved.dispatch.proofHolds[claim.id]?.proof == proof)
            #expect(last.reportedThrough == 0 && !last.controlDelivered && last.stopObserved == stop)
            #expect(last.contact == .incompatible)
            #expect(saved.revision == before.revision + 1)
            try f.portfolio.database.read { db in
                let row = try #require(try Row.fetchOne(db, sql: "SELECT body FROM workerEvents WHERE sequence=1"))
                #expect(try row.body(MaterialEvent.self) == event)
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(arguments: ["unknownAck", "unknownOrdinary", "endedAck", "endedOrdinary", "active",
                      "digest", "unmarked", "sequence", "otherAttempt"])
    func historicalLateReceiptsRequireTheOriginalDigest(_ sample: String) throws {
        try checkHistoricalPage(sample)
    }

    @Test(.serialized, arguments: [ReceiverReport.Disposition.accepted, .excluded], [ReceiverReport.Stream.open, .unknown])
    func historicalStreamAcknowledgmentsKeepTheirExactDigest(_ delivery: ReceiverReport.Disposition,
                                                             _ stream: ReceiverReport.Stream) throws {
        for water in [0, 1] {
            for sample in ["olderAck", "olderOrdinary"] {
                try checkHistoricalPage(sample, delivery: delivery, stream: stream, water: water)
            }
        }
    }

    private func checkHistoricalPage(_ sample: String, delivery: ReceiverReport.Disposition = .accepted,
                                     stream: ReceiverReport.Stream = .unknown, water: Int = 0) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let result: ReceiverReport.Result? = delivery == .accepted ? .succeeded : nil
            let terminal = try claim.report(delivery, terminal: result, closed: true, sequence: water)
            let closed = AttemptObservation(report: terminal, prior: claim)
            let before = try f.portfolio.observe(claim.id, closed, request: UUID(), time: 101)
            let key = try claim.order.identity
            let ended = sample.hasPrefix("ended")
            let active = sample == "active"
            let stopped = !sample.hasSuffix("Ordinary") && !active
            let page = ReceiverReport(major: 1, key: key, disposition: delivery, active: active,
                                      result: active ? nil : result, launchClosed: !active, stopped: stopped,
                                      highWater: sample == "sequence" ? 1 : 0, stream: active ? .open : ended ? .ended : stream,
                                      observationGap: false, events: [])
            let proof = EffectObservation(key: key, effect: .unknown, writers: .present, reference: "old sample", targetMatches: true)
            // The old writer retained the page but omitted late activity and
            // ignored acknowledgments on older pages after the stream ended.
            var attempt = before.dispatch.attempts[0]
            attempt.controlDelivered = ended && stopped
            let digest = try attempt.stateDigest
            let evidence = DispatchEvidence(stateDigest: sample == "digest" ? String(repeating: "0", count: 64) : digest,
                                            report: page, proof: proof, contact: .connected, delivery: attempt.delivery,
                                            acknowledged: 0, reportedThrough: 0, reservations: attempt.resources,
                                            retainedLateReply: sample == "unmarked" ? nil : true, proofAfterClosure: !active)
            let other = AttemptKey(history: key.history, operation: key.operation, attempt: UUID(), digest: key.digest)
            let record = DispatchRecord(key: sample == "otherAttempt" ? other : key, source: before.revision,
                                        time: 102, kind: .observation)
            let revision = before.revision + 1
            let reply = Reply(.committed, "Dispatch evidence recorded.", requestID: UUID(),
                              reference: claim.operation.uuidString, revision: revision)
            try f.portfolio.database.write { db in
                try db.execute(sql: "UPDATE portfolio SET revision=? WHERE revision=?", arguments: [revision, before.revision])
                try #require(db.changesCount == 1)
                try Receipts.insert(db, caller: OwnerID.dispatcher, normalized: Wire.encode(record), reply: reply)
                try db.execute(sql: "INSERT INTO evidence VALUES (?, ?)", arguments: [revision, try Wire.encode(evidence)])
                try db.execute(sql: "UPDATE attempts SET body=? WHERE id=?", arguments: [try Wire.encode(attempt), claim.id.uuidString])
                try #require(db.changesCount == 1)
            }
            saved = try f.records
            file = f.fixture
        }
        if ["digest", "unmarked", "sequence", "otherAttempt"].contains(sample) {
            #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
        } else {
            #expect(try Portfolio(file.reference).load() == saved)
        }
    }

    @Test(arguments: [false, true])
    func rejectedAcceptanceCannotVerifyAnEffect(_ excluded: Bool) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let prior = try excluded ? f.exclude(claim) : claim
            let before = try f.records
            let proof = try claim.proof(.verified, .present)
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .evidence, reference: "first")
            let other = MaterialEvent(id: UUID(), sequence: 1, kind: .evidence, reference: "different")
            var input = before.dispatch.observation(for: prior, proof: proof)
            input.report = try claim.report(terminal: .succeeded, closed: true, stopped: true, sequence: 1, events: [event, other])
            try f.portfolio.observe(claim.id, input, request: UUID(), time: 101)
            saved = try f.records
            let last = saved.dispatch.attempts[0]
            #expect(last.independentEffect == proof && !last.verified && last.acceptedAt == nil)
            #expect(last.delivery == prior.delivery && last.launchClosed == prior.launchClosed && last.terminal == nil)
            #expect(!last.controlDelivered && last.acknowledged == 0 && last.highWater == 0)
            #expect(saved.dispatch.reservations == before.dispatch.reservations)
            #expect(saved.dispatch.proofHolds[claim.id]?.proof == (excluded ? proof : nil))
            let count = try f.portfolio.database.read { db in
                try Int.fetchOne(db, sql: "SELECT count(*) FROM workerEvents")
            }
            #expect(count == 0)
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }
}

extension DispatchWire {
    @Test(.serialized, arguments: [false, true], ["empty", "prior", "repeated", "removed", "changed", "wrongRevision"])
    func eventsBelongToTheReceiptThatFirstStoredThem(_ delayed: Bool, _ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .evidence, reference: "work")
            let prior = sample == "prior" || sample == "repeated"
            let active = try claim.report(active: true, sequence: prior ? 1 : 0, events: prior ? [event] : [])
            let before = try f.portfolio.observe(claim.id, AttemptObservation(report: active), request: UUID(), time: 101)
            let water = sample == "empty" ? 0 : 1
            let events = sample == "prior" || water == 0 ? [] : [event]
            var input = try before.dispatch.observation(for: before.dispatch.attempts[0], proof: claim.proof(.verified, .clear))
            input.report = try claim.report(terminal: .succeeded, closed: true, sequence: water, events: events)
            input.reportedThrough = prior ? 1 : 0
            input.proofRequest = UUID()
            input.proofTime = delayed ? 104 : 103
            saved = try f.portfolio.observe(claim.id, input, request: UUID(), time: 103)
            try #require(saved.revision == before.revision + (delayed ? 2 : 1))
            #expect(saved.dispatch.attempts[0].acknowledged == water)
            if sample == "removed" || sample == "changed" || sample == "wrongRevision" {
                try f.portfolio.database.write { db in
                    if sample == "wrongRevision" {
                        try db.execute(sql: "UPDATE workerEvents SET revision=?", arguments: [before.revision])
                    } else {
                        let revision = before.revision + 1
                        let row = try #require(try Row.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                                               arguments: [revision]))
                        var evidence = try row.body(DispatchEvidence.self)
                        let other = MaterialEvent(id: event.id, sequence: 1, kind: .evidence, reference: "changed")
                        evidence.report = try claim.report(terminal: .succeeded, closed: true, sequence: water,
                                                           events: sample == "removed" ? [] : [other])
                        try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?",
                                       arguments: [try Wire.encode(evidence), revision])
                    }
                    try #require(db.changesCount == 1)
                }
            }
            file = f.fixture
        }
        if ["empty", "prior", "repeated"].contains(sample) {
            #expect(try Portfolio(file.reference).load() == saved)
        } else {
            #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
        }
    }
}

extension DispatchWire {
    @Test(.serialized, arguments: ["id", "sequence", "compatible"], ["progress", "proof", "stop", "both"])
    func recoveryResolvesOnlyTheQueuedPage(_ collision: String, _ contents: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let stop = contents == "stop" || contents == "both"
            let proof = contents == "proof" || contents == "both"
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: stop ? .stop : .progress, reference: "delayed")
            let page = try claim.report(active: true, sequence: 1, events: [event])
            let early = try claim.proof(.verified, .clear)
            let input = AttemptObservation(report: page, proof: proof ? early : nil, prior: claim)
            let request = UUID()
            let gate = f.portfolio.handoff
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) {
                try f.portfolio.observe(claim.id, input, request: request, time: 101)
            }
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            try #require(!gate.available && gate.pendingObservations.first?.request == request)
            let other = MaterialEvent(id: collision == "id" ? event.id : UUID(), sequence: 1, kind: .progress, reference: "new")
            let terminal = try claim.report(terminal: .succeeded, closed: true, sequence: 1,
                                            events: collision == "compatible" ? [] : [other])
            let later = AttemptObservation(report: terminal, proof: early)
            let latest = try f.portfolio.observe(claim.id, later, request: UUID(), time: 102)
            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingObservations.isEmpty)
            #expect(try gate.starting(UUID()) { _ in true })
            let last = saved.dispatch.attempts[0]
            #expect(last.terminal == .succeeded && last.verified && last.acknowledged == 1)
            #expect(last.stopObserved == stop && saved.dispatch.stopped.contains(claim.operation) == stop)
            #expect(saved.dispatch.reservations == latest.dispatch.reservations)
            if collision != "compatible" && contents == "progress" {
                #expect(saved == latest)
                #expect(throws: DuskError.conflict) {
                    try f.portfolio.observe(claim.id, input, request: UUID(), time: 103)
                }
                #expect(gate.available)
            }
            try f.portfolio.database.read { db in
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents")
                #expect(try rows.map { try $0.body(MaterialEvent.self) } == [collision == "compatible" ? event : other])
                let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request)
                #expect((receipt != nil) == (collision == "compatible" || stop || proof))
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }

    @Test(.serialized, arguments: ["missing", "missingEvent", "changed", "probe"])
    func rejectedProgressStillRequiresIntactHistoryAndWritableStorage(_ sample: String) throws {
        let f = try AdmissionFixture()
        try f.admit()
        try f.submit(f.assignment())
        let claim = try f.claim()
        let disputed = MaterialEvent(id: UUID(), sequence: 2, kind: .progress, reference: "disputed")
        let first = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "not committed")
        let page = try claim.report(active: true, sequence: 2, events: [first, disputed])
        let request = UUID()
        let gate = f.portfolio.handoff
        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
        #expect(throws: DatabaseError.self) {
            try f.portfolio.observe(claim.id, AttemptObservation(report: page, prior: claim), request: request, time: 101)
        }
        try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
        let actual = MaterialEvent(id: disputed.id, sequence: 2, kind: .progress, reference: "committed")
        let report = try claim.report(active: true, sequence: 2, events: [actual])
        let saved = try f.portfolio.observe(claim.id, AttemptObservation(report: report), request: UUID(), time: 102)
        if sample == "probe" {
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) { try f.environment.scan() }
            #expect(!gate.available)
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingObservations.isEmpty)
        } else {
            try f.portfolio.database.write { db in
                if sample == "missing" {
                    try db.execute(sql: "DELETE FROM evidence WHERE revision=?", arguments: [saved.revision])
                } else if sample == "missingEvent" {
                    try db.execute(sql: "DELETE FROM workerEvents WHERE revision=?", arguments: [saved.revision])
                } else {
                    let change = MaterialEvent(id: actual.id, sequence: 2, kind: .progress, reference: "unbound")
                    try db.execute(sql: "UPDATE workerEvents SET body=?", arguments: [try Wire.encode(change)])
                }
                try #require(db.changesCount == 1)
            }
            #expect(throws: DuskError.incompatible) { try f.environment.scan() }
            #expect(!gate.available && gate.pendingObservations.first?.request == request)
        }
        #expect(try f.records == saved)
        let count = try f.portfolio.database.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM workerEvents") }
        #expect(count == (sample == "missingEvent" ? 0 : 1))
    }
}

extension DispatchWire {
    @Test(.serialized, arguments: [
        ("missing", "failed"), ("missing", "interrupted"), ("missing", "succeeded"),
        ("matching", "failed"), ("matching", "interrupted"), ("matching", "succeeded"),
        ("empty", "failed"), ("empty", "interrupted"), ("empty", "excluded"), ("empty", "succeeded")
    ])
    func recoverySettlesOnlyContradictedTerminalPages(_ events: String, _ outcome: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let unrelated = try f.assignAnotherReview()
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: .progress, reference: "finished")
            let window = events == "empty" ? [] : [event]
            let page = try claim.report(terminal: .succeeded, closed: true, sequence: window.count, events: window)
            let input = AttemptObservation(report: page, prior: claim)
            let request = UUID()
            let gate = f.portfolio.handoff
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) {
                try f.portfolio.observe(claim.id, input, request: request, time: 101)
            }
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            let pending = try #require(gate.pendingObservations.first)
            #expect(!gate.available && pending.request == request && pending.time == 101 && pending.input == input)
            var later = try claim.report(outcome == "excluded" ? .excluded : .accepted,
                                         terminal: ReceiverReport.Result(rawValue: outcome), closed: true,
                                         stopped: events == "empty", sequence: window.count,
                                         events: events == "matching" ? window : [])
            if outcome == "interrupted" { later.interruption = .worker }
            let proof = try claim.proof(events == "empty" ? .absent : .verified, .clear)
            let latest = try f.portfolio.observe(claim.id, AttemptObservation(report: later, proof: proof),
                                                  request: UUID(), time: 102)
            let compatible = outcome == "succeeded"
            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingObservations.isEmpty)
            #expect(saved.dispatch.reservations == latest.dispatch.reservations)
            if compatible { #expect(saved.revision == latest.revision + 1) }
            else { #expect(saved == latest) }
            let count = events == "matching" || (compatible && events == "missing") ? 1 : 0
            #expect(saved.dispatch.attempts[0].acknowledged == count)
            try f.portfolio.database.read { db in
                let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request)
                #expect((receipt != nil) == compatible)
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents")
                #expect(try rows.map { try $0.body(MaterialEvent.self) } == (count == 1 ? [event] : []))
            }
            let plan = try #require(try saved.nextClaim(at: 103, id: UUID(), capacity: 1, supports: { $0.operation == unrelated }))
            let after = try f.portfolio.claim(plan, capacity: 1, supports: { $0.operation == unrelated },
                                              request: UUID(), now: { 103 })
            #expect(after.dispatch.latest(unrelated) == plan.attempt)
            file = f.fixture
        }
        let reopened = try Portfolio(file.reference).load()
        #expect(reopened.dispatch.attempts.first == saved.dispatch.attempts.first)
        #expect(reopened.revision == saved.revision + 1)
    }
}

extension DispatchWire {
    @Test(.serialized, arguments: ["missing", "matching", "interrupted", "compatible", "stop", "proof", "id", "sequence"])
    func recoveryDistinguishesRedeliveryFromConflictingSiblings(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let event = MaterialEvent(id: UUID(), sequence: 1, kind: sample == "stop" ? .stop : .progress, reference: "held")
            let conflicting = sample == "id" || sample == "sequence"
            let sibling = conflicting ? MaterialEvent(id: sample == "id" ? event.id : UUID(),
                                                       sequence: sample == "id" ? 2 : 1,
                                                       kind: .progress, reference: "changed") : event
            let high = sibling.sequence
            let page = try claim.report(terminal: .succeeded, closed: true, sequence: high, events: [event, sibling])
            let early = try claim.proof(.verified, .clear)
            let input = AttemptObservation(report: page, proof: sample == "proof" ? early : nil, prior: claim)
            let request = UUID()
            let gate = f.portfolio.handoff
            if conflicting {
                let before = try f.records
                #expect(throws: DuskError.conflict) {
                    try f.portfolio.observe(claim.id, input, request: request, time: 101)
                }
                #expect(gate.available && gate.pendingObservations.isEmpty)
                #expect(try f.records == before)
                return
            }
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            #expect(throws: DatabaseError.self) {
                try f.portfolio.observe(claim.id, input, request: request, time: 101)
            }
            try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            let pending = try #require(gate.pendingObservations.first)
            try #require(pending.request == request && pending.input == input && !gate.available)
            let result: ReceiverReport.Result = sample == "compatible" ? .succeeded : sample == "interrupted" ? .interrupted : .failed
            var later = try claim.report(terminal: result, closed: true, sequence: high, events: sample == "matching" ? [event] : [])
            if result == .interrupted { later.interruption = .worker }
            let control = try AttemptObservation(report: later, proof: claim.proof(.absent, .clear))
            let current = try f.portfolio.observe(claim.id, control, request: UUID(), time: 102)

            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingObservations.isEmpty)
            #expect(try gate.starting(UUID()) { _ in true })
            let last = saved.dispatch.attempts[0]
            let retained = sample == "compatible" || sample == "stop" || sample == "proof"
            let stored = sample == "matching" || sample == "compatible"
            #expect(last.terminal == result && last.acknowledged == (stored ? 1 : 0))
            #expect(last.stopObserved == (sample == "stop") && saved.dispatch.stopped.contains(claim.operation) == last.stopObserved)
            #expect(last.independentEffect == input.proof && saved.dispatch.reservations == current.dispatch.reservations)
            #expect(saved.revision == current.revision + (retained ? 1 : 0))
            try f.portfolio.database.read { db in
                let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request)
                #expect((receipt != nil) == retained)
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents")
                #expect(try rows.map { try $0.body(MaterialEvent.self) } == (stored ? [event] : []))
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }
}

extension DispatchWire {
    @Test(.serialized, arguments: ["empty", "event", "stop"], [false, true])
    func recoverySettlesARegressingPageBehindAWriterWarning(_ content: String, _ proof: Bool) throws {
        for control in [false, true] {
            for high in [15, 16] {
                do {
                    try checkQueuedPage(content, proof: proof, control: control, high: high)
                } catch {
                    Issue.record(error, "control \(control), watermark \(high)")
                }
            }
        }
    }

    @Test(.serialized, arguments: ["terminal", "disposition", "malformed", "duplicate", "id", "sequence",
                                   "prefix", "missing", "origin", "continuation", "reverse", "probe"])
    func recoveryRequiresAConclusivePageRejection(_ sample: String) throws {
        try checkQueuedPage(sample, proof: false, control: true, high: sample == "reverse" ? 16 : 15)
    }

    private func checkQueuedPage(_ sample: String, proof: Bool, control: Bool, high: Int) throws {
        let file: Fixture
        let saved: Records
        do {
            var f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let prefix = (1...13).map { MaterialEvent(id: UUID(), sequence: $0, kind: .progress, reference: "stored") }
            let closed = sample == "terminal"
            let first = try claim.report(active: !closed, terminal: closed ? .failed : nil, closed: closed,
                                         sequence: 16, events: prefix)
            let start = try f.portfolio.observe(claim.id, AttemptObservation(report: first), request: UUID(), time: 101)
            let prior = start.dispatch.attempts[0]
            try #require(prior.acknowledged == 13 && prior.highWater == 16)
            f.time = 102
            try #require(f.submit(.stop(StopOperation(operation: claim.operation))).kind == .committed)
            let trigger = UUID(), request = UUID()
            let warning = try claim.proof(.unknown, .present)
            let status = try claim.report(active: !closed, terminal: closed ? .failed : nil, closed: closed,
                                          stopped: true, sequence: 16)
            let blocked = AttemptObservation(report: control ? status : nil, proof: warning,
                                             contact: control ? .connected : .unavailable,
                                             reportedThrough: control ? 13 : nil, receiverPrior: prior, prior: prior,
                                             proofRequest: control ? UUID() : nil, proofTime: 103,
                                             priorHoldRevision: 0, controlPending: true)
            let stop = sample == "stop"
            let event = MaterialEvent(id: UUID(), sequence: 14, kind: stop ? .stop : .progress, reference: "delayed page")
            var events = sample == "empty" ? [] : [event]
            if sample == "duplicate" { events.append(event) }
            if sample == "id" || sample == "sequence" {
                events.append(MaterialEvent(id: sample == "id" ? event.id : UUID(), sequence: sample == "id" ? 15 : 14,
                                            kind: .progress, reference: "conflict"))
            }
            let page: ReceiverReport = switch sample {
            case "terminal": try claim.report(terminal: .succeeded, closed: true, sequence: 16)
            case "disposition": try claim.report(.excluded, closed: true, sequence: 16)
            case "malformed": try claim.report(active: true, terminal: .failed, sequence: high)
            default: try claim.report(active: true, sequence: high, events: events)
            }
            let independent = try claim.proof(.verified, .present)
            let input = AttemptObservation(report: page, proof: proof ? independent : nil,
                                           reportedThrough: sample == "prefix" ? 12 : 13, receiverPrior: prior, prior: prior,
                                           proofRequest: sample == "continuation" ? trigger : (proof ? UUID() : nil),
                                           proofTime: proof ? 104 : nil, priorHoldRevision: 0, controlPending: true)
            let p = f.portfolio
            let gate = p.handoff
            let reverse = sample == "reverse"
            try p.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
            if reverse {
                #expect(throws: DatabaseError.self) { try p.observe(claim.id, input, request: request, time: 104) }
            }
            #expect(throws: DatabaseError.self) { try p.observe(claim.id, blocked, request: trigger, time: 103) }
            try p.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            if !reverse {
                #expect(throws: DuskError.storage) { try p.observe(claim.id, input, request: request, time: 104) }
            }
            let order = reverse ? [request, trigger] : [trigger, request]
            try #require(!gate.available && gate.pendingObservations.map(\.request) == order)
            if sample == "missing" || sample == "origin" {
                try p.database.write { db in
                    if sample == "missing" {
                        try db.execute(sql: "DELETE FROM evidence WHERE revision=?", arguments: [start.revision])
                    } else {
                        try db.execute(sql: "UPDATE workerEvents SET revision=? WHERE sequence=1", arguments: [start.revision - 1])
                    }
                    try #require(db.changesCount == 1)
                }
                #expect(throws: DuskError.incompatible) { try f.environment.scan() }
                #expect(!gate.available && gate.pendingObservations.map(\.request) == order)
                return
            }
            if sample == "probe" {
                try p.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                #expect(throws: DatabaseError.self) { try f.environment.scan() }
                #expect(!gate.available && gate.pendingObservations.map(\.request) == order)
                try p.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
            }
            if ["malformed", "id", "sequence", "prefix", "continuation"].contains(sample) {
                let error: DuskError = sample == "malformed" ? .identity : .conflict
                for _ in 0..<2 { #expect(throws: error) { try f.environment.scan() } }
                #expect(gate.pendingObservations.map(\.request) == [request] && !gate.available)
                #expect(try f.records.dispatch.attempts[0].acknowledged == 13)
                return
            }
            saved = try f.environment.scan()
            #expect(try f.environment.scan() == saved)
            #expect(gate.available && gate.pendingObservations.isEmpty)
            #expect(try gate.starting(UUID()) { _ in true })
            let last = saved.dispatch.attempts[0]
            let added = high == 16 && !events.isEmpty
            #expect(last.acknowledged == (added ? 14 : 13) && last.highWater == 16)
            #expect(last.terminal == prior.terminal && last.delivery == prior.delivery && last.controlDelivered == control)
            #expect(last.stopObserved == stop && saved.dispatch.stopped.contains(claim.operation))
            #expect(last.independentEffect == (proof ? independent : nil))
            #expect(saved.dispatch.reservations == start.dispatch.reservations)
            try p.database.read { db in
                let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request)
                #expect((receipt != nil) == (added || stop || proof || high == 16))
                #expect(try Receipts.find(db, caller: OwnerID.dispatcher, id: trigger) != nil)
                let rows = try Row.fetchAll(db, sql: "SELECT body FROM workerEvents ORDER BY sequence")
                #expect(try rows.map { try $0.body(MaterialEvent.self) } == prefix + (added ? [event] : []))
            }
            file = f.fixture
        }
        #expect(try Portfolio(file.reference).load() == saved)
    }
}
