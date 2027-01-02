import CryptoKit
import DuskInterface
import Foundation

/// Only the observation effect calls Git and GitHub. The reducer receives values that are
/// safe to retain as evidence, never raw issue responses or diagnostic output from tools.
struct RepositoryClient: Sendable {
    let register: @Sendable (Registration, [Checkout]) throws -> [Project]
    let observe: @Sendable (Project, Candidate, [Project], inout ObservationProgress?) throws -> ReviewObservation

    // The client crosses the blocking queue. Bind its order source on the
    // receiving thread so nested reads and default samples share one sequence.
    var sample: (@Sendable () -> UInt64)?
    @TaskLocal static var order: (@Sendable () -> UInt64)?

    static func nextRead() -> UInt64 {
        order?() ?? DispatchTime.now().uptimeNanoseconds
    }
}

/// An issue can be read as a PR link, a native blocker or an explicit prerequisite.
/// Match the registered repository and both issue identifiers before acting on its digest.
struct IssueRead: Sendable {
    let repository: Int64
    let issue: IssueDigest
    let order: UInt64
    var blockers: [String: String] = [:]

    struct Batch: Sendable {
        let target: Target
        let baseline: IssueDigest
        let revision: Int
        let time: Int64
        let samples: [IssueRead]
    }

    func matches(_ selection: Selection) -> Bool {
        repository == selection.target.repository && issue.id == selection.target.issueID
            && issue.number == selection.observation.issue?.number
    }
}

/// Keep authenticated facts that survive failure of a later read. A dependency
/// identity can constrain a retry, but cannot establish a successful delivery.
struct ObservationProgress: Codable, Sendable {
    struct Dependency: Codable, Sendable {
        let issueID: String
        let closed: Bool
        var readOrder: UInt64 = RepositoryClient.nextRead()
        var pullReadOrder: UInt64?
        var linkReadOrder: UInt64?
        var delivery: Check.Delivery?
        // A failed read names the requested PR without binding the response's identity.
        var failedItem: String?
        var rejectedHead: String?
        var merge: String?

        // Compare the observed head in memory. A pending check still stores
        // only the PR identity, leaving the proposed head open to correction.
        var observedHead: String?
        var mergeFailure: DeliveryConflict.Fact?
        enum CodingKeys: CodingKey {
            case issueID, closed, readOrder, pullReadOrder, linkReadOrder, delivery, failedItem, rejectedHead, merge
        }

        func contradictsPull(_ pin: Check.Delivery) -> Bool {
            if failedItem == pin.item { return rejectedHead != nil && rejectedHead == pin.head }
            return disagreement(with: pin) != nil
        }

        // Compare the actual response. A wrong requested head or a missing
        // issue backlink alone says nothing about another blocker's proof.
        func disagreement(with pin: Check.Delivery) -> DeliveryConflict.Fact? {
            guard let delivery, delivery.item == pin.item else { return nil }
            guard delivery.id == pin.id else { return .object }
            guard let observedHead, let head = pin.head else { return nil }
            guard observedHead == head else { return .head }
            guard let merge else { return mergeFailure ?? .missingMerge }
            if let expected = pin.merge, expected != merge { return .merge }
            return nil
        }
    }

    let repository: Int64
    var pullID: String?
    var number: Int?
    var issue: IssueDigest?
    var issueReadOrder: UInt64?
    var blockers: [String: String] = [:]
    var dependencies: [String: Dependency] = [:]
    // A failed detail lookup says nothing about closure. The listing
    // may already have established the issue ID for this request key.
    var failedDetails: [String: (issueID: String?, order: UInt64)] = [:]

