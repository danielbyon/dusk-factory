import DuskInterface
import Foundation
import GRDB

/// A consistent read of the current facts. The service reconstructs it from individual rows
/// and never writes a serialized reducer, pending callback or session handle to SQLite.
struct Records: Equatable, Sendable {
    let history: UUID
    let owner: String
    let revision: Int
    let settingsRevision: Int
    let authorityRevision: Int
    let paused: Bool
    let appliedSettings: Settings?
    let projects: [Project]
    let selections: [Selection]
    let tasks: [ReviewTask]
    let obligations: [Obligation]
    let grants: [Grant]
    let uses: [GrantUse]
    let intents: [Intent]
    let dispatch: DispatchLedger
    let assessments: [AttributedAssessment]

    var expected: Preconditions {
        Preconditions(history: history, settings: settingsRevision, authority: authorityRevision)
    }

    init(_ db: Database, proofHolds: DispatchLedger.ProofHolds) throws {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM portfolio WHERE singleton = 1"),
              let id = UUID(uuidString: try row.decode(String.self, forColumn: "history"))
        else { throw DuskError.incompatible }
        history = id
        owner = try row.decode(String.self, forColumn: "owner")
        revision = try row.decode(Int.self, forColumn: "revision")
        settingsRevision = try row.decode(Int.self, forColumn: "settingsRevision")
        authorityRevision = try row.decode(Int.self, forColumn: "authorityRevision")
        paused = try row.decode(Bool.self, forColumn: "paused")

        func rows<T: Decodable>(_ sql: String) throws -> [T] {
            try Data.fetchAll(db, sql: sql).map { try JSONDecoder().decode(T.self, from: $0) }
        }
        if settingsRevision == 0 {
            appliedSettings = nil
        } else {
            guard let body = try Data.fetchOne(db, sql: "SELECT body FROM settings WHERE revision=?",
                                               arguments: [settingsRevision]) else { throw DuskError.incompatible }
            appliedSettings = try JSONDecoder().decode(Settings.self, from: body)
        }
        projects = try rows("SELECT body FROM projects ORDER BY id")
        var choices: [Selection] = try rows("SELECT body FROM selections ORDER BY rowid")
        let accepted: [ReviewTask] = try rows("SELECT body FROM tasks ORDER BY rowid")
        for index in choices.indices {
            let id = choices[index].id
            try choices[index].observation.restoreVerifiedMerges(for: id, tasks: accepted)
        }
        selections = choices
        tasks = accepted
        obligations = try rows("SELECT body FROM obligations ORDER BY task, kind")
        grants = try rows("SELECT body FROM grants ORDER BY rowid")
        dispatch = try DispatchLedger(db, proofHolds: proofHolds)
        let initial: [GrantUse] = try rows("SELECT body FROM grantUses ORDER BY rowid")
        uses = initial + dispatch.renewals
        intents = try rows("SELECT body FROM outbox ORDER BY rowid")
        assessments = try rows("SELECT body FROM assessments ORDER BY revision")
    }

    func selection(_ id: UUID) throws -> Selection {
        guard let value = selections.first(where: { $0.id == id }) else { throw DuskError.notFound }
        return value
    }

    func task(_ id: UUID) throws -> ReviewTask {
        guard let value = tasks.first(where: { $0.id == id }) else { throw DuskError.notFound }
        return value
    }

    func project(_ id: String) throws -> Project {
        guard let value = projects.first(where: { $0.id == id }) else { throw DuskError.notFound }
        return value
    }
}

/// The receipt revision links evidence to the exact decision and its normalized preconditions.
struct Evidence: Codable, Sendable {
    let observedAt: Int64
    let sourceRevision: Int
    let observations: [ReviewObservation]
    // Indexed by observation, then by prerequisite bit. Zero means a verified
    // empty list. A missing mask leaves membership unknown, including on older receipts.
    var nativeBlockers: [UInt32?]?
    var deliveryConflicts: [DeliveryConflict]?
    var priorComparison: Comparison?
    var earlierComparison: Comparison?
    var confirmations: [UUID: Confirmation]?
    var interruptedIssues: [UUID: ObservationProgress]?
    let gap: DuskError?
    let rechecked: [UUID]
    let holds: [String: DuskError]
    let selection: UUID?
    let task: UUID?

