import CryptoKit
import DuskInterface
import Foundation

/// Admission decides what to do. This envelope fixes the exact instructions and
/// permission for one attempt, including the candidate on both sides of the PR.
struct WorkOrder: Codable, Equatable, Sendable {
    let history: UUID
    let operation: UUID
    let attempt: UUID
    let assignment: UUID
    let permission: UUID
    let validUntil: Int64
    let project: String
    let host: String
    let target: Target
    let scope: AssignmentScope
    let agreement: Agreement
    let agreementRevision: Int
    let taskRevision: Int
    let selectionRevision: Int
    let settingsRevision: Int
    let authorityRevision: Int
    let routing: Routing
    let predecessor: UUID?
    let retryRevision: Int?

    var identity: AttemptKey {
        get throws {
            let digest = SHA256.hash(data: try Wire.encode(self)).map { String(format: "%02x", $0) }.joined()
            return AttemptKey(history: history, operation: operation, attempt: attempt, digest: digest)
        }
    }

    var writerKeys: [String] {
        var keys = ["checkout:" + target.checkout.commonDirectory]
        if let scratch = scope.scratch { keys.append("resource:" + scratch.resource.uuidString) }
        return keys
    }

    func validate() throws {
        guard project.isMeaningful, host == target.checkout.host, host.isMeaningful,
              target.checkout.commit == target.head.commit, target.checkout.tree == target.head.tree,
              target.head.commit == scope.head, scope.recipient == agreement.responsible,
              scope.evidence == agreement.evidence, scope.revision <= taskRevision,
              agreementRevision > 0, selectionRevision > 0, settingsRevision > 0, authorityRevision > 0,
              retryRevision == nil || predecessor != nil else { throw DuskError.identity }
        try agreement.validate()
        switch scope.responsibility {
        case .readOnlyReview:
            guard scope.scratch == nil else { throw DuskError.authority }
        case .controlledAppend:
            guard let scratch = scope.scratch, (1...1024).contains(scratch.maximumBytes)
            else { throw DuskError.authority }
        }
    }

    /// Measure the start request with the largest revision and retry fields the record can store.
    func maximumRecoveryStartEnvelopeSize() throws -> Int {
        let recoveryScope = AssignmentScope(
            task: scope.task, revision: Int.max, head: scope.head, recipient: scope.recipient,
            responsibility: scope.responsibility, evidence: scope.evidence, scratch: scope.scratch)
        let recoveryOrder = WorkOrder(
            history: history, operation: operation, attempt: attempt, assignment: assignment,
            permission: permission, validUntil: validUntil, project: project, host: host, target: target,
            scope: recoveryScope, agreement: agreement, agreementRevision: Int.max, taskRevision: Int.max,
            selectionRevision: Int.max, settingsRevision: Int.max, authorityRevision: Int.max,
            routing: routing, predecessor: operation, retryRevision: Int.max)
        return try Wire.encode(ReceiverRequest(.start, for: recoveryOrder)).count
    }

    func validateStartEnvelopeHeadroom() throws {
        guard try maximumRecoveryStartEnvelopeSize() <= Wire.inputLimit else {
            throw DuskError.startEnvelopeTooLarge
        }
    }
}

struct AttemptKey: Codable, Equatable, Sendable {
    let history: UUID
    let operation: UUID
    let attempt: UUID
    let digest: String
}

struct ReceiverCapabilities: Codable, Equatable, Sendable {
    enum Feature: String, Codable, CaseIterable, Sendable {
        case inspect, acceptOnce, excludeLaunch, events, stop
    }
    let major: Int
    let host: String
    let features: [Feature]
    let responsibilities: [AssignmentScope.Responsibility]
    // An annotation carries no instructions and cannot add a capability.
    // JSON Schema counts Unicode scalars. The transport caps the full message in bytes.
    var annotation: String?

