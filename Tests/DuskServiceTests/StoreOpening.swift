import Darwin
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import SQLite3
import Testing

/// Keep disposable portfolios under the package build directory. Short paths also leave room
/// for the Unix socket when the package itself is in a linked worktree.
struct Fixture {
    let root: URL
    let reference: PortfolioReference
    let initialization = UUID()

    init(suffix: String = "") throws {
        let package = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let run = ProcessInfo.processInfo.environment["DUSK_TEST_RUN"] ?? "runs"
        guard !run.isEmpty, run.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw DuskError.unsafePath
        }
        let base = package.appendingPathComponent(".build").appendingPathComponent(run)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.appendingPathComponent(String(UUID().uuidString.prefix(10)) + suffix)
        reference = PortfolioReference(directory: root.path, history: UUID())
    }

    var file: URL { root.appendingPathComponent("portfolio.sqlite") }

    func create() throws -> Portfolio {
        try Portfolio(reference, initialize: initialization)
    }
}

@Suite struct StoreOpening {
    @Test func openAndRecover() throws {
        let fixture = try Fixture(suffix: " #?%é")
        let pause = UUID()
        let receipt: Reply
        do {
            let first = try fixture.create()
            print("Test product directory", Fixture.executable("dusk").deletingLastPathComponent().path)
            print("Linked SQLite", String(cString: sqlite3_libversion()))
            #expect(try first.receipt(fixture.initialization)?.reference == fixture.reference.history.uuidString)
            #expect(throws: DuskError.busy) { try Portfolio(fixture.reference) }
            receipt = try first.startPaused(request: pause)
            #expect(throws: DuskError.conflict) { try first.startPaused(request: fixture.initialization) }
        }
        let second = try Portfolio(fixture.reference)
        #expect(try second.receipt(pause) == receipt)
        #expect(try second.startPaused(request: pause) == receipt)
        #expect(throws: (any Error).self) { try fixture.create() }
    }

    @Test func descriptorCannotProlongOwnershipAfterRelease() throws {
        let fixture = try Fixture()
        let duplicate: Int32
        do {
            let owner = try Ownership(fixture.root.path, create: true)
            #expect(fcntl(owner.descriptor, F_GETFD) & FD_CLOEXEC != 0)
            // A child between fork and exec retains the same open file description.
            duplicate = fcntl(owner.descriptor, F_DUPFD_CLOEXEC, 0)
            try #require(duplicate >= 0)
            #expect(throws: DuskError.busy) { try Ownership(fixture.root.path, create: false) }
            withExtendedLifetime(owner) {}
        }
        defer { close(duplicate) }
        let replacement = try Ownership(fixture.root.path, create: false)
        #expect(fcntl(duplicate, F_GETFD) >= 0)
        withExtendedLifetime(replacement) {}
    }

    @Test func disappearanceBeforeWritableOpenCannotCreateAFile() throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let saved = fixture.root.appendingPathComponent("preserved")
        #expect(throws: (any Error).self) {
            try Portfolio(fixture.reference) {
                try FileManager.default.moveItem(at: fixture.file, to: saved)
            }
        }
        #expect(FileManager.default.fileExists(atPath: saved.path))
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
        #expect(throws: (any Error).self) { try Portfolio(fixture.reference) }
        #expect(!FileManager.default.fileExists(atPath: fixture.file.path))
    }

    @Test func replacementAndWrongHistory() throws {
        let a = try Fixture()
        let b = try Fixture()
        _ = try a.create()
        _ = try b.create()
        let original = try Data(contentsOf: a.file)
        let replacement = try Data(contentsOf: b.file)
        let incorrect = PortfolioReference(directory: b.root.path, history: a.reference.history)
        #expect(throws: DuskError.wrongHistory) { try Portfolio(incorrect) }
        #expect(throws: (any Error).self) {
            try Portfolio(a.reference) {
                try FileManager.default.moveItem(at: a.file, to: a.root.appendingPathComponent("preserved"))
                try FileManager.default.copyItem(at: b.file, to: a.file)
            }
        }
        #expect(try Data(contentsOf: a.file) == replacement)
        #expect(try Data(contentsOf: b.file) == replacement)
        #expect(try Data(contentsOf: a.root.appendingPathComponent("preserved")) == original)
    }

    @Test func rejectUnsafeDirectoryAndMovedLockBeforeWrites() throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let before = try Data(contentsOf: fixture.file)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o750], ofItemAtPath: fixture.root.path)
        #expect(throws: DuskError.unsafePath) { try Portfolio(fixture.reference) }
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.root.path)
        let open = try Portfolio(fixture.reference)
        let lock = fixture.root.appendingPathComponent("owner.lock")
        try manager.moveItem(at: lock, to: fixture.root.appendingPathComponent("old.lock"))
        #expect(throws: DuskError.unsafePath) { try open.startPaused(request: UUID()) }
        #expect(try Data(contentsOf: fixture.file) == before)
        #expect(!manager.fileExists(atPath: lock.path))
    }

    @Test func unsafeFilesAndUnsupportedMigration() throws {
        let fixture = try Fixture()
        do {
            let portfolio = try fixture.create()
            try portfolio.database.write { db in
                try db.execute(sql: "INSERT INTO grdb_migrations VALUES ('unknown')")
            }
        }
        let original = try Data(contentsOf: fixture.file)
        #expect(throws: DuskError.incompatible) { try Portfolio(fixture.reference) }
        #expect(try Data(contentsOf: fixture.file) == original)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.file.path)
        #expect(throws: DuskError.unsafePath) { try Portfolio(fixture.reference) }
        #expect(try Data(contentsOf: fixture.file) == original)
    }

    @Test func writableURIWithReadOnlyHandleIsUnsafe() throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let identity = try FileIdentity.check(fixture.file.path)
        let before = try Data(contentsOf: fixture.file)
        let manager = FileManager.default
        try manager.setAttributes([.posixPermissions: 0o400], ofItemAtPath: fixture.file.path)
        let queue = try DatabaseQueue(path: fixture.file.absoluteString + "?mode=rw")
        // Restore the mode after SQLite has fallen back, so the connection check alone must
        // catch the read-only handle. The URI mode and the current file identity both match.
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fixture.file.path)
        try queue.read { db in
            let handle = try #require(db.sqliteConnection)
            try #require(sqlite3_db_readonly(handle, "main") == 1)
            #expect(throws: DuskError.unsafeOpen) {
                try Portfolio.verifyConnection(db, path: fixture.file.path, identity: identity, writable: true)
            }
        }
        #expect(try Data(contentsOf: fixture.file) == before)
    }

    @Test func rejectLiteralAndReadOnlyFallback() throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let path = fixture.file.path
        let identity = try FileIdentity.check(path)
        var config = Configuration()
        config.readonly = true
        for name in [path, fixture.file.absoluteString + "?mode=ro"] {
            let queue = try DatabaseQueue(path: name, configuration: config)
            _ = try queue.read { db in
                #expect(throws: DuskError.unsafeOpen) {
                    try Portfolio.verifyConnection(db, path: path, identity: identity, writable: true)
                }
            }
        }
    }
}