    // Route dependency reads within this decision. Only a matching selection needs
    // its fingerprint retained. Do not copy other issue digests into partial evidence.
    var dependencyIssues: [IssueRead] = []
    // A later dependency can fail after the PR or its closing links were
    // already checked. Keep those facts until the writer resolves any overlap.
    // The checkout supplies trees separately, after the dependency reads.
    typealias Reference = (repository: Int64, name: String, branch: String, commit: String)
    var pull: (base: Reference, head: Reference, state: Target.State)?
    var linkResolved = false
    var ineligibleIssue = false
    var failedIssue: (id: String, number: Int, order: UInt64)?
    var listingReadOrder: UInt64?
    var listingFailed = false
    // An incomplete response identifies the requested number but may
    // provide no trustworthy issue ID or closing PR.
    var barePull: (number: Int, id: String?)?
    var reverseIssue: (id: String?, number: Int)?
    var resolvedPull: (id: String, number: Int)?
    // These reads can fail before GitHub has returned a pull request.
    enum MappingFailure { case repository, branch }
    var mappingFailure: MappingFailure?
    var repositoryReadOrder: UInt64?
    var branchReadOrder: UInt64?
    var reverseReadOrder: UInt64?
    var pullReadOrder: UInt64?
    var linkReadOrder: UInt64?
    var checkoutReadOrder: UInt64?
    enum CodingKeys: CodingKey {
        case repository, pullID, number, issue, issueReadOrder, blockers, dependencies
    }

    mutating func record(_ digest: IssueDigest) {
        issue = digest
        // Sample at the authenticated read, before waiting for the rest of GitHub or Git.
        issueReadOrder = RepositoryClient.nextRead()
    }

    func samePull(as selection: Selection) -> Bool {
        let target = selection.target
        return repository == target.repository && pullID == target.pullID && number == target.number
    }

    /// The link query verifies the PR object and both commits. It does
    /// not check the branch names or whether the PR is still open.
    func matchesLinkSource(_ target: Target) -> Bool {
        repository == target.repository && number == target.number && pullID == target.pullID
            && pull?.base.commit == target.base.commit && pull?.head.commit == target.head.commit
    }

    /// Issue state and closing links belong to one requirement. A PR's identity,
    /// head and merge must agree wherever this selection uses the same delivery.
    func dependencyConflict(
        with proof: Check, since confirmations: [String: Evidence.Confirmation.Proof]?
    ) -> Findings.TargetConflict {
        let key = proof.requirement
        let prior = confirmations?[key]
        let matching = prior?.issueID == proof.issueID && prior?.delivery == proof.delivery ? prior : nil
        var result = Findings.TargetConflict.none
        func compare(_ failure: UInt64?, with success: UInt64?) {
            guard let failure, let success, success > failure else {
                result = .unresolved
                return
            }
            if case .none = result { result = .superseded }
        }

        if let failed = failedDetails[key] {
            guard failed.issueID == nil || failed.issueID == proof.issueID else { return .unresolved }
            compare(failed.order, with: matching?.issue)
        }
        if let detail = dependencies[key] {
            if !detail.closed || detail.issueID != proof.issueID {
                compare(detail.readOrder, with: matching?.issue)
            }
            if let pin = proof.delivery, detail.issueID == proof.issueID,
               detail.delivery?.item == pin.item, detail.delivery?.id == pin.id,
               let head = detail.rejectedHead, head == pin.head, let link = detail.linkReadOrder {
                compare(link, with: matching?.link)
            }
        }
        if let pin = proof.delivery {
            let latest = confirmations?.values.filter { $0.delivery == pin }.map(\.pull).max()
            for detail in dependencies.values where detail.contradictsPull(pin) {
                compare(detail.pullReadOrder, with: latest)
            }
        }
        return result
    }

    func matchesPull(_ target: Target) -> Bool {
        func reference(_ side: PullSide) -> Reference {
            (side.repository, side.name, side.branch, side.commit)
        }
        guard let pull else { return false }
        return pullID == target.pullID && pull.state == target.state
            && pull.base == reference(target.base) && pull.head == reference(target.head)
    }

    var linkedIssue: IssueRead? {
        guard let issue, let issueReadOrder else { return nil }
        return IssueRead(repository: repository, issue: issue, order: issueReadOrder, blockers: blockers)
    }

    func sameIssue(as selection: Selection) -> Bool {
        linkedIssue?.matches(selection) == true
    }
}

