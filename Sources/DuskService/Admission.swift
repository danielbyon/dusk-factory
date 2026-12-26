import DuskInterface
import Foundation

/// All decisions below are synchronous. The effect supplies observations, clock samples and
/// identities. A proposal cannot publish a task or authorize an external effect.
extension Prepared {
    func decide() -> Proposal {
        var proposal = Proposal(input: self, message: "")
        do {
            try current.validate(instruction.change)
            if let rejection = findings.rejection { throw rejection }
            try proposal.apply(instruction.change)
        } catch {
            // Discovery may have established a new hold even when the requested increase in
            // permission is refused. Keep that evidence. No grant or use is staged before validation.
            proposal.refusal = error as? DuskError ?? .invalidInput
        }
        return proposal
    }
}

private extension Proposal {
    var facts: Records { input.current }

    mutating func apply(_ change: Change) throws {
        switch change {
        case .register(let registration):
            if let gap = input.findings.gap { throw gap }
            let observed = input.findings.projects
            guard !observed.isEmpty, observed.count == registration.settings.projects.count,
                  Set(observed.map(\.id)).count == observed.count,
                  Set(observed.map(\.repository.id)).count == observed.count,
                  Set(observed.map(\.checkout.root)).count == observed.count
            else { throw DuskError.identity }
            for existing in facts.projects {
                guard ![existing.checkout.root, existing.checkout.gitDirectory, existing.checkout.commonDirectory]
                    .contains(where: { registration.path.hasPrefix($0 + "/") }) else { throw DuskError.unsafePath }
                guard let new = observed.first(where: { $0.id == existing.id }),
                      new.repository == existing.repository, new.primaryBranch == existing.primaryBranch,
                      new.checkout == existing.checkout, new.account == existing.account
                else { throw DuskError.identity }
            }
            settings = registration.settings
            projects = observed
            message = "Applied settings. Registration confers no task permission."
        case .authorizeSelection(let request):
            let scope = request.scope
            let project = try facts.project(scope.project)
            guard (1...32).contains(scope.candidates.count), request.useLimit <= scope.candidates.count,
                  scope.exclusions.allSatisfy(\.isMeaningful) else { throw DuskError.invalidInput }
            for excluded in scope.exclusions { _ = try GitHubItem(excluded, repository: project.repository.name) }
            for candidate in scope.candidates {
                try GitHubItem.validate(candidate, repository: project.repository.name)
            }
            try grant(request, project: project.id, scope: .selection(scope))
        case .select(let order):
            try select(order)
        case .authorizeAdmission(let request):
            let scope = request.scope
            let choice = try reconcile(scope.selection)
            guard choice.revision == scope.revision, scope.head == choice.target.head.commit,
                  task == nil else { throw DuskError.stale }
            try scope.agreement.validate()
            guard request.useLimit == 1 else { throw DuskError.invalidInput }
            try grant(request, project: choice.project, scope: .admission(scope))
        case .admit(let command):
            try admit(command)
        case .authorizeAssignment(let request):
            try assign(request)
        case .refresh(let refresh):
            let refreshed = try reconcile(refresh.selection)
            message = refreshed.ready ? "Observed the selected target." : "Selection pending prerequisites."
            reference = refreshed.id.uuidString
        case .recordAssessment(let decision):
            try assess(decision.record)
        case .revoke(let command):
            guard var grant = facts.grants.first(where: { $0.id == command.grant }),
                  grant.revokedAt == nil else { throw DuskError.notFound }
            grant.revokedAt = input.time
            permission = grant
            message = "Permission revoked. Its scope remains restricted."
            reference = grant.id.uuidString
        case .pause:
            paused = true
            message = "Portfolio paused."
        case .resume:
            for choice in facts.selections {
                var state = previous(choice)
                let result = input.findings.observed.first { $0.selection == choice.id }
                update(&state, from: result, gap: input.findings.gaps[choice.id])
                rechecked.append(state)
            }
            paused = false
            message = "Portfolio pause lifted. All other restrictions remain."
        }
    }

