import CustomDump
import DuskInterface
@testable import DuskService
import Foundation
import Testing

struct RunningFixture: Sendable {
    let source: RepositoryFixture
    let reference: PortfolioReference
    let initialization: Reply
    var location: [String] { [reference.directory, reference.history.uuidString] }

    init() throws {
        let work = try RepositoryFixture()
        let root = try Fixture().root
        let process = try ControlledProcess(Fixture.executable("dusk"), ["service", "init", root.path],
                                            directory: work.folder, environment: work.environment)
        let result = try process.wait()
        try #require(result.status == 0, "Initialization failed: \(String(decoding: result.stderr, as: UTF8.self))")
        let receipt = try JSONDecoder().decode(Reply.self, from: result.stdout)
        let history = try #require(receipt.reference.flatMap(UUID.init(uuidString:)))
        reference = PortfolioReference(directory: root.path, history: history)
        initialization = receipt
        source = work
        #expect(String(decoding: result.stderr, as: UTF8.self).contains(history.uuidString))
        #expect(String(decoding: result.stderr, as: UTF8.self).contains(try #require(receipt.requestID).uuidString))
    }

    func launch(paused: Bool = false) throws -> ControlledProcess {
        try ControlledProcess(Fixture.executable("dusk"), ["service", "start"] + location + (paused ? ["--paused"] : []),
                              directory: source.folder, environment: source.environment)
    }

    func start(paused: Bool = false) throws -> ControlledProcess {
        let process = try launch(paused: paused)
        let deadline = ContinuousClock.now + .seconds(15)
        repeat {
            if !process.running {
                let outcome = try process.wait()
                Issue.record("Service exited early: \(String(decoding: outcome.stderr, as: UTF8.self))")
                throw DuskError.unavailable
            }
            let request = OwnerRequest(command: .status, input: Data())
            if let reply = try? OwnerChannel.perform(request, on: reference), reply.kind == .inspection {
                return process
            }
            Thread.sleep(forTimeInterval: 0.02)
        } while ContinuousClock.now < deadline
        _ = try process.wait(seconds: 3, stopping: true)
        Issue.record("No authenticated response from \(reference.directory)")
        throw DuskError.unavailable
    }

    func client(_ arguments: [String]) throws -> ToolResult {
        try ControlledProcess(Fixture.executable("dusk"), arguments, directory: source.folder,
                              environment: source.environment).wait()
    }

