import DuskInterface
import Foundation

extension ReportingSnapshot {
    var coverageJSON: ReportJSON { ReportJSON(report: report, coverage: coverage, pending: pending) }
}

/// Compare each emitted row with the inventory captured alongside the projection.
/// The snapshot has no authoritative execution or verdict feed.
struct ReportJSON: Sendable {
    let report: ReportProjection
    let coverage: ReportProjection.Coverage?
    let pending: [Inspection.Coverage]

    func render() throws -> Data {
        let counts = Dictionary(grouping: report.rows, by: \.id.project).mapValues(\.count)
        let section = Section(
            cutoff: time(report.cutoff), zone: report.zone.identifier, provisional: report.provisional,
            executionCoverage: "unknown", verdictCoverage: "unknown", decisionCoverage: "supplied only",
            projectCount: report.projects.count, taskCount: report.rows.count, decisionCount: report.decisions.count,
            counts: Dictionary(uniqueKeysWithValues: report.counts.map { ($0.key.rawValue, $0.value) }),
            unverified: report.unverified,
            projects: report.projects.sorted().map { Project(id: $0, taskCount: counts[$0, default: 0]) },
            tasks: report.rows.map(task),
            transitions: report.transitions.map {
                Transition(predecessor: Identity($0.predecessor),
                           successors: $0.successors.sorted(by: precedes).map(Identity.init),
                           reason: $0.reason, evidence: $0.evidence, remainingObligations: $0.remainingObligations,
                           verified: time($0.verified))
            },
            pending: pending.map {
                Pending(selection: $0.selection.id, project: $0.selection.project, reason: $0.reason, next: $0.next)
            },
            decisions: report.decisions.sorted { $0.key < $1.key }.map { key, choice in
                let affected = choice.affected.sorted { precedes($0.key, $1.key) }.map {
                    Link(id: Identity($0.key), operations: $0.value.sorted())
                }
                return Decision(id: key, revision: choice.revision, evidence: choice.evidence, limit: choice.limit,
                                options: choice.options, recommendation: choice.recommendation,
                                independent: choice.independent, affected: affected)
            })
        guard let bytes = try? Wire.encode(section) else { throw DuskError.incompatible }
        try validate(bytes)
        return bytes
    }

    /// Verify the bytes a caller would receive. Wire accepts some equivalent encodings,
    /// but this private section has just one spelling, including numeric and null fields.
    func validate(_ body: Data) throws {
        guard let coverage, let section = try? Wire.decode(Section.self, from: body),
              try Wire.encode(section) == body, section.cutoff == time(report.cutoff),
              same(section.zone, report.zone.identifier), section.provisional == report.provisional,
              section.executionCoverage == "unknown", section.verdictCoverage == "unknown",
              section.decisionCoverage == "supplied only",
              section.projectCount == coverage.projects.count, section.taskCount == coverage.tasks.count,
              section.decisionCount == report.decisions.count else { throw DuskError.incompatible }

        let ids = section.tasks.map { ReportProjection.TaskID(project: $0.id.project, task: $0.id.task) }
        try coverage.validate(projects: section.projects.map(\.id), tasks: ids)
        try coverage.validate(projects: report.projects, tasks: report.rows.map(\.id))
        let projects = coverage.projects.sorted()
        guard same(projects, report.projects.sorted()) else { throw DuskError.incompatible }
        let groups = Dictionary(grouping: ids, by: \.project)
        for (project, expected) in zip(section.projects, projects) {
            let tasks = groups[expected] ?? []
            guard expected.isMeaningful, same(project.id, expected), project.taskCount == tasks.count,
                  tasks.allSatisfy({ same($0.project, expected) }) else {
                throw DuskError.incompatible
            }
        }

        var links: Links = [:]
        var tally: [ReportProjection.State: Int] = [:]
        let expected = coverage.tasks.sorted(by: precedes)
        for (index, task) in section.tasks.enumerated() {
            let row = report.rows[index]
            guard task.id.matches(expected[index]), task.id.matches(row.id),
                  let state = ReportProjection.State(rawValue: task.state), state == row.state,
                  same(task.state, row.state.rawValue) else { throw DuskError.incompatible }
            tally[state, default: 0] += 1
            try check(task, against: row, links: &links)
        }
        let states = ReportProjection.State.allCases.filter { $0 != .unverified }
        guard section.counts.count == states.count,
              section.unverified == tally[.unverified, default: 0], section.unverified == report.unverified
        else { throw DuskError.incompatible }
        for state in states {
            guard let count = section.counts[state.rawValue], count == report.counts[state],
                  count == tally[state, default: 0]
            else { throw DuskError.incompatible }
        }
        try checkHistory(section)
        try checkDecisions(section.decisions, links: links)
    }
}