    func supports(_ order: WorkOrder, requiring features: [Feature]) -> Bool {
        major == 1 && host == order.host && features.allSatisfy(self.features.contains)
            && (annotation?.unicodeScalars.count ?? 0) <= 128
            && (!features.contains(.acceptOnce) || responsibilities.contains(order.scope.responsibility))
    }
}

/// The receiver serializes exclusion with acceptance. A negative lookup or a
/// missing connection cannot rule out a request already in transit.
struct ReceiverRequest: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case start, inspect, exclude, stop }
    let major: Int
    let action: Action
    let key: AttemptKey
    let order: WorkOrder?
    let acknowledged: Int

    init(_ action: Action, for order: WorkOrder, through sequence: Int = 0) throws {
        try order.validate()
        major = 1
        self.action = action
        key = try order.identity
        self.order = action == .start ? order : nil
        acknowledged = sequence
    }

    func validate(_ capabilities: ReceiverCapabilities, order: WorkOrder) throws {
        let required: [ReceiverCapabilities.Feature] = switch action {
        case .start: ReceiverCapabilities.Feature.allCases
        case .inspect: [.inspect, .events]
        case .exclude: [.excludeLaunch, .inspect]
        case .stop: [.stop, .inspect]
        }
        guard major == 1, acknowledged >= 0, capabilities.supports(order, requiring: required),
              try self == ReceiverRequest(action, for: order, through: acknowledged),
              try self.order?.identity == (action == .start ? key : nil)
        else { throw DuskError.incompatible }
    }
}

struct MaterialEvent: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case acceptance, execution, intervention, question, progress, evidence, outcome, stop
    }
    let id: UUID
    let sequence: Int
    let kind: Kind
    let reference: String
}

struct ReceiverReport: Codable, Equatable, Sendable {
    enum Disposition: String, Codable, Sendable { case unknown, accepted, excluded }
    enum Stream: String, Codable, Sendable { case unknown, open, ended }
    enum Result: String, Codable, Sendable { case succeeded, failed, interrupted, inapplicable }
    enum Interruption: String, Codable, Sendable { case worker, reconstructed, unexplained, owner }
    let major: Int
    let key: AttemptKey
    let disposition: Disposition
    let active: Bool
    let result: Result?
    let launchClosed: Bool
    let stopped: Bool
    let highWater: Int
    let stream: Stream
    let observationGap: Bool
    let events: [MaterialEvent]
    var interruption: Interruption?

    var hasStop: Bool { events.contains { $0.kind == .stop } }

    // A bad status cannot cancel a Stop bound to this attempt.
    func validateEvents(for order: WorkOrder) throws {
        guard major == 1, try key == order.identity, highWater >= 0, highWater < Int.max,
              events.count <= 64, events.allSatisfy({
                  $0.sequence > 0 && $0.sequence <= highWater && $0.reference.isMeaningful
                      && $0.reference.unicodeScalars.count <= 256
              }),
              interruption != .reconstructed || (!stopped && events.isEmpty)
        else { throw DuskError.identity }
    }

    func validate(for order: WorkOrder) throws {
        try validateEvents(for: order)
        guard interruption == nil || result == .interrupted, interruption != .owner || stopped,
              !(active && result != nil), !active || disposition == .accepted,
              result == nil || disposition == .accepted,
              !launchClosed || disposition == .excluded || result != nil,
              disposition != .excluded || (launchClosed && !active && result == nil)
        else { throw DuskError.identity }
        // A page can contradict itself before we read the ledger. An exact repeat is harmless.
        for event in events {
            guard events.first(where: { $0.id == event.id || $0.sequence == event.sequence }) == event
            else { throw DuskError.conflict }
        }
    }
}

