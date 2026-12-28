import CryptoKit
import DuskInterface
import Foundation

struct Routing: Codable, Equatable, Sendable {
    var model: String?
    var effort: String?
    var tier: String?

    /// Each field falls back independently. A missing value inherits the host default.
    static func resolve(_ choices: Routing?...) -> Self {
        let values = choices.compactMap { $0 }
        return Self(
            model: values.compactMap(\.model).first,
            effort: values.compactMap(\.effort).first,
            tier: values.compactMap(\.tier).first)
    }
}

struct Settings: Codable, Equatable, Sendable {
    let format: Int
    let account: String
    var defaults: Routing?
    var orchestrator: Routing?
    let projects: [ProjectSettings]
    var preventIdleSleep: Bool?
}

struct ProjectSettings: Codable, Equatable, Sendable {
    let id: String
    let repository: String
    let checkout: String
    var primaryBranch: String?
    var account: String?
    var defaults: Routing?
    var orchestrator: Routing?
}

struct Repository: Codable, Equatable, Sendable {
    let id: Int64
    let name: String
    let defaultBranch: String
}

struct Checkout: Codable, Equatable, Sendable {
    let host: String
    let root: String
    let gitDirectory: String
    let commonDirectory: String
    let branch: String
    let origin: String
    let commit: String
    let tree: String
}

struct Project: Codable, Equatable, Sendable {
    let id: String
    let repository: Repository
    let primaryBranch: String
    let account: String
    let checkout: Checkout
    let routing: Routing
}

/// A linked merge proves one typed outcome. A free-form result describes a separate
/// obligation and stays visible even when somebody supplies a PR alongside it.
struct Requirement: Codable, Equatable, Sendable {
    static let limit = 32
    enum Outcome: String, Codable, Sendable { case mergedDelivery }

    let issue: String
    var outcome: Outcome?
    var result: String?
    var delivery: String?
    var head: String?
}

struct Candidate: Codable, Equatable, Sendable {
    let item: String
    var pullRequest: String?
    var requirements: [Requirement]
    var priority: Int?
    var order: Int?
}

struct IssueDigest: Codable, Equatable, Sendable {
    let id: String
    let number: Int
    let digest: String