private extension ReportJSON {
    struct Section: Codable {
        let cutoff: Instant
        let zone: String
        let provisional: Bool
        let executionCoverage, verdictCoverage, decisionCoverage: String
        let projectCount, taskCount, decisionCount: Int
        let counts: [String: Int]
        let unverified: Int
        let projects: [Project]
        let tasks: [Row]
        let transitions: [Transition]
        let pending: [Pending]
        let decisions: [Decision]
    }

    struct Project: Codable {
        let id: String
        let taskCount: Int
    }

    struct Identity: Codable {
        let project: String
        let task: UUID

        init(_ id: ReportProjection.TaskID) {
            project = id.project
            task = id.task
        }

        func matches(_ id: ReportProjection.TaskID) -> Bool {
            task == id.task && same(project, id.project)
        }
    }

    struct Row: Codable {
        let id: Identity
        let aliases: [String]
        let state: String
        @Nullable var stateAgeSeconds: TimeInterval?
        let entered: Timing
        @Nullable var lastVerified: Instant?
        @Nullable var next: String?
        @Nullable var pause: String?
        @Nullable var advancingObligation: String?
        @Nullable var scheduling: String?
        @Nullable var conflict: String?
        let changes: [Change]
        let obligations: [Obligation]
        let constraints: [Constraint]
        let decisionIDs: [String]
    }

    struct Transition: Codable {
        let predecessor: Identity
        let successors: [Identity]
        let reason, evidence: String
        let remainingObligations: [String]
        let verified: Instant
    }

    struct Pending: Codable {
        let selection: UUID
        let project, reason, next: String
    }

    struct Decision: Codable {
        let id: String
        let revision: Int
        let evidence, limit: String
        let options: [String]
        let recommendation, independent: String
        let affected: [Link]
    }

    struct Link: Codable {
        let id: Identity
        let operations: [String]
    }

    struct Constraint: Codable {
        enum Cause: Codable {
            case decision(id: String)
            case blocked(obstacle: String, alternatives: String, unblock: String)
            case waiting(activity: String, nextCheck: String, resume: String, onFailure: String)
        }
        let operation: String
        let order: Int
        let cause: Cause
    }

    /// Keep Date's full precision and use the zone offset at this instant, even across a clock change.
    /// Keep Date's full precision and use the zone offset at this instant, even across a clock change.
    struct Instant: Codable, Equatable {
        let secondsSince2001: TimeInterval
        let offsetSeconds: Int
    }

    struct Timing: Codable {
        @Nullable var supported: Instant?
        @Nullable var conflictingClaim: Instant?
    }

    struct Change: Codable {
        enum Event: Codable {
            case closed(delivery: Timing, dispositions: [String], dispositionStatus: String)
            case reopened
        }
        let event: Event
        let occurred, verified: Instant
        let evidence: String
    }

    struct Obligation: Codable {
        let name: String
        @Nullable var stateAgeSeconds: TimeInterval?
        @Nullable var progressAgeSeconds: TimeInterval?
        @Nullable var gapAgeSeconds: TimeInterval?
        let events: [Observation]
        let responses: [Response]
    }

    struct Observation: Codable {
        enum Kind: Codable {
            case enteredState, progress, lostCoverage, restoredCoverage, response, disposition
            case noOp(finding: Finding), disproved(finding: Finding)
            case wait(until: Nullable<Instant>)
        }
        let kind: Kind
        let occurrence: Timing
        let verified: Instant
        let evidence: String
    }

    struct Finding: Codable {
        let attempt: UUID
        let target, reference: String

        init(_ finding: ObligationHistory.Finding) {
            attempt = finding.attempt
            target = finding.target
            reference = finding.reference
        }

        func matches(_ finding: ObligationHistory.Finding) -> Bool {
            attempt == finding.attempt && same(target, finding.target) && same(reference, finding.reference)
        }
    }

    struct Response: Codable {
        let finding: Finding
        let start: Instant
        @Nullable var action: Instant?
        @Nullable var recovery: Instant?
        @Nullable var disposition: Instant?
        @Nullable var responseSeconds: TimeInterval?
        @Nullable var recoverySeconds: TimeInterval?
    }