/// The indices refer to observations and checks from one discovery attempt.
/// Never resolve them against another attempt, even on the same receipt.
struct DeliveryConflict: Codable, Sendable {
    enum Fact: String, Codable, Sendable { case object, head, base, notMerged, missingMerge, merge }
    let proof: Int
    let proofCheck: Int
    let peer: Int
    let peerCheck: Int
    let fact: Fact
}

/// Keep the two reads that ruled out a candidate. A retry may find the
/// same PR but skip its blocker list or stop at a reopened prerequisite.
struct RankingDispute: Sendable {
    enum Fact: Sendable {
        case target, listing
        case delivery(DeliveryConflict)
        case checks(String, String)
    }

    let left: Observed
    let right: Observed
    let fact: Fact

    var delivery: DeliveryConflict? {
        if case .delivery(let conflict) = fact { return conflict }
        return nil
    }

    /// Ranking can skip a pending pair or stop at a different disagreement.
    /// Check the original fact directly, even when both aliases were read again.
    func settled(by observations: [Observed]) -> Bool {
        // The two reads belong to one job in one service run. A later
        // attempt can have the same wall clock and portfolio revision.
        let cutoff = max(left.progress.checkoutReadOrder ?? left.fetchStarted,
                         right.progress.checkoutReadOrder ?? right.fetchStarted)
        func match(_ old: Observed, excluding: Int? = nil) -> Observed? {
            let target = old.value.target
            return observations.first { read in
                let next = read.value.target
                return read.position != excluding && read.fetchStarted > cutoff && read.candidate == old.candidate
                    && next.repository == target.repository && next.number == target.number
                    && next.pullID == target.pullID && next.issueID == target.issueID
                    && read.value.issue?.number == old.value.issue?.number
            }
        }
        guard let a = match(left), let b = match(right, excluding: left.position == right.position ? nil : a.position)
        else { return false }
        switch fact {
        case .target:
            return a.agreesOnTarget(with: b)
        case .listing:
            return a.hasListing && b.hasListing && a.progress.blockers == b.progress.blockers
        case .delivery(let conflict):
            let (proof, peer) = conflict.proof == left.position ? (left, right) : (right, left)
            let (fresh, other) = conflict.proof == left.position ? (a, b) : (b, a)
            let check = proof.value.prerequisites[conflict.proofCheck]
            let compared = peer.value.prerequisites[conflict.peerCheck]
            guard let pin = check.delivery else { return false }
            func sample(_ original: Check, from read: Observed) -> ObservationProgress.Dependency? {
                guard let detail = read.progress.dependencies[original.requirement],
                      detail.issueID == original.issueID, detail.pullReadOrder != nil,
                      let pull = detail.delivery, pull.item == pin.item,
                      pull.id == pin.id || pull.id == original.delivery?.id else { return nil }
                return detail
            }
            guard let x = sample(check, from: fresh), let y = sample(compared, from: other) else { return false }
            // A different base stops the check before merge status. An open PR
            // stops it before the merge commit. Missing values cannot agree.
            let pinned = x.observedHead == pin.head && y.observedHead == pin.head
            switch conflict.fact {
            case .object: return x.delivery?.id == y.delivery?.id
            case .head: return x.observedHead != nil && x.observedHead == y.observedHead
            case .base: return pinned && (x.mergeFailure == .base) == (y.mergeFailure == .base)
            case .notMerged:
                return pinned && x.mergeFailure != .base && y.mergeFailure != .base
                    && (x.mergeFailure == .notMerged) == (y.mergeFailure == .notMerged)
            case .missingMerge, .merge: return pinned && x.merge != nil && x.merge == y.merge
            }
        case .checks(let lhs, let rhs):
            guard let oldA = left.progress.dependencies[lhs], let oldB = right.progress.dependencies[rhs],
                  let x = a.progress.dependencies[lhs], let y = b.progress.dependencies[rhs],
                  x.issueID == oldA.issueID, y.issueID == oldB.issueID, x.issueID == y.issueID
            else { return false }
            if oldA.closed != oldB.closed { return x.closed == y.closed }
            // A head mismatch can stop the original check before the link read.
            // A retry must still identify the same delivery PR in that case.
            func rechecked(_ old: ObservationProgress.Dependency, _ next: ObservationProgress.Dependency) -> Bool {
                old.delivery == next.delivery && (old.linkReadOrder == nil || next.linkReadOrder != nil)
            }
            guard rechecked(oldA, x), rechecked(oldB, y),
                  let first = a.value.prerequisites.first(where: { $0.requirement == lhs }),
                  let second = b.value.prerequisites.first(where: { $0.requirement == rhs })
            else { return false }
            return first.verified == second.verified
        }
    }
}