    @discardableResult
    func send(_ name: String, _ arguments: [String] = [], accepted: Bool = true) throws -> [String: Any] {
        let words = name.split(separator: " ").map(String.init)
        let result = try client(["--json"] + words + location + arguments)
        let reason = String(decoding: result.stderr, as: UTF8.self)
        try #require(result.status == (accepted ? 0 : 1),
                     "CLI \(name) failed: \(reason) \(String(decoding: result.stdout, as: UTF8.self))")
        return try result.output()
    }

    @discardableResult
    func change(_ command: String, _ value: some Encodable, accepted: Bool = true) throws -> Reply {
        let name = UUID().uuidString
        try source.write(name, String(decoding: Wire.encode(value), as: UTF8.self))
        let result = try send(command, [source.folder.appendingPathComponent(name).path], accepted: accepted)
        return try JSONDecoder().decode(Reply.self, from: JSONSerialization.data(withJSONObject: result))
    }

    func inspect(_ name: String = "status", _ id: UUID? = nil) throws -> Inspection {
        let fields = try send(name, id.map { [$0.uuidString] } ?? [])
        let payload = try #require(fields["payload"])
        return try JSONDecoder().decode(Inspection.self, from: JSONSerialization.data(withJSONObject: payload))
    }

    func receipt(_ request: UUID) throws -> Reply {
        let fields = try send("receipt", [request.uuidString])
        return try JSONDecoder().decode(Reply.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    func admit() throws -> Reply {
        try send("project register", ["0", source.settingsFile.path])
        let scope = SelectionScope(project: "review", candidates: [source.candidate], exclusions: [])
        let expiration = Int64(Date().timeIntervalSince1970) + 3600
        let selectionGrant = try Permission(expected: inspect().expected, scope: scope, validUntil: expiration, useLimit: 1)
        let chosen = try change("authorize-selection", selectionGrant)
        let grant = try #require(chosen.reference.flatMap(UUID.init(uuidString:)))
        let choice = try Choice(expected: inspect().expected, project: "review", grant: grant)
        try change("select", choice)
        let view = try inspect()
        #expect(view.managedCount == 0)
        let selection = try #require(view.pending.first?.selection)
        let request = AdmissionScope(selection: selection.id, revision: selection.revision, head: source.head,
                                     agreement: AdmissionFixture.agreement)
        let admission = Permission(expected: view.expected, scope: request, validUntil: expiration, useLimit: 1)
        let decision = try change("authorize-admission", admission)
        let permit = try #require(decision.reference.flatMap(UUID.init(uuidString:)))
        return try change("admit", Admission(expected: inspect().expected, selection: selection.id,
                                             revision: selection.revision, grant: permit))
    }

    func authorize(_ view: Inspection) throws -> Reply {
        let task = try #require(view.reviews.first?.task)
        let scope = AssignmentScope(task: task.id, revision: task.revision, head: source.head,
                                    recipient: task.agreement.responsible, responsibility: .readOnlyReview,
                                    evidence: task.agreement.evidence)
        let permit = Permission(expected: view.expected, scope: scope,
                                validUntil: Int64(Date().timeIntervalSince1970) + 3600, useLimit: 1)
        return try change("authorize-assignment", permit)
    }

    func checkNoWorker() throws {
        #expect(!FileManager.default.fileExists(atPath: source.folder.appendingPathComponent("worker").path))
        let reads = try source.read("reads")
        #expect(reads.contains("links7") && !reads.contains("unexpected"))
    }
}

@Suite struct ReviewJourney {
    @Test func beforeAndAfterPermissionInThreeProcesses() throws {
        let fixture = try RunningFixture()
        let first = try fixture.start()
        let admission = try fixture.admit()
        let view = try fixture.inspect()
        let task = try #require(view.reviews.first?.task)
        #expect(view.appliedSettings == fixture.source.settings)
        #expect(task.agreement == AdmissionFixture.agreement)
        #expect(task.effectiveSettings == view.projects.first)
        #expect(task.prerequisites.isEmpty)
        #expect(view.managedCount == 1)
        #expect(view.reviews.first?.authorized.evidence == "Missing assignment grant.")
        #expect(view.reviews.first?.intents.isEmpty == true)
        #expect(view.grants.count == 2 && view.uses.count == 2)
        let human = try fixture.client(["task", "show"] + fixture.location + [task.id.uuidString])
        #expect(String(decoding: human.stdout, as: UTF8.self).contains(task.agreement.objective))
        #expect(try first.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()

        let second = try fixture.start()
        let after = try fixture.inspect("task show", task.id)
        expectNoDifference(after.reviews.first?.task, task)
        expectNoDifference(after.reviews.first?.obligations, view.reviews.first?.obligations)
        expectNoDifference(after.projects, view.projects)
        expectNoDifference(after.grants, view.grants)
        expectNoDifference(after.uses, view.uses)
        let admissionID = try #require(admission.requestID)
        expectNoDifference(try fixture.receipt(admissionID), admission)
        try fixture.change("refresh", Refresh(selection: task.selection))
        let before = try fixture.inspect("authority", task.id)
        #expect(before.reviews.first?.authorized.evidence == "Missing assignment grant.")
        #expect(before.reviews.first?.intents.isEmpty == true)
        try fixture.checkNoWorker()
        let authorized = try fixture.authorize(before)
        let committed = try fixture.inspect()
        let intent = try #require(committed.reviews.first?.intents.first)
        #expect(intent.delivery == .unsent)
        #expect(intent.operation.uuidString == authorized.reference)
        #expect(intent.permission == committed.grants.last?.id)
        #expect(committed.uses.last?.operation == intent.operation)
        #expect(committed.uses.last?.grant == intent.permission)
        #expect(try second.wait(stopping: true).status == 0)

        let third = try fixture.start()
        let reopened = try fixture.inspect()
        expectNoDifference(reopened.appliedSettings, view.appliedSettings)
        expectNoDifference(reopened.grants, committed.grants)
        expectNoDifference(reopened.uses, committed.uses)
        expectNoDifference(reopened.reviews.first?.task, task)
        expectNoDifference(reopened.reviews.first?.intents, [intent])
        expectNoDifference(reopened.reviews.first?.obligations, view.reviews.first?.obligations)
        let assignmentID = try #require(authorized.requestID)
        expectNoDifference(try fixture.receipt(assignmentID), authorized)
        expectNoDifference(try fixture.receipt(admissionID), admission)
        #expect(try fixture.inspect().revision == reopened.revision)
        #expect(try third.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }
}
