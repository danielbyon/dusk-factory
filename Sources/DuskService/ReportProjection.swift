import Foundation

/// A view of one cutoff. Admissions and earlier coverage determine which rows
/// must exist, even when the latest observation is missing.
struct ReportProjection: Sendable {
    struct TaskID: Hashable {
        let project: String
        let task: UUID
    }

    struct Coverage {
        var projects: Set<String> = []
        var tasks: Set<TaskID> = []
    }

    struct Transition {
        let predecessor: TaskID
        let successors: Set<TaskID>
        let reason: String
        let evidence: String
        let remainingObligations: [String]
        let verified: Date
    }

    enum State: String, CaseIterable {
        case closed = "Task closed"
        case paused = "Paused"
        case running = "Running"
        case queued = "Queued"
        case decision = "Owner Decision Required"
        case blocked = "Blocked"
        case waiting = "Waiting"
        case unverified = "Unverified"
    }

    struct Decision {
        let revision: Int
        let evidence: String
        let limit: String
        let options: [String]
        let recommendation: String
        let affected: [TaskID: Set<String>]
        let independent: String
    }

    struct Constraint {
        enum Cause {
            case decision(String)
            case blocked(obstacle: String, alternatives: String, unblock: String)
            case waiting(activity: String, nextCheck: String, resume: String, onFailure: String)
        }

        let operation: String
        let order: Int
        let cause: Cause

        func state(for id: TaskID, decisions: [String: Decision]) -> State {
            guard operation.isMeaningful else { return .unverified }
            switch cause {
            case .decision(let key):
                guard let choice = decisions[key], choice.affected[id]?.contains(operation) == true,
                      choice.evidence.isMeaningful, choice.limit.isMeaningful, !choice.options.isEmpty,
                      choice.options.allSatisfy(\.isMeaningful), choice.recommendation.isMeaningful,
                      choice.independent.isMeaningful else { return .unverified }
                return .decision
            case .blocked(let obstacle, let alternatives, let unblock):
                return [obstacle, alternatives, unblock].allSatisfy(\.isMeaningful) ? .blocked : .unverified
            case .waiting(let activity, let next, let resume, let failure):
                return [activity, next, resume, failure].allSatisfy(\.isMeaningful) ? .waiting : .unverified
            }
        }
    }

    struct Change {
        enum Kind {
            /// The evidence covers delivery and every required disposition.
            case closed(delivered: Date?, dispositions: [String])
            case reopened
        }
        let kind: Kind
        let occurred: Date
        let verified: Date
        let evidence: String

        fileprivate var isReopening: Bool {
            if case .reopened = kind { return true }
            return false
        }

        fileprivate var provesClosure: Bool {
            guard case .closed(let delivered, let dispositions) = kind,
                  let delivered, delivered <= occurred else { return false }
            return !dispositions.isEmpty && dispositions.allSatisfy(\.isMeaningful)
        }
    }

    /// Current observations refer to the snapshot cutoff. Only an independently
    /// authorized start with no active execution qualifies for a scheduling slot.
    struct Facts {
        var aliases: Set<String> = []
        var changes: [Change] = []
        var pause: String?
        var advancingObligation: String?
        var scheduling: String?
        var constraints: [Constraint] = []
        var conflict: String?
        var entered: (state: State, at: Date)?
        var lastVerified: Date?
        var next: String?
        var events: [String: [ObligationHistory.Event]] = [:]
    }

    struct Row {
        let id: TaskID
        let state: State
        let facts: Facts
        // A later confirmation can leave the original state start unchanged.
        let stateStartedAt: Date?
        let age: TimeInterval?
        let obligations: [String: ObligationHistory]

        let decisions: Set<String>
    }

    let cutoff: Date
    let zone: TimeZone
    let projects: Set<String>
    let rows: [Row]
    let decisions: [String: Decision]
    let transitions: [Transition]
    let counts: [State: Int]
    let unverified: Int
    let provisional: Bool

    func resolve(_ object: String, project: String) -> TaskID? {
        let matches = rows.filter { $0.id.project == project && $0.facts.aliases.contains(object) }
        return matches.count == 1 ? matches.first?.id : nil
    }

