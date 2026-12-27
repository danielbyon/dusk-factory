import DuskInterface
import Foundation
import GRDB

/// Only explicit initialization can install the first migration. The history and first receipt
/// share its transaction, so a partially created file never qualifies as a live portfolio.
enum Schema {
    static let applicationID = 0x4455534B

    static func migrator(
        reference: PortfolioReference?, initialization: UUID?, predecessor: Bool = false
    ) -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("portfolio") { db in
            try db.execute(sql: """
                PRAGMA application_id = \(applicationID);
                CREATE TABLE portfolio(
                    singleton INTEGER PRIMARY KEY CHECK(singleton = 1),
                    history TEXT NOT NULL, owner TEXT NOT NULL, initialization TEXT NOT NULL,
                    revision INTEGER NOT NULL, settingsRevision INTEGER NOT NULL,
                    authorityRevision INTEGER NOT NULL, paused INTEGER NOT NULL CHECK(paused IN (0,1))
                ) STRICT;
                CREATE TABLE receipts(
                    caller TEXT NOT NULL, request TEXT NOT NULL, normalized BLOB NOT NULL,
                    revision INTEGER NOT NULL UNIQUE, reply BLOB NOT NULL,
                    PRIMARY KEY(caller, request)
                ) STRICT;
                CREATE TABLE settings(revision INTEGER PRIMARY KEY, body BLOB NOT NULL) STRICT;
                CREATE TABLE projects(
                    id TEXT PRIMARY KEY, repository INTEGER NOT NULL UNIQUE, body BLOB NOT NULL
                ) STRICT;
                CREATE TABLE selections(
                    id TEXT PRIMARY KEY, project TEXT NOT NULL REFERENCES projects,
                    object TEXT NOT NULL, body BLOB NOT NULL, UNIQUE(project, object)
                ) STRICT;
                CREATE TABLE aliases(
                    project TEXT NOT NULL REFERENCES projects, object TEXT NOT NULL,
                    selection TEXT NOT NULL REFERENCES selections, PRIMARY KEY(project, object)
                ) STRICT;
                CREATE TABLE tasks(
                    id TEXT PRIMARY KEY, selection TEXT NOT NULL UNIQUE REFERENCES selections,
                    body BLOB NOT NULL
                ) STRICT;
                CREATE TABLE obligations(
                    task TEXT NOT NULL REFERENCES tasks, kind TEXT NOT NULL, body BLOB NOT NULL,
                    PRIMARY KEY(task, kind)
                ) STRICT;
                CREATE TABLE grants(
                    id TEXT PRIMARY KEY, project TEXT NOT NULL REFERENCES projects, body BLOB NOT NULL
                ) STRICT;
                CREATE TABLE grantUses(
                    permission TEXT NOT NULL REFERENCES grants, operation TEXT NOT NULL UNIQUE,
                    body BLOB NOT NULL, PRIMARY KEY(permission, operation)
                ) STRICT;
                CREATE TABLE outbox(
                    operation TEXT PRIMARY KEY REFERENCES grantUses(operation),
                    task TEXT NOT NULL REFERENCES tasks, permission TEXT NOT NULL REFERENCES grants,
                    body BLOB NOT NULL
                ) STRICT;
                CREATE TABLE evidence(
                    revision INTEGER PRIMARY KEY REFERENCES receipts(revision), body BLOB NOT NULL
                ) STRICT;
                CREATE TABLE assessments(
                    revision INTEGER PRIMARY KEY REFERENCES receipts(revision),
                    task TEXT NOT NULL REFERENCES tasks, body BLOB NOT NULL
                ) STRICT;
                """)
            guard let initialization, let reference else { return }
            let owner = OwnerID.current
            try db.execute(
                sql: "INSERT INTO portfolio VALUES (1, ?, ?, ?, 1, 0, 0, 0)",
                arguments: [reference.history.uuidString, owner, initialization.uuidString])
            let receipt = Reply(
                .committed, "Portfolio initialized.", requestID: initialization,
                reference: reference.history.uuidString, revision: 1)
            try Receipts.insert(
                db, caller: owner, normalized: Wire.encode(Launch.initialize(reference)), reply: receipt)
        }
        if !predecessor {
            migrator.registerMigration("dispatch") { db in
                try db.execute(sql: """
                    CREATE TABLE operations(
                        operation TEXT PRIMARY KEY REFERENCES outbox,
                        task TEXT NOT NULL REFERENCES tasks,
                        successor TEXT UNIQUE REFERENCES outbox DEFERRABLE INITIALLY DEFERRED,
                        stopped INTEGER REFERENCES receipts(revision),
                        eligibleSince INTEGER
                    ) STRICT;
                    CREATE UNIQUE INDEX currentIntent ON operations(task) WHERE successor IS NULL;
                    INSERT INTO operations(operation, task) SELECT operation, task FROM outbox;
                    CREATE TABLE renewals(
                        permission TEXT PRIMARY KEY REFERENCES grants, operation TEXT NOT NULL REFERENCES operations,
                        revision INTEGER NOT NULL UNIQUE REFERENCES receipts(revision), body BLOB NOT NULL
                    ) STRICT;
                    CREATE TABLE attempts(
                        id TEXT PRIMARY KEY, operation TEXT NOT NULL REFERENCES operations,
                        revision INTEGER NOT NULL UNIQUE REFERENCES receipts(revision),
                        current INTEGER NOT NULL CHECK(current IN (0,1)), body BLOB NOT NULL
                    ) STRICT;
                    CREATE UNIQUE INDEX singleClaim ON attempts(operation) WHERE current=1;
                    CREATE TABLE reservations(
                        resource TEXT PRIMARY KEY, attempt TEXT NOT NULL REFERENCES attempts,
                        kind TEXT NOT NULL CHECK(kind IN ('slot','writer'))
                    ) STRICT;
                    CREATE TABLE retries(
                        predecessor TEXT PRIMARY KEY REFERENCES attempts,
                        revision INTEGER NOT NULL UNIQUE REFERENCES receipts(revision),
                        body BLOB NOT NULL, consumedBy TEXT UNIQUE REFERENCES attempts
                    ) STRICT;
                    CREATE TABLE workerEvents(
                        id TEXT PRIMARY KEY, attempt TEXT NOT NULL REFERENCES attempts,
                        sequence INTEGER NOT NULL CHECK(sequence>0), revision INTEGER NOT NULL REFERENCES receipts(revision),
                        body BLOB NOT NULL, UNIQUE(attempt, sequence)
                    ) STRICT;
                    """)
            }
        }
        return migrator
    }

    // A migration ID can survive a missing table, changed constraint or renamed column.
    // Compare the actual DDL with the same migrations in memory. No scratch database,
    // repair attempt or second migration ledger touches the selected directory.
    private static func definitions(_ db: Database) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT sql FROM sqlite_schema WHERE name NOT GLOB 'sqlite_*' ORDER BY type, name
            """)
    }

    private static let predecessorDefinitions = Result {
        let memory = try DatabaseQueue()
        try migrator(reference: nil, initialization: nil, predecessor: true).migrate(memory)
        return try memory.read(definitions)
    }

    private static let expectedDefinitions = Result {
        let memory = try DatabaseQueue()
        try migrator(reference: nil, initialization: nil).migrate(memory)
        return try memory.read(definitions)
    }

    static func validate(
        _ db: Database, reference: PortfolioReference, allowUpgrade: Bool = false
    ) throws {
        let sql = try definitions(db)
        let predecessor = try allowUpgrade && sql == predecessorDefinitions.get()
        let migrator = migrator(reference: reference, initialization: nil, predecessor: predecessor)
        guard try Int.fetchOne(db, sql: "PRAGMA application_id") == applicationID,
              try predecessor || sql == expectedDefinitions.get(),
              try !migrator.hasBeenSuperseded(db),
              try migrator.completedMigrations(db) == migrator.migrations,
              try String.fetchOne(db, sql: "PRAGMA quick_check(1)") == "ok",
              try Row.fetchOne(db, sql: "PRAGMA foreign_key_check") == nil,
              let row = try Row.fetchOne(db, sql: "SELECT * FROM portfolio WHERE singleton = 1")
        else { throw DuskError.incompatible }
        guard try row.decode(String.self, forColumn: "history") == reference.history.uuidString else { throw DuskError.wrongHistory }
        guard try row.decode(String.self, forColumn: "owner") == OwnerID.current,
              let request = UUID(uuidString: try row.decode(String.self, forColumn: "initialization")),
              let receipt = try Receipts.find(
                db, caller: OwnerID.current, id: request,
                normalized: Wire.encode(Launch.initialize(reference))),
              receipt.kind == .committed, receipt.reference == reference.history.uuidString,
              receipt.revision == 1 else { throw DuskError.incompatible }
    }
}

enum OwnerID {
    static let dispatcher = "service:dispatch"
    static let reconciler = "service:reconciliation"
    // The authenticated local controller survives a capability rotation. History is checked
    // independently, before a request can reach this caller's receipt namespace.
    static var current: String { "owner:\(geteuid()):local" }
}

enum Launch: Codable {
    case initialize(PortfolioReference)
    case paused(PortfolioReference)
}

enum Receipts {
    static func find(_ db: Database, caller: String, id: UUID, normalized: Data? = nil) throws -> Reply? {
        guard let row = try Row.fetchOne(
            db, sql: "SELECT * FROM receipts WHERE caller = ? AND request = ?",
            arguments: [caller, id.uuidString]) else { return nil }
        if let normalized, try row.decode(Data.self, forColumn: "normalized") != normalized {
            throw DuskError.conflict
        }
        return try disposition(row, id: id)
    }

    private static func disposition(_ row: Row, id: UUID) throws -> Reply {
        let data = try row.decode(Data.self, forColumn: "reply")
        let reply = try Wire.decode(Reply.self, from: data)
        guard reply.requestID == id, reply.revision == (try row.decode(Int.self, forColumn: "revision")),
              reply.kind == .committed || reply.kind == .refused, reply.payload == nil,
              reply.message.isMeaningful else { throw DuskError.incompatible }
        return reply
    }

    /// Every mutation, including a refusal, advances the revision and stores one receipt.
    /// Check the remaining sequence before paused start or reconciliation can append to it.
    /// Historical permissions and external evidence must never be evaluated again here.
    static func validateHistory(_ db: Database, reference: PortfolioReference, through revision: Int) throws {
        let rows = try Row.fetchCursor(db, sql: """
            SELECT receipts.*, evidence.revision IS NOT NULL AS hasDecision
            FROM receipts LEFT JOIN evidence USING (revision) ORDER BY receipts.revision
            """)
        let paused = try Wire.encode(Launch.paused(reference))
        var last = 0
        var latest: [UUID: String] = [:]
        while let row = try rows.next() {
            let number = try row.decode(Int.self, forColumn: "revision")
            guard number == last + 1 else { throw DuskError.incompatible }
            last = number
            if number == 1 { continue } // Schema.validate checks the original launch reference.
            let key = try row.decode(String.self, forColumn: "request")
            let caller = try row.decode(String.self, forColumn: "caller")
            let bytes = try row.decode(Data.self, forColumn: "normalized")
            guard let id = UUID(uuidString: key), id.uuidString == key else { throw DuskError.incompatible }
            let receipt = try disposition(row, id: id)
            // Launch receipts stand alone. Every ordinary decision has one evidence row.
            let hasDecision = try row.decode(Bool.self, forColumn: "hasDecision")
            if bytes == paused {
                guard !hasDecision, caller == OwnerID.current, receipt.kind == .committed, receipt.reference == nil
                else { throw DuskError.incompatible }
            } else if caller == OwnerID.dispatcher {
                guard hasDecision, receipt.kind == .committed, try db.tableExists("attempts"),
                      let body = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?",
                                                   arguments: [number]) else { throw DuskError.incompatible }
                let change = try Wire.decode(DispatchRecord.self, from: bytes)
                latest[change.key.attempt] = try change.validate(
                    in: db, history: reference.history, revision: number, receipt: receipt, evidence: body)
            } else {
                guard hasDecision else { throw DuskError.incompatible }
                let command = try Wire.decode(Change.self, from: bytes)
                let original = try Instruction(caller: caller, request: id, change: command)
                guard original.normalized == bytes else { throw DuskError.incompatible }
            }
        }
        guard last == revision else { throw DuskError.incompatible }
        if try db.tableExists("attempts") {
            let attempts = try Row.fetchCursor(db, sql: "SELECT body FROM attempts")
            while let row = try attempts.next() {
                let state = try row.body(Attempt.self)
                guard try latest.removeValue(forKey: state.id) == state.stateDigest else { throw DuskError.incompatible }
            }
        }
        guard latest.isEmpty else { throw DuskError.incompatible }
    }

    static func insert(_ db: Database, caller: String, normalized: Data, reply: Reply) throws {
        guard let id = reply.requestID, let revision = reply.revision else { throw DuskError.invalidInput }
        try db.execute(
            sql: "INSERT INTO receipts VALUES (?, ?, ?, ?, ?)",
            arguments: [caller, id.uuidString, normalized, revision, try Wire.encode(reply)])
    }
}
