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
        proposal.reconcileRelatedIssues()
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
        case .replaceAssignment(let replacement):
            try assign(replacement.permission, replacing: replacement.predecessor)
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
        case .stop(let order):
            guard facts.intents.contains(where: { $0.operation == order.operation }) else { throw DuskError.notFound }
            if let id = order.attempt, facts.dispatch.latest(order.operation)?.id != id { throw DuskError.stale }
            stop = order
            reference = order.operation.uuidString
            message = "Operation held. Inspect delivery and writer clearance separately."
        case .authorizeRetry(let permit):
            guard facts.dispatch.permitsRetry(permit, at: input.time),
                  facts.dispatchAllowed(permit.operation, at: input.time)
            else { throw DuskError.held }
            retry = permit
            reference = permit.operation.uuidString
            message = "One new attempt authorized. The earlier effect is uncertain and may be duplicated."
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
        permission = try proposedGrant(request, project: project, scope: scope)
        reference = input.newID.uuidString
        message = "Permission recorded."
    }

    private func proposedGrant<T>(_ request: Permission<T>, project: String, scope: Scope) throws -> Grant {
        guard request.useLimit > 0, request.validUntil > input.time,
              !facts.isRestricted(scope, project: project) else { throw DuskError.authority }
        return Grant(
            id: input.newID, project: project, issuer: input.instruction.caller, issuedAt: input.time,
            expected: request.expected, validUntil: request.validUntil, useLimit: request.useLimit, scope: scope)
    }

    /// Check the exact receiver request before this assignment can create an intent.
    private func validateStartEnvelope(
        intent: Intent, grant: Grant, scope: AssignmentScope, choice: Selection, task: ReviewTask
    ) throws {
        let order = facts.startOrder(
            for: intent, grant: grant, scope: scope, choice: choice, task: task,
            attempt: input.newID, authorityRevision: facts.authorityRevision + 1)
        let request = try ReceiverRequest(.start, for: order)
        guard try Wire.encode(request).count <= Wire.inputLimit else { throw DuskError.startEnvelopeTooLarge }
    }

    // An expired request or an interrupted final lookup can still leave two
    // completed reads that disagree. Compare them before deciding who can win.
    mutating func consistentCandidates() -> [Observed] {
        let observations = input.findings.observed
        return observations.filter { item in
            guard item.value.ready, item.value.target.state == .open else { return false }
            return !observations.contains { peer in
                item.contradicts(peer, comparedListings: {
                    comparedListings.insert(item.position)
                    comparedListings.insert(peer.position)
                }, record: { disputes.append($0) })
            }
        }
    }

    mutating func select(_ order: Choice) throws {
        reconcileExisting(in: order.project)
        let consistent = order.grant == nil ? [] : consistentCandidates()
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
            candidates = consistent.filter { item in
                let value = item.value
                return !facts.restricted(item.candidate, observed: value, project: project.id)
                    && !excluded.contains(value.target.number)
                    && !(value.issue.map { excluded.contains($0.number) } ?? false)
                    && matches(value, in: order.project).isEmpty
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
        let existing = matches(best.value, in: order.project)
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
            candidate: best.candidate, revision: 1, observation: best.value,
            gap: best.deliveryConflict(in: best.value) != nil ? .identity : nil)
        if let permission = attributed {
            use = GrantUse(grant: permission, operation: id, at: input.time)
        }
        reference = id.uuidString
        message = best.value.ready ? "Selection recorded." : "Selection pending prerequisites."
    }

    func matches(_ value: ReviewObservation, in project: String) -> [Selection] {
        facts.selections.filter { $0.project == project && $0.observation.overlaps(value) }
    }

    func validateTarget(_ value: ReviewObservation, project: Project) throws {
        let target = value.target
        guard target.repository == project.repository.id, target.base.repository == target.repository,
              target.checkout == project.checkout, target.head.commit == project.checkout.commit,
              target.head.tree == project.checkout.tree, target.issueID == value.issue?.id,
              value.prerequisites.count <= Requirement.limit, !value.hasConflictingDeliveries,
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
                AssessmentBaseline(issue: $0, revision: 1, assessedAt: input.time,
                                   issueReadOrder: input.findings.observed.first?.progress.issueReadOrder)
            })
        task = accepted
        confirmations[choice.id, default: .init()].assessment = accepted.baseline?.issueReadOrder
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

    mutating func assign(_ request: Permission<AssignmentScope>, replacing predecessor: UUID? = nil) throws {
        let scope = request.scope
        let choice = try reconcile(facts.task(scope.task).selection)
        guard let task, task.id == scope.task, task.revision == scope.revision else { throw DuskError.stale }
        guard choice.ready, !task.needsAssessment(choice), !facts.paused,
              facts.obligations.contains(where: {
                  $0.task == task.id && $0.kind == .review && $0.disposition == .required
              })
        else { throw DuskError.held }
        guard request.useLimit == 1, scope.head == task.target.head.commit,
              scope.recipient == task.agreement.responsible, scope.evidence == task.agreement.evidence
        else { throw DuskError.authority }
        switch scope.responsibility {
        case .readOnlyReview:
            guard scope.scratch == nil else { throw DuskError.authority }
        case .controlledAppend:
            guard let scratch = scope.scratch, scratch == input.permittedScratch,
                  (1...1024).contains(scratch.maximumBytes) else { throw DuskError.authority }
        }
        if let predecessor {
            // The Owner must name the exact pending effect. Replacing it cannot
            // change the review target, escalate its privileges or bypass a hold.
            guard let prior = facts.currentIntent(for: task.id), prior.operation == predecessor,
                  prior.target == task.target, prior.scope.responsibility == scope.responsibility,
                  !prior.scope.sameEffect(as: scope) || prior.agreementRevision != task.agreementRevision,
                  facts.binding(prior)?.revokedAt == nil, facts.dispatch.provenUnsent(predecessor),
                  !facts.dispatch.stopped.contains(predecessor) else { throw DuskError.held }
        } else if let original = facts.currentIntent(for: task.id) {
            let id = original.operation
            guard let prior = facts.binding(original), prior.validUntil <= input.time, prior.revokedAt == nil,
                  case .assignment(let bound) = prior.scope, bound.sameEffect(as: scope),
                  original.scope.sameEffect(as: scope), original.target == task.target,
                  original.agreementRevision == task.agreementRevision, facts.dispatch.provenUnsent(id),
                  !facts.dispatch.stopped.contains(id) else { throw DuskError.held }
            let permission = try proposedGrant(request, project: choice.project, scope: .assignment(scope))
            try validateStartEnvelope(intent: original, grant: permission, scope: scope, choice: choice, task: task)
            try grant(request, project: choice.project, scope: .assignment(scope))
            use = GrantUse(grant: input.newID, operation: id, at: input.time)
            reference = id.uuidString
            message = "Assignment authorized and recorded. No worker was started."
            return
        }
        let proposed = Intent(
            operation: input.operation, permission: input.newID, scope: scope, target: task.target,
            agreementRevision: task.agreementRevision, preparedAt: input.time, delivery: .unsent)
        let permission = try proposedGrant(request, project: choice.project, scope: .assignment(scope))
        try validateStartEnvelope(intent: proposed, grant: permission, scope: scope, choice: choice, task: task)
        try grant(request, project: choice.project, scope: .assignment(scope))
        replaces = predecessor
        use = GrantUse(grant: input.newID, operation: input.operation, at: input.time)
        intent = proposed
        reference = input.operation.uuidString
        message = "Assignment authorized and recorded. No worker was started."
    }
}

