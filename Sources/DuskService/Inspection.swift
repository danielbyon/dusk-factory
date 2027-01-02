import DuskInterface
import Foundation

/// Every field is evaluated from the same read transaction. Looking at an outstanding
/// obligation must never manufacture its missing assignment or spend a grant.
struct Inspection: Codable, Sendable {
    struct Coverage: Codable, Sendable {
        let selection: Selection
        let reason: String
        let next: String
    }

    struct PermissionStatus: Codable, Sendable {
        let grant: UUID
        let remainingUses: Int
        let holdsForNewUse: [String]
        let selectionGrantAtCutoff: UUID?
        let candidatesRequiringVerification: [String]
    }

    struct Review: Codable, Sendable {
        let task: ReviewTask
        let selection: Selection
        let obligations: [Obligation]
        let assessments: [AttributedAssessment]
        let authorized: Check
        let technicallyReady: Bool
        let intents: [Intent]
    }

    let observedAt: Int64
    let revision: Int
    let expected: Preconditions
    let paused: Bool
    let appliedSettings: Settings?
    let projects: [Project]
    let managedCount: Int
    let pending: [Coverage]
    let reviews: [Review]
    let grants: [Grant]
    let uses: [GrantUse]
    let permissions: [PermissionStatus]

    init(_ facts: Records, id: UUID?, time: Int64) throws {
        observedAt = time
        revision = facts.revision
        expected = facts.expected
        paused = facts.paused
        appliedSettings = id == nil ? facts.appliedSettings : nil
        managedCount = facts.tasks.count
        let matching = facts.tasks.filter { id == nil || $0.id == id }
        if id != nil, matching.isEmpty { throw DuskError.notFound }
        let selections = Set(facts.tasks.map(\.selection))
        projects = facts.projects.filter { project in
            id == nil || matching.contains { $0.effectiveSettings.id == project.id }
        }
        pending = facts.selections.compactMap { choice in
            guard id == nil, !selections.contains(choice.id) else { return nil }
            let missing = choice.observation.prerequisites.first { !$0.verified }
            let allowed = facts.grants.contains { grant in
                guard case .admission(let scope) = grant.scope, scope.selection == choice.id,
                      scope.revision == choice.revision else { return false }
                return grant.covers(grant.scope, project: choice.project, at: time, in: facts)
            }
            let reason = choice.gap?.rawValue ?? missing?.evidence
                ?? (facts.paused ? "Portfolio paused." : allowed ? "Ready for admission." : "Missing admission permission.")
            let next = !choice.ready ? "Refresh the selection and verify its prerequisites."
                : facts.paused ? "Review the pause." : allowed ? "Admit this selection." : "Review and authorize admission."
            return Coverage(selection: choice, reason: reason, next: next)
        }
        reviews = try matching.map { task in
            let choice = try facts.selection(task.selection)
            return Review(
                task: task, selection: choice, obligations: facts.obligations.filter { $0.task == task.id },
                assessments: facts.assessments.filter { $0.record.task == task.id },
                authorized: facts.assignmentGate(task, selection: choice, at: time),
                technicallyReady: choice.ready && !task.needsAssessment(choice) && !facts.paused,
                intents: facts.intents.filter { $0.scope.task == task.id })
        }
        let included = Set(projects.map(\.id))
        grants = facts.grants.filter { included.contains($0.project) }
        let ids = Set(grants.map(\.id))
        uses = facts.uses.filter { ids.contains($0.grant) }
        permissions = grants.map { grant in
            var holds = grant.holds(at: time, in: facts)
            var attribution: UUID?
            var candidates: [String] = []
            switch grant.scope {
            case .selection(let selection) where holds.isEmpty:
                attribution = try? facts.selectionPermission(grant.id, project: grant.project, at: time).id
                candidates = selection.candidatesForDiscovery(in: facts).map(\.item)
            case .admission(let admission):
                if let choice = try? facts.selection(admission.selection) {
                    if admission.revision != choice.revision { holds.append("Selection changed") }
                    if !choice.ready { holds.append("Prerequisites or observations unresolved") }
                    if selections.contains(choice.id) { holds.append("Task already admitted") }
                } else {
                    holds.append("Selection unavailable")
                }
            default:
                break
            }
            return PermissionStatus(grant: grant.id, remainingUses: grant.remaining(in: facts),
                                    holdsForNewUse: holds, selectionGrantAtCutoff: attribution,
                                    candidatesRequiringVerification: candidates)
        }
    }
}

