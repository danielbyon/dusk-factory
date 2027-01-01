import Darwin
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

extension DispatchTransactions {
    /// Copy committed rows into a fresh predecessor store. Change one fact before opening
    /// it so a successful upgrade cannot hide which version of the history was checked.
    func checkAdmissionHistory(
        _ label: String, valid: Bool = true,
        alter: (Database, Records) throws -> Void = { _, _ in },
        prepare: (inout AdmissionFixture) throws -> Void
    ) throws {
        let source: Fixture
        let written: Records
        do {
            var f = try AdmissionFixture.scripted()
            try prepare(&f)
            source = f.fixture
            written = try f.records
        }
        let original = try Data(contentsOf: source.file)
        defer { #expect((try? Data(contentsOf: source.file)) == original) }
        let copy = try Fixture()
        let reference = PortfolioReference(directory: copy.root.path, history: written.history)
        let replies: [Data]
        do {
            let owner = try Ownership(reference.directory, create: true)
            let descriptor = try FileIdentity.openPrivate(copy.file.path, flags: O_RDWR | O_CREAT | O_EXCL)
            close(descriptor)
            let queue = try DatabaseQueue(path: copy.file.path)
            try Schema.migrator(reference: reference, initialization: copy.initialization, predecessor: true)
                .migrate(queue)
            try queue.write { db in
                try db.execute(sql: "ATTACH DATABASE ? AS sample", arguments: [source.file.absoluteString + "?mode=ro"])
                try db.execute(sql: """
                    UPDATE portfolio SET revision=(SELECT revision FROM sample.portfolio),
                        authorityRevision=(SELECT authorityRevision FROM sample.portfolio),
                        settingsRevision=(SELECT settingsRevision FROM sample.portfolio),
                        paused=(SELECT paused FROM sample.portfolio);
                    INSERT INTO receipts SELECT * FROM sample.receipts WHERE revision>1;
                    """)
                for table in ["settings", "projects", "selections", "aliases", "tasks", "obligations",
                              "grants", "grantUses", "outbox", "evidence", "assessments"] {
                    try db.execute(sql: "INSERT INTO \(table) SELECT * FROM sample.\(table)")
                }
                try alter(db, written)
                try Schema.validate(db, reference: reference, allowUpgrade: true)
                let upgrades = try Int.fetchOne(db, sql: "SELECT count(*) FROM main.sqlite_master WHERE name='operations'")
                try #require(upgrades == 0)
            }
            replies = try queue.read { try Data.fetchAll($0, sql: "SELECT reply FROM receipts ORDER BY revision") }
            try queue.close()
            try owner.verify(reference.directory)
        }
        if !valid {
            try requireIncompatible(reference, file: copy.file, label: label)
            return
        }
        let reopened = try Portfolio(reference)
        let restored = try reopened.load()
        let after = try reopened.database.read { try Data.fetchAll($0, sql: "SELECT reply FROM receipts ORDER BY revision") }
        #expect(after == replies)
        #expect(restored.revision == written.revision && restored.paused == written.paused)
        #expect(restored.selections == written.selections && restored.tasks == written.tasks)
        #expect(restored.grants == written.grants && restored.uses == written.uses)
        #expect(restored.intents == written.intents && restored.dispatch.attempts.isEmpty)
        for intent in written.intents {
            let allowed = written.dispatchAllowed(intent.operation, at: intent.preparedAt)
            #expect(restored.dispatchAllowed(intent.operation, at: intent.preparedAt) == allowed)
        }
        #expect(try restored.nextClaim(at: 501, id: UUID(), capacity: 1, supports: { _ in true }) == nil)
    }

    /// Keep a copy's edited row decodable. An invalid history must fail because its
    /// facts disagree, even when every individual row can be read.
    func checkVisit(
        _ label: String, valid: Bool = true,
        alter: (Database, Records) throws -> Void = { _, _ in },
        prepare: (inout AdmissionFixture) throws -> Void
    ) throws {
        try checkAdmissionHistory(label, valid: valid, alter: { db, facts in
            try #require(facts.dispatch.attempts.isEmpty)
            try alter(db, facts)
            func differences<T: Decodable>(_ type: T.Type, table: String, key: String, value: String) throws -> Int {
                let rows = try Data.fetchAll(db, sql: """
                    SELECT copy.\(value) FROM main.\(table) AS copy JOIN sample.\(table) AS original USING (\(key))
                    WHERE copy.\(value) != original.\(value) \(table == "receipts" ? "AND copy.revision > 1" : "")
                    """)
                for data in rows { _ = try JSONDecoder().decode(type, from: data) }
                return rows.count
            }
            let changed = try differences(Selection.self, table: "selections", key: "id", value: "body")
                + differences(Change.self, table: "receipts", key: "revision", value: "normalized")
                + differences(Evidence.self, table: "evidence", key: "revision", value: "body")
            try #require(changed == (valid ? 0 : 1))
            let sample = try String.fetchOne(db, sql: "SELECT file FROM pragma_database_list WHERE name = 'sample'")
            let source = URL(fileURLWithPath: try #require(sample)).deletingLastPathComponent().lastPathComponent
            print("Visit \(facts.history.uuidString) \(source) \(valid ? "original" : "altered") \(label)")
        }, prepare: prepare)
    }

    func editSelection(_ db: Database, _ id: UUID, _ edit: (inout Selection) throws -> Void) throws {
        let raw = try Data.fetchOne(db, sql: "SELECT body FROM selections WHERE id=?", arguments: [id.uuidString])
        let original = try JSONDecoder().decode(Selection.self, from: #require(raw))
        var changed = original
        try edit(&changed)
        try #require(original != changed)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[Check.Delivery.storing] = true
        let body = try encoder.encode(changed)
        try db.execute(sql: "UPDATE selections SET body=? WHERE id=?", arguments: [body, id.uuidString])
        try #require(db.changesCount == 1)
    }

    func requireIncompatible(_ reference: PortfolioReference, file: URL, label: String) throws {
        let before = try Data(contentsOf: file)
        try #require(throws: DuskError.incompatible, "\(label)") { try Portfolio(reference) }
        #expect(try Data(contentsOf: file) == before, "\(label)")
    }
}

extension DispatchTransactions {
    func changeVisits(
        _ db: Database, at revision: Int,
        edit: (inout Evidence, inout [ReviewObservation], inout [UUID], inout [String: DuskError]) throws -> Void
    ) throws {
        let raw = try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [revision])
        let bytes = try #require(raw)
        var e = try JSONDecoder().decode(Evidence.self, from: bytes)
        var visits = e.observations
        var roster = e.rechecked
        var holds = e.holds
        try edit(&e, &visits, &roster, &holds)
        let changed = Evidence(
            observedAt: e.observedAt, sourceRevision: e.sourceRevision, observations: visits,
            nativeBlockers: e.nativeBlockers, deliveryConflicts: e.deliveryConflicts,
            priorComparison: e.priorComparison, earlierComparison: e.earlierComparison,
            confirmations: e.confirmations, interruptedIssues: e.interruptedIssues,
            gap: e.gap, rechecked: roster, holds: holds, selection: e.selection, task: e.task)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.userInfo[Check.Delivery.storing] = true
        let body = try encoder.encode(changed)
        try #require(body != bytes)
        try db.execute(sql: "UPDATE evidence SET body=? WHERE revision=?", arguments: [body, revision])
        try #require(db.changesCount == 1)
    }

    private func resumePair(_ f: inout AdmissionFixture) throws {
        try f.register()
        try f.select()
        try f.select(Candidate(item: "https://github.com/example/review/pull/7", requirements: []))
        f.repository = AdmissionFixture.stub(verified: false)
        try f.select(Candidate(item: "example/review#8", requirements: []))
        try #require(f.records.selections.map(\.ready) == [true, false])
        try #require(f.submit(.pause).kind == .committed)
        f.repository = RepositoryClient(register: AdmissionFixture.stub().register, observe: { project, item, all, read in
            let ready = try GitHubItem(item.item).number == 7
            return try AdmissionFixture.stub(verified: ready).observe(project, item, all, &read)
        })
    }

    enum ResumeVisit: CaseIterable {
        case optionalTime, confirmedFailure, completedInterruption, missingOutcome, missingMember
    }

    @Test(arguments: ResumeVisit.allCases, [0, 1])
    func resumeNeedsOneOutcomePerSelection(_ path: ResumeVisit, _ index: Int) throws {
        try checkAdmissionHistory("\(path) at \(index)", valid: path == .optionalTime, alter: { db, facts in
            try changeVisits(db, at: facts.revision) { evidence, visits, roster, holds in
                try #require(visits.map(\.target) == facts.selections.map(\.target))
                try #require(roster == facts.selections.map(\.id) && holds.isEmpty)
                let id = roster[index]
                let target = visits[index].target
                try #require(evidence.confirmations?[id]?.fetchStarted != nil)
                switch path {
                case .optionalTime:
                    evidence.confirmations?[id]?.fetchStarted = nil
                case .confirmedFailure:
                    holds[id.uuidString] = .observation
                case .completedInterruption:
                    holds[id.uuidString] = .observation
                    evidence.confirmations?[id] = nil
                    evidence.interruptedIssues = [id: ObservationProgress(
                        repository: target.repository, pullID: target.pullID, number: target.number)]
                case .missingOutcome:
                    evidence.confirmations?[id] = nil
                    visits.remove(at: index)
                case .missingMember:
                    roster.remove(at: index)
                }
            }
        }) { f in
            try resumePair(&f)
            try #require(f.submit(.resume(f.expected)).kind == .committed)
        }
    }

    enum RosterChange: CaseIterable { case intact, reversed, reversedReads, duplicate, later, omitted }

    @Test(arguments: RosterChange.allCases)
    func resumeUsesOnlyTheRosterAtItsRevision(_ change: RosterChange) throws {
        try checkAdmissionHistory("\(change)", valid: change == .intact, alter: { db, facts in
            guard change != .intact else { return }
            try changeVisits(db, at: facts.revision - 1) { evidence, visits, roster, _ in
                try #require(roster == Array(facts.selections.prefix(2).map(\.id)) && visits.count == 2)
                switch change {
                case .reversed:
                    roster.reverse()
                    visits.reverse()
                case .reversedReads: visits.reverse()
                case .duplicate: visits[1] = visits[0]
                case .later:
                    let later = facts.selections[2]
                    let prior = evidence.confirmations?.removeValue(forKey: roster[1])
                    evidence.confirmations?[later.id] = prior
                    roster[1] = later.id
                    visits[1] = later.observation
                case .omitted:
                    evidence.confirmations?[roster.removeLast()] = nil
                    visits.removeLast()
                case .intact: break
                }
            }
        }) { f in
            try resumePair(&f)
            try #require(f.submit(.resume(f.expected)).kind == .committed)
            try f.select(Candidate(item: "example/review#9", requirements: []))
        }
    }

    enum ResumeRead: CaseIterable { case earlyFailure, interrupted, wrongTarget }

    @Test(arguments: ResumeRead.allCases, [7, 8])
    func resumeCanHoldEitherMemberAndCompleteTheOther(_ path: ResumeRead, _ number: Int) throws {
        try checkAdmissionHistory("\(path) on \(number)") { f in
            try resumePair(&f)
            let normal = f.repository
            f.repository = RepositoryClient(register: normal.register, observe: { project, item, all, progress in
                if try GitHubItem(item.item).number == number {
                    switch path {
                    case .earlyFailure: throw DuskError.observation
                    case .interrupted:
                        progress = ObservationProgress(repository: 99, pullID: "pull-\(number)", number: number)
                        throw DuskError.observation
                    case .wrongTarget:
                        return try AdmissionFixture.stub(state: .merged(commit: AdmissionFixture.tree))
                            .observe(project, item, all, &progress)
                    }
                }
                return try normal.observe(project, item, all, &progress)
            })
            try #require(f.submit(.resume(f.expected)).kind == .committed)
            let selections = try f.records.selections
            try #require(selections.filter { $0.gap != nil }.map(\.target.number) == [number])
            try #require(selections[number - 7].gap == (path == .wrongTarget ? .identity : .observation))
        }
    }

    @Test func resumeWithoutSelectionsHasNoVisits() throws {
        try checkAdmissionHistory("no selections") { f in
            try f.register()
            try #require(f.submit(.pause).kind == .committed)
            try #require(f.submit(.resume(f.expected)).kind == .committed)
            try #require(f.records.selections.isEmpty)
        }
    }

    enum PausedSelection: CaseIterable { case direct, delegated }

    @Test(arguments: PausedSelection.allCases)
    func pauseRestrictsDelegatedSelectionButAllowsDirectSelection(_ path: PausedSelection) throws {
        try checkAdmissionHistory("selection while paused: \(path)") { f in
            try f.register()
            let grant = path == .delegated ? try f.delegate([AdmissionFixture.item]) : nil
            try #require(f.submit(.pause).kind == .committed)

            let reply: Reply
            if let grant {
                reply = try f.submit(f.delegated(grant))
            } else {
                let choice = try Choice(expected: f.expected, project: "review", candidate: AdmissionFixture.item)
                reply = try f.submit(.select(choice))
            }

            let paused = try f.records
            #expect(paused.paused)
            #expect(paused.uses.isEmpty)
            if path == .direct {
                #expect(reply.kind == .committed)
                #expect(paused.selections.count == 1)
            } else {
                #expect(reply.kind == .refused)
                #expect(paused.selections.isEmpty)
            }
            try #require(f.submit(.resume(f.expected)).kind == .committed)
            #expect(!(try f.records).paused)
        }
    }
}

extension DispatchTransactions {
    private var otherPull: Candidate { Candidate(item: "example/review#8", requirements: []) }

    private func changeRequest(_ db: Database, at revision: Int, _ edit: (Change) throws -> Change) throws {
        let bytes = try Data.fetchOne(db, sql: "SELECT normalized FROM receipts WHERE revision=?", arguments: [revision])
        let original = try #require(bytes)
        let replacement = try Wire.encode(edit(Wire.decode(Change.self, from: original)))
        try #require(original != replacement)
        try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?", arguments: [replacement, revision])
        try #require(db.changesCount == 1)
    }

    enum RowBinding: CaseIterable {
        case intact, project, repository, pull, duplicateSelection, task, grant, operation, permission
        case missingAlias, extraAlias, redirectedAlias
    }

    @Test(arguments: RowBinding.allCases)
    func rowKeysAndAliasesDescribeTheStoredIdentities(_ edit: RowBinding) throws {
        try checkAdmissionHistory("\(edit)", valid: edit == .intact, alter: { db, facts in
            let first = facts.selections[0].id.uuidString
            let second = facts.selections[1].id.uuidString
            switch edit {
            case .intact: return
            case .project:
                try db.execute(sql: "UPDATE projects SET body=CAST(json_set(CAST(body AS TEXT),'$.id','other') AS BLOB)")
            case .repository:
                try db.execute(sql: "UPDATE projects SET repository=100")
            case .pull:
                try db.execute(sql: "UPDATE selections SET object='pull-9' WHERE id=?", arguments: [second])
            case .duplicateSelection:
                try db.execute(sql: "UPDATE selections SET body=(SELECT body FROM selections WHERE id=?) WHERE id=?",
                               arguments: [first, second])
            case .task:
                try db.execute(sql: "UPDATE tasks SET selection=?", arguments: [second])
            case .grant:
                try db.execute(sql: "UPDATE grants SET id=? WHERE id=?",
                               arguments: [UUID().uuidString, facts.grants[1].id.uuidString])
            case .operation:
                try db.execute(sql: "UPDATE grantUses SET operation=?", arguments: [second])
            case .permission:
                try db.execute(sql: "UPDATE grantUses SET permission=?", arguments: [facts.grants[1].id.uuidString])
            case .missingAlias:
                try db.execute(sql: "DELETE FROM aliases WHERE object='issue:issue-18'")
            case .extraAlias:
                try db.execute(sql: "INSERT INTO aliases VALUES ('review','issue:issue-19',?)", arguments: [second])
            case .redirectedAlias:
                try db.execute(sql: "UPDATE aliases SET selection=? WHERE object='pull:pull-8'", arguments: [first])
            }
            try #require(db.changesCount == 1)
        }) { f in
            try f.admit()
            f.repository = AdmissionFixture.stub(verified: false)
            try f.select(otherPull)
            _ = try f.delegate([otherPull])
            let rows = try f.records
            try #require(rows.selections.map(\.ready) == [true, false] && rows.grants.count == 2)
            try #require(rows.tasks.count == 1 && rows.uses.count == 1 && rows.intents.isEmpty)
        }
    }

    enum ObservationBinding: CaseIterable {
        case intact, wrongRequest, wrongObservation, missingObservation, wrongFailure
    }

    @Test(arguments: ObservationBinding.allCases)
    func refreshNeedsTheRequestedResultAndRefusalReason(_ edit: ObservationBinding) throws {
        try checkAdmissionHistory("\(edit)", valid: edit == .intact, alter: { db, facts in
            let peer = facts.selections[1]
            switch edit {
            case .intact: return
            case .wrongRequest:
                try changeRequest(db, at: facts.revision - 1) { _ in .refresh(Refresh(selection: peer.id)) }
            case .wrongObservation, .missingObservation:
                try changeVisits(db, at: facts.revision - 1) { _, visits, _, _ in
                    try #require(visits.count == 1 && visits[0].target != peer.target)
                    visits = edit == .wrongObservation ? [peer.observation] : []
                }
            case .wrongFailure:
                try db.execute(sql: """
                    UPDATE receipts SET reply=CAST(json_set(CAST(reply AS TEXT),'$.message',?) AS BLOB)
                    WHERE revision=? AND json_extract(CAST(reply AS TEXT),'$.message')=?
                    """, arguments: [DuskError.identity.rawValue, facts.revision, DuskError.observation.rawValue])
                try #require(db.changesCount == 1)
            }
        }) { f in
            try f.register()
            f.repository = AdmissionFixture.stub(verified: false)
            try f.select()
            try f.select(otherPull)
            let request = try Change.refresh(Refresh(selection: f.selection.id))
            try #require(f.submit(request).kind == .committed)
            f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, _ in
                throw DuskError.observation
            })
            try #require(f.submit(request).message == DuskError.observation.rawValue)
        }
    }

