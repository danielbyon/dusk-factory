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

    // Records decodes bodies in table order. Check their SQL identities before
    // using an ID as a dictionary key or treating a use as an authority receipt.
    private static func checkRowIdentities(_ db: Database, records: Records) throws {
        func match<T>(_ values: [T], _ sql: String, _ same: (Row, T) throws -> Bool) throws {
            let rows = try Row.fetchCursor(db, sql: sql)
            for value in values {
                guard let row = try rows.next(), try same(row, value) else { throw DuskError.incompatible }
            }
            guard try rows.next() == nil else { throw DuskError.incompatible }
        }
        try match(records.projects, "SELECT id,repository FROM projects ORDER BY id") { row, project in
            row["id"] == project.id && row["repository"] == project.repository.id
        }
        var aliases = [UUID: (project: String, remaining: Set<String>)]()
        try match(records.selections, "SELECT id,project,object FROM selections ORDER BY rowid") { row, choice in
            aliases[choice.id] = (choice.project, Set(choice.target.aliases))
            return row["id"] == choice.id.uuidString && row["project"] == choice.project
                && row["object"] == choice.target.pullID && choice.target == choice.observation.target
        }
        let links = try Row.fetchCursor(db, sql: "SELECT project,object,selection FROM aliases")
        while let link = try links.next() {
            let id = try link.id("selection")
            guard aliases[id]?.project == (link["project"] as String),
                  aliases[id]?.remaining.remove(link["object"]) != nil else { throw DuskError.incompatible }
        }
        guard aliases.values.allSatisfy({ $0.remaining.isEmpty }) else { throw DuskError.incompatible }
        try match(records.tasks, "SELECT id,selection FROM tasks ORDER BY rowid") { row, task in
            row["id"] == task.id.uuidString && row["selection"] == task.selection.uuidString
        }
        try match(records.grants, "SELECT id,project FROM grants ORDER BY rowid") { row, grant in
            row["id"] == grant.id.uuidString && row["project"] == grant.project
        }
        let original = records.uses.dropLast(records.dispatch.renewals.count)
        try match(Array(original), "SELECT permission,operation FROM grantUses ORDER BY rowid") { row, use in
            row["permission"] == use.grant.uuidString && row["operation"] == use.operation.uuidString
        }
    }

    /// Rebuild authority in receipt order. The current grant can be newer than
    /// an earlier claim, and a later revocation can name a superseded grant.
    private struct AssignmentHistory {
        var settings = 0
        var authority = 0
        var paused = false
        var admissions = Set<UUID>()
        private let assignedTasks: Set<UUID>
        var assessments: [UUID: (record: Assessment, count: Int, order: UInt64?)] = [:]
        // Keep the issue and its proofs by selection, the key used by linked reads.
        private var assignments: [UUID: (issue: IssueDigest?, checks: [String: Check])] = [:]
        private var issues: [UUID: LinkedIssue] = [:]
        private var windows: [UUID: SelectionWindow] = [:]
        // A refused refresh can arrive after another decision changed the selection.
        // Keep only the changes needed to check what its caller could nominate.
        private var timeline: [UUID: [(revision: Int, window: SelectionWindow)]] = [:]
        // A refused command can still persist a completed read that helps reconcile an older visit.
        private var confirmationReads: [UUID: [(revision: Int, read: Evidence.Confirmation)]] = [:]

        mutating func remember(_ evidence: Evidence, at revision: Int) {
            var ids = Set(evidence.rechecked)
            if let id = evidence.selection { ids.insert(id) }
            for id in ids {
                guard let window = windows[id], timeline[id]?.last?.window != window else { continue }
                timeline[id, default: []].append((revision, window))
            }
            for (id, read) in evidence.confirmations ?? [:] {
                confirmationReads[id, default: []].append((revision, read))
            }
        }

        private func confirmsInterruptedDelivery(
            _ partial: ObservationProgress, for choice: Selection, after sourceRevision: Int,
            before reductionRevision: Int, in live: SelectionWindow
        ) -> Bool? {
            guard partial.samePull(as: choice) else { return nil }
            var confirmation = Evidence.Confirmation()
            for saved in confirmationReads[choice.id] ?? []
                where saved.revision > sourceRevision && saved.revision < reductionRevision {
                confirmation.include(saved.read)
            }
            var superseded = false
            var unresolved = false
            if let issue = partial.issueReadOrder, let assessment = confirmation.assessment {
                // Only a later linked assessment settles the interrupted issue read.
                if assessment > issue { superseded = true }
            }
            // Check every live proof so one unresolved delivery cannot be hidden by another.
            for proof in live.checks where proof.verified {
                switch partial.dependencyConflict(with: proof, since: confirmation.deliveries) {
                case .none: break
                case .superseded: superseded = true
                case .unresolved: unresolved = true
                }
                switch persistedMergeConflict(with: proof, in: partial, confirmations: confirmation.deliveries) {
                case .none: break
                case .superseded: superseded = true
                case .unresolved: unresolved = true
                }
            }
            let checkoutConfirmed = (confirmationReads[choice.id] ?? []).contains { saved in
                guard saved.revision > sourceRevision && saved.revision < reductionRevision else { return false }
                if case .superseded = interruptedCheckoutConflict(partial, confirmation: saved.read, choice: choice) {
                    return true
                }
                return false
            }
            if checkoutConfirmed { superseded = true }
            if unresolved { return false }
            return superseded ? true : nil
        }

        // Persisted interrupted details omit the observed head. A matching pull
        // order can still settle a saved merge mismatch for the same delivery.
        private func persistedMergeConflict(
            with proof: Check, in partial: ObservationProgress,
            confirmations: [String: Evidence.Confirmation.Proof]?
        ) -> Findings.TargetConflict {
            guard let pin = proof.delivery, let currentMerge = pin.merge else { return .none }
            let conflicts = partial.dependencies.values.filter { detail in
                guard let observed = detail.delivery, let oldMerge = detail.merge else { return false }
                return observed.item == pin.item && observed.id == pin.id && oldMerge != currentMerge
            }
            guard !conflicts.isEmpty else { return .none }
            let confirmedPull = confirmations?.values.filter { $0.delivery == pin }.map(\.pull).max()
            for detail in conflicts {
                guard let failedPull = detail.pullReadOrder, let confirmedPull, confirmedPull > failedPull
                else { return .unresolved }
            }
            return .superseded
        }

        // One receipt must carry the ordered reads and any matching proof.
        private func interruptedCheckoutConflict(
            _ partial: ObservationProgress, confirmation: Evidence.Confirmation, choice: Selection
        ) -> Findings.TargetConflict {
            guard partial.samePull(as: choice), let fetch = confirmation.fetchStarted,
                  let confirmedIssue = confirmation.issue, let listing = confirmation.listing,
                  let checkout = confirmation.checkout,
                  fetch < confirmedIssue, confirmedIssue < listing, listing < checkout,
                  !partial.blockers.isEmpty, let issue = partial.issueReadOrder,
                  partial.blockers.keys.allSatisfy({ partial.dependencies[$0] != nil }) else { return .none }
            var lowerBounds = [issue]
            lowerBounds += [partial.repositoryReadOrder, partial.branchReadOrder, partial.reverseReadOrder,
                            partial.pullReadOrder, partial.linkReadOrder, partial.checkoutReadOrder].compactMap { $0 }
            for (key, detail) in partial.dependencies {
                if let listed = partial.blockers[key], listed != detail.issueID { return .none }
                guard detail.readOrder >= issue,
                      detail.failedItem == nil, detail.rejectedHead == nil else { return .none }
                lowerBounds.append(detail.readOrder)
                if let observed = detail.delivery {
                    guard detail.closed, let pull = detail.pullReadOrder, let link = detail.linkReadOrder,
                          let proof = confirmation.deliveries?[key], proof.issueID == detail.issueID,
                          observed.item == proof.delivery.item, observed.id == proof.delivery.id,
                          (observed.head == nil || observed.head == proof.delivery.head),
                          (detail.observedHead == nil || detail.observedHead == proof.delivery.head),
                          let merge = detail.merge, merge == proof.delivery.merge,
                          listing <= proof.issue, proof.issue <= proof.pull, proof.pull <= proof.link,
                          proof.link <= checkout,
                          pull >= detail.readOrder, link >= pull else { return .none }
                    lowerBounds.append(pull)
                    lowerBounds.append(link)
                } else if detail.pullReadOrder != nil || detail.linkReadOrder != nil {
                    return .none
                }
            }
            guard let latest = lowerBounds.max(), checkout > latest else { return .none }
            return .superseded
        }

        // A changed selection can advance without adding a prerequisite or confirming a delivery.
        private func selectionAdvanced(from source: SelectionWindow, to live: SelectionWindow) -> Bool {
            let before = [source, source.retainingProof].compactMap { $0 }
            let after = [live, live.retainingProof].compactMap { $0 }
            guard after.allSatisfy({ $0.hold == nil }) else { return false }

            func changed(_ earlier: SelectionWindow, _ later: SelectionWindow) -> Bool {
                earlier.terms != later.terms || earlier.hold != later.hold
                    || earlier.checks != later.checks || earlier.digest != later.digest
            }

            return before.allSatisfy { prior in
                after.allSatisfy { current in
                    current.revisions.lowerBound > prior.revisions.upperBound || changed(prior, current)
                }
            }
        }

        private func state(of id: UUID, at revision: Int) -> SelectionWindow? {
            timeline[id]?.last { $0.revision <= revision }?.window
        }

        var issued = Set<UUID>()
        var revoked = Set<UUID>()
        var restrictedTasks = Set<UUID>()
        var effective: [UUID: (original: UUID, grant: Grant)] = [:]
        private var spent = [UUID: Int]()
        private var useRevisions = [UUID: [Int]]()
        private var rosterCount = 0
        private var restrictedSelections = Set<UUID>()
        private var revokedScopes: [(id: UUID, revision: Int, scope: SelectionScope)] = []
        var sources = [Preconditions]()
        private var registeredProjects = [String: String]()
        private var sourceProjects = [[String: String]]()
        private var sourcePaused = [Bool]()

        init(records: Records) {
            assignedTasks = Set(records.intents.map(\.scope.task))
        }

        mutating func recordSource(history: UUID) {
            sources.append(Preconditions(history: history, settings: settings, authority: authority))
            sourceProjects.append(registeredProjects)
            sourcePaused.append(paused)
        }

        mutating func register(_ settings: Settings, in db: Database) throws {
            let settingsRevision = self.settings + 1
            guard let storedBody = try Data.fetchOne(
                db, sql: "SELECT body FROM settings WHERE revision=?", arguments: [settingsRevision]),
                  let storedSettings = try? JSONDecoder().decode(Settings.self, from: storedBody),
                  storedSettings == settings
            else { throw DuskError.incompatible }
            let projects = settings.projects
            guard !projects.isEmpty, projects.count <= 32,
                  projects.allSatisfy({ $0.id.isMeaningful }),
                  Set(projects.map(\.id)).count == projects.count
            else { throw DuskError.incompatible }
            var next = [String: String]()
            for project in projects { next[project.id] = project.repository }
            guard registeredProjects.allSatisfy({ next[$0.key] == $0.value })
            else { throw DuskError.incompatible }
            registeredProjects = next
            self.settings += 1
        }

        func checkDiscovery(_ command: Change, evidence: Evidence, committed: Bool) throws {
            guard let expected = command.expected else { return }
            // A failed precondition can leave a receipt without any repository read.
            // A retry can also carry an earlier fingerprint on its own.
            let discovered = !evidence.observations.isEmpty || evidence.gap != nil
                || evidence.interruptedIssues?.isEmpty == false
            let resumed: Bool
            if case .resume = command {
                resumed = evidence.rechecked.contains { id in
                    guard let hold = evidence.holds[id.uuidString] else { return false }
                    return hold != windows[id]?.hold
                }
            } else { resumed = false }
            if committed || discovered || resumed {
                guard expected == sources[evidence.sourceRevision - 1] else { throw DuskError.incompatible }
            }
        }

        mutating func revoke(_ grant: Grant, at revision: Int) {
            switch grant.scope {
            case .admission(let scope): restrictedSelections.insert(scope.selection)
            case .assignment(let scope): restrictedTasks.insert(scope.task)
            case .selection(let scope): revokedScopes.append((grant.id, revision, scope))
            }
        }

        mutating func issue<T>(
            _ permit: Permission<T>, scope: Scope, project: String, receipt: Reply, records: Records, time: Int64
        ) throws {
            guard let id = receipt.reference.flatMap(UUID.init(uuidString:)), issued.insert(id).inserted,
                  let grant = records.grants.first(where: { $0.id == id }),
                  grant.project == project, grant.issuer == records.owner, grant.expected == permit.expected,
                  grant.scope == scope, grant.issuedAt == time, grant.validUntil == permit.validUntil,
                  grant.validUntil > time, grant.useLimit == permit.useLimit, grant.useLimit > 0
            else { throw DuskError.incompatible }
        }

        private func available(_ grant: Grant, for project: String, at time: Int64) -> Bool {
            !paused && issued.contains(grant.id) && !revoked.contains(grant.id) && grant.project == project
                && grant.expected.settings == settings && grant.issuedAt <= time && time < grant.validUntil
                && spent[grant.id, default: 0] < grant.useLimit
        }

        private mutating func charge(
            _ grant: UUID, operation: UUID, at time: Int64, revision: Int, records: Records
        ) throws {
            guard records.uses.contains(GrantUse(grant: grant, operation: operation, at: time))
            else { throw DuskError.incompatible }
            spent[grant, default: 0] += 1
            useRevisions[grant, default: []].append(revision)
        }

        mutating func checkAdmissionGrant(
            _ permission: Permission<AdmissionScope>, evidence: Evidence, records: Records
        ) throws -> String {
            let scope = permission.scope
            let choice = try records.selection(scope.selection)
            guard records.selections.prefix(rosterCount).contains(where: { $0.id == choice.id }),
                  !admissions.contains(choice.id), !restrictedSelections.contains(choice.id),
                  scope.head == choice.target.head.commit, permission.useLimit == 1,
                  evidence.selection == choice.id, evidence.observations.map(\.target) == [choice.target],
                  evidence.gap == nil, var window = windows[choice.id], window.hold == nil,
                  window.revisions.contains(scope.revision)
            else { throw DuskError.incompatible }
            // The grant binds the revision after its own refresh, even if never spent.
            window.revisions = scope.revision...scope.revision
            windows[choice.id] = window
            try scope.agreement.validate()
            return choice.project
        }

        mutating func admit(
            _ command: Admission, receipt: Reply, evidence: Evidence, revision: Int, records: Records
        ) throws -> Bool {
            guard let id = evidence.task, receipt.reference == id.uuidString else { throw DuskError.incompatible }
            let task = try records.task(id)
            let choice = try records.selection(command.selection)
            guard task.admissionGrant == command.grant, task.selection == choice.id, task.target == choice.target,
                  evidence.selection == choice.id, evidence.observations.map(\.target) == [choice.target],
                  evidence.gap == nil else { throw DuskError.incompatible }
            // Repeating a successful admission returns its task even after permission expires.
            guard admissions.insert(choice.id).inserted else { return false }
            let time = evidence.observedAt
            guard !restrictedSelections.contains(choice.id),
                  let grant = records.grants.first(where: { $0.id == command.grant }),
                  available(grant, for: choice.project, at: time), case .admission(let scope) = grant.scope,
                  scope.agreement == task.agreement, task.acceptedAt == time, task.settingsRevision == settings,
                  evidence.observations.first?.ready == true
            else { throw DuskError.incompatible }
            try charge(command.grant, operation: id, at: time, revision: revision, records: records)
            try bindAdmission(command, evidence: evidence, records: records)
            return true
        }

        // A withdrawal applies to the objects known at this decision. A later
        // selection must not supply an alias retroactively.
        private func restricted(
            _ candidate: Candidate, observed: ReviewObservation? = nil, project: String, records: Records,
            at revision: Int? = nil
        ) -> Bool {
            var numbers = candidate.numbers.union(observed?.numbers ?? [])
            for prior in records.selections.prefix(rosterCount) where prior.project == project {
                if let revision, state(of: prior.id, at: revision) == nil { continue }
                let aliases = prior.candidate.numbers.union(prior.observation.numbers)
                if !numbers.isDisjoint(with: aliases) { numbers.formUnion(aliases) }
            }
            return revokedScopes.contains { revoked in
                if let revision, revoked.revision > revision { return false }
                let scope = revoked.scope
                return scope.project == project && (observed != nil || scope.exclusions.isEmpty)
                    && numbers.isDisjoint(with: scope.excludedNumbers)
                    && scope.candidates.contains { !$0.numbers.isDisjoint(with: numbers) }
            }
        }

        func eligible(_ scope: SelectionScope, records: Records, at revision: Int? = nil) -> [Candidate] {
            let excluded = scope.excludedNumbers
            return scope.candidates.filter {
                $0.numbers.isDisjoint(with: excluded)
                    && !restricted($0, project: scope.project, records: records, at: revision)
            }
        }

        private func sourceProject(_ id: String, at source: Int, records: Records) -> Project? {
            guard sources.indices.contains(source - 1), sourceProjects.indices.contains(source - 1),
                  let repository = sourceProjects[source - 1][id],
                  let project = records.projects.first(where: { $0.id == id }),
                  project.repository.name == repository else { return nil }
            return project
        }

        private func selectionCandidates(
            _ order: Choice, source: Int, records: Records
        ) -> [Candidate]? {
            if let direct = order.candidate { return [direct] }
            guard sources.indices.contains(source - 1),
                  sourcePaused.indices.contains(source - 1), !sourcePaused[source - 1],
                  sourceProject(order.project, at: source, records: records) != nil,
                  let grant = records.grants.first(where: { $0.id == order.grant }),
                  issued.contains(grant.id), grant.project == order.project,
                  grant.expected.history == sources[source - 1].history,
                  grant.expected.settings == sources[source - 1].settings,
                  grant.expected.authority < sources[source - 1].authority,
                  !revokedScopes.contains(where: { $0.id == grant.id && $0.revision <= source }),
                  useRevisions[grant.id, default: []].prefix(while: { $0 <= source }).count < grant.useLimit,
                  case .selection(let scope) = grant.scope else { return nil }
            return eligible(scope, records: records, at: source)
        }

        // Resolve bare names using only this grant's actual reads. Typed alternatives
        // must denote the same kind of object to qualify for the reusable charge.
        private func resolved(
            _ candidate: Candidate, by observation: ReviewObservation, repository: String
        ) throws -> Candidate {
            try GitHubItem.validate(candidate, repository: repository)
            let item = try GitHubItem(candidate.item)
            if let link = candidate.pullRequest {
                guard item.number == observation.issue?.number,
                      try GitHubItem(link).number == observation.target.number else { throw DuskError.incompatible }
                return candidate
            }
            let kind: GitHubItem.Kind
            if item.number == observation.target.number { kind = .pull }
            else if item.number == observation.issue?.number { kind = .issues }
            else { throw DuskError.incompatible }
            guard item.kind == nil || item.kind == kind else { throw DuskError.incompatible }
            return Candidate(item: "https://github.com/\(repository)/\(kind.rawValue)/\(item.number)",
                             requirements: candidate.requirements, priority: candidate.priority, order: candidate.order)
        }

        // Compare only facts the writer kept. A missing listing mask cannot
        // establish that two aliases saw different sets of native blockers.
        private func disputed(_ position: Int, in evidence: Evidence) -> Bool {
            let reads = evidence.observations
            let read = reads[position]
            if evidence.deliveryConflicts?.contains(where: { $0.proof == position || $0.peer == position }) == true {
                return true
            }
            func listing(_ index: Int) -> Set<String>? {
                guard let masks = evidence.nativeBlockers, masks.indices.contains(index),
                      let mask = masks[index] else { return nil }
                let checks = reads[index].prerequisites
                return Set(checks.indices.compactMap { mask & (1 << $0) == 0 ? nil : checks[$0].requirement })
            }
            for (index, peer) in reads.enumerated() where index != position && read.overlaps(peer) {
                if read.target != peer.target || read.issue != peer.issue || read.created != peer.created { return true }
                if let a = listing(position), let b = listing(index), a != b { return true }
                for check in read.prerequisites {
                    for other in peer.prerequisites {
                        if let a = check.delivery, let b = other.delivery, a.conflicts(with: b) { return true }
                        guard check.requirement == other.requirement else { continue }
                        if let a = check.issueID, let b = other.issueID, a != b { return true }
                        // An open issue stops the lookup before a delivery is known.
                        // Only compare it with a proof of that same typed prerequisite.
                        if check.outcome == .mergedDelivery, check.verified, check.delivery?.head != nil,
                           let id = check.issueID,
                           other == .pendingDelivery(check.requirement, issueID: id, reason: "Blocking issue is open.") {
                            return true
                        }
                        if check.delivery?.item == other.delivery?.item, check.outcome == other.outcome,
                           check.result == other.result, check.verified != other.verified { return true }
                    }
                }
            }
            return false
        }

        mutating func select(
            _ order: Choice, evidence: Evidence, receipt: Reply, candidates nominated: [Candidate]?,
            revision: Int, records: Records
        ) throws {
            let project = try records.project(order.project)
            let time = evidence.observedAt
            let reads = evidence.observations
            guard let id = receipt.reference.flatMap(UUID.init(uuidString:)),
                  let choice = records.selections.first(where: { $0.id == id }), choice.project == order.project,
                  choice.target.repository == project.repository.id else { throw DuskError.incompatible }
            if let gap = evidence.gap {
                guard order.candidate != nil, evidence.selection == id, gap == .identity, let first = reads.first,
                      SelectionWindow.sharedConflict(in: first) else { throw DuskError.incompatible }
            }

            let selected: Candidate
            let observation: ReviewObservation
            if let direct = order.candidate {
                guard order.grant == nil, reads.map(\.target) == [choice.target] else { throw DuskError.incompatible }
                _ = try resolved(direct, by: reads[0], repository: project.repository.name)
                if evidence.selection == nil {
                    guard records.selections.prefix(rosterCount).contains(where: { $0.id == id }),
                          evidence.rechecked.contains(id) else { throw DuskError.incompatible }
                    return
                }
                guard choice.grant == nil else { throw DuskError.incompatible }
                selected = direct
                observation = reads[0]
            } else {
                guard let named = records.grants.first(where: { $0.id == order.grant }),
                      available(named, for: order.project, at: time), case .selection(let scope) = named.scope
                else { throw DuskError.incompatible }
                guard let candidates = nominated else { throw DuskError.incompatible }
                guard candidates.count == reads.count else { throw DuskError.incompatible }
                var resolvedNames = [Candidate]()
                var winner: Int?
                for (position, candidate) in candidates.enumerated() {
                    let read = reads[position]
                    resolvedNames.append(try resolved(candidate, by: read, repository: project.repository.name))
                    guard read.ready, read.target.state == .open,
                          read.numbers.isDisjoint(with: scope.excludedNumbers),
                          !restricted(candidate, observed: read, project: order.project, records: records),
                          !records.selections.prefix(rosterCount).contains(where: {
                              $0.project == order.project && $0.observation.overlaps(read)
                          }), !disputed(position, in: evidence) else { continue }
                    if let best = winner {
                        let other = candidates[best]
                        if (candidate.order ?? .max) != (other.order ?? .max) {
                            if (candidate.order ?? .max) > (other.order ?? .max) { continue }
                        } else if (candidate.priority ?? 0) != (other.priority ?? 0) {
                            if (candidate.priority ?? 0) < (other.priority ?? 0) { continue }
                        } else if (read.created, read.target.pullID) >= (reads[best].created, reads[best].target.pullID) {
                            continue
                        }
                    }
                    winner = position
                }
                guard let winner else { throw DuskError.incompatible }
                selected = candidates[winner]
                observation = reads[winner]
                var charged = named.id
                if named.useLimit > 1 {
                    let resolvedScope = SelectionScope(project: scope.project, candidates: scope.candidates.map { original in
                        guard let index = candidates.firstIndex(of: original) else { return original }
                        return resolvedNames[index]
                    }, exclusions: scope.exclusions)
                    for other in records.grants where other.useLimit > 1 && other.id.uuidString < charged.uuidString {
                        if available(other, for: order.project, at: time), case .selection(let alternative) = other.scope,
                           alternative.equivalent(to: resolvedScope), !eligible(alternative, records: records).isEmpty {
                            charged = other.id
                        }
                    }
                }
                guard choice.grant == charged else { throw DuskError.incompatible }
                try charge(charged, operation: id, at: time, revision: revision, records: records)
            }
            guard evidence.selection == id, choice.selectedAt == time, rosterCount < records.selections.count,
                  records.selections[rosterCount].id == id, observation.target == choice.target,
                  choice.revision >= 1, selected.item == choice.candidate.item,
                  selected.pullRequest == choice.candidate.pullRequest, selected.order == choice.candidate.order,
                  selected.priority == choice.candidate.priority else { throw DuskError.incompatible }
            for term in selected.requirements {
                let key = try GitHubItem(term.issue).key
                guard let check = observation.prerequisites.first(where: { $0.requirement == key }),
                      check.outcome == term.outcome, term.result == nil || term.result == check.result
                else { throw DuskError.incompatible }
            }
            var window = SelectionWindow(revisions: 1...1, final: choice.revision, terms: selected.requirements,
                                         hold: evidence.gap, checks: observation.prerequisites,
                                         digest: observation.issue?.digest)
            try window.restoreMerges()
            windows[id] = window
            // Edits change a selection even before it has a task. Admission
            // starts a fresh baseline for the task's assessment history.
            if let issue = observation.issue {
                issues[id] = LinkedIssue(baseline: issue, digest: issue.digest)
            }
            rosterCount += 1
        }

        // A shared issue sample can be recorded without fetching this pull.
        // Only fields supplied by an actual completed visit imply a full read.
        private func confirmed(_ id: UUID, in evidence: Evidence) -> Bool {
            guard let read = evidence.confirmations?[id] else { return false }
            return read.fetchStarted != nil || read.repository != nil || read.branch != nil || read.reverse != nil
                || read.pull != nil || read.link != nil || read.issue != nil || read.listing != nil
                || read.checkout != nil || read.deliveries != nil
        }

        private func designation(_ candidates: [Candidate]?, at position: Int) -> Candidate? {
            guard let candidates, candidates.indices.contains(position) else { return nil }
            return candidates[position]
        }

        // A native listing can contradict an issue ID even on another pull.
        // Only the selection's own terms can bind a delivery from a failed alias.
        private func hasConflict(_ choice: Selection, in evidence: Evidence, ownTerms: Bool) -> Bool {
            var identities = [String: String]()
            func conflicts(_ key: String, _ id: String) -> Bool {
                if let prior = identities[key] { return id != prior }
                identities[key] = id
                return false
            }
            let checks = windows[choice.id]?.checks ?? choice.observation.prerequisites
            for check in checks {
                if let id = check.issueID { identities[check.requirement] = id }
            }
            if let linked = choice.observation.issue {
                for (position, observation) in evidence.observations.enumerated()
                    where observation.target.repository == choice.target.repository
                        && observation.issue?.id == linked.id && observation.issue?.number == linked.number {
                    let mask = evidence.nativeBlockers.flatMap { $0.indices.contains(position) ? $0[position] : nil }
                    for (index, check) in observation.prerequisites.enumerated() {
                        if observation.target != choice.target, let mask, mask & (1 << index) == 0 { continue }
                        if let issue = check.issueID, conflicts(check.requirement, issue) { return true }
                    }
                }
                for read in evidence.interruptedIssues?.values ?? [:].values where read.sameIssue(as: choice) {
                    for (key, issue) in read.blockers where conflicts(key, issue) { return true }
                }
            }
            if let read = evidence.interruptedIssues?[choice.id], read.samePull(as: choice) {
                for (key, detail) in read.dependencies {
                    if conflicts(key, detail.issueID) { return true }
                    if ownTerms, let pin = checks.first(where: { $0.requirement == key })?.delivery,
                       let reported = detail.delivery, pin.item != reported.item || pin.conflicts(with: reported) {
                        return true
                    }
                }
            }
            return false
        }

        // The original designation controls discovery. A bare number may
        // resolve through an issue to a different pull. A completed redirect
        // must link back to that issue, even if the selection stays on hold.
        private func matches(
            _ choice: Selection, read: ReviewObservation? = nil, partial: ObservationProgress? = nil
        ) throws -> Bool {
            guard read != nil || partial != nil else { return true }
            guard (read?.target.repository ?? partial?.repository) == choice.target.repository else { return false }
            let issue = read?.issue ?? partial?.issue
            let pull = read?.target.number ?? partial?.number
            if let number = choice.reverseIssueNumber {
                return issue?.number == number || (read == nil && issue == nil)
            }
            if choice.candidate.pullRequest != nil {
                guard pull == nil || pull == choice.target.number else { return false }
                return issue?.number == choice.observation.issue?.number || (read == nil && issue == nil)
            }
            guard let pull, pull != choice.target.number else { return true }
            let item = try GitHubItem(choice.candidate.item)
            return item.kind == nil && pull > 0 && (issue?.number == item.number || (read == nil && issue == nil))
        }

        private func matches(
            _ candidate: Candidate, project: Project, read: ReviewObservation? = nil,
            partial: ObservationProgress? = nil
        ) throws -> Bool {
            guard read != nil || partial != nil,
                  (read?.target.repository ?? partial?.repository) == project.repository.id else { return false }
            try GitHubItem.validate(candidate, repository: project.repository.name)
            let item = try GitHubItem(candidate.item)
            let targetNumber = read?.target.number ?? partial?.number
            let issueNumber = read?.issue?.number ?? partial?.issue?.number
            if let pullText = candidate.pullRequest {
                let pull = try GitHubItem(pullText)
                if let targetNumber, targetNumber != pull.number { return false }
                if let issueNumber { return issueNumber == item.number }
                return read == nil && partial != nil
            }
            switch item.kind {
            case .pull:
                return targetNumber == nil || targetNumber == item.number
            case .issues:
                if let issueNumber { return issueNumber == item.number }
                return read == nil && partial != nil
            case nil:
                if targetNumber == item.number || issueNumber == item.number { return true }
                return read == nil && partial != nil && issueNumber == nil
            }
        }

        private func isUnobservedSelectionRefusal(_ evidence: Evidence, receipt: Reply) -> Bool {
            receipt.kind == .refused && receipt.reference == nil
                && evidence.observations.isEmpty && evidence.gap == nil
                && evidence.interruptedIssues?.isEmpty != false
        }

        func checkVisits(
            _ command: Change, evidence: Evidence, receipt: Reply, records: Records
        ) throws -> [Candidate]? {
            let unobservedSelectionRefusal: Bool
            if case .select = command {
                unobservedSelectionRefusal = isUnobservedSelectionRefusal(evidence, receipt: receipt)
            } else {
                unobservedSelectionRefusal = false
            }
            let nominated: [Candidate]?
            if case .select(let order) = command, !unobservedSelectionRefusal {
                nominated = selectionCandidates(order, source: evidence.sourceRevision, records: records)
            } else {
                nominated = nil
            }
            if case .refresh(let request) = command {
                guard evidence.selection == nil || evidence.selection == request.selection,
                      evidence.interruptedIssues?.keys.allSatisfy({ $0 == request.selection }) != false
                else { throw DuskError.incompatible }
            }
            if case .refresh(let request) = command, receipt.kind == .committed {
                let choice = try records.selection(request.selection)
                guard receipt.reference == choice.id.uuidString, evidence.selection == choice.id,
                      evidence.observations.map(\.target) == [choice.target], evidence.gap == nil,
                      evidence.interruptedIssues?[choice.id] == nil else { throw DuskError.incompatible }
            }
            if receipt.kind == .refused, evidence.selection != nil, let gap = evidence.gap {
                guard receipt.message == gap.rawValue else { throw DuskError.incompatible }
            }
            // Discovery uses the source selection before the writer checks
            // authority or installs the result, even when the command fails.
            if !evidence.observations.isEmpty || evidence.interruptedIssues?.isEmpty == false {
                let recipient: UUID?
                switch command {
                case .authorizeAdmission(let permit): recipient = permit.scope.selection
                case .admit(let request): recipient = request.selection
                case .authorizeAssignment(let permit): recipient = try records.task(permit.scope.task).selection
                case .replaceAssignment(let request): recipient = try records.task(request.permission.scope.task).selection
                case .recordAssessment(let request): recipient = try records.task(request.record.task).selection
                default: recipient = nil
                }
                if let id = recipient {
                    let partial = evidence.interruptedIssues?[id]
                    let read = evidence.observations.first
                    guard let source = state(of: id, at: evidence.sourceRevision),
                          evidence.observations.count <= 1, partial == nil || read == nil,
                          evidence.interruptedIssues?.keys.allSatisfy({ $0 == id }) != false,
                          try matches(records.selection(id), read: read, partial: partial)
                    else { throw DuskError.incompatible }
                    let terms: [Requirement]
                    if case .refresh(let request) = command {
                        terms = try checkRefresh(request, evidence: evidence, receipt: receipt, records: records)?.terms
                            ?? source.terms
                    } else {
                        terms = source.terms
                    }
                    let nativeMask = evidence.nativeBlockers.flatMap {
                        $0.indices.contains(0) ? $0[0] : nil
                    }
                    guard try SelectionWindow.covers(read?.prerequisites ?? [], interrupted: partial,
                                                     terms: terms, source: source, nativeBlockers: nativeMask)
                    else { throw DuskError.incompatible }
                }
            }
            // Discovery skips only the candidates excluded at the source revision.
            // A later revocation cannot shift a failed lookup to a different candidate.
            if case .select(let order) = command, !unobservedSelectionRefusal {
                guard let project = sourceProject(order.project, at: evidence.sourceRevision, records: records)
                else { throw DuskError.incompatible }
                if order.grant != nil {
                    guard sourcePaused.indices.contains(evidence.sourceRevision - 1),
                          !sourcePaused[evidence.sourceRevision - 1] else { throw DuskError.incompatible }
                }
                if evidence.observations.isEmpty, evidence.interruptedIssues?.isEmpty != false,
                   evidence.gap != nil, designation(nominated, at: 0) == nil {
                    throw DuskError.incompatible
                }
                func check(_ position: Int, _ checks: [Check], partial: ObservationProgress? = nil) throws {
                    guard let candidate = designation(nominated, at: position) else { throw DuskError.incompatible }
                    let read = partial == nil && evidence.observations.indices.contains(position)
                        ? evidence.observations[position] : nil
                    guard try matches(candidate, project: project, read: read, partial: partial)
                    else { throw DuskError.incompatible }
                    let source = records.selections.prefix(rosterCount).lazy.compactMap { choice -> SelectionWindow? in
                        guard choice.project == order.project,
                              !choice.observation.numbers.isDisjoint(with: candidate.numbers),
                              let window = self.state(of: choice.id, at: evidence.sourceRevision),
                              window.terms == candidate.requirements else { return nil }
                        return window
                    }.first
                    let nativeMask = evidence.nativeBlockers.flatMap {
                        $0.indices.contains(position) ? $0[position] : nil
                    }
                    guard try SelectionWindow.covers(checks, interrupted: partial, terms: candidate.requirements,
                                                     source: source, nativeBlockers: nativeMask)
                    else { throw DuskError.incompatible }
                }
                for (index, read) in evidence.observations.enumerated() {
                    try check(index, read.prerequisites)
                }
                for partial in evidence.interruptedIssues?.values ?? [:].values {
                    try check(evidence.observations.count, [], partial: partial)
                }
            }
            if case .resume = command {
                let sourceRoster = records.selections.prefix(rosterCount)
                for (id, partial) in evidence.interruptedIssues ?? [:] {
                    guard let choice = sourceRoster.first(where: { $0.id == id }),
                          let source = state(of: id, at: evidence.sourceRevision),
                          try matches(choice, partial: partial),
                          try SelectionWindow.covers([], interrupted: partial, terms: source.terms, source: source)
                    else { throw DuskError.incompatible }
                }
            }
            let resume: Bool
            switch command {
            case .resume: resume = receipt.kind == .committed
            case .select: resume = false
            default: return nominated
            }

            let roster = records.selections.prefix(rosterCount)
            let ids = Set(evidence.rechecked)
            guard ids.count == evidence.rechecked.count,
                  Set(evidence.holds.keys).isSubset(of: ids.map(\.uuidString)),
                  ids.isSubset(of: roster.map(\.id)) else { throw DuskError.incompatible }
            for id in evidence.confirmations?.keys ?? [:].keys where confirmed(id, in: evidence) {
                let choice = try records.selection(id)
                guard ids.contains(id), evidence.observations.contains(where: { $0.target == choice.target })
                else { throw DuskError.incompatible }
                if let hold = evidence.holds[id.uuidString] {
                    let overflow = hold == .prerequisiteLimit && choice.gap == .prerequisiteLimit
                    guard overflow || hold == .identity && hasConflict(choice, in: evidence, ownTerms: false)
                    else { throw DuskError.incompatible }
                }
            }
            guard resume else { return nominated }
            guard evidence.rechecked == roster.map(\.id),
                  evidence.interruptedIssues?.keys.allSatisfy(ids.contains) != false
            else { throw DuskError.incompatible }

            // An unkeyed failure consumes no observation. A completed pull
            // rejected during reconciliation still consumes one. Keep only
            // the possible prefix lengths, never a list of visit histories.
            let visits = evidence.observations
            var positions: Set<Int> = [0]
            for choice in roster {
                let held = evidence.holds[choice.id.uuidString] != nil
                let required = !held || confirmed(choice.id, in: evidence)
                guard let source = state(of: choice.id, at: evidence.sourceRevision) else { throw DuskError.incompatible }
                if evidence.interruptedIssues?[choice.id] != nil {
                    guard !required else { throw DuskError.incompatible }
                    continue
                }
                var next = required ? Set<Int>() : positions
                for position in positions where position < visits.count {
                    let read = visits[position]
                    guard required ? read.target == choice.target : try matches(choice, read: read) else { continue }
                    if try SelectionWindow.covers(read.prerequisites, terms: source.terms, source: source) {
                        next.insert(position + 1)
                    }
                }
                positions = next
            }
            guard positions.contains(visits.count) else { throw DuskError.incompatible }
            return nominated
        }

        /// Between complete reads a peer can list one of its own explicit
        /// requirements without recording which source supplied the link.
        /// Group visits with the same choices and stop at the first confirmed
        /// appearance of each blocker. Later visits cannot add it again.
        private struct Listings: Equatable {
            var issues: [String: String] = [:]
            var required = Set<String>()
            private var included = Set<String>()
            private var visits: [Set<String>: Int] = [:]

            mutating func record(_ keys: Set<String>, otherChanges: ClosedRange<Int>) {
                guard !keys.isEmpty else { return }
                if otherChanges.lowerBound > 0 {
                    included.formUnion(keys)
                } else {
                    // A missing sample can leave a change uncertain. It still
                    // gives the visit only one chance to advance the revision.
                    let extra = otherChanges.upperBound == 0 ? 1 : 0
                    visits[keys] = min(keys.count, visits[keys, default: 0] + extra)
                }
            }

            func advances(before checks: [Check], requiring pending: Set<String>) throws -> (lower: Int, upper: Int) {
                let retained = Set(checks.compactMap { check -> String? in
                    guard let issue = issues[check.requirement], issue == check.issueID else { return nil }
                    return check.requirement
                })
                let needed = required.union(pending)
                guard needed.isSubset(of: retained) else { throw DuskError.incompatible }
                let minimum = fewestVisits(covering: needed.subtracting(included))
                let maximum = mostVisits(adding: retained)
                // A possible change already raised the upper bound for that
                // visit. A required listing can still raise the lower one.
                guard minimum != Int.max else { throw DuskError.incompatible }
                return (minimum, maximum)
            }

            // One visit can add every key in its listing. Solve only for the
            // remaining required links (at most Requirement.limit), once per set.
            private func fewestVisits(covering required: Set<String>) -> Int {
                var counts = [Set<String>: Int]()
                func cover(_ remaining: Set<String>) -> Int {
                    guard !remaining.isEmpty else { return 0 }
                    if let count = counts[remaining] { return count }
                    var best = Int.max
                    for group in visits.keys where remaining.isSubset(of: group) { return 1 }
                    let choices = remaining.map { key in visits.keys.filter { $0.contains(key) } }
                    for group in choices.min(by: { $0.count < $1.count }) ?? [] {
                        let rest = cover(remaining.subtracting(group))
                        if rest < best { best = rest + 1 }
                        if best == 2 { break }
                    }
                    counts[remaining] = best
                    return best
                }
                return cover(required)
            }

            // Match visits to distinct links. If the only available link is
            // taken, its earlier visit can move to another link it could add.
            private func mostVisits(adding retained: Set<String>) -> Int {
                var owner = [String: Set<String>]()
                func match(_ group: Set<String>, seen: inout Set<String>) -> Bool {
                    for key in group where retained.contains(key) && seen.insert(key).inserted {
                        if let previous = owner[key], !match(previous, seen: &seen) { continue }
                        owner[key] = group
                        return true
                    }
                    return false
                }
                for (group, count) in visits {
                    for _ in 0..<count {
                        var seen = Set<String>()
                        if !match(group, seen: &seen) { break }
                        if owner.count == retained.count { return owner.count }
                    }
                }
                return owner.count
            }
        }

        // Admission, nominations and dispatch bound the revision at each decision.
        private struct SelectionWindow: Equatable {
            var revisions: ClosedRange<Int>
            let final: Int
            var terms: [Requirement]
            var admitted = false
            var hold: DuskError?
            var checks = [Check]()
            var digest: String?
            var listings = Listings()
            var pins = [String: Blocker]()

            // The same pending check can mean a missing backlink or a conflict
            // with another delivery. Keep one alternative until a later receipt
            // distinguishes them. Each outcome has its own revision and listing costs.
            struct Dispute: Equatable {
                let checks: [Check]
                let pins: [String: Blocker]
                let listings: Listings
                let revisions: ClosedRange<Int>
            }
            var dispute: Dispute?

            var retainingProof: Self? {
                guard let dispute else { return nil }
                var kept = self
                kept.dispute = nil
                kept.checks = dispute.checks
                kept.pins = dispute.pins
                kept.listings = dispute.listings
                kept.revisions = dispute.revisions
                return kept
            }

            // A failed lookup on one issue may disagree with a proof on
            // another. The receipt can also describe a missing backlink.
            static func sharedConflict(in read: ReviewObservation, prior: SelectionWindow? = nil) -> Bool {
                read.prerequisites.contains { check in
                    guard !check.verified, check.outcome == .mergedDelivery, let delivery = check.delivery
                    else { return false }
                    return read.prerequisites.contains { other in
                        guard other.requirement != check.requirement, let pin = other.delivery,
                              pin.item == delivery.item, pin.id == delivery.id else { return false }
                        // A reopened blocker can still share a pull with a verified sibling.
                        if pin.head != nil { return true }
                        guard let previous = prior?.check(other.requirement)?.delivery else { return false }
                        return previous.id == pin.id && previous.item == pin.item && previous.head != nil
                    }
                }
            }

            // A nomination has to fit one history, including all of its keys.
            func permitsNomination(of keys: Set<String>, at revision: Int, before inventory: [Check]) -> Bool {
                guard let bounds = try? revisions(before: inventory, nominating: keys),
                      bounds.contains(revision) else { return false }
                return keys.allSatisfy { key in
                    guard let current = check(key) else { return listings.issues[key] != nil }
                    return current.outcome == .mergedDelivery && !current.verified
                }
            }

            var ready: Bool { hold == nil && checks.allSatisfy(\.verified) }

            func check(_ key: String) -> Check? {
                checks.first { $0.requirement == key }
            }

            func amending(_ additions: [Requirement]) throws -> [Requirement] {
                var result = terms
                for term in additions {
                    let key = try GitHubItem(term.issue).key
                    if let i = try result.firstIndex(where: { try GitHubItem($0.issue).key == key }) {
                        result[i].delivery = result[i].delivery ?? term.delivery
                        result[i].head = term.head
                    } else {
                        result.append(term)
                    }
                }
                return result
            }

            // Each lookup needs its own input. An explicit term takes precedence
            // over a carried proof. An identified pull without a head supplies
            // no lookup on the next ordinary refresh.
            static func covers(
                _ checks: [Check], interrupted: ObservationProgress? = nil,
                terms requested: [Requirement], source: SelectionWindow?, nativeBlockers: UInt32? = nil,
                reconcilesConflict: (Check) -> Bool = { _ in false }
            ) throws -> Bool {
                var attributable = Set<String>()
                for term in requested + (source?.terms ?? []) {
                    attributable.insert(try GitHubItem(term.issue).key)
                }
                let retained = source?.retainingProof
                attributable.formUnion(source?.checks.map(\.requirement) ?? [])
                attributable.formUnion(retained?.checks.map(\.requirement) ?? [])
                attributable.formUnion(interrupted?.blockers.keys ?? [:].keys)

                func matches(_ key: String, item: String, head: String?) throws -> Bool {
                    if let term = try requested.first(where: { try GitHubItem($0.issue).key == key }) {
                        guard term.outcome == .mergedDelivery, let pull = term.delivery, let expected = term.head
                        else { return false }
                        return try GitHubItem(pull).key == item && (head == nil || head == expected)
                    }
                    guard let pin = source?.check(key)?.delivery ?? retained?.check(key)?.delivery,
                          let expected = pin.head else { return false }
                    return pin.item == item && (head == nil || head == expected)
                }

                for (index, value) in checks.enumerated() {
                    if let nativeBlockers, nativeBlockers & (1 << index) == 0,
                       !attributable.contains(value.requirement) { return false }
                    guard let pin = value.delivery else {
                        if value.verified && value.outcome == .mergedDelivery { return false }
                        continue
                    }
                    guard try matches(value.requirement, item: pin.item, head: pin.head) else { return false }
                }
                for (key, detail) in interrupted?.dependencies ?? [:] {
                    guard attributable.contains(key) else { return false }
                    if let listed = interrupted?.blockers[key] {
                        guard listed == detail.issueID else { return false }
                    } else if let expected = source?.check(key)?.issueID ?? retained?.check(key)?.issueID,
                              expected != detail.issueID {
                        // A failed pull can leave a conflicting issue sample. The writer
                        // keeps the verified delivery and its original issue identity.
                        guard let proof = source?.check(key), proof.verified, let pin = proof.delivery,
                              detail.issueID.isMeaningful, detail.closed, detail.failedItem != nil,
                              detail.delivery == nil, detail.merge == nil, detail.linkReadOrder == nil,
                              detail.contradictsPull(pin),
                              let pull = detail.pullReadOrder, detail.readOrder <= pull,
                              reconcilesConflict(proof) else { return false }
                        if let linked = interrupted?.issueReadOrder, linked > detail.readOrder { return false }
                    }
                    if let pin = detail.delivery {
                        guard try matches(key, item: pin.item, head: pin.head ?? detail.rejectedHead) else { return false }
                    }
                    if let failed = detail.failedItem {
                        guard try matches(key, item: failed, head: detail.rejectedHead) else { return false }
                    }
                }
                return true
            }

            func revisions(before read: [Check], nominating keys: Set<String> = []) throws -> ClosedRange<Int> {
                let extra = try listings.advances(before: read, requiring: keys.subtracting(checks.map(\.requirement)))
                var window = self
                try window.advance(atLeast: extra.lower, upTo: extra.upper)
                return window.revisions
            }

            mutating func advance(atLeast minimum: Int, upTo maximum: Int) throws {
                let lower = revisions.lowerBound
                let upper = revisions.upperBound + min(maximum, final - revisions.upperBound)
                guard minimum <= upper - lower else { throw DuskError.incompatible }
                revisions = (lower + minimum)...upper
            }

            // Report changes to membership and identity here. The caller
            // compares the hold once, after all checks in the visit.
            mutating func retain(_ listing: Listing, candidates: inout Set<String>) throws -> Bool {
                var changed = false
                for (key, issue, required) in listing {
                    if let index = checks.firstIndex(where: { $0.requirement == key }) {
                        guard required else { continue }
                        if let original = checks[index].issueID {
                            if original != issue && hold != .prerequisiteLimit { hold = .identity }
                        } else {
                            checks[index].issueID = issue
                            changed = true
                        }
                        continue
                    }
                    guard checks.count < Requirement.limit else {
                        if required { hold = .prerequisiteLimit }
                        continue
                    }
                    let possible = listings.issues[key] == issue
                    if !required || possible {
                        listings.issues[key] = issue
                        candidates.insert(key)
                    }
                    guard required else { continue }
                    if possible { listings.required.insert(key) }
                    else { changed = true }
                    try pins[key, default: Blocker()].retain(issue: issue, delivery: nil)
                    checks.append(.pendingDelivery(key, issueID: issue, reason: "Listed blocker needs delivery evidence."))
                }
                return changed
            }

            // Both aliases read the starting snapshot. The writer installs each
            // in turn, so a later read must also cover any earlier additions.
            // A failed read leaves the previous checks in place.
            mutating func observe(
                _ value: ReviewObservation, proofs: [String: Check], completedDirect: Bool
            ) throws -> Bool {
                var next = value.prerequisites
                guard next.count <= Requirement.limit, checks.allSatisfy({ old in
                    next.contains { $0.requirement == old.requirement }
                }) else { throw DuskError.incompatible }
                for i in next.indices {
                    let key = next[i].requirement
                    let prior = check(key)
                    if next[i].verified, prior?.delivery?.head != nil, prior?.delivery?.merge == nil {
                        throw DuskError.incompatible
                    }
                    var pin = Blocker(issue: prior?.issueID, delivery: prior?.delivery)
                    let proof = proofs[key]?.delivery
                    try pin.retain(issue: next[i].issueID, delivery: proof ?? next[i].delivery)
                    next[i].issueID = pin.issue
                    if proof == nil { next[i].delivery = pin.delivery }
                    // The writer keeps the original read time on a repeated proof.
                    if prior?.verified == true && next[i].verified {
                        next[i].proofReadOrder = prior?.proofReadOrder
                        // Older receipts may record the merge only in the proof. Within
                        // a batch, the next alias still sees the raw delivery.
                        if completedDirect, let proof { next[i].delivery = proof }
                    }
                }
                revisions = try revisions(before: next)
                listings = Listings()
                let changed = next != checks || digest != value.issue?.digest
                checks = next
                digest = value.issue?.digest
                return changed
            }

            // Keep the raw merge for the next alias. The writer restores
            // canonical merges only when it loads the next committed snapshot.
            mutating func restoreMerges() throws {
                for index in checks.indices {
                    let check = checks[index]
                    guard check.verified, check.outcome == .mergedDelivery,
                          let delivery = check.delivery, delivery.head != nil, delivery.merge == nil else { continue }
                    checks[index].delivery?.merge = try delivery.verifiedMerge(in: check.evidence)
                }
            }

            // Failed reads can identify a delivery, but only a verified result fixes its head.
            // An existing proof survives a conflicting lookup.
            mutating func bind(_ key: String, issue: String?, delivery: Check.Delivery?) throws -> Bool {
                guard let index = checks.firstIndex(where: { $0.requirement == key }) else { return false }
                let prior = checks[index]
                var pin = Blocker(issue: prior.issueID, delivery: prior.delivery)
                let object = delivery.map { Check.Delivery(item: $0.item, id: $0.id, head: nil) }
                do {
                    try pin.retain(issue: issue, delivery: object)
                } catch DuskError.incompatible {
                    if hold != .prerequisiteLimit { hold = .identity }
                    return false
                }
                if prior.outcome == .mergedDelivery { pins[key] = pin }
                guard pin.issue != prior.issueID || pin.delivery != prior.delivery else { return false }
                checks[index].issueID = pin.issue
                checks[index].delivery = pin.delivery
                return true
            }

            mutating func retainFailedRead(
                _ read: ReviewObservation, choice: Selection, ownTerms: Bool,
                listing: Listing, candidates: inout Set<String>
            ) throws -> Bool {
                guard read.target.repository == choice.target.repository else { return false }
                var changed = false
                if let issue = read.issue, issue.id == choice.target.issueID,
                   issue.number == choice.observation.issue?.number {
                    changed = try retain(listing, candidates: &candidates) || digest != issue.digest
                    digest = issue.digest
                }
                // A base change prevents installation even when the read reached the original pull.
                if read.target.number == choice.target.number && read.target.pullID == choice.target.pullID {
                    for check in read.prerequisites where check.outcome == .mergedDelivery {
                        if try bind(check.requirement, issue: check.issueID, delivery: ownTerms ? check.delivery : nil) {
                            changed = true
                        }
                    }
                }
                return changed
            }

            // Compare all changes from one visit before advancing its revision.
            mutating func visit(
                _ read: ReviewObservation, choice: Selection, another: Bool, protected: Bool,
                applicable: Bool, ownTerms: Bool, held: Bool, completedDirect: Bool,
                additions: [Requirement], listing: Listing, candidates: inout Set<String>
            ) throws -> Bool {
                let previous = hold
                let changed: Bool
                // A supplied merge must agree with its own proof. Disagreement
                // between separate reads can instead explain an identity hold.
                if applicable {
                    for check in read.prerequisites where check.verified && check.outcome == .mergedDelivery {
                        if let pin = check.delivery, let merge = pin.merge,
                           try pin.verifiedMerge(in: check.evidence) != merge { throw DuskError.incompatible }
                    }
                }
                do {
                    guard applicable else { throw DuskError.incompatible }
                    let proofs = try AssignmentHistory.proofs(read.prerequisites.filter {
                        $0.verified && $0.outcome == .mergedDelivery
                    })
                    // Before admission the writer installs the candidate along
                    // with the read, even if a capacity hold survives. After
                    // admission a failed amendment retains only identities and
                    // listed blockers. The agreed terms stay fixed.
                    if admitted {
                        for term in additions {
                            let key = try GitHubItem(term.issue).key
                            guard proofs[key] != nil else {
                                if !held { throw DuskError.incompatible }
                                if previous != .prerequisiteLimit { hold = .held }
                                return try retainFailedRead(read, choice: choice, ownTerms: ownTerms,
                                                            listing: listing, candidates: &candidates) || previous != hold
                            }
                        }
                    }
                    let next = admitted ? terms : try amending(additions)
                    changed = try observe(read, proofs: proofs, completedDirect: completedDirect) || terms != next
                    terms = next
                    candidates.removeAll()
                    if !another && !protected && previous != .prerequisiteLimit { hold = nil }
                    if another && changed && hold == nil { hold = .observation }
                } catch DuskError.incompatible where held {
                    let missing = read.target == choice.target && checks.contains { check in
                        !read.prerequisites.contains { $0.requirement == check.requirement }
                    }
                    if previous != .prerequisiteLimit { hold = missing ? .observation : .identity }
                    return try retainFailedRead(read, choice: choice, ownTerms: ownTerms,
                                                listing: listing, candidates: &candidates) || previous != hold
                }
                return changed || previous != hold
            }

            mutating func interrupt(
                _ read: ObservationProgress?, choice: Selection, gap: DuskError, ownTerms: Bool,
                listing: Listing, candidates: inout Set<String>
            ) throws -> Bool {
                let previous = hold
                if previous != .prerequisiteLimit { hold = gap }
                guard let read else { return hold != previous }
                var changed = false
                if read.sameIssue(as: choice) {
                    changed = try retain(listing, candidates: &candidates) || digest != read.issue?.digest
                    digest = read.issue?.digest
                }
                if read.samePull(as: choice) {
                    for (key, detail) in read.dependencies {
                        if try bind(key, issue: detail.issueID, delivery: ownTerms ? detail.delivery : nil) {
                            changed = true
                        }
                    }
                }
                return changed || hold != previous
            }

            // Reduce the proposal against the live row. A delayed decision
            // can add a pending check or bind an object to an existing check.
            // It cannot install a head, replace the pending reason or take
            // precedence over a proof accepted while discovery was in flight.
            mutating func reduce(
                _ proposal: SelectionWindow, from source: SelectionWindow, supplied: [Requirement]
            ) throws {
                for check in proposal.checks {
                    let key = check.requirement
                    guard let issue = check.issueID, self.check(key)?.verified != true else { continue }
                    var object = check.delivery
                    if check.verified {
                        guard self.check(key) != nil else { continue }
                        let named = (terms + supplied).contains { term in
                            guard let item = term.delivery else { return false }
                            return (try? GitHubItem(term.issue).key) == key
                                && (try? GitHubItem(item).key) == object?.item
                        }
                        if !named { object = nil }
                    } else if source.check(key) == check {
                        continue
                    }
                    let nomination = object.map { Check.Delivery(item: $0.item, id: $0.id, head: nil) }
                    if let i = checks.firstIndex(where: { $0.requirement == key }) {
                        var pin = Blocker(issue: checks[i].issueID, delivery: checks[i].delivery)
                        do {
                            try pin.retain(issue: issue, delivery: nomination)
                            checks[i].issueID = pin.issue
                            checks[i].delivery = pin.delivery
                        } catch DuskError.incompatible {
                            if hold != .prerequisiteLimit { hold = .identity }
                            continue
                        }
                    } else {
                        guard check.outcome == .mergedDelivery else { continue }
                        guard checks.count < Requirement.limit else {
                            hold = .prerequisiteLimit
                            continue
                        }
                        checks.append(check)
                    }
                    if check.outcome == .mergedDelivery {
                        try pins[key, default: Blocker()].retain(issue: issue, delivery: nomination)
                    }
                }
            }

            mutating func dispatched(at revision: Int) throws {
                guard ready, revisions.contains(revision) else { throw DuskError.incompatible }
                revisions = revision...revision
            }
        }

        /// A nomination identifies a pull, but only a verified delivery fixes its head and merge.
        private struct Blocker: Equatable {
            var issue: String?
            var delivery: Check.Delivery?

            mutating func retain(issue id: String?, delivery pin: Check.Delivery?) throws {
                if let id {
                    guard issue == nil || issue == id else { throw DuskError.incompatible }
                    issue = id
                }
                guard let pin else { return }
                if let delivery {
                    guard delivery.item == pin.item, !delivery.conflicts(with: pin) else { throw DuskError.incompatible }
                    if delivery.head != nil { return }
                }
                delivery = pin
            }

            func covered(by check: Check?) -> Bool {
                guard let check, check.outcome == .mergedDelivery, let proof = check.delivery,
                      issue == nil || issue == check.issueID else { return false }
                guard let delivery else { return true }
                return delivery.item == proof.item && !delivery.conflicts(with: proof)
            }
        }

        // Track the minimum edits witnessed since the last assessment. An edit
        // followed by a reversion still counts twice, even in the same second.
        private struct LinkedIssue {
            let baseline: IssueDigest
            var digest: String
            var pending = 0

            mutating func read(_ value: String) {
                if digest != value {
                    pending += 1
                    digest = value
                }
            }

            // Only overlapping requests need neighboring samples. Keep the
            // displayed digest at each read so a delayed request can recover
            // the baseline it saw, even after another receipt changed it.
            typealias Sample = Evidence.Confirmation.Sample
            var reads: [(revision: Int, digest: String, samples: [Sample])] = []

            mutating func record(_ samples: [Sample], source: Int, revision: Int) {
                var before = baseline.digest
                var newer = Evidence.Confirmation()
                if source < revision - 1, samples.contains(where: { $0.supersededAt != nil }) {
                    let orders = samples.map(\.order).sorted()
                    for read in reads.reversed() {
                        if read.revision <= source {
                            before = read.digest
                            break
                        }
                        var other = Evidence.Confirmation()
                        other.samples = read.samples
                        newer.include(other, around: orders)
                    }
                }
                var neighbors = (newer.samples ?? [])[...]
                for sample in samples {
                    while let prior = neighbors.first, prior.order < sample.order {
                        neighbors.removeFirst()
                        if let end = prior.supersededAt, end < sample.order { continue }
                        before = prior.digest
                    }
                    if sample.supersededAt == nil {
                        read(sample.digest)
                    } else if let next = neighbors.first, sample.digest != digest,
                              sample.digest != before, sample.digest != next.digest {
                        // The later read chose the display value. An intervening
                        // edit still belongs to the task until it is assessed.
                        pending += 1
                    }
                    before = sample.digest
                }
                if !samples.isEmpty || digest != (reads.last?.digest ?? baseline.digest) {
                    reads.append((revision, digest, samples))
                }
            }
        }

        mutating func recordEdits(_ evidence: Evidence, revision: Int, records: Records) throws -> Set<UUID> {
            var edits = Set<UUID>()
            var ids = Set(evidence.rechecked)
            if let id = evidence.selection { ids.insert(id) }
            if let reads = evidence.confirmations { ids.formUnion(reads.keys) }
            for id in ids {
                guard var issue = issues.removeValue(forKey: id) else { continue }
                let pending = issue.pending
                let samples = evidence.confirmations?[id]?.samples ?? []
                // A stale refusal keeps only the samples the writer applied.
                // Its original discovery can predate a more recent assessment.
                if evidence.sourceRevision == revision - 1 {
                    let selection = try records.selection(id)
                    let digests = evidence.observations.compactMap { read -> String? in
                        guard read.target.repository == selection.target.repository, let value = read.issue,
                              value.id == issue.baseline.id, value.number == issue.baseline.number else { return nil }
                        return value.digest
                    }
                    // A failed listing can follow a successful issue read. When
                    // samples exist, count that read once, at its recorded position.
                    let interrupted = evidence.interruptedIssues?[id]?.linkedIssue
                    if samples.isEmpty {
                        for digest in digests { issue.read(digest) }
                        if let read = interrupted, read.matches(selection) { issue.read(read.issue.digest) }
                    } else {
                        guard Set(digests).isSubset(of: samples.map(\.digest)) else { throw DuskError.incompatible }
                        if let read = interrupted, read.matches(selection) {
                            guard samples.contains(where: { $0.order == read.order && $0.digest == read.issue.digest })
                            else { throw DuskError.incompatible }
                        }
                    }
                }
                issue.record(samples, source: evidence.sourceRevision, revision: revision)
                if issue.pending != pending { edits.insert(id) }
                issues[id] = issue
            }
            return edits
        }

        func requireAssessmentSettled(_ task: ReviewTask, at revision: Int? = nil) throws {
            let last = assessments[task.id]?.record
            guard (issues[task.selection]?.pending ?? 0) == 0, last?.finding != .material,
                  revision == nil || revision == (last?.revision ?? 0) + 1
            else { throw DuskError.incompatible }
        }

        // A check can come from the caller, an earlier selection, or a
        // repository listing. Only the listing is shared with another pull.
        private typealias Listing = [(key: String, issue: String, required: Bool)]

        private func listing(
            at position: Int, in evidence: Evidence, command: Change, records: Records,
            nominated: [Candidate]?
        ) throws -> Listing {
            let read = evidence.observations[position]
            guard let issue = read.issue, issue.id == read.target.issueID else { return [] }
            let mask = evidence.nativeBlockers.flatMap { $0.indices.contains(position) ? $0[position] : nil }
            let original = records.selections.prefix(rosterCount).first {
                $0.target.repository == read.target.repository && $0.target.number == read.target.number
                    && $0.target.pullID == read.target.pullID
            }
            var source = original.flatMap { state(of: $0.id, at: evidence.sourceRevision) }
            var terms = source?.terms
            switch command {
            case .select:
                terms = designation(nominated, at: position)?.requirements
                if terms != source?.terms { source = nil }
            case .refresh(let request):
                if let additions = request.requirements { terms?.append(contentsOf: additions) }
            default: break
            }
            let requested = try terms.map { try Set($0.map { try GitHubItem($0.issue).key }) }
            var result = Listing()
            for (index, check) in read.prerequisites.enumerated() {
                guard let issue = check.issueID else { continue }
                let key = check.requirement
                if let mask, mask & (1 << index) == 0 { continue }
                // With no mask, a typed lookup can supply its own issue ID.
                // A new key outside the request still had to come from the list.
                let carried = source?.check(key) != nil || source?.listings.issues[key] != nil
                let required = mask != nil || check.outcome != .mergedDelivery
                    || (requested?.contains(key) == false && !carried)
                result.append((key, issue, required))
            }
            return result.sorted { $0.key < $1.key }
        }

        private func listing(_ progress: ObservationProgress) -> Listing {
            progress.blockers.map { (key: $0.key, issue: $0.value, required: true) }
                .sorted { $0.key < $1.key }
        }

        private typealias RelatedListing = (repository: Int64, issue: IssueDigest, listing: Listing)

        // During resume, an interruption occupies its own position in the roster.
        // A delegated choice stops at the first failure, after its completed reads.
        private func relatedListings(
            _ command: Change, evidence: Evidence, records: Records, listings: [Listing]
        ) throws -> [RelatedListing] {
            var result = [RelatedListing]()
            func append(_ progress: ObservationProgress?) {
                guard let progress, let issue = progress.linkedIssue?.issue else { return }
                result.append((progress.repository, issue, listing(progress)))
            }
            var position = 0
            func completed() {
                let read = evidence.observations[position]
                if let issue = read.issue {
                    result.append((read.target.repository, issue, listings[position]))
                }
                position += 1
            }
            if case .resume = command {
                for id in evidence.rechecked {
                    if let progress = evidence.interruptedIssues?[id] {
                        append(progress)
                    } else if position < listings.count {
                        let target = try records.selection(id).target
                        let read = evidence.observations[position].target
                        if read.repository == target.repository && read.number == target.number { completed() }
                    }
                }
            }
            while position < listings.count { completed() }
            if case .resume = command { return result }
            // The writer can index the same interrupted lookup under several peers.
            if case .refresh(let request) = command {
                append(evidence.interruptedIssues?[request.selection])
            } else if let id = evidence.selection {
                append(evidence.interruptedIssues?[id])
            } else {
                append(evidence.rechecked.lazy.compactMap { evidence.interruptedIssues?[$0] }.first)
            }
            return result
        }

        /// A refusal can still reconcile a selection. The same visit may change
        /// its proof, its linked issue and its hold, but advances it only once.
        mutating func retainUpdates(
            _ command: Change, evidence: Evidence, receipt: Reply, revision: Int,
            nominated: [Candidate]?, records: Records
        ) throws {
            var nomination: SelectionWindow?
            if case .refresh(let request) = command {
                nomination = try checkRefresh(request, evidence: evidence, receipt: receipt, records: records)
            }
            guard !windows.isEmpty else { return }
            let edits = try recordEdits(evidence, revision: revision, records: records)
            let batch: Bool
            switch command {
            case .select, .resume: batch = true
            case .admit, .refresh, .authorizeAdmission, .recordAssessment, .authorizeAssignment, .replaceAssignment:
                batch = false
            default: return
            }
            let committed = receipt.kind == .committed
            let fresh = evidence.sourceRevision == revision - 1
            // A named permission can expire during discovery without a new
            // revision. The writer reduces that proposal to retained changes.
            let reduced: Bool
            if case .select(let order) = command, order.grant != nil, !committed,
               receipt.message == DuskError.authority.rawValue {
                reduced = true
            } else { reduced = !fresh }
            let listings = try evidence.observations.indices.map {
                try listing(at: $0, in: evidence, command: command, records: records, nominated: nominated)
            }
            let related = try relatedListings(command, evidence: evidence, records: records, listings: listings)
            var ids = Set(evidence.rechecked)
            if let id = evidence.selection { ids.insert(id) }
            for id in ids {
                guard var window = windows[id] else { continue } // Created by this choice.
                let choice = try records.selection(id)
                let direct = evidence.selection == id
                let hold = direct ? evidence.gap : evidence.holds[id.uuidString]
                // Reduction can add a restriction, but cannot clear a live hold.
                // Every held selection that the writer rechecked needs its own entry.
                if reduced && window.hold != nil && hold == nil { throw DuskError.incompatible }
                let complete = !reduced && hold == nil && (batch ? evidence.rechecked.contains(id) : direct)
                var candidates = Set<String>()
                let matches = evidence.observations.indices.filter { evidence.observations[$0].target == choice.target }
                let initialHold = window.hold
                let live = window
                let source = state(of: id, at: evidence.sourceRevision)
                if reduced {
                    guard let source else { throw DuskError.incompatible }
                    window = source
                }
                var additions: [Requirement] = []
                var submitted: Int?
                if case .refresh(let request) = command, request.selection == id, let terms = request.requirements {
                    additions = terms
                    submitted = request.revision
                    if let nomination { window = nomination }
                }
                var minimum = 0
                var maximum = 0

                // A receipt can omit the reason for a failed delivery check.
                // Keep one alternative with the prior proof and its own count
                // until a later visit or the recorded hold resolves it.
                var retained = window.retainingProof.map { (window: $0, changes: 0, keys: Set<String>()) }
                window.dispute = nil
                if reduced || batch || direct {
                    var seen = false
                    for (position, read) in evidence.observations.enumerated() {
                        var protected = false
                        var applicable = read.target == choice.target
                        var ownTerms = true
                        if case .select(let order) = command {
                            guard order.project == choice.project,
                                  let alias = designation(nominated, at: position) else { continue }
                            let names = choice.observation.numbers.union(choice.candidate.numbers)
                            guard !names.isDisjoint(with: alias.numbers) || read.overlaps(choice.observation)
                            else { continue }
                            ownTerms = alias.requirements == window.terms
                            applicable = applicable && ownTerms
                            if let issue = choice.reverseIssueNumber {
                                protected = alias.pullRequest != nil || (try? GitHubItem(alias.item).number) != issue
                            }
                        } else if !applicable {
                            guard read.target.repository == choice.target.repository,
                                  read.target.number == choice.target.number,
                                  read.target.pullID == choice.target.pullID else { continue }
                        }

                        func apply(to current: inout SelectionWindow, keys: inout Set<String>) throws -> Int {
                            let changed = try current.visit(
                                read, choice: choice, another: seen, protected: protected,
                                applicable: applicable, ownTerms: ownTerms, held: reduced || hold != nil,
                                completedDirect: complete && !batch && evidence.observations.count == 1,
                                additions: additions, listing: listings[position], candidates: &keys)
                            return changed ? 1 : 0
                        }
                        let prior = retained ?? (window: window, changes: minimum, keys: candidates)
                        minimum += try apply(to: &window, keys: &candidates)
                        if applicable, reduced || hold != nil, prior.window.checks != window.checks,
                           SelectionWindow.sharedConflict(in: read, prior: prior.window) {
                            var kept = prior
                            let old = kept.window.hold
                            if old != .prerequisiteLimit { kept.window.hold = .identity }
                            let changed = try kept.window.retainFailedRead(
                                read, choice: choice, ownTerms: ownTerms,
                                listing: listings[position], candidates: &kept.keys)
                            if changed || kept.window.hold != old { kept.changes += 1 }
                            retained = kept
                        } else if var kept = retained {
                            kept.changes += try apply(to: &kept.window, keys: &kept.keys)
                            retained = kept
                        }
                        seen = true
                    }
                }
                // Use the failure at this visit, before related issue evidence
                // can restore a different hold on the same decision.
                let partial = evidence.interruptedIssues?[id]
                var failure: DuskError?
                var ownTerms = true
                if case .select = command, let gap = evidence.gap,
                   let failed = designation(nominated, at: evidence.observations.count),
                   partial != nil || !failed.numbers.isDisjoint(with: choice.observation.numbers) {
                    ownTerms = failed.requirements == window.terms
                    if !reduced && hold == .identity && gap != .identity {
                        guard hasConflict(choice, in: evidence, ownTerms: ownTerms) else { throw DuskError.incompatible }
                    }
                    failure = gap
                } else if partial != nil {
                    failure = reduced ? evidence.gap ?? hold ?? .observation : hold
                }
                if let failure {
                    let partialListing = partial.map { listing($0) } ?? []
                    if var kept = retained {
                        if try kept.window.interrupt(partial, choice: choice, gap: failure, ownTerms: ownTerms,
                                                     listing: partialListing, candidates: &kept.keys) {
                            kept.changes += 1
                        }
                        retained = kept
                    }
                    if try window.interrupt(partial, choice: choice, gap: failure, ownTerms: ownTerms,
                                            listing: partialListing, candidates: &candidates) {
                        minimum += 1
                    }
                }
                if !reduced, let kept = retained, window.hold != hold, kept.window.hold == hold {
                    // Only the conflict explains the recorded hold.
                    window = kept.window
                    candidates = kept.keys
                    minimum = kept.changes
                    retained = nil
                }
                if reduced {
                    // A delayed decision applies to the current row just once,
                    // regardless of how many aliases contributed to its proposal.
                    guard let source else { throw DuskError.incompatible }
                    if hold == nil, let partial, window.hold != nil {
                        let confirmation = confirmsInterruptedDelivery(
                            partial, for: choice, after: evidence.sourceRevision, before: revision, in: live)
                        guard confirmation == true || (confirmation == nil && selectionAdvanced(from: source, to: live))
                        else { throw DuskError.incompatible }
                    }
                    // Reduce both possible proposals before comparing with the saved hold.
                    // A rejected delivery can leave only a new listing, without its details.
                    let proposal = window
                    if retained != nil || live.dispute != nil {
                        var kept = live.retainingProof ?? live
                        kept.dispute = nil
                        try kept.reduce(retained?.window ?? proposal, from: source.retainingProof ?? source,
                                        supplied: additions)
                        if kept.hold != .prerequisiteLimit { kept.hold = hold }
                        retained = (kept, 1, [])
                    }
                    window = live
                    window.dispute = nil
                    try window.reduce(proposal, from: source, supplied: additions)
                    candidates.removeAll()
                    minimum = 1
                } else if direct, let submitted {
                    window.revisions = submitted...submitted
                    retained?.window.revisions = submitted...submitted
                }
                if hold != initialHold || edits.contains(id) { minimum = max(minimum, 1) }
                // Older receipts can omit a peer's issue samples.
                if !direct && !batch && evidence.confirmations?[id]?.samples == nil { maximum = 1 }

                if complete, matches.count == 1, let position = matches.first {
                    for check in evidence.observations[position].prerequisites where check.outcome == .mergedDelivery {
                        let key = try GitHubItem(check.requirement).key
                        let pin: Check.Delivery?
                        if check.verified {
                            pin = try Self.proofs([check])[key]?.delivery
                        } else {
                            pin = check.delivery.map { .init(item: $0.item, id: $0.id, head: nil) }
                        }
                        try window.pins[key, default: Blocker()].retain(issue: check.issueID, delivery: pin)
                    }
                }
                // Related listings follow the selection's own visits. They
                // can add a blocker, but cannot charge an advanced row twice.
                for sample in related where sample.repository == choice.target.repository
                    && sample.issue.id == choice.target.issueID && sample.issue.number == choice.observation.issue?.number {
                    if var kept = retained {
                        if try kept.window.retain(sample.listing, candidates: &kept.keys) {
                            kept.changes = max(kept.changes, 1)
                        }
                        retained = kept
                    }
                    if try window.retain(sample.listing, candidates: &candidates) {
                        minimum = max(minimum, 1)
                    }
                }
                func finish(_ state: inout SelectionWindow, changes: Int, keys: Set<String>) throws -> Bool {
                    if state.hold == .prerequisiteLimit && hold != .prerequisiteLimit { return false }
                    if changes > state.final - state.revisions.lowerBound { return false }
                    state.hold = hold
                    if let issue = issues[id] { state.digest = issue.digest }
                    try state.restoreMerges()
                    let upper = max(changes, maximum)
                    state.listings.record(keys, otherChanges: changes...upper)
                    try state.advance(atLeast: changes, upTo: upper)
                    return state.pins.count <= Requirement.limit
                }
                let installed = try finish(&window, changes: minimum, keys: candidates)
                if var kept = retained, kept.window.hold == hold {
                    if hold != initialHold || edits.contains(id) { kept.changes = max(1, kept.changes) }
                    if try finish(&kept.window, changes: kept.changes, keys: kept.keys) {
                        if !installed {
                            window = kept.window
                        } else if kept.window != window {
                            window.dispute = .init(checks: kept.window.checks, pins: kept.window.pins,
                                                   listings: kept.window.listings, revisions: kept.window.revisions)
                        }
                    } else if !installed { throw DuskError.incompatible }
                } else if !installed { throw DuskError.incompatible }
                windows[id] = window
            }
        }

        // Only the stored turn and the completed observation can support reliance
        // on an assessment. The external draft may no longer exist at reopen.
        mutating func assess(
            _ record: Assessment, caller: String, receipt: Reply, revision: Int,
            evidence: Evidence, db: Database, records: Records
        ) throws {
            let task = try records.task(record.task)
            let previous = assessments[task.id]
            guard admissions.contains(task.selection), receipt.reference == task.id.uuidString,
                  caller == records.owner, record.agreementRevision == task.agreementRevision,
                  record.author == task.agreement.responsible, record.assessmentReference.isMeaningful,
                  record.assessmentReference != record.author.roleReference, record.rationale.isMeaningful,
                  record.finding != .material || record.affected.contains(.review),
                  previous?.record.finding != .material, record.revision > (previous?.record.revision ?? 0) + 1,
                  record.revision < task.revision,
                  record.assessedAt >= (previous?.record.assessedAt ?? task.acceptedAt),
                  let row = try Row.fetchOne(db, sql: "SELECT task, body FROM assessments WHERE revision=?",
                                             arguments: [revision]), try row.id("task") == task.id
            else { throw DuskError.incompatible }
            // Discovery checked the turn before the decision sampled the wall clock again.
            // Both samples must cover the assessment, even if the clock moved back.
            let saved = try row.body(AttributedAssessment.self)
            guard saved.submittedBy == caller, try Wire.encode(saved.record) == Wire.encode(record),
                  let proof = saved.verification, record.assessedAt <= proof.checkedAt, record.assessedAt <= evidence.observedAt,
                  [saved.sourceDigest, proof.digest].allSatisfy({ $0.utf8.count == 64 && $0.isObjectID }),
                  evidence.selection == task.selection, evidence.task == task.id, evidence.gap == nil,
                  evidence.holds[task.selection.uuidString] == nil, evidence.observations.count == 1,
                  let observed = evidence.observations.first, observed.target == task.target,
                  let issue = observed.issue, issue.id == task.target.issueID, issue.id == record.issue.id,
                  issue.number == record.issue.number else { throw DuskError.incompatible }

            // The linked issue can appear again in the same discovery. The
            // direct read identifies the turn, and the last read sets its digest.
            let read = evidence.confirmations?[task.selection]
            guard read?.assessment == read?.issue else { throw DuskError.incompatible }
            if let samples = read?.samples {
                guard let first = samples.first, first.order == read?.issue, first.digest == issue.digest,
                      let last = samples.last, last.order == read?.fingerprint, last.digest == record.issue.digest
                else { throw DuskError.incompatible }
            } else if issue != record.issue { throw DuskError.incompatible }
            guard let linked = issues[task.selection],
                  linked.pending <= record.revision - (previous?.record.revision ?? 0) - 1
            else { throw DuskError.incompatible }
            assignments[task.selection]?.issue = record.issue
            issues[task.selection]?.digest = record.issue.digest
            issues[task.selection]?.pending = 0
            assessments[task.id] = (record, (previous?.count ?? 0) + 1, read?.assessment)
        }

        func checkBaselines(_ records: Records) throws {
            guard rosterCount == records.selections.count, admissions.count == records.tasks.count,
                  spent.values.reduce(0, +) + effective.count + records.dispatch.renewals.count == records.uses.count,
                  assessments.values.reduce(0, { $0 + $1.count }) == records.assessments.count,
                  sources.count == records.revision - 1, sourceProjects.count == sources.count,
                  sourcePaused.count == sources.count
            else { throw DuskError.incompatible }
            var finalProjects = [String: String]()
            for project in records.projects {
                guard finalProjects.updateValue(project.repository.name, forKey: project.id) == nil
                else { throw DuskError.incompatible }
            }
            guard finalProjects == registeredProjects else { throw DuskError.incompatible }
            // A failed final visit cannot restore proof or silently remove a
            // pending blocker that the next refresh must still carry.
            for choice in records.selections {
                guard let window = windows[choice.id], choice.candidate.requirements == window.terms,
                      window.hold == choice.gap else { throw DuskError.incompatible }
                let saved = choice.observation.prerequisites
                func retains(_ state: SelectionWindow) -> Bool {
                    guard let revisions = try? state.revisions(before: saved),
                          revisions.contains(choice.revision) else { return false }
                    return state.checks.allSatisfy { check in
                        guard let row = saved.first(where: { $0.requirement == check.requirement }),
                              row.verified == check.verified, row.result == check.result, row.outcome == check.outcome,
                              row.evidence == check.evidence, check.issueID == nil || row.issueID == check.issueID
                        else { return false }
                        guard let pin = check.delivery else { return true }
                        guard let next = row.delivery, next.item == pin.item, !next.conflicts(with: pin)
                        else { return false }
                        return pin.head == nil || next.head == pin.head
                    }
                }
                guard retains(window) || window.retainingProof.map(retains) == true
                else { throw DuskError.incompatible }
            }
            for task in records.tasks {
                guard let linked = issues[task.selection] else {
                    guard task.baseline == nil else { throw DuskError.incompatible }
                    continue
                }
                let last = assessments[task.id]
                let count = last?.count ?? 0
                let credited = (last?.record.revision ?? 0) - count
                // An assessment advances the task once and credits only the
                // edits through its recorded revision. Admission credits none.
                guard let baseline = task.baseline, baseline.revision == count + 1,
                      task.revision >= baseline.revision, baseline.changes == task.revision - baseline.revision,
                      (baseline.assessedChanges ?? 0) == credited, baseline.changes - credited >= linked.pending,
                      baseline.issue == (last?.record.issue ?? linked.baseline),
                      baseline.assessedAt == (last?.record.assessedAt ?? task.acceptedAt),
                      baseline.materialHold == (last?.record.finding == .material),
                      (baseline.lastChangeAt != nil) == (baseline.changes > 0)
                else { throw DuskError.incompatible }
                if let last, !baseline.pendingChanges {
                    guard let change = baseline.lastChangeAt, change <= baseline.assessedAt,
                          last.order == nil || last.order == baseline.issueReadOrder else { throw DuskError.incompatible }
                }
                let pending = try task.needsAssessment(records.selection(task.selection))
                let duty = records.obligations.first { $0.task == task.id && $0.kind == .reassessment }
                if pending || baseline.changes > 0 {
                    guard let duty, duty.scope == task.target, duty.disposition == (pending ? .required : .verified)
                    else { throw DuskError.incompatible }
                } else if duty != nil { throw DuskError.incompatible }
            }
        }

        // Keep just the accepted issue and proofs needed by later assignments.
        // A repeat admission cannot replace the original observation.
        mutating func bindAdmission(_ admission: Admission, evidence: Evidence, records: Records) throws {
            let selection = admission.selection
            let revision = admission.revision
            let final = try records.selection(selection).revision
            guard let id = evidence.task, revision > 0, revision <= final else { throw DuskError.incompatible }
            let task = try records.task(id)
            guard task.selection == selection, evidence.selection == selection,
                  task.admissionGrant == admission.grant,
                  case .admission(let scope) = records.grants.first(where: { $0.id == admission.grant })?.scope,
                  scope.selection == selection, scope.revision == revision,
                  evidence.observations.count == 1, let first = evidence.observations.first,
                  first.target == task.target, first.issue?.id == task.target.issueID
            else { throw DuskError.incompatible }
            guard var window = windows[selection], window.revisions.contains(revision), window.ready
            else { throw DuskError.incompatible }
            window.revisions = revision...revision
            window.admitted = true
            windows[selection] = window
            if let issue = first.issue {
                issues[selection] = LinkedIssue(baseline: issue, digest: issue.digest)
            }
            guard assignedTasks.contains(id) else { return }
            let pins = try Self.proofs(task.prerequisites)
            guard try Self.proofs(first.prerequisites, links: evidence.confirmations?[selection]?.deliveries) == pins
            else { throw DuskError.incompatible }
            assignments[selection] = (first.issue, pins)
        }

        private func directObservation(_ evidence: Evidence, for task: ReviewTask) throws -> ReviewObservation {
            guard admissions.contains(task.selection), evidence.task == task.id,
                  evidence.selection == task.selection, evidence.gap == nil,
                  evidence.holds[task.selection.uuidString] == nil,
                  evidence.observations.count == 1, let observed = evidence.observations.first,
                  observed.target == task.target, observed.issue?.id == task.target.issueID,
                  evidence.interruptedIssues?[task.selection] == nil
            else { throw DuskError.incompatible }
            return observed
        }

        // Discovery validates a nomination before making any repository read.
        // Even a failed lookup must have named a pending requirement at that point.
        private func checkRefresh(
            _ request: Refresh, evidence: Evidence, receipt: Reply, records: Records
        ) throws -> SelectionWindow? {
            let partial = evidence.interruptedIssues?[request.selection]
            guard receipt.kind == .committed || evidence.gap != nil || !evidence.observations.isEmpty
                    || partial != nil else { return nil }
            guard var window = state(of: request.selection, at: evidence.sourceRevision),
                  evidence.observations.count <= 1, partial == nil || evidence.observations.isEmpty
            else { throw DuskError.incompatible }
            let choice = try records.selection(request.selection)
            guard try matches(choice, read: evidence.observations.first, partial: partial)
            else { throw DuskError.incompatible }
            let requested = try window.amending(request.requirements ?? [])
            let nativeMask: UInt32? = evidence.nativeBlockers.flatMap { masks in
                masks.indices.contains(0) ? masks[0] : nil
            }
            // A newer issue read can settle the identity conflict while the pull
            // failure still requires a hold. Use the same comparison as reduction.
            func reconcilesConflict(_ proof: Check) -> Bool {
                guard let partial, partial.samePull(as: choice), receipt.kind == .refused, evidence.selection == nil,
                      let revision = receipt.revision, evidence.sourceRevision < revision - 1,
                      let live = windows[choice.id], let current = live.check(proof.requirement),
                      current.verified, current.issueID == proof.issueID, current.delivery == proof.delivery,
                      let settled = confirmsInterruptedDelivery(
                        partial, for: choice, after: evidence.sourceRevision, before: revision, in: live)
                else { return false }
                let recorded = evidence.holds[choice.id.uuidString]
                if !evidence.rechecked.contains(choice.id) {
                    return recorded == nil && (settled || live.hold != nil)
                }
                let required: DuskError? = settled ? live.hold : (live.hold ?? .observation)
                return recorded == required
            }
            guard try SelectionWindow.covers(evidence.observations.first?.prerequisites ?? [],
                                              interrupted: partial, terms: requested, source: window,
                                              nativeBlockers: nativeMask, reconcilesConflict: reconcilesConflict)
            else { throw DuskError.incompatible }
            guard let terms = request.requirements else { return nil }
            guard let submitted = request.revision, !terms.isEmpty else { throw DuskError.incompatible }
            let task = window.admitted ? records.tasks.first { $0.selection == request.selection } : nil
            var candidate = choice.candidate
            candidate.requirements = terms
            try GitHubItem.validate(candidate, repository: records.project(choice.project).repository.name)

            let nominated = try Set(terms.map { try GitHubItem($0.issue).key })
            // An incomplete read has no new inventory. Only allow keys whose
            // membership was possible before this request.
            let inventory = receipt.kind == .committed
                ? evidence.observations.first?.prerequisites ?? [] : choice.observation.prerequisites
            let kept = window.retainingProof
            if kept?.permitsNomination(of: nominated, at: submitted, before: inventory) != true {
                window.dispute = nil
            }
            if !window.permitsNomination(of: nominated, at: submitted, before: inventory) {
                guard let other = window.retainingProof else { throw DuskError.incompatible }
                window = other
            }
            for term in terms {
                let key = try GitHubItem(term.issue).key
                guard term.outcome == .mergedDelivery, let pull = term.delivery, let head = term.head,
                      task?.prerequisites.contains(where: { $0.requirement == key }) != true
                else { throw DuskError.incompatible }
                if let original = try window.terms.first(where: { try GitHubItem($0.issue).key == key }) {
                    guard original.outcome == term.outcome, original.result == nil else { throw DuskError.incompatible }
                    if let named = original.delivery, try GitHubItem(named).key != GitHubItem(pull).key {
                        throw DuskError.incompatible
                    }
                }
                if let prior = window.check(key)?.delivery ?? window.pins[key]?.delivery {
                    guard try GitHubItem(pull).key == prior.item, prior.head == nil || prior.head == head
                    else { throw DuskError.incompatible }
                }
            }
            guard receipt.kind == .committed, let task else { return window }
            let observed = try directObservation(evidence, for: task)
            let keys = try observed.prerequisites.map { try GitHubItem($0.requirement).key }
            guard keys.count <= Requirement.limit, Set(keys).count == keys.count else { throw DuskError.incompatible }
            let verified = try Self.proofs(observed.prerequisites.filter(\.verified),
                                           links: evidence.confirmations?[task.selection]?.deliveries)
            for term in terms {
                let key = try GitHubItem(term.issue).key
                guard let pull = term.delivery, let check = verified[key], check.requirement == key,
                      let pin = check.delivery, pin.item == (try GitHubItem(pull).key), pin.head == term.head,
                      window.pins[key]?.covered(by: check) != false
                else { throw DuskError.incompatible }
                if let prior = assignments[task.selection]?.checks[key] {
                    guard Blocker(issue: prior.issueID, delivery: prior.delivery).covered(by: check)
                    else { throw DuskError.incompatible }
                }
            }
            return window
        }

        // A later assessment can change the linked issue and revision. It cannot
        // change the accepted target or remove a previously verified requirement.
        private mutating func checkAssignment(
            _ evidence: Evidence, task: ReviewTask, scope: AssignmentScope
        ) throws {
            let observed = try directObservation(evidence, for: task)
            let read = evidence.confirmations?[task.selection]
            try requireReady(task, at: scope.revision)
            guard let prior = assignments[task.selection], observed.issue == prior.issue,
                  read?.assessment == nil, scope.revision > 0, scope.revision <= task.revision
            else { throw DuskError.incompatible }
            if let samples = read?.samples {
                guard let issue = observed.issue, let first = samples.first, first.order == read?.issue,
                      samples.last?.order == read?.fingerprint,
                      samples.allSatisfy({ $0.supersededAt == nil && $0.digest == issue.digest }),
                      zip(samples, samples.dropFirst()).allSatisfy({ $0.order <= $1.order })
                else { throw DuskError.incompatible }
            }
            let checks = try Self.proofs(observed.prerequisites, links: read?.deliveries)
            guard prior.checks.allSatisfy({ checks[$0.key] == $0.value }),
                  windows[task.selection]?.pins.allSatisfy({ $0.value.covered(by: checks[$0.key]) }) != false,
                  checks.allSatisfy({ prior.checks[$0.key] != nil || $0.value.outcome == .mergedDelivery })
            else { throw DuskError.incompatible }
            assignments[task.selection] = (observed.issue, checks)
        }

        /// A fresh read can prove the same delivery at a different time.
        private static func proofs(
            _ checks: [Check], links: [String: Evidence.Confirmation.Proof]? = nil
        ) throws -> [String: Check] {
            guard checks.count <= Requirement.limit else { throw DuskError.incompatible }
            var result: [String: Check] = [:]
            for var check in checks {
                guard check.verified, let item = try? GitHubItem(check.requirement), result[item.key] == nil
                else { throw DuskError.incompatible }
                check.proofReadOrder = nil
                if check.outcome == .mergedDelivery || check.delivery != nil {
                    guard check.outcome == .mergedDelivery, check.issueID?.isMeaningful == true,
                          var delivery = check.delivery, delivery.id.isMeaningful, delivery.head?.isObjectID == true,
                          (try? GitHubItem(delivery.item, repository: item.repository).key) == delivery.item
                    else { throw DuskError.incompatible }
                    let merge = try delivery.verifiedMerge(in: check.evidence)
                    guard delivery.merge == nil || delivery.merge == merge else { throw DuskError.incompatible }
                    delivery.merge = merge
                    guard !result.values.compactMap(\.delivery).contains(where: delivery.conflicts)
                    else { throw DuskError.incompatible }
                    check.delivery = delivery
                }
                result[item.key] = check
            }
            for (key, link) in links ?? [:] {
                guard let check = result[key], link.issueID == check.issueID,
                      let pin = check.delivery, link.delivery.item == pin.item, link.delivery.head == pin.head,
                      !pin.conflicts(with: link.delivery) else { throw DuskError.incompatible }
            }
            return result
        }

        mutating func assign(
            _ request: Permission<AssignmentScope>, replacing predecessor: UUID? = nil,
            evidence: Evidence, receipt: Reply, revision: Int, db: Database, records: Records, prior: inout DispatchLedger
        ) throws {
            let time = evidence.observedAt
            let scope = request.scope
            let task = try records.task(scope.task)
            let project = try records.selection(task.selection).project
            try checkAssignment(evidence, task: task, scope: scope)
            guard !paused, !restrictedTasks.contains(task.id),
                  request.expected == Preconditions(history: records.history, settings: settings, authority: authority),
                  request.useLimit == 1, time < request.validUntil,
                  let intent = records.intents.first(where: { $0.operation.uuidString == receipt.reference }),
                  intent.scope.sameEffect(as: scope), prior.successors[intent.operation] == nil,
                  !prior.stopped.contains(intent.operation), prior.provenUnsent(intent.operation)
            else { throw DuskError.incompatible }

            let id = intent.operation
            let use: GrantUse
            if let earlier = effective[id] {
                // A reassessment may advance the task without changing the work.
                guard predecessor == nil, earlier.grant.validUntil <= time, try db.tableExists("renewals"),
                      case .assignment(let previous) = earlier.grant.scope, previous.revision <= scope.revision,
                      let row = try Row.fetchOne(db, sql: "SELECT body FROM renewals WHERE revision=?", arguments: [revision])
                else { throw DuskError.incompatible }
                use = try row.body(GrantUse.self)
                prior.renewals.append(use)
            } else {
                guard intent.scope == scope, intent.preparedAt == time,
                      let row = try Row.fetchOne(db, sql: "SELECT * FROM grantUses WHERE operation=?", arguments: [id.uuidString]),
                      try row.id("permission") == intent.permission else { throw DuskError.incompatible }
                use = try row.body(GrantUse.self)
                guard use.grant == intent.permission else { throw DuskError.incompatible }
                if let old = predecessor {
                    guard let original = effective[old], case .assignment(let previous) = original.grant.scope,
                          previous.task == scope.task, previous.responsibility == scope.responsibility,
                          let originalIntent = records.intents.first(where: { $0.operation == old }),
                          !originalIntent.scope.sameEffect(as: scope) || originalIntent.agreementRevision != intent.agreementRevision,
                          prior.successors[old] == nil, prior.provenUnsent(old), !prior.stopped.contains(old),
                          records.dispatch.successors[old] == id else { throw DuskError.incompatible }
                    prior.successors[old] = id
                }
            }
            guard use.operation == id, use.at == time, issued.insert(use.grant).inserted,
                  records.uses.filter({ $0.grant == use.grant }).count == 1,
                  let row = try Row.fetchOne(db, sql: "SELECT body FROM grants WHERE id=? AND project=?",
                                             arguments: [use.grant.uuidString, project])
            else { throw DuskError.incompatible }
            let grant = try row.body(Grant.self)
            guard grant.id == use.grant, grant.project == project, grant.issuer == records.owner,
                  grant.issuedAt == time, grant.expected == request.expected, grant.scope == .assignment(scope),
                  grant.validUntil == request.validUntil, grant.useLimit == request.useLimit
            else { throw DuskError.incompatible }
            effective[id] = (intent.permission, grant)
        }

        mutating func requireReady(_ task: ReviewTask, at revision: Int? = nil) throws {
            try requireAssessmentSettled(task, at: revision)
            guard windows[task.selection]?.ready == true else { throw DuskError.incompatible }
            // A ready selection cannot have an outstanding, unobserved blocker.
            windows[task.selection]?.listings = Listings()
        }

        // Check a newly recorded claim, or the same claim just before initiation.
        // Other grants can advance authority between the two decisions.
        mutating func validateDispatch(
            _ change: DispatchRecord, prior: DispatchLedger, records: Records
        ) throws {
            guard let claim = prior.latest(change.key.operation), claim.id == change.key.attempt,
                  claim.delivery == .uncertain, claim.initiatedAt == nil, !claim.stopObserved,
                  change.time >= claim.claimedAt, change.time < claim.order.validUntil
            else { throw DuskError.incompatible }
            let order = claim.order
            let task = try records.task(order.scope.task)
            try requireReady(task, at: order.taskRevision)
            try windows[task.selection]?.dispatched(at: order.selectionRevision)
            let retry = order.predecessor.flatMap { prior.retries[$0] }
            guard !paused, !restrictedTasks.contains(task.id), !prior.stopped.contains(order.operation),
                  prior.successors[order.operation] == nil, !prior.success(order.operation),
                  let binding = effective[order.operation], order.assignment == binding.original,
                  order.settingsRevision == settings, change.kind != .claim || order.authorityRevision == authority,
                  order.target == task.target, order.agreement == task.agreement,
                  order.agreementRevision == task.agreementRevision, order.routing == task.effectiveSettings.routing,
                  order.permission == binding.grant.id, order.project == binding.grant.project,
                  binding.grant.scope == .assignment(order.scope), binding.grant.issuedAt <= claim.claimedAt,
                  order.retryRevision == retry?.revision,
                  order.validUntil == min(binding.grant.validUntil, retry?.permission.validUntil ?? binding.grant.validUntil)
            else { throw DuskError.incompatible }

            // Reservations in the database describe the end of the history.
            // Each replayed attempt carries the resources it held at this point.
            let resources = Set(claim.resources)
            guard !claim.releasedSlot, !claim.cleared,
                  prior.disputedWriterKeys.isDisjoint(with: order.writerKeys),
                  prior.attempts.allSatisfy({ $0.id == claim.id || resources.isDisjoint(with: $0.resources) })
            else { throw DuskError.incompatible }
            if let retry {
                guard retry.consumedBy == claim.id, !prior.retryBases(order.operation, before: claim.id).isEmpty
                else { throw DuskError.incompatible }
            } else if !prior.provenUnsent(order.operation, before: claim.id) {
                throw DuskError.incompatible
            }
        }
    }

    /// The store keeps the merge commit in deliveries, including nested confirmations.
    /// Decode those bytes without changing what the public wire encoder exposes.
    private static func storedEvidence(_ data: Data) throws -> Evidence {
        do {
            guard String(data: data, encoding: .utf8) != nil else { throw DuskError.incompatible }
            let evidence = try JSONDecoder().decode(Evidence.self, from: data)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            encoder.userInfo[Check.Delivery.storing] = true
            let encoded = try encoder.encode(evidence)
            if encoded != data {
                guard try comparable(data).isEqual(comparable(encoded)),
                      memberCount(data) == memberCount(encoded) else { throw DuskError.incompatible }
            }
            return evidence
        } catch { throw DuskError.incompatible }
    }

    /// Codable writes UUID dictionaries as alternating keys and values. Their order
    /// is arbitrary. Every other array, including the observations, stays ordered.
    private static func comparable(_ data: Data) throws -> NSDictionary {
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { throw DuskError.incompatible }
        for name in ["confirmations", "interruptedIssues"] {
            guard let pairs = object[name] as? [Any] else { continue }
            guard pairs.count.isMultiple(of: 2) else { throw DuskError.incompatible }
            var values: [String: Any] = [:]
            for index in stride(from: 0, to: pairs.count, by: 2) {
                guard let key = pairs[index] as? String, values[key] == nil else { throw DuskError.incompatible }
                values[key] = pairs[index + 1]
            }
            object[name] = values
        }
        return object as NSDictionary
    }

    // Object decoding hides duplicate keys. Count the original members outside strings.
    private static func memberCount(_ data: Data) -> Int {
        var count = 0
        var quoted = false
        var escaped = false
        for byte in data {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { count += 1 }
        }
        return count
    }

    private static func validateDecision(
        _ command: Change, evidence: Evidence, caller: String, receipt: Reply, revision: Int,
        db: Database, records: Records, history: inout AssignmentHistory, prior: inout DispatchLedger
    ) throws {
        // A stale refusal can preserve observations from an earlier revision.
        guard evidence.sourceRevision > 0, evidence.sourceRevision == revision - 1
                || (receipt.kind == .refused && evidence.sourceRevision < revision - 1)
        else { throw DuskError.incompatible }
        try history.checkDiscovery(command, evidence: evidence, committed: receipt.kind == .committed)
        let nominated = try history.checkVisits(command, evidence: evidence, receipt: receipt, records: records)
        defer { history.remember(evidence, at: revision) }
        try history.retainUpdates(command, evidence: evidence, receipt: receipt, revision: revision,
                                  nominated: nominated, records: records)
        guard receipt.kind == .committed else {
            // Only a successful grant can name an assigned or replacement operation.
            switch command {
            case .authorizeAssignment, .replaceAssignment:
                guard receipt.reference == nil else { throw DuskError.incompatible }
            default: break
            }
            return
        }
        switch command {
        case .authorizeAssignment(let request):
            try history.assign(request, evidence: evidence, receipt: receipt, revision: revision,
                               db: db, records: records, prior: &prior)
        case .replaceAssignment(let replacement):
            try history.assign(replacement.permission, replacing: replacement.predecessor,
                               evidence: evidence, receipt: receipt, revision: revision,
                               db: db, records: records, prior: &prior)
        case .revoke(let request):
            guard receipt.reference == request.grant.uuidString, history.issued.contains(request.grant),
                  history.revoked.insert(request.grant).inserted,
                  let grant = records.grants.first(where: { $0.id == request.grant }),
                  grant.revokedAt == evidence.observedAt else { throw DuskError.incompatible }
            history.revoke(grant, at: revision)
        case .authorizeRetry(let permit):
            // A permit can outlast the assignment, but the Owner had to authorize
            // it while that exact grant was in force. A claim checks both expiries.
            let time = evidence.observedAt
            let expected = Preconditions(history: records.history, settings: history.settings, authority: history.authority)
            guard permit.expected == expected, permit.operation.uuidString == receipt.reference,
                  !history.paused, !prior.stopped.contains(permit.operation), prior.successors[permit.operation] == nil,
                  let grant = history.effective[permit.operation]?.grant, case .assignment(let scope) = grant.scope,
                  !history.restrictedTasks.contains(scope.task),
                  grant.issuedAt <= time, time < grant.validUntil, prior.permitsRetry(permit, at: time)
            else { throw DuskError.incompatible }
            try history.requireReady(records.task(scope.task))
            prior.retries[permit.attempt] = .init(permission: permit, revision: revision, consumedBy: nil)
            prior.retryPermissions.append(permit)
        case .authorizeSelection(let permission):
            let scope = permission.scope
            let project = try records.project(scope.project)
            guard (1...32).contains(scope.candidates.count), permission.useLimit <= scope.candidates.count,
                  !history.eligible(scope, records: records).isEmpty
            else { throw DuskError.incompatible }
            for candidate in scope.candidates { try GitHubItem.validate(candidate, repository: project.repository.name) }
            for key in scope.exclusions { _ = try GitHubItem(key, repository: project.repository.name) }
            try history.issue(permission, scope: .selection(scope), project: scope.project, receipt: receipt,
                              records: records, time: evidence.observedAt)
        case .authorizeAdmission(let permission):
            let project = try history.checkAdmissionGrant(permission, evidence: evidence, records: records)
            try history.issue(permission, scope: .admission(permission.scope), project: project, receipt: receipt,
                              records: records, time: evidence.observedAt)
        case .pause: history.paused = true
        case .resume: history.paused = false
        case .stop: break
        case .select(let choice):
            try history.select(choice, evidence: evidence, receipt: receipt, candidates: nominated,
                               revision: revision, records: records)
            guard choice.grant != nil else { return }
        case .admit(let admission):
            guard try history.admit(admission, receipt: receipt, evidence: evidence, revision: revision,
                                    records: records) else { return }
        case .register(let registration):
            guard registration.history == records.history,
                  registration.revision == history.settings
            else { throw DuskError.incompatible }
            try history.register(registration.settings, in: db)
            return
        case .recordAssessment(let relay):
            try history.assess(relay.record, caller: caller, receipt: receipt, revision: revision,
                               evidence: evidence, db: db, records: records)
            return
        case .refresh: return
        }
        // A single decision can issue and spend a grant in the same revision.
        history.authority += 1
    }

    /// Every mutation, including a refusal, advances the revision and stores one receipt.
    /// Check the remaining sequence before paused start or reconciliation can append to it.
    /// Use only the observations recorded by that revision. Reopening a
    /// portfolio must never contact a receiver or spend a grant.
    static func validateHistory(
        _ db: Database, reference: PortfolioReference, records: Records
    ) throws -> DispatchLedger.ProofHolds {
        try checkRowIdentities(db, records: records)
        let rows = try Row.fetchCursor(db, sql: """
            SELECT receipts.*, evidence.body AS decision
            FROM receipts LEFT JOIN evidence USING (revision) ORDER BY receipts.revision
            """)
        let paused = try Wire.encode(Launch.paused(reference))
        var last = 0
        var prior = DispatchLedger()
        var history = AssignmentHistory(records: records)
        // Repeated controls leave the first effective Stop in place. A
        // stopped acknowledgment alone cannot establish that restriction.
        var stoppedAt: [UUID: Int] = [:]
        while let row = try rows.next() {
            let number = try row.decode(Int.self, forColumn: "revision")
            guard number == last + 1 else { throw DuskError.incompatible }
            last = number
            if number == 1 { continue } // Schema.validate checks the original launch reference.
            history.recordSource(history: records.history)
            let key = try row.decode(String.self, forColumn: "request")
            let caller = try row.decode(String.self, forColumn: "caller")
            let bytes = try row.decode(Data.self, forColumn: "normalized")
            guard let id = UUID(uuidString: key), id.uuidString == key else { throw DuskError.incompatible }
            let receipt = try disposition(row, id: id)
            // Only ordinary decisions use the portfolio evidence format. Dispatch
            // records have their own proof, and a paused launch has neither.
            let decision = try row.decode(Data?.self, forColumn: "decision")
            if bytes == paused {
                guard decision == nil, caller == OwnerID.current, receipt.kind == .committed, receipt.reference == nil
                else { throw DuskError.incompatible }
                history.paused = true
                history.authority += 1
            } else if caller == OwnerID.dispatcher {
                guard let body = decision, receipt.kind == .committed, try db.tableExists("attempts")
                else { throw DuskError.incompatible }
                let change = try Wire.decode(DispatchRecord.self, from: bytes)
                guard history.effective[change.key.operation] != nil else { throw DuskError.incompatible }
                if change.kind == .initiation {
                    try history.validateDispatch(change, prior: prior, records: records)
                }
                let facts = try change.validate(in: db, history: reference.history, revision: number,
                                                receipt: receipt, evidence: body, prior: &prior)
                if change.kind == .claim {
                    try history.validateDispatch(change, prior: prior, records: records)
                }
                if facts.report?.hasStop == true, stoppedAt[change.key.operation] == nil {
                    prior.stopped.insert(change.key.operation)
                    history.authority += 1
                    stoppedAt[change.key.operation] = number
                }
            } else {
                guard let decision else { throw DuskError.incompatible }
                let evidence = try storedEvidence(decision)
                let command = try Wire.decode(Change.self, from: bytes)
                let original = try Instruction(caller: caller, request: id, change: command)
                guard original.normalized == bytes else { throw DuskError.incompatible }
                try validateDecision(command, evidence: evidence, caller: caller, receipt: receipt, revision: number,
                                     db: db, records: records, history: &history, prior: &prior)
                if case .stop(let stop) = command, receipt.kind == .committed {
                    guard history.effective[stop.operation] != nil, receipt.reference == stop.operation.uuidString,
                          stop.attempt == nil || stop.attempt == prior.latest(stop.operation)?.id
                    else { throw DuskError.incompatible }
                    prior.stopped.insert(stop.operation)
                    if stoppedAt[stop.operation] == nil { stoppedAt[stop.operation] = number }
                }
            }
        }
        if try db.tableExists("operations") {
            let stored = try Row.fetchCursor(db, sql: "SELECT operation, stopped FROM operations WHERE stopped IS NOT NULL")
            while let row = try stored.next() {
                let id = try row.id("operation")
                guard try stoppedAt.removeValue(forKey: id) == row.decode(Int.self, forColumn: "stopped")
                else { throw DuskError.incompatible }
            }
        }
        guard stoppedAt.isEmpty else { throw DuskError.incompatible }
        try history.checkBaselines(records)
        let current = records.dispatch
        guard last == records.revision, Set(history.effective.keys) == Set(records.intents.map(\.operation)),
              history.settings == records.settingsRevision, history.authority == records.authorityRevision,
              history.paused == records.paused, prior.renewals == current.renewals,
              history.issued.count == records.grants.count, history.issued == Set(records.grants.map(\.id)),
              history.revoked == Set(records.grants.filter { $0.revokedAt != nil }.map(\.id)),
              prior.successors == current.successors, prior.retries == current.retries,
              prior.retryPermissions == current.retryPermissions, prior.attempts.count == current.attempts.count
        else { throw DuskError.incompatible }
        for (original, saved) in zip(prior.attempts, current.attempts) {
            guard try original.stateDigest == saved.stateDigest else { throw DuskError.incompatible }
        }
        return prior.proofHolds
    }

    static func insert(_ db: Database, caller: String, normalized: Data, reply: Reply) throws {
        guard let id = reply.requestID, let revision = reply.revision else { throw DuskError.invalidInput }
        try db.execute(
            sql: "INSERT INTO receipts VALUES (?, ?, ?, ?, ?)",
            arguments: [caller, id.uuidString, normalized, revision, try Wire.encode(reply)])
    }
}
