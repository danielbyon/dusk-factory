import DuskInterface
import Foundation
import GRDB

/// Keep a failed local write bound to its original request. Reconciliation
/// never asks the receiver to perform the work again.
struct PendingObservation: Equatable, Sendable {
    let key: AttemptKey
    let input: AttemptObservation
    let request: UUID
    let time: Int64

    // The page and proof can arrive at different times. Keep both receipts
    // until we know whether their shared transaction committed.
    struct Write: Equatable, Sendable {
        let request: UUID
        let revision: Int
        let time: Int64
        let evidence: DispatchEvidence
    }
    var writes: [Write] = []
    var restrictionRevision: Int?
    var didCommit = false
    var contested = false
    var checkedWarning = false
    var competingPresence = false

    init?(_ input: AttemptObservation, request: UUID, time: Int64) {
        guard let key = input.report?.key ?? input.proof?.key else { return nil }
        self.key = key
        self.input = input
        self.request = request
        self.time = time
    }

    // A stopped flag by itself only acknowledges an earlier control.
    var hasStop: Bool { input.report?.hasStop == true }

    var warns: Bool {
        guard let proof = input.proof, proof.targetMatches else { return false }
        if !proof.clearsWriters { return true }
        guard let prior = input.prior ?? input.receiverPrior else { return false }
        return proof.disputesEffect(of: prior)
    }

    /// Don't let an overlapping control change the sampled state before a
    /// failed writer check commits. In the reverse order, keep the control
    /// but withhold its clearance until the next inspection.
    func disputesClearance(in db: Database, pending: [PendingObservation],
                           reference: PortfolioReference, records: Records) throws -> Bool {
        for other in pending where other.key == key && other.request != request {
            guard other.warns else { continue }
            if pending.first?.request == request { return input.proof?.clearsWriters == true }
            guard try other.committed(in: db, reference: reference, records: records) else { throw DuskError.storage }
        }
        return false
    }

    /// Check the record and events at commit time, even if the attempt has advanced.
    func committed(in db: Database, reference: PortfolioReference, records: Records) throws -> Bool {
        guard let receipt = try Receipts.find(db, caller: OwnerID.dispatcher, id: request) else {
            guard !didCommit else { throw DuskError.conflict }
            let continuations = Set(writes.dropFirst().map(\.request) + [input.proofRequest].compactMap { $0 })
            for other in continuations {
                guard try Receipts.find(db, caller: OwnerID.dispatcher, id: other) == nil else { throw DuskError.conflict }
            }
            return false
        }
        guard let revision = receipt.revision else { throw DuskError.conflict }
        let firstTime = writes.first?.time ?? (input.report == nil ? input.proofTime ?? time : time)
        let facts = try evidence(for: receipt, at: revision, time: firstTime, in: db)
        if writes.isEmpty {
            guard facts.report == input.report, facts.proof == input.proof, facts.contact == input.contact,
                  facts.reportedThrough == input.reportedThrough,
                  facts.proofAfterClosure == (input.proof == nil ? nil : input.proofAfterClosure)
            else { throw DuskError.conflict }
        } else {
            guard writes[0] == Write(request: request, revision: revision, time: firstTime, evidence: facts)
            else { throw DuskError.conflict }
            for write in writes.dropFirst() {
                guard let other = try Receipts.find(db, caller: OwnerID.dispatcher, id: write.request),
                      write.revision == revision + 1,
                      try evidence(for: other, at: write.revision, time: write.time, in: db) == write.evidence
                else { throw DuskError.conflict }
            }
        }
        if hasStop {
            guard facts.report == input.report,
                  let stopped = try Int.fetchOne(db, sql: "SELECT stopped FROM operations WHERE operation=?",
                                                 arguments: [key.operation.uuidString]),
                  stopped <= revision, restrictionRevision == nil || stopped == restrictionRevision
            else { throw DuskError.conflict }
            if facts.contact == .incompatible {
                // Only a lost commit reply takes this path. Replay the rejected
                // page at its own revision, even if another control has finished.
                guard restrictionRevision != nil,
                      try Receipts.validateHistory(db, reference: reference, records: records) == records.dispatch.proofHolds
                else { throw DuskError.conflict }
                try records.validateOperations(db)
                return true
            }
        }
        for item in facts.report?.events ?? [] {
            guard let stored = try Row.fetchOne(db, sql: """
                SELECT body FROM workerEvents WHERE id=? AND attempt=? AND sequence=? AND revision<=?
                """, arguments: [item.id.uuidString, key.attempt.uuidString, item.sequence, revision]),
                  try stored.body(MaterialEvent.self) == item else { throw DuskError.conflict }
        }
        return true
    }

    private func evidence(for receipt: Reply, at revision: Int, time: Int64, in db: Database) throws -> DispatchEvidence {
        guard receipt.kind == .committed, receipt.reference == key.operation.uuidString, receipt.revision == revision,
              let row = try Row.fetchOne(db, sql: """
                  SELECT normalized, body FROM receipts JOIN evidence USING(revision)
                  WHERE receipts.revision=?
                  """, arguments: [revision]),
              try Wire.decode(DispatchRecord.self, from: row["normalized"]) ==
                  DispatchRecord(key: key, source: revision - 1, time: time, kind: .observation)
        else { throw DuskError.conflict }
        return try row.body(DispatchEvidence.self)
    }
}

