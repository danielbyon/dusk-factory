import DuskInterface
import Foundation
import GRDB

/// The outbox always contains the original intent. This index separates a
/// renewal of its authority from a successor with a different intended effect.
struct DispatchLedger: Equatable, Sendable {
    struct Retry: Equatable, Sendable {
        let permission: RetryPermission
        let revision: Int
        let consumedBy: UUID?
    }

    // Receipts identify the current unresolved observation, both while the
    // writer is retained and after a later check calls a release into doubt.
    struct ProofHold: Equatable, Sendable {
        let proof: EffectObservation
        let writerKeys: [String]
        // An identical finding can recur after an intervening clearance.
        let revision: Int
    }
    typealias ProofHolds = [UUID: ProofHold]
    var proofHolds = ProofHolds()

    /// A later sighting can block use of the same checkout or scratch space.
    /// Leave the reservation with whoever owns it now.
    var disputedWriterKeys: Set<String> {
        Set(proofHolds.values.flatMap(\.writerKeys))
    }

    var stopped = Set<UUID>()
    var successors: [UUID: UUID] = [:]
    var eligibleSince: [UUID: Int64] = [:]
    var renewals: [GrantUse] = []
    var attempts: [Attempt] = []
    var reservations: [String: UUID] = [:]
    var retries: [UUID: Retry] = [:]
    var retryPermissions: [RetryPermission] = []

    init() {}