private extension Check {
    /// An interrupted read can fill an identity. It cannot supply a verified
    /// head or turn a pending check into a passed check.
    mutating func bind(issue id: String?, delivery reference: Delivery?) throws {
        if let id {
            guard issueID == nil || issueID == id else { throw DuskError.identity }
            issueID = id
        }
        guard let reference else { return }
        if let current = delivery {
            guard current.item == reference.item, !current.conflicts(with: reference)
            else { throw DuskError.identity }
            if current.head != nil { return }
        }
        delivery = reference
    }
}

private extension Selection {
    /// Retain independently identified dependencies even when another check failed.
    /// Only a native listing can add a requirement to the original selection.
    mutating func retain(_ read: ObservationProgress, allowNomination: Bool) {
        if read.sameIssue(as: self) {
            observation.issue = read.issue
            retainListedBlockers(read.blockers)
        }
        guard read.samePull(as: self) else { return }
        for index in observation.prerequisites.indices {
            let key = observation.prerequisites[index].requirement
            guard let identity = read.dependencies[key] else { continue }
            do {
                try observation.prerequisites[index].bind(
                    issue: identity.issueID, delivery: allowNomination ? identity.delivery : nil)
            } catch {
                if gap != .prerequisiteLimit { gap = .identity }
            }
        }
    }

