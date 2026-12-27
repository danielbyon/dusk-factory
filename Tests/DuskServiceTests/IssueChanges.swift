import CryptoKit
import CustomDump
import DuskInterface
@testable import DuskService
import Foundation
import Testing

@Suite struct IssueChanges {
    @Test(arguments: ["session", "binding", "reference", "bytes", "history", "predated", "future"])
    func checkedSourceMustMatchTheOriginalTurn(_ mismatch: String) throws {
        var fixture = try AdmissionFixture()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        fixture.time = 120
        fixture.repository = AdmissionFixture.stub(title: "Changed")
        try fixture.refresh()
        let relay = try fixture.relay(.noImpact)
        let role = AdmissionFixture.owner
        let source = RoleBinding(orchestrator: mismatch == "session" ? "session-78" : role.orchestrator,
                                 roleReference: mismatch == "binding" ? "assignment/78" : role.roleReference)
        let bytes = try Wire.encode(relay.record) + (mismatch == "bytes" ? Data([10]) : Data())
        let at: Int64 = mismatch == "predated" ? 119 : mismatch == "future" ? 121 : 120
        try fixture.fixture.reference.retainTurn(
            relay.record, source: source, reference: mismatch == "reference" ? "session-77/turn/121" : nil,
            verifiedAt: at, historyID: mismatch == "history" ? UUID() : nil, bytes: bytes)
        let task = try fixture.task
        #expect(try fixture.submit(.recordAssessment(relay)).message == DuskError.held.rawValue)
        #expect(try fixture.task == task)
        #expect(try fixture.records.assessments.isEmpty)
        #expect(try !fixture.gate().verified)
    }

    @Test func independentFingerprintVectors() {
        // Independently derived from the two big-endian lengths and the raw UTF-8 bytes.
        let cases: [(String, String?, String)] = [
            ("ab", "c", "601d5476e2ccfe2c87a2bba7a322659734a05749d5b5aa781f513e4912db0d5f"),
            ("a", "bc", "3fafa1cf2f19a7c1129beb20cf0983f73a489a221fc0dd2f16d1be292d089205"),
            ("é\r\n", " ", "f6f194672d3732fddf74b88402faea685cbb3deef03262136d756527058321aa"),
            ("é\r\n", nil, "090296d16fc5ec4bcc00d133055e211bc5d6429c18a44d49c76ac3a1328bebcf"),
            ("é\r\n", "", "b5a4e5d2c5c422c2dbc682a62c01711d2754040550328279fb4bdf974895b7e2"),
        ]
        for (title, body, expected) in cases {
            #expect(IssueDigest.fingerprint(title: title, body: body) == expected)
        }
        #expect(IssueDigest.fingerprint(title: "e\u{301}", body: "") != IssueDigest.fingerprint(title: "é", body: ""))
    }