    init(
        cutoff: Date, zone: TimeZone, admitted: Coverage, prior: Coverage = Coverage(),
        transitions: [Transition] = [], observations: [TaskID: Facts],
        decisions: [String: Decision] = [:]
    ) {
        self.cutoff = cutoff
        // Capture the zone once so each date uses its own offset even if the Mac changes zones.
        self.zone = zone == .autoupdatingCurrent ? .current : zone
        self.decisions = decisions
        self.transitions = transitions.filter {
            $0.verified <= cutoff && $0.evidence.isMeaningful && $0.reason.isMeaningful
        }
        var expected = prior.tasks.union(admitted.tasks)
        // A transition may be the only evidence of its predecessor. Collect
        // both ends of each transition before retiring tasks with no work left.
        for change in self.transitions {
            expected.insert(change.predecessor)
            expected.formUnion(change.successors)
        }
        // A later assessment can correct an earlier handoff. If the latest
        // assessments disagree about retirement, keep the task visible.
        var disputedRetirements = Set<TaskID>()
        for (id, history) in Dictionary(grouping: self.transitions, by: \.predecessor) {
            guard let latest = history.lazy.map(\.verified).max() else { continue }
            let current = history.filter { $0.verified == latest }
            if current.allSatisfy({ $0.remainingObligations.isEmpty }) {
                expected.remove(id)
            } else if current.contains(where: { $0.remainingObligations.isEmpty }) {
                disputedRetirements.insert(id)
            }
        }
        projects = admitted.projects.union(prior.projects).union(expected.map(\.project))

        var aliases: [String: [String: Set<TaskID>]] = [:]
        for id in expected {
            for alias in observations[id]?.aliases ?? [] {
                aliases[id.project, default: [:]][alias, default: []].insert(id)
            }
        }
        rows = expected.sorted {
            ($0.project, $0.task.uuidString) < ($1.project, $1.task.uuidString)
        }.map { id in
            var facts = observations[id] ?? Facts()
            facts.changes = facts.changes.filter {
                $0.verified <= cutoff && $0.occurred <= $0.verified && $0.evidence.isMeaningful
            }.sorted { $0.occurred < $1.occurred }
            if facts.aliases.contains(where: { aliases[id.project]?[$0]?.count != 1 }) {
                facts.conflict = "The same project object identifies more than one task."
            }
            if disputedRetirements.contains(id), facts.conflict == nil {
                facts.conflict = "The latest handoffs disagree about whether this task has work left."
            }
            let clocks = facts.events.mapValues { ObligationHistory(events: $0, at: cutoff) }
            facts.events = clocks.mapValues(\.events)
            if let time = facts.lastVerified, time > cutoff { facts.lastVerified = nil }
            let closure = Self.closure(in: &facts)
            let state = Self.classify(id, facts, decisions, clocks, closure: closure.state)
            if let entry = facts.entered {
                // A task can return to the same state after it reopens.
                let interrupted = facts.changes.last.map { entry.at < $0.occurred } ?? false
                if entry.state != state || entry.at > cutoff || interrupted {
                    facts.entered = nil
                }
            }
            let start = state == .closed ? closure.since : facts.entered?.at
            let age = start.map { cutoff.timeIntervalSince($0) }
            if state == .unverified && facts.next == nil {
                facts.next = "Reconcile the task with its last verified evidence."
            }
            let links = facts.constraints.compactMap { constraint -> String? in
                guard case .decision(let key) = constraint.cause,
                      constraint.state(for: id, decisions: decisions) == .decision else { return nil }
                return key
            }
            return Row(id: id, state: state, facts: facts, stateStartedAt: start, age: age,
                       obligations: clocks, decisions: Set(links))
        }
        var totals: [State: Int] = [:]
        for state in State.allCases where state != .unverified { totals[state] = 0 }
        var missing = 0
        for row in rows {
            if row.state == .unverified { missing += 1 }
            else { totals[row.state, default: 0] += 1 }
        }
        counts = totals
        unverified = missing
        provisional = missing > 0 || !projects.isSubset(of: admitted.projects)
            || rows.contains { $0.obligations.values.contains { $0.gap != nil } }
    }

    /// The newest group sets the state. Earlier observations can establish the
    /// completion time or reveal a tie that a partial observation left unresolved.
    private static func closure(in facts: inout Facts) -> (state: State?, since: Date?) {
        var latest: State?
        var since: Date?
        var remaining = facts.changes[...]
        while let time = remaining.last?.occurred {
            let group = remaining.reversed().prefix { $0.occurred == time }
            if group.allSatisfy(\.isReopening) { break }
            if group.contains(where: \.isReopening) {
                // A later closure settles the state, but the tie leaves its start unknown.
                if since != nil { return (.closed, nil) }
                facts.conflict = facts.conflict ?? "Closure and reopening have the same occurrence time."
                facts.entered = nil
                return (.unverified, nil)
            }
            // One observation must prove closure on its own. A missing field is
            // compatible with that proof, but delivery after closure contradicts it.
            let lateDelivery = group.contains { change in
                guard case .closed(let delivered?, _) = change.kind else { return false }
                return delivered > time
            }
            let supported = !lateDelivery && group.contains(where: \.provesClosure)
            if latest == nil { latest = supported ? .closed : .unverified }
            if supported {
                // This proof settles older disputes even if the newest group lacks proof.
                guard latest == .closed else { break }
                since = time
            }
            remaining = remaining.dropLast(group.count)
        }
        return (latest, since)
    }

    private static func classify(
        _ id: TaskID, _ facts: Facts, _ decisions: [String: Decision],
        _ clocks: [String: ObligationHistory], closure: State?
    ) -> State {
        guard facts.conflict == nil else { return .unverified }
        if let closure { return closure }
        if let pause = facts.pause { return pause.isMeaningful ? .paused : .unverified }
        if let active = facts.advancingObligation {
            guard let clock = clocks[active], clock.progress != nil, clock.gap == nil else { return .unverified }
            return .running
        }
        if let slot = facts.scheduling { return slot.isMeaningful ? .queued : .unverified }

        // Only the first work in order controls the state. Keep every condition
        // on the row, including equally urgent work and later constraints.
        guard let first = facts.constraints.map(\.order).min() else { return .unverified }
        let controlling = facts.constraints.filter { $0.order == first }.map {
            $0.state(for: id, decisions: decisions)
        }
        if controlling.contains(.unverified) { return .unverified }
        if controlling.contains(.decision) { return .decision }
        if controlling.contains(.blocked) { return .blocked }
        return .waiting
    }
}
