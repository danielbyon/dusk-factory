import Darwin
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct DispatchMigration {
    @Test func newDoubtAboutAReplacedOperationSurvivesReopening() throws {
        let file: Fixture
        let prior: Attempt
        let next: Attempt
        do {
            let f = try AdmissionFixture()
            try f.admit()
            let original = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 128)
            let initial = try Change.authorizeAssignment(f.explicitPermission(until: 500, scratch: original))
            try #require(f.controlled(initial, scope: original).kind == .committed)
            prior = try f.exclude(f.claim())
            let scratch = ScratchScope(run: original.run, resource: UUID(), maximumBytes: 128)
            let grant = try f.explicitPermission(until: 500, scratch: scratch)
            let change = Change.replaceAssignment(Replacement(predecessor: prior.operation, permission: grant))
            try #require(f.controlled(change, scope: scratch).kind == .committed)
            next = try f.claim()
            let old = try f.records
            try #require(old.allowsHandoff(next, at: 101))
            let input = try AttemptObservation(proof: prior.proof(.ambiguous, .present), prior: prior)
            let held = try f.portfolio.observe(prior.id, input, request: UUID(), time: 102)
            #expect(!held.allowsHandoff(next, at: 102))
            #expect(held.dispatch.reservations == old.dispatch.reservations)
            file = f.fixture
        }
        do {
            let f = try AdmissionFixture(file)
            #expect(throws: DuskError.held) {
                try f.portfolio.initiate(next, request: UUID(), now: { 103 }) { throw DuskError.unavailable }
            }
            let recovered = try f.records.dispatch.observation(for: prior, proof: prior.proof(.absent, .isolated))
            let restored = try f.portfolio.observe(prior.id, recovered, request: UUID(), time: 104)
            #expect(restored.allowsHandoff(next, at: 104))
            #expect(next.resources.allSatisfy { restored.dispatch.reservations[$0] == next.id })
        }
        #expect(try Portfolio(file.reference).load().allowsHandoff(next, at: 105))
    }

    @Test(arguments: [EffectObservation.Effect.unknown, .ambiguous, .partial, .verified, .duplicate])
    func supersededProofStillGatesTheCurrentOperation(_ effect: EffectObservation.Effect) throws {
        let file: Fixture
        let saved: Records
        let next: Attempt
        do {
            var f = try AdmissionFixture()
            try f.admit()
            let original = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 128)
            let initial = try Change.authorizeAssignment(f.explicitPermission(until: 500, scratch: original))
            try #require(f.controlled(initial, scope: original).kind == .committed)
            let prior = try f.exclude(f.claim())
            var predecessor = prior.operation
            for _ in 0..<2 {
                let new = ScratchScope(run: original.run, resource: UUID(), maximumBytes: 128)
                let grant = try f.explicitPermission(until: 500, scratch: new)
                let replace = Change.replaceAssignment(Replacement(predecessor: predecessor, permission: grant))
                try #require(f.controlled(replace, scope: new).kind == .committed)
                predecessor = try #require(f.records.dispatch.successors[predecessor])
            }
            next = try f.claim()
            #expect(next.operation == predecessor)
            #expect(try f.records.allowsHandoff(next, at: 101))
            let late = try AttemptObservation(proof: prior.proof(effect, .clear), prior: prior)
            let facts = try f.portfolio.observe(prior.id, late, request: UUID(), time: 102)
            #expect(facts.dispatch.latest(prior.operation)?.observer?.effect == effect)
            #expect(!facts.allowsHandoff(next, at: 102))
            #expect(throws: DuskError.held) {
                try f.portfolio.initiate(next, request: UUID(), now: { 102 }) { throw DuskError.unavailable }
            }
            f.time = 103
            try f.exclude(next)
            saved = try f.records
            #expect(try saved.nextClaim(at: 103, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
            #expect(try !OperationInspection(saved, operation: next.operation, at: 103).eligible)
            file = f.fixture
        }
        let facts = try Portfolio(file.reference).load()
        #expect(facts == saved)
        #expect(try facts.nextClaim(at: 104, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
    }

    @Test(arguments: ["missing", "unrelated", "beforeClosure", "unknown"])
    func dependentClaimRequiresItsOriginalProof(_ damage: String) throws {
        let file: Fixture
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let first = try f.exclude(f.claim())
            let revision = try f.records.revision
            let next = try f.claim()
            try f.portfolio.database.write { db in
                let data = try #require(try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                                         arguments: [revision]))
                var old = try Wire.decode(DispatchEvidence.self, from: data)
                try #require(old.proof == first.observer)
                switch damage {
                case "missing": old.proof = nil
                case "unrelated": old.proof = try next.proof(.absent, .clear)
                case "beforeClosure": old.proofAfterClosure = false
                default: old.proof = try first.proof(.unknown, .clear)
                }
                try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?",
                               arguments: [try Wire.encode(old), revision])
                try #require(db.changesCount == 1)
            }
            file = f.fixture
        }
        #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
    }

    @Test func replacementPermitRequiresAnExpiredReceipt() throws {
        let file: Fixture
        do {
            var f = try AdmissionFixture()
            let first = try f.ambiguousAttempt()
            let initial = try f.retry(first, until: 120)
            let altered = try f.retry(first, until: 150)
            let old = try f.submit(.authorizeRetry(initial))
            f.time = 130
            try #require(f.submit(.authorizeRetry(f.retry(first, until: 170))).kind == .committed)
            try f.portfolio.database.write { db in
                try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?",
                               arguments: [try Wire.encode(Change.authorizeRetry(altered)), old.revision])
                try #require(db.changesCount == 1)
            }
            file = f.fixture
        }
        #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
    }

    /// Materialize only the predecessor's columns, keeping its launch
    /// identity. All later rows come from real admission transactions.
    private func predecessor(invalid: Bool = false) throws -> (PortfolioReference, Intent, Reply) {
        let old = try Fixture()
        let original: Intent
        let receipt: Reply
        let source: URL
        do {
            let f = try AdmissionFixture()
            try f.admit()
            receipt = try f.submit(f.assignment())
            original = try #require(f.records.intents.first)
            source = f.fixture.file
        }
        let history = try DatabaseQueue(path: source.path).read { db in
            try #require(try String.fetchOne(db, sql: "SELECT history FROM portfolio"))
        }
        let directory = old.root.path
        let reference = try PortfolioReference(directory: directory, history: #require(UUID(uuidString: history)))
        let owner = try Ownership(directory, create: true)
        let descriptor = try FileIdentity.openPrivate(old.file.path, flags: O_RDWR | O_CREAT | O_EXCL)
        close(descriptor)
        let db = try DatabaseQueue(path: old.file.path)
        try Schema.migrator(reference: reference, initialization: old.initialization, predecessor: true).migrate(db)
        try db.write { db in
            try db.execute(sql: "ATTACH DATABASE ? AS sample", arguments: [source.absoluteString + "?mode=ro"])
            try db.execute(sql: """
                UPDATE portfolio SET revision=(SELECT revision FROM sample.portfolio),
                    authorityRevision=(SELECT authorityRevision FROM sample.portfolio),
                    settingsRevision=(SELECT settingsRevision FROM sample.portfolio);
                INSERT INTO receipts SELECT * FROM sample.receipts WHERE revision>1;
                """)
            for table in ["settings", "projects", "selections", "aliases", "tasks", "obligations", "grants",
                          "grantUses", "outbox", "evidence", "assessments"] {
                try db.execute(sql: "INSERT INTO \(table) SELECT * FROM sample.\(table)")
            }
            if invalid { try db.execute(sql: "UPDATE receipts SET normalized=x'00' WHERE revision=2") }
            try Schema.validate(db, reference: reference, allowUpgrade: true)
        }
        try db.close()
        try owner.verify(directory)
        return (reference, original, receipt)
    }

    @Test func upgradePreservesUnsentIdentityAndEntireReceiptHistory() throws {
        let (reference, intent, receipt) = try predecessor()
        do {
            let store = try Portfolio(reference)
            let facts = try store.load()
            #expect(facts.intents == [intent])
            #expect(facts.dispatch.provenUnsent(intent.operation))
            #expect(facts.dispatch.attempts.isEmpty && facts.dispatch.reservations.isEmpty)
            #expect(try store.receipt(#require(receipt.requestID)) == receipt)
            #expect(facts.revision == receipt.revision)
            let claim = try facts.nextClaim(at: 101, id: UUID(), capacity: 1, supports: { _ in true })
            #expect(claim?.attempt.operation == intent.operation)
            #expect(claim?.attempt.order.permission == intent.permission)
        }
        let second = try Portfolio(reference)
        #expect(try second.load().intents == [intent])
        #expect(try second.receipt(#require(receipt.requestID)) == receipt)
    }

    @Test func existingPrivateJournalStillRequiresTheOriginalHistory() throws {
        let fixture = try Fixture()
        let original = try fixture.create().load()
        let path = fixture.file.path + "-journal"
        let fd = try FileIdentity.openPrivate(path, flags: O_RDWR | O_CREAT | O_EXCL)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data(count: 4096))
        try file.close()
        let reopened = try Portfolio(fixture.reference)
        #expect(try reopened.load() == original)
    }

    @Test func changedAttemptCannotAcquireAnInventedDispositionOnReopen() throws {
        let file: Fixture
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            var altered = try f.claim()
            altered.verifiedAt = 101
            let bytes = try Wire.encode(altered)
            try f.portfolio.database.write { db in
                try db.execute(sql: "UPDATE attempts SET body=?", arguments: [bytes])
            }
            file = f.fixture
        }
        #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
    }

    @Test func incompatiblePredecessorStopsBeforeAnyMigration() throws {
        let (reference, _, _) = try predecessor(invalid: true)
        let file = URL(fileURLWithPath: reference.directory).appendingPathComponent("portfolio.sqlite")
        let bytes = try Data(contentsOf: file)
        #expect(throws: DuskError.incompatible) { try Portfolio(reference) }
        #expect(try Data(contentsOf: file) == bytes)
    }
}

