import DuskInterface
import Foundation

struct SelectionScope: Codable, Equatable, Sendable {
    let project: String
    let candidates: [Candidate]
    let exclusions: [String]

    var excludedNumbers: Set<Int> { Set(exclusions.compactMap { try? GitHubItem($0).number }) }

    /// A declared exclusion can be checked before any remote read. An indirect exclusion
    /// also needs the verified issue and PR numbers from the current observation.
    func candidatesForDiscovery(in facts: Records) -> [Candidate] {
        let excluded = excludedNumbers
        return candidates.filter {
            $0.numbers.isDisjoint(with: excluded) && !facts.restricted($0, project: project)
        }
    }

    func equivalent(to other: Self, observed: [Observed] = []) -> Bool {
        guard project == other.project, excludedNumbers == other.excludedNumbers,
              candidates.count == other.candidates.count else { return false }
        // The explicit order and priority fields determine ranking, not JSON array order.
        var unmatched = other.candidates
        for candidate in candidates {
            guard let index = unmatched.firstIndex(where: {
                candidate.matchesDesignation(of: $0, observed: observed) && $0.priority == candidate.priority
                    && $0.order == candidate.order && $0.requirements == candidate.requirements
            }) else { return false }
            unmatched.remove(at: index)
        }
        return true
    }
}

struct AdmissionScope: Codable, Equatable, Sendable {
    let selection: UUID
    let revision: Int
    let head: String
    let agreement: Agreement
}

struct AssignmentScope: Codable, Equatable, Sendable {
    enum Responsibility: String, Codable, Sendable { case readOnlyReview, controlledAppend }
    let task: UUID
    let revision: Int
    let head: String
    let recipient: RoleBinding
    let responsibility: Responsibility
    let evidence: [String]
    var scratch: ScratchScope?

    func sameEffect(as other: Self) -> Bool {
        task == other.task && head == other.head && recipient == other.recipient
            && responsibility == other.responsibility && evidence == other.evidence && scratch == other.scratch
    }
}

/// A disposable receiver maps these identities to its own private directory.
/// No assignment carries a caller-selected file name or grants access to the checkout.
struct ScratchScope: Codable, Equatable, Sendable {
    let run: UUID
    let resource: UUID
    let maximumBytes: Int
}

enum Scope: Codable, Equatable, Sendable {
    case selection(SelectionScope)
    case admission(AdmissionScope)
    case assignment(AssignmentScope)
}

struct Grant: Codable, Equatable, Sendable {
    let id: UUID
    let project: String
    let issuer: String
    let issuedAt: Int64
    let expected: Preconditions
    let validUntil: Int64
    let useLimit: Int
    let scope: Scope
    var revokedAt: Int64?

    /// Every request has to fit this grant by itself. A matching role in another grant cannot
    /// repair a missing target, scope, validity interval or remaining use here.
    func covers(_ required: Scope, project: String, at time: Int64, in facts: Records) -> Bool {
        self.project == project && scope == required && holds(at: time, in: facts).isEmpty
    }

    func remaining(in facts: Records) -> Int {
        max(0, useLimit - facts.uses.lazy.filter { $0.grant == id }.count)
    }

    /// These conditions govern a new use. An existing intent retains its recorded use
    /// and has a separate gate, so spending a one-shot permission does not invalidate it.
    func holds(at time: Int64, in facts: Records) -> [String] {
        var reasons: [String] = []
        if issuer != facts.owner || expected.history != facts.history { reasons.append("Wrong Owner or history") }
        if expected.settings != facts.settingsRevision { reasons.append("Settings changed") }
        if issuedAt > time || time >= validUntil { reasons.append("Outside validity interval") }
        if revokedAt != nil { reasons.append("Revoked") }
        if remaining(in: facts) == 0 { reasons.append("No uses left") }
        if facts.paused { reasons.append("Portfolio paused") }
        if facts.isRestricted(scope, project: project) { reasons.append("Scope restricted") }
        return reasons
    }
}

struct GrantUse: Codable, Equatable, Sendable {
    let grant: UUID
    let operation: UUID
    let at: Int64
}

struct Intent: Codable, Equatable, Sendable {
    let operation: UUID
    let permission: UUID
    let scope: AssignmentScope
    let target: Target
    let agreementRevision: Int
    let preparedAt: Int64
    // This is the immutable disposition at preparation. Attempts have their own delivery evidence.
    let delivery: Delivery
    enum Delivery: String, Codable, Sendable { case unsent }
}

extension Candidate {
    /// The requested candidate is always resolved first. A bare alternative inherits that
    /// constraint, but a typed alternative must match the kind observed for a bare request.
    func matchesDesignation(of requested: Candidate, observed: [Observed]) -> Bool {
        guard let proposed = try? GitHubItem(item), let named = try? GitHubItem(requested.item),
              proposed.key == named.key else { return false }
        switch (pullRequest, requested.pullRequest) {
        case (let lhs?, let rhs?):
            // Validation fixes the two positions as issue, then pull request.
            guard let left = try? GitHubItem(lhs), let right = try? GitHubItem(rhs) else { return false }
            return left.key == right.key
        case (nil, nil):
            guard let kind = proposed.kind else { return true }
            if let explicit = named.kind { return explicit == kind }
            guard let value = observed.first(where: { $0.candidate == requested })?.value else { return false }
            return kind == .pull ? value.target.number == named.number : value.issue?.number == named.number
        default: return false
        }
    }

