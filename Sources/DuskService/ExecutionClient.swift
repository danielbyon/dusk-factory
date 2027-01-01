import Dependencies
import DuskInterface
import Foundation

/// Negotiation and encoding can block. Only the prepared, nonblocking
/// transport write is allowed in the initiation critical section.
struct ExecutionClient: Sendable {
    struct Connection: Sendable {
        let capabilities: ReceiverCapabilities
        let initiate: @Sendable (Data) throws -> Void
        let exchange: @Sendable (Data) throws -> Data
    }

    let capacity: Int
    let supports: @Sendable (Intent) -> Bool
    let permitsScratch: @Sendable (ScratchScope) -> Bool
    let connect: @Sendable (WorkOrder) throws -> Connection
    let observe: @Sendable (WorkOrder) throws -> EffectObservation

    /// Measure the exact start request without opening a receiver connection.
    func validateStartEnvelope(for attempt: Attempt) throws {
        let request = try ReceiverRequest(.start, for: attempt.order, through: attempt.acknowledged)
        guard try Wire.encode(request).count <= Wire.inputLimit else { throw DuskError.startEnvelopeTooLarge }
    }

    func prepare(_ action: ReceiverRequest.Action, for attempt: Attempt) throws -> (Connection, Data) {
        let connection = try connect(attempt.order)
        // Choose inspection before sending. A transport failure cannot tell
        // us whether the receiver already acted on the original request.
        let features = connection.capabilities.features
        let inspectOnly = (action == .stop && !features.contains(.stop))
            || (action == .exclude && !features.contains(.excludeLaunch))
        let request = try ReceiverRequest(inspectOnly ? .inspect : action, for: attempt.order, through: attempt.acknowledged)
        try request.validate(connection.capabilities, order: attempt.order)
        let data = try Wire.encode(request)
        guard data.count <= Wire.inputLimit else {
            throw request.action == .start ? DuskError.startEnvelopeTooLarge : DuskError.invalidInput
        }
        return (connection, data)
    }
}

/// A proposal can come from recovery or from a specific durable receipt.
enum DiscoveryTrigger: Equatable, Sendable {
    case startup
    case monitor
    case notification(request: UUID, revision: Int)
}

struct DispatchObserver: Sendable {
    enum Boundary: Equatable, Sendable {
        case preparedClaim(DiscoveryTrigger, revision: Int)
        case writingIntent, committedIntent, claimed, beforeValidation, validated, initiated, received
    }
    var reached: @Sendable (Boundary, UUID, UUID?) throws -> Void = { _, _, _ in }
}

private enum ExecutionKey: DependencyKey {
    static let liveValue: ExecutionClient? = nil
    static let testValue: ExecutionClient? = nil
}

private enum DispatchObserverKey: DependencyKey {
    static let liveValue = DispatchObserver()
    static let testValue = DispatchObserver()
}

extension DependencyValues {
    var executionClient: ExecutionClient? {
        get { self[ExecutionKey.self] }
        set { self[ExecutionKey.self] = newValue }
    }

    var dispatchObserver: DispatchObserver {
        get { self[DispatchObserverKey.self] }
        set { self[DispatchObserverKey.self] = newValue }
    }
}

/// Observation can be cancelled without surrendering the receiver's claim.
/// A recovered claim is inspected or excluded, never resubmitted as a start.
struct DispatchEffects: Sendable {
    let portfolio: Portfolio
    let client: ExecutionClient
    let observer: DispatchObserver
    let now: @Sendable () -> Int64
    let uuid: UUIDGenerator