/// The same lock orders Owner writes, receiver restrictions and the first
/// outward send. Nobody waits for the receiver or runs discovery under it.
final class HandoffGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closing = false
    private var unreliable = false
    private var failureGeneration: UInt64 = 0
    private var restrictions: [UUID: Instruction] = [:]
    private var observations: [PendingObservation] = []
    private var observingStops: [UUID: Int] = [:]
    private var failedSamples = 0

    // A repeated warning can leave both the attempt and hold revision
    // untouched. Remember which checks it overtook until their writes settle.
    private struct WriterCheck {
        let key: AttemptKey
        let writers: [String]
        var result: EffectObservation?
        var disputedEffect = false
        var contested: Bool
        var competingPresence: Bool

        var adverse: Bool { result?.targetMatches == true && result?.clearsWriters == false }
        var warns: Bool { adverse || disputedEffect }
    }
    private var checks: [UUID: WriterCheck] = [:]

    func beginCheck(_ order: WorkOrder, request: UUID) throws {
        let key = try order.identity
        try lock.withLock {
            guard checks[request] == nil, !observations.contains(where: { $0.request == request })
            else { throw DuskError.conflict }
            let warnings = checks.values.filter { $0.key == key && $0.warns }
            checks[request] = WriterCheck(key: key, writers: order.writerKeys, contested: !warnings.isEmpty,
                                          competingPresence: warnings.contains { $0.result?.writers == .present })
        }
    }

    func endCheck(_ request: UUID) {
        lock.withLock { checks[request] = nil }
    }

    /// Publish a validated warning before reading the proof clock or waiting
    /// for the writer. The observer runs outside the lock.
    func checked(_ proof: EffectObservation, for attempt: Attempt, request: UUID) {
        lock.withLock {
            guard checks[request]?.key == proof.key else { return }
            checks[request]?.result = proof
            checks[request]?.disputedEffect = proof.disputesEffect(of: attempt)
            if checks[request]?.warns == true { disputeClearance(with: proof, except: request) }
        }
    }

    // An effect dispute alone says nothing about writer presence. Remember
    // an actual sighting even if it repeats the saved proof without a write.
    private func disputeClearance(with proof: EffectObservation, except request: UUID? = nil) {
        for (id, check) in checks where check.key == proof.key && id != request {
            checks[id]?.contested = true
            if proof.writers == .present { checks[id]?.competingPresence = true }
        }
        for index in observations.indices where observations[index].key == proof.key {
            observations[index].contested = true
            if proof.writers == .present { observations[index].competingPresence = true }
        }
    }

    private var pendingWrites: Bool { !restrictions.isEmpty || !observations.isEmpty }
    private var unrestricted: Bool { !pendingWrites && observingStops.isEmpty && failedSamples == 0 }
    var pendingObservations: [PendingObservation] { lock.withLock { observations } }
    var pendingStops: [PendingObservation] { pendingObservations.filter(\.hasStop) }

    /// Several attempts can report the same Stop. Keep the operation blocked
    /// until the last observer returns, without holding the lock across I/O.
    func protectingStop<T>(_ operation: UUID?, _ work: () throws -> T) rethrows -> T {
        guard let operation else { return try work() }
        lock.withLock { observingStops[operation, default: 0] += 1 }
        defer {
            lock.withLock {
                observingStops[operation, default: 0] -= 1
                if observingStops[operation] == 0 { observingStops[operation] = nil }
            }
        }
        return try work()
    }

    /// A successful probe cannot settle a read while its observer is still
    /// checking the target. A failed write takes over protection before return.
    func protectingFailedSample<T>(_ failed: Bool, _ work: () throws -> T) rethrows -> T {
        guard failed else { return try work() }
        lock.withLock {
            failedSamples += 1
            markFailure(nil)
        }
        defer { lock.withLock { failedSamples -= 1 } }
        return try work()
    }

    private var disputedOperations: Set<UUID> {
        Set(checks.values.compactMap { $0.disputedEffect ? $0.key.operation : nil })
    }

    /// An unavailable store blocks every start. Discovery takes a snapshot
    /// here and the writer checks again at both claim and initiation.
    private var blockedOperations: Set<UUID>? {
        guard !closing, !unreliable, !pendingWrites else { return nil }
        return Set(observingStops.keys).union(disputedOperations)
    }

    var blockedStarts: Set<UUID>? { lock.withLock { blockedOperations } }

    private var warnedWriters: Set<String> {
        Set(checks.values.filter { $0.adverse }.flatMap(\.writers))
    }

    var pendingWriters: Set<String> { lock.withLock { warnedWriters } }

    func starting<T>(_ operation: UUID, writers: [String] = [],
                     _ work: ((operations: Set<UUID>, writers: Set<String>)) throws -> T) throws -> T {
        try serialized {
            let warned = warnedWriters
            guard let blockedOperations, !blockedOperations.contains(operation), warned.isDisjoint(with: writers)
            else { throw DuskError.held }
            return try work((blockedOperations, warned))
        }
    }

    func close() { lock.withLock { closing = true } }
    func failed(_ restriction: Instruction? = nil) {
        lock.withLock {
            markFailure(restriction)
        }
    }
    var pending: [Instruction] { lock.withLock { Array(restrictions.values) } }
    var available: Bool { lock.withLock { !closing && !unreliable && unrestricted } }
    var generation: UInt64 { lock.withLock { failureGeneration } }

    func reconciled(through generation: UInt64, in portfolio: Portfolio) throws -> Records? {
        guard portfolio.handoff === self else { throw DuskError.wrongHistory }
        guard lock.withLock({ unreliable && !closing && unrestricted && failureGeneration == generation })
        else { return nil }
        // A control or a new failure may arrive while SQLite commits.
        // Only the scan that proved this generation writable can lift its hold.
        let current = try portfolio.probeWrites()
        try lock.withLock {
            guard failureGeneration == generation, unrestricted, !closing else { throw DuskError.storage }
            unreliable = false
        }
        return current
    }

    private func markFailure(_ instruction: Instruction?) {
        unreliable = true
        failureGeneration &+= 1
        if let instruction, instruction.change.restrictive, restrictions[instruction.request] == nil {
            restrictions[instruction.request] = instruction
        }
    }

    func serialized<T>(proposal: Proposal? = nil, _ work: () throws -> T) throws -> T {
        try serialized(proposal: proposal, observation: nil) { _, _ in try work() }
    }

    fileprivate func serialized<T>(
        proposal: Proposal? = nil, observation: PendingObservation?,
        _ work: ([PendingObservation], inout PendingObservation?) throws -> T
    ) throws -> T {
        try lock.withLock {
            let owner = proposal?.input.instruction
            var current = observation
            if let observation, let pending = observations.first(where: { $0.request == observation.request }) {
                guard pending.input == observation.input, pending.time == observation.time else { throw DuskError.conflict }
                guard pending == observations.first else { throw DuskError.storage }
                current = pending
            } else if let observation, let check = checks[observation.request], check.key == observation.key,
                      check.adverse, check.result == observation.input.proof {
                // Keep the exact live warning if a failed write outlasts its check.
                current?.checkedWarning = true
                current?.competingPresence = check.competingPresence
            }
            if let item = current, item.input.proof?.clearsWriters == true {
                // If a second observer hasn't returned, neither order is
                // established. Carry that uncertainty into any queued retry.
                let overlapping = checks.contains { id, check in
                    id != item.request && check.key == item.key && (check.result == nil || check.warns)
                }
                if checks[item.request]?.contested == true || overlapping { current?.contested = true }
            }
            // Startup can refresh evidence while a restriction awaits recovery.
            // Instruction limits the reconciler to refreshes without new requirements.
            if let owner, owner.caller != OwnerID.reconciler {
                if let pending = restrictions[owner.request], pending.normalized != owner.normalized {
                    throw DuskError.conflict
                }
                if !owner.change.restrictive {
                    guard !unreliable, !pendingWrites else { throw DuskError.storage }
                    let affected = proposal?.replaces ?? proposal?.retry?.operation ?? proposal?.use?.operation
                    if let affected, let proposal {
                        // A check can find a writer without changing the effect.
                        // Its warning also covers work that replaced this operation.
                        let warnings = Set(checks.values.compactMap { $0.warns ? $0.key.operation : nil })
                        guard observingStops[affected] == nil,
                              !proposal.input.current.dispatch.includingSuccessors(of: warnings).contains(affected)
                        else { throw DuskError.storage }
                    }
                }
            }
            do {
                let result = try work(observations, &current)
                if let current, current.warns, let proof = current.input.proof { disputeClearance(with: proof) }
                if let owner, owner.caller == OwnerID.current,
                   restrictions[owner.request]?.normalized == owner.normalized {
                    restrictions.removeValue(forKey: owner.request)
                }
                if let observation, observation.request == observations.first?.request { observations.removeFirst() }
                return result
            } catch {
                let problem = error as? DuskError
                let storage = error is DatabaseError || problem == .unsafePath || problem == .unsafeOpen
                if let observation = current, problem != .identity, problem != .notFound, problem != .invalidInput,
                   observation.hasStop || storage || problem == .storage || problem == .uncertain {
                    if observations.first?.request == observation.request {
                        observations[0] = observation
                    } else {
                        observations.append(observation)
                    }
                    markFailure(nil)
                } else if storage {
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

extension AttemptObservation {
    /// The live writer and receipt checks interpret the same sample the same way.
    func apply(to attempt: inout Attempt, late: Bool, afterClosure: Bool, at time: Int64) throws {
        attempt.contact = contact
        if let report {
            try attempt.receive(report, at: time, late: late)
        }
        if let proof { try attempt.observe(proof, afterClosure: afterClosure, at: time) }
        if let prefix = reportedThrough, report?.interruption != .reconstructed {
            guard report != nil, prefix >= 0, prefix <= attempt.acknowledged else { throw DuskError.conflict }
            attempt.reportedThrough = max(attempt.reportedThrough, prefix)
        }
    }
}

extension ReceiverReport {
    /// The event envelope binds a Stop independently of status. Keep the
    /// disputed page as evidence only if its rejection can be reproduced.
    fileprivate func requireRejectedStop(
        for attempt: Attempt, late: Bool, time: Int64, revision: Int, in db: Database
    ) throws {
        try validateEvents(for: attempt.order)
        guard hasStop else { throw DuskError.incompatible }
        var check = attempt
        do {
            try check.receive(self, at: time, late: late)
        } catch DuskError.identity { return } // The envelope passed, so the status is invalid.
        catch DuskError.conflict { return }
        do {
            _ = try Portfolio.newEvents(self, for: attempt.id, before: revision, in: db)
        } catch DuskError.conflict { return }
        throw DuskError.incompatible
    }
}

extension DispatchRecord {
    @discardableResult
    func validate(
        in db: Database, history: UUID, revision: Int, receipt: Reply, evidence: Data, prior: inout DispatchLedger
    ) throws -> DispatchEvidence {
        let facts = try Wire.decode(DispatchEvidence.self, from: evidence)
        guard key.history == history, source == revision - 1, receipt.reference == key.operation.uuidString,
              let row = try Row.fetchOne(db, sql: "SELECT * FROM attempts WHERE id=?", arguments: [key.attempt.uuidString])
        else { throw DuskError.incompatible }
        let attempt = try row.body(Attempt.self)
        guard try attempt.order.identity == key, facts.acknowledged <= attempt.acknowledged,
              try row.decode(Int.self, forColumn: "revision") == revision ? kind == .claim : kind != .claim
        else { throw DuskError.incompatible }
        if kind != .observation {
            guard facts.report == nil, facts.proof == nil, facts.contact == nil else { throw DuskError.incompatible }
        }
        let order = attempt.order
        if kind == .claim {
            guard order.predecessor == prior.latest(key.operation)?.id, prior.successors[key.operation] == nil,
                  time == attempt.claimedAt, time < order.validUntil else { throw DuskError.incompatible }
            if let retry = order.retryRevision {
                guard let id = order.predecessor, let permit = prior.retries[id], permit.revision == retry,
                      prior.canStart(key.operation, at: time), order.validUntil <= permit.permission.validUntil
                else { throw DuskError.incompatible }
                prior.retries[id] = .init(permission: permit.permission, revision: retry, consumedBy: attempt.id)
            } else {
                guard prior.provenUnsent(key.operation) else { throw DuskError.incompatible }
            }
            prior.attempts.append(Attempt(order: order, claimedAt: time, slot: attempt.slot))
        }
        guard let index = prior.attempts.lastIndex(where: { $0.id == key.attempt }) else { throw DuskError.incompatible }
        var state = prior.attempts[index]
        switch kind {
        case .claim: break
        case .initiation:
            guard state.delivery == .uncertain, state.initiatedAt == nil else { throw DuskError.incompatible }
            state.initiatedAt = time
            state.delivery = .dispatched
        case .observation:
            guard let contact = facts.contact, (facts.proof != nil) == (facts.proofAfterClosure != nil),
                  facts.acknowledged >= state.acknowledged else { throw DuskError.incompatible }
            let input = AttemptObservation(report: facts.report, proof: facts.proof, contact: contact,
                                           reportedThrough: facts.reportedThrough)
            let late = facts.retainedLateReply == true
            let currentProof = facts.proofAfterClosure == true && !late
            let rejected = contact == .incompatible && facts.report != nil
            if rejected, let report = facts.report {
                guard facts.reportedThrough == nil, facts.acknowledged == state.acknowledged,
                      !currentProof || (state.launchClosed && facts.proof?.clearsWriters == false),
                      try Int.fetchOne(db, sql: "SELECT 1 FROM workerEvents WHERE revision=?", arguments: [revision]) == nil
                else { throw DuskError.incompatible }
                try report.requireRejectedStop(for: state, late: late, time: time, revision: revision, in: db)
                _ = try Portfolio.stopRevision(for: state, through: revision, in: db)
                state.stopObserved = true
                state.contact = .incompatible
                if let proof = facts.proof { try state.observe(proof, afterClosure: currentProof, at: time) }
            } else {
                for event in facts.report?.events ?? [] {
                    guard let stored = try Row.fetchOne(db, sql: """
                        SELECT * FROM workerEvents WHERE id=? AND attempt=? AND sequence=? AND revision<=?
                        """, arguments: [event.id.uuidString, attempt.id.uuidString, event.sequence, revision]),
                          try stored.body(MaterialEvent.self) == event else { throw DuskError.incompatible }
                }
                try input.apply(to: &state, late: late, afterClosure: currentProof, at: time)
            }
            prior.proofHolds = prior.updatedHolds(
                for: state, proof: facts.proof, afterClosure: currentProof,
                unordered: facts.report == nil && !late, revision: revision)
            state.acknowledged = facts.acknowledged
            // Earlier writers omitted first activity on an overtaken page.
            // One also ignored an acknowledgment after the stream ended.
            // The stored digest must match the exact historical state.
            let previous = prior.attempts[index]
            if !rejected, late, let page = facts.report, page.highWater <= previous.highWater,
               try state.stateDigest != facts.stateDigest {
                if page.active && previous.activityAt == nil {
                    state.activityAt = nil
                } else if previous.stream == .ended && page.stream != .ended,
                          previous.launchClosed && page.launchClosed, previous.terminal == page.result,
                          (previous.delivery == .accepted && page.disposition == .accepted
                           || previous.delivery == .excluded && page.disposition == .excluded),
                          page.interruption == nil || page.interruption == previous.interruption,
                          page.stopped && !previous.controlDelivered && facts.proofAfterClosure == true {
                    state.controlDelivered = false
                }
            }
        }
        guard state.delivery == facts.delivery, state.resources == facts.reservations,
              try state.stateDigest == facts.stateDigest else { throw DuskError.incompatible }
        prior.attempts[index] = state
        return facts
    }
}

extension Portfolio {
    /// Recovery can release a held request only when the stored decisions
    /// still account for the effective restrictions and writer evidence.
    func validateRecovery(_ records: Records, in db: Database) throws {
        guard try Receipts.validateHistory(db, reference: reference, records: records) == records.dispatch.proofHolds
        else { throw DuskError.incompatible }
        try records.validateOperations(db)
    }

    /// SQLite can skip an update that writes identical bytes. Change and
    /// restore one value in a single transaction so a reader never sees
    /// a different pause decision and recovery tests the commit itself.
    fileprivate func probeWrites() throws -> Records {
        try database.write { db in
            try verifyOwnership(db)
            for _ in 0..<2 {
                try db.execute(sql: """
                    UPDATE portfolio SET paused=1-paused WHERE singleton=1 AND history=? AND owner=?
                    """, arguments: [reference.history.uuidString, OwnerID.current])
                guard db.changesCount == 1 else { throw DuskError.incompatible }
            }
            let records = try readRecords(db)
            try validateRecovery(records, in: db)
            return records
        }
    }

    /// Recompute on the writer's snapshot. Even a claim that lost only an
    /// unrelated revision must not reserve a different attempt by accident.
    func claim(
        _ plan: DispatchPlan, capacity: Int, supports: (Intent) -> Bool,
        request: UUID, now: () -> Int64, beforeCommit: () throws -> Void = {}
    ) throws -> Records {
        try handoff.starting(plan.attempt.operation, writers: plan.attempt.order.writerKeys) { blocked in
            try database.write { db in
                try verifyOwnership(db)
                let current = try readRecords(db)
                let time = now()
                guard current.history == reference.history, current.revision == plan.source,
                      let fresh = try current.nextClaim(at: time, id: plan.attempt.id, capacity: capacity,
                                                        excluding: blocked.operations, avoiding: blocked.writers,
                                                        supports: supports),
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
                let saved = try current.updatingEligibility(in: db, at: time)
                try beforeCommit()
                return saved
            }
        }
    }

    /// Preparation can yield. Initiation cannot. The final authority check
    /// and the nonblocking first write share the Owner writer's ordering.
    func initiate(
        _ attempt: Attempt, request: UUID, now: () -> Int64,
        send: () throws -> Void
    ) throws -> Records {
        try handoff.starting(attempt.operation, writers: attempt.order.writerKeys) { blocked in
            let current = try load()
            let time = now()
            guard !current.dispatch.includingSuccessors(of: blocked.operations).contains(attempt.operation),
                  current.allowsHandoff(attempt, at: time) else { throw DuskError.held }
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
                return try readRecords(db)
            }
        }
    }

    @discardableResult
    func observe(
        _ id: UUID, _ input: AttemptObservation, request: UUID, time: Int64,
        now: (@Sendable () -> Int64)? = nil, observer: DispatchObserver = DispatchObserver()
    ) throws -> Records {
        let observation = PendingObservation(input, request: request, time: time)
        if let observation, observation.key.attempt != id { throw DuskError.identity }
        return try handoff.serialized(observation: observation) { pending, local in
            var confirmed: UUID?
            let saved: Records = try database.write { db in
                try verifyOwnership(db)
                let facts = try readRecords(db)
                guard facts.history == reference.history, let original = facts.dispatch.attempts.first(where: { $0.id == id })
                else { throw DuskError.notFound }
                if let prior = input.prior, prior.order != original.order { throw DuskError.identity }
                if let prior = input.receiverPrior, prior.order != original.order { throw DuskError.identity }
                try input.proof?.validate(for: original.order)
                let recovering = pending.first?.request == request
                if let observation = local {
                    guard try observation.key == original.order.identity else { throw DuskError.identity }
                    let committed = try observation.committed(in: db, reference: reference, records: facts)
                    if recovering { try validateRecovery(facts, in: db) }
                    if committed {
                        if observation.hasStop {
                            guard original.stopObserved, facts.dispatch.stopped.contains(original.operation)
                            else { throw DuskError.conflict }
                        }
                        return facts
                    }
                }
                let disputed = try local?.disputesClearance(
                    in: db, pending: pending, reference: reference, records: facts) == true
                local?.writes = []
                var page = input
                page.proof = nil
                var received = original
                var events: [MaterialEvent] = []
                let revision = facts.revision + 1
                let late = input.latePage(for: original)
                do {
                    if let report = input.report, report.interruption != .reconstructed {
                        guard input.contact != .incompatible,
                              (input.receiverPrior ?? input.prior ?? original).acceptsPage(report)
                        else { throw DuskError.conflict }
                        events = try Self.newEvents(report, for: id, before: revision, in: db)
                    }
                    try page.apply(to: &received, late: late, afterClosure: false, at: time)
                } catch let error as DuskError
                    where error == .conflict || (error == .identity && input.report?.hasStop == true) {
                    if error == .conflict, recovering, input.contact == .connected,
                       let report = input.report, !report.hasStop, report.interruption != .reconstructed,
                       input.proof?.targetMatches != true, let prior = input.receiverPrior ?? input.prior,
                       prior.acknowledged <= original.acknowledged,
                       input.reportedThrough == nil || input.reportedThrough == prior.acknowledged {
                        // A failed write can queue a page before its first status
                        // check. The conflict may predate the intervening write.
                        // Verify the binding and contents without applying it again.
                        try report.validate(for: prior.order)
                        // Repeated deliveries must agree on the entire event.
                        for event in report.events {
                            guard report.events.first(where: { $0.id == event.id || $0.sequence == event.sequence }) == event
                            else { throw DuskError.conflict }
                        }
                        return facts
                    }
                    events = []
                    received = original
                    received.contact = .incompatible
                    page.reportedThrough = nil
                    page.contact = .incompatible
                    if let report = input.report, report.hasStop {
                        try report.requireRejectedStop(for: original, late: late, time: time, revision: revision, in: db)
                        received.stopObserved = true
                    } else {
                        guard input.proof?.targetMatches == true else { throw DuskError.conflict }
                        page.report = nil
                    }
                }
                var sample = page
                let unchangedRelease = original.cleared && original.observer == input.proof
                    && facts.dispatch.proofHolds[id] == nil
                // A changed prefix must not give old clearance a new timestamp.
                if !unchangedRelease || page.report == nil { sample.proof = input.proof }
                // The page itself can establish closure before the observer runs.
                // A competing unknown cannot cancel a sighting while Stop is pending.
                let heldWriters = facts.dispatch.proofHolds[id]?.proof.writers
                let retainedWriter = sample.proofAfterClosure && received.releasedSlot && !received.cleared
                    && sample.proof?.writers == .present && (heldWriters == nil || heldWriters == .unknown)
                let afterClearance = sample.prior?.cleared == true && original.cleared
                    && facts.dispatch.acceptsWarning(sample.proof, for: original)
                let liveWarning = local?.checkedWarning == true && (retainedWriter || afterClearance)
                let weaker = local?.competingPresence == true && received.releasedSlot
                    && sample.proof?.writers == .unknown
                    && (heldWriters ?? original.observer?.writers) == .present
                let stale = disputed || weaker || (!liveWarning && sample.staleProof(
                    for: original, in: facts, contested: local?.contested == true))
                let retained = page.report != nil && late
                let proofTime = input.proofTime ?? time
                // Keep an unordered check separate even on the same clock tick.
                // A late page says nothing about the order of that check.
                let separateProof = proofTime != time || sample.missingSample
                    || (page.contact == .incompatible && sample.proof?.clearsWriters == true && !stale)
                    || (retained && !stale && sample.proofAfterClosure) || (!retained && stale)
                let split = page.report != nil && input.proofRequest != nil && sample.proof != nil && separateProof
                let currentProof = sample.proofAfterClosure && !stale && (!retained || split)
                var attempt = received
                if let proof = sample.proof { try attempt.observe(proof, afterClosure: currentProof, at: proofTime) }
                let holds = facts.dispatch.updatedHolds(
                    for: attempt, proof: sample.proof, afterClosure: currentProof,
                    unordered: (page.report == nil || split) && !stale, revision: split ? revision + 1 : revision)
                let rejected = page.contact == .incompatible && page.report != nil
                if events.isEmpty && attempt == original && (!retained || rejected) && (!stale || page.contact == .incompatible)
                    && holds == facts.dispatch.proofHolds {
                    if local?.hasStop == true && !facts.dispatch.stopped.contains(original.operation) { throw DuskError.conflict }
                    if !rejected { return facts }
                    if try Self.repeatedRejection(page.report, for: id, in: db) { return facts }
                }
                // Compute the prefix from the saved sequences plus this batch.
                // Never acknowledge across a hole, even after a terminal result.
                let batch = Set(events.map(\.sequence))
                while !rejected && attempt.acknowledged < attempt.highWater {
                    let next = attempt.acknowledged + 1
                    if !batch.contains(next) {
                        guard try Int.fetchOne(db, sql: """
                            SELECT 1 FROM workerEvents WHERE attempt=? AND sequence=?
                            """, arguments: [id.uuidString, next]) != nil else { break }
                    }
                    attempt.acknowledged = next
                }
                // The page owns the events and any new Stop. Commit both
                // observations together so recovery can verify the pair.
                received.acknowledged = attempt.acknowledged
                let first = try Self.record(split ? received : attempt, kind: .observation, facts: facts, request: request,
                                            time: page.report == nil ? proofTime : time, observation: split ? page : sample,
                                            retainedLateReply: retained || (!split && stale), in: db)
                local?.writes.append(first)
                if split, let proofRequest = input.proofRequest {
                    let check = AttemptObservation(proof: sample.proof, contact: received.contact,
                                                   prior: sample.proofAfterClosure ? received : nil)
                    let second = try Self.record(attempt, kind: .observation, facts: facts, request: proofRequest,
                                                 time: proofTime, observation: check, retainedLateReply: stale,
                                                 continuation: true, in: db)
                    local?.writes.append(second)
                }
                for event in events {
                    try db.execute(sql: "INSERT INTO workerEvents VALUES (?, ?, ?, ?, ?)",
                                   arguments: [event.id.uuidString, id.uuidString, event.sequence, revision, try Wire.encode(event)])
                }
                if attempt.stopObserved {
                    try db.execute(sql: """
                        UPDATE operations SET stopped=? WHERE operation=? AND stopped IS NULL
                        """, arguments: [revision, attempt.operation.uuidString])
                    if rejected {
                        local?.restrictionRevision = try Self.stopRevision(for: original, through: revision, in: db)
                    }
                }
                for key in original.resources where !attempt.resources.contains(key) {
                    try db.execute(sql: "DELETE FROM reservations WHERE resource=? AND attempt=?",
                                   arguments: [key, id.uuidString])
                    guard db.changesCount == 1 else { throw DuskError.incompatible }
                }
                try Self.update(attempt, in: db)
                if !original.verified && attempt.verified { confirmed = attempt.operation }
                if holds != facts.dispatch.proofHolds {
                    db.afterNextTransaction { [proofHolds] _ in proofHolds.withLock { $0 = holds } }
                }
                // The receipt keeps the observation time. Permissions can expire or
                // new work can enter the queue before this write succeeds.
                return try facts.updatingEligibility(in: db, at: now?() ?? time, proofHolds: holds)
            }
            // The effect proof and receipt are durable before publication.
            local?.didCommit = true
            if let confirmed { try observer.reached(.received, confirmed, id) }
            return saved
        }
    }

    /// Repeated sampling is quiet, but a different disputed page still has
    /// its own evidence even when the operation is already stopped.
    private static func repeatedRejection(_ report: ReceiverReport?, for id: UUID, in db: Database) throws -> Bool {
        let row = try Row.fetchOne(db, sql: """
            SELECT body FROM receipts JOIN evidence USING(revision)
            WHERE caller=? AND json_extract(CAST(normalized AS TEXT), '$.key.attempt')=?
              AND json_extract(CAST(body AS TEXT), '$.contact')='incompatible'
              AND json_type(CAST(body AS TEXT), '$.report')='object'
            ORDER BY revision DESC LIMIT 1
            """, arguments: [OwnerID.dispatcher, id.uuidString])
        return try row?.body(DispatchEvidence.self).report == report
    }

    /// A stored event can disprove a later page only if its own committed
    /// report identifies the same attempt and contains that exact event.
    private static func recordedReport(at revision: Int, in db: Database) throws -> (ReceiverReport, Attempt.Contact?) {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT request, normalized, body FROM receipts JOIN evidence USING(revision)
            WHERE caller=? AND revision=?
            """, arguments: [OwnerID.dispatcher, revision]),
              let reply = try Receipts.find(db, caller: OwnerID.dispatcher, id: row.id("request")),
              reply.kind == .committed, reply.revision == revision else { throw DuskError.incompatible }
        let record = try Wire.decode(DispatchRecord.self, from: row["normalized"])
        let evidence = try row.body(DispatchEvidence.self)
        guard record.kind == .observation, record.source == revision - 1,
              reply.reference == record.key.operation.uuidString, let report = evidence.report, report.key == record.key,
              let source = try Row.fetchOne(db, sql: "SELECT body FROM attempts WHERE id=? AND operation=? AND revision<?",
                                            arguments: [record.key.attempt.uuidString, record.key.operation.uuidString, revision])
        else { throw DuskError.incompatible }
        let order = try source.body(Attempt.self).order
        do {
            if evidence.contact == .connected { try report.validate(for: order) }
            else { try report.validateEvents(for: order) }
        } catch DuskError.identity {
            throw DuskError.incompatible
        }
        return (report, evidence.contact)
    }

    /// Replay already checks that reported events were saved. Check the other
    /// direction once per stored event, reading each originating page once.
    static func validateEventOrigins(in db: Database) throws {
        let rows = try Row.fetchCursor(db, sql: "SELECT * FROM workerEvents ORDER BY revision")
        var source: (revision: Int, page: ReceiverReport)?
        while let row = try rows.next() {
            let revision = try row.decode(Int.self, forColumn: "revision")
            if source?.revision != revision {
                let (page, contact) = try recordedReport(at: revision, in: db)
                guard contact == .connected else { throw DuskError.incompatible }
                source = (revision, page)
            }
            let event = try row.body(MaterialEvent.self)
            guard let page = source?.page, try row.id("attempt") == page.key.attempt,
                  try row.id("id") == event.id, try row.decode(Int.self, forColumn: "sequence") == event.sequence,
                  page.events.contains(event) else { throw DuskError.incompatible }
        }
    }

    fileprivate static func stopRevision(for prior: Attempt, through revision: Int, in db: Database) throws -> Int {
        guard let row = try Row.fetchOne(db, sql: """
            SELECT receipts.* FROM operations JOIN receipts ON stopped=revision WHERE operation=?
            """, arguments: [prior.operation.uuidString]) else { throw DuskError.incompatible }
        let stopped = try row.decode(Int.self, forColumn: "revision")
        guard stopped <= revision, !prior.stopObserved || stopped < revision else { throw DuskError.incompatible }
        if stopped == revision { return stopped }
        if try row.decode(String.self, forColumn: "caller") == OwnerID.current {
            guard let reply = try Receipts.find(db, caller: OwnerID.current, id: row.id("request")),
                  reply.kind == .committed, reply.reference == prior.operation.uuidString,
                  case .stop(let stop) = try Wire.decode(Change.self, from: row["normalized"]),
                  stop.operation == prior.operation else { throw DuskError.incompatible }
        } else {
            let (report, _) = try recordedReport(at: stopped, in: db)
            guard report.hasStop, report.key.operation == prior.operation else { throw DuskError.incompatible }
        }
        return stopped
    }

    fileprivate static func newEvents(
        _ report: ReceiverReport, for id: UUID, before revision: Int, in db: Database
    ) throws -> [MaterialEvent] {
        var events: [MaterialEvent] = []
        for event in report.events {
            if let other = events.first(where: { $0.id == event.id || $0.sequence == event.sequence }) {
                guard other == event else { throw DuskError.conflict }
                continue
            }
            if let row = try Row.fetchOne(db, sql: """
                SELECT * FROM workerEvents WHERE (id=? OR (attempt=? AND sequence=?)) AND revision<?
                """, arguments: [event.id.uuidString, id.uuidString, event.sequence, revision]) {
                let stored = try row.body(MaterialEvent.self)
                let owner = try row.id("attempt")
                guard try row.id("id") == stored.id, try row.decode(Int.self, forColumn: "sequence") == stored.sequence
                else { throw DuskError.incompatible }
                if owner != id || stored != event {
                    if report.hasStop {
                        let source = try row.decode(Int.self, forColumn: "revision")
                        let (page, contact) = try recordedReport(at: source, in: db)
                        guard contact == .connected, page.key.attempt == owner, page.events.contains(stored)
                        else { throw DuskError.incompatible }
                    }
                    throw DuskError.conflict
                }
            } else {
                events.append(event)
            }
        }
        return events
    }

    private static func update(_ attempt: Attempt, in db: Database) throws {
        try db.execute(sql: "UPDATE attempts SET body=?, current=? WHERE id=? AND operation=?",
                       arguments: [try Wire.encode(attempt), !attempt.cleared, attempt.id.uuidString, attempt.operation.uuidString])
        guard db.changesCount == 1 else { throw DuskError.stale }
    }

    @discardableResult
    private static func record(
        _ attempt: Attempt, kind: DispatchRecord.Kind, facts: Records, request: UUID,
        time: Int64, observation: AttemptObservation? = nil, retainedLateReply: Bool = false,
        continuation: Bool = false, in db: Database
    ) throws -> PendingObservation.Write {
        let source = continuation ? facts.revision + 1 : facts.revision
        let revision = source + 1
        let record = try DispatchRecord(key: attempt.order.identity, source: source, time: time, kind: kind)
        let proof = try DispatchEvidence(stateDigest: attempt.stateDigest, report: observation?.report, proof: observation?.proof,
                                     contact: observation?.contact, delivery: attempt.delivery,
                                     acknowledged: attempt.acknowledged, reportedThrough: observation?.reportedThrough,
                                     reservations: attempt.resources, retainedLateReply: retainedLateReply ? true : nil,
                                     proofAfterClosure: observation?.proof == nil ? nil : observation?.proofAfterClosure)
        let stop = !continuation && attempt.stopObserved && !facts.dispatch.stopped.contains(attempt.operation)
        try db.execute(sql: """
            UPDATE portfolio SET revision=?, authorityRevision=authorityRevision+?
            WHERE revision=? AND history=? AND owner=?
            """, arguments: [revision, stop ? 1 : 0, source, record.key.history.uuidString, OwnerID.current])
        guard db.changesCount == 1 else { throw DuskError.stale }
        let reply = Reply(.committed, "Dispatch evidence recorded.", requestID: request,
                          reference: attempt.operation.uuidString, revision: revision)
        try Receipts.insert(db, caller: OwnerID.dispatcher, normalized: Wire.encode(record), reply: reply)
        try db.execute(sql: "INSERT INTO evidence VALUES (?, ?)", arguments: [revision, try Wire.encode(proof)])
        return .init(request: request, revision: revision, time: time, evidence: proof)
    }
}
