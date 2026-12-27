import Foundation

/// Each obligation has its own progress and observation history. A poll, reassignment
/// or report supplies no evidence that the obligation advanced.
struct ObligationHistory: Sendable {
    enum Check: Equatable {
        case investigateGap, verifyCause, reassessHealthAndAlternatives, correctOrJustify, reassessHourly
    }

    struct Interval {
        let start: Date
        let end: Date

        var elapsed: TimeInterval { end.timeIntervalSince(start) }

        /// Include missed checks after a gap in monitoring. The boundary at the
        /// previous check belongs to that check, even if the same report runs twice.
        func checks(after previous: Date?, gap: Bool) -> [Check] {
            var due: [Check] = []
            if gap && previous.map({ $0 < start }) ?? true { due.append(.investigateGap) }
            let first = max(0, previous?.timeIntervalSince(start) ?? 0)
            guard first < elapsed else { return due }
            for hour in stride(from: Int(first / 3600) + 1, through: Int(elapsed / 3600), by: 1) {
                switch hour {
                case 1: due.append(.verifyCause)
                case 2: due.append(.reassessHealthAndAlternatives)
                case 3: due.append(.correctOrJustify)
                default: due.append(.reassessHourly)
                }
            }
            return due
        }
    }

    struct Finding: Hashable {
        let attempt: UUID
        let target: String
        let reference: String
    }

    struct Event {
        enum Kind {
            case enteredState, progress, lostCoverage, restoredCoverage, response, disposition
            case noOp(Finding), disproved(Finding)
            case wait(until: Date?)
        }
        let kind: Kind
        let occurred: Date?
        let verified: Date
        let evidence: String
    }

    struct Response {
        let finding: Finding
        let start: Date
        var action: Date?
        var recovery: Date?
        var disposition: Date?

        var responseTime: TimeInterval? { action?.timeIntervalSince(start) }
        var recoveryTime: TimeInterval? { recovery?.timeIntervalSince(start) }
    }

    let events: [Event]
    let state: Interval?
    let progress: Interval?
    let gap: Interval?
    let responses: [Response]

    /// Keep the original events so that a correction changes the current calculation
    /// without erasing what was known or done at an earlier cutoff.
    init(events: [Event], at cutoff: Date) {
        self.events = events.filter {
            $0.verified <= cutoff && ($0.occurred ?? $0.verified) <= cutoff && $0.evidence.isMeaningful
        }.sorted { $0.verified < $1.verified }
        // Delivery order can differ from the order of outages. A restoration
        // settles only losses that preceded it. Keep progress on its verification clock.
        var restoredAt: Date?
        var disproved = Set<Finding>()
        for event in self.events {
            if case .disproved(let finding) = event.kind { disproved.insert(finding) }
            if case .restoredCoverage = event.kind {
                let time = event.occurred ?? event.verified
                restoredAt = max(restoredAt ?? time, time)
            }
        }
        var enteredState: Date?
        var lastProgress: Date?
        var missingSince: Date?
        var pending: Response?
        var responses: [Response] = []
        for event in self.events {
            switch event.kind {
            case .enteredState:
                enteredState = event.occurred
            case .lostCoverage:
                let loss = event.occurred ?? event.verified
                if let restoredAt, loss < restoredAt { continue }
                missingSince = min(missingSince ?? loss, loss)
            case .noOp(let finding):
                if pending == nil && !disproved.contains(finding) {
                    pending = Response(finding: finding, start: event.verified)
                }
            case .response:
                if pending?.action == nil { pending?.action = event.verified }
            case .progress, .disposition:
                if case .progress = event.kind {
                    lastProgress = event.verified
                    pending?.recovery = event.verified
                } else {
                    pending?.disposition = event.verified
                }
                if let pending { responses.append(pending) }
                pending = nil
            case .disproved, .wait, .restoredCoverage:
                break
            }
        }
        if let pending { responses.append(pending) }
        self.responses = responses
        state = enteredState.map { Interval(start: $0, end: cutoff) }
        progress = lastProgress.map { Interval(start: $0, end: cutoff) }
        gap = missingSince.map { Interval(start: $0, end: cutoff) }
    }
}
