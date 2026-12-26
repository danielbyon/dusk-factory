import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

extension Fixture {
    static func executable(_ name: String) -> URL {
        #if DEBUG
        let configuration = "debug"
        #else
        let configuration = "release"
        #endif
        return URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/\(configuration)/\(name)")
    }
}

@Suite struct IncompatiblePortfolio {
    @Test(arguments: [
        "DROP TABLE assessments",
        "ALTER TABLE portfolio RENAME COLUMN history TO oldHistory",
        "ALTER TABLE receipts RENAME COLUMN reply TO oldReply",
        "UPDATE portfolio SET initialization='invalid'",
        "UPDATE receipts SET reply=x'80'",
        "INSERT INTO projects VALUES ('invalid', 44, x'80')",
    ])
    func refuseBeforeMutation(_ damage: String) throws {
        let fixture = try Fixture()
        do {
            let first = try fixture.create()
            try first.database.write { db in try db.execute(sql: damage) }
        }
        let before = try Data(contentsOf: fixture.file)
        let process = try ControlledProcess(
            Fixture.executable("dusk-service"),
            ["start", fixture.root.path, fixture.reference.history.uuidString, "--paused"],
            directory: fixture.root.deletingLastPathComponent())
        let reply = try process.wait(seconds: 5)
        #expect(reply.status == 1)
        #expect(reply.stdout.isEmpty)
        #expect(try Data(contentsOf: fixture.file) == before)
    }
}