    /// A stale read can establish the identity of an existing dependency or
    /// a delivery explicitly nominated for it. It cannot prove the result.
    mutating func retainIdentities(from observed: ReviewObservation, supplied: [Requirement]) {
        for index in observation.prerequisites.indices where !observation.prerequisites[index].verified {
            let key = observation.prerequisites[index].requirement
            guard let check = observed.prerequisites.first(where: { $0.requirement == key }),
                  check.verified, let issue = check.issueID else { continue }
            var nomination: Check.Delivery?
            if let delivery = check.delivery, (candidate.requirements + supplied).contains(where: {
                guard let item = $0.delivery else { return false }
                return (try? GitHubItem($0.issue).key) == key && (try? GitHubItem(item).key) == delivery.item
            }) {
                nomination = .init(item: delivery.item, id: delivery.id, head: nil)
            }
            do {
                try observation.prerequisites[index].bind(issue: issue, delivery: nomination)
            } catch {
                if gap != .prerequisiteLimit { gap = .identity }
            }
        }
    }

    mutating func retainListedBlockers(_ blockers: [String: String]) {
        let pending = blockers.sorted { $0.key < $1.key }.map { key, id in
            Check.pendingDelivery(key, issueID: id, reason: "Listed blocker needs delivery evidence.")
        }
        retainBlockers(pending)
    }

    mutating func retainBlockers(_ pending: [Check]) {
        for check in pending where !check.verified {
            guard check.issueID != nil else { continue }
            if let index = observation.prerequisites.firstIndex(where: { $0.requirement == check.requirement }) {
                do {
                    try observation.prerequisites[index].bind(issue: check.issueID, delivery: check.delivery)
                } catch {
                    if gap != .prerequisiteLimit { gap = .identity }
                }
                continue
            }
            guard check.outcome == .mergedDelivery else { continue }
            guard observation.prerequisites.count < Requirement.limit else {
                gap = .prerequisiteLimit
                continue
            }
            observation.prerequisites.append(check)
        }
    }
}

private extension ReviewObservation {
    var hasConflictingDeliveries: Bool {
        let deliveries = prerequisites.compactMap(\.delivery)
        return deliveries.contains { delivery in deliveries.contains(where: delivery.conflicts) }
    }

    /// The listing, issue details and delivery must still describe the same objects.
    /// If a delivery becomes temporarily unverifiable, keep its reference for the next read.
    mutating func reconcilePrerequisites(with previous: Self) throws {
        for old in previous.prerequisites {
            guard let index = prerequisites.firstIndex(where: { $0.requirement == old.requirement })
            else { throw DuskError.observation }
            let check = prerequisites[index]
            guard old.issueID == nil || check.issueID != nil || !check.verified else { throw DuskError.identity }
            // A pinned head means a delivery passed before. Without its merge
            // we cannot tell whether a new result is the same delivery.
            if check.verified, old.delivery?.head != nil, old.delivery?.merge == nil { throw DuskError.identity }
            try prerequisites[index].bind(issue: old.issueID, delivery: old.delivery)
            // The decision evidence carries fresh read times. Keep the original
            // proof sample in the selection so a repeat does not change its revision.
            if old.verified && check.verified { prerequisites[index].proofReadOrder = old.proofReadOrder }
        }
    }
}

extension Proposal {
    /// A carried read cannot authorize a request or supply a delivery. Keep
    /// any hold from the fresh attempt when updating the same selection.
    mutating func reconcileRetry(
        _ batch: IssueRead.Batch, for id: UUID, in current: Records, since newer: Evidence.Confirmation?
    ) {
        guard let live = current.selections.first(where: { $0.id == id }), live.target == batch.target,
              let active = current.tasks.first(where: { $0.selection == id }) else { return }
        let index = rechecked.firstIndex { $0.selection.id == id }
        let direct = selection?.id == id
        let updated = direct ? selection : index.map { rechecked[$0].selection }
        var state = Reconciled(selection: updated ?? live)
        _ = reconcileIssueReads(batch.samples, at: batch.time, from: batch.baseline,
                                since: newer, task: active, state: &state)
        guard let edited = state.task else { return }
        if state.selection.revision == live.revision { state.selection.revision += 1 }
        if direct {
            selection = state.selection
            task = edited
            if let required = state.reassessment { obligations = [required] }
        } else if let index {
            rechecked[index] = state
        } else {
            rechecked.append(state)
        }
    }

