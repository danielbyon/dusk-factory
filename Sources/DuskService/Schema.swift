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
        var issued = Set<UUID>()
        var revoked = Set<UUID>()
        var restrictedTasks = Set<UUID>()
        var effective: [UUID: (original: UUID, grant: Grant)] = [:]

        init(records: Records) {
            assignedTasks = Set(records.intents.map(\.scope.task))
        }

        // A read can leave the selection unchanged. Admission and dispatch pin
        // an exact, ready revision. A nomination must start later, while pending.
        private struct SelectionWindow {
            var revisions: ClosedRange<Int>
            var ready: Int
            let final: Int
            var verified = Set<String>()

            mutating func advance(upTo count: Int = 1, changed: Bool = false) throws {
                let lower = revisions.lowerBound
                let upper = revisions.upperBound + min(count, final - revisions.upperBound)
                guard !changed || lower < upper else { throw DuskError.incompatible }
                revisions = (changed ? lower + 1 : lower)...upper
            }

            // A complete batch leaves the last matching observation in force.
            // A conflicting alias can restore a pending link before a hold.
            mutating func observe(_ matches: [ReviewObservation], complete: Bool) throws -> Bool {
                var lostProof = false
                for observed in matches.suffix(complete ? 1 : matches.count) {
                    for check in observed.prerequisites where check.outcome == .mergedDelivery {
                        let key = try GitHubItem(check.requirement).key
                        if check.verified {
                            if complete { verified.insert(key) }
                        } else if verified.remove(key) != nil {
                            lostProof = true
                        }
                    }
                }
                return complete && lostProof
            }

            mutating func dispatched(at revision: Int) throws {
                guard revisions.contains(revision) else { throw DuskError.incompatible }
                revisions = revision...revision
                ready = revision
            }
        }

        /// A nomination identifies a pull, but only a verified delivery fixes its head and merge.
        private struct Blocker {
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

        private var blockers: [UUID: [String: Blocker]] = [:]

        // Track the minimum edits witnessed since the last assessment. An edit
        // followed by a reversion still counts twice, even in the same second.
        private struct LinkedIssue {
            let admitted: IssueDigest
            var digest: String
            var pending = 0

            mutating func read(_ value: String) {
                if digest != value {
                    pending += 1
                    digest = value
                }
            }
        }

        mutating func recordEdits(_ evidence: Evidence, revision: Int, records: Records) throws {
            var ids = Set(evidence.rechecked)
            if let id = evidence.selection { ids.insert(id) }
            if let reads = evidence.confirmations { ids.formUnion(reads.keys) }
            for id in ids {
                guard var issue = issues[id] else { continue }
                let samples = evidence.confirmations?[id]?.samples ?? []
                // A stale refusal keeps only the samples the writer applied.
                // Its original discovery can predate a more recent assessment.
                if evidence.sourceRevision == revision - 1 {
                    let selection = try records.selection(id)
                    let digests = evidence.observations.compactMap { read -> String? in
                        guard read.target.repository == selection.target.repository, let value = read.issue,
                              value.id == issue.admitted.id, value.number == issue.admitted.number else { return nil }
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
                for sample in samples where sample.supersededAt == nil { issue.read(sample.digest) }
                issues[id] = issue
            }
        }

        func requireAssessmentSettled(_ task: ReviewTask, at revision: Int? = nil) throws {
            let last = assessments[task.id]?.record
            guard (issues[task.selection]?.pending ?? 0) == 0, last?.finding != .material,
                  revision == nil || revision == (last?.revision ?? 0) + 1
            else { throw DuskError.incompatible }
        }

        /// A refused command can still update a selection. Only count a batch
        /// observation when the writer rechecked that target without a hold.
        mutating func retainUpdates(
            _ command: Change, evidence: Evidence, committed: Bool, revision: Int, records: Records
        ) throws {
            guard !admissions.isEmpty else { return }
            let batch: Bool
            switch command {
            case .select, .resume: batch = true
            case .admit, .refresh, .authorizeAdmission, .recordAssessment: batch = false
            case .authorizeAssignment, .replaceAssignment:
                guard !committed else { return } // checkAssignment records these separately.
                batch = false
            default: return
            }
            let fresh = evidence.sourceRevision == revision - 1
            var ids = Set(evidence.rechecked)
            if let id = evidence.selection { ids.insert(id) }
            for id in ids where admissions.contains(id) {
                let choice = try records.selection(id)
                guard var window = windows[id] else { throw DuskError.incompatible }
                let direct = evidence.selection == id && evidence.gap == nil
                let complete = fresh && evidence.holds[id.uuidString] == nil
                    && (batch ? evidence.rechecked.contains(id) : direct)
                var known = blockers[id] ?? [:]
                let matches = evidence.observations.filter { $0.target == choice.target }
                let lostProof = fresh ? try window.observe(matches, complete: complete) : false
                if case .refresh(let request) = command, committed, request.selection == id,
                   request.requirements != nil, let revision = request.revision {
                    // Replacing a pending proof changes the selection exactly once.
                    guard revision < window.final else { throw DuskError.incompatible }
                    let next = revision + 1
                    window.revisions = next...next
                } else {
                    var maximum = 1
                    if case .select = command, fresh {
                        let aliases = evidence.observations.count { $0.overlaps(choice.observation) }
                        let interrupted = evidence.holds[id.uuidString] != nil && evidence.gap != nil
                        maximum = max(1, aliases + (interrupted ? 1 : 0))
                    }
                    try window.advance(upTo: maximum, changed: lostProof)
                }
                windows[id] = window
                if matches.count == 1, let observed = matches.first {
                    for check in observed.prerequisites where check.outcome == .mergedDelivery {
                        let key = try GitHubItem(check.requirement).key
                        var pin: Check.Delivery?
                        if complete && check.verified {
                            pin = try Self.proofs([check])[key]?.delivery
                        } else {
                            // A stale result can identify a retained blocker, never prove it.
                            let retained = choice.observation.prerequisites.first { $0.requirement == key }
                            if !complete {
                                guard !fresh, check.issueID != nil, check.issueID == retained?.issueID,
                                      !check.verified || known[key] != nil else { continue }
                            }
                            if let pull = check.delivery, complete || pull.id == retained?.delivery?.id {
                                pin = .init(item: pull.item, id: pull.id, head: nil)
                            }
                        }
                        try known[key, default: Blocker()].retain(issue: check.issueID, delivery: pin)
                    }
                }
                if fresh, let read = evidence.interruptedIssues?[id] {
                    if read.sameIssue(as: choice) {
                        for (key, issue) in read.blockers {
                            guard choice.observation.prerequisites.contains(where: {
                                $0.requirement == key && $0.outcome == .mergedDelivery && $0.issueID == issue
                            }) else { continue }
                            try known[key, default: Blocker()].retain(issue: issue, delivery: nil)
                        }
                    }
                    if read.samePull(as: choice) {
                        for (key, detail) in read.dependencies where known[key] != nil {
                            guard let pin = choice.observation.prerequisites.first(where: { $0.requirement == key }),
                                  pin.issueID == detail.issueID else { continue }
                            let pull = detail.delivery.flatMap { saved in
                                pin.delivery?.id == saved.id ? Check.Delivery(item: saved.item, id: saved.id, head: nil) : nil
                            }
                            try known[key]?.retain(issue: detail.issueID, delivery: pull)
                        }
                    }
                }
                guard known.count <= Requirement.limit else { throw DuskError.incompatible }
                blockers[id] = known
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
            guard assessments.values.reduce(0, { $0 + $1.count }) == records.assessments.count
            else { throw DuskError.incompatible }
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
                      baseline.issue == (last?.record.issue ?? linked.admitted),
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
            windows[selection] = SelectionWindow(revisions: revision...revision, ready: revision, final: final)
            if let issue = first.issue {
                issues[selection] = LinkedIssue(admitted: issue, digest: issue.digest)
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

        // After admission a refresh can supply proof for a pending blocker.
        // Only the nominated links must be complete. Others can still be pending.
        func checkRefresh(
            _ request: Refresh, evidence: Evidence, receipt: Reply, records: Records
        ) throws {
            guard let terms = request.requirements,
                  evidence.task != nil || admissions.contains(request.selection)
                    || evidence.selection.map(admissions.contains) == true else { return }
            guard receipt.reference == request.selection.uuidString, let revision = request.revision,
                  let window = windows[request.selection], window.revisions.contains(revision),
                  revision > window.ready,
                  !terms.isEmpty, let task = records.tasks.first(where: { $0.selection == request.selection })
            else { throw DuskError.incompatible }
            let observed = try directObservation(evidence, for: task)
            var candidate = try records.selection(task.selection).candidate
            candidate.requirements = terms
            guard (try? GitHubItem.validate(candidate, repository: task.effectiveSettings.repository.name)) != nil,
                  observed.prerequisites.count <= Requirement.limit,
                  let keys = try? observed.prerequisites.map({ try GitHubItem($0.requirement).key }),
                  Set(keys).count == keys.count
            else { throw DuskError.incompatible }

            let verified = try Self.proofs(observed.prerequisites.filter(\.verified),
                                           links: evidence.confirmations?[task.selection]?.deliveries)
            for term in terms {
                let key = try GitHubItem(term.issue).key
                guard term.outcome == .mergedDelivery, let pull = term.delivery,
                      !task.prerequisites.contains(where: { $0.requirement == key }), !window.verified.contains(key),
                      let check = verified[key], check.requirement == key, let pin = check.delivery,
                      pin.item == (try GitHubItem(pull).key), pin.head == term.head
                else { throw DuskError.incompatible }
                if let prior = assignments[task.selection]?.checks[key] {
                    guard Blocker(issue: prior.issueID, delivery: prior.delivery).covered(by: check)
                    else { throw DuskError.incompatible }
                }
            }
        }

        // A later assessment can change the linked issue and revision. It cannot
        // change the accepted target or remove a previously verified requirement.
        private mutating func checkAssignment(
            _ evidence: Evidence, task: ReviewTask, scope: AssignmentScope
        ) throws {
            let observed = try directObservation(evidence, for: task)
            let read = evidence.confirmations?[task.selection]
            try requireAssessmentSettled(task, at: scope.revision)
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
                  blockers[task.selection]?.allSatisfy({ $0.value.covered(by: checks[$0.key]) }) != false,
                  checks.allSatisfy({ prior.checks[$0.key] != nil || $0.value.outcome == .mergedDelivery })
            else { throw DuskError.incompatible }
            try windows[task.selection]?.advance()
            windows[task.selection]?.verified.formUnion(checks.keys)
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

        mutating func validateDispatch(_ order: WorkOrder, records: Records) throws {
            let task = try records.task(order.scope.task)
            try requireAssessmentSettled(task, at: order.taskRevision)
            try windows[task.selection]?.dispatched(at: order.selectionRevision)
        }

        func validateClaim(_ claim: Attempt, prior: DispatchLedger) throws {
            let order = claim.order
            let retry = order.predecessor.flatMap { prior.retries[$0] }
            guard !paused, !restrictedTasks.contains(order.scope.task), !prior.stopped.contains(order.operation),
                  let binding = effective[order.operation], order.assignment == binding.original,
                  order.settingsRevision == settings, order.authorityRevision == authority,
                  order.permission == binding.grant.id, order.project == binding.grant.project,
                  binding.grant.scope == .assignment(order.scope), binding.grant.issuedAt <= claim.claimedAt,
                  order.retryRevision == retry?.revision,
                  order.validUntil == min(binding.grant.validUntil, retry?.permission.validUntil ?? binding.grant.validUntil)
            else { throw DuskError.incompatible }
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
        guard evidence.sourceRevision == revision - 1
                || (receipt.kind == .refused && evidence.sourceRevision < revision - 1)
        else { throw DuskError.incompatible }
        if receipt.kind == .committed, case .refresh(let request) = command {
            try history.checkRefresh(request, evidence: evidence, receipt: receipt, records: records)
        }
        try history.recordEdits(evidence, revision: revision, records: records)
        try history.retainUpdates(command, evidence: evidence, committed: receipt.kind == .committed,
                                   revision: revision, records: records)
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
            if case .assignment(let scope) = grant.scope { history.restrictedTasks.insert(scope.task) }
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
            try history.requireAssessmentSettled(records.task(scope.task))
            prior.retries[permit.attempt] = .init(permission: permit, revision: revision, consumedBy: nil)
            prior.retryPermissions.append(permit)
        case .authorizeSelection, .authorizeAdmission:
            guard let reference = receipt.reference, let id = UUID(uuidString: reference), history.issued.insert(id).inserted
            else { throw DuskError.incompatible }
        case .pause: history.paused = true
        case .resume: history.paused = false
        case .stop: break
        case .select(let choice):
            guard choice.grant != nil else { return }
        case .admit(let admission):
            guard history.admissions.insert(admission.selection).inserted else { return }
            try history.bindAdmission(admission, evidence: evidence, records: records)
        case .register:
            history.settings += 1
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
                let facts = try change.validate(in: db, history: reference.history, revision: number,
                                                receipt: receipt, evidence: body, prior: &prior)
                if change.kind == .claim {
                    guard let claim = prior.attempts.last else { throw DuskError.incompatible }
                    try history.validateClaim(claim, prior: prior)
                }
                if change.kind == .claim || change.kind == .initiation {
                    guard let order = prior.latest(change.key.operation)?.order else { throw DuskError.incompatible }
                    try history.validateDispatch(order, records: records)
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