    init(_ db: Database, proofHolds: ProofHolds) throws {
        self.proofHolds = proofHolds
        guard try db.tableExists("operations") else { return }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM operations") {
            let operation = try row.id("operation")
            if row.hasValue("stopped") { stopped.insert(operation) }
            if row.hasValue("successor") { successors[operation] = try row.id("successor") }
            eligibleSince[operation] = try row.decode(Int64?.self, forColumn: "eligibleSince")
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM renewals ORDER BY revision") {
            let use = try row.body(GrantUse.self)
            guard try row.id("operation") == use.operation, try row.id("permission") == use.grant
            else { throw DuskError.incompatible }
            renewals.append(use)
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM attempts ORDER BY revision") {
            let attempt = try row.body(Attempt.self)
            guard try row.id("id") == attempt.id, try row.id("operation") == attempt.operation,
                  try row.decode(Bool.self, forColumn: "current") == !attempt.cleared
            else { throw DuskError.incompatible }
            attempts.append(attempt)
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM reservations") {
            let key = try row.decode(String.self, forColumn: "resource")
            reservations[key] = try row.id("attempt")
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM retries") {
            let permission = try row.body(RetryPermission.self)
            guard try row.id("predecessor") == permission.attempt else { throw DuskError.incompatible }
            retries[permission.attempt] = Retry(
                permission: permission, revision: try row.decode(Int.self, forColumn: "revision"),
                consumedBy: try row.hasValue("consumedBy") ? row.id("consumedBy") : nil)
        }
        // The unique row names the effective permit. Earlier decisions stay
        // in the Owner's ordered receipts, including permits that expired unused.
        if !retries.isEmpty {
            let rows = try Row.fetchCursor(db, sql: """
                SELECT normalized, reply FROM receipts WHERE caller=?
                    AND json_valid(CAST(normalized AS TEXT))
                    AND json_type(CAST(normalized AS TEXT), '$.authorizeRetry') IS NOT NULL
                ORDER BY revision
                """, arguments: [OwnerID.current])
            while let row = try rows.next() {
                let reply = try Wire.decode(Reply.self, from: row.decode(Data.self, forColumn: "reply"))
                if reply.kind == .committed {
                    let bytes = try row.decode(Data.self, forColumn: "normalized")
                    guard case .authorizeRetry(let permit) = try Wire.decode(Change.self, from: bytes)
                    else { throw DuskError.incompatible }
                    retryPermissions.append(permit)
                }
            }
        }
    }

    func latest(_ operation: UUID) -> Attempt? { attempts.last { $0.operation == operation } }
    func success(_ operation: UUID) -> Bool { attempts.contains { $0.operation == operation && $0.verified } }

    func observation(for attempt: Attempt, proof: EffectObservation? = nil) -> AttemptObservation {
        AttemptObservation(proof: proof, prior: attempt, priorHoldRevision: proofHolds[attempt.id]?.revision ?? 0)
    }

    // Competing checks cannot establish which ran last. A sighting can
    // strengthen an unknown writer hold on a released attempt, never weaken it.
    func acceptsWarning(_ proof: EffectObservation?, for attempt: Attempt) -> Bool {
        guard let held = proofHolds[attempt.id], !held.writerKeys.isEmpty else { return true }
        return attempt.cleared && held.proof.writers == .unknown && proof?.writers == .present
    }

    func updatedHolds(
        for attempt: Attempt, proof: EffectObservation?, afterClosure: Bool, unordered: Bool, revision: Int
    ) -> ProofHolds {
        guard attempt.releasedSlot, let proof, proof.targetMatches else { return proofHolds }
        // An unordered observation can dispute the basis of a new send.
        // It cannot release a writer or erase stronger evidence.
        let disputedBasis = !afterClosure && proof.disputesEffect(of: attempt)
            && (attempt.provenUnsent || attempt.hasAmbiguousEffect)
        if !afterClosure {
            guard unordered, !proof.clearsWriters || disputedBasis,
                  acceptsWarning(proof, for: attempt) else { return proofHolds }
        }
        var holds = proofHolds
        // Exclusion settles launch only. Even a clear writer can leave the
        // effect unknown. Accepted ambiguities follow the retry rules instead.
        let uncertainExclusion = attempt.delivery == .excluded && (proof.effect == .unknown || proof.effect == .ambiguous)
        let unresolvedEffect = uncertainExclusion && attempt.independentEffect == nil && attempt.partialEffect == nil
        if !attempt.cleared || !proof.clearsWriters || unresolvedEffect || disputedBasis {
            guard holds[attempt.id]?.proof != proof else { return proofHolds }
            let keys = proof.clearsWriters ? [] : attempt.order.writerKeys
            holds[attempt.id] = ProofHold(proof: proof, writerKeys: keys, revision: revision)
        } else {
            holds.removeValue(forKey: attempt.id)
        }
        return holds
    }

    func needsInspection(_ attempt: Attempt) -> Bool {
        attempt.needsInspection || proofHolds[attempt.id] != nil
    }

    private func unsent(_ attempt: Attempt) -> Bool {
        attempt.provenUnsent && proofHolds[attempt.id] == nil
    }

    /// Follow just the affected chains while a new observation awaits its write.
    func includingSuccessors(of blocked: Set<UUID>) -> Set<UUID> {
        var result = blocked
        for operation in blocked {
            var current = operation
            while let next = successors[current], result.insert(next).inserted { current = next }
        }
        return result
    }

    /// A replacement depends on every earlier operation it displaced.
    /// A late observation still belongs to the original attempt.
    func predecessorsUnsent(_ operation: UUID) -> Bool {
        var current = operation
        var visited = Set<UUID>()
        while let prior = successors.first(where: { $0.value == current })?.key {
            guard visited.insert(prior).inserted,
                  attempts.allSatisfy({ $0.operation != prior || unsent($0) }) else { return false }
            current = prior
        }
        return true
    }

    func provenUnsent(_ operation: UUID, before claim: UUID? = nil) -> Bool {
        predecessorsUnsent(operation) && attempts.prefix { $0.id != claim }.allSatisfy {
            $0.operation != operation || unsent($0)
        }
    }

    /// An excluded claim spends its permit but leaves each earlier
    /// ambiguous acceptance to be checked under its own identity.
    func retryBases(_ operation: UUID, before claim: UUID? = nil) -> [Attempt] {
        guard predecessorsUnsent(operation), !success(operation) else { return [] }
        var bases: [Attempt] = []
        for prior in attempts.prefix(while: { $0.id != claim }) where prior.operation == operation && !unsent(prior) {
            guard prior.mayRetry, proofHolds[prior.id] == nil else { return [] }
            bases.append(prior)
        }
        return bases
    }

    func permitsRetry(_ permit: RetryPermission, at time: Int64) -> Bool {
        guard permit.acknowledgeDuplicate, time < permit.validUntil,
              latest(permit.operation)?.id == permit.attempt, !retryBases(permit.operation).isEmpty
        else { return false }
        guard let prior = retries[permit.attempt] else { return true }
        return prior.consumedBy == nil && prior.permission.validUntil <= time
    }

    func freeSlot(capacity: Int) -> Int? {
        (0..<capacity).first { reservations["slot:\($0)"] == nil }
    }

    func canStart(_ operation: UUID, at time: Int64) -> Bool {
        guard !stopped.contains(operation), successors[operation] == nil, !success(operation) else { return false }
        guard let last = latest(operation) else { return predecessorsUnsent(operation) }
        // Excluding a new claim cannot undo an earlier acceptance or
        // restore the retry permission consumed by that claim.
        if provenUnsent(operation) { return true }
        guard !retryBases(operation).isEmpty, let retry = retries[last.id], retry.consumedBy == nil,
              retry.permission.acknowledgeDuplicate, retry.permission.operation == operation,
              time < retry.permission.validUntil else { return false }
        return true
    }
}

