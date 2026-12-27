import DuskInterface
import Foundation

/// Bounded by the receiver's supported slots. The writer and turn claims
/// end independently: an exited turn may have left a writer behind.
struct DispatchPlan: Equatable, Sendable {
    let source: Int
    let attempt: Attempt
}

extension Records {
    func nextClaim(at time: Int64, id: UUID, capacity: Int, supports: (Intent) -> Bool) throws -> DispatchPlan? {
        guard !paused, capacity > 0, capacity <= 32,
              let slot = dispatch.freeSlot(capacity: capacity) else { return nil }
        var candidates: [(intent: Intent, choice: Selection)] = []
        for intent in intents where supports(intent) && dispatch.canStart(intent.operation, at: time)
            && dispatchAllowed(intent.operation, at: time) {
            let choice = try selection(task(intent.scope.task).selection)
            candidates.append((intent, choice))
        }
        candidates.sort { lhs, rhs in
            let lp = lhs.choice.candidate.priority ?? 0
            let rp = rhs.choice.candidate.priority ?? 0
            if lp != rp { return lp > rp }
            let l = dispatch.eligibleSince[lhs.intent.operation] ?? time
            let r = dispatch.eligibleSince[rhs.intent.operation] ?? time
            if l != r { return l < r }
            return lhs.intent.operation.uuidString < rhs.intent.operation.uuidString
        }
        for (intent, choice) in candidates {
            let prior = dispatch.latest(intent.operation)
            let retry = prior.flatMap { dispatch.retries[$0.id] }
            guard let grant = binding(intent), case .assignment(let scope) = grant.scope else { continue }
            let task = try task(intent.scope.task)
            let order = WorkOrder(
                history: history, operation: intent.operation, attempt: id,
                assignment: intent.permission, permission: grant.id,
                validUntil: min(grant.validUntil, retry?.permission.validUntil ?? grant.validUntil),
                project: choice.project, host: task.target.checkout.host, target: task.target,
                scope: scope, agreement: task.agreement, agreementRevision: task.agreementRevision,
                taskRevision: task.revision, selectionRevision: choice.revision, settingsRevision: settingsRevision,
                authorityRevision: authorityRevision, routing: task.effectiveSettings.routing,
                predecessor: prior?.id, retryRevision: retry?.revision)
            try order.validate()
            guard order.writerKeys.allSatisfy({ dispatch.reservations[$0] == nil }) else { continue }
            return DispatchPlan(source: revision, attempt: Attempt(order: order, claimedAt: time, slot: slot))
        }
        return nil
    }

    /// The permission check at claim time does not survive an intervening
    /// yield. Recheck the whole binding at initiation, including the retry.
    func allowsHandoff(_ claim: Attempt, at time: Int64) -> Bool {
        let order = claim.order
        guard claim.delivery == .uncertain, claim.initiatedAt == nil, !claim.stopObserved,
              history == order.history, time >= claim.claimedAt, time < order.validUntil,
              // The order records the claim's authority revision. An unrelated
              // grant can advance it. Check this binding and all current holds.
              settingsRevision == order.settingsRevision,
              let task = try? task(order.scope.task), task.target == order.target,
              task.agreement == order.agreement, task.agreementRevision == order.agreementRevision,
              task.revision == order.taskRevision, task.effectiveSettings.routing == order.routing,
              let current = currentIntent(for: task.id), current.operation == claim.operation,
              binding(current)?.id == order.permission,
              let choice = try? selection(task.selection), choice.revision == order.selectionRevision,
              dispatch.latest(claim.operation) == claim, !dispatch.success(claim.operation),
              dispatchAllowed(claim.operation, at: time),
              claim.resources.allSatisfy({ dispatch.reservations[$0] == claim.id }) else { return false }
        if let revision = order.retryRevision {
            guard let before = order.predecessor, let retry = dispatch.retries[before],
                  retry.revision == revision, retry.consumedBy == claim.id,
                  dispatch.retryBasis(claim.operation, before: claim.id) != nil
            else { return false }
        }
        return true
    }

    func requiresControl(_ attempt: Attempt) -> Bool {
        guard !attempt.controlDelivered, !attempt.launchClosed || attempt.observer?.writers == .present else { return false }
        return dispatch.stopped.contains(attempt.operation) || attempt.stopObserved
            || isRestricted(.assignment(attempt.order.scope), project: attempt.order.project)
    }
}

struct DispatchRecord: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case claim, initiation, observation }
    let key: AttemptKey
    let source: Int
    let time: Int64
    let kind: Kind
}

/// A receipt identifies the change. Its evidence preserves what the receiver
/// reported separately from the observer's proof and the service's own send.
struct DispatchEvidence: Codable, Equatable, Sendable {
    let stateDigest: String
    var report: ReceiverReport?
    var proof: EffectObservation?
    var contact: Attempt.Contact?
    var delivery: Attempt.Delivery
    var acknowledged: Int
    var reportedThrough: Int?
    var reservations: [String]
    var retainedLateReply: Bool?
    var proofAfterClosure: Bool?
}

struct AttemptObservation: Sendable {
    var report: ReceiverReport?
    var proof: EffectObservation?
    var contact: Attempt.Contact = .connected
    var reportedThrough: Int?
    // Capture the snapshot before asking the receiver and independent observer.
    var prior: Attempt?

    var proofAfterClosure: Bool {
        prior?.launchClosed == true || (report?.launchClosed == true && report?.interruption != .reconstructed)
    }

    /// A valid inspection can return after Stop. Keep the reply in the audit
    /// without rolling back confirmed control delivery or an ended turn.
    func isLateReply(to current: Attempt) -> Bool {
        guard let prior, let report, !prior.controlDelivered, current.controlDelivered,
              !report.stopped, report.disposition == .accepted, current.delivery == .accepted,
              report.highWater <= current.highWater, report.active, !report.launchClosed else { return false }
        return true
    }
}
