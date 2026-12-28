import DuskInterface
import Foundation

extension ReportingSnapshot {
    /// Rendering and validation share the captured cutoff and never reopen the portfolio.
    var fallbackText: ReportText { ReportText(report: report, coverage: coverage, pending: pending) }
}

/// The fallback covers the observations available at capture. A missing inventory
/// cannot establish that the portfolio was empty.
struct ReportText: Sendable {
    let report: ReportProjection
    let coverage: ReportProjection.Coverage?
    let pending: [Inspection.Coverage]

    func render() throws -> Data {
        var lines = [String]()
        func line(_ fields: String...) { lines.append(fields.joined(separator: " | ")) }

        line("Cutoff \(try time(report.cutoff))", "Zone \(report.zone.identifier)")
        let decisions = report.decisions.sorted { $0.key < $1.key }
        let ids = decisions.map { " | " + quoted($0.key) }.joined()
        line("Projects \(report.projects.count)", "Tasks \(report.rows.count)",
             "Supplied decisions \(decisions.count)" + ids)
        var totals = ReportProjection.State.allCases.compactMap { state in
            report.counts[state].map { "\(state.rawValue) \($0)" }
        }
        totals.append("Unverified \(report.unverified)")
        lines.append(totals.joined(separator: " | "))
        if report.provisional { line("Coverage provisional. Counts may change.") }
        line("Execution and decision coverage may be incomplete.")

        let grouped = Dictionary(grouping: report.rows, by: \.id.project)
        for project in report.projects.sorted() {
            let rows = grouped[project] ?? []
            line("Project \(quoted(project))", "Tasks \(rows.count)")
            for row in rows { lines.append(contentsOf: try taskLines(row)) }
        }

        if !report.transitions.isEmpty { line("Coverage changes \(report.transitions.count)") }
        for change in report.transitions {
            let from = change.predecessor
            line("  From \(quoted(from.project))", "Task \(from.task)", "Verified \(try time(change.verified))")
            line("    Reason \(quoted(change.reason))", "Evidence \(quoted(change.evidence))")
            if change.successors.isEmpty { line("    Successors none") }
            for to in change.successors.sorted(by: precedes) {
                line("    To \(quoted(to.project))", "Task \(to.task)")
            }
            if change.remainingObligations.isEmpty { line("    Remaining none") }
            for name in change.remainingObligations { line("    Remaining \(quoted(name))") }
        }

        for note in pending {
            line("Pending \(note.selection.id)", "Project \(quoted(note.selection.project))",
                 "Reason \(quoted(note.reason))", "Next \(quoted(note.next))")
        }
        for (id, choice) in decisions {
            line("Decision \(quoted(id))", "Revision \(choice.revision)")
            line("  Evidence \(quoted(choice.evidence))", "Authority \(quoted(choice.limit))")
            for option in choice.options { line("  Option \(quoted(option))") }
            line("  Recommendation \(quoted(choice.recommendation))", "Independent work \(quoted(choice.independent))")
            for (task, operations) in choice.affected.sorted(by: { precedes($0.key, $1.key) }) {
                for operation in operations.sorted() {
                    line("  Affects \(quoted(task.project))", "Task \(task.task)", "Operation \(quoted(operation))")
                }
            }
        }
        let body = Data((lines.joined(separator: "\n") + "\n").utf8)
        try validate(body)
        return body
    }