    /// Each earlier attempt has its own observation positions. Unrelated
    /// and settled observations leave empty slots in that attempt.
    struct Comparison: Codable, Sendable {
        let operation: UUID
        let observedAt: Int64
        let sourceRevision: Int
        let observations: [ReviewObservation?]
        let nativeBlockers: [UInt32?]?
        let deliveryConflicts: [DeliveryConflict]?
    }

    /// Keep the order of completed checks in the decision evidence. A successful
    /// repeat is useful to overlapping requests even when the selection is unchanged.
    struct Confirmation: Codable, Sendable {
        struct Proof: Codable, Sendable {
            let issueID: String
            let delivery: Check.Delivery
            var issue: UInt64
            var pull: UInt64
            var link: UInt64
        }

        var fetchStarted: UInt64?
        var repository: UInt64?
        var branch: UInt64?
        var reverse: UInt64?
        var pull: UInt64?
        var link: UInt64?
        var issue: UInt64?
        var listing: UInt64?
        var checkout: UInt64?
        // These digests belong to one selection and one decision. A stale
        // read can explain an edit without replacing a later displayed digest.
        struct Sample: Codable, Sendable {
            let order: UInt64
            let digest: String
            // After this confirmation, a delayed digest no longer describes
            // the value that another reader could have seen.
            let supersededAt: UInt64?
        }
        var samples: [Sample]?
        var fingerprint: UInt64?
        var assessment: UInt64?
        var deliveries: [String: Proof]?

        init() {}

        init(_ read: Observed) {
            fetchStarted = read.fetchStarted
            repository = read.progress.repositoryReadOrder
            branch = read.progress.branchReadOrder
            reverse = read.progress.resolvedPull == nil ? nil : read.progress.reverseReadOrder
            pull = read.progress.pullReadOrder
            link = read.progress.linkReadOrder
            issue = read.progress.issueReadOrder
            listing = read.progress.listingReadOrder
            checkout = read.progress.checkoutReadOrder
            var proofs: [String: Proof] = [:]
            for check in read.value.prerequisites where check.verified {
                guard let detail = read.progress.dependencies[check.requirement],
                      let delivery = check.delivery, let pull = detail.pullReadOrder,
                      let link = detail.linkReadOrder else { continue }
                proofs[check.requirement] = Proof(issueID: detail.issueID, delivery: delivery,
                                                  issue: detail.readOrder, pull: pull, link: link)
            }
            if !proofs.isEmpty { deliveries = proofs }
        }

        mutating func record(_ read: IssueRead, supersededAt: UInt64? = nil) {
            if supersededAt == nil { fingerprint = read.order }
            if samples == nil { samples = [] }
            samples?.append(Sample(order: read.order, digest: read.issue.digest, supersededAt: supersededAt))
        }

        /// Only the nearest committed read on each side of an in-flight sample
        /// can distinguish a repeated digest from a separate change.
        private mutating func retainNeighbors(_ reads: [Sample], around orders: [UInt64]) {
            let ordered = ((samples ?? []) + reads).sorted { $0.order < $1.order }
            var keep = Set<Int>()
            var index = 0
            for order in orders {
                while index < ordered.count && ordered[index].order < order { index += 1 }
                if index > 0 { keep.insert(index - 1) }
                if index < ordered.count { keep.insert(index) }
            }
            samples = keep.sorted().map { ordered[$0] }
        }

