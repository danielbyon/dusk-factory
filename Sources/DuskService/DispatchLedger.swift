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

    var stopped = Set<UUID>()
    var successors: [UUID: UUID] = [:]
    var eligibleSince: [UUID: Int64] = [:]
    var renewals: [GrantUse] = []
    var attempts: [Attempt] = []
    var reservations: [String: UUID] = [:]
    var retries: [UUID: Retry] = [:]

    init(_ db: Database) throws {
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
    }

    func latest(_ operation: UUID) -> Attempt? { attempts.last { $0.operation == operation } }
    func success(_ operation: UUID) -> Bool { attempts.contains { $0.operation == operation && $0.verified } }

    func provenUnsent(_ operation: UUID) -> Bool {
        attempts.allSatisfy { $0.operation != operation || $0.provenUnsent }
    }

    /// Follow positively excluded claims back to the unresolved effect. A new
    /// retry always names the latest claim and needs its own authorization.
    func retryBasis(_ operation: UUID, before claim: UUID? = nil) -> Attempt? {
        let previous = attempts.prefix { $0.id != claim }.last { $0.operation == operation && !$0.provenUnsent }
        guard let previous, previous.mayRetry, !success(operation) else { return nil }
        return previous
    }

    func freeSlot(capacity: Int) -> Int? {
        (0..<capacity).first { reservations["slot:\($0)"] == nil }
    }

    func canStart(_ operation: UUID, at time: Int64) -> Bool {
        guard !stopped.contains(operation), successors[operation] == nil, !success(operation) else { return false }
        guard let last = latest(operation) else { return true }
        // Excluding a new claim cannot undo an earlier acceptance or
        // restore the retry permission consumed by that claim.
        if provenUnsent(operation) { return true }
        guard retryBasis(operation) != nil, let retry = retries[last.id], retry.consumedBy == nil,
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
                guard dispatch.provenUnsent(operation), next != operation,
                      intents.contains(where: { $0.operation == next && $0.scope.task == task.id })
                else { throw DuskError.incompatible }
            } else {
                guard seen.insert(task.id).inserted else { throw DuskError.incompatible }
            }
        }
        guard seen == Set(intents.map(\.scope.task)) else { throw DuskError.incompatible }
        guard migrated else { return }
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
            } else if let prior, !prior.provenUnsent {
                throw DuskError.incompatible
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