    private func taskLines(_ row: ReportProjection.Row) throws -> [String] {
        var lines = [String]()
        func line(_ fields: String...) { lines.append(fields.joined(separator: " | ")) }

        let facts = row.facts
        line("  Task \(row.id.task)", row.state.rawValue, "State age \(age(row.age))",
             "Last verified \(try time(facts.lastVerified))", "Next \(quoted(facts.next))")
        for alias in facts.aliases.sorted() { line("    Alias \(quoted(alias))") }
        if let pause = facts.pause { line("    Pause \(quoted(pause))") }
        if let active = facts.advancingObligation { line("    Advancing \(quoted(active))") }
        if let slot = facts.scheduling { line("    Scheduling \(quoted(slot))") }
        if let conflict = facts.conflict { line("    Conflict \(quoted(conflict))") }
        // A later correction can establish closure without confirming an earlier delivery claim.
        for change in facts.changes {
            let at = try time(change.occurred)
            let verified = try time(change.verified)
            switch change.kind {
            case .closed(let delivery, let dispositions):
                let supported = delivery.flatMap { $0 <= change.occurred ? $0 : nil }
                var timing = "Delivered \(try time(supported))"
                if let delivery, supported == nil {
                    timing += " | Conflicting delivery claim \(try time(delivery))"
                }
                line("    Reported event", "Closed \(at)", "Verified \(verified)",
                     "Evidence \(quoted(change.evidence))", timing)
                if dispositions.isEmpty {
                    line("      Dispositions missing")
                } else if !dispositions.allSatisfy(\.isMeaningful) {
                    line("      Dispositions incomplete")
                }
                for item in dispositions { line("      Disposition \(quoted(item))") }
            case .reopened:
                line("    Reported event", "Reopened \(at)", "Verified \(verified)", "Evidence \(quoted(change.evidence))")
            }
        }
        if row.obligations.isEmpty { line("    Progress age Unknown", "Gap age Unknown") }
        for (name, history) in row.obligations.sorted(by: { $0.key < $1.key }) {
            line("    Obligation \(quoted(name))", "State age \(age(history.state?.elapsed))",
                 "Progress age \(age(history.progress?.elapsed))", "Gap age \(age(history.gap?.elapsed))")
            for event in history.events {
                let supported = event.supportedOccurrence
                var occurrence = "Occurred \(try time(supported))"
                if supported == nil, let claim = event.occurred {
                    occurrence += " | Conflicting source claim \(try time(claim))"
                }
                line("      \(try observation(event.kind))", occurrence,
                     "Verified \(try time(event.verified))", "Evidence \(quoted(event.evidence))")
            }
        }
        for constraint in facts.constraints {
            let operation = "    Operation \(quoted(constraint.operation))"
            let order = "Order \(constraint.order)"
            switch constraint.cause {
            case .decision(let key):
                line(operation, order, "Decision \(quoted(key))")
            case .blocked(let obstacle, let alternatives, let unblock):
                line(operation, order, "Blocked by \(quoted(obstacle))", "Alternatives \(quoted(alternatives))",
                     "Unblock \(quoted(unblock))")
            case .waiting(let activity, let next, let resume, let failure):
                line(operation, order, "Waiting for \(quoted(activity))", "Check \(quoted(next))",
                     "Resume \(quoted(resume))", "On failure \(quoted(failure))")
            }
        }
        return lines
    }