        // Commits can arrive out of read order. An explicit PR lookup says
        // nothing about the reverse lookup used by an earlier issue alias.
        mutating func include(_ next: Self, around orders: [UInt64] = []) {
            if let reads = next.samples, !orders.isEmpty { retainNeighbors(reads, around: orders) }
            func latest(_ a: UInt64?, _ b: UInt64?) -> UInt64? {
                if let a, let b { return max(a, b) }
                return a ?? b
            }
            fetchStarted = latest(fetchStarted, next.fetchStarted)
            repository = latest(repository, next.repository)
            branch = latest(branch, next.branch)
            reverse = latest(reverse, next.reverse)
            pull = latest(pull, next.pull)
            link = latest(link, next.link)
            issue = latest(issue, next.issue)
            listing = latest(listing, next.listing)
            checkout = latest(checkout, next.checkout)
            fingerprint = latest(fingerprint, next.fingerprint)
            assessment = latest(assessment, next.assessment)
            guard let proofs = next.deliveries else { return }
            var combined = deliveries ?? [:]
            combined.merge(proofs) { prior, current in
                guard prior.issueID == current.issueID, prior.delivery == current.delivery else { return current }
                var proof = current
                proof.issue = max(prior.issue, current.issue)
                proof.pull = max(prior.pull, current.pull)
                proof.link = max(prior.link, current.link)
                return proof
            }
            deliveries = combined
        }
    }

    /// The only comparable samples are those committed by this writer while the
    /// request was in flight. Never compare uptime against a previous service run.
    static func confirmations(
        in db: Database, since revision: Int, around orders: [UUID: [UInt64]] = [:]
    ) throws -> [UUID: Confirmation] {
        struct Samples: Decodable { let confirmations: [UUID: Confirmation]? }
        let rows = try Data.fetchCursor(db, sql: "SELECT body FROM evidence WHERE revision > ? ORDER BY revision",
                                        arguments: [revision])
        var latest: [UUID: Confirmation] = [:]
        while let row = try rows.next() {
            let samples = try JSONDecoder().decode(Samples.self, from: row)
            for (id, read) in samples.confirmations ?? [:] {
                latest[id, default: Confirmation()].include(read, around: orders[id] ?? [])
            }
        }
        return latest
    }
}

struct Reconciled: Sendable {
    var selection: Selection
    var task: ReviewTask?
    var reassessment: Obligation?
}

/// In memory only. A completed retry can settle one disagreement and leave
/// another unread. Keep the original positions when writing the remaining pair.
struct RankingAttempt: Sendable {
    let operation: UUID
    let observedAt: Int64
    let sourceRevision: Int
    let count: Int
    let comparedListings: Set<Int>
    var disputes: [RankingDispute]

    func remaining(after input: Prepared) -> Self? {
        var copy = self
        copy.disputes.removeAll { $0.settled(by: input.findings.observed) }
        return copy.disputes.isEmpty ? nil : copy
    }

    var evidence: Evidence.Comparison {
        var observations = [ReviewObservation?](repeating: nil, count: count)
        var masks = [UInt32?](repeating: nil, count: count)
        for dispute in disputes {
            for read in [dispute.left, dispute.right] {
                observations[read.position] = read.value
                if comparedListings.contains(read.position) { masks[read.position] = read.nativeBlockers }
            }
        }
        let conflicts = disputes.compactMap(\.delivery)
        return Evidence.Comparison(
            operation: operation, observedAt: observedAt, sourceRevision: sourceRevision,
            observations: observations, nativeBlockers: masks.allSatisfy { $0 == nil } ? nil : masks,
            deliveryConflicts: conflicts.isEmpty ? nil : conflicts)
    }
}

struct Proposal: Sendable {
    let input: Prepared
    var message: String
    var refusal: DuskError?
    var reference: String?
    var settings: Settings?
    var projects: [Project] = []
    var rechecked: [Reconciled] = []
    var selection: Selection?
    var task: ReviewTask?
    var obligations: [Obligation] = []
    var permission: Grant?
    var use: GrantUse?
    var intent: Intent?
    var replaces: UUID?
    var stop: StopOperation?
    var retry: RetryPermission?
    var assessment: AttributedAssessment?
    var paused: Bool?
    var confirmations: [UUID: Evidence.Confirmation] = [:]
    var retryReads: [UUID: IssueRead.Batch] = [:]
    // Ranking stops at the first contradiction for each of at most 32 candidates.
    var disputes: [RankingDispute] = []
    var comparedListings = Set<Int>()
    var priorComparison: RankingAttempt?
    var earlierComparison: RankingAttempt?

