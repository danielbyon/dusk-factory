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
        let affected: [TaskID: String]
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
                guard let choice = decisions[key], choice.affected[id] == operation,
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
        self.zone = zone
        self.decisions = decisions
        self.transitions = transitions.filter {
            $0.verified <= cutoff && $0.evidence.isMeaningful && $0.reason.isMeaningful
        }
        var expected = prior.tasks.union(admitted.tasks)
        for change in self.transitions.sorted(by: { $0.verified < $1.verified }) {
            if change.remainingObligations.isEmpty { expected.remove(change.predecessor) }
            expected.formUnion(change.successors)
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
            let clocks = facts.events.mapValues { ObligationHistory(events: $0, at: cutoff) }
            facts.events = clocks.mapValues(\.events)
            if let time = facts.lastVerified, time > cutoff { facts.lastVerified = nil }
            let state = Self.classify(id, facts, decisions, clocks)
            if let entry = facts.entered, entry.state != state || entry.at > cutoff {
                facts.entered = nil
            }
            let start = state == .closed ? facts.changes.last?.occurred : facts.entered?.at
            let age = start.map { cutoff.timeIntervalSince($0) }
            if state == .unverified && facts.next == nil {
                facts.next = "Reconcile the task with its last verified evidence."
            }
            let links = facts.constraints.compactMap { constraint -> String? in
                guard case .decision(let key) = constraint.cause,
                      constraint.state(for: id, decisions: decisions) == .decision else { return nil }
                return key
            }
            return Row(id: id, state: state, facts: facts, age: age, obligations: clocks, decisions: Set(links))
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

    private static func classify(
        _ id: TaskID, _ facts: Facts, _ decisions: [String: Decision],
        _ clocks: [String: ObligationHistory]
    ) -> State {
        guard facts.conflict == nil else { return .unverified }
        if let change = facts.changes.last, case .closed(let delivered, let dispositions) = change.kind {
            guard let delivered, delivered <= change.occurred, !dispositions.isEmpty,
                  dispositions.allSatisfy(\.isMeaningful) else { return .unverified }
            return .closed
        }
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