    enum SelectionVisit: CaseIterable { case intact, unrecorded, unobserved }

    @Test(arguments: SelectionVisit.allCases, [false, true])
    func aConfirmedAliasMustHaveBeenRechecked(_ edit: SelectionVisit, _ delegated: Bool) throws {
        try checkAdmissionHistory("\(edit), delegated \(delegated)", valid: edit == .intact, alter: { db, facts in
            guard edit != .intact else { return }
            try changeVisits(db, at: facts.revision) { evidence, visits, roster, _ in
                let id = facts.selections[0].id
                try #require(roster == [id] && evidence.confirmations?[id]?.fetchStarted != nil)
                if edit == .unrecorded { roster = [] } else { visits = [] }
            }
        }) { f in
            try f.register()
            try f.select()
            try f.select(otherPull)
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            if delegated {
                let permission = try f.delegate([alias])
                try #require(f.submit(f.delegated(permission)).kind == .refused)
            } else {
                try f.select(alias)
            }
            let rows = try f.records
            try #require(rows.selections.count == 2 && rows.uses.isEmpty)
        }
    }
}

extension DispatchTransactions {
    enum AdmissionOrder: CaseIterable { case otherFirst, sameFirst, exchanged, changedAgreement, wrongUse }

    @Test(arguments: AdmissionOrder.allCases)
    func admissionUsesRestrictionsAtFirstAcceptance(_ order: AdmissionOrder) throws {
        let allowed = order == .otherFirst || order == .sameFirst
        try checkAdmissionHistory("\(order)", valid: allowed, alter: { db, facts in
            switch order {
            case .otherFirst, .sameFirst: return
            case .exchanged:
                // Swap the two revocations at the same clock reading. Their final rows
                // remain identical, but the earlier restriction now covers this task.
                let spare = facts.grants[0].id
                let peer = facts.grants[2].id
                for (revision, id) in [(facts.revision - 3, spare), (facts.revision - 1, peer)] {
                    try changeRequest(db, at: revision) { _ in .revoke(Revocation(grant: id)) }
                    try db.execute(sql: """
                        UPDATE receipts SET reply=CAST(json_set(CAST(reply AS TEXT),'$.reference',?) AS BLOB)
                        WHERE revision=?
                        """, arguments: [id.uuidString, revision])
                    try #require(db.changesCount == 1)
                }
            case .changedAgreement:
                try db.execute(sql: """
                    UPDATE tasks SET body=CAST(json_set(CAST(body AS TEXT),'$.agreement.objective','Another review') AS BLOB)
                    """)
            case .wrongUse:
                try db.execute(sql: "UPDATE grantUses SET body=CAST(json_set(CAST(body AS TEXT),'$.at',501) AS BLOB)")
            }
            try #require(db.changesCount == 1)
        }) { f in
            try f.register()
            try f.select()
            try f.select(otherPull)
            let spare = try f.allowAdmission()
            let permission = try f.allowAdmission()
            let second = try f.records.selections[1]
            let scope = AdmissionScope(selection: second.id, revision: 1, head: AdmissionFixture.head,
                                       agreement: AdmissionFixture.agreement)
            let permit = try Permission(expected: f.expected, scope: scope, validUntil: 500, useLimit: 1)
            let peer = UUID()
            try #require(f.submit(.authorizeAdmission(permit), newID: peer).kind == .committed)
            let first = order == .sameFirst ? spare.grant : peer
            try #require(f.submit(.revoke(Revocation(grant: first))).kind == .committed)
            func admission(_ current: AdmissionFixture) throws -> Change {
                try .admit(Admission(expected: current.expected, selection: permission.selection,
                                     revision: permission.revision, grant: permission.grant))
            }
            let accepted = try f.submit(admission(f))
            if order == .sameFirst {
                try #require(accepted.kind == .refused && accepted.message == DuskError.authority.rawValue)
                try #require(f.records.uses.isEmpty)
                return
            }
            try #require(accepted.kind == .committed)
            try #require(f.submit(.revoke(Revocation(grant: spare.grant))).kind == .committed)
            f.time = 501
            let repeated = try f.submit(admission(f))
            try #require(repeated.kind == .committed && repeated.reference == accepted.reference)
            try #require(f.records.uses.map(\.grant) == [permission.grant])
        }
    }

