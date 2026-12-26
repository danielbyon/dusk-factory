import CryptoKit
import DuskInterface
import Foundation

/// Only the observation effect calls Git and GitHub. The reducer receives values that are
/// safe to retain as evidence, never raw issue responses or diagnostic output from tools.
struct RepositoryClient: Sendable {
    let register: @Sendable (Registration, [Checkout]) throws -> [Project]
    let observe: @Sendable (Project, Candidate, [Project]) throws -> ReviewObservation
}

struct Observed: Sendable {
    let candidate: Candidate
    let value: ReviewObservation
}

struct Findings: Sendable {
    var projects: [Project] = []
    var observed: [Observed] = []
    var gap: DuskError?
    var rejection: DuskError?
    var assessmentDigest: String?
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
    func discover(_ instruction: Instruction, in facts: Records, at time: Int64) -> Findings {
        var result = Findings()
        var observing = false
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
                    let permission = try facts.selectionPermission(id, project: project.id, at: time)
                    guard case .selection(let scope) = permission.scope else { throw DuskError.authority }
                    candidates = scope.candidatesForDiscovery(in: facts)
                default: throw DuskError.invalidInput
                }
                observing = true
                for candidate in candidates {
                    let observed = try observe(project, candidate, facts.projects)
                    result.observed.append(Observed(candidate: candidate, value: observed))
                }
            case .refresh(let refresh):
                var selection = try facts.selection(refresh.selection)
                if let additional = refresh.requirements {
                    guard refresh.revision == selection.revision,
                          !facts.tasks.contains(where: { $0.selection == selection.id }),
                          !additional.isEmpty else { throw DuskError.stale }
                    for proof in additional {
                        if let i = selection.candidate.requirements.firstIndex(where: { $0.issue == proof.issue }) {
                            let prior = selection.candidate.requirements[i]
                            guard prior.result == proof.result, prior.delivery == nil else { throw DuskError.stale }
                            selection.candidate.requirements[i] = proof
                        } else {
                            selection.candidate.requirements.append(proof)
                        }
                    }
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
                guard relay.record.author == active.agreement.responsible else { throw DuskError.unauthorized }
                pending = try facts.selection(active.selection)
                let file = URL(fileURLWithPath: relay.path)
                try FileIdentity.directory(file.deletingLastPathComponent().path)
                try FileIdentity.check(relay.path)
                let artifact = try FileIdentity.document(relay.path)
                guard try Wire.decode(Assessment.self, from: artifact) == relay.record else {
                    throw DuskError.unauthorized
                }
                result.assessmentDigest = SHA256.hash(data: artifact).map { String(format: "%02x", $0) }.joined()
            case .authorizeSelection, .pause, .resume, .revoke:
                break
            }
            if let selection = pending {
                let project = try facts.project(selection.project)
                observing = true
                let value = try observe(project, selection.candidate, facts.projects)
                result.observed.append(Observed(candidate: selection.candidate, value: value))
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
