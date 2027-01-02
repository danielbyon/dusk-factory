import DuskInterface
import Foundation

/// Bounded by the receiver's supported slots. The writer and turn claims
/// end independently: an exited turn may have left a writer behind.
struct DispatchPlan: Equatable, Sendable {
    let source: Int
    let attempt: Attempt
}

extension Records {
    /// Build the same start order for assignment checks and later dispatch.
    func startOrder(
        for intent: Intent, grant: Grant, scope: AssignmentScope, choice: Selection, task: ReviewTask,
        attempt: UUID, authorityRevision: Int
    ) -> WorkOrder {
        let prior = dispatch.latest(intent.operation)
        let retry = prior.flatMap { dispatch.retries[$0.id] }
        return WorkOrder(
            history: history, operation: intent.operation, attempt: attempt,
            assignment: intent.permission, permission: grant.id,
            validUntil: min(grant.validUntil, retry?.permission.validUntil ?? grant.validUntil),
            project: choice.project, host: task.target.checkout.host, target: task.target,
            scope: scope, agreement: task.agreement, agreementRevision: task.agreementRevision,
            taskRevision: task.revision, selectionRevision: choice.revision, settingsRevision: settingsRevision,
            authorityRevision: authorityRevision, routing: task.effectiveSettings.routing,
            predecessor: prior?.id, retryRevision: retry?.revision)
    }

    func nextClaim(
        at time: Int64, id: UUID, capacity: Int, excluding blocked: Set<UUID> = [],
        avoiding writers: Set<String> = [], supports: (Intent) -> Bool
    ) throws -> DispatchPlan? {
        guard !paused, capacity > 0, capacity <= 32,
              let slot = dispatch.freeSlot(capacity: capacity) else { return nil }
        let blocked = dispatch.includingSuccessors(of: blocked)
        var candidates: [(intent: Intent, choice: Selection)] = []
        for intent in intents where !blocked.contains(intent.operation) && supports(intent)
            && dispatch.canStart(intent.operation, at: time) && dispatchAllowed(intent.operation, at: time) {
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
        let disputed = dispatch.disputedWriterKeys.union(writers)
        for (intent, choice) in candidates {
            guard let grant = binding(intent), case .assignment(let scope) = grant.scope else { continue }
            let task = try task(intent.scope.task)
            let order = startOrder(
                for: intent, grant: grant, scope: scope, choice: choice, task: task,
                attempt: id, authorityRevision: authorityRevision)
            try order.validate()
            do { try order.validateStartEnvelopeHeadroom() }
            catch DuskError.startEnvelopeTooLarge { continue }
            guard order.writerKeys.allSatisfy({ dispatch.reservations[$0] == nil && !disputed.contains($0) })
            else { continue }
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
              dispatch.disputedWriterKeys.isDisjoint(with: order.writerKeys),
              claim.resources.allSatisfy({ dispatch.reservations[$0] == claim.id }) else { return false }
        let prior = dispatch.attempts.prefix { $0.id != claim.id }.last { $0.operation == claim.operation }
        guard prior?.id == order.predecessor else { return false }
        if let revision = order.retryRevision {
            guard let before = order.predecessor, let retry = dispatch.retries[before],
                  retry.revision == revision, retry.consumedBy == claim.id,
                  !dispatch.retryBases(claim.operation, before: claim.id).isEmpty
            else { return false }
        } else if !dispatch.provenUnsent(claim.operation, before: claim.id) {
            return false
        }
        return true
    }

    func requiresControl(_ attempt: Attempt) -> Bool {
        let writers = dispatch.proofHolds[attempt.id]?.proof.writers ?? attempt.observer?.writers
        guard !attempt.controlDelivered, !attempt.launchClosed || writers == .present else { return false }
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

struct AttemptObservation: Equatable, Sendable {
    var report: ReceiverReport?
    var proof: EffectObservation?
    var contact: Attempt.Contact = .connected
    var reportedThrough: Int?
    // Keep the receiver's request separate from the state seen just before
    // checking the target. A control can finish between those two calls.
    var receiverPrior: Attempt?
    var prior: Attempt?
    var proofRequest: UUID?
    var proofTime: Int64?
    // A ledger sample records zero when no hold exists. A bare receiver
    // report carries no sample and cannot discharge even the first hold.
    var priorHoldRevision: Int?
    var controlPending = false

    var missingSample: Bool { receiverPrior != nil && prior == nil }

    var proofAfterClosure: Bool {
        guard !missingSample else { return false }
        return prior?.launchClosed == true
            || (contact != .incompatible && report?.launchClosed == true && report?.interruption != .reconstructed)
    }

    func staleProof(for current: Attempt, in facts: Records, contested: Bool) -> Bool {
        let hold = facts.dispatch.proofHolds[current.id]
        if proof?.clearsWriters == true && (contact == .incompatible || missingSample || contested) {
            // A disputed effect can block a dependent send even when the
            // receiver failed. This exception must never release a writer.
            guard let proof, proof.disputesEffect(of: current),
                  (prior ?? receiverPrior)?.cleared == true, current.cleared,
                  hold?.writerKeys.isEmpty ?? true,
                  proof.effect != .verified, proof.effect != .duplicate, proof.effect != .partial else { return true }
        }
        if missingSample { return false }
        if let proof, proof.targetMatches, current.releasedSlot || proofAfterClosure,
           proof.clearsWriters || hold?.proof != proof {
            // The first hold can also leave the attempt unchanged.
            if let priorHoldRevision {
                if priorHoldRevision != (hold?.revision ?? 0) { return true }
            } else if hold != nil && (current.cleared || proof.clearsWriters) {
                return true
            }
            if let prior {
                if prior.launchClosed != current.launchClosed || prior.observer != current.observer
                    || prior.observedAfterClosure != current.observedAfterClosure { return true }
                // A control invalidates old clearance. It cannot disprove
                // a matching observation that a writer may still be present.
                if proof.clearsWriters && (prior.controlDelivered != current.controlDelivered
                    || prior.stopObserved != current.stopObserved || (!controlPending && facts.requiresControl(current))) {
                    return true
                }
            }
        }
        return false
    }

    func latePage(for current: Attempt) -> Bool {
        // A later control can overtake a valid reply. It cannot repair a
        // page that already regressed when the inspection began.
        guard let prior = receiverPrior ?? prior, let report, prior.acceptsPage(report),
              report.highWater <= current.highWater else { return false }
        // An inspection-only control can overtake the ordinary page, even
        // without a Stop event or a change in the independent proof.
        if prior.highWater <= report.highWater && report.highWater < current.highWater { return true }
        if current.launchClosed && !prior.launchClosed { return true }
        if current.terminal != nil && prior.terminal == nil && report.result == nil { return true }
        if current.stream == .ended && prior.stream != .ended && report.stream != .ended { return true }
        if current.delivery != prior.delivery && report.disposition == .unknown { return true }
        guard !prior.controlDelivered && current.controlDelivered && !report.stopped else { return false }
        return report.hasStop || (report.disposition == .accepted && current.delivery == .accepted
            && report.active && !report.launchClosed)
    }
}
