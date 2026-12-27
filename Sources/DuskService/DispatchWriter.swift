import DuskInterface
import Foundation
import GRDB

/// The same lock orders Owner writes, receiver restrictions and the first
/// outward send. Nobody waits for the receiver or runs discovery under it.
final class HandoffGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closing = false
    private var unreliable = false
    private var failureGeneration: UInt64 = 0
    private var restrictions: [UUID: Instruction] = [:]

    func close() { lock.withLock { closing = true } }
    func failed(_ restriction: Instruction? = nil) {
        lock.withLock {
            markFailure(restriction)
        }
    }
    var pending: [Instruction] { lock.withLock { Array(restrictions.values) } }
    var available: Bool { lock.withLock { !closing && !unreliable && restrictions.isEmpty } }
    var generation: UInt64 { lock.withLock { failureGeneration } }

    func reconciled(through generation: UInt64) {
        lock.withLock {
            if generation == failureGeneration && restrictions.isEmpty { unreliable = false }
        }
    }

    private func markFailure(_ instruction: Instruction?) {
        unreliable = true
        failureGeneration &+= 1
        if let instruction, instruction.change.restrictive, restrictions[instruction.request] == nil {
            restrictions[instruction.request] = instruction
        }
    }

    func serialized<T>(starting: Bool = false, owner: Instruction? = nil, _ work: () throws -> T) throws -> T {
        try lock.withLock {
            if starting {
                guard !closing, !unreliable, restrictions.isEmpty else { throw DuskError.held }
            }
            // Startup can refresh evidence while a restriction awaits recovery.
            // Instruction limits the reconciler to refreshes without new requirements.
            if let owner, owner.caller != OwnerID.reconciler {
                if let pending = restrictions[owner.request], pending.normalized != owner.normalized {
                    throw DuskError.conflict
                }
                if !owner.change.restrictive, unreliable || !restrictions.isEmpty {
                    throw DuskError.storage
                }
            }
            do {
                let result = try work()
                if let owner, owner.caller == OwnerID.current,
                   restrictions[owner.request]?.normalized == owner.normalized {
                    restrictions.removeValue(forKey: owner.request)
                }
                return result
            } catch {
                if error is DatabaseError || (error as? DuskError) == .unsafePath || (error as? DuskError) == .unsafeOpen {
                    markFailure(owner)
                }
                throw error
            }
        }
    }
}

extension Change {
    var restrictive: Bool {
        switch self {
        case .pause, .stop, .revoke: true
        default: false
        }
    }
}

extension DispatchRecord {
    func validate(in db: Database, history: UUID, revision: Int, receipt: Reply, evidence: Data) throws -> String {
        let facts = try Wire.decode(DispatchEvidence.self, from: evidence)
        guard key.history == history, source == revision - 1, receipt.reference == key.operation.uuidString,
              let row = try Row.fetchOne(db, sql: "SELECT * FROM attempts WHERE id=?", arguments: [key.attempt.uuidString])
        else { throw DuskError.incompatible }
        let attempt = try row.body(Attempt.self)
        guard try attempt.order.identity == key, facts.acknowledged <= attempt.acknowledged,
              try row.decode(Int.self, forColumn: "revision") == revision ? kind == .claim : kind != .claim
        else { throw DuskError.incompatible }
        try facts.report?.validate(for: attempt.order)
        try facts.proof?.validate(for: attempt.order)
        for event in facts.report?.events ?? [] {
            guard let stored = try Row.fetchOne(db, sql: """
                SELECT * FROM workerEvents WHERE id=? AND attempt=? AND sequence=? AND revision<=?
                """, arguments: [event.id.uuidString, attempt.id.uuidString, event.sequence, revision]),
                  try stored.body(MaterialEvent.self) == event else { throw DuskError.incompatible }
        }
        return facts.stateDigest
    }
}