extension Records {
    func currentIntent(for task: UUID) -> Intent? {
        intents.first { $0.scope.task == task && dispatch.successors[$0.operation] == nil }
    }

    func dispatchAllowed(_ operation: UUID, at time: Int64) -> Bool {
        guard let intent = intents.first(where: { $0.operation == operation }),
              let task = try? task(intent.scope.task), let selection = try? selection(task.selection),
              currentIntent(for: task.id) == intent,
              obligations.contains(where: { $0.task == task.id && $0.kind == .review &&
                  $0.disposition == .required && $0.scope == task.target }),
              assignmentGate(task, selection: selection, at: time).verified
        else { return false }
        return true
    }

    /// The predecessor had no dispatch path. Only a complete assignment
    /// chain from that exact schema can become a new unsent operation.
    func validateOperations(_ db: Database) throws {
        let migrated = try db.tableExists("operations")
        var seen = Set<UUID>()
        for intent in intents {
            let operation = intent.operation
            let task = try task(intent.scope.task)
            let choice = try selection(task.selection)
            guard let original = grants.first(where: { $0.id == intent.permission }),
                  original.scope == .assignment(intent.scope), original.project == choice.project,
                  original.issuer == owner, original.expected.history == history, original.useLimit == 1,
                  intent.target == task.target, task.target == choice.target, intent.scope.head == task.target.head.commit,
                  intent.scope.recipient == task.agreement.responsible, intent.scope.evidence == task.agreement.evidence,
                  intent.agreementRevision == task.agreementRevision, intent.scope.revision <= task.revision,
                  uses.contains(GrantUse(grant: original.id, operation: operation, at: intent.preparedAt)),
                  try Bool.fetchOne(db, sql: """
                      SELECT EXISTS(SELECT 1 FROM outbox o JOIN grantUses u USING(operation)
                        WHERE o.operation=? AND o.task=? AND o.permission=? AND u.permission=o.permission)
                      """, arguments: [operation.uuidString, task.id.uuidString, original.id.uuidString]) == true
            else { throw DuskError.incompatible }
            if !migrated {
                guard intent.scope.responsibility == .readOnlyReview, intent.scope.scratch == nil
                else { throw DuskError.incompatible }
            }
            if let next = dispatch.successors[operation] {
                guard next != operation,
                      intents.contains(where: { $0.operation == next && $0.scope.task == task.id })
                else { throw DuskError.incompatible }
            } else {
                guard seen.insert(task.id).inserted else { throw DuskError.incompatible }
            }
        }
        guard seen == Set(intents.map(\.scope.task)) else { throw DuskError.incompatible }
        guard migrated else { return }
        try Portfolio.validateEventOrigins(in: db)
        guard try Int.fetchOne(db, sql: """
            SELECT count(*) FROM operations JOIN outbox USING(operation) WHERE operations.task = outbox.task
            """) == intents.count else { throw DuskError.incompatible }
        for use in dispatch.renewals {
            guard let intent = intents.first(where: { $0.operation == use.operation }),
                  let grant = grants.first(where: { $0.id == use.grant }), case .assignment(let scope) = grant.scope,
                  intent.scope.sameEffect(as: scope), grant.issuer == owner, grant.expected.history == history,
                  grant.useLimit == 1, grant.issuedAt == use.at, use.at < grant.validUntil,
                  uses.filter({ $0.grant == use.grant }).count == 1
            else { throw DuskError.incompatible }
        }
        for (id, retry) in dispatch.retries {
            guard dispatch.attempts.contains(where: { $0.id == id && $0.operation == retry.permission.operation }),
                  retry.permission.expected.history == history, retry.permission.acknowledgeDuplicate,
                  let row = try Row.fetchOne(db, sql: "SELECT * FROM receipts WHERE revision=? AND caller=?",
                                             arguments: [retry.revision, owner]),
                  try row.decode(Data.self, forColumn: "normalized") == Wire.encode(Change.authorizeRetry(retry.permission)),
                  let result = try Receipts.find(db, caller: owner, id: row.id("request")),
                  result.reference == retry.permission.operation.uuidString, result.kind == .committed
            else { throw DuskError.incompatible }
            if let claimed = retry.consumedBy {
                guard dispatch.attempts.contains(where: {
                    $0.id == claimed && $0.order.predecessor == id && $0.order.retryRevision == retry.revision
                }) else { throw DuskError.incompatible }
            }
        }
        var held: [String: UUID] = [:]
        var previous: [UUID: Attempt] = [:]
        for attempt in dispatch.attempts {
            let order = attempt.order
            try order.validate()
            let prior = previous.updateValue(attempt, forKey: attempt.operation)
            guard prior?.id == order.predecessor else { throw DuskError.incompatible }
            if let revision = order.retryRevision {
                guard let prior, let retry = dispatch.retries[prior.id],
                      retry.revision == revision, retry.consumedBy == attempt.id
                else { throw DuskError.incompatible }
            }
            guard order.history == history,
                  let intent = intents.first(where: { $0.operation == attempt.operation }),
                  intent.target == order.target, intent.scope.sameEffect(as: order.scope),
                  order.assignment == intent.permission, uses.contains(where: {
                      $0.grant == order.permission && $0.operation == intent.operation
                  }),
                  attempt.reportedThrough >= 0, attempt.reportedThrough <= attempt.acknowledged,
                  attempt.acknowledged <= attempt.highWater,
                  try Int.fetchOne(db, sql: """
                      SELECT count(*) FROM workerEvents WHERE attempt=? AND sequence<=?
                      """, arguments: [attempt.id.uuidString, attempt.acknowledged]) == attempt.acknowledged
            else { throw DuskError.incompatible }
            for key in attempt.resources {
                guard held.updateValue(attempt.id, forKey: key) == nil else { throw DuskError.incompatible }
            }
        }
        guard held == dispatch.reservations else { throw DuskError.incompatible }
    }
}

extension Attempt {
    var resources: [String] {
        (releasedSlot ? [] : ["slot:\(slot)"]) + (cleared ? [] : order.writerKeys)
    }
}

extension Row {
    fileprivate func hasValue(_ column: String) -> Bool { (self[column] as DatabaseValue) != .null }

    func id(_ column: String) throws -> UUID {
        let text = try decode(String.self, forColumn: column)
        guard let id = UUID(uuidString: text), id.uuidString == text else { throw DuskError.incompatible }
        return id
    }

    func body<T: Codable>(_ type: T.Type) throws -> T {
        try Wire.decode(type, from: decode(Data.self, forColumn: "body"))
    }
}