    var hasEvidenceToReconcile: Bool {
        !rechecked.isEmpty || !retryReads.isEmpty || priorComparison != nil
            || !disputes.isEmpty || !comparedListings.isEmpty
    }

    var comparisonForRetry: RankingAttempt? {
        guard !disputes.isEmpty else { return nil }
        return RankingAttempt(
            operation: input.operation, observedAt: input.time, sourceRevision: input.current.revision,
            count: input.findings.observed.count, comparedListings: comparedListings, disputes: disputes)
    }

    private func masks(for positions: Set<Int>) -> [UInt32?]? {
        positions.isEmpty ? nil : input.findings.observed.map {
            positions.contains($0.position) ? $0.nativeBlockers : nil
        }
    }

    var evidence: Evidence {
        let deliveryConflicts = disputes.compactMap(\.delivery)
        return Evidence(
            observedAt: input.time, sourceRevision: input.current.revision,
            observations: input.findings.observed.map(\.value),
            nativeBlockers: masks(for: comparedListings),
            deliveryConflicts: deliveryConflicts.isEmpty ? nil : deliveryConflicts,
            priorComparison: priorComparison?.evidence,
            earlierComparison: earlierComparison?.evidence,
            confirmations: confirmations.isEmpty ? nil : confirmations,
            interruptedIssues: input.findings.interruptedIssues.isEmpty ? nil : input.findings.interruptedIssues,
            gap: selection?.gap ?? input.findings.gap,
            rechecked: rechecked.map(\.selection.id),
            holds: rechecked.reduce(into: [:]) { holds, change in
                holds[change.selection.id.uuidString] = change.selection.gap
            },
            selection: selection?.id ?? task?.selection, task: task?.id)
    }

    func receipt(_ revision: Int) -> Reply {
        Reply(refusal == nil ? .committed : .refused, refusal?.rawValue ?? message,
              requestID: input.instruction.request, reference: reference, revision: revision)
    }
}

enum Commit: Sendable {
    case recorded(Reply, Records)
    case recovered(Reply)
    case stale
}

extension Records {
    /// Only time spent able to claim counts. A busy slot or checkout is a
    /// capacity wait. Neither should move an eligible operation back in line.
    func updatingEligibility(
        in db: Database, at time: Int64, proofHolds: DispatchLedger.ProofHolds? = nil
    ) throws -> Records {
        let holds = proofHolds ?? dispatch.proofHolds
        let after = try Records(db, proofHolds: holds)
        var changed = false
        for intent in after.intents {
            let id = intent.operation
            let eligible = after.dispatch.canStart(id, at: time) && after.dispatchAllowed(id, at: time)
            let waiting = dispatch.eligibleSince[id]
            let continuous = eligible && waiting != nil && dispatch.canStart(id, at: time) && dispatchAllowed(id, at: time)
            let since = continuous ? waiting : (eligible ? time : nil)
            if since != after.dispatch.eligibleSince[id] {
                try db.execute(sql: "UPDATE operations SET eligibleSince=? WHERE operation=?",
                               arguments: [since, id.uuidString])
                guard db.changesCount == 1 else { throw DuskError.incompatible }
                changed = true
            }
        }
        return changed ? try Records(db, proofHolds: holds) : after
    }
}

extension Portfolio {
    func load() throws -> Records {
        try database.read { db in
            try verifyOwnership(db)
            return try readRecords(db)
        }
    }

    func lookup(_ instruction: Instruction) throws -> Reply? {
        try database.read { db in
            try verifyOwnership(db)
            return try Receipts.find(
                db, caller: instruction.caller, id: instruction.request, normalized: instruction.normalized)
        }
    }