    @Test(arguments: [Assessment.Finding.noImpact, .material])
    func independentEditsAndReassessment(_ finding: Assessment.Finding) async throws {
        let disk: Fixture
        let issued: Intent
        let original: ReviewTask
        let title = "Title marker — never persisted"
        let body = "Body marker — never persisted"
        do {
            var fixture = try AdmissionFixture()
            try fixture.admit()
            original = try fixture.task
            disk = fixture.fixture
            #expect(try fixture.submit(fixture.assignment()).kind == .committed)
            issued = try #require(fixture.records.intents.first)
            #expect(try fixture.gate().verified)
            fixture.repository = AdmissionFixture.stub(title: title)
            fixture.time = 110
            try fixture.refresh()
            #expect(try !fixture.gate().verified)
            #expect(try fixture.task.baseline?.issue == original.baseline?.issue)
            #expect(try fixture.task.baseline?.changes == 1)
            #expect(try fixture.task.revision == 2)
            #expect(try fixture.task.agreement == original.agreement)
            let obsolete = try fixture.relay(.noImpact)
            try disk.reference.retainTurn(obsolete.record)
            fixture.repository = AdmissionFixture.stub(title: title, body: body)
            fixture.time = 120
            #expect(try fixture.submit(.recordAssessment(obsolete)).message == DuskError.stale.rawValue)
            #expect(try fixture.task.baseline?.changes == 2)
            #expect(try fixture.records.assessments.isEmpty)
        }
        do {
            var current = try AdmissionFixture(disk)
            current.repository = AdmissionFixture.stub(title: title, body: body)
            current.time = 130
            try current.refresh()
            #expect(try current.task.baseline?.changes == 2)
            #expect(try current.records.obligations.count == 2)
            let selection = try current.selection
            #expect(try current.task.baseline?.lastChangeAt == 120)
            var predated = current
            predated.time = 119
            let earlier = try predated.relay(finding)
            try disk.reference.retainTurn(earlier.record)
            #expect(try current.submit(.recordAssessment(earlier)).message == DuskError.stale.rawValue)
            let submitted = try current.relay(finding)
            let verification = try disk.reference.retainTurn(submitted.record)
            let wrong = try current.relay(finding, author: RoleBinding(
                orchestrator: "invented", roleReference: "assignment/77"))
            #expect(try current.submit(.recordAssessment(wrong)).kind == .refused)
            #expect(try current.selection == selection)
            let substituted = AssessmentRelay(path: wrong.path, record: submitted.record)
            #expect(try current.submit(.recordAssessment(substituted)).kind == .refused)
            #expect(try current.selection == selection)
            #expect(try !current.gate().verified)
            #expect(try current.submit(.recordAssessment(submitted)).kind == .committed)
            #expect(try current.records.assessments.count == 1)
            #expect(try current.records.assessments.first?.verification?.digest == verification)
            #expect(try current.records.assessments.first?.verification?.checkedAt == 130)
            #expect(try current.task.baseline?.assessedAt == 130)
            #expect(try current.task.baseline?.revision == 2)
            #expect(try current.task.agreementRevision == 1)
            #expect(try current.task.agreement == original.agreement)
            let snapshot = await current.snapshot()
            #expect(!snapshot.contains(title) && !snapshot.contains(body))
            let bytes = try Data(contentsOf: disk.file)
            #expect(bytes.range(of: Data(title.utf8)) == nil)
            #expect(bytes.range(of: Data(body.utf8)) == nil)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.time = 140
        #expect(try reopened.gate().verified == (finding == .noImpact))
        expectNoDifference(try reopened.records.intents, [issued])
        #expect(try reopened.records.uses.filter { $0.grant == issued.permission }.count == 1)
        reopened.time = 500
        #expect(try !reopened.gate().verified)
        reopened.time = 150
        #expect(try reopened.submit(.revoke(Revocation(grant: issued.permission))).kind == .committed)
        #expect(try !reopened.gate().verified)
        expectNoDifference(try reopened.records.intents, [issued])
    }
}

extension AdmissionFixture {
    func refresh() throws {
        let command = try Refresh(selection: selection.id)
        #expect(try submit(.refresh(command)).kind == .committed)
    }

    func relay(_ finding: Assessment.Finding, author: RoleBinding = owner) throws -> AssessmentRelay {
        let active = try task
        let evidence = try Assessment(
            task: active.id, revision: active.revision, agreementRevision: active.agreementRevision,
            issue: #require(selection.observation.issue), author: author,
            assessmentReference: "session-77/turn/\(time)", assessedAt: time, finding: finding,
            rationale: "Scope examined against the accepted criteria.", affected: [.review])
        let path = fixture.root.appendingPathComponent(UUID().uuidString)
        try Wire.encode(evidence).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        return AssessmentRelay(path: path.path, record: evidence)
    }
}

extension PortfolioReference {
    /// Stand in for the Owner's independent read of the source turn. The role comes from
    /// the fixture assignment. Each source reference gets one private, write-once record.
    @discardableResult
    func retainTurn(
        _ original: Assessment, source: RoleBinding = AdmissionFixture.owner,
        reference: String? = nil, placement: String? = nil, verifiedAt: Int64? = nil,
        historyID: UUID? = nil, bytes: Data? = nil
    ) throws -> String {
        func digest(_ data: Data) -> String {
            SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        let turn = try CheckedTurn(
            history: historyID ?? history, source: source, reference: reference ?? original.assessmentReference,
            checkedAt: verifiedAt ?? original.assessedAt, original: bytes ?? Wire.encode(original))
        let key = digest(Data((placement ?? original.assessmentReference).utf8))
        let file = URL(fileURLWithPath: directory).appendingPathComponent("verified-" + key + ".json")
        let data = try Wire.encode(turn)
        try data.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return digest(data)
    }
}