    /// An unknown value is an explicit null. A missing member is a damaged section.
    @propertyWrapper struct Nullable<Value: Codable>: Codable {
        var wrappedValue: Value?

        init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
        init(from decoder: Decoder) throws {
            let field = try decoder.singleValueContainer()
            wrappedValue = field.decodeNil() ? nil : try field.decode(Value.self)
        }

        func encode(to encoder: Encoder) throws {
            var field = encoder.singleValueContainer()
            try field.encode(wrappedValue)
        }
    }
}

private extension ReportJSON {
    func time(_ date: Date) -> Instant {
        Instant(secondsSince2001: date.timeIntervalSinceReferenceDate,
                offsetSeconds: report.zone.secondsFromGMT(for: date))
    }

    func timing(_ claim: Date?, supported: Date?) -> Timing {
        Timing(supported: supported.map(time), conflictingClaim: supported == nil ? claim.map(time) : nil)
    }

    func task(_ row: ReportProjection.Row) -> Row {
        let facts = row.facts
        let entry = facts.entered?.at
        let supported = entry == row.stateStartedAt ? entry : nil
        let obligations = row.obligations.sorted { $0.key < $1.key }.map { name, history in
            Obligation(name: name, stateAgeSeconds: history.state?.elapsed, progressAgeSeconds: history.progress?.elapsed,
                       gapAgeSeconds: history.gap?.elapsed, events: history.events.map(observation),
                       responses: history.responses.map {
                           Response(finding: Finding($0.finding), start: time($0.start), action: $0.action.map(time),
                                    recovery: $0.recovery.map(time), disposition: $0.disposition.map(time),
                                    responseSeconds: $0.responseTime, recoverySeconds: $0.recoveryTime)
                       })
        }
        return Row(id: Identity(row.id), aliases: facts.aliases.sorted(), state: row.state.rawValue,
                   stateAgeSeconds: row.age, entered: timing(entry, supported: supported),
                   lastVerified: facts.lastVerified.map(time), next: facts.next, pause: facts.pause,
                   advancingObligation: facts.advancingObligation, scheduling: facts.scheduling,
                   conflict: facts.conflict, changes: facts.changes.map(change), obligations: obligations,
                   constraints: facts.constraints.map(constraint), decisionIDs: row.decisions.sorted())
    }

    func change(_ fact: ReportProjection.Change) -> Change {
        let event: Change.Event
        switch fact.kind {
        case .closed(let delivered, let items):
            let supported = delivered.flatMap { $0 <= fact.occurred ? $0 : nil }
            let status = items.isEmpty ? "missing" : (items.allSatisfy(\.isMeaningful) ? "complete" : "incomplete")
            event = .closed(delivery: timing(delivered, supported: supported),
                            dispositions: items, dispositionStatus: status)
        case .reopened:
            event = .reopened
        }
        return Change(event: event, occurred: time(fact.occurred), verified: time(fact.verified), evidence: fact.evidence)
    }

    func observation(_ event: ObligationHistory.Event) -> Observation {
        let kind: Observation.Kind
        switch event.kind {
        case .enteredState: kind = .enteredState
        case .progress: kind = .progress
        case .lostCoverage: kind = .lostCoverage
        case .restoredCoverage: kind = .restoredCoverage
        case .response: kind = .response
        case .disposition: kind = .disposition
        case .noOp(let finding): kind = .noOp(finding: Finding(finding))
        case .disproved(let finding): kind = .disproved(finding: Finding(finding))
        case .wait(let until): kind = .wait(until: Nullable(wrappedValue: until.map(time)))
        }
        return Observation(kind: kind, occurrence: timing(event.occurred, supported: event.supportedOccurrence),
                           verified: time(event.verified), evidence: event.evidence)
    }

    func constraint(_ fact: ReportProjection.Constraint) -> Constraint {
        let cause: Constraint.Cause
        switch fact.cause {
        case .decision(let key): cause = .decision(id: key)
        case .blocked(let obstacle, let alternatives, let unblock):
            cause = .blocked(obstacle: obstacle, alternatives: alternatives, unblock: unblock)
        case .waiting(let activity, let next, let resume, let failure):
            cause = .waiting(activity: activity, nextCheck: next, resume: resume, onFailure: failure)
        }
        return Constraint(operation: fact.operation, order: fact.order, cause: cause)
    }
}