    /// The service is the sole writer. Every mutation advances the revision, including a
    /// recorded refusal. Compare it inside the transaction and reevaluate time-sensitive grants.
    /// A stale internal observation never rewrites an Owner-supplied precondition.
    func commit(
        _ proposed: Proposal, now: @Sendable () -> Int64,
        observer: DispatchObserver = DispatchObserver(), beforeCommit: () throws -> Void = {}
    ) throws -> Commit {
        try handoff.serialized(proposal: proposed) {
            let result = try write(proposed, now: now, observer: observer, beforeCommit: beforeCommit)
            if case .recorded(let receipt, _) = result, let intent = proposed.intent,
               receipt.kind == .committed, receipt.reference == intent.operation.uuidString {
                try observer.reached(.committedIntent, intent.operation, nil)
            }
            return result
        }
    }

    private func write(
        _ proposed: Proposal, now: @Sendable () -> Int64, observer: DispatchObserver, beforeCommit: () throws -> Void
    ) throws -> Commit {
        let instruction = proposed.input.instruction
        return try database.write { db in
            try verifyOwnership(db)
            if let reply = try Receipts.find(
                db, caller: instruction.caller, id: instruction.request, normalized: instruction.normalized
            ) {
                return .recorded(reply, try readRecords(db))
            }
            // Restrictions have no external observation or expansion precondition. Evaluate
            // them on the writer's snapshot, after replay, so unrelated receipts cannot
            // exhaust retries and a delayed revocation cannot undo a newer restriction.
            guard proposed.input.current.history == reference.history,
                  proposed.input.current.owner == OwnerID.current else { throw DuskError.wrongHistory }
            var proposal = proposed
            switch instruction.change {
            case .pause, .revoke, .stop:
                proposal = try Prepared(
                    instruction: instruction, current: readRecords(db), findings: Findings(), time: now(),
                    newID: proposed.input.newID, operation: proposed.input.operation).decide()
            default: break
            }
            var facts = proposal.input.current
            let revision = try Int.fetchOne(db, sql: """
                SELECT revision FROM portfolio WHERE singleton=1 AND history=?
                  AND owner=? AND settingsRevision=? AND authorityRevision=? AND paused=?
                """, arguments: [facts.history.uuidString, facts.owner, facts.settingsRevision,
                                 facts.authorityRevision, facts.paused])
            let advanced = revision != facts.revision
            if advanced {
                facts = try readRecords(db)
                guard facts.history == reference.history, facts.owner == OwnerID.current else {
                    throw DuskError.wrongHistory
                }
            }
            // A reusable grant can take the charge only while the named
            // grant still permits selection. Use one cutoff for both.
            let selectionTime: Int64?
            let namedUnavailable: Bool
            if case .select(let choice) = instruction.change, let id = choice.grant,
               choice.expected == facts.expected, proposed.input.findings.rejection == nil {
                let time = now()
                selectionTime = time
                namedUnavailable = proposed.refusal == .authority
                    || (try? facts.permission(id, project: choice.project, at: time)) == nil
                // If the only grant expired and there is no evidence to
                // preserve, the ordinary retry can confirm expiry before reading.
                if namedUnavailable, proposed.use?.grant == id, !proposed.hasEvidenceToReconcile {
                    return .stale
                }
            } else {
                selectionTime = nil
                namedUnavailable = false
            }
            if advanced || namedUnavailable {
                guard namedUnavailable || proposed.selection != nil || proposed.hasEvidenceToReconcile
                else { return .stale }
                let orders = proposed.confirmations.compactMapValues { $0.samples?.map(\.order).sorted() }
                let newer = try Evidence.confirmations(in: db, since: proposed.input.current.revision, around: orders)
                guard let refusal = proposed.refusingStaleDecision(
                    in: facts, confirmations: newer, reason: namedUnavailable ? .authority : .stale,
                    terminal: namedUnavailable
                ) else { return .stale }
                proposal = refusal
            }
            if let use = proposal.use {
                let permission = proposal.permission ?? facts.grants.first { $0.id == use.grant }
                guard let permission, permission.id == use.grant else { return .stale }
                let time = selectionTime ?? now()
                if !permission.covers(permission.scope, project: permission.project, at: time, in: facts) {
                    guard let refusal = proposal.refusingStaleDecision(
                        in: facts, confirmations: [:], reason: .authority
                    ) else { return .stale }
                    proposal = refusal
                } else if case .selection = permission.scope {
                    guard let selection = proposal.selection, selection.grant == permission.id,
                          !facts.restricted(selection.candidate, observed: selection.observation,
                                            project: selection.project) else { throw DuskError.authority }
                }
            } else if let permission = proposal.permission, permission.revokedAt == nil,
                      permission.validUntil <= now() {
                proposal = proposal.refusingStaleDecision(in: facts, confirmations: [:], reason: .authority)
                    ?? Proposal(input: proposal.input, message: "", refusal: .authority)
            }
            // The retry's own validation determines the receipt. Recover only
            // missing issue reads, including overlaps on either side of its load.
            for (revision, batch) in Dictionary(grouping: proposed.retryReads, by: { $0.value.revision }) {
                let orders = Dictionary(uniqueKeysWithValues: batch.map { ($0.key, $0.value.samples.map(\.order).sorted()) })
                let newer = try Evidence.confirmations(in: db, since: revision, around: orders)
                for (id, read) in batch {
                    proposal.reconcileRetry(read, for: id, in: facts, since: newer[id])
                }
            }
            // The writer may replace the proposal with a refusal. The comparison
            // still belongs to the observations submitted with this request.
            proposal.priorComparison = proposed.priorComparison
            proposal.comparedListings = proposed.comparedListings
            proposal.earlierComparison = proposed.earlierComparison
            proposal.disputes = proposed.disputes
            let next = facts.revision + 1
            let reply = proposal.receipt(next)
            let cutoff = facts.intents.isEmpty && proposal.intent == nil ? proposal.input.time : now()
            if let retry = proposal.retry {
                guard facts.dispatch.permitsRetry(retry, at: cutoff),
                      facts.dispatchAllowed(retry.operation, at: cutoff) else { return .stale }
            }
            let updatedAuthority = proposal.permission != nil || proposal.use != nil || proposal.paused != nil
                || proposal.stop != nil || proposal.retry != nil
            try db.execute(sql: """
                UPDATE portfolio SET revision=?, settingsRevision=?, authorityRevision=?, paused=?
                WHERE singleton=1
                """, arguments: [
                    next, facts.settingsRevision + (proposal.settings == nil ? 0 : 1),
                    facts.authorityRevision + (updatedAuthority ? 1 : 0), proposal.paused ?? facts.paused,
                ])
            try Receipts.insert(db, caller: instruction.caller, normalized: instruction.normalized, reply: reply)
            try Self.persist(proposal, revision: next, in: db)
            let result = try facts.updatingEligibility(in: db, at: cutoff)
            try beforeCommit()
            if let intent = proposal.intent { try observer.reached(.writingIntent, intent.operation, nil) }
            return .recorded(reply, result)
        }
    }