    mutating func grant<T>(_ request: Permission<T>, project: String, scope: Scope) throws {
        guard request.useLimit > 0, request.validUntil > input.time,
              !facts.isRestricted(scope, project: project) else { throw DuskError.authority }
        permission = Grant(
            id: input.newID, project: project, issuer: input.instruction.caller, issuedAt: input.time,
            expected: request.expected, validUntil: request.validUntil, useLimit: request.useLimit,
            scope: scope)
        reference = input.newID.uuidString
        message = "Permission recorded."
    }

    mutating func select(_ order: Choice) throws {
        reconcileExisting(in: order.project)
        if let gap = input.findings.gap { throw gap }
        let project = try facts.project(order.project)
        let candidates: [Observed]
        var attributed: UUID?
        if let id = order.grant {
            let permission = try facts.permission(id, project: order.project, at: input.time)
            guard case .selection(let scope) = permission.scope,
                  order.candidate == nil, scope.project == order.project,
                  input.findings.observed.map(\.candidate) == scope.candidatesForDiscovery(in: facts)
            else { throw DuskError.authority }
            attributed = try facts.selectionPermission(
                id, project: order.project, at: input.time, observed: input.findings.observed).id
            let excluded = scope.excludedNumbers
            candidates = input.findings.observed.filter { item in
                let value = item.value
                return value.ready && value.target.state == .open
                    && !facts.restricted(item.candidate, observed: value, project: project.id)
                    && !excluded.contains(value.target.number)
                    && !(value.issue.map { excluded.contains($0.number) } ?? false)
                    && matches(value.target, in: order.project).isEmpty
            }.sorted { lhs, rhs in
                let a = lhs.candidate, b = rhs.candidate
                if (a.order ?? .max) != (b.order ?? .max) { return (a.order ?? .max) < (b.order ?? .max) }
                if (a.priority ?? 0) != (b.priority ?? 0) { return (a.priority ?? 0) > (b.priority ?? 0) }
                if lhs.value.created != rhs.value.created { return lhs.value.created < rhs.value.created }
                return lhs.value.target.pullID < rhs.value.target.pullID
            }
        } else {
            guard let direct = order.candidate, input.findings.observed.count == 1,
                  input.findings.observed.first?.candidate == direct else { throw DuskError.invalidInput }
            candidates = input.findings.observed
        }
        guard let best = candidates.first else { throw DuskError.held }
        try validateTarget(best.value, project: project)
        let existing = matches(best.value.target, in: order.project)
        if let prior = existing.first {
            guard existing.count == 1, prior.target == best.value.target,
                  prior.candidate.requirements == best.candidate.requirements else { throw DuskError.identity }
            if let gap = rechecked.first(where: { $0.selection.id == prior.id })?.selection.gap { throw gap }
            message = "Already selected. The original identity is unchanged."
            reference = prior.id.uuidString
            return
        }
        let id = input.newID
        selection = Selection(
            id: id, project: project.id, grant: attributed, target: best.value.target, selectedAt: input.time,
            candidate: best.candidate, revision: 1, observation: best.value)
        if let permission = attributed {
            use = GrantUse(grant: permission, operation: id, at: input.time)
        }
        reference = id.uuidString
        message = best.value.ready ? "Selection recorded." : "Selection pending prerequisites."
    }

    func matches(_ target: Target, in project: String) -> [Selection] {
        facts.selections.filter { prior in
            prior.project == project && !Set(prior.target.aliases).isDisjoint(with: target.aliases)
        }
    }

    func validateTarget(_ value: ReviewObservation, project: Project) throws {
        let target = value.target
        guard target.repository == project.repository.id, target.base.repository == target.repository,
              target.checkout == project.checkout, target.head.commit == project.checkout.commit,
              target.head.tree == project.checkout.tree, target.issueID == value.issue?.id,
              value.prerequisites.count <= Requirement.limit,
              target.number > 0, target.pullID.isMeaningful else { throw DuskError.identity }
    }

