import ConcurrencyExtras
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import GRDBSnapshotTesting
import SnapshotTesting
import Testing

/// Only repository observations, IDs and time are controlled. Decisions and transactions
/// below are the same ones used by the service's reducer and persistence effect.
struct AdmissionFixture: Sendable {
    static let name = "example/review"
    static let head = String(repeating: "a", count: 64)
    static let tree = String(repeating: "b", count: 64)
    static let item = Candidate(item: name + "#7", requirements: [])
    static let owner = RoleBinding(orchestrator: "session-77", roleReference: "assignment/77")
    static let agreement = Agreement(
        objective: "Review rejection of missing input", exclusions: ["No changes"],
        criteria: ["Missing input fails"], evidence: ["Exit status and exact head"],
        decisions: ["Read-only"], unresolvedDecisions: [], responsible: owner)
    static let settings = Settings(
        format: 1, account: "example",
        projects: [ProjectSettings(id: "review", repository: name, checkout: "/fixture")])
    static let project = Project(
        id: "review", repository: Repository(id: 99, name: name, defaultBranch: "main"),
        primaryBranch: "main", account: "example",
        checkout: Checkout(
            host: "Mac", root: "/fixture", gitDirectory: "/fixture/.git", commonDirectory: "/fixture/.git",
            branch: "topic", origin: "https://github.com/" + name, commit: head, tree: tree),
        routing: Routing(model: "default", effort: "high"))

    let fixture: Fixture
    let portfolio: Portfolio
    private let ids: UUIDGenerator = .incrementing
    var time: Int64 = 100
    private var source: RepositoryClient = stub()
    private var samples: LockIsolated<UInt64>?

    // A copied fixture can supply a different response to an overlapping read.
    // Both readers still share the order of the original history.
    var repository: RepositoryClient {
        get {
            var client = source
            if let samples {
                client.sample = { samples.withValue { $0 += 1; return $0 } }
            }
            return client
        }
        set { source = newValue }
    }

    /// Use only with scripted observations. Git fixtures keep the live uptime source.
    static func scripted(_ existing: Fixture? = nil) throws -> Self {
        var fixture = try Self(existing)
        fixture.samples = LockIsolated(0)
        return fixture
    }

    init(_ existing: Fixture? = nil) throws {
        fixture = try existing ?? Fixture()
        portfolio = try existing == nil ? fixture.create() : Portfolio(fixture.reference)
    }

    static func stub(
        title: String = "Review", body: String? = "Terms", verified: Bool = true,
        state: Target.State = .open, project: Project = project
    ) -> RepositoryClient {
        RepositoryClient(register: { _, _ in [project] }, observe: { mapped, candidate, _, _ in
            let number = try GitHubItem(candidate.pullRequest ?? candidate.item).number
            let issue = IssueDigest(
                id: "issue-\(number + 10)", number: number + 10,
                digest: IssueDigest.fingerprint(title: title, body: body))
            let target = Target(
                repository: 99, pullID: "pull-\(number)", number: number,
                base: PullSide(repository: 99, name: name, branch: "main", commit: head, tree: tree),
                head: PullSide(repository: 99, name: name, branch: "topic", commit: head, tree: tree),
                checkout: mapped.checkout, issueID: issue.id, state: state)
            let check = Check(
                requirement: "example/review#22", result: "Deliver patch", verified: verified,
                evidence: verified ? "PR merged" : "Issue closed, delivery missing", next: "Check delivery.")
            return ReviewObservation(
                target: target, created: "2026-02-01T00:00:00Z", issue: issue, prerequisites: [check])
        })
    }

    func install(in values: inout DependencyValues) {
        values.bind(portfolio, date: .constant(Date(timeIntervalSince1970: Double(time))), uuid: ids)
        values.repositoryClient = repository
    }

    var environment: RequestEffects {
        get throws {
            try withDependencies(install) { try RequestEffects() }
        }
    }

    var records: Records { get throws { try portfolio.load() } }
    var expected: Preconditions { get throws { try records.expected } }
    var selection: Selection { get throws { try #require(records.selections.first) } }
    var task: ReviewTask { get throws { try #require(records.tasks.first) } }

    func prepare(_ change: Change, id: UUID = UUID(), newID: UUID = UUID()) throws -> Prepared {
        let instruction = try Instruction(caller: OwnerID.current, request: id, change: change)
        let current = try records
        return Prepared(
            instruction: instruction, current: current,
            findings: repository.discover(instruction, in: current, portfolio: portfolio.reference, at: time),
            time: time, newID: newID, operation: UUID())
    }

    @discardableResult
    func submit(_ change: Change, id: UUID = UUID(), newID: UUID = UUID()) throws -> Reply {
        let input = try prepare(change, id: id, newID: newID)
        guard case .recorded(let reply, _) = try environment.persist(input.decide()) else {
            throw DuskError.stale
        }
        return reply
    }

    func register() throws {
        let change = try Registration(
            history: fixture.reference.history, revision: records.settingsRevision,
            path: "/settings.json", settings: Self.settings)
        #expect(try submit(.register(change)).kind == .committed)
    }

    func select(_ candidate: Candidate = item) throws {
        let input = try Choice(expected: expected, project: "review", candidate: candidate)
        #expect(try submit(.select(input)).kind == .committed)
    }

    func delegate(
        _ candidates: [Candidate], until: Int64 = 500, id: UUID = UUID(),
        exclusions: [String] = [], limit: Int = 1
    ) throws -> UUID {
        let scope = SelectionScope(project: "review", candidates: candidates, exclusions: exclusions)
        let grant = try Permission(expected: expected, scope: scope, validUntil: until, useLimit: limit)
        #expect(try submit(.authorizeSelection(grant), newID: id).kind == .committed)
        return id
    }

    func delegated(_ id: UUID) throws -> Change {
        try .select(Choice(expected: expected, project: "review", grant: id))
    }

    func allowAdmission() throws -> Admission {
        let choice = try selection
        let scope = AdmissionScope(
            selection: choice.id, revision: choice.revision, head: choice.target.head.commit,
            agreement: Self.agreement)
        let grant = try Permission(expected: expected, scope: scope, validUntil: 500, useLimit: 1)
        let id = UUID()
        #expect(try submit(.authorizeAdmission(grant), newID: id).kind == .committed)
        return try Admission(expected: expected, selection: choice.id, revision: choice.revision, grant: id)
    }

    func admit() throws {
        try register()
        try select()
        let admission = try allowAdmission()
        #expect(try submit(.admit(admission)).kind == .committed)
    }

    func assignment(recipient: RoleBinding = owner, evidence: [String] = agreement.evidence) throws -> Change {
        let value = try task
        let scope = AssignmentScope(
            task: value.id, revision: value.revision, head: value.target.head.commit, recipient: recipient,
            responsibility: .readOnlyReview, evidence: evidence)
        return try .authorizeAssignment(Permission(expected: expected, scope: scope, validUntil: 500, useLimit: 1))
    }

    func gate() throws -> Check { try records.assignmentGate(task, selection: selection, at: time) }

    func snapshot() async -> String {
        await withCheckedContinuation { continuation in
            Snapshotting<DatabaseQueue, String>.dumpContent().snapshot(portfolio.database).run {
                continuation.resume(returning: $0)
            }
        }
    }
}