    private mutating func reconcileIssueReads(
        _ reads: [IssueRead], at time: Int64, from baseline: IssueDigest?, since newer: Evidence.Confirmation?,
        task: ReviewTask?, state: inout Reconciled
    ) -> (changed: Bool, superseded: Bool) {
        let live = state.selection
        var active = task
        var sawChange = false
        var superseded = false
        var previous = baseline?.digest
        var intervening = (newer?.samples ?? [])[...]
        for sample in reads where sample.matches(live) {
            let issue = sample.issue
            let order = sample.order
            // An edit or assessment can change the baseline after the snapshot.
            // A delayed repeat on either side belongs to the same change.
            while let read = intervening.first, read.order < order {
                intervening.removeFirst()
                if let end = read.supersededAt, end < order { continue }
                previous = read.digest
            }
            let transition = issue.digest != previous && issue.digest != intervening.first?.digest
            previous = issue.digest
            superseded = newer?.assessment.map { $0 > order } ?? false
            if issue != baseline || issue != live.observation.issue { sawChange = true }
            guard !superseded, var task = active else { continue }
            let changed = issue != state.selection.observation.issue
            // A later read tells us which fingerprint to display. Only
            // a later assessment can settle the intervening edit.
            let older = newer?.fingerprint.map { $0 > order } ?? false
            if !older { state.selection.observation.issue = issue }
            confirmations[live.id, default: .init()].record(
                sample, supersededAt: older ? newer?.fingerprint : nil)
            // An older repeat leaves the task revision alone. A genuine
            // reversion after an assessment reopens the obligation.
            guard changed && (!older || transition) else { continue }
            recordEdit(&task, order: order, at: time)
            active = task
            state.task = task
            state.reassessment = assessmentObligation(task, selection: state.selection)
        }
        return (sawChange, superseded)
    }