/// Only the independent observer can establish an effect or writer clearance.
/// A terminal turn, a delivered control and a lost transport establish neither.
struct EffectObservation: Codable, Equatable, Sendable {
    enum Effect: String, Codable, Sendable { case unknown, absent, verified, ambiguous, duplicate, partial }
    enum Writers: String, Codable, Sendable { case unknown, present, clear, isolated }
    let key: AttemptKey
    let effect: Effect
    let writers: Writers
    let reference: String
    let targetMatches: Bool
    var major: Int = 1

    var clearsWriters: Bool { targetMatches && (writers == .clear || writers == .isolated) }

    /// A new claim depends on absence after exclusion, or on an explicit
    /// retry permission for an accepted attempt with an ambiguous effect.
    func disputesEffect(of attempt: Attempt) -> Bool {
        guard targetMatches, attempt.releasedSlot else { return false }
        switch attempt.delivery {
        case .excluded: return effect != .absent
        case .accepted: return attempt.terminal == .succeeded && effect != .ambiguous
        default: return false
        }
    }

    func validate(for order: WorkOrder) throws {
        guard major == 1, try key == order.identity, reference.isMeaningful, reference.unicodeScalars.count <= 256,
              targetMatches || effect == .unknown else { throw DuskError.identity }
    }
}

struct Attempt: Codable, Equatable, Sendable {
    enum Delivery: String, Codable, Sendable { case uncertain, dispatched, accepted, excluded }
    enum Contact: String, Codable, Sendable { case unknown, connected, transportLost, unavailable, incompatible, cancelled }
    let order: WorkOrder
    let claimedAt: Int64
    let slot: Int
    var delivery: Delivery = .uncertain
    var contact: Contact = .unknown
    var initiatedAt: Int64?
    var acceptedAt: Int64?
    var activityAt: Int64?
    var active = false
    var terminal: ReceiverReport.Result?
    var terminalAt: Int64?
    var interruption: ReceiverReport.Interruption?
    var sawReconstructedInterruption: Bool?
    var launchClosed = false
    var controlDelivered = false
    var observer: EffectObservation?
    // A positive effect can arrive before the receiver confirms acceptance.
    // Keep the original proof separate from the latest writer observation.
    var independentEffect: EffectObservation?
    var independentEffectAt: Int64?
    // A partial effect still matters after a later sample clears the writer.
    var partialEffect: EffectObservation?
    var observedAfterClosure = false
    var verifiedAt: Int64?
    var acknowledged = 0
    var reportedThrough = 0
    var highWater = 0
    var stream: ReceiverReport.Stream = .unknown
    var observationGap = false
    var stopObserved = false

    var stateDigest: String {
        get throws {
            SHA256.hash(data: try Wire.encode(self)).map { String(format: "%02x", $0) }.joined()
        }
    }

    var id: UUID { order.attempt }
    var operation: UUID { order.operation }
    var hasGap: Bool { acknowledged < highWater }
    var releasedSlot: Bool { launchClosed && (delivery == .excluded || terminal != nil) }
    var cleared: Bool {
        releasedSlot && observedAfterClosure && observer?.clearsWriters == true
    }
    private var hasPartialEffect: Bool { partialEffect != nil || observer?.effect == .partial }
    var provenUnsent: Bool {
        cleared && delivery == .excluded && initiatedAt == nil && independentEffect == nil
            && !hasPartialEffect && observer?.effect == .absent
    }
    // A page may fill a gap while an independent check disputes the effect.
    // The order of those two updates must not decide whether the dispute survives.
    var hasAmbiguousEffect: Bool {
        cleared && delivery == .accepted && independentEffect == nil && observer?.effect == .ambiguous
            && !hasPartialEffect && observer?.targetMatches == true && terminal == .succeeded
    }
    var mayRetry: Bool {
        hasAmbiguousEffect && !stopObserved && !hasGap && stream == .ended
    }
    var verified: Bool { verifiedAt != nil }
    var needsClarification: Bool { terminal == .interrupted && interruption == .unexplained }
    var possiblyDuplicated: Bool { order.retryRevision != nil }
    var needsInspection: Bool {
        if !cleared || hasGap || stream != .ended || reportedThrough < acknowledged { return true }
        guard independentEffect == nil, !hasPartialEffect else { return false }
        // Exclusion closes the launch path. The observer must still account
        // for the effect before the same operation can be offered again.
        if delivery == .excluded { return observer?.effect == .unknown || observer?.effect == .ambiguous }
        return delivery == .accepted && !verified && terminal == .succeeded
    }