    func start(_ plan: DispatchPlan, trigger: DiscoveryTrigger? = nil) throws -> Records {
        try client.validateStartEnvelope(for: plan.attempt)
        if let trigger {
            try observer.reached(.preparedClaim(trigger, revision: plan.source), plan.attempt.operation, plan.attempt.id)
        }
        let current = try portfolio.claim(
            plan, capacity: client.capacity, supports: client.supports, request: uuid(), now: now)
        guard let claim = current.dispatch.latest(plan.attempt.operation), claim.id == plan.attempt.id else {
            throw DuskError.stale
        }
        try observer.reached(.claimed, claim.operation, claim.id)
        do {
            let (connection, data) = try client.prepare(.start, for: claim)
            try observer.reached(.beforeValidation, claim.operation, claim.id)
            // Preparation may yield to a control or to a different resource owner.
            // Validate again in the writer immediately before the first byte.
            guard try portfolio.load().allowsHandoff(claim, at: now()) else { throw DuskError.held }
            try observer.reached(.validated, claim.operation, claim.id)
            let check = try client.observe(claim.order)
            try check.validate(for: claim.order)
            guard check.targetMatches, check.effect == .absent,
                  check.writers == .clear || check.writers == .isolated else { throw DuskError.held }
            if claim.possiblyDuplicated {
                let bases = current.dispatch.retryBases(claim.operation, before: claim.id)
                guard !bases.isEmpty else { throw DuskError.held }
                for basis in bases {
                    let request = uuid()
                    try portfolio.handoff.beginCheck(basis.order, request: request)
                    defer { portfolio.handoff.endCheck(request) }
                    // An inspection may have changed the evidence since the claim.
                    // Register first so a check that overlaps this read is visible.
                    let sampled: Records
                    do {
                        sampled = try portfolio.load()
                    } catch {
                        portfolio.handoff.failed()
                        throw error
                    }
                    guard sampled.allowsHandoff(claim, at: now()),
                          let prior = sampled.dispatch.retryBases(claim.operation, before: claim.id)
                            .first(where: { $0.order == basis.order }) else { throw DuskError.held }
                    var input = sampled.dispatch.observation(for: prior)
                    input.controlPending = sampled.requiresControl(prior)
                    let proof = try client.observe(prior.order)
                    try proof.validate(for: prior.order)
                    portfolio.handoff.checked(proof, for: prior, request: request)
                    guard proof.effect == .ambiguous && proof.clearsWriters else {
                        input.proof = proof
                        try portfolio.observe(prior.id, input, request: request, time: now(), now: now, observer: observer)
                        throw DuskError.held
                    }
                }
            }
            let sent = try portfolio.initiate(claim, request: uuid(), now: now) {
                try connection.initiate(data)
            }
            try observer.reached(.initiated, claim.operation, claim.id)
            return sent
        } catch let error as DuskError where error == .held || error == .unavailable || error == .incompatible {
            return try reconcile(claim.id)
        }
    }

    func reconcile(_ id: UUID, controlOnly: Bool = false) throws -> Records {
        let current = try portfolio.load()
        guard let attempt = current.dispatch.attempts.first(where: { $0.id == id }) else { throw DuskError.stale }
        // During an outage only calls already in flight can add observations
        // to the gate. The next successful scan resumes bounded polling.
        guard portfolio.handoff.blockedStarts != nil else { return current }
        let action: ReceiverRequest.Action
        if current.requiresControl(attempt) {
            action = .stop
        } else if controlOnly {
            return current
        } else if attempt.delivery == .uncertain {
            action = .exclude
        } else {
            action = .inspect
        }
        var input = current.dispatch.observation(for: attempt)
        input.controlPending = action == .stop
        do {
            let (channel, request) = try client.prepare(action, for: attempt)
            let data = try channel.exchange(request)
            guard data.count <= Wire.inputLimit else { throw DuskError.invalidInput }
            let report = try Wire.decode(ReceiverReport.self, from: data)
            do {
                try report.validate(for: attempt.order)
            } catch {
                if report.hasStop, (try? report.validateEvents(for: attempt.order)) != nil {
                    input.report = report
                }
                throw error
            }
            input.report = report
            input.reportedThrough = attempt.acknowledged
        } catch is CancellationError {
            return try portfolio.observe(id, AttemptObservation(contact: .cancelled), request: uuid(), time: now(), now: now)
        } catch {
            switch error as? DuskError {
            case .unavailable: input.contact = .unavailable
            case .uncertain: input.contact = .transportLost
            default: input.contact = .incompatible
            }
        }
        let stop = input.report?.hasStop == true
        return try portfolio.handoff.protectingStop(stop ? attempt.operation : nil) {
            let observedAt = now()
            let request = uuid()
            try portfolio.handoff.beginCheck(attempt.order, request: request)
            defer { portfolio.handoff.endCheck(request) }
            input.receiverPrior = attempt
            // The receiver may have waited for a control. Sample committed
            // writer evidence here, before the observer can itself be overtaken.
            do {
                let latest = try portfolio.load()
                guard let prior = latest.dispatch.attempts.first(where: { $0.id == id }),
                      prior.order == attempt.order else { throw DuskError.identity }
                input.prior = prior
                input.priorHoldRevision = latest.dispatch.proofHolds[id]?.revision ?? 0
                input.controlPending = latest.requiresControl(prior)
            } catch {
                input.prior = nil
                input.priorHoldRevision = nil
            }
            return try portfolio.handoff.protectingFailedSample(input.missingSample) {
                // A lost receiver does not erase an independently observable result.
                if let proof = try? client.observe(attempt.order), (try? proof.validate(for: attempt.order)) != nil {
                    portfolio.handoff.checked(proof, for: input.prior ?? attempt, request: request)
                    input.proof = proof
                    input.proofTime = now()
                    if input.report != nil { input.proofRequest = uuid() }
                }
                return try portfolio.observe(id, input, request: request, time: observedAt, now: now, observer: observer)
            }
        }
    }
}