    /// A retry can fail its authority precondition before reading GitHub again.
    /// Refuse the stale decision and keep only attributable changes and holds.
    /// Never transfer permission, proof or an assessment from the old proposal.
    func refusingStaleDecision(
        in current: Records, confirmations: [UUID: Evidence.Confirmation], reason: DuskError = .stale,
        terminal: Bool = false
    ) -> Proposal? {
        // A retry may have failed before reaching an issue it read earlier.
        // A concurrent write cannot turn that rejection into a generic stale reply.
        let retry = !retryReads.isEmpty || priorComparison != nil
        let stopped = retry ? input.findings.rejection ?? input.findings.gap : nil
        var refusal = Proposal(input: input, message: "", refusal: stopped ?? reason)
        var sawChange = false
        var reads = rechecked
        if let selection { reads.append(Reconciled(selection: selection, task: task)) }
        for read in reads {
            let observed = read.selection
            guard let prior = facts.selections.first(where: { $0.id == observed.id }),
                  let live = current.selections.first(where: { $0.id == prior.id }),
                  live.target == observed.target else { continue }
            var state = Reconciled(selection: live)
            let selectionID = prior.id
            let active = current.tasks.first { $0.selection == selectionID }
            let newer = confirmations[selectionID]
            var evidence = input.findings.observed.map(\.progress)
            if let partial = input.findings.interruptedIssues[selectionID] { evidence.append(partial) }
            let issue = refusal.reconcileIssueReads(
                input.findings.issueReads, at: input.time, from: prior.observation.issue,
                since: newer, task: active, state: &state)
            if issue.changed { sawChange = true }
            var superseded = issue.superseded
            // A valid refresh can introduce a nomination without amending the
            // accepted terms. Bind only its object, never its head or proof.
            var supplied: [Requirement] = []
            if case .refresh(let request) = input.instruction.change,
               request.selection == selectionID, request.revision == prior.revision {
                supplied = request.requirements ?? []
            }
            state.selection.retainIdentities(from: observed.observation, supplied: supplied)
            if state.selection != live { sawChange = true }

            let proofs = live.observation.prerequisites.filter(\.verified)
            var checked: Set<String> = []
            for proof in proofs {
                let key = proof.requirement
                for sample in evidence where sample.samePull(as: live) {
                    if sample.dependencies[key] != nil || sample.failedDetails[key] != nil { checked.insert(key) }
                    switch sample.dependencyConflict(with: proof, since: newer?.deliveries) {
                    case .none: continue
                    case .superseded: superseded = true
                    case .unresolved: state.selection.gap = state.selection.gap ?? .observation
                    }
                    sawChange = true
                }
            }
            let pending = observed.observation.prerequisites.filter {
                !$0.verified && !prior.observation.prerequisites.contains($0)
            }
            if !pending.isEmpty || observed.gap != nil || input.findings.unresolvedLinks[selectionID] != nil
                || input.findings.unresolvedPulls[selectionID] != nil {
                sawChange = true
                let verified = Set(proofs.map(\.requirement))
                state.selection.retainBlockers(pending.filter { !verified.contains($0.requirement) })
                if observed.gap == .prerequisiteLimit { state.selection.gap = .prerequisiteLimit }
                switch input.findings.targetConflict(for: live, since: newer) {
                case .unresolved:
                    state.selection.gap = state.selection.gap ?? observed.gap ?? .identity
                case .none where live.revision == prior.revision && !superseded:
                    state.selection.gap = state.selection.gap ?? observed.gap
                    // A closed issue without a nomination cannot contradict a
                    // concurrent delivery proof. Use the detailed read when available.
                    let undated = verified.subtracting(checked)
                    if pending.contains(where: { undated.contains($0.requirement) }) {
                        state.selection.gap = state.selection.gap ?? .observation
                    }
                case .none, .superseded: break
                }
            }
            if state.selection != live || state.task != nil {
                state.selection.revision += 1
                refusal.rechecked.append(state)
            }
        }
        if terminal || sawChange || stopped != nil || input.findings.rejection == .stale { return refusal }
        let change = input.instruction.change
        // A valid named grant permits fresh discovery after an unrelated
        // write or the expiry of a different grant. Recompute the choice.
        if case .select(let choice) = change, choice.grant != nil, choice.expected == current.expected {
            return nil
        }
        // A stale expansion alone must leave no receipt. Keep a comparison
        // or an admitted task's sample if the next attempt cannot repeat it.
        guard !disputes.isEmpty || !comparedListings.isEmpty
            || facts.tasks.contains(where: { refusal.confirmations[$0.selection] != nil }) else { return nil }
        return reason == .authority || (try? current.validate(change)) == nil ? refusal : nil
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
                        || choice.observation.overlaps(result.value) else { continue }
                let previous = state.selection
                update(&state, from: result, gap: seen ? previous.gap : nil)
                // Compare reconciled checks. Re-reading the same proof through an
                // alias must not turn a later read time into a different result.
                if seen && previous.observation != state.selection.observation {
                    state.selection.gap = state.selection.gap ?? .observation
                    confirmations[choice.id] = nil
                }
                seen = true
            }
            if let failed = findings.failedCandidate,
               findings.interruptedIssues[choice.id] != nil || !known.isDisjoint(with: failed.numbers) {
                update(&state, from: nil, gap: findings.gap)
                seen = true
            }
            if seen { rechecked.append(state) }
        }
    }

    mutating func reconcile(_ id: UUID) throws -> Selection {
        let original = try facts.selection(id)
        var state = previous(original)
        update(&state, from: input.findings.observed.first, gap: input.findings.gap)
        recordIssueReads(in: &state, from: original)
        selection = state.selection
        task = state.task
        if let required = state.reassessment { obligations = [required] }
        if let gap = state.selection.gap { throw gap }
        return state.selection
    }

    mutating func update(_ state: inout Reconciled, from result: Observed?, gap: DuskError?) {
        let prior = state.selection
        let old = prior.observation
        let progress = result?.progress ?? input.findings.interruptedIssues[prior.id]
        var choice = prior
        do {
            guard let result else { throw gap ?? DuskError.observation }
            try validateTarget(result.value, project: facts.project(choice.project))
            guard result.value.target == choice.target else { throw DuskError.identity }
            var observed = result.value
            try observed.reconcilePrerequisites(with: old)
            guard result.deliveryConflict(in: observed) == nil else { throw DuskError.identity }
            if case .refresh(let request) = input.instruction.change {
                if state.task == nil {
                    choice.candidate = result.candidate
                } else if let proofs = request.requirements {
                    // A new blocker can acquire proof after admission. Only the checked
                    // evidence changes. The original selection and task keep their terms.
                    for proof in proofs {
                        let key = try GitHubItem(proof.issue).key
                        guard let item = proof.delivery else { throw DuskError.held }
                        let delivery = try GitHubItem(item).key
                        guard observed.prerequisites.contains(where: {
                            $0.requirement == key && $0.verified && $0.delivery?.item == delivery
                                && $0.delivery?.head == proof.head
                        }) else { throw DuskError.held }
                    }
                }
            } else {
                guard choice.candidate.requirements == result.candidate.requirements else { throw DuskError.identity }
            }
            choice.gap = gap
            // Re-selecting a PR directly cannot settle an issue-only selection's
            // hold. Refresh its original designation to verify the reverse link.
            if let hold = prior.gap, prior.reverseIssueNumber != nil, progress?.resolvedPull == nil {
                choice.gap = hold
            }
            choice.observation = observed
        } catch {
            choice = prior
            choice.gap = error as? DuskError ?? .observation
            if let progress {
                let alias = result?.candidate ?? input.findings.failedCandidate
                let ownTerms = alias == nil || alias?.requirements == prior.candidate.requirements
                let supplyingProof: Bool
                if case .refresh = input.instruction.change { supplyingProof = true } else { supplyingProof = false }
                choice.retain(progress, allowNomination: ownTerms || supplyingProof)
            }
        }
        // An empty listing cannot disprove a known dependency that did not fit.
        if prior.gap == .prerequisiteLimit { choice.gap = .prerequisiteLimit }
        if choice.gap == nil, let result {
            confirmations[choice.id, default: .init()].include(Evidence.Confirmation(result))
        } else {
            confirmations[choice.id] = nil
        }
        if choice != prior { choice.revision += 1 }
        state.selection = choice
    }

    /// Selecting or refreshing one PR can reveal an edit to another task's issue.
    /// Keep each objective's own target, prerequisites and permissions.
    mutating func reconcileRelatedIssues() {
        guard !input.findings.issueReads.isEmpty else { return }
        for choice in facts.selections where choice.id != selection?.id && choice.target.issueID != nil {
            let index = rechecked.firstIndex { $0.selection.id == choice.id }
            var state = index.map { rechecked[$0] } ?? previous(choice)
            recordIssueReads(in: &state, from: choice)
            if let index {
                rechecked[index] = state
            } else if input.findings.issueReads.contains(where: { $0.matches(choice) }) {
                // A read equal to this snapshot may contradict an assessment
                // committed while discovery was running.
                rechecked.append(state)
            }
        }
    }

    /// Count the reads in discovery order. A listing and its detail can show
    /// different edits even when the final fingerprint matches the snapshot.
    mutating func recordIssueReads(in state: inout Reconciled, from original: Selection) {
        var previous = original.observation.issue
        var changed = false
        for read in input.findings.issueReads where read.matches(original) {
            // A native blocker belongs to its issue. Other terms on a PR that
            // also referenced this issue stay with that PR.
            if !read.blockers.isEmpty { state.selection.retainListedBlockers(read.blockers) }
            confirmations[original.id, default: .init()].record(read)
            guard read.issue != previous else { continue }
            previous = read.issue
            changed = true
            if var active = state.task {
                recordEdit(&active, order: read.order)
                state.task = active
            }
        }
        if changed { state.selection.observation.issue = previous }
        if state.selection.revision == original.revision && (changed || state.selection != original) {
            state.selection.revision += 1
        }
        if let active = state.task, active.needsAssessment(state.selection) {
            state.reassessment = assessmentObligation(active, selection: state.selection)
        }
    }

    func recordEdit(_ task: inout ReviewTask, order: UInt64?, at time: Int64? = nil) {
        task.revision += 1
        task.baseline?.changes += 1
        task.baseline?.lastChangeAt = time ?? input.time
        task.baseline?.issueReadOrder = order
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
        baseline.issueReadOrder = input.findings.observed.first?.progress.issueReadOrder
        baseline.assessedAt = record.assessedAt
        baseline.revision += 1
        baseline.materialHold = record.finding == .material
        active.baseline = baseline
        active.revision += 1
        task = active
        assessment = checked
        confirmations[choice.id, default: .init()].assessment = baseline.issueReadOrder
        obligations = [assessmentObligation(active, selection: choice)]
        message = baseline.materialHold ? "Material change held for reconciliation." : "Assessment recorded."
        reference = active.id.uuidString
    }
}