private extension ReportJSON {
    typealias Links = [String: [ReportProjection.TaskID: Set<String>]]

    func check(_ task: Row, against row: ReportProjection.Row, links: inout Links) throws {
        let facts = row.facts
        guard same(task.aliases, facts.aliases.sorted()), task.stateAgeSeconds == row.age,
              row.age == row.stateStartedAt.map({ report.cutoff.timeIntervalSince($0) }),
              task.lastVerified == facts.lastVerified.map(time),
              same(task.next, facts.next), same(task.pause, facts.pause), same(task.conflict, facts.conflict),
              same(task.advancingObligation, facts.advancingObligation), same(task.scheduling, facts.scheduling),
              task.changes.count == facts.changes.count, task.constraints.count == facts.constraints.count,
              task.obligations.count == row.obligations.count, same(task.decisionIDs, row.decisions.sorted())
        else { throw DuskError.incompatible }
        if let entry = facts.entered, entry.at != row.stateStartedAt {
            guard task.entered.supported == nil, task.entered.conflictingClaim == time(entry.at)
            else { throw DuskError.incompatible }
        } else {
            guard task.entered.supported == facts.entered.map({ time($0.at) }), task.entered.conflictingClaim == nil
            else { throw DuskError.incompatible }
        }
        for (change, fact) in zip(task.changes, facts.changes) {
            try check(change, against: fact)
        }
        for (obligation, name) in zip(task.obligations, row.obligations.keys.sorted()) {
            guard same(obligation.name, name), let history = row.obligations[name] else { throw DuskError.incompatible }
            try check(obligation, against: history)
        }

        var decisions = Set<String>()
        for (item, fact) in zip(task.constraints, facts.constraints) {
            guard same(item.operation, fact.operation), item.order == fact.order else { throw DuskError.incompatible }
            switch (item.cause, fact.cause) {
            case (.decision(let key), .decision(let expected)):
                guard same(key, expected), key.isMeaningful, let index = report.decisions.index(forKey: key),
                      same(key, report.decisions[index].key),
                      fact.state(for: row.id, decisions: report.decisions) == .decision,
                      links[key, default: [:]][row.id, default: []].insert(item.operation).inserted
                else { throw DuskError.incompatible }
                decisions.insert(key)
            case (.blocked(let obstacle, let alternatives, let unblock), .blocked(let cause, let options, let fix)):
                guard same(obstacle, cause), same(alternatives, options), same(unblock, fix)
                else { throw DuskError.incompatible }
            case (.waiting(let activity, let next, let resume, let failure),
                  .waiting(let work, let check, let condition, let fallback)):
                guard same(activity, work), same(next, check), same(resume, condition), same(failure, fallback)
                else { throw DuskError.incompatible }
            default: throw DuskError.incompatible
            }
        }
        guard same(task.decisionIDs, decisions.sorted()) else { throw DuskError.incompatible }
    }

    /// Every decision must name exactly the operations found on the task rows.
    func checkDecisions(_ decisions: [Decision], links: Links) throws {
        let keys = report.decisions.keys.sorted()
        guard same(decisions.map(\.id), keys), same(links.keys.sorted(), keys) else { throw DuskError.incompatible }
        for item in decisions {
            guard let source = report.decisions[item.id], let actions = links[item.id],
                  item.revision == source.revision, same(item.evidence, source.evidence), same(item.limit, source.limit),
                  same(item.options, source.options), same(item.recommendation, source.recommendation),
                  same(item.independent, source.independent), item.affected.count == source.affected.count,
                  item.affected.count == actions.count else { throw DuskError.incompatible }
            let expected = source.affected.keys.sorted(by: precedes)
            for (link, task) in zip(item.affected, expected) {
                guard link.id.matches(task), let operations = source.affected[task], let found = actions[task],
                      same(link.operations, operations.sorted()), same(link.operations, found.sorted()),
                      exactProject(task.project) else { throw DuskError.incompatible }
            }
        }
    }

    func exactProject(_ name: String) -> Bool {
        guard let index = report.projects.firstIndex(of: name) else { return false }
        return same(report.projects[index], name)
    }