    private static func persist(_ change: Proposal, revision: Int, in db: Database) throws {
        if let settings = change.settings {
            try db.execute(sql: "INSERT INTO settings VALUES (?, ?)",
                           arguments: [change.input.current.settingsRevision + 1, try Wire.encode(settings)])
            for project in change.projects {
                try db.execute(sql: """
                    INSERT INTO projects VALUES (?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET body=excluded.body
                    """, arguments: [project.id, project.repository.id, try Wire.encode(project)])
            }
        }
        let storage = JSONEncoder()
        storage.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        storage.userInfo[Check.Delivery.storing] = true
        for selection in change.rechecked.map(\.selection) + [change.selection].compactMap({ $0 }) {
            let id = selection.id.uuidString
            try db.execute(sql: """
                INSERT INTO selections VALUES (?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET body=excluded.body
                """, arguments: [id, selection.project, selection.target.pullID, try storage.encode(selection)])
            if !change.input.current.selections.contains(where: { $0.id == selection.id }) {
                for alias in selection.target.aliases {
                    try db.execute(sql: "INSERT INTO aliases VALUES (?, ?, ?)",
                                   arguments: [selection.project, alias, id])
                }
            }
        }
        for task in change.rechecked.compactMap(\.task) + [change.task].compactMap({ $0 }) {
            try db.execute(sql: """
                INSERT INTO tasks VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET body=excluded.body
                """, arguments: [task.id.uuidString, task.selection.uuidString, try Wire.encode(task)])
        }
        for obligation in change.obligations + change.rechecked.compactMap(\.reassessment) {
            try db.execute(sql: """
                INSERT INTO obligations VALUES (?, ?, ?)
                ON CONFLICT(task, kind) DO UPDATE SET body=excluded.body
                """, arguments: [obligation.task.uuidString, obligation.kind.rawValue, try Wire.encode(obligation)])
        }
        if let grant = change.permission {
            try db.execute(sql: """
                INSERT INTO grants VALUES (?, ?, ?) ON CONFLICT(id) DO UPDATE SET body=excluded.body
                """, arguments: [grant.id.uuidString, grant.project, try Wire.encode(grant)])
        }
        if let use = change.use {
            if change.input.current.intents.contains(where: { $0.operation == use.operation }) {
                try db.execute(sql: "INSERT INTO renewals VALUES (?, ?, ?, ?)",
                               arguments: [use.grant.uuidString, use.operation.uuidString, revision, try Wire.encode(use)])
            } else {
                try db.execute(sql: "INSERT INTO grantUses VALUES (?, ?, ?)",
                               arguments: [use.grant.uuidString, use.operation.uuidString, try Wire.encode(use)])
            }
        }
        if let intent = change.intent {
            try db.execute(sql: "INSERT INTO outbox VALUES (?, ?, ?, ?)",
                           arguments: [intent.operation.uuidString, intent.scope.task.uuidString,
                                       intent.permission.uuidString, try Wire.encode(intent)])
            if let prior = change.replaces {
                try db.execute(sql: """
                    UPDATE operations SET successor=? WHERE operation=? AND task=? AND successor IS NULL
                        AND stopped IS NULL
                    """, arguments: [intent.operation.uuidString, prior.uuidString, intent.scope.task.uuidString])
                guard db.changesCount == 1 else { throw DuskError.stale }
            }
            try db.execute(sql: "INSERT INTO operations(operation, task, eligibleSince) VALUES (?, ?, ?)",
                           arguments: [intent.operation.uuidString, intent.scope.task.uuidString, intent.preparedAt])
        }
        if let stop = change.stop {
            try db.execute(sql: "UPDATE operations SET stopped=? WHERE operation=? AND stopped IS NULL",
                           arguments: [revision, stop.operation.uuidString])
        }
        if let retry = change.retry {
            if let old = change.input.current.dispatch.retries[retry.attempt] {
                try db.execute(sql: """
                    UPDATE retries SET revision=?, body=?
                    WHERE predecessor=? AND revision=? AND consumedBy IS NULL
                    """, arguments: [revision, try Wire.encode(retry), retry.attempt.uuidString, old.revision])
                guard db.changesCount == 1 else { throw DuskError.stale }
            } else {
                try db.execute(sql: "INSERT INTO retries(predecessor, revision, body) VALUES (?, ?, ?)",
                               arguments: [retry.attempt.uuidString, revision, try Wire.encode(retry)])
            }
        }
        if let assessment = change.assessment {
            try db.execute(sql: "INSERT INTO assessments VALUES (?, ?, ?)",
                           arguments: [revision, assessment.record.task.uuidString, try Wire.encode(assessment)])
        }
        try db.execute(sql: "INSERT INTO evidence VALUES (?, ?)",
                       arguments: [revision, try storage.encode(change.evidence)])
    }
}