    /// Hash the decoded bytes without normalizing Unicode or line endings. UInt64.max
    /// represents an explicit null body. Missing fields are rejected by the API decoder.
    static func fingerprint(title: String, body: String?) -> String {
        var hash = SHA256()
        for field in [title, body] {
            var size = (field.map { UInt64($0.utf8.count) } ?? UInt64.max).bigEndian
            withUnsafeBytes(of: &size) { hash.update(bufferPointer: $0) }
            if let field { hash.update(data: Data(field.utf8)) }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct PullSide: Codable, Equatable, Sendable {
    let repository: Int64
    let name: String
    let branch: String
    let commit: String
    let tree: String
}

/// The accepted target keeps both sides of the PR and the physical mapping at the cutoff.
struct Target: Codable, Equatable, Sendable {
    let repository: Int64
    let pullID: String
    let number: Int
    let base: PullSide
    let head: PullSide
    let checkout: Checkout
    let issueID: String?
    enum State: Codable, Equatable, Sendable { case open, merged(commit: String) }
    let state: State

    var aliases: [String] {
        ["pull:" + pullID] + (issueID.map { ["issue:" + $0] } ?? [])
    }
}

struct Check: Codable, Equatable, Sendable {
    let requirement: String
    let result: String
    let verified: Bool
    let evidence: String
    let next: String
    var outcome: Requirement.Outcome?
    var issueID: String?
    var delivery: Delivery?
    // Only compare this sample with reads that overlapped the same writer's proof.
    var proofReadOrder: UInt64?

    static func pendingDelivery(_ key: String, issueID: String?, reason: String) -> Self {
        Check(requirement: key, result: "Linked merged delivery", verified: false, evidence: reason,
              next: "Refresh with the linked merged PR and its verified head.",
              outcome: .mergedDelivery, issueID: issueID)
    }

    /// Bind the nominated PR as soon as it is identified. Only a complete
    /// delivery proof pins a head. A pending nomination can still correct it.
    struct Delivery: Codable, Equatable, Sendable {
        let item: String
        let id: String
        let head: String?
        var merge: String?

        // Keep the immutable merge across a pending recheck. The public
        // representation already carries it in a successful check's evidence.
        static let storing = CodingUserInfoKey(rawValue: "dusk.storingDelivery")!

        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(item, forKey: .item)
            try c.encode(id, forKey: .id)
            try c.encodeIfPresent(head, forKey: .head)
            if encoder.userInfo[Self.storing] as? Bool == true {
                try c.encodeIfPresent(merge, forKey: .merge)
            }
        }

        static func evidence(item: String, head: String, merge: String) -> String {
            "\(item) at \(head) merged as \(merge)"
        }

        /// Older records carry the merge only in the canonical delivery evidence.
        func verifiedMerge(in evidence: String) throws -> String {
            let merge = evidence.split(separator: " ").last.map(String.init) ?? ""
            guard let head, merge.isObjectID, evidence == Self.evidence(item: item, head: head, merge: merge)
            else { throw DuskError.incompatible }
            return merge
        }

        func conflicts(with other: Self) -> Bool {
            guard item == other.item else { return false }
            if id != other.id { return true }
            if let head, let next = other.head, head != next { return true }
            if let merge, let next = other.merge, merge != next { return true }
            return false
        }
    }
}

struct ReviewObservation: Codable, Equatable, Sendable {
    let target: Target
    let created: String
    var issue: IssueDigest?
    var prerequisites: [Check]

    var ready: Bool { prerequisites.allSatisfy(\.verified) }

    /// A selection can have been refreshed by an earlier writer after admission.
    /// Compare its proof with the accepted task before trusting either a stored
    /// merge field or the earlier format's canonical delivery evidence.
    mutating func restoreVerifiedMerges(for selection: UUID, tasks: [ReviewTask]) throws {
        let task = tasks.first { $0.selection == selection && $0.target == target }
        for index in prerequisites.indices {
            let check = prerequisites[index]
            guard check.outcome == .mergedDelivery, var delivery = check.delivery,
                  let head = delivery.head else { continue }
            let accepted = task?.prerequisites.first {
                $0.verified && $0.outcome == .mergedDelivery && $0.requirement == check.requirement
                    && check.issueID != nil && $0.issueID == check.issueID
                    && $0.delivery?.item == delivery.item && $0.delivery?.id == delivery.id
                    && $0.delivery?.head == head
            }
            let observed = try check.verified ? delivery.verifiedMerge(in: check.evidence) : nil
            let pin = try accepted.map { try delivery.verifiedMerge(in: $0.evidence) }
            if let pin, [observed, delivery.merge].compactMap({ $0 }).contains(where: { $0 != pin }) {
                // The accepted merge constrains a fresh check. It cannot turn
                // contradictory or pending evidence into a verified delivery.
                prerequisites[index] = .pendingDelivery(check.requirement, issueID: check.issueID,
                    reason: "The recorded delivery conflicts with the accepted merge.")
            }
            delivery.merge = pin ?? delivery.merge ?? observed
            prerequisites[index].delivery = delivery
        }
    }
}

struct Selection: Codable, Equatable, Sendable {
    let id: UUID
    let project: String
    let grant: UUID?
    let target: Target
    let selectedAt: Int64
    var candidate: Candidate
    var revision: Int
    var observation: ReviewObservation
    var gap: DuskError?

    var reverseIssueNumber: Int? {
        guard candidate.pullRequest == nil, let number = observation.issue?.number,
              (try? GitHubItem(candidate.item).number) == number else { return nil }
        return number
    }

    var ready: Bool { gap == nil && observation.ready && observation.target == target }
}

struct RoleBinding: Codable, Equatable, Sendable {
    let orchestrator: String
    let roleReference: String
}

struct Agreement: Codable, Equatable, Sendable {
    let objective: String
    let exclusions: [String]
    let criteria: [String]
    let evidence: [String]
    let decisions: [String]
    let unresolvedDecisions: [String]
    let responsible: RoleBinding

    func validate() throws {
        let terms = [objective, responsible.orchestrator, responsible.roleReference]
            + exclusions + criteria + evidence + decisions
        guard !criteria.isEmpty, !exclusions.isEmpty, !evidence.isEmpty,
              unresolvedDecisions.isEmpty, terms.allSatisfy(\.isMeaningful)
        else { throw DuskError.invalidInput }
    }
}

extension String {
    var isMeaningful: Bool {
        !trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !utf8.contains(0)
    }
}

struct AssessmentBaseline: Codable, Equatable, Sendable {
    var issue: IssueDigest
    var revision: Int
    var assessedAt: Int64
    var lastChangeAt: Int64?
    var changes: Int = 0
    var materialHold: Bool = false
    // Two observed edits can restore the previous digest, even in the same second.
    // Only a checked assessment covers those observations.
    var assessedChanges: Int?

    // Compare only changes made by this writer since an in-flight job took
    // its snapshot. This monotonic reading has no meaning across launches.
    var issueReadOrder: UInt64?

    var pendingChanges: Bool { changes != (assessedChanges ?? 0) }
}

struct ReviewTask: Codable, Equatable, Sendable {
    let id: UUID
    let selection: UUID
    let target: Target
    let agreement: Agreement
    let agreementRevision: Int
    let prerequisites: [Check]
    let settingsRevision: Int
    let effectiveSettings: Project
    let admissionGrant: UUID
    let acceptedAt: Int64
    var revision: Int
    var baseline: AssessmentBaseline?

    func needsAssessment(_ selection: Selection) -> Bool {
        baseline?.issue != selection.observation.issue || baseline?.pendingChanges == true
            || baseline?.materialHold == true
    }
}

struct Obligation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case review, reassessment }
    enum Disposition: String, Codable, Sendable { case required, verified }
    let task: UUID
    let kind: Kind
    let trigger: String
    let scope: Target
    let dependencies: [String]
    let responsible: RoleBinding
    let evidence: [String]
    let gatedAction: String
    let nextCheck: String
    let disposition: Disposition
}

struct Assessment: Codable, Equatable, Sendable {
    enum Finding: String, Codable, Sendable { case noImpact, material }
    let task: UUID
    let revision: Int
    let agreementRevision: Int
    let issue: IssueDigest
    let author: RoleBinding
    let assessmentReference: String
    let assessedAt: Int64
    let finding: Finding
    let rationale: String
    let affected: [Obligation.Kind]
}

struct AssessmentRelay: Codable, Sendable {
    let path: String
    let record: Assessment
}

struct AttributedAssessment: Codable, Equatable, Sendable {
    struct Verification: Codable, Equatable, Sendable {
        let checkedAt: Int64
        let digest: String
    }

    let submittedBy: String
    let sourceDigest: String
    let record: Assessment
    var verification: Verification?
}