    func checkHistory(_ section: Section) throws {
        guard section.transitions.count == report.transitions.count, section.pending.count == pending.count
        else { throw DuskError.incompatible }
        // Both endpoints can be retired. Only their historical bindings survive.
        for (item, change) in zip(section.transitions, report.transitions) {
            guard item.predecessor.matches(change.predecessor), item.predecessor.project.isMeaningful,
                  item.successors.elementsEqual(change.successors.sorted(by: precedes), by: { $0.matches($1) }),
                  item.successors.allSatisfy({ $0.project.isMeaningful }), item.verified == time(change.verified),
                  same(item.reason, change.reason), same(item.evidence, change.evidence),
                  same(item.remainingObligations, change.remainingObligations),
                  item.remainingObligations.allSatisfy(\.isMeaningful) else { throw DuskError.incompatible }
        }
        for (item, note) in zip(section.pending, pending) {
            guard item.selection == note.selection.id, exactProject(item.project),
                  same(item.project, note.selection.project), same(item.reason, note.reason),
                  same(item.next, note.next) else { throw DuskError.incompatible }
        }
    }
}

private extension ReportJSON {
    func check(_ change: Change, against fact: ReportProjection.Change) throws {
        guard change.occurred == time(fact.occurred), change.verified == time(fact.verified),
              same(change.evidence, fact.evidence) else { throw DuskError.incompatible }
        switch (change.event, fact.kind) {
        case (.reopened, .reopened): break
        case (.closed(let delivery, let items, let status), .closed(let delivered, let dispositions)):
            guard same(items, dispositions) else { throw DuskError.incompatible }
            if let delivered, delivered > fact.occurred {
                guard delivery.supported == nil, delivery.conflictingClaim == time(delivered)
                else { throw DuskError.incompatible }
            } else {
                guard delivery.supported == delivered.map(time), delivery.conflictingClaim == nil
                else { throw DuskError.incompatible }
            }
            if dispositions.isEmpty {
                guard status == "missing" else { throw DuskError.incompatible }
            } else {
                guard status == (dispositions.allSatisfy(\.isMeaningful) ? "complete" : "incomplete")
                else { throw DuskError.incompatible }
            }
        default: throw DuskError.incompatible
        }
    }

    func check(_ item: Obligation, against history: ObligationHistory) throws {
        guard item.stateAgeSeconds == history.state?.elapsed, item.progressAgeSeconds == history.progress?.elapsed,
              item.gapAgeSeconds == history.gap?.elapsed, item.events.count == history.events.count,
              item.responses.count == history.responses.count else { throw DuskError.incompatible }
        for (event, fact) in zip(item.events, history.events) {
            let conflict = fact.supportedOccurrence == nil ? fact.occurred : nil
            guard event.verified == time(fact.verified), same(event.evidence, fact.evidence),
                  event.occurrence.supported == fact.supportedOccurrence.map(time),
                  event.occurrence.conflictingClaim == conflict.map(time) else { throw DuskError.incompatible }
            switch (event.kind, fact.kind) {
            case (.enteredState, .enteredState), (.progress, .progress), (.lostCoverage, .lostCoverage),
                 (.restoredCoverage, .restoredCoverage), (.response, .response), (.disposition, .disposition): break
            case (.wait(let until), .wait(let deadline)):
                guard until.wrappedValue == deadline.map(time) else { throw DuskError.incompatible }
            case (.noOp(let finding), .noOp(let source)), (.disproved(let finding), .disproved(let source)):
                guard finding.matches(source) else { throw DuskError.incompatible }
            default: throw DuskError.incompatible
            }
        }
        for (response, fact) in zip(item.responses, history.responses) {
            guard response.finding.matches(fact.finding), response.start == time(fact.start),
                  response.action == fact.action.map(time), response.recovery == fact.recovery.map(time),
                  response.disposition == fact.disposition.map(time), response.responseSeconds == fact.responseTime,
                  response.recoverySeconds == fact.recoveryTime else { throw DuskError.incompatible }
        }
    }
}

// Swift string equality would accept different Unicode spellings of the same identifier.
private func same(_ a: String?, _ b: String?) -> Bool {
    guard let a, let b else { return a == nil && b == nil }
    return a.utf8.elementsEqual(b.utf8)
}

private func same(_ a: [String], _ b: [String]) -> Bool {
    a.elementsEqual(b, by: { same($0, $1) })
}

private func precedes(_ a: ReportProjection.TaskID, _ b: ReportProjection.TaskID) -> Bool {
    (a.project, a.task.uuidString) < (b.project, b.task.uuidString)
}