    /// Read the final bytes in inventory order. Each expected heading and task
    /// consumes a separate line, so equal counts cannot hide a duplicate.
    func validate(_ body: Data) throws {
        guard let coverage else { throw DuskError.incompatible }
        try coverage.validate(projects: report.projects, tasks: report.rows.map(\.id))
        guard report.projects.allSatisfy({ containsExact($0, in: coverage.projects) })
        else { throw DuskError.incompatible }
        var input = try TextLines(body)
        try input.check(("Cutoff", time(report.cutoff)), ("Zone", report.zone.identifier))
        let ids = report.decisions.keys.sorted()
        let summary = try input.fields(["Projects", "Tasks", "Supplied decisions"] + ids.map { _ in "" })
        guard summary[0] == String(coverage.projects.count), summary[1] == String(coverage.tasks.count),
              summary[2] == String(ids.count), summary.dropFirst(3).elementsEqual(ids.map(quoted), by: sameBytes)
        else { throw DuskError.incompatible }

        let states = ReportProjection.State.allCases
        let totals = try input.fields(states.map(\.rawValue))
        if report.provisional { try input.check(("", "Coverage provisional. Counts may change.")) }
        try input.check(("", "Execution and decision coverage may be incomplete."))

        let expected = Dictionary(grouping: coverage.tasks, by: \.project)
        var rows = report.rows.makeIterator()
        var tally: [ReportProjection.State: Int] = [:]
        var links: [String: [ReportProjection.TaskID: Set<String>]] = [:]
        for project in coverage.projects.sorted() {
            let tasks = expected[project] ?? []
            guard project.isMeaningful else { throw DuskError.incompatible }
            try input.check(("Project", quoted(project)), ("Tasks", String(tasks.count)))
            for task in tasks.sorted(by: precedes) {
                let values = try input.fields(["  Task", "", "State age", "Last verified", "Next"])
                guard let row = rows.next(), row.id == task, sameBytes(row.id.project, project),
                      sameBytes(task.project, project), values[0] == task.task.uuidString,
                      let state = ReportProjection.State(rawValue: values[1]), state == row.state,
                      values[2] == age(row.age), values[3] == (try time(row.facts.lastVerified)),
                      sameBytes(values[4], quoted(row.facts.next)) else { throw DuskError.incompatible }
                tally[state, default: 0] += 1
                try checkDetails(row, in: &input)
                var decisions = Set<String>()
                for constraint in row.facts.constraints {
                    let operation = ("    Operation", quoted(constraint.operation))
                    let order = ("Order", String(constraint.order))
                    switch constraint.cause {
                    case .decision(let key):
                        try input.check(operation, order, ("Decision", quoted(key)))
                        guard key.isMeaningful, containsExact(key, in: report.decisions.keys),
                              constraint.state(for: task, decisions: report.decisions) == .decision,
                              links[key, default: [:]][task, default: []].insert(constraint.operation).inserted
                        else { throw DuskError.incompatible }
                        decisions.insert(key)
                    case .blocked(let obstacle, let alternatives, let unblock):
                        try input.check(operation, order, ("Blocked by", quoted(obstacle)),
                                        ("Alternatives", quoted(alternatives)), ("Unblock", quoted(unblock)))
                    case .waiting(let activity, let next, let resume, let failure):
                        try input.check(operation, order, ("Waiting for", quoted(activity)), ("Check", quoted(next)),
                                        ("Resume", quoted(resume)), ("On failure", quoted(failure)))
                    }
                }
                guard decisions == row.decisions else { throw DuskError.incompatible }
            }
        }
        guard rows.next() == nil, tally.values.reduce(0, +) == coverage.tasks.count else {
            throw DuskError.incompatible
        }
        for (state, value) in zip(states, totals) {
            let count = tally[state, default: 0]
            let frozen = state == .unverified ? report.unverified : report.counts[state]
            guard count == frozen, value == String(count) else { throw DuskError.incompatible }
        }

        try checkTransitions(in: &input)
        for note in pending {
            guard containsExact(note.selection.project, in: coverage.projects) else { throw DuskError.incompatible }
            try input.check(("Pending", note.selection.id.uuidString), ("Project", quoted(note.selection.project)),
                            ("Reason", quoted(note.reason)), ("Next", quoted(note.next)))
        }
        for key in ids {
            guard let choice = report.decisions[key], let linked = links[key], choice.affected.count == linked.count
            else { throw DuskError.incompatible }
            try input.check(("Decision", quoted(key)), ("Revision", String(choice.revision)))
            try input.check(("  Evidence", quoted(choice.evidence)), ("Authority", quoted(choice.limit)))
            for option in choice.options { try input.check(("  Option", quoted(option))) }
            try input.check(("  Recommendation", quoted(choice.recommendation)),
                            ("Independent work", quoted(choice.independent)))
            for (task, operations) in choice.affected.sorted(by: { precedes($0.key, $1.key) }) {
                guard let actions = linked[task], actions.count == operations.count,
                      containsExact(task.project, in: coverage.projects) else { throw DuskError.incompatible }
                for operation in operations.sorted() {
                    guard containsExact(operation, in: actions) else { throw DuskError.incompatible }
                    try input.check(("  Affects", quoted(task.project)), ("Task", task.task.uuidString),
                                    ("Operation", quoted(operation)))
                }
            }
        }
        guard input.lines.isEmpty else { throw DuskError.incompatible }
    }