extension Portfolio {
    /// Recompute on the writer's snapshot. Even a claim that lost only an
    /// unrelated revision must not reserve a different attempt by accident.
    func claim(
        _ plan: DispatchPlan, capacity: Int, supports: (Intent) -> Bool,
        request: UUID, now: () -> Int64, beforeCommit: () throws -> Void = {}
    ) throws -> Records {
        try handoff.serialized(starting: true) {
            try database.write { db in
                try verifyOwnership(db)
                let current = try Records(db)
                let time = now()
                guard current.history == reference.history, current.revision == plan.source,
                      let fresh = try current.nextClaim(at: time, id: plan.attempt.id, capacity: capacity, supports: supports),
                      fresh.attempt.order == plan.attempt.order, fresh.attempt.slot == plan.attempt.slot
                else { throw DuskError.stale }
                let claim = fresh.attempt
                let next = current.revision + 1
                try Self.record(claim, kind: .claim, facts: current, request: request, time: time, in: db)
                try db.execute(sql: "INSERT INTO attempts VALUES (?, ?, ?, 1, ?)",
                               arguments: [claim.id.uuidString, claim.operation.uuidString, next, try Wire.encode(claim)])
                for key in claim.resources {
                    try db.execute(sql: "INSERT INTO reservations VALUES (?, ?, ?)",
                                   arguments: [key, claim.id.uuidString, key.hasPrefix("slot:") ? "slot" : "writer"])
                }
                if let revision = claim.order.retryRevision, let prior = claim.order.predecessor {
                    try db.execute(sql: """
                        UPDATE retries SET consumedBy=? WHERE predecessor=? AND revision=? AND consumedBy IS NULL
                        """, arguments: [claim.id.uuidString, prior.uuidString, revision])
                    guard db.changesCount == 1 else { throw DuskError.stale }
                }
                try beforeCommit()
                return try Records(db)
            }
        }
    }

    /// Preparation can yield. Initiation cannot. The final authority check
    /// and the nonblocking first write share the Owner writer's ordering.
    func initiate(
        _ attempt: Attempt, request: UUID, now: () -> Int64,
        send: () throws -> Void
    ) throws -> Records {
        try handoff.serialized(starting: true) {
            let current = try load()
            let time = now()
            guard current.allowsHandoff(attempt, at: time) else { throw DuskError.held }
            try send()
            // A failure here leaves a possibly sent claim. Recovery must
            // inspect or exclude this exact attempt before any replacement.
            return try database.write { db in
                try verifyOwnership(db)
                var sent = attempt
                sent.initiatedAt = time
                sent.delivery = .dispatched
                try Self.record(sent, kind: .initiation, facts: current, request: request, time: time, in: db)
                try Self.update(sent, in: db)
                return try Records(db)
            }
        }
    }

