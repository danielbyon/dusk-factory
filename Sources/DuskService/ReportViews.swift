import Foundation

extension ReportingSnapshot {
    var reportViews: ReportViews { ReportViews(report: report, coverage: coverage, pending: pending) }
}

/// A selection holds only the bytes that qualified together at one cutoff.
/// Selecting a readable view does not acknowledge delivery.
struct ReportViews: Sendable {
    enum Status { case unavailable, renderFailed, invalid, valid }

    enum Choice: Equatable {
        case invalidFacts, noReadableView
        case primary(includeJSON: Bool), fallback(includeJSON: Bool)

        init(validFacts: Bool, primary: Status, json: Status, fallback: Status) {
            if !validFacts {
                self = .invalidFacts
            } else if primary == .valid {
                self = .primary(includeJSON: json == .valid)
            } else if fallback == .valid {
                self = .fallback(includeJSON: json == .valid)
            } else {
                self = .noReadableView
            }
        }
    }

    // The service has no primary human renderer yet.
    let primaryStatus = Status.unavailable
    let jsonStatus: Status
    let fallbackStatus: Status
    let choice: Choice
    let json: Data?
    let fallback: Data?

    init(
        report: ReportProjection, coverage: ReportProjection.Coverage?, pending: [Inspection.Coverage],
        renderJSON: (ReportJSON) throws -> Data = { try $0.render() },
        renderFallback: (ReportText) throws -> Data = { try $0.render() }
    ) {
        let valid = report.matches(coverage, pending: pending)

        // A renderer can return stale or altered bytes. Always check the final
        // body with the validator bound to this snapshot.
        func check(
            _ render: () throws -> Data, against validate: (Data) throws -> Void
        ) -> (status: Status, bytes: Data?) {
            guard valid else { return (.unavailable, nil) }
            guard let bytes = try? render() else { return (.renderFailed, nil) }
            do { try validate(bytes) } catch { return (.invalid, nil) }
            return (.valid, bytes)
        }

        let machine = ReportJSON(report: report, coverage: coverage, pending: pending)
        let text = ReportText(report: report, coverage: coverage, pending: pending)
        let structured = check({ try renderJSON(machine) }, against: machine.validate)
        let readable = check({ try renderFallback(text) }, against: text.validate)
        jsonStatus = structured.status
        fallbackStatus = readable.status
        choice = Choice(validFacts: valid, primary: primaryStatus, json: structured.status, fallback: readable.status)
        if case .fallback(let includeJSON) = choice {
            fallback = readable.bytes
            json = includeJSON ? structured.bytes : nil
        } else {
            fallback = nil
            json = nil
        }
    }
}

private extension ReportProjection {
    /// Reconcile identities before rendering. Swift strings can compare equal
    /// even when the project or operation uses different UTF-8 bytes.
    func matches(_ coverage: Coverage?, pending: [Inspection.Coverage]) -> Bool {
        guard let coverage, cutoff.timeIntervalSinceReferenceDate.isFinite,
              (try? coverage.validate(projects: projects, tasks: rows.map(\.id))) != nil else { return false }

        func knownProject(_ name: String) -> Bool {
            guard name.isMeaningful, let index = coverage.projects.firstIndex(of: name) else { return false }
            return name.utf8.elementsEqual(coverage.projects[index].utf8)
        }
        guard projects.allSatisfy(knownProject), coverage.tasks.allSatisfy({ knownProject($0.project) }),
              pending.allSatisfy({ knownProject($0.selection.project) }),
              Set(pending.map { $0.selection.id }).count == pending.count else { return false }
        for change in transitions {
            guard change.verified.timeIntervalSinceReferenceDate.isFinite, change.predecessor.project.isMeaningful,
                  change.successors.allSatisfy({ $0.project.isMeaningful }),
                  change.remainingObligations.allSatisfy(\.isMeaningful) else { return false }
        }

        for decision in decisions.values {
            guard decision.affected.keys.allSatisfy({ knownProject($0.project) }) else { return false }
        }

        // Consume each affected operation once. Duplicate constraints fail here,
        // and an unmatched decision or operation leaves an entry behind.
        var remaining = decisions.mapValues(\.affected)
        var totals: [State: Int] = [:]
        for row in rows {
            guard knownProject(row.id.project), clocksMatch(row) else { return false }
            totals[row.state, default: 0] += 1
            for step in row.facts.constraints {
                guard case .decision(let key) = step.cause else { continue }
                guard key.isMeaningful, let index = decisions.index(forKey: key),
                      key.utf8.elementsEqual(decisions[index].key.utf8),
                      step.state(for: row.id, decisions: decisions) == .decision,
                      let operation = remaining[key]?[row.id]?.remove(step.operation),
                      operation.utf8.elementsEqual(step.operation.utf8) else { return false }
                if remaining[key]?[row.id]?.isEmpty == true { remaining[key]?.removeValue(forKey: row.id) }
                if remaining[key]?.isEmpty == true { remaining.removeValue(forKey: key) }
            }
        }
        return remaining.isEmpty && State.allCases.allSatisfy { state in
            let expected = state == .unverified ? unverified : counts[state]
            return totals[state, default: 0] == expected
        }
    }

    /// A conflicting source claim can be retained alongside an unknown or
    /// independently established time. Only the projected start sets the age.
    func clocksMatch(_ row: Row) -> Bool {
        func finite(_ date: Date?) -> Bool { date?.timeIntervalSinceReferenceDate.isFinite ?? true }
        guard row.age == row.stateStartedAt.map({ cutoff.timeIntervalSince($0) }),
              row.age.map({ $0.isFinite && $0 >= 0 }) ?? true,
              finite(row.facts.entered?.at), finite(row.facts.lastVerified) else { return false }
        for change in row.facts.changes {
            guard finite(change.occurred), finite(change.verified) else { return false }
            if case .closed(let delivered, _) = change.kind, !finite(delivered) { return false }
        }
        for history in row.obligations.values {
            for clock in [history.state, history.progress, history.gap].compactMap({ $0 }) {
                guard clock.end == cutoff, clock.elapsed.isFinite, clock.elapsed >= 0 else { return false }
            }
            for event in history.events {
                guard finite(event.verified), finite(event.occurred) else { return false }
                if case .wait(let until) = event.kind, !finite(until) { return false }
            }
        }
        return true
    }
}
