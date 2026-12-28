import Darwin
import DuskInterface
import Foundation
import GRDB
import SQLite3
import os

/// Keep the lock file across restarts. Unlinking a locked inode would let a second service
/// lock a different file at the same path. Only the initializer may create either file.
final class Ownership: Sendable {
    let descriptor: Int32
    let directory: FileIdentity
    let lock: FileIdentity

    init(_ root: String, create: Bool) throws {
        if create {
            guard !root.utf8.contains(0), root.hasPrefix("/") else { throw DuskError.unsafePath }
            let parent = (root as NSString).deletingLastPathComponent
            guard FileIdentity.canonical(parent),
                  !(root as NSString).lastPathComponent.isEmpty,
                  ![".", ".."].contains((root as NSString).lastPathComponent)
            else { throw DuskError.unsafePath }
            if mkdir(root, 0o700) != 0, errno != EEXIST { throw DuskError.unsafePath }
        }
        directory = try FileIdentity.directory(root)
        if create, try !FileManager.default.contentsOfDirectory(atPath: root).isEmpty {
            throw DuskError.incompatible
        }
        let path = root + "/owner.lock"
        if !create { try FileIdentity.check(path) }
        let fd = try FileIdentity.openPrivate(path, flags: O_RDWR | (create ? O_CREAT | O_EXCL : 0))
        do {
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                throw errno == EWOULDBLOCK ? DuskError.busy : DuskError.unsafePath
            }
            lock = try FileIdentity.check(fd, matches: FileIdentity.check(path))
            descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }

    func verify(_ root: String) throws {
        guard try FileIdentity.directory(root) == directory,
              try FileIdentity.check(root + "/owner.lock") == lock else { throw DuskError.unsafePath }
    }

    deinit {
        // A concurrent fork can briefly retain the open file description until exec closes it.
        // Explicitly release the lock at the end of ownership, even in that window.
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
}

/// GRDB opens writable connections with SQLITE_OPEN_CREATE. Before requesting one, prove that
/// this library parses URI parameters on a read-only connection to the original file. Then
/// mode=rw forbids creation even if the file disappears between the two opens.
final class Portfolio: Sendable {
    let reference: PortfolioReference
    let database: DatabaseQueue
    let handoff = HandoffGate()
    // The database queue publishes this projection only at commit. Normal
    // reads can use it without replaying receipts under the handoff lock.
    let proofHolds: OSAllocatedUnfairLock<DispatchLedger.ProofHolds>

    func readRecords(_ db: Database) throws -> Records {
        try Records(db, proofHolds: proofHolds.withLock { $0 })
    }
    private let ownership: Ownership
    private let identity: FileIdentity

    init(
        _ reference: PortfolioReference, initialize request: UUID? = nil,
        afterPreflight: () throws -> Void = {}
    ) throws {
        let root = reference.directory
        let ownership = try Ownership(root, create: request != nil)
        let path = root + "/portfolio.sqlite"
        if request != nil {
            let file = try FileIdentity.openPrivate(path, flags: O_RDWR | O_CREAT | O_EXCL)
            close(file)
        }
        let identity = try FileIdentity.check(path)
        let uri = URL(fileURLWithPath: path, isDirectory: false).absoluteString
        guard uri.hasPrefix("file:///") else { throw DuskError.unsafeOpen }
        var configuration = Configuration()
        configuration.readonly = true
        let journal = try Self.sidecar(path)
        // A hot rollback journal makes a normal read-only query fail. In that
        // case use the immutable handle only to prove URI handling. SQLite
        // must recover the journal before we read any portfolio facts.
        let mode = journal == nil ? "?mode=ro" : "?mode=ro&immutable=1"
        let preflight = try DatabaseQueue(path: uri + mode, configuration: configuration)
        try preflight.read { db in
            try Self.verifyConnection(db, path: path, identity: identity, writable: false)
            if request == nil && journal == nil {
                try Schema.validate(db, reference: reference, allowUpgrade: true)
            }
        }
        try preflight.close()
        try afterPreflight()
        try ownership.verify(root)
        guard try FileIdentity.check(path) == identity, try Self.sidecar(path) == journal
        else { throw DuskError.unsafeOpen }
        let database = try DatabaseQueue(path: uri + "?mode=rw")
        try database.read { db in
            try Self.verifyConnection(db, path: path, identity: identity, writable: true)
            if request == nil { try Schema.validate(db, reference: reference, allowUpgrade: true) }
        }
        // Decode the existing portfolio before even a paused launch can mutate it.
        let holds: DispatchLedger.ProofHolds
        if request == nil {
            holds = try database.read { db in
                let records = try Records(db, proofHolds: [:])
                do {
                    let holds = try Receipts.validateHistory(db, reference: reference, records: records)
                    try records.validateOperations(db)
                    return holds
                } catch is DuskError {
                    throw DuskError.incompatible
                }
            }
        } else {
            holds = [:]
        }
        proofHolds = OSAllocatedUnfairLock(initialState: holds)
        try Schema.migrator(reference: reference, initialization: request).migrate(database)
        try database.read { db in
            try Schema.validate(db, reference: reference)
            try Records(db, proofHolds: holds).validateOperations(db)
        }
        self.reference = reference
        self.ownership = ownership
        self.database = database
        self.identity = identity
    }