struct Observed: Sendable {
    let position: Int
    let candidate: Candidate
    let value: ReviewObservation
    let selection: UUID?
    let progress: ObservationProgress
    let fetchStarted: UInt64

    /// A verified head still constrains other blockers when its issue reopens.
    /// Walk the checks in observation order so the first conflict is reproducible.
    func deliveryConflict(in observation: ReviewObservation, at proof: Int? = nil) -> DeliveryConflict? {
        for (i, check) in observation.prerequisites.enumerated() {
            guard let pin = check.delivery, pin.head != nil else { continue }
            for (j, peer) in value.prerequisites.enumerated()
                where check.verified || peer.requirement != check.requirement {
                if let fact = progress.dependencies[peer.requirement]?.disagreement(with: pin) {
                    return DeliveryConflict(proof: proof ?? position, proofCheck: i,
                                            peer: position, peerCheck: j, fact: fact)
                }
            }
        }
        return nil
    }

    fileprivate func agreesOnTarget(with other: Self) -> Bool {
        value.target == other.value.target && value.issue == other.value.issue && value.created == other.value.created
    }

    fileprivate var hasListing: Bool { progress.listingReadOrder != nil && !progress.listingFailed }

    /// Every listed blocker has a check, even when the caller supplied it by URL.
    /// Bit zero refers to the first stored check. A review has at most 32 checks.
    var nativeBlockers: UInt32 {
        var mask: UInt32 = 0
        for (index, check) in value.prerequisites.enumerated() where progress.blockers[check.requirement] != nil {
            mask |= 1 << index
        }
        return mask
    }

    /// A delegated choice must agree with the other reads of that objective.
    /// Independent terms apply only to the designation that requested them.
    func contradicts(
        _ other: Self, comparedListings: () -> Void = {}, record: (RankingDispute) -> Void = { _ in }
    ) -> Bool {
        func reject(_ fact: RankingDispute.Fact) -> Bool {
            record(RankingDispute(left: self, right: other, fact: fact))
            return true
        }
        let rhs = other.value
        guard value.overlaps(rhs) else { return false }
        guard agreesOnTarget(with: other) else { return reject(.target) }
        if position != other.position, hasListing, other.hasListing { comparedListings() }
        guard progress.blockers == other.progress.blockers else { return reject(.listing) }
        if let conflict = other.deliveryConflict(in: value, at: position)
            ?? deliveryConflict(in: rhs, at: other.position) {
            return reject(.delivery(conflict))
        }
        // Each issue still needs its own closing link.
        return value.prerequisites.contains { check in
            rhs.prerequisites.contains { peer in
                let fact = RankingDispute.Fact.checks(check.requirement, peer.requirement)
                if let a = check.delivery, let b = peer.delivery, a.conflicts(with: b) { return reject(fact) }
                guard check.requirement == peer.requirement else { return false }
                if let a = check.issueID, let b = peer.issueID, a != b { return reject(fact) }
                let key = check.requirement
                if let a = progress.dependencies[key], let b = other.progress.dependencies[key],
                   a.closed != b.closed { return reject(fact) }
                guard check.delivery?.item == peer.delivery?.item,
                      check.outcome == peer.outcome, check.result == peer.result,
                      check.verified != peer.verified else { return false }
                return reject(fact)
            }
        }
    }
}