    mutating func admit(_ command: Admission) throws {
        let choice = try reconcile(command.selection)
        if let task {
            guard task.admissionGrant == command.grant else { throw DuskError.conflict }
            message = "Already admitted."
            reference = task.id.uuidString
            return
        }
        guard !facts.paused, choice.ready else { throw DuskError.held }
        let permit = try facts.permission(command.grant, project: choice.project, at: input.time)
        guard case .admission(let scope) = permit.scope, scope.selection == choice.id,
              scope.head == choice.target.head.commit else { throw DuskError.authority }
        guard command.revision == choice.revision, scope.revision == choice.revision else { throw DuskError.stale }
        try scope.agreement.validate()
        let accepted = ReviewTask(
            id: input.newID, selection: choice.id, target: choice.target, agreement: scope.agreement,
            agreementRevision: 1, prerequisites: choice.observation.prerequisites,
            settingsRevision: facts.settingsRevision, effectiveSettings: try facts.project(choice.project),
            admissionGrant: permit.id, acceptedAt: input.time, revision: 1,
            baseline: choice.observation.issue.map {
                AssessmentBaseline(issue: $0, revision: 1, assessedAt: input.time)
            })
        task = accepted
        use = GrantUse(grant: permit.id, operation: accepted.id, at: input.time)
        obligations = [Obligation(
            task: accepted.id, kind: .review, trigger: "Accepted read-only review", scope: choice.target,
            dependencies: accepted.prerequisites.map(\.requirement) + ["Separate assignment permission"],
            responsible: accepted.agreement.responsible, evidence: accepted.agreement.evidence,
            gatedAction: "Settle review", nextCheck: "Inspect permission and verify the review evidence.",
            disposition: .required)]
        reference = accepted.id.uuidString
        message = "Review admitted. Assignment requires separate permission."
    }

    mutating func assign(_ request: Permission<AssignmentScope>) throws {
        let scope = request.scope
        let choice = try reconcile(facts.task(scope.task).selection)
        guard let task, task.id == scope.task, task.revision == scope.revision else { throw DuskError.stale }
        guard choice.ready, !task.needsAssessment(choice), !facts.paused,
              facts.obligations.contains(where: {
                  $0.task == task.id && $0.kind == .review && $0.disposition == .required
              }), !facts.intents.contains(where: { $0.scope.task == task.id })
        else { throw DuskError.held }
        guard request.useLimit == 1, scope.head == task.target.head.commit,
              scope.recipient == task.agreement.responsible, scope.evidence == task.agreement.evidence
        else { throw DuskError.authority }
        try grant(request, project: choice.project, scope: .assignment(scope))
        use = GrantUse(grant: input.newID, operation: input.operation, at: input.time)
        intent = Intent(
            operation: input.operation, permission: input.newID, scope: scope, target: task.target,
            agreementRevision: task.agreementRevision, preparedAt: input.time, delivery: .unsent)
        reference = input.operation.uuidString
        message = "Assignment authorized and recorded. No worker was started."
    }
}

// Reassess outstanding work even when it has never produced an outbox entry.
private extension Proposal {
    func previous(_ choice: Selection) -> Reconciled {
        Reconciled(selection: choice, task: facts.tasks.first { $0.selection == choice.id })
    }

    /// Account for a read before ranking or discarding its candidate. A conflicting alias
    /// may supply a new issue fingerprint, but cannot replace the original prerequisites.
    mutating func reconcileExisting(in project: String) {
        let findings = input.findings
        for choice in facts.selections where choice.project == project {
            let known = choice.observation.numbers.union(choice.candidate.numbers)
            var state = previous(choice)
            var seen = false
            for result in findings.observed {
                guard !known.isDisjoint(with: result.candidate.numbers)
                        || !Set(choice.target.aliases).isDisjoint(with: result.value.target.aliases) else { continue }
                let conflicting = seen && state.selection.observation != result.value
                let hold = conflicting ? DuskError.observation : (seen ? state.selection.gap : nil)
                update(&state, from: result, gap: hold)
                seen = true
            }
            if let failed = findings.failedCandidate, !known.isDisjoint(with: failed.numbers) {
                update(&state, from: nil, gap: findings.gap)
                seen = true
            }
            if seen { rechecked.append(state) }
        }
    }