    private static func sidecar(_ path: String) throws -> FileIdentity? {
        var info = stat()
        for suffix in ["-wal", "-shm"] {
            guard lstat(path + suffix, &info) != 0, errno == ENOENT else { throw DuskError.unsafePath }
        }
        if lstat(path + "-journal", &info) == 0 { return try FileIdentity.check(path + "-journal") }
        guard errno == ENOENT else { throw DuskError.unsafePath }
        return nil
    }

    deinit {
        try? database.close()
        withExtendedLifetime(ownership) {}
    }

    static func verifyConnection(
        _ db: Database, path: String, identity: FileIdentity, writable: Bool
    ) throws {
        guard let handle = db.sqliteConnection,
              let filename = sqlite3_db_filename(handle, "main"),
              let mode = sqlite3_uri_parameter(filename, "mode"),
              String(cString: mode) == (writable ? "rw" : "ro"),
              sqlite3_db_readonly(handle, "main") == (writable ? 0 : 1),
              String(cString: filename).utf8.elementsEqual(path.utf8),
              try FileIdentity.check(path) == identity
        else { throw DuskError.unsafeOpen }
        var moved: Int32 = 1
        guard sqlite3_file_control(handle, "main", SQLITE_FCNTL_HAS_MOVED, &moved) == SQLITE_OK,
              moved == 0 else { throw DuskError.unsafeOpen }
    }

    func verifyOwnership(_ db: Database) throws {
        try ownership.verify(reference.directory)
        try Self.verifyConnection(
            db, path: reference.directory + "/portfolio.sqlite", identity: identity, writable: true)
    }

    func receipt(_ id: UUID) throws -> Reply? {
        try database.read { db in
            try verifyOwnership(db)
            return try Receipts.find(db, caller: OwnerID.current, id: id)
        }
    }

    /// Run before publishing a socket or scheduling startup reconciliation. A lost reply may
    /// refer to a pause the Owner has already lifted, so replay must leave the current state alone.
    func startPaused(request: UUID) throws -> Reply {
        try handoff.serialized {
            try pauseBeforeStartup(request)
        }
    }

    private func pauseBeforeStartup(_ request: UUID) throws -> Reply {
        let normalized = try Wire.encode(Launch.paused(reference))
        return try database.write { db in
            try verifyOwnership(db)
            if let original = try Receipts.find(db, caller: OwnerID.current, id: request, normalized: normalized) {
                return original
            }
            let revision = try Int.fetchOne(db, sql: """
                UPDATE portfolio SET revision=revision+1, authorityRevision=authorityRevision+1,
                    paused=1 WHERE singleton=1 RETURNING revision
                """)
            try db.execute(sql: "UPDATE operations SET eligibleSince=NULL")
            let receipt = Reply(.committed, "Portfolio paused.", requestID: request, revision: revision)
            try Receipts.insert(db, caller: OwnerID.current, normalized: normalized, reply: receipt)
            return receipt
        }
    }
}