    @discardableResult
    func observe(
        _ id: UUID, _ input: AttemptObservation, request: UUID, time: Int64,
        observer: DispatchObserver = DispatchObserver()
    ) throws -> Records {
        try handoff.serialized {
            var confirmed: UUID?
            let saved: Records = try database.write { db in
                try verifyOwnership(db)
                let facts = try Records(db)
                guard facts.history == reference.history, let original = facts.dispatch.attempts.first(where: { $0.id == id })
                else { throw DuskError.notFound }
                if let prior = input.prior, prior.order != original.order { throw DuskError.identity }
                var attempt = original
                attempt.contact = input.contact
                let late = input.isLateReply(to: original)
                if let report = input.report {
                    if late {
                        try report.validate(for: attempt.order)
                        attempt.stopObserved = attempt.stopObserved || report.events.contains { $0.kind == .stop }
                        attempt.observationGap = attempt.observationGap || report.observationGap
                    } else {
                        try attempt.receive(report, at: time)
                    }
                }
                if let proof = input.proof {
                    try attempt.observe(proof, afterClosure: input.proofAfterClosure, at: time)
                }
                if let prefix = input.reportedThrough, input.report?.interruption != .reconstructed {
                    guard input.report != nil, prefix >= 0, prefix <= original.acknowledged
                    else { throw DuskError.conflict }
                    attempt.reportedThrough = max(attempt.reportedThrough, prefix)
                }
                var events: [MaterialEvent] = []
                for event in input.report?.events ?? [] {
                    if let other = events.first(where: { $0.id == event.id || $0.sequence == event.sequence }) {
                        guard other == event else { throw DuskError.conflict }
                        continue
                    }
                    if let row = try Row.fetchOne(db, sql: """
                        SELECT * FROM workerEvents WHERE id=? OR (attempt=? AND sequence=?)
                        """, arguments: [event.id.uuidString, id.uuidString, event.sequence]) {
                        guard try row.id("attempt") == id, try row.body(MaterialEvent.self) == event
                        else { throw DuskError.conflict }
                    } else {
                        events.append(event)
                    }
                }
                if events.isEmpty && attempt == original && !late { return facts }
                let revision = facts.revision + 1
                // Compute the prefix from the saved sequences plus this batch.
                // Never acknowledge across a hole, even after a terminal result.
                let batch = Set(events.map(\.sequence))
                while attempt.acknowledged < attempt.highWater {
                    let next = attempt.acknowledged + 1
                    if !batch.contains(next) {
                        guard try Int.fetchOne(db, sql: """
                            SELECT 1 FROM workerEvents WHERE attempt=? AND sequence=?
                            """, arguments: [id.uuidString, next]) != nil else { break }
                    }
                    attempt.acknowledged = next
                }
                try Self.record(attempt, kind: .observation, facts: facts, request: request,
                                time: time, observation: input, retainedLateReply: late, in: db)
                for event in events {
                    try db.execute(sql: "INSERT INTO workerEvents VALUES (?, ?, ?, ?, ?)",
                                   arguments: [event.id.uuidString, id.uuidString, event.sequence, revision, try Wire.encode(event)])
                }
                if attempt.stopObserved {
                    try db.execute(sql: """
                        UPDATE operations SET stopped=? WHERE operation=? AND stopped IS NULL
                        """, arguments: [revision, attempt.operation.uuidString])
                }
                for key in original.resources where !attempt.resources.contains(key) {
                    try db.execute(sql: "DELETE FROM reservations WHERE resource=? AND attempt=?",
                                   arguments: [key, id.uuidString])
                    guard db.changesCount == 1 else { throw DuskError.incompatible }
                }
                try Self.update(attempt, in: db)
                if !original.verified && attempt.verified { confirmed = attempt.operation }
                return try Records(db)
            }
            // The effect proof and receipt are durable before publication.
            if let confirmed { try observer.reached(.received, confirmed, id) }
            return saved
        }
    }

    private static func update(_ attempt: Attempt, in db: Database) throws {
        try db.execute(sql: "UPDATE attempts SET body=?, current=? WHERE id=? AND operation=?",
                       arguments: [try Wire.encode(attempt), !attempt.cleared, attempt.id.uuidString, attempt.operation.uuidString])
        guard db.changesCount == 1 else { throw DuskError.stale }
    }

    private static func record(
        _ attempt: Attempt, kind: DispatchRecord.Kind, facts: Records, request: UUID,
        time: Int64, observation: AttemptObservation? = nil, retainedLateReply: Bool = false, in db: Database
    ) throws {
        let revision = facts.revision + 1
        let record = try DispatchRecord(key: attempt.order.identity, source: facts.revision, time: time, kind: kind)
        let proof = try DispatchEvidence(stateDigest: attempt.stateDigest, report: observation?.report, proof: observation?.proof,
                                     contact: observation?.contact, delivery: attempt.delivery,
                                     acknowledged: attempt.acknowledged, reportedThrough: observation?.reportedThrough,
                                     reservations: attempt.resources, retainedLateReply: retainedLateReply ? true : nil,
                                     proofAfterClosure: observation?.proof == nil ? nil : observation?.proofAfterClosure)
        let stop = attempt.stopObserved && !facts.dispatch.stopped.contains(attempt.operation)
        try db.execute(sql: """
            UPDATE portfolio SET revision=?, authorityRevision=authorityRevision+?
            WHERE revision=? AND history=? AND owner=?
            """, arguments: [revision, stop ? 1 : 0, facts.revision, record.key.history.uuidString, OwnerID.current])
        guard db.changesCount == 1 else { throw DuskError.stale }
        let reply = Reply(.committed, "Dispatch evidence recorded.", requestID: request,
                          reference: attempt.operation.uuidString, revision: revision)
        try Receipts.insert(db, caller: OwnerID.dispatcher, normalized: Wire.encode(record), reply: reply)
        try db.execute(sql: "INSERT INTO evidence VALUES (?, ?)", arguments: [revision, try Wire.encode(proof)])
    }
}