    enum Delegation: CaseIterable { case intact, differentCandidates, expired, excluded, wrongCharge }

    @Test(arguments: Delegation.allCases)
    func aReusableChargeStillRequiresTheNamedGrant(_ edit: Delegation) throws {
        try checkAdmissionHistory("\(edit)", valid: edit == .intact, alter: { db, facts in
            guard edit != .intact else { return }
            let named = facts.grants[2].id.uuidString
            if edit == .wrongCharge {
                try db.execute(sql: "UPDATE selections SET body=CAST(json_set(CAST(body AS TEXT),'$.grant',?) AS BLOB)",
                               arguments: [named])
                try db.execute(sql: """
                    UPDATE grantUses SET permission=?, body=CAST(json_set(CAST(body AS TEXT),'$.grant',?) AS BLOB)
                    """, arguments: [named, named])
                try #require(db.changesCount == 1)
                return
            }
            let alternative = facts.grants[edit == .expired ? 0 : edit == .excluded ? 3 : 4]
            try changeRequest(db, at: facts.revision) { command in
                guard case .select(var choice) = command else { throw DuskError.incompatible }
                choice.grant = alternative.id
                return .select(choice)
            }
        }) { f in
            try f.register()
            let ids = (0..<5).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            let candidates = [otherPull, AdmissionFixture.item]
            _ = try f.delegate(candidates, until: 101, id: ids[0], limit: 2)
            let stable = try f.delegate([alias, otherPull], id: ids[1], limit: 2)
            let named = try f.delegate(candidates, id: ids[2], limit: 2)
            _ = try f.delegate(candidates, id: ids[3], exclusions: ["example/review#17"], limit: 2)
            _ = try f.delegate([otherPull], id: ids[4])
            f.time = 102
            try #require(f.submit(f.delegated(named)).kind == .committed)
            let choice = try f.selection
            try #require(choice.target.number == 7 && choice.grant == stable)
            try #require(f.records.uses.map(\.grant) == [stable])
        }
    }