extension DispatchMigration {
    @Test(.serialized, arguments: ["intact", "missing", "misdirected", "repeat", "refused", "wrongAttempt",
                                   "wrongReply", "committed", "pendingOwner", "writeProbe"])
    func recoveryRequiresTheOriginalStopDecision(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            let claim = try f.claim()
            let gate = f.portfolio.handoff
            let request = UUID()
            let original = try claim.report(terminal: .succeeded, closed: true)
            if sample == "committed" {
                let input = try AttemptObservation(report: original, proof: claim.proof(.verified, .clear), prior: claim)
                let lost = DispatchObserver { point, _, _ in
                    if point == .received { throw DuskError.uncertain }
                }
                #expect(throws: DuskError.uncertain) {
                    try f.portfolio.observe(claim.id, input, request: request, time: 101, observer: lost)
                }
                try #require(gate.pendingObservations.first?.didCommit == true)
            } else if sample != "pendingOwner" && sample != "writeProbe" {
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=ON") }
                #expect(throws: DatabaseError.self) {
                    try f.portfolio.observe(claim.id, AttemptObservation(report: original, prior: claim),
                                            request: request, time: 101)
                }
                try f.portfolio.database.writeWithoutTransaction { try $0.execute(sql: "PRAGMA query_only=OFF") }
                try #require(gate.pendingObservations.first?.request == request)
                let report = try claim.report(.excluded, closed: true, stopped: true)
                let input = try AttemptObservation(report: report, proof: claim.proof(.absent, .clear))
                let ack = try f.portfolio.observe(claim.id, input, request: UUID(), time: 102)
                try #require(ack.dispatch.stopped.isEmpty && ack.dispatch.attempts[0].controlDelivered)
            }
            let attempt = sample == "refused" ? UUID() : sample == "misdirected" ? nil : claim.id
            let stop = Change.stop(StopOperation(operation: claim.operation, attempt: attempt))
            let id = UUID()
            let answer = try f.submit(stop, id: id)
            try #require(answer.kind == (sample == "refused" ? .refused : .committed))
            let revision = try #require(answer.revision)
            if sample == "repeat" || sample == "intact" {
                try #require(f.submit(stop).kind == .committed)
            }
            if sample == "pendingOwner" {
                gate.failed(try Instruction(caller: OwnerID.current, request: id, change: stop))
            } else if sample == "writeProbe" { gate.failed() }
            let pending = gate.pendingObservations
            let controls = gate.pending.map(\.request)
            saved = try f.records
            try f.portfolio.database.write { db in
                let stored = try Int.fetchOne(db, sql: "SELECT stopped FROM operations")
                try #require(stored == (sample == "refused" ? nil : revision))
                switch sample {
                case "intact": return
                case "wrongAttempt":
                    let changed = Change.stop(StopOperation(operation: claim.operation, attempt: UUID()))
                    try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?",
                                   arguments: [try Wire.encode(changed), revision])
                case "wrongReply":
                    let changed = Reply(.committed, answer.message, requestID: id, reference: UUID().uuidString, revision: revision)
                    try db.execute(sql: "UPDATE receipts SET reply=? WHERE revision=?",
                                   arguments: [try Wire.encode(changed), revision])
                case "misdirected", "repeat", "refused":
                    let changed = sample == "misdirected" ? revision - 1 : saved.revision
                    try db.execute(sql: "UPDATE operations SET stopped=?", arguments: [changed])
                default: try db.execute(sql: "UPDATE operations SET stopped=NULL")
                }
                try #require(db.changesCount == 1)
            }
            if sample == "intact" {
                #expect(try f.environment.scan() == saved)
                #expect(gate.available && gate.pendingObservations.isEmpty)
            } else {
                for _ in 0..<2 {
                    #expect(throws: DuskError.self) { try f.environment.scan() }
                    #expect(!gate.available && gate.pendingObservations == pending && gate.pending.map(\.request) == controls)
                    #expect(throws: DuskError.held) { try gate.starting(UUID()) { _ in true } }
                }
                #expect(try f.records.revision == saved.revision)
            }
            file = f.fixture
        }
        if sample == "intact" { #expect(try Portfolio(file.reference).load() == saved) }
        else { #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) } }
    }

    @Test(.serialized, arguments: ["ownerFirst", "receiverFirst", "rejected", "rebound", "unclaimed", "superseded"])
    func reopeningKeepsTheFirstEffectiveStop(_ sample: String) throws {
        let file: Fixture
        let saved: Records
        do {
            let f = try AdmissionFixture()
            try f.admit()
            if sample == "superseded" {
                let scope = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 32)
                let first = try Change.authorizeAssignment(f.explicitPermission(until: 500, scratch: scope))
                try #require(f.controlled(first, scope: scope).kind == .committed)
                let old = try f.exclude(f.claim())
                let other = ScratchScope(run: scope.run, resource: UUID(), maximumBytes: 32)
                let grant = try f.explicitPermission(until: 500, scratch: other)
                let replace = Change.replaceAssignment(Replacement(predecessor: old.operation, permission: grant))
                try #require(f.controlled(replace, scope: other).kind == .committed)
                let current = try f.claim()
                try #require(f.submit(.stop(StopOperation(operation: old.operation, attempt: old.id))).kind == .committed)
                #expect(try f.records.dispatch.stopped == [old.operation])
                #expect(try f.records.allowsHandoff(current, at: 103))
            } else {
                try f.submit(f.assignment())
                let operation = try #require(try f.records.intents.first?.operation)
                let stop = Change.stop(StopOperation(operation: operation, attempt: nil))
                if sample == "unclaimed" {
                    try #require(f.submit(stop).kind == .committed)
                } else {
                    let claim = try f.claim()
                    let revision = try f.records.revision + 1
                    if sample == "ownerFirst" { try #require(f.submit(stop).kind == .committed) }
                    let event = MaterialEvent(id: UUID(), sequence: 1, kind: .stop, reference: "receiver")
                    let page = try claim.report(active: true, terminal: sample == "rejected" ? .succeeded : nil,
                                                sequence: 1, events: [event])
                    try f.portfolio.observe(claim.id, AttemptObservation(report: page, prior: claim), request: UUID(), time: 102)
                    try #require(f.submit(stop).kind == .committed)
                    let last = try f.records.revision
                    try f.portfolio.database.write { db in
                        #expect(try Int.fetchOne(db, sql: "SELECT stopped FROM operations") == revision)
                        if sample == "rebound" {
                            try db.execute(sql: "UPDATE operations SET stopped=?", arguments: [last])
                            try #require(db.changesCount == 1)
                        }
                    }
                }
                #expect(try f.records.dispatch.stopped == [operation])
            }
            saved = try f.records
            file = f.fixture
        }
        if sample == "rebound" { #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) } }
        else { #expect(try Portfolio(file.reference).load() == saved) }
    }
}

extension DispatchMigration {
    private func expectUnchangedRejection(_ reference: PortfolioReference, _ sample: String) throws {
        let file = URL(fileURLWithPath: reference.directory).appendingPathComponent("portfolio.sqlite")
        let original = try FileIdentity.check(file.path)
        let bytes = try Data(contentsOf: file)
        #expect(throws: DuskError.incompatible, "\(sample)") { try Portfolio(reference) }
        #expect(try FileIdentity.check(file.path) == original, "\(sample)")
        #expect(try Data(contentsOf: file) == bytes, "\(sample)")
    }

    @Test func ordinaryDecisionsAreCheckedBeforeUpgrade() throws {
        for (revision, field) in [(2, "rechecked"), (3, "holds"), (4, "observations"), (2, "sourceRevision"), (3, "observedAt")] {
            let (reference, _, _) = try predecessor()
            let db = try DatabaseQueue(path: reference.directory + "/portfolio.sqlite")
            try db.write { db in
                let path = "$." + field
                try db.execute(sql: """
                    UPDATE evidence SET body=CAST(json_remove(CAST(body AS TEXT), ?) AS BLOB)
                    WHERE revision=? AND json_type(CAST(body AS TEXT), ?) IS NOT NULL
                    """, arguments: [path, revision, path])
                try #require(db.changesCount == 1)
                try Schema.validate(db, reference: reference, allowUpgrade: true)
            }
            try db.close()
            try expectUnchangedRejection(reference, field)
        }

        let intactPredecessor = try predecessor().0
        #expect(try Portfolio(intactPredecessor).load().appliedSettings == AdmissionFixture.settings)

        for field in ["history", "revision"] {
            let (reference, _, _) = try predecessor()
            let db = try DatabaseQueue(path: reference.directory + "/portfolio.sqlite")
            let stored = try db.read { db in
                try Data.fetchOne(db, sql: "SELECT normalized FROM receipts WHERE revision=2")
            }
            let normalized = try #require(stored)
            let registration: Registration
            guard case .register(let recorded) = try Wire.decode(Change.self, from: normalized) else {
                Issue.record("The first settings receipt is not a registration")
                continue
            }
            registration = recorded
            #expect(registration.revision == 0)
            let altered = Registration(
                history: field == "history" ? UUID() : registration.history,
                revision: field == "revision" ? registration.revision + 1 : registration.revision,
                path: registration.path,
                settings: registration.settings)
            try db.write { db in
                try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=2",
                               arguments: [try Wire.encode(Change.register(altered))])
                try #require(db.changesCount == 1)
            }
            try db.close()
            try expectUnchangedRejection(reference, "registration \(field)")
        }

        let intactReference = try {
            let fixture = try AdmissionFixture()
            try fixture.register()
            return fixture.fixture.reference
        }()
        #expect(try Portfolio(intactReference).load().appliedSettings == AdmissionFixture.settings)

        let changedReference = try {
            let fixture = try AdmissionFixture()
            try fixture.register()
            var changed = AdmissionFixture.settings
            changed.preventIdleSleep = true
            try fixture.portfolio.database.write { db in
                try db.execute(sql: "UPDATE settings SET body=? WHERE revision=1", arguments: [try Wire.encode(changed)])
                try #require(db.changesCount == 1)
            }
            return fixture.fixture.reference
        }()
        try expectUnchangedRejection(changedReference, "settings body")
    }

    @Test func unassignedReviewsStillNeedDecisionEvidence() throws {
        for sample in ["admission", "mixed", "unverified", "current", "verified"] {
            let file: Fixture
            let saved: Records
            do {
                var f = try AdmissionFixture()
                try f.admit()
                let admission = try f.records.revision
                if sample != "admission" {
                    f.repository = AdmissionFixture.stub(title: "Edited terms")
                    try f.refresh()
                }
                if sample == "verified" || sample == "unverified" {
                    let relay = try f.relay(.noImpact)
                    try f.fixture.reference.retainTurn(relay.record)
                    try #require(f.submit(.recordAssessment(relay)).kind == .committed)
                }
                saved = try f.records
                try #require(saved.intents.isEmpty)
                try f.portfolio.database.write { db in
                    switch sample {
                    case "admission", "mixed":
                        // A current refresh cannot supply the missing fields of the earlier admission.
                        try db.execute(sql: """
                            UPDATE evidence SET body=CAST(json_remove(CAST(body AS TEXT), '$.rechecked', '$.holds') AS BLOB)
                            WHERE revision=? AND json_type(CAST(body AS TEXT), '$.holds')='object'
                                AND json_type(CAST(body AS TEXT), '$.rechecked')='array'
                            """, arguments: [admission])
                    case "unverified":
                        try db.execute(sql: """
                            UPDATE assessments SET body=CAST(json_remove(CAST(body AS TEXT), '$.verification') AS BLOB)
                            WHERE json_type(CAST(body AS TEXT), '$.verification')='object'
                            """)
                    default: return
                    }
                    try #require(db.changesCount == 1)
                }
                file = f.fixture
            }
            if sample == "current" || sample == "verified" {
                #expect(try Portfolio(file.reference).load() == saved)
            } else {
                try expectUnchangedRejection(file.reference, sample)
            }
        }
    }

    @Test func refusedAssignmentsCarryNoOperation() throws {
        for action in ["renewal", "replacement", "stale"] {
            for changed in [false, true] {
                let file: Fixture
                let saved: Records
                let answer: Reply
                do {
                    var f = try AdmissionFixture()
                    try f.admit()
                    let first = try f.submit(f.assignment())
                    try #require(first.kind == .committed)
                    let operation = try #require(f.records.intents.first?.operation)
                    try #require(first.reference == operation.uuidString)
                    switch action {
                    case "replacement":
                        let request = try Replacement(predecessor: operation, permission: f.explicitPermission(until: 750))
                        answer = try f.submit(.replaceAssignment(request))
                    case "stale":
                        f.time = 500
                        let request = try f.prepare(.authorizeAssignment(f.explicitPermission(until: 750)))
                        let proposal = request.decide()
                        try #require(proposal.reference == operation.uuidString && proposal.refusal == nil)
                        try #require(f.submit(.pause).kind == .committed)
                        guard case .recorded(let reply, _) = try f.environment.persist(proposal) else { throw DuskError.stale }
                        answer = reply
                        #expect(answer.revision == request.current.revision + 2)
                    default:
                        answer = try f.submit(.authorizeAssignment(f.explicitPermission(until: 750)))
                    }
                    try #require(answer.kind == .refused && answer.reference == nil)
                    saved = try f.records
                    #expect(saved.intents.count == 1 && saved.dispatch.renewals.isEmpty && saved.dispatch.successors.isEmpty)
                    if changed {
                        let falseCredit = Reply(.refused, answer.message, requestID: answer.requestID,
                                                reference: operation.uuidString, revision: answer.revision)
                        try f.portfolio.database.write { db in
                            try db.execute(sql: "UPDATE receipts SET reply=? WHERE revision=? AND reply=?",
                                           arguments: [try Wire.encode(falseCredit), answer.revision, try Wire.encode(answer)])
                            try #require(db.changesCount == 1)
                        }
                    }
                    file = f.fixture
                }
                if changed {
                    try expectUnchangedRejection(file.reference, action)
                } else {
                    let reader = try Portfolio(file.reference)
                    #expect(try reader.load() == saved)
                    #expect(try reader.receipt(#require(answer.requestID)) == answer)
                }
            }
        }
    }
}
