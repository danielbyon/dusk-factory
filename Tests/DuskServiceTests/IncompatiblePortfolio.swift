import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

private final class TestProducts: NSObject {}

extension Fixture {
    /// SwiftPM puts the executables beside this test bundle, including in custom scratch paths.
    static func executable(_ name: String) -> URL {
        let products = Bundle(for: TestProducts.self).bundleURL.deletingLastPathComponent()
        return products.appendingPathComponent(name)
    }
}

@Suite struct IncompatiblePortfolio {
    @Test func pauseLaunchCannotStandInForACommandReceipt() throws {
        let fixture: Fixture
        do {
            let original = try AdmissionFixture()
            fixture = original.fixture
            let reply = try original.submit(.pause)
            try #require(reply.revision == 2)
            let substitution = try Wire.encode(Launch.paused(fixture.reference))
            try original.portfolio.database.write { db in
                try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=2", arguments: [substitution])
            }
        }
        try #require(throws: DuskError.incompatible) { try Portfolio(fixture.reference) }
        try assertPausedStartRefused(fixture)
    }

    @Test(arguments: [
        "UPDATE receipts SET reply=x'80' WHERE revision=2",
        "UPDATE receipts SET normalized=x'80' WHERE revision=2",
        "UPDATE receipts SET request='invalid' WHERE revision=2",
        "UPDATE receipts SET caller='worker' WHERE revision=2",
        "UPDATE receipts SET reply=(SELECT reply FROM receipts WHERE revision=1) WHERE revision=2",
        "DELETE FROM receipts WHERE revision=2",
        "DELETE FROM receipts WHERE revision=3",
    ])
    func damagedLaterReceiptStopsOpening(_ damage: String) throws {
        let fixture = try Fixture()
        do {
            let first = try fixture.create()
            try #require(first.startPaused(request: UUID()).revision == 2)
            try #require(first.startPaused(request: UUID()).revision == 3)
            try first.database.write { db in try db.execute(sql: damage) }
            try #require(first.receipt(fixture.initialization)?.revision == 1)
        }
        let bytes = try Data(contentsOf: fixture.file)
        try #require(throws: DuskError.incompatible) { try Portfolio(fixture.reference) }
        #expect(try Data(contentsOf: fixture.file) == bytes)
        try assertPausedStartRefused(fixture)
    }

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
        try assertPausedStartRefused(fixture)
    }

    private func assertPausedStartRefused(_ fixture: Fixture) throws {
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