    @Test(arguments: [false, true])
    func pairedDesignationsBindBothNumbers(_ changeIssue: Bool) throws {
        try checkAdmissionHistory("different issue \(changeIssue)", valid: !changeIssue, alter: { db, facts in
            if changeIssue {
                try changeRequest(db, at: facts.revision) { command in
                    guard case .select(var choice) = command else { throw DuskError.incompatible }
                    choice.candidate = Candidate(item: "example/review#19", pullRequest: "example/review#7",
                                                 requirements: [])
                    return .select(choice)
                }
            }
        }) { f in
            try f.register()
            try f.select(AdmissionFixture.item)
            let pair = Candidate(item: "example/review#17", pullRequest: "example/review#7", requirements: [])
            try f.select(pair)
            try #require(f.records.selections.count == 1)
        }
    }
}

extension DispatchTransactions {
    enum DiscoveryPoint: CaseIterable { case original, history, settings, laterAuthority, unkeyed, laterResume }

    @Test(arguments: DiscoveryPoint.allCases)
    func aReducedRefusalUsesThePreconditionsAtDiscovery(_ edit: DiscoveryPoint) throws {
        let resume = edit == .unkeyed || edit == .laterResume
        try checkAdmissionHistory("\(edit)", valid: edit == .original || edit == .unkeyed, alter: { db, facts in
            guard edit != .original && edit != .unkeyed else { return }
            try changeRequest(db, at: facts.revision - 1) { original in
                let prior = try #require(original.expected)
                try #require(prior.authority + 1 == facts.authorityRevision)
                let point = Preconditions(history: edit == .history ? UUID() : prior.history,
                                          settings: edit == .settings ? prior.settings + 1 : prior.settings,
                                          authority: edit == .laterAuthority || resume
                                              ? facts.authorityRevision : prior.authority)
                if resume { return .resume(point) }
                guard case .admit(let request) = original else { throw DuskError.incompatible }
                return .admit(Admission(expected: point, selection: request.selection,
                                        revision: request.revision, grant: request.grant))
            }
        }) { f in
            try f.register()
            try f.select()
            let request = try resume ? Change.resume(f.expected) : .admit(f.allowAdmission())
            f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, progress in
                if !resume { progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7) }
                throw DuskError.observation
            })
            let input = try f.prepare(request)
            _ = try f.delegate([otherPull])
            guard case .recorded(let refusal, let current) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            try #require(refusal.kind == .refused && current.selections[0].gap == .observation)
            try #require(current.revision == input.current.revision + 2)
            // A new submission with the obsolete preconditions fails before discovery.
            try #require(f.submit(request).message == DuskError.stale.rawValue)
        }
    }
}