extension ReviewObservation {
    func overlaps(_ other: Self) -> Bool {
        target.repository == other.target.repository
            && (!numbers.isDisjoint(with: other.numbers)
                || !Set(target.aliases).isDisjoint(with: other.target.aliases))
    }
}

struct Findings: Sendable {
    var projects: [Project] = []
    var observed: [Observed] = []
    var issueReads: [IssueRead] = []
    var gap: DuskError?
    var rejection: DuskError?
    var failedCandidate: Candidate?
    var gaps: [UUID: DuskError] = [:]
    var interruptedIssues: [UUID: ObservationProgress] = [:]
    var failedStarts: [UUID: UInt64] = [:]
    var unresolvedPulls: [UUID: UInt64] = [:]
    var unresolvedLinks: [UUID: UInt64] = [:]
    var assessment: AttributedAssessment?

    enum TargetConflict { case none, superseded, unresolved }

    /// Compare each failed fact with a successful read of that same fact. A
    /// later blocker check says nothing about an earlier PR link or checkout.
    func targetConflict(for selection: Selection, since newer: Evidence.Confirmation?) -> TargetConflict {
        let target = selection.target
        var found = false
        if let failed = failedStarts[selection.id] {
            guard let start = newer?.fetchStarted, start > failed else { return .unresolved }
            found = true
        }
        if let read = interruptedIssues[selection.id], let failure = read.mappingFailure {
            let observed = failure == .repository ? read.repositoryReadOrder : read.branchReadOrder
            let confirmation = failure == .repository ? newer?.repository : newer?.branch
            guard let observed, let confirmation, confirmation > observed else { return .unresolved }
            found = true
        }
        if let failed = unresolvedPulls[selection.id] {
            guard let order = newer?.pull, order > failed else { return .unresolved }
            found = true
        }
        if let failed = unresolvedLinks[selection.id] {
            guard let order = newer?.reverse, order > failed else { return .unresolved }
            found = true
        }
        if let read = interruptedIssues[selection.id],
           read.repository == target.repository, read.number == target.number {
            if let failed = read.pullReadOrder, !read.matchesPull(target) {
                guard let order = newer?.pull, order > failed else { return .unresolved }
                found = true
            }
            if read.matchesLinkSource(target), let failed = read.linkReadOrder,
               !read.linkResolved || (read.issue?.id ?? read.failedIssue?.id) != target.issueID {
                guard let order = newer?.link, order > failed else { return .unresolved }
                found = true
            }
            if let failed = read.failedIssue, read.matchesLinkSource(target),
               failed.id == target.issueID, failed.number == selection.observation.issue?.number {
                guard let order = newer?.issue, order > failed.order else { return .unresolved }
                found = true
            }
            if read.listingFailed, read.sameIssue(as: selection) {
                guard let failed = read.listingReadOrder, let order = newer?.listing, order > failed
                else { return .unresolved }
                found = true
            }
            if read.ineligibleIssue, read.sameIssue(as: selection), let failed = read.issueReadOrder {
                guard let order = newer?.issue, order > failed else { return .unresolved }
                found = true
            }
            if let failure = read.checkoutReadOrder {
                guard let order = newer?.checkout, order > failure else { return .unresolved }
                found = true
            }
        }
        for read in observed where read.selection == selection.id || read.progress.samePull(as: selection) {
            let other = read.value.target
            guard other != target else { continue }
            found = true
            if other.issueID != target.issueID, read.progress.matchesLinkSource(target) {
                guard let failed = read.progress.linkReadOrder, let order = newer?.link,
                      order > failed else { return .unresolved }
            }
            if other.pullID != target.pullID || other.number != target.number || other.repository != target.repository
                || other.head != target.head || other.base != target.base || other.state != target.state {
                guard let failed = read.progress.pullReadOrder, let order = newer?.pull,
                      order > failed else { return .unresolved }
            }
            if other.checkout != target.checkout {
                guard let failed = read.progress.checkoutReadOrder, let order = newer?.checkout,
                      order > failed else { return .unresolved }
            }
        }
        return found ? .superseded : .none
    }
}