    var numbers: Set<Int> {
        Set([item, pullRequest].compactMap { value in
            guard let value else { return nil }
            return try? GitHubItem(value).number
        })
    }
}

extension ReviewObservation {
    var numbers: Set<Int> { Set([target.number, issue?.number].compactMap { $0 }) }
}

extension Records {
    /// Scope selection holds by GitHub object, then expand the candidate with identities
    /// verified on this observation. A reference to an issue alone cannot prove a PR alias.
    func restricted(_ candidate: Candidate, observed: ReviewObservation? = nil, project: String) -> Bool {
        var numbers = candidate.numbers
        if let observed {
            numbers.insert(observed.target.number)
            if let issue = observed.issue { numbers.insert(issue.number) }
        }
        for selection in selections where selection.project == project {
            let aliases = selection.candidate.numbers.union(selection.observation.numbers)
            if !numbers.isDisjoint(with: aliases) { numbers.formUnion(aliases) }
        }
        return grants.contains { grant in
            guard grant.project == project, grant.revokedAt != nil,
                  case .selection(let old) = grant.scope else { return false }
            // Revoking a delegation cannot extend it to work it explicitly excluded.
            // If an unobserved alias may itself be excluded, resolve it before deciding.
            if observed == nil && !old.exclusions.isEmpty { return false }
            return numbers.isDisjoint(with: old.excludedNumbers)
                && old.candidates.contains { !numbers.isDisjoint(with: $0.numbers) }
        }
    }

    /// Revocation is stronger than exhaustion. It holds the affected action even when another
    /// permission would independently cover it. Pausing never revokes an existing grant.
    func isRestricted(_ scope: Scope, project: String) -> Bool {
        if case .selection(let selection) = scope {
            return selection.candidatesForDiscovery(in: self).isEmpty
        }
        return grants.contains { grant in
            guard grant.project == project, grant.revokedAt != nil else { return false }
            switch (grant.scope, scope) {
            case (.assignment(let old), .assignment(let new)): return old.task == new.task
            case (.admission(let old), .admission(let new)): return old.selection == new.selection
            default: return false
            }
        }
    }

    /// Single-use instructions name a specific decision. Equivalent reusable delegations at
    /// the same project scope use the stable grant ID. Neither can replace a stale request.
    func selectionPermission(
        _ requested: UUID, project: String, at time: Int64, observed: [Observed] = []
    ) throws -> Grant {
        let named = try permission(requested, project: project, at: time)
        guard case .selection(let scope) = named.scope else { throw DuskError.authority }
        if named.useLimit == 1 { return named }
        let matches = grants.filter { other in
            guard other.useLimit > 1, case .selection(let alternative) = other.scope,
                  alternative.equivalent(to: scope, observed: observed) else { return false }
            return other.covers(other.scope, project: project, at: time, in: self)
        }
        return matches.min { $0.id.uuidString < $1.id.uuidString } ?? named
    }

    func permission(_ id: UUID, project: String, at time: Int64) throws -> Grant {
        guard let grant = grants.first(where: { $0.id == id }),
              grant.covers(grant.scope, project: project, at: time, in: self)
        else { throw DuskError.authority }
        return grant
    }

    func binding(_ intent: Intent) -> Grant? {
        let permission = dispatch.renewals.last { $0.operation == intent.operation }?.grant ?? intent.permission
        return grants.first { $0.id == permission }
    }

    func assignmentGate(_ task: ReviewTask, selection: Selection, at time: Int64) -> Check {
        let operation = currentIntent(for: task.id)
        let grant = operation.flatMap(binding)
        let evidence: String
        if paused {
            evidence = "The portfolio is paused."
        } else if !selection.ready || task.needsAssessment(selection) {
            evidence = "Reconcile the selection, its prerequisites or the linked issue."
        } else if let operation, dispatch.stopped.contains(operation.operation) {
            evidence = "The operation was stopped."
        } else if let operation, let grant, case .assignment(let bound) = grant.scope {
            let valid = bound.sameEffect(as: operation.scope) && bound.revision <= task.revision
                && grant.issuer == owner && grant.revokedAt == nil && grant.issuedAt <= time && time < grant.validUntil
                && grant.expected.history == history && grant.project == selection.project
                // An assessment can change the task revision without changing the requested work.
                // Preserve the original grant and use only for the same agreement and effect.
                && operation.scope.revision <= task.revision && operation.agreementRevision == task.agreementRevision
                && operation.scope.recipient == task.agreement.responsible
                && operation.scope.evidence == task.agreement.evidence
                && operation.scope.head == task.target.head.commit
                && operation.target == task.target && !isRestricted(grant.scope, project: selection.project)
                && uses.filter { $0.grant == grant.id }.count == 1
                && uses.contains { $0.operation == operation.operation && $0.grant == grant.id }
            if valid {
                if !dispatch.provenUnsent(operation.operation) {
                    return Check(
                        requirement: "Assignment permission", result: "Recorded assignment", verified: true,
                        evidence: grant.id.uuidString, next: "Inspect the operation for dispatch and outcome evidence.")
                }
                return Check(
                    requirement: "Assignment permission", result: "Authorized intent, unsent",
                    verified: true, evidence: grant.id.uuidString,
                    next: "Recheck current authority at dispatch. No worker has been started.")
            }
            evidence = "The recorded intent needs revalidation. Its original permission is retained."
        } else {
            evidence = "Missing assignment grant."
        }
        return Check(
            requirement: "Assignment permission", result: "Held", verified: false,
            evidence: evidence, next: "Inspect authority and resolve the affected gate.")
    }
}