extension DispatchTransactions {
    @Test(arguments: [false, true])
    func aFailedPeerCannotInventAnIdentityConflictOnAConfirmedAlias(_ altered: Bool) throws {
        try checkAdmissionHistory("altered \(altered)", valid: !altered, alter: { db, facts in
            if altered {
                try changeVisits(db, at: facts.revision - 1) { evidence, observations, roster, holds in
                    let id = facts.selections[0].id
                    try #require(roster == [id] && observations.count == 1)
                    try #require(evidence.confirmations?[id]?.fetchStarted != nil && holds.isEmpty)
                    holds[id.uuidString] = .identity
                }
            }
        }) { f in
            try f.admit()
            let permission = try f.delegate([AdmissionFixture.item, otherPull])
            let base = f.repository
            let unavailable = RepositoryClient(register: base.register, observe: { _, _, _, _ in
                throw DuskError.observation
            })
            f.repository = unavailable
            try #require(f.submit(.refresh(Refresh(selection: f.selection.id))).kind == .refused)
            f.repository = RepositoryClient(register: base.register, observe: { project, item, all, progress in
                guard item == AdmissionFixture.item else { throw DuskError.observation }
                return try base.observe(project, item, all, &progress)
            })
            try #require(f.submit(f.delegated(permission)).kind == .refused)
            try #require(f.selection.ready)
            f.repository = unavailable
            try #require(f.submit(.refresh(Refresh(selection: f.selection.id))).kind == .refused)
        }
    }
}