struct Prepared: Sendable {
    let instruction: Instruction
    let current: Records
    let findings: Findings
    let time: Int64
    let newID: UUID
    let operation: UUID
    var permittedScratch: ScratchScope?
}

extension RepositoryClient {
    func discover(
        _ instruction: Instruction, in facts: Records, portfolio: PortfolioReference, at time: Int64
    ) -> Findings {
        Self.$order.withValue(sample) {
            observations(instruction, in: facts, portfolio: portfolio, at: time)
        }
    }

    private func observations(
        _ instruction: Instruction, in facts: Records, portfolio: PortfolioReference, at time: Int64
    ) -> Findings {
        var result = Findings()
        var observing = false

        func fetch(
            _ project: Project, inspecting input: Candidate, for candidate: Candidate, selection: UUID? = nil
        ) throws -> Observed {
            var progress: ObservationProgress?
            defer {
                if let progress {
                    if let link = progress.linkedIssue { result.issueReads.append(link) }
                    result.issueReads += progress.dependencyIssues
                    // A bare PR alias can fail before we reach the PR endpoint.
                    // Match the request to the existing pin, regardless of the returned kind.
                    if let pull = progress.barePull, let order = progress.reverseReadOrder {
                        for choice in facts.selections where choice.project == project.id
                            && choice.target.repository == progress.repository && choice.target.number == pull.number
                            && choice.target.pullID != pull.id {
                            result.unresolvedPulls[choice.id] = order
                        }
                    }
                    // Only issue-only selections require a unique reverse link.
                    // A different closing PR is a conflict even if its own reads fail.
                    if let issue = progress.reverseIssue, let order = progress.reverseReadOrder {
                        for choice in facts.selections where choice.project == project.id
                            && choice.target.repository == progress.repository && choice.reverseIssueNumber == issue.number {
                            if issue.id != choice.target.issueID || progress.resolvedPull?.id != choice.target.pullID
                                || progress.resolvedPull?.number != choice.target.number {
                                result.unresolvedLinks[choice.id] = order
                            }
                        }
                    }
                }
            }
            // Tool resolution precedes the first repository read. A request
            // already in flight cannot confirm that a later setup failure cleared.
            let start = Self.nextRead()
            do {
                let value = try observe(project, input, facts.projects, &progress)
                var factsRead = progress ?? ObservationProgress(
                    repository: value.target.repository, pullID: value.target.pullID, number: value.target.number)
                if factsRead.issue == nil, let issue = value.issue { factsRead.record(issue) }
                progress = factsRead
                return Observed(position: result.observed.count, candidate: candidate, value: value,
                                selection: selection, progress: factsRead, fetchStarted: start)
            } catch {
                if progress == nil, let failure = error as? DuskError,
                   failure == .observation || failure == .unsafePath {
                    let order = Self.nextRead()
                    if let selection {
                        result.failedStarts[selection] = order
                    } else {
                        for known in facts.selections where known.project == project.id
                            && !known.observation.numbers.isDisjoint(with: candidate.numbers) {
                            result.failedStarts[known.id] = order
                        }
                    }
                } else if let selection, let progress {
                    // Keep each interrupted read in its own slot. Resume can observe
                    // the same issue from two PRs, in either order.
                    result.interruptedIssues[selection] = progress
                } else if let progress {
                    for known in facts.selections where progress.sameIssue(as: known)
                        || (progress.repository == known.target.repository && progress.number == known.target.number)
                        || (progress.mappingFailure != nil && project.id == known.project
                            && !known.observation.numbers.isDisjoint(with: candidate.numbers)) {
                        result.interruptedIssues[known.id] = progress
                    }
                }
                throw error
            }
        }

        func read(_ selection: Selection) throws -> Observed {
            try fetch(facts.project(selection.project), inspecting: selection.candidateForObservation(),
                      for: selection.candidate, selection: selection.id)
        }

        do {
            try facts.validate(instruction.change)
            var pending: Selection?
            switch instruction.change {
            case .register(let change):
                observing = true
                result.projects = try register(change, facts.projects.map(\.checkout))
            case .select(let choice):
                let project = try facts.project(choice.project)
                let candidates: [Candidate]
                switch (choice.candidate, choice.grant) {
                case (let single?, nil):
                    // Reject an invalid designation before treating its number as a known alias.
                    try GitHubItem.validate(single, repository: project.repository.name)
                    candidates = [single]
                case (nil, let id?):
                    // Resolve the named constraints before considering equivalent grants.
                    let permission = try facts.permission(id, project: project.id, at: time)
                    guard case .selection(let scope) = permission.scope else { throw DuskError.authority }
                    candidates = scope.candidatesForDiscovery(in: facts)
                default: throw DuskError.invalidInput
                }
                observing = true
                for candidate in candidates {
                    result.failedCandidate = candidate
                    // Also carry known blockers through a direct or delegated alias read.
                    // The original candidate still identifies the requested grant and choice.
                    var input = candidate
                    if let known = facts.selections.first(where: {
                        $0.project == project.id && !$0.observation.numbers.isDisjoint(with: candidate.numbers)
                            && $0.candidate.requirements == candidate.requirements
                    }) {
                        input.requirements = try known.candidateForObservation().requirements
                    }
                    let observed = try fetch(project, inspecting: input, for: candidate)
                    result.observed.append(observed)
                    result.failedCandidate = nil
                }
            case .refresh(let refresh):
                var selection = try facts.selection(refresh.selection)
                if let additional = refresh.requirements {
                    let repository = try facts.project(selection.project).repository.name
                    let accepted = facts.tasks.first { $0.selection == selection.id }?.prerequisites ?? []
                    try selection.replacePendingProofs(additional, repository: repository, accepted: accepted)
                }
                pending = selection
            case .authorizeAdmission(let permit):
                pending = try facts.selection(permit.scope.selection)
            case .admit(let admission):
                pending = try facts.selection(admission.selection)
            case .replaceAssignment(let replacement):
                pending = try facts.selection(facts.task(replacement.permission.scope.task).selection)
            case .authorizeAssignment(let permit):
                pending = try facts.selection(facts.task(permit.scope.task).selection)
            case .recordAssessment(let relay):
                let active = try facts.task(relay.record.task)
                result.assessment = try CheckedTurn.verify(
                    relay, binding: active.agreement.responsible, portfolio: portfolio,
                    caller: instruction.caller, at: time)
                pending = try facts.selection(active.selection)
            case .resume:
                // Keep the pause in force until each selection has either fresh evidence
                // or an explicit hold. A failed read must not release an old intent.
                for choice in facts.selections {
                    do {
                        let observed = try read(choice)
                        result.observed.append(observed)
                    } catch {
                        result.gaps[choice.id] = error as? DuskError ?? .observation
                    }
                }
            case .authorizeSelection, .pause, .revoke, .stop, .authorizeRetry:
                break
            }
            if let selection = pending {
                observing = true
                let observed = try read(selection)
                result.observed.append(observed)
            }
        } catch {
            // An invalid instruction or an unattributable relay says nothing about GitHub.
            // Preserve any existing observation and hold when the caller supplied bad input.
            if observing { result.gap = error as? DuskError ?? .observation }
            else { result.rejection = error as? DuskError ?? .invalidInput }
        }
        return result
    }
}

