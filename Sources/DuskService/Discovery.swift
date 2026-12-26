import CryptoKit
import DuskInterface
import Foundation

/// Only the observation effect calls Git and GitHub. The reducer receives values that are
/// safe to retain as evidence, never raw issue responses or diagnostic output from tools.
struct RepositoryClient: Sendable {
    let register: @Sendable (Registration, [Checkout]) throws -> [Project]
    let observe: @Sendable (Project, Candidate, [Project], inout ObservationProgress?) throws -> ReviewObservation
}

/// Keep authenticated facts that survive failure of a later read. A dependency
/// identity can constrain a retry, but cannot establish a successful delivery.
struct ObservationProgress: Codable, Sendable {
    struct Dependency: Codable, Sendable {
        let issueID: String
        let closed: Bool
        var readOrder: UInt64 = DispatchTime.now().uptimeNanoseconds
        var delivery: Check.Delivery?
        var rejectedHead: String?

        func contradicts(_ proof: Check) -> Bool {
            guard closed && issueID == proof.issueID else { return true }
            guard let nomination = delivery, let verified = proof.delivery,
                  nomination.item == verified.item else { return false }
            return nomination.id != verified.id || (rejectedHead != nil && rejectedHead == verified.head)
        }
    }

    let repository: Int64
    let pullID: String
    let number: Int
    var issue: IssueDigest?
    var issueReadOrder: UInt64?
    var blockers: [String: String] = [:]
    var dependencies: [String: Dependency] = [:]

    mutating func record(_ digest: IssueDigest) {
        issue = digest
        // Sample at the authenticated read, before waiting for the rest of GitHub or Git.
        issueReadOrder = DispatchTime.now().uptimeNanoseconds
    }

    func samePull(as selection: Selection) -> Bool {
        let target = selection.target
        return repository == target.repository && pullID == target.pullID && number == target.number
    }

    func sameIssue(as selection: Selection) -> Bool {
        guard let issue else { return false }
        return repository == selection.target.repository && issue.id == selection.target.issueID
            && issue.number == selection.observation.issue?.number
    }
}

struct Observed: Sendable {
    let candidate: Candidate
    let value: ReviewObservation
    let selection: UUID?
    let progress: ObservationProgress

    /// A delegated choice must agree with the other reads of that objective.
    /// Independent terms apply only to the designation that requested them.
    func contradicts(_ other: Self) -> Bool {
        let rhs = other.value
        guard value.overlaps(rhs) else { return false }
        guard value.target == rhs.target, value.issue == rhs.issue, value.created == rhs.created,
              progress.blockers == other.progress.blockers else { return true }
        // Repository observation already normalized each issue key. Compare shared
        // evidence by key, regardless of spelling or order in the two requests.
        return value.prerequisites.contains { check in
            guard let peer = rhs.prerequisites.first(where: { $0.requirement == check.requirement })
            else { return false }
            if let lhs = check.issueID, let rhs = peer.issueID, lhs != rhs { return true }
            if let lhs = check.delivery, let rhs = peer.delivery, lhs.item == rhs.item, lhs.id != rhs.id {
                return true
            }
            return check.outcome == peer.outcome && check.result == peer.result && check.verified != peer.verified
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
    var gap: DuskError?
    var rejection: DuskError?
    var failedCandidate: Candidate?
    var gaps: [UUID: DuskError] = [:]
    var interruptedIssues: [UUID: ObservationProgress] = [:]
    var assessment: AttributedAssessment?
}

struct Prepared: Sendable {
    let instruction: Instruction
    let current: Records
    let findings: Findings
    let time: Int64
    let newID: UUID
    let operation: UUID
}

extension RepositoryClient {
    func discover(
        _ instruction: Instruction, in facts: Records, portfolio: PortfolioReference, at time: Int64
    ) -> Findings {
        var result = Findings()
        var observing = false

        func fetch(
            _ project: Project, inspecting input: Candidate, for candidate: Candidate, selection: UUID? = nil
        ) throws -> Observed {
            var progress: ObservationProgress?
            do {
                let value = try observe(project, input, facts.projects, &progress)
                var factsRead = progress ?? ObservationProgress(
                    repository: value.target.repository, pullID: value.target.pullID, number: value.target.number)
                if factsRead.issue == nil, let issue = value.issue { factsRead.record(issue) }
                return Observed(candidate: candidate, value: value, selection: selection, progress: factsRead)
            } catch {
                if let progress {
                    for known in facts.selections where progress.sameIssue(as: known) || progress.samePull(as: known) {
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
                    guard refresh.revision == selection.revision, !additional.isEmpty else { throw DuskError.stale }
                    let repository = try facts.project(selection.project).repository.name
                    let accepted = facts.tasks.first { $0.selection == selection.id }?.prerequisites ?? []
                    try selection.replacePendingProofs(additional, repository: repository, accepted: accepted)
                }
                pending = selection
            case .authorizeAdmission(let permit):
                pending = try facts.selection(permit.scope.selection)
            case .admit(let admission):
                pending = try facts.selection(admission.selection)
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
            case .authorizeSelection, .pause, .revoke:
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
        if case .register(let registration) = change {
            guard registration.history == history else { throw DuskError.wrongHistory }
            guard registration.revision == settingsRevision else { throw DuskError.stale }
        }
    }
}