extension DispatchTransactions {
    func changeAmendment(_ db: Database, at revision: Int, _ edit: (inout Refresh) -> Void) throws {
        try changeRequest(db, at: revision) { original in
            guard case .refresh(var request) = original, request.requirements != nil else {
                throw DuskError.incompatible
            }
            edit(&request)
            return .refresh(request)
        }
    }

    func redirectRefresh(_ db: Database, at revision: Int, from original: UUID, to other: UUID) throws {
        try changeRequest(db, at: revision) { change in
            guard case .refresh(let request) = change, request.selection == original else { throw DuskError.incompatible }
            return .refresh(Refresh(selection: other, revision: request.revision, requirements: request.requirements))
        }
    }

    /// The injected observer can return a proof the request never authorized it to look up.
    /// Copy that history without editing any rows. The ordinary observer requires both a pull and a head.
    func checkUnsupportedLookup(_ label: String, prepare: (inout AdmissionFixture) throws -> Void) throws {
        try checkAdmissionHistory(label, valid: false, alter: { db, facts in
            try #require(facts.dispatch.attempts.isEmpty)
            let path = try String.fetchOne(db, sql: "SELECT file FROM pragma_database_list WHERE name = 'sample'")
            let source = URL(fileURLWithPath: try #require(path)).deletingLastPathComponent().lastPathComponent
            print("Visit \(facts.history.uuidString) \(source) synthetic \(label)")
        }, prepare: prepare)
    }

    var independentPulls: RepositoryClient {
        let base = AdmissionFixture.stub()
        return RepositoryClient(register: base.register, observe: { project, item, all, progress in
            let source = try base.observe(project, item, all, &progress)
            let pull = source.target
            let target = Target(repository: pull.repository, pullID: pull.pullID, number: pull.number,
                                base: pull.base, head: pull.head, checkout: pull.checkout,
                                issueID: nil, state: pull.state)
            progress = ObservationProgress(repository: pull.repository, pullID: pull.pullID, number: pull.number)
            let checks = try item.requirements.map { term in
                guard let result = term.result else { throw DuskError.invalidInput }
                return Check(requirement: try GitHubItem(term.issue).key, result: result, verified: false,
                             evidence: "Independent result unverified. A merge cannot establish this result.",
                             next: "Keep this selection pending until independent evidence can be verified.")
            }
            return ReviewObservation(target: target, created: source.created, issue: nil, prerequisites: checks)
        })
    }

    @Test(arguments: [false, true], [false, true])
    func aFailedRefreshStillNamesItsSelection(_ interrupted: Bool, _ redirected: Bool) throws {
        try checkAdmissionHistory("interrupted \(interrupted), redirected \(redirected)", valid: !redirected,
                                  alter: { db, facts in
            if redirected {
                try changeRequest(db, at: facts.revision) { original in
                    guard case .refresh(let request) = original else { throw DuskError.incompatible }
                    try #require(request.selection == facts.selections[0].id)
                    return .refresh(Refresh(selection: facts.selections[1].id))
                }
            }
        }) { f in
            f.repository = independentPulls
            try f.register()
            try f.select()
            try f.select(otherPull)
            let first = try f.selection
            f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, progress in
                if interrupted { progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7) }
                throw DuskError.observation
            })
            let proposal = try f.prepare(.refresh(Refresh(selection: first.id))).decide()
            try #require(proposal.evidence.selection == first.id && proposal.evidence.gap == .observation)
            try #require((proposal.evidence.interruptedIssues?[first.id] != nil) == interrupted)
            guard case .recorded(let reply, let records) = try f.environment.persist(proposal) else {
                throw DuskError.stale
            }
            try #require(reply.kind == .refused && records.selections.map(\.gap) == [.observation, nil])
        }
    }

    enum InitialTerms: CaseIterable { case none, pending, inserted }

    @Test(arguments: InitialTerms.allCases)
    func originalSelectionAccountsForItsIndependentResult(_ edit: InitialTerms) throws {
        let term = Requirement(issue: "example/review#23", result: "Verify the export")
        try checkAdmissionHistory("\(edit)", valid: edit != .inserted, alter: { db, facts in
            if edit == .inserted {
                try changeRequest(db, at: facts.revision) { original in
                    guard case .select(var order) = original else { throw DuskError.incompatible }
                    order.candidate?.requirements = [term]
                    return .select(order)
                }
            }
        }) { f in
            f.repository = independentPulls
            try f.register()
            var item = AdmissionFixture.item
            if edit == .pending { item.requirements = [term] }
            try f.select(item)
            let selected = try f.selection
            try #require(selected.candidate == item && selected.ready == (edit != .pending))
            try #require(selected.observation.prerequisites.map(\.result) == item.requirements.compactMap(\.result))
        }
    }

    // Change the permission and its request together so the only remaining
    // contradiction is with the selection at the time of the decision.
    private func replaceScope(_ db: Database, grant: Grant, scope: Scope, revision: Int) throws {
        let replacement = Grant(id: grant.id, project: grant.project, issuer: grant.issuer, issuedAt: grant.issuedAt,
                                expected: grant.expected, validUntil: grant.validUntil, useLimit: grant.useLimit,
                                scope: scope, revokedAt: grant.revokedAt)
        try changeRequest(db, at: revision) { command in
            switch (command, scope) {
            case (.authorizeAdmission(let p), .admission(let value)):
                return .authorizeAdmission(Permission(expected: p.expected, scope: value,
                                                       validUntil: p.validUntil, useLimit: p.useLimit))
            case (.authorizeSelection(let p), .selection(let value)):
                return .authorizeSelection(Permission(expected: p.expected, scope: value,
                                                       validUntil: p.validUntil, useLimit: p.useLimit))
            default: throw DuskError.incompatible
            }
        }
        try db.execute(sql: "UPDATE grants SET body=? WHERE id=?",
                       arguments: [try Wire.encode(replacement), grant.id.uuidString])
        try #require(db.changesCount == 1)
    }

    enum RankedChoice: CaseIterable { case first, second, excluded, alreadySelected, changedWinner }

    @Test(arguments: RankedChoice.allCases)
    func selectionFollowsTheNamedCandidateOrder(_ path: RankedChoice) throws {
        try checkAdmissionHistory("\(path)", valid: path != .changedWinner, alter: { db, facts in
            guard path == .changedWinner else { return }
            let grant = facts.grants[0]
            guard case .selection(let original) = grant.scope else { throw DuskError.incompatible }
            var candidates = original.candidates
            candidates[1].order = 1
            let changed = SelectionScope(project: original.project, candidates: candidates, exclusions: [])
            try replaceScope(db, grant: grant, scope: .selection(changed), revision: facts.revision - 1)
        }) { f in
            f.repository = independentPulls
            try f.register()
            var first = AdmissionFixture.item
            var second = otherPull
            first.order = 2
            second.order = path == .first || path == .changedWinner ? 3 : 1
            if path == .alreadySelected { try f.select(second) }
            let excluded = path == .excluded ? [second.item] : []
            let permission = try f.delegate([first, second], exclusions: excluded)
            let proposal = try f.prepare(f.delegated(permission)).decide()
            let observations = proposal.evidence.observations
            try #require(observations.map(\.target.number) == (path == .excluded ? [7] : [7, 8]))
            try #require(observations.allSatisfy { $0.ready })
            guard case .recorded(let reply, let records) = try f.environment.persist(proposal) else {
                throw DuskError.stale
            }
            try #require(reply.kind == .committed && records.selections.count == (path == .alreadySelected ? 2 : 1))
            let selected = try #require(records.selections.last)
            try #require(selected.candidate == (path == .second ? second : first))
            try #require(records.uses == [GrantUse(grant: permission, operation: selected.id, at: f.time)])
        }
    }

    enum AdmissionRevision: CaseIterable { case beforeFailure, clearsHold, future }

    @Test(arguments: AdmissionRevision.allCases)
    func admissionPermissionUsesTheRevisionAtIssuance(_ path: AdmissionRevision) throws {
        try checkAdmissionHistory("\(path)", valid: path != .future, alter: { db, facts in
            guard path == .future else { return }
            let grant = facts.grants[0]
            guard case .admission(let original) = grant.scope else { throw DuskError.incompatible }
            let changed = AdmissionScope(selection: original.selection, revision: facts.selections[0].revision,
                                         head: original.head, agreement: original.agreement)
            try replaceScope(db, grant: grant, scope: .admission(changed), revision: facts.revision - 1)
        }) { f in
            f.repository = independentPulls
            try f.register()
            try f.select()
            let initial = try f.selection
            try #require(initial.revision == 1 && initial.observation.issue == nil)
            let unavailable = RepositoryClient(register: f.repository.register, observe: { _, _, _, _ in
                throw DuskError.observation
            })
            if path == .clearsHold {
                f.repository = unavailable
                try #require(f.submit(.refresh(Refresh(selection: initial.id))).kind == .refused)
                f.repository = independentPulls
            }
            let scope = AdmissionScope(selection: initial.id, revision: path == .clearsHold ? 3 : 1,
                                       head: AdmissionFixture.head, agreement: AdmissionFixture.agreement)
            let permit = try Permission(expected: f.expected, scope: scope, validUntil: 500, useLimit: 1)
            try #require(f.submit(.authorizeAdmission(permit)).kind == .committed)
            let authorized = try f.selection
            try #require(authorized.revision == scope.revision && authorized.ready)
            if path != .clearsHold {
                f.repository = unavailable
                try #require(f.submit(.refresh(Refresh(selection: initial.id))).kind == .refused)
                let held = try f.selection
                try #require(held.revision == 2 && held.gap == .observation)
            }
            try #require(f.records.uses.isEmpty)
        }
    }
}