    mutating func reconcile(_ id: UUID) throws -> Selection {
        var state = try previous(facts.selection(id))
        update(&state, from: input.findings.observed.first, gap: input.findings.gap)
        selection = state.selection
        task = state.task
        if let required = state.reassessment { obligations = [required] }
        if let gap = state.selection.gap { throw gap }
        return state.selection
    }

    func update(_ state: inout Reconciled, from result: Observed?, gap: DuskError?) {
        let prior = state.selection
        let old = prior.observation
        var choice = prior
        do {
            guard let result else { throw gap ?? DuskError.observation }
            try validateTarget(result.value, project: facts.project(choice.project))
            guard result.value.target == choice.target else { throw DuskError.identity }
            if case .refresh = input.instruction.change { choice.candidate = result.candidate }
            guard choice.candidate.requirements == result.candidate.requirements else { throw DuskError.identity }
            let pending = old.prerequisites.filter { !$0.verified }.map(\.requirement)
            guard Set(pending).isSubset(of: result.value.prerequisites.map(\.requirement))
            else { throw DuskError.observation }
            choice.gap = gap
            choice.observation = result.value
        } catch {
            choice = prior
            choice.gap = error as? DuskError ?? .observation
            if let value = result?.value, value.target.repository == prior.target.repository,
               let issue = value.issue, issue.id == old.issue?.id, issue.number == old.issue?.number {
                choice.observation = ReviewObservation(target: old.target, created: old.created,
                                                       issue: issue, prerequisites: old.prerequisites)
            }
        }
        if choice != prior { choice.revision += 1 }
        state.selection = choice
        guard var active = state.task else { return }
        if old.issue != choice.observation.issue {
            active.revision += 1
            active.baseline?.changes += 1
            active.baseline?.lastChangeAt = input.time
            state.task = active
        }
        if active.needsAssessment(choice) {
            state.reassessment = assessmentObligation(active, selection: choice)
        }
    }

    func assessmentObligation(_ task: ReviewTask, selection: Selection) -> Obligation {
        let pending = task.needsAssessment(selection)
        return Obligation(
            task: task.id, kind: .reassessment, trigger: "Linked issue fingerprint changed",
            scope: task.target, dependencies: ["Current issue and agreement revisions"],
            responsible: task.agreement.responsible, evidence: ["Attributable assessment of the current digest"],
            gatedAction: "Rely on the changed issue",
            nextCheck: pending ? "Record an assessment or reconcile the material change." : "Check the next issue read.",
            disposition: pending ? .required : .verified)
    }

    mutating func assess(_ record: Assessment) throws {
        let choice = try reconcile(facts.task(record.task).selection)
        guard var active = task, var baseline = active.baseline, record.issue == choice.observation.issue,
              baseline.pendingChanges, active.revision == record.revision,
              active.agreementRevision == record.agreementRevision, !baseline.materialHold,
              record.assessedAt >= baseline.assessedAt, record.assessedAt <= input.time,
              let changed = baseline.lastChangeAt, record.assessedAt >= changed
        else { throw DuskError.stale }
        guard let checked = input.findings.assessment, checked.record == record,
              checked.verification != nil, checked.submittedBy == input.instruction.caller,
              record.author == active.agreement.responsible, record.assessmentReference.isMeaningful,
              record.assessmentReference != record.author.roleReference, record.rationale.isMeaningful,
              record.finding != .material || record.affected.contains(.review)
        else { throw DuskError.unauthorized }
        baseline.issue = record.issue
        baseline.assessedChanges = baseline.changes
        baseline.assessedAt = record.assessedAt
        baseline.revision += 1
        baseline.materialHold = record.finding == .material
        active.baseline = baseline
        active.revision += 1
        task = active
        assessment = checked
        obligations = [assessmentObligation(active, selection: choice)]
        message = baseline.materialHold ? "Material change held for reconciliation." : "Assessment recorded."
        reference = active.id.uuidString
    }
}
