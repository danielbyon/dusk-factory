import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct ProtocolChecks {
    @Test func malformedInputCannotAssertOwnerIdentityOrCreatePermission() throws {
        let valid = try Wire.encode(OwnerRequest(command: .status, input: Data()))
        let withRole = Data(#"{"command":"status","input":"","role":"owner"}"#.utf8)
        #expect(try Wire.decode(OwnerRequest.self, from: valid).command == .status)
        #expect(throws: DuskError.invalidInput) { try Wire.decode(OwnerRequest.self, from: withRole) }
        let repeated = Data(#"{"command":"pause","command":"status","input":""}"#.utf8)
        #expect(throws: DuskError.invalidInput) { try Wire.decode(OwnerRequest.self, from: repeated) }
        let extra = Data(#"{"format":1,"account":"example","projects":[],"grant":"all"}"#.utf8)
        #expect(throws: DuskError.invalidInput) { try Wire.decode(Settings.self, from: extra) }
        #expect(throws: DuskError.invalidInput) { try Wire.decode(Settings.self, from: Data([0xff])) }
        let fixture = try AdmissionFixture()
        let before = try fixture.records
        let request = OwnerRequest(command: .pause, input: Data(), requestID: UUID())
        let forged = Job(id: UUID(), caller: "worker", request: request, reply: { _ in })
        #expect(throws: DuskError.unauthorized) { try fixture.environment.prepare(forged) }
        #expect(throws: DuskError.invalidInput) {
            try Change(OwnerRequest(command: .pause, input: withRole, requestID: UUID()))
        }
        #expect(throws: DuskError.unauthorized) {
            try fixture.portfolio.inspect(OwnerRequest(command: .status, input: Data()), caller: "worker", time: 0)
        }
        #expect(try fixture.records == before)
    }

    @Test func settingsAndInspectionAreIndependentOfAcceptedTerms() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        let accepted = try fixture.task
        let current = try fixture.records
        let original = try fixture.assignment()
        let project = AdmissionFixture.project
        fixture.repository = AdmissionFixture.stub(project: Project(
            id: project.id, repository: project.repository, primaryBranch: project.primaryBranch,
            account: project.account, checkout: project.checkout, routing: Routing(model: "changed")))
        try fixture.register()
        #expect(try fixture.task == accepted)
        #expect(try fixture.records.settingsRevision == current.settingsRevision + 1)
        #expect(try fixture.records.projects.first?.routing.model == "changed")
        #expect(try fixture.submit(original).message == DuskError.stale.rawValue)
        let wrong = Registration(history: UUID(), revision: 2, path: "/input", settings: AdmissionFixture.settings)
        #expect(try fixture.submit(.register(wrong)).message == DuskError.wrongHistory.rawValue)
        let before = try fixture.records
        for command in [OwnerCommand.status, .authority, .task, .receipt] {
            let data: Data
            switch command {
            case .receipt: data = try Wire.encode(fixture.fixture.initialization)
            case .task: data = try Wire.encode(accepted.id)
            default: data = Data()
            }
            let request = OwnerRequest(command: command, input: data)
            let result = try fixture.portfolio.inspect(request, caller: OwnerID.current, time: fixture.time)
            #expect(result.kind == (command == .receipt ? .committed : .inspection))
        }
        #expect(try fixture.records == before)
    }

    @Test func unknownSettingsDoNotChangeHistoryAndFailedInputRemainsVisible() throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        let initial = try fixture.records
        fixture.repository = RepositoryClient(
            register: { _, _ in throw DuskError.invalidInput }, observe: { _, _, _, _ in throw DuskError.observation })
        let input = Registration(history: initial.history, revision: initial.settingsRevision,
                                 path: "/unavailable", settings: AdmissionFixture.settings)
        #expect(try fixture.submit(.register(input)).kind == .refused)
        #expect(try fixture.records.settingsRevision == initial.settingsRevision)
        #expect(try fixture.submit(fixture.assignment()).kind == .refused)
        #expect(try fixture.selection.gap == .observation)
        #expect(try fixture.records.intents.isEmpty)
        #expect(try fixture.records.obligations == initial.obligations)
        fixture.repository = AdmissionFixture.stub()
        try fixture.refresh()
        #expect(try fixture.selection.gap == nil)
    }

    @Test func configurationCannotGrantOrExpandScope() throws {
        let settings = AdmissionFixture.settings
        let malformed = [
            #"{"format":1,"account":"example","projects":[],"workflow":"run"}"#,
            #"{"format":1,"account":"example","projects":[],"grants":[]}"#,
            #"{"format":1,"account":"example","projects":[],"orchestrator":{"authority":true}}"#,
        ]
        for json in malformed {
            #expect(throws: DuskError.invalidInput) { try Wire.decode(Settings.self, from: Data(json.utf8)) }
        }
        #expect(try Wire.decode(Settings.self, from: Wire.encode(settings)) == settings)
        let incomplete = Agreement(
            objective: "Review", exclusions: ["No edits"], criteria: [], evidence: ["Log"],
            decisions: [], unresolvedDecisions: ["Scope"], responsible: AdmissionFixture.owner)
        #expect(throws: DuskError.invalidInput) { try incomplete.validate() }
    }

    @Test func wrongIDsAndChangedPreconditions() throws {
        let fixture = try AdmissionFixture()
        try fixture.admit()
        let id = UUID()
        let input = try fixture.assignment()
        let saved = try fixture.submit(input, id: id)
        #expect(try fixture.submit(input, id: id) == saved)
        let replacement = try fixture.assignment()
        #expect(throws: DuskError.conflict) { try fixture.submit(replacement, id: id) }
        let caller = try Instruction(caller: OwnerID.reconciler, request: id,
                                     change: .refresh(Refresh(selection: fixture.selection.id)))
        #expect(try fixture.portfolio.lookup(caller) == nil)
        #expect(throws: DuskError.unauthorized) {
            try Instruction(caller: OwnerID.reconciler, request: id, change: input)
        }
        #expect(try fixture.records.intents.count == 1)
    }
}