/// The Owner checks the original turn in its authoritative session and retains this
/// separate source record in the private portfolio. The submitted draft cannot name a
/// source file. A source key identifies the turn, independently of the draft's contents.
struct CheckedTurn: Codable, Sendable {
    let history: UUID
    let source: RoleBinding
    let reference: String
    let checkedAt: Int64
    let original: Data

    static func verify(
        _ relay: AssessmentRelay, binding: RoleBinding, portfolio: PortfolioReference,
        caller: String, at time: Int64
    ) throws -> AttributedAssessment {
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let record = relay.record
        guard caller == OwnerID.current, record.author == binding, record.assessmentReference.isMeaningful
        else { throw DuskError.unauthorized }
        let file = URL(fileURLWithPath: relay.path)
        try FileIdentity.directory(file.deletingLastPathComponent().path)
        let draft = try FileIdentity.check(relay.path)
        let artifact = try FileIdentity.document(relay.path)
        let decoded = try Wire.decode(Assessment.self, from: artifact)
        guard try Wire.encode(decoded) == Wire.encode(record) else { throw DuskError.unauthorized }

        try FileIdentity.directory(portfolio.directory)
        let key = digest(Data(record.assessmentReference.utf8))
        let path = portfolio.directory + "/verified-" + key + ".json"
        guard let identity = try? FileIdentity.check(path), identity != draft,
              let bytes = try? FileIdentity.document(path),
              let turn = try? Wire.decode(Self.self, from: bytes),
              turn.history == portfolio.history, turn.original == artifact,
              turn.reference.utf8.elementsEqual(record.assessmentReference.utf8),
              try Wire.encode(turn.source) == Wire.encode(binding),
              try Wire.encode(turn.source) == Wire.encode(record.author),
              turn.checkedAt >= record.assessedAt, turn.checkedAt <= time
        else { throw DuskError.held }
        return AttributedAssessment(
            submittedBy: caller, sourceDigest: digest(artifact), record: record,
            verification: .init(checkedAt: turn.checkedAt, digest: digest(bytes)))
    }
}