    /// A retired task can appear on either side of a transfer without a current row.
    /// Read each change in capture order, including corrections and tied assessments.
    private func checkTransitions(in input: inout TextLines) throws {
        guard !report.transitions.isEmpty else { return }
        try input.check(("Coverage changes", String(report.transitions.count)))
        for change in report.transitions {
            let from = change.predecessor
            guard from.project.isMeaningful, change.verified <= report.cutoff,
                  change.reason.isMeaningful, change.evidence.isMeaningful else { throw DuskError.incompatible }
            try input.check(("  From", quoted(from.project)), ("Task", from.task.uuidString),
                            ("Verified", time(change.verified)))
            try input.check(("    Reason", quoted(change.reason)), ("Evidence", quoted(change.evidence)))
            if change.successors.isEmpty { try input.check(("    Successors", "none")) }
            for to in change.successors.sorted(by: precedes) {
                guard to.project.isMeaningful else { throw DuskError.incompatible }
                try input.check(("    To", quoted(to.project)), ("Task", to.task.uuidString))
            }
            if change.remainingObligations.isEmpty { try input.check(("    Remaining", "none")) }
            for name in change.remainingObligations {
                guard name.isMeaningful else { throw DuskError.incompatible }
                try input.check(("    Remaining", quoted(name)))
            }
        }
    }

    private func checkDetails(_ row: ReportProjection.Row, in input: inout TextLines) throws {
        let facts = row.facts
        for alias in facts.aliases.sorted() { try input.check(("    Alias", quoted(alias))) }
        for (name, value) in [("    Pause", facts.pause), ("    Advancing", facts.advancingObligation),
                              ("    Scheduling", facts.scheduling), ("    Conflict", facts.conflict)] {
            if let value { try input.check((name, quoted(value))) }
        }
        for change in facts.changes {
            let event = ("", "    Reported event")
            let verified = ("Verified", try time(change.verified))
            let evidence = ("Evidence", quoted(change.evidence))
            switch change.kind {
            case .closed(let delivered, let dispositions):
                let closed = ("Closed", try time(change.occurred))
                if let delivered, delivered > change.occurred {
                    try input.check(event, closed, verified, evidence, ("Delivered", "Unknown"),
                                    ("Conflicting delivery claim", time(delivered)))
                } else {
                    try input.check(event, closed, verified, evidence, ("Delivered", time(delivered)))
                }
                if dispositions.isEmpty {
                    try input.check(("      Dispositions", "missing"))
                } else if !dispositions.allSatisfy(\.isMeaningful) {
                    try input.check(("      Dispositions", "incomplete"))
                }
                for item in dispositions { try input.check(("      Disposition", quoted(item))) }
            case .reopened:
                try input.check(event, ("Reopened", time(change.occurred)), verified, evidence)
            }
        }
        if row.obligations.isEmpty { try input.check(("    Progress age", "Unknown"), ("Gap age", "Unknown")) }
        for (name, history) in row.obligations.sorted(by: { $0.key < $1.key }) {
            try input.check(("    Obligation", quoted(name)), ("State age", age(history.state?.elapsed)),
                            ("Progress age", age(history.progress?.elapsed)), ("Gap age", age(history.gap?.elapsed)))
            for event in history.events {
                let kind = ("", "      " + (try observation(event.kind)))
                let occurred = ("Occurred", try time(event.supportedOccurrence))
                let verified = ("Verified", try time(event.verified))
                let evidence = ("Evidence", quoted(event.evidence))
                if let claim = event.occurred, event.supportedOccurrence == nil {
                    try input.check(kind, occurred, ("Conflicting source claim", time(claim)), verified, evidence)
                } else {
                    try input.check(kind, occurred, verified, evidence)
                }
            }
        }
    }