    /// An overtaken reply must still be consistent with the attempt that requested it.
    func acceptsPage(_ report: ReceiverReport) -> Bool {
        report.highWater >= highWater && (stream != .ended || (report.stream == .ended && report.highWater == highWater))
            && (!launchClosed || report.launchClosed) && (terminal == nil || report.result == terminal)
            && (delivery != .accepted || report.disposition == .accepted)
            && (delivery != .excluded || report.disposition == .excluded)
    }

    mutating func receive(_ report: ReceiverReport, at time: Int64, late: Bool = false) throws {
        try report.validate(for: order)
        if report.interruption == .reconstructed {
            // Secondary history cannot settle an owning connection's turn.
            sawReconstructedInterruption = true
            if terminal == nil { interruption = .reconstructed }
            return
        }
        if interruption == .reconstructed { interruption = nil }
        // Older pages can fill gaps and supply a first result. Neither page
        // can extend a stream the other has already ended.
        let earlier = late && report.highWater <= highWater
        guard earlier || acceptsPage(report),
              report.stream != .ended || report.highWater >= highWater,
              terminal == nil || report.result == nil || report.result == terminal,
              interruption == nil || report.interruption == nil || report.interruption == interruption,
              delivery != .accepted || report.disposition != .excluded,
              delivery != .excluded || report.disposition != .accepted
        else { throw DuskError.conflict }
        contact = .connected
        switch report.disposition {
        case .unknown: break
        case .accepted:
            delivery = .accepted
            acceptedAt = acceptedAt ?? time
            if independentEffect != nil { verifiedAt = verifiedAt ?? time }
        case .excluded: delivery = .excluded
        }
        // A late page can be the only evidence of activity before a turn ended.
        if report.active { activityAt = activityAt ?? time }
        if !earlier { active = report.active }
        if let result = report.result {
            active = false
            terminal = result
            terminalAt = terminalAt ?? time
            if result == .interrupted { interruption = report.interruption ?? interruption ?? .unexplained }
        }
        launchClosed = launchClosed || report.launchClosed
        controlDelivered = controlDelivered || report.stopped
        highWater = max(highWater, report.highWater)
        if !earlier || report.stream == .ended { stream = report.stream }
        observationGap = observationGap || report.observationGap
        stopObserved = stopObserved || report.hasStop
    }

    mutating func observe(_ proof: EffectObservation, afterClosure: Bool, at time: Int64) throws {
        try proof.validate(for: order)
        if proof.effect == .verified || proof.effect == .duplicate {
            if independentEffect == nil || (proof.effect == .duplicate && independentEffect?.effect != .duplicate) {
                independentEffect = proof
                independentEffectAt = time
            }
            if delivery == .accepted { verifiedAt = verifiedAt ?? time }
        }
        if partialEffect == nil {
            if observer?.effect == .partial { partialEffect = observer }
            else if proof.effect == .partial { partialEffect = proof }
        }
        // The writer can see a newer terminal report than the observer did.
        // Its commit order cannot turn a pre-closure sample into clearance.
        guard !releasedSlot || afterClosure else { return }
        // Keep the proof that released the writer. DispatchLedger tracks
        // later doubts about this target without taking back the reservation.
        if cleared && !proof.clearsWriters { return }
        if independentEffect != nil && proof.effect == .unknown && proof.writers == .unknown { return }
        observer = proof
        observedAfterClosure = releasedSlot && afterClosure
    }
}
