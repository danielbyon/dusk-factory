import DuskInterface
import Foundation

struct Preconditions: Codable, Equatable, Sendable {
    let history: UUID
    let settings: Int
    let authority: Int
}

struct Registration: Codable, Sendable {
    let history: UUID
    let revision: Int
    let path: String
    let settings: Settings
}

struct Permission<Scope: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    let expected: Preconditions
    let scope: Scope
    let validUntil: Int64
    let useLimit: Int
}

struct Choice: Codable, Sendable {
    let expected: Preconditions
    let project: String
    var candidate: Candidate?
    var grant: UUID?
}

struct Admission: Codable, Sendable {
    let expected: Preconditions
    let selection: UUID
    let revision: Int
    let grant: UUID
}

struct Refresh: Codable, Sendable {
    let selection: UUID
    // Only the authenticated Owner can supply or correct evidence for an existing pending delivery.
    var revision: Int?
    var requirements: [Requirement]?
}

struct Replacement: Codable, Sendable {
    let predecessor: UUID
    let permission: Permission<AssignmentScope>
}

struct StopOperation: Codable, Sendable {
    let operation: UUID
    var attempt: UUID?
}

struct RetryPermission: Codable, Equatable, Sendable {
    let expected: Preconditions
    let operation: UUID
    let attempt: UUID
    let validUntil: Int64
    let acknowledgeDuplicate: Bool
}

struct Revocation: Codable, Sendable { let grant: UUID }

/// Decode only the fields of the named operation. Transport credentials and caller-supplied
/// identifiers never form part of the authorization input.
enum Change: Codable, Sendable {
    case register(Registration)
    case authorizeSelection(Permission<SelectionScope>)
    case select(Choice)
    case authorizeAdmission(Permission<AdmissionScope>)
    case admit(Admission)
    case authorizeAssignment(Permission<AssignmentScope>)
    case recordAssessment(AssessmentRelay)
    case refresh(Refresh)
    case revoke(Revocation)
    case replaceAssignment(Replacement)
    case stop(StopOperation)
    case authorizeRetry(RetryPermission)
    case pause
    case resume(Preconditions)

    init(_ request: OwnerRequest) throws {
        let input = request.input
        switch request.command {
        case .register: self = .register(try Wire.decode(Registration.self, from: input))
        case .authorizeSelection:
            self = .authorizeSelection(try Wire.decode(Permission<SelectionScope>.self, from: input))
        case .select: self = .select(try Wire.decode(Choice.self, from: input))
        case .authorizeAdmission:
            self = .authorizeAdmission(try Wire.decode(Permission<AdmissionScope>.self, from: input))
        case .admit: self = .admit(try Wire.decode(Admission.self, from: input))
        case .authorizeAssignment:
            self = .authorizeAssignment(try Wire.decode(Permission<AssignmentScope>.self, from: input))
        case .recordAssessment: self = .recordAssessment(try Wire.decode(AssessmentRelay.self, from: input))
        case .refresh: self = .refresh(try Wire.decode(Refresh.self, from: input))
        case .revoke: self = .revoke(try Wire.decode(Revocation.self, from: input))
        case .replaceAssignment: self = .replaceAssignment(try Wire.decode(Replacement.self, from: input))
        case .stop: self = .stop(try Wire.decode(StopOperation.self, from: input))
        case .authorizeRetry: self = .authorizeRetry(try Wire.decode(RetryPermission.self, from: input))
        case .pause:
            guard input.isEmpty else { throw DuskError.invalidInput }
            self = .pause
        case .resume: self = .resume(try Wire.decode(Preconditions.self, from: input))
        case .status, .authority, .task, .receipt, .operation: throw DuskError.invalidInput
        }
    }

    var expected: Preconditions? {
        switch self {
        case .authorizeSelection(let item): item.expected
        case .select(let item): item.expected
        case .authorizeAdmission(let item): item.expected
        case .admit(let item): item.expected
        case .authorizeAssignment(let item): item.expected
        case .resume(let expected): expected
        case .replaceAssignment(let change): change.permission.expected
        case .authorizeRetry(let permit): permit.expected
        case .pause, .stop, .refresh, .register, .revoke, .recordAssessment: nil
        }
    }
}

struct Instruction: Sendable {
    let caller: String
    let request: UUID
    let change: Change
    let normalized: Data

    init(caller: String, request: UUID, change: Change) throws {
        if caller != OwnerID.current {
            guard caller == OwnerID.reconciler, case .refresh(let input) = change,
                  input.requirements == nil else { throw DuskError.unauthorized }
        }
        self.caller = caller
        self.request = request
        self.change = change
        normalized = try Wire.encode(change)
    }
}
