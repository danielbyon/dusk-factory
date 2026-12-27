import Darwin
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct DispatchMigration {
    /// Materialize only the predecessor's columns, keeping its launch
    /// identity. All later rows come from real admission transactions.
    private func predecessor(invalid: Bool = false) throws -> (PortfolioReference, Intent, Reply) {
        let old = try Fixture()
        let original: Intent
        let receipt: Reply
        let source: URL
        do {
            let f = try AdmissionFixture()
            try f.admit()
            receipt = try f.submit(f.assignment())
            original = try #require(f.records.intents.first)
            source = f.fixture.file
        }
        let history = try DatabaseQueue(path: source.path).read { db in
            try #require(try String.fetchOne(db, sql: "SELECT history FROM portfolio"))
        }
        let directory = old.root.path
        let reference = try PortfolioReference(directory: directory, history: #require(UUID(uuidString: history)))
        let owner = try Ownership(directory, create: true)
        let descriptor = try FileIdentity.openPrivate(old.file.path, flags: O_RDWR | O_CREAT | O_EXCL)
        close(descriptor)
        let db = try DatabaseQueue(path: old.file.path)
        try Schema.migrator(reference: reference, initialization: old.initialization, predecessor: true).migrate(db)
        try db.write { db in
            try db.execute(sql: "ATTACH DATABASE ? AS sample", arguments: [source.absoluteString + "?mode=ro"])
            try db.execute(sql: """
                UPDATE portfolio SET revision=(SELECT revision FROM sample.portfolio),
                    authorityRevision=(SELECT authorityRevision FROM sample.portfolio),
                    settingsRevision=(SELECT settingsRevision FROM sample.portfolio);
                INSERT INTO receipts SELECT * FROM sample.receipts WHERE revision>1;
                """)
            for table in ["settings", "projects", "selections", "aliases", "tasks", "obligations", "grants",
                          "grantUses", "outbox", "evidence", "assessments"] {
                try db.execute(sql: "INSERT INTO \(table) SELECT * FROM sample.\(table)")
            }
            if invalid { try db.execute(sql: "UPDATE receipts SET normalized=x'00' WHERE revision=2") }
            try Schema.validate(db, reference: reference, allowUpgrade: true)
        }
        try db.close()
        try owner.verify(directory)
        return (reference, original, receipt)
    }

    @Test func upgradePreservesUnsentIdentityAndEntireReceiptHistory() throws {
        let (reference, intent, receipt) = try predecessor()
        do {
            let store = try Portfolio(reference)
            let facts = try store.load()
            #expect(facts.intents == [intent])
            #expect(facts.dispatch.provenUnsent(intent.operation))
            #expect(facts.dispatch.attempts.isEmpty && facts.dispatch.reservations.isEmpty)
            #expect(try store.receipt(#require(receipt.requestID)) == receipt)
            #expect(facts.revision == receipt.revision)
            let claim = try facts.nextClaim(at: 101, id: UUID(), capacity: 1, supports: { _ in true })
            #expect(claim?.attempt.operation == intent.operation)
            #expect(claim?.attempt.order.permission == intent.permission)
        }
        let second = try Portfolio(reference)
        #expect(try second.load().intents == [intent])
        #expect(try second.receipt(#require(receipt.requestID)) == receipt)
    }

    @Test func existingPrivateJournalStillRequiresTheOriginalHistory() throws {
        let fixture = try Fixture()
        let original = try fixture.create().load()
        let path = fixture.file.path + "-journal"
        let fd = try FileIdentity.openPrivate(path, flags: O_RDWR | O_CREAT | O_EXCL)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try file.write(contentsOf: Data(count: 4096))
        try file.close()
        let reopened = try Portfolio(fixture.reference)
        #expect(try reopened.load() == original)
    }

    @Test func changedAttemptCannotAcquireAnInventedDispositionOnReopen() throws {
        let file: Fixture
        do {
            let f = try AdmissionFixture()
            try f.admit()
            try f.submit(f.assignment())
            var altered = try f.claim()
            altered.verifiedAt = 101
            let bytes = try Wire.encode(altered)
            try f.portfolio.database.write { db in
                try db.execute(sql: "UPDATE attempts SET body=?", arguments: [bytes])
            }
            file = f.fixture
        }
        #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
    }

    @Test func incompatiblePredecessorStopsBeforeAnyMigration() throws {
        let (reference, _, _) = try predecessor(invalid: true)
        let file = URL(fileURLWithPath: reference.directory).appendingPathComponent("portfolio.sqlite")
        let bytes = try Data(contentsOf: file)
        #expect(throws: DuskError.incompatible) { try Portfolio(reference) }
        #expect(try Data(contentsOf: file) == bytes)
    }
}
