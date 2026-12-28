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

        // Only a selection check has a committed order independent of its
        // whole-second sample. An older sample can explain a hold without dating it.
        fileprivate let receipt: (revision: Int, datesLoss: Bool)?

        init(kind: Kind, occurred: Date?, verified: Date, evidence: String,
             receipt: (revision: Int, datesLoss: Bool)? = nil) {
            self.kind = kind
            self.occurred = occurred
            self.verified = verified
            self.evidence = evidence
            self.receipt = receipt
        }

        /// Verification sets an upper bound on when the event could have happened.
        var supportedOccurrence: Date? {
            guard let occurred, occurred <= verified else { return nil }
            return occurred
        }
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
        let retained = events.filter { event in
            guard event.verified <= cutoff, event.evidence.isMeaningful else { return false }
            // The Mac detected the outage even if the source clock puts its start after the cutoff.
            if case .lostCoverage = event.kind { return true }
            return (event.occurred ?? event.verified) <= cutoff
        }
        // Receipt order applies only within a single selection's history.
        let revisions = retained.compactMap(\.receipt?.revision)
        let ordered = revisions.count == retained.count && zip(revisions, revisions.dropFirst()).allSatisfy(<)
        self.events = ordered ? retained : retained.sorted { $0.verified < $1.verified }
        // Delivery order can differ from the order of outages. A restoration
        // settles only losses that preceded it. Keep progress on its verification clock.
        var restoredAt: Date?
        var disproved = Set<Finding>()
        for event in self.events {
            if case .disproved(let finding) = event.kind { disproved.insert(finding) }
            if !ordered, case .restoredCoverage = event.kind {
                // Use the Mac's observation time only when the source supplied no timestamp.
                let restoration = event.occurred == nil ? event.verified : event.supportedOccurrence
                guard let time = restoration else { continue }
                restoredAt = max(restoredAt ?? time, time)
            }
        }
        var enteredState: Date?
        var lastProgress: Date?
        var missingSince: Date?
        var pending: Response?
        var responses: [Response] = []
        var actionTimes: [Date] = []
        for event in self.events {
            switch event.kind {
            case .enteredState:
                if let time = event.supportedOccurrence {
                    enteredState = max(enteredState ?? time, time)
                }
            case .lostCoverage:
                if ordered {
                    if missingSince == nil, event.receipt?.datesLoss == true { missingSince = event.verified }
                    continue
                }
                let loss = event.supportedOccurrence ?? event.verified
                if let restoredAt, loss < restoredAt { continue }
                missingSince = min(missingSince ?? loss, loss)
            case .noOp(let finding):
                if pending == nil && !disproved.contains(finding) {
                    pending = Response(finding: finding, start: event.verified)
                }
            case .response:
                if let time = event.supportedOccurrence { actionTimes.append(time) }
            case .progress, .disposition:
                if case .progress = event.kind {
                    lastProgress = event.verified
                    pending?.recovery = event.verified
                } else {
                    pending?.disposition = event.verified
                }
                if let pending { responses.append(pending) }
                pending = nil
            case .restoredCoverage:
                if ordered { missingSince = nil }
            case .disproved, .wait:
                break
            }
        }
        if let pending { responses.append(pending) }

        // Proof of a correction can arrive after recovery. Scan actions in the
        // order they happened so each interval gets its first supported action.
        var actions = actionTimes.sorted()[...]
        for index in responses.indices {
            let response = responses[index]
            let end = response.recovery ?? response.disposition ?? cutoff
            actions = actions.drop { $0 < response.start }
            if let first = actions.first, first <= end {
                responses[index].action = first
                actions.removeFirst()
            }
        }
        self.responses = responses
        state = enteredState.map { Interval(start: $0, end: cutoff) }
        progress = lastProgress.map { Interval(start: $0, end: cutoff) }
        // A later receipt can end the episode outside the visible time range.
        // Keep the visible loss without timing across that disputed boundary.
        if ordered, missingSince != nil, events.contains(where: { event in
            if case .restoredCoverage = event.kind { return event.verified > cutoff }
            return false
        }) { missingSince = nil }
        gap = missingSince.map { Interval(start: $0, end: cutoff) }
    }
}