struct OperationInspection: Codable, Sendable {
    let revision: Int
    let cutoff: Int64
    let intent: Intent
    let supersededBy: UUID?
    let replaces: UUID?
    let binding: UUID?
    let uses: [GrantUse]
    let stopped: Bool
    let attempts: [Attempt]
    let retryPermissions: [RetryPermission]
    let pendingControls: [UUID]
    let clarificationRequired: Bool
    let possibleDuplication: Bool
    let confirmedDuplication: Bool
    let eligible: Bool

    init(_ facts: Records, operation: UUID, at time: Int64) throws {
        guard let intent = facts.intents.first(where: { $0.operation == operation }) else { throw DuskError.notFound }
        revision = facts.revision
        cutoff = time
        self.intent = intent
        supersededBy = facts.dispatch.successors[operation]
        replaces = facts.dispatch.successors.first { $0.value == operation }?.key
        binding = facts.binding(intent)?.id
        uses = facts.uses.filter { $0.operation == operation }
        stopped = facts.dispatch.stopped.contains(operation)
        attempts = facts.dispatch.attempts.filter { $0.operation == operation }
        retryPermissions = facts.dispatch.retryPermissions.filter { $0.operation == operation }
        pendingControls = attempts.filter(facts.requiresControl).map(\.id)
        clarificationRequired = attempts.contains(where: \.needsClarification)
        possibleDuplication = attempts.contains(where: \.possiblyDuplicated)
        confirmedDuplication = attempts.contains { $0.independentEffect?.effect == .duplicate }
            || attempts.filter(\.verified).count > 1
        if facts.dispatchAllowed(operation, at: time), facts.dispatch.canStart(operation, at: time),
           let grant = facts.binding(intent), case .assignment(let scope) = grant.scope,
           let task = try? facts.task(scope.task), let selection = try? facts.selection(task.selection) {
            let order = facts.startOrder(
                for: intent, grant: grant, scope: scope, choice: selection, task: task,
                attempt: intent.operation, authorityRevision: facts.authorityRevision)
            eligible = (try? order.validateStartEnvelopeHeadroom()) != nil
        } else {
            eligible = false
        }
    }
}

extension Portfolio {
    func inspect(_ request: OwnerRequest, caller: String, time: Int64) throws -> Reply {
        guard caller == OwnerID.current, request.command.readsOnly, request.requestID == nil else {
            throw DuskError.unauthorized
        }
        let id: UUID?
        if request.input.isEmpty { id = nil }
        else { id = try Wire.decode(UUID.self, from: request.input) }
        switch request.command {
        case .operation:
            guard let id else { throw DuskError.invalidInput }
            let view = try OperationInspection(load(), operation: id, at: time)
            return Reply(.inspection, "Committed operation view.", revision: view.revision, payload: try Wire.encode(view))
        case .receipt:
            guard let id, let result = try receipt(id) else { throw DuskError.notFound }
            return result
        case .status, .authority, .task:
            guard request.command != .status || id == nil, request.command != .task || id != nil
            else { throw DuskError.invalidInput }
            let data = try Inspection(load(), id: id, time: time)
            return Reply(.inspection, "Committed portfolio view.", revision: data.revision, payload: try Wire.encode(data))
        default: throw DuskError.invalidInput
        }
    }
}