    private func observation(_ kind: ObligationHistory.Event.Kind) throws -> String {
        switch kind {
        case .enteredState: return "State entered"
        case .progress: return "Progress"
        case .lostCoverage: return "Observation lost"
        case .restoredCoverage: return "Observation restored"
        case .response: return "Response"
        case .disposition: return "Disposition"
        case .wait(let until): return "Wait until \(try time(until))"
        case .noOp(let finding), .disproved(let finding):
            let label = if case .noOp = kind { "No progress" } else { "Finding disproved" }
            return "\(label) for \(finding.attempt) \(quoted(finding.target)) \(quoted(finding.reference))"
        }
    }

    private func time(_ date: Date?) throws -> String {
        guard let date else { return "Unknown" }
        let seconds = date.timeIntervalSinceReferenceDate
        guard seconds.isFinite else { throw DuskError.incompatible }
        let whole = seconds.rounded(.down)
        let style = Date.ISO8601FormatStyle(timeZoneSeparator: .colon, timeZone: report.zone)
        let instant = style.format(Date(timeIntervalSinceReferenceDate: whole))
        return seconds == whole ? instant : "\(instant) + \(seconds - whole) s"
    }
}

private func precedes(_ a: ReportProjection.TaskID, _ b: ReportProjection.TaskID) -> Bool {
    (a.project, a.task.uuidString) < (b.project, b.task.uuidString)
}

private func age(_ seconds: TimeInterval?) -> String {
    guard let seconds else { return "Unknown" }
    if let minutes = Int(exactly: seconds / 60) { return "\(minutes) min" }
    return "\(seconds) s"
}

/// Keep a literal "Unknown" distinct from an absent value. A note can contain
/// line breaks or a column separator without creating another row or field.
private func quoted(_ text: String?) -> String {
    guard let text else { return "Unknown" }
    var result = "\""
    for scalar in text.unicodeScalars {
        switch scalar {
        case "\"", "\\": result += "\\\(scalar)"
        case "\n": result += "\\n"
        case "\r": result += "\\r"
        case _ where scalar == "|" || scalar == "\u{2028}" || scalar == "\u{2029}"
            || scalar.properties.generalCategory == .control || scalar.properties.isBidiControl:
            result += String(format: "\\u%04x", scalar.value)
        default: result.unicodeScalars.append(scalar)
        }
    }
    return result + "\""
}

/// Swift string equality treats canonically equivalent Unicode spellings as
/// equal. The captured spelling of an identifier or observation must survive.
private func sameBytes(_ a: String, _ b: String) -> Bool { a.utf8.elementsEqual(b.utf8) }

private func containsExact(_ value: String, in keys: some Collection<String>) -> Bool {
    guard let index = keys.firstIndex(of: value) else { return false }
    return sameBytes(keys[index], value)
}

private struct TextLines {
    private(set) var lines: ArraySlice<Substring>

    init(_ body: Data) throws {
        guard let text = String(data: body, encoding: .utf8), text.utf8.elementsEqual(body),
              text.last == "\n" else { throw DuskError.incompatible }
        lines = text.dropLast().split(separator: "\n", omittingEmptySubsequences: false)[...]
    }

    mutating func fields(_ labels: [String]) throws -> [String] {
        guard let line = lines.popFirst() else { throw DuskError.incompatible }
        let fields = line.components(separatedBy: " | ")
        guard fields.count == labels.count else { throw DuskError.incompatible }
        return try zip(fields, labels).map { field, label in
            guard !label.isEmpty else { return field }
            let prefix = label + " "
            guard field.utf8.starts(with: prefix.utf8) else { throw DuskError.incompatible }
            return String(decoding: field.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        }
    }

    mutating func check(_ expected: (String, String)...) throws {
        let actual = try fields(expected.map(\.0))
        guard actual.elementsEqual(expected.map(\.1), by: sameBytes) else { throw DuskError.incompatible }
    }
}