private extension Selection {
    /// A blocker already observed stays in scope even if a later dependency listing drops it.
    /// Keep the original selection and delegated use separate from this observation input.
    func candidateForObservation() throws -> Candidate {
        var input = candidate
        var known = try Set(input.requirements.map { try GitHubItem($0.issue).key })
        for check in observation.prerequisites where check.outcome == .mergedDelivery {
            if known.insert(check.requirement).inserted {
                input.requirements.append(Requirement(issue: check.requirement, outcome: .mergedDelivery,
                                                      delivery: check.delivery?.head == nil ? nil : check.delivery?.item,
                                                      head: check.delivery?.head))
            }
        }
        return input
    }

    mutating func replacePendingProofs(_ proofs: [Requirement], repository: String, accepted: [Check]) throws {
        var supplied = candidate
        supplied.requirements = proofs
        try GitHubItem.validate(supplied, repository: repository)
        for proof in proofs {
            let key = try GitHubItem(proof.issue).key
            guard proof.outcome == .mergedDelivery, let delivery = proof.delivery, let head = proof.head,
                  !accepted.contains(where: { $0.requirement == key }),
                  let pending = observation.prerequisites.first(where: { $0.requirement == key }),
                  pending.outcome == .mergedDelivery, !pending.verified else { throw DuskError.stale }
            if let prior = pending.delivery {
                guard try GitHubItem(delivery).key == prior.item, prior.head == nil || head == prior.head
                else { throw DuskError.stale }
            }
            if let index = try candidate.requirements.firstIndex(where: { try GitHubItem($0.issue).key == key }) {
                let prior = candidate.requirements[index]
                guard prior.outcome == proof.outcome, prior.result == nil else { throw DuskError.stale }
                if let existing = prior.delivery {
                    guard try GitHubItem(existing).key == GitHubItem(delivery).key else { throw DuskError.stale }
                }
                candidate.requirements[index].delivery = prior.delivery ?? delivery
                candidate.requirements[index].head = head
            } else {
                candidate.requirements.append(proof)
            }
        }
        try GitHubItem.validate(candidate, repository: repository)
    }
}

extension Records {
    func validate(_ change: Change) throws {
        if let submitted = change.expected {
            guard submitted.history == history else { throw DuskError.wrongHistory }
            guard submitted == expected else { throw DuskError.stale }
        }
        if case .refresh(let refresh) = change, let proofs = refresh.requirements {
            let choice = try selection(refresh.selection)
            guard refresh.revision == choice.revision, !proofs.isEmpty else { throw DuskError.stale }
        }
        if case .register(let registration) = change {
            guard registration.history == history else { throw DuskError.wrongHistory }
            guard registration.revision == settingsRevision else { throw DuskError.stale }
        }
    }
}
