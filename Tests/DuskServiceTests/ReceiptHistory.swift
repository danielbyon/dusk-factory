import ConcurrencyExtras
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

private func pinned(_ issue: Int, pull: Int? = nil) -> Requirement {
    let pull = pull ?? (issue - 14)
    return Requirement(issue: "example/review#\(issue)", outcome: .mergedDelivery,
                       delivery: "example/review#\(pull)", head: AdmissionFixture.head)
}

/// Resolve only nominated deliveries. Pull 8 also reads the issue linked to pull 7.
private func linkedRepository(
    verified: [Int] = [], pending: [Int] = [], edit: Bool = false, reopened: Int? = nil,
    linkOrder: (@Sendable (String) throws -> UInt64)? = nil,
    pullOrder: (@Sendable (String) throws -> UInt64)? = nil
) -> RepositoryClient {
    let base = AdmissionFixture.stub()
    return RepositoryClient(register: base.register, observe: { project, candidate, projects, progress in
        var observation = try base.observe(project, candidate, projects, &progress)
        let target = observation.target
        let issue = IssueDigest(id: "issue-17", number: 17,
                                digest: IssueDigest.fingerprint(title: edit ? "Changed" : "Review", body: "Terms"))
        if target.number == 7 { observation.issue = issue }
        var read = ObservationProgress(repository: 99, pullID: target.pullID, number: target.number)
        read.issue = observation.issue
        read.issueReadOrder = RepositoryClient.nextRead()
        read.listingReadOrder = RepositoryClient.nextRead()
        observation.prerequisites = try (target.number == 8 ? [17] : verified).map { number in
            guard let term = candidate.requirements.first(where: { $0.issue == "example/review#\(number)" }),
                  term.head == AdmissionFixture.head, let item = term.delivery else { throw DuskError.invalidInput }
            let order = RepositoryClient.nextRead()
            let id = "issue-\(number)"
            if number == reopened {
                read.dependencies[term.issue] = .init(issueID: id, closed: false, readOrder: order)
                return .pendingDelivery(term.issue, issueID: id, reason: "Blocking issue is open.")
            }
            let proof = Check.Delivery(item: item, id: "pull-\(try GitHubItem(item).number)",
                                       head: AdmissionFixture.head, merge: AdmissionFixture.tree)
            let pullReadOrder = try pullOrder?(term.issue) ?? RepositoryClient.nextRead()
            let confirmationLink: UInt64
            if let linkOrder { confirmationLink = try linkOrder(term.issue) }
            else { confirmationLink = RepositoryClient.nextRead() }
            if number == 17 {
                read.dependencyIssues = [IssueRead(repository: 99, issue: issue, order: order)]
            }
            read.dependencies[term.issue] = .init(issueID: id, closed: true, readOrder: order,
                pullReadOrder: pullReadOrder, linkReadOrder: confirmationLink, delivery: proof,
                merge: AdmissionFixture.tree, observedHead: AdmissionFixture.head)
            return Check(requirement: term.issue, result: "Linked merged delivery", verified: true,
                         evidence: Check.Delivery.evidence(item: item, head: AdmissionFixture.head, merge: AdmissionFixture.tree),
                         next: "Recheck on refresh.", outcome: .mergedDelivery,
                         issueID: id, delivery: proof, proofReadOrder: order)
        }
        for number in pending where target.number == 7 {
            let key = pinned(number).issue
            let id = "issue-\(number)"
            read.blockers[key] = id
            read.dependencies[key] = .init(issueID: id, closed: false, readOrder: RepositoryClient.nextRead())
            observation.prerequisites.append(.pendingDelivery(key, issueID: id, reason: "Blocking issue is open."))
        }
        progress = read
        return observation
    })
}

extension DispatchTransactions {
    /// Close the writer before asking the ordinary reader to recover a history.
    private func recover(
        _ label: String, valid: Bool, offersWork: Bool = true, _ prepare: (inout AdmissionFixture) throws -> Void
    ) throws {
        let file: Fixture
        let time: Int64
        do {
            var fixture = try AdmissionFixture.scripted()
            try prepare(&fixture)
            file = fixture.fixture
            time = fixture.time
        }
        if valid {
            do {
                let facts = try Portfolio(file.reference).load()
                let next = try facts.nextClaim(at: time, id: UUID(), capacity: 1, supports: { _ in true })
                #expect((next != nil) == offersWork, "\(label)")
            } catch {
                Issue.record(error, "\(label)")
            }
        } else {
            #expect(throws: DuskError.incompatible, "\(label)") { try Portfolio(file.reference) }
        }
    }

    private func admit(_ number: Int, in f: AdmissionFixture) throws {
        try f.select(Candidate(item: "example/review#\(number)", requirements: number == 8 ? [pinned(17, pull: 9)] : []))
        let choice = try #require(f.records.selections.first { $0.target.number == number })
        let scope = AdmissionScope(selection: choice.id, revision: choice.revision, head: AdmissionFixture.head,
                                   agreement: AdmissionFixture.agreement)
        let grant = UUID()
        let permit = try Permission(expected: f.expected, scope: scope, validUntil: 500, useLimit: 1)
        try #require(f.submit(.authorizeAdmission(permit), newID: grant).kind == .committed)
        let admission = try Admission(expected: f.expected, selection: choice.id, revision: choice.revision, grant: grant)
        try #require(f.submit(.admit(admission)).kind == .committed)
    }

    enum AssignmentChange { case initial, renewal, replacement }

    @Test(arguments: [7, 8], [false, true])
    func assignmentRechecksTheOtherPullsIssue(_ first: Int, _ edit: Bool) throws {
        try sharedIssue(first: first, edit: edit, change: .initial)
    }

    @Test(arguments: [AssignmentChange.renewal, .replacement])
    func changedAuthorityRechecksTheOtherPullsIssue(_ change: AssignmentChange) throws {
        try sharedIssue(first: 8, edit: true, change: change)
    }

    private func sharedIssue(first: Int, edit: Bool, change: AssignmentChange) throws {
        for delta in [-1, 0, 1] {
            try recover("first \(first), edit \(edit), offset \(delta)", valid: delta == 0) { f in
                f.repository = linkedRepository()
                try f.register()
                try admit(first, in: f)
                try admit(first == 7 ? 8 : 7, in: f)
                let peer = try #require(f.records.selections.first { $0.target.number == 7 })
                f.repository = linkedRepository(pending: [23])
                try #require(f.submit(.refresh(Refresh(selection: peer.id))).kind == .committed)
                try #require(f.records.selection(peer.id).revision == 2)
                let task = try #require(f.records.tasks.first { $0.target.number == 8 })
                let scratch = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 256)
                var scope = AssignmentScope(task: task.id, revision: task.revision, head: task.target.head.commit,
                    recipient: task.agreement.responsible,
                    responsibility: change == .replacement ? .controlledAppend : .readOnlyReview,
                    evidence: task.agreement.evidence, scratch: change == .replacement ? scratch : nil)
                if change != .initial {
                    let initial = try Permission(expected: f.expected, scope: scope, validUntil: 125, useLimit: 1)
                    let result = try change == .replacement
                        ? f.controlled(.authorizeAssignment(initial), scope: scratch) : f.submit(.authorizeAssignment(initial))
                    try #require(result.kind == .committed)
                    f.time = 126
                }
                f.repository = linkedRepository(edit: edit)
                if change == .replacement {
                    scope.scratch = ScratchScope(run: scratch.run, resource: UUID(), maximumBytes: 256)
                }
                let permission = try Permission(expected: f.expected, scope: scope, validUntil: 500, useLimit: 1)
                if let replacement = scope.scratch {
                    let prior = try #require(f.records.intents.first)
                    let request = Replacement(predecessor: prior.operation, permission: permission)
                    try #require(f.controlled(.replaceAssignment(request), scope: replacement).kind == .committed)
                } else {
                    try #require(f.submit(.authorizeAssignment(permission)).kind == .committed)
                }
                let current = try f.records.selection(peer.id)
                try #require(current.revision == (edit ? 3 : 2))
                let owner = try #require(f.records.tasks.first { $0.selection == peer.id })
                #expect(owner.needsAssessment(current) == edit)
                f.repository = linkedRepository(verified: [23], edit: edit)
                let request = Refresh(selection: peer.id, revision: current.revision, requirements: [pinned(23, pull: 10)])
                try #require(f.submit(.refresh(request)).kind == .committed)
                if delta != 0 {
                    try changeRefresh(f, at: f.records.revision) { $0.revision = current.revision + delta }
                }
            }
        }
    }

    enum LinkChange { case none, rejected, lost, restored, refusedAssignment }
    enum Amendment { case accepted, stale, repeated }

    private func proofHistory(
        _ change: LinkChange, pinnedHead: Bool, implicit: Bool = false, reread: Bool = false
    ) throws {
        let lost = change == .lost || change == .refusedAssignment
        for amendment in lost ? [Amendment.accepted, .stale] : [.accepted, .stale, .repeated] {
            try recover("\(change) \(amendment)", valid: amendment == .accepted) { f in
                func links(_ verified: [Int], _ pending: [Int]) -> RepositoryClient {
                    pinnedHead ? linkedRepository(verified: verified, pending: pending)
                               : observedLinks(verified, pending: pending)
                }
                func term(_ issue: Int) -> Requirement { pinnedHead ? pinned(issue) : nomination(issue) }
                f.repository = links([22], [])
                try f.register()
                try f.select(Candidate(item: "example/review#7", requirements: [term(22)]))
                try #require(f.submit(.admit(f.allowAdmission())).kind == .committed)
                let selection = try f.selection.id
                f.repository = links([22], [23, 24])
                try f.refresh()
                try #require(f.selection.revision == 2)
                f.repository = implicit ? links([22], [23, 24]) : links([22, 23], [24])
                let first = Refresh(selection: selection, revision: implicit ? nil : 2,
                                    requirements: implicit ? nil : [term(23)])
                try #require(f.submit(.refresh(first)).kind == .committed)
                let firstRevision = implicit ? 2 : 3
                try #require(f.selection.revision == firstRevision)
                f.repository = links([22], [23, 24])
                switch change {
                case .none: break
                case .rejected:
                    let request = Refresh(selection: selection, revision: firstRevision, requirements: [term(24)])
                    try #require(f.submit(.refresh(request)).kind == .refused)
                    try #require(f.selection.gap == .held)
                case .refusedAssignment:
                    try #require(f.submit(f.assignment()).kind == .refused)
                case .lost, .restored:
                    if !implicit { try f.refresh() }
                    if change == .restored {
                        let prior = try #require(f.selection.observation.prerequisites.first { $0.requirement == term(23).issue })
                        try #require(!prior.verified && prior.delivery?.head == AdmissionFixture.head)
                        f.repository = links([22, 23], [24])
                        try f.refresh()
                    }
                }
                if reread {
                    f.repository = links([22, 23], [24])
                    try f.refresh()
                }
                let prior = try f.selection
                let expected = change == .restored || (reread && change == .rejected) ? 5
                    : firstRevision + (change == .none || (implicit && change == .lost)
                        || (implicit && change == .refusedAssignment) ? 0 : 1)
                try #require(prior.revision == expected)
                try #require(prior.observation.prerequisites.first { $0.requirement == term(23).issue }?.verified
                             == (!lost && !implicit))
                f.repository = links([22, 23, 24], [])
                let finalTerms = lost || implicit ? [term(24), term(23)] : [term(24)]
                let last = Refresh(selection: selection, revision: expected, requirements: finalTerms)
                try #require(f.submit(.refresh(last)).kind == .committed)
                let revision = try f.records.revision
                try #require(f.submit(f.assignment()).kind == .committed)
                if amendment != .accepted {
                    try changeRefresh(f, at: revision) { request in
                        if amendment == .stale { request.revision = expected - 1 }
                        else { request.requirements?.append(term(23)) }
                    }
                }
            }
        }
    }

    @Test(arguments: [LinkChange.none, .rejected, .restored], [false, true])
    func restoredDeliveryNeedsItsOwnRevision(_ change: LinkChange, _ reread: Bool) throws {
        try proofHistory(change, pinnedHead: true, reread: reread)
    }

    @Test(arguments: [LinkChange.none, .rejected, .lost, .refusedAssignment], [false, true])
    func onlyPendingLinksCanBeNominated(_ change: LinkChange, _ implicit: Bool) throws {
        try proofHistory(change, pinnedHead: false, implicit: implicit)
    }

    @Test(arguments: [false, true])
    func staleObservationCanIdentifyAPendingLink(_ altered: Bool) throws {
        try recover("altered \(altered)", valid: !altered) { f in
            f.repository = observedLinks([22], pending: [])
            try admitWithProofs(&f, [22])
            let selection = try f.selection.id
            var other = f
            other.repository = observedLinks([22], pending: [23])
            let delayed = try other.prepare(.refresh(Refresh(selection: selection)))
            try f.refresh()
            guard case .recorded(let refused, _) = try f.environment.persist(delayed.decide()) else {
                throw DuskError.stale
            }
            try #require(refused.kind == .refused)
            let retained = try f.selection
            try #require(!retained.ready && retained.revision == 2)
            let request = Refresh(selection: selection, revision: 2, requirements: [nomination(23)])
            f.repository = observedLinks([22, 23], pending: [])
            try #require(f.submit(.refresh(request)).kind == .committed)
            let receipt = try f.records.revision
            try #require(f.submit(f.assignment()).kind == .committed)
            if altered { try changeRefresh(f, at: receipt) { $0.revision = 1 } }
        }
    }

    /// Exchange two adjacent decisions with their evidence and dependent rows.
    /// Preserve each request identity and keep the revision chain consecutive.
    private func exchange(_ f: AdmissionFixture, endingAt last: Int) throws {
        try f.portfolio.database.write { db in
            try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM receipts WHERE revision IN (?,?)",
                                        arguments: [last - 1, last])
            try #require(rows.count == 2)
            for table in ["receipts", "evidence", "retries", "assessments", "attempts"] {
                try db.execute(sql: "UPDATE \(table) SET revision = -revision WHERE revision IN (?,?)",
                               arguments: [last - 1, last])
                try db.execute(sql: "UPDATE \(table) SET revision = ? + revision WHERE revision IN (?,?)",
                               arguments: [2 * last - 1, 1 - last, -last])
            }
            try db.execute(sql: "UPDATE operations SET stopped=? WHERE stopped=?", arguments: [last - 1, last])
            for row in rows {
                let revision = 2 * last - 1 - (row["revision"] as Int)
                let caller: String = row["caller"]
                var input: Data = row["normalized"]
                if caller == OwnerID.dispatcher {
                    let event = try Wire.decode(DispatchRecord.self, from: input)
                    input = try Wire.encode(DispatchRecord(key: event.key, source: revision - 1,
                                                         time: event.time, kind: event.kind))
                } else {
                    try db.execute(sql: """
                        UPDATE evidence SET body=CAST(json_set(CAST(body AS TEXT),'$.sourceRevision',?) AS BLOB)
                        WHERE revision=?
                        """, arguments: [revision - 1, revision])
                }
                try db.execute(sql: """
                    UPDATE receipts SET normalized=?, reply=CAST(json_set(CAST(reply AS TEXT),'$.revision',?) AS BLOB)
                    WHERE revision=?
                    """, arguments: [input, revision, revision])
                try #require(db.changesCount == 1)
            }
        }
    }

    enum Ordering { case before, after, exchanged }

    @Test(arguments: [Ordering.before, .after, .exchanged], [false, true])
    func retryPermissionNeedsReadinessAtIssue(_ order: Ordering, _ pending: Bool) throws {
        try recover("\(order), pending \(pending)", valid: order != .exchanged) { f in
            let normal = observedLinks([22], pending: [])
            f.repository = normal
            let attempt = try f.ambiguousAttempt(requirements: [22])
            let permission = try Change.authorizeRetry(f.retry(attempt, until: 360))
            if order != .after { try #require(f.submit(permission).kind == .committed) }
            let id = try f.selection.id
            f.repository = pending ? observedLinks([22], pending: [23]) :
                RepositoryClient(register: normal.register, observe: { _, _, _, _ in throw DuskError.observation })
            let held = try f.submit(.refresh(Refresh(selection: id)))
            try #require(held.kind == (pending ? .committed : .refused))
            try #require(!f.selection.ready)
            if order == .after { try #require(f.submit(permission).kind == .refused) }
            f.repository = pending ? observedLinks([22, 23], pending: []) : normal
            let restore = try Refresh(selection: id, revision: pending ? f.selection.revision : nil,
                                      requirements: pending ? [nomination(23)] : nil)
            try #require(f.submit(.refresh(restore)).kind == .committed)
            if order == .after { try #require(f.submit(permission).kind == .committed) }
            try #require(f.plan().attempt.order.predecessor == attempt.id)
            if order == .exchanged { try exchange(f, endingAt: #require(held.revision)) }
        }
    }

    enum Intervention: CaseIterable { case pause, unrelated, stop, revoke, settings }

    @Test(arguments: [Ordering.before, .after, .exchanged], Intervention.allCases)
    func initiationRespectsTheEarlierRestriction(_ order: Ordering, _ change: Intervention) throws {
        let allowed = change == .unrelated
        try recover("\(order), \(change)", valid: allowed || order != .exchanged, offersWork: false) { f in
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let claim = try f.claim()
            func changeAuthority() throws {
                switch change {
                case .pause: try #require(f.submit(.pause).kind == .committed)
                case .unrelated: _ = try f.delegate([Candidate(item: "example/review#20", requirements: [])])
                case .stop: try #require(f.submit(.stop(StopOperation(operation: claim.operation))).kind == .committed)
                case .revoke: try #require(f.submit(.revoke(Revocation(grant: claim.order.permission))).kind == .committed)
                case .settings: try f.register()
                }
            }
            if order == .before { try changeAuthority() }
            let permitted = allowed || order != .before
            try #require(f.records.allowsHandoff(claim, at: 100) == permitted)
            if permitted {
                var sends = 0
                _ = try f.portfolio.initiate(claim, request: UUID(), now: { 100 }) { sends += 1 }
                try #require(sends == 1)
            }
            if order != .before { try changeAuthority() }
            if order == .exchanged { try exchange(f, endingAt: f.records.revision) }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func aDisputeBeforeInitiationBlocksTheSend(_ exchanged: Bool, _ writer: Bool) throws {
        try recover("exchanged \(exchanged), writer \(writer)", valid: !exchanged, offersWork: false) { f in
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let earlier = try f.exclude(f.claim())
            let next = try f.claim()
            _ = try f.portfolio.initiate(next, request: UUID(), now: { 100 }, send: {})
            let proof = try earlier.proof(writer ? .absent : .unknown, writer ? .present : .clear)
            let disputed = try f.portfolio.observe(earlier.id, AttemptObservation(proof: proof, prior: earlier),
                                                  request: UUID(), time: 101)
            try #require(!disputed.dispatch.provenUnsent(earlier.operation, before: next.id))
            if exchanged { try exchange(f, endingAt: disputed.revision) }
        }
    }

    enum Overlap { case repeated, assessed, premature }

    @Test(arguments: [Overlap.repeated, .assessed, .premature], [false, true])
    func aSupersededEditStillNeedsAssessment(_ overlap: Overlap, _ older: Bool) throws {
        try recover("\(overlap), older \(older)", valid: overlap != .premature) { f in
            let claim = try f.ambiguousAttempt()
            let permit = try f.retry(claim, until: 360)
            let original = try f.records
            let command = try Change.refresh(Refresh(selection: f.selection.id))
            let instruction = try Instruction(caller: OwnerID.current, request: UUID(), change: command)
            var reader = f
            if overlap != .repeated { reader.repository = AdmissionFixture.stub(body: "Temporary") }
            if !older { try f.refresh() }
            let findings = reader.repository.discover(instruction, in: original, portfolio: f.fixture.reference, at: 100)
            let input = Prepared(instruction: instruction, current: original, findings: findings,
                                 time: 100, newID: UUID(), operation: UUID())
            if older { try f.refresh() }
            switch try f.environment.persist(input.decide()) {
            case .recorded(let reply, _): try #require(reply.kind == .refused)
            case .recovered: throw DuskError.conflict
            case .stale:
                try #require(overlap == .repeated)
                try f.refresh()
            }
            if overlap != .repeated {
                try #require(f.task.needsAssessment(f.selection))
                if !older { f.repository = reader.repository }
                let assessment = try f.relay(.noImpact)
                try f.fixture.reference.retainTurn(assessment.record)
                try #require(f.submit(.recordAssessment(assessment)).kind == .committed)
            }
            try #require(f.submit(.authorizeRetry(permit)).kind == .committed)
            if overlap == .premature { try exchange(f, endingAt: f.records.revision) }
        }
    }

    @Test(arguments: [false, true])
    func replacementMustChangeTheEffectOrAgreement(_ unchanged: Bool) throws {
        try recover("unchanged \(unchanged)", valid: !unchanged) { f in
            try f.admit()
            let first = ScratchScope(run: UUID(), resource: UUID(), maximumBytes: 256)
            let other = ScratchScope(run: first.run, resource: UUID(), maximumBytes: 256)
            let grant = try f.explicitPermission(until: 125, scratch: first)
            try #require(f.controlled(.authorizeAssignment(grant), scope: first).kind == .committed)
            let prior = try #require(f.records.intents.first)
            f.time = 126
            let same = try Replacement(predecessor: prior.operation, permission: f.explicitPermission(until: 200, scratch: first))
            try #require(f.controlled(.replaceAssignment(same), scope: first).kind == .refused)
            let next = try Replacement(predecessor: prior.operation, permission: f.explicitPermission(until: 200, scratch: other))
            let reply = try f.controlled(.replaceAssignment(next), scope: other)
            try #require(reply.kind == .committed)
            guard unchanged else { return }
            let current = try #require(f.records.currentIntent(for: prior.scope.task))
            try f.portfolio.database.write { db in
                try db.execute(sql: "UPDATE receipts SET normalized=? WHERE revision=?",
                               arguments: [try Wire.encode(Change.replaceAssignment(same)), reply.revision])
                try #require(db.changesCount == 1)
                for table in ["outbox", "grants"] {
                    try db.execute(sql: """
                        UPDATE \(table) SET body=CAST(replace(CAST(body AS TEXT),?,?) AS BLOB)
                        WHERE instr(CAST(body AS TEXT),?) != 0
                        """, arguments: [other.resource.uuidString, first.resource.uuidString, other.resource.uuidString])
                    try #require(db.changesCount == 1)
                }
            }
            try #require(current.operation != prior.operation)
        }
    }
}

/// A listed blocker and an extra request can produce identical pending checks.
/// Keep the listing separate so the writer decides what belongs to each pull.
private func pendingRepository(
    listing: [Int], closed: Set<Int> = [], issueForEight: IssueDigest? = nil, unmerged: Requirement? = nil
) -> RepositoryClient {
    let base = AdmissionFixture.stub()
    return RepositoryClient(register: base.register, observe: { project, candidate, all, progress in
        let original = try base.observe(project, candidate, all, &progress)
        let pull = original.target
        let issue = pull.number == 8 ? issueForEight : original.issue
        let target = Target(repository: pull.repository, pullID: pull.pullID, number: pull.number,
                            base: pull.base, head: pull.head, checkout: pull.checkout,
                            issueID: issue?.id, state: pull.state)
        var read = ObservationProgress(repository: pull.repository, pullID: pull.pullID, number: pull.number)
        if let issue {
            read.record(issue)
            read.listingReadOrder = RepositoryClient.nextRead()
            for number in listing { read.blockers[pinned(number).issue] = "issue-\(number)" }
        }
        let requested = try candidate.requirements.map { try GitHubItem($0.issue).number }
        let numbers = requested + listing.filter { !requested.contains($0) }
        let checks = try numbers.map { number in
            let key = pinned(number).issue
            let id = "issue-\(number)"
            let done = closed.contains(number)
            read.dependencies[key] = .init(issueID: id, closed: done, readOrder: RepositoryClient.nextRead())
            if let term = unmerged, term.issue == key {
                guard done, candidate.requirements.contains(term), let pull = term.delivery else {
                    throw DuskError.invalidInput
                }
                let ref = Check.Delivery(item: pull, id: "pull-\(try GitHubItem(pull).number)", head: nil)
                read.dependencies[key]?.pullReadOrder = RepositoryClient.nextRead()
                read.dependencies[key]?.delivery = ref
                read.dependencies[key]?.observedHead = term.head
                read.dependencies[key]?.mergeFailure = .notMerged
                var check = Check.pendingDelivery(key, issueID: id, reason: "The expected linked delivery is unverified.")
                check.delivery = ref
                return check
            }
            return Check.pendingDelivery(key, issueID: id, reason: done
                ? "Closure alone does not verify delivery." : "Blocking issue is open.")
        }
        progress = read
        return ReviewObservation(target: target, created: original.created, issue: issue, prerequisites: checks)
    })
}

extension DispatchTransactions {
    private func savedEvidence(_ fixture: AdmissionFixture, for response: Reply) throws -> Evidence {
        let revision = try #require(response.revision)
        let data = try fixture.portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision=?", arguments: [revision])
        }
        return try JSONDecoder().decode(Evidence.self, from: #require(data))
    }

    private func selectAlias(_ fixture: AdmissionFixture, extra: Bool, paired: Bool = false) throws -> Reply {
        let terms = extra ? [Requirement(issue: pinned(23).issue, outcome: .mergedDelivery)] : []
        let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: terms)
        if paired {
            let grant = try fixture.delegate([AdmissionFixture.item, alias])
            return try fixture.submit(fixture.delegated(grant))
        }
        return try fixture.submit(.select(Choice(expected: fixture.expected, project: "review", candidate: alias)))
    }

    enum FirstListing { case never, withAlias, afterAssignment }

    @Test(arguments: [FirstListing.never, .withAlias, .afterAssignment])
    func rejectedAliasKeepsOnlyListedBlockers(_ first: FirstListing) throws {
        let listed = first == .withAlias
        try recover("\(first)", valid: true) { f in
            f.repository = linkedRepository()
            try f.admit()
            let original = try f.selection
            f.repository = pendingRepository(listing: listed ? [23] : [])
            let reply = try selectAlias(f, extra: true)
            try #require(reply.kind == .refused)
            let saved = try savedEvidence(f, for: reply)
            try #require(saved.observations.first?.prerequisites.first?.issueID == "issue-23")
            try #require(saved.nativeBlockers == nil && saved.holds[original.id.uuidString] == .identity)
            let current = try f.selection
            try #require(current.candidate == original.candidate && current.revision == 2)
            try #require(current.observation.prerequisites.map(\.requirement) == (listed ? [pinned(23).issue] : []))
            f.repository = linkedRepository(verified: listed ? [23] : [])
            if listed {
                let proof = Refresh(selection: current.id, revision: current.revision, requirements: [pinned(23)])
                try #require(f.submit(.refresh(proof)).kind == .committed)
            }
            try #require(f.submit(f.assignment()).kind == .committed)
            try #require(f.selection.ready)
            if first == .afterAssignment {
                f.repository = pendingRepository(listing: [23])
                try f.refresh()
                let later = try f.selection
                try #require(!later.ready && later.revision == 4)
                f.repository = linkedRepository(verified: [23])
                let proof = Refresh(selection: later.id, revision: later.revision, requirements: [pinned(23)])
                try #require(f.submit(.refresh(proof)).kind == .committed)
            }
        }
    }

    enum PeerListing { case extraOnly, blocker, backdated }

    @Test(arguments: [PeerListing.extraOnly, .blocker, .backdated])
    func sharedIssueKeepsItsOwnBlocker(_ mode: PeerListing) throws {
        let listed = mode != .extraOnly
        try recover("\(mode)", valid: mode != .backdated) { f in
            f.repository = linkedRepository()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let original = try f.selection
            let issue = try #require(original.observation.issue)
            let extra = Requirement(issue: pinned(23).issue, outcome: .mergedDelivery)
            f.repository = pendingRepository(listing: [])
            try f.select(Candidate(item: "example/review#8", requirements: [extra]))
            let other = try #require(f.records.selections.first { $0.target.number == 8 })
            try #require(other.target.issueID == nil)
            f.repository = pendingRepository(listing: listed ? [22] : [], issueForEight: issue)
            let reply = try f.submit(.refresh(Refresh(selection: other.id)))
            try #require(reply.kind == .refused)
            let saved = try savedEvidence(f, for: reply)
            try #require(saved.selection == other.id && saved.rechecked.contains(original.id))
            try #require(saved.observations.first?.issue == issue && saved.nativeBlockers == nil)
            try #require(saved.interruptedIssues == nil && saved.observations.first?.target.number == 8)
            let current = try f.records.selection(original.id)
            try #require(current.revision == (listed ? 2 : 1))
            try #require(current.observation.prerequisites.map(\.issueID) == (listed ? ["issue-22"] : []))
            guard listed else { return }
            f.repository = linkedRepository(verified: [22])
            let request = Refresh(selection: current.id, revision: current.revision, requirements: [pinned(22, pull: 9)])
            try #require(f.submit(.refresh(request)).kind == .committed)
            try #require(f.records.selection(original.id).ready)
            if mode == .backdated { try changeRefresh(f, at: f.records.revision) { $0.revision = original.revision } }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func pendingReasonPinsTheNominationRevision(_ closed: Bool, _ altered: Bool) throws {
        try recover("closed \(closed), altered \(altered)", valid: !altered) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            let open = try f.selection
            f.repository = pendingRepository(listing: [23], closed: closed ? [23] : [])
            try f.refresh()
            let current = try f.selection
            try #require(open.revision == 2 && current.revision == (closed ? 3 : 2))
            let earlier = try #require(open.observation.prerequisites.first)
            let later = try #require(current.observation.prerequisites.first)
            try #require(!earlier.verified && !later.verified && (earlier.evidence != later.evidence) == closed)
            f.repository = linkedRepository(verified: [23])
            let proof = Refresh(selection: current.id, revision: current.revision, requirements: [pinned(23)])
            try #require(f.submit(.refresh(proof)).kind == .committed)
            let revision = try f.records.revision
            try #require(f.submit(f.assignment()).kind == .committed)
            if altered { try changeRefresh(f, at: revision) { $0.revision = closed ? 2 : 3 } }
        }
    }

    enum AliasProof: CaseIterable { case preserved, repeated, lost, paired, pairedRepeat }

    @Test(arguments: AliasProof.allCases)
    func onlyAnAppliedAliasCanLoseProof(_ mode: AliasProof) throws {
        let conflict = mode != .lost
        let paired = mode == .paired || mode == .pairedRepeat
        let altered = mode == .repeated || mode == .pairedRepeat
        try recover("\(mode)", valid: !altered) { f in
            f.repository = linkedRepository()
            try f.admit()
            let id = try f.selection.id
            f.repository = pendingRepository(listing: [23, 24])
            try f.refresh()
            f.repository = linkedRepository(verified: [23], pending: [24])
            let proof = Refresh(selection: id, revision: 2, requirements: [pinned(23)])
            try #require(f.submit(.refresh(proof)).kind == .committed)
            let verified = try #require(f.selection.observation.prerequisites.first)
            try #require(verified.verified)
            let original = f.repository
            let pending = pendingRepository(listing: [23, 24], closed: conflict ? [23] : [])
            f.repository = RepositoryClient(register: original.register, observe: { project, candidate, all, read in
                let client = candidate.item == AdmissionFixture.item.item ? original : pending
                return try client.observe(project, candidate, all, &read)
            })
            let alias = try selectAlias(f, extra: conflict, paired: paired)
            try #require(alias.kind == (conflict ? .refused : .committed))
            let current = try f.selection
            try #require(current.revision == 4 && current.gap == (conflict ? .identity : nil))
            try #require((current.observation.prerequisites.first == verified) == conflict)
            let both = [pinned(24), pinned(23)]
            let repeated = Refresh(selection: id, revision: 4, requirements: both)
            if conflict { try #require(f.prepare(.refresh(repeated)).findings.rejection == .stale) }
            f.repository = linkedRepository(verified: [23, 24])
            let last = conflict ? Refresh(selection: id, revision: 4, requirements: [pinned(24)]) : repeated
            try #require(f.submit(.refresh(last)).kind == .committed)
            let revision = try f.records.revision
            try #require(f.submit(f.assignment()).kind == .committed)
            if altered { try changeRefresh(f, at: revision) { $0.requirements = both } }
        }
    }
}

extension DispatchTransactions {
    private func selectPeer(
        _ f: inout AdmissionFixture, requirements: [Int] = [23], assign: Bool = true
    ) throws -> UUID {
        f.repository = linkedRepository()
        try f.admit()
        if assign { try #require(f.submit(f.assignment()).kind == .committed) }
        let terms = requirements.map { Requirement(issue: pinned($0).issue, outcome: .mergedDelivery) }
        f.repository = pendingRepository(listing: [])
        try f.select(Candidate(item: "example/review#8", requirements: terms))
        let peer = try #require(f.records.selections.first { $0.target.number == 8 })
        try #require(peer.target.issueID == nil)
        return peer.id
    }

    enum PeerRead: CaseIterable {
        case complete, interrupted, stale, delayedInterruption, backdated, edited, newerProof
        var delayed: Bool { self == .stale || self == .delayedInterruption || self == .newerProof }
        var partial: Bool { self != .complete && self != .stale }
    }

    private func interrupt(
        _ issue: IssueDigest, listing: [Int], repository: Int64 = 99
    ) -> RepositoryClient {
        RepositoryClient(register: AdmissionFixture.stub().register, observe: { _, _, _, progress in
            var read = ObservationProgress(repository: repository, pullID: "pull-8", number: 8)
            read.record(issue)
            if !listing.isEmpty {
                read.listingReadOrder = RepositoryClient.nextRead()
                for n in listing { read.blockers[pinned(n).issue] = "issue-\(n)" }
            }
            progress = read
            throw DuskError.observation
        })
    }

    private func nominateListed(_ f: inout AdmissionFixture, _ numbers: [Int], edit: Bool = false) throws {
        let choice = try f.selection
        f.repository = linkedRepository(verified: numbers, edit: edit)
        let terms = numbers.map { pinned($0, pull: $0 - 12) }
        let proof = Refresh(selection: choice.id, revision: choice.revision, requirements: terms)
        try #require(f.submit(.refresh(proof)).kind == .committed)
        try #require(f.selection.ready)
    }

    @Test(arguments: PeerRead.allCases)
    func peerListingsSurviveAnInterruptedOrStaleRefresh(_ path: PeerRead) throws {
        let file: Fixture
        let original: Records
        do {
            var f = try AdmissionFixture.scripted()
            let peer = try selectPeer(&f)
            original = try f.records
            let choice = try f.selection
            let initial = try #require(choice.observation.issue)
            let issue = path == .edited ? IssueDigest(id: initial.id, number: initial.number,
                digest: IssueDigest.fingerprint(title: "Changed", body: "Terms")) : initial
            f.repository = path.partial ? interrupt(issue, listing: [22])
                                       : pendingRepository(listing: [22], issueForEight: issue)
            let input = try f.prepare(.refresh(Refresh(selection: peer)))
            try #require(input.findings.gap == (path.partial ? .observation : nil))
            if path == .newerProof {
                f.repository = pendingRepository(listing: [22])
                try f.refresh()
                try nominateListed(&f, [22])
            } else if path.delayed {
                _ = try f.delegate([AdmissionFixture.item])
            }
            guard case .recorded(let reply, _) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            try #require(reply.kind == .refused)
            let evidence = try savedEvidence(f, for: reply)
            try #require(evidence.selection == (path.delayed ? nil : peer))
            try #require(evidence.rechecked.contains(choice.id) == (path != .newerProof))
            if path.partial {
                try #require(evidence.observations.isEmpty && evidence.interruptedIssues?[choice.id] == nil)
                try #require(evidence.interruptedIssues?[peer]?.blockers == [pinned(22).issue: "issue-22"])
            } else {
                try #require(evidence.observations.first?.issue == issue && evidence.nativeBlockers == nil)
            }
            let current = try f.selection
            try #require(current.revision == (path == .newerProof ? 3 : 2))
            try #require(current.observation.prerequisites.map(\.issueID) == ["issue-22"])
            try #require(current.ready == (path == .newerProof))
            try #require(f.task.agreement == original.tasks.first?.agreement)
            if path != .newerProof {
                try #require(current.observation.prerequisites.first?.evidence == "Listed blocker needs delivery evidence.")
            }
            file = f.fixture
        }
        do {
            var f = try AdmissionFixture.scripted(file)
            try #require(f.gate().verified == (path == .newerProof))
            if path != .newerProof { try nominateListed(&f, [22], edit: path == .edited) }
            try #require(f.records.intents == original.intents)
            try #require(f.records.uses == original.uses)
            if path == .backdated { try changeRefresh(f, at: f.records.revision) { $0.revision = 1 } }
        }
        if path == .backdated {
            #expect(throws: DuskError.incompatible) { try Portfolio(file.reference) }
        } else {
            let f = try AdmissionFixture.scripted(file)
            try #require(f.records.intents == original.intents)
            try #require(f.records.uses == original.uses)
            #expect(try f.gate().verified == (path != .edited))
        }
    }

    enum UnrelatedRead: CaseIterable { case repository, object, number, beforeListing }

    @Test(arguments: UnrelatedRead.allCases)
    func aPeerNeedsTheSameIssueAndAnActualListing(_ mismatch: UnrelatedRead) throws {
        try recover("\(mismatch)", valid: mismatch != .repository) { f in
            let peer = try selectPeer(&f)
            let original = try f.selection
            let linked = try #require(original.observation.issue)
            let issue = IssueDigest(id: mismatch == .object ? "other" : linked.id,
                                    number: mismatch == .number ? 117 : linked.number, digest: linked.digest)
            f.repository = interrupt(issue, listing: mismatch == .beforeListing ? [] : [22],
                                     repository: mismatch == .repository ? 100 : 99)
            try #require(f.submit(.refresh(Refresh(selection: peer))).kind == .refused)
            try #require(f.selection == original)
            try #require(f.gate().verified)
        }
    }

    enum ListingVisits: CaseIterable { case separate, together, identical, tooMany, later, earlier, acrossAssignment }

    @Test(arguments: ListingVisits.allCases)
    func aSecondListingCanAddAnotherBlocker(_ visits: ListingVisits) throws {
        let later = visits == .later || visits == .earlier || visits == .acrossAssignment
        let repeated = visits == .identical || visits == .tooMany
        let inflated = visits == .tooMany || visits == .acrossAssignment
        try recover("\(visits)", valid: !inflated && visits != .earlier) { f in
            let peer = try selectPeer(&f, requirements: [22, 23], assign: !later)
            let issue = try #require(f.selection.observation.issue)
            let first = later ? [] : visits == .together ? [22, 23] : [22]
            let second = later || repeated ? [22] : [22, 23]
            for (index, listing) in [first, second].enumerated() {
                f.repository = pendingRepository(listing: listing, issueForEight: issue)
                let reply = try f.submit(.refresh(Refresh(selection: peer)))
                try #require(reply.kind == .refused)
                let saved = try savedEvidence(f, for: reply)
                try #require(saved.nativeBlockers == nil && saved.interruptedIssues == nil)
                try #require(saved.observations.first?.prerequisites.map(\.issueID) == ["issue-22", "issue-23"])
                try #require(f.selection.observation.prerequisites.map(\.requirement) == listing.map { pinned($0).issue })
                if later && index == 0 {
                    f.repository = linkedRepository()
                    try #require(f.submit(f.assignment()).kind == .committed)
                }
            }
            try #require(f.selection.revision == (visits == .separate ? 3 : 2))
            try nominateListed(&f, second)
            let revision = try f.records.revision
            if inflated {
                f.repository = pendingRepository(listing: [22])
                try f.refresh()
                try changeRefresh(f, at: revision) { $0.revision = 3 }
            } else if visits == .earlier {
                try changeRefresh(f, at: revision) { $0.revision = 1 }
            }
        }
    }

    @Test(arguments: [false, true], [false, true])
    func readingDetailsReplacesTheListingPlaceholder(_ repeatRead: Bool, _ altered: Bool) throws {
        try recover("repeat \(repeatRead), altered \(altered)", valid: !altered) { f in
            let peer = try selectPeer(&f)
            let issue = try #require(f.selection.observation.issue)
            f.repository = pendingRepository(listing: [22], issueForEight: issue)
            try #require(f.submit(.refresh(Refresh(selection: peer))).kind == .refused)
            let listed = try f.selection
            try #require(listed.revision == 2)
            try #require(listed.observation.prerequisites.first?.evidence == "Listed blocker needs delivery evidence.")
            f.repository = pendingRepository(listing: [22])
            try f.refresh()
            if repeatRead { try f.refresh() }
            let detailed = try f.selection
            try #require(detailed.revision == 3)
            try #require(detailed.observation.prerequisites.first?.evidence == "Blocking issue is open.")
            try nominateListed(&f, [22])
            if altered { try changeRefresh(f, at: f.records.revision) { $0.revision = listed.revision } }
        }
    }

    enum AliasOrder { case interrupted, restored, lost }

    @Test(arguments: [
        (AliasOrder.interrupted, Amendment.accepted), (.interrupted, .repeated),
        (.restored, .accepted), (.restored, .repeated), (.restored, .stale),
        (.lost, .accepted), (.lost, .stale)
    ])
    func theLastApplicableAliasDeterminesProof(_ order: AliasOrder, _ amendment: Amendment) throws {
        try recover("\(order), \(amendment)", valid: amendment == .accepted) { f in
            f.repository = linkedRepository()
            try f.admit()
            let id = try f.selection.id
            f.repository = pendingRepository(listing: [23, 24])
            try f.refresh()
            let proved = linkedRepository(verified: [23], pending: [24])
            f.repository = proved
            let first = Refresh(selection: id, revision: 2, requirements: [pinned(23)])
            try #require(f.submit(.refresh(first)).kind == .committed)
            let checked = try f.selection
            let extra = Requirement(issue: pinned(23).issue, outcome: .mergedDelivery)
            let alias = Candidate(item: "https://github.com/example/review/pull/7",
                                  requirements: order == .interrupted ? [extra] : [])
            let grant = try f.delegate([alias, AdmissionFixture.item])
            let pending = pendingRepository(listing: [23, 24])
            f.repository = RepositoryClient(register: proved.register, observe: { project, candidate, all, read in
                let second = candidate.item == AdmissionFixture.item.item
                if second && order == .interrupted {
                    var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                    if let linked = checked.observation.issue { partial.record(linked) }
                    read = partial
                    throw DuskError.observation
                }
                let verified = order == .lost ? !second : second
                let client = verified ? proved : pending
                return try client.observe(project, candidate, all, &read)
            })
            let refused = try f.submit(f.delegated(grant))
            try #require(refused.kind == .refused)
            let saved = try savedEvidence(f, for: refused)
            try #require(saved.observations.count == (order == .interrupted ? 1 : 2))
            try #require((saved.interruptedIssues?[id] != nil) == (order == .interrupted))
            let held = try f.selection
            try #require(held.gap != nil && held.revision == checked.revision + (order == .lost ? 1 : 2))
            try #require(held.observation.prerequisites.first?.verified == (order != .lost))
            let both = [pinned(24), pinned(23)]
            let single = [pinned(24)]
            let request = Refresh(selection: id, revision: held.revision, requirements: order == .lost ? both : single)
            if order != .lost {
                let repeated = Refresh(selection: id, revision: held.revision, requirements: both)
                try #require(f.prepare(.refresh(repeated)).findings.rejection == .stale)
            }
            f.repository = linkedRepository(verified: [23, 24])
            try #require(f.submit(.refresh(request)).kind == .committed)
            let revision = try f.records.revision
            try #require(f.submit(f.assignment()).kind == .committed)
            if amendment != .accepted {
                try changeRefresh(f, at: revision) {
                    if amendment == .stale { $0.revision = held.revision - 1 }
                    else { $0.requirements = both }
                }
            }
        }
    }
}

extension DispatchTransactions {
    /// A rejected opening must leave the original receipts intact. A valid one
    /// must still offer the same assignment without consuming another grant.
    private func checkReceiptOrder(
        _ label: String, valid: Bool, prepare: (inout AdmissionFixture) throws -> Void
    ) throws {
        let file: Fixture
        let written: Records
        do {
            var f = try AdmissionFixture.scripted()
            try prepare(&f)
            written = try f.records
            try #require(written.intents.count == 1 && written.uses.count == 2)
            file = f.fixture
        }
        if !valid {
            let before = try Data(contentsOf: file.file)
            #expect(throws: DuskError.incompatible, "\(label)") { try Portfolio(file.reference) }
            #expect(try Data(contentsOf: file.file) == before)
            return
        }
        let reopened = try AdmissionFixture.scripted(file)
        let facts = try reopened.records
        #expect(facts.intents == written.intents && facts.uses == written.uses)
        #expect(facts.selections == written.selections)
        #expect(try reopened.gate().verified)
        #expect(try facts.nextClaim(at: reopened.time, id: UUID(), capacity: 1, supports: { _ in true }) != nil)
    }

    /// Move both ends of the last nomination forward together. Otherwise
    /// the final revision alone could reject it, even with the wrong history.
    private func inflateLastNomination(_ f: AdmissionFixture) throws {
        let current = try f.selection
        try changeRefresh(f, at: f.records.revision) { request in
            try #require(request.revision == current.revision - 1)
            request.revision = current.revision
        }
        try f.portfolio.database.write { db in
            try db.execute(sql: """
                UPDATE selections SET body=CAST(json_set(CAST(body AS TEXT),'$.revision',?) AS BLOB) WHERE id=?
                """, arguments: [current.revision + 1, current.id.uuidString])
            try #require(db.changesCount == 1)
        }
    }

    enum ConfirmationPath: CaseIterable { case repeated, late, together, separate, inflated }

    @Test(arguments: ConfirmationPath.allCases)
    func confirmingAListingCountsEachBlockerOnce(_ path: ConfirmationPath) throws {
        try checkReceiptOrder("\(path)", valid: path != .inflated) { f in
            let peer = try selectPeer(&f, requirements: [22])
            let choice = try f.selection
            let issue = try #require(choice.observation.issue)
            let first = path == .late || path == .together ? [] : [22]
            let confirmed = path == .separate || path == .together ? [22, 23] : [22]
            f.repository = pendingRepository(listing: first, issueForEight: issue)
            let refresh = Change.refresh(Refresh(selection: peer))
            let initial = try f.submit(refresh)
            try #require(initial.kind == .refused)
            let saved = try savedEvidence(f, for: initial)
            try #require(saved.nativeBlockers == nil && saved.rechecked.contains(choice.id))
            try #require(saved.observations.first?.prerequisites.map(\.issueID) == ["issue-22"])
            try #require(f.selection.revision == (first.isEmpty ? 1 : 2))
            try #require(f.selection.observation.prerequisites.map(\.requirement) == first.map { pinned($0).issue })

            f.repository = interrupt(issue, listing: confirmed)
            let next = try f.submit(refresh)
            try #require(next.kind == .refused)
            let partial = try savedEvidence(f, for: next)
            let keys = confirmed.map { pinned($0).issue }
            try #require(partial.interruptedIssues?[peer]?.blockers.keys.sorted() == keys)
            let held = try f.selection
            try #require(held.observation.prerequisites.map(\.requirement) == keys)
            try #require(held.revision == (path == .separate ? 3 : 2))
            try nominateListed(&f, confirmed)
            if path == .inflated { try inflateLastNomination(f) }
        }
    }

    // A second pull carries only 22. The issue link changes on refresh,
    // so the original selection refuses the read but its peer keeps the list.
    private func narrowPeer(_ issue: IssueDigest, listing: [Int]) -> RepositoryClient {
        let base = pendingRepository(listing: listing)
        return RepositoryClient(register: base.register, observe: { project, candidate, all, progress in
            let value = try base.observe(project, candidate, all, &progress)
            let pull = value.target
            let target = Target(repository: pull.repository, pullID: pull.pullID, number: pull.number,
                                base: pull.base, head: pull.head, checkout: pull.checkout,
                                issueID: issue.id, state: pull.state)
            progress?.issue = issue
            return ReviewObservation(target: target, created: value.created, issue: issue, prerequisites: value.prerequisites)
        })
    }

    enum ListingOverlap: CaseIterable { case allAtOnce, narrowLast, inflated, disjoint, compressed }

    @Test(arguments: ListingOverlap.allCases)
    func overlappingVisitsNeedDistinctAcquisitions(_ path: ListingOverlap) throws {
        let wideTerms = path == .disjoint || path == .compressed ? [23, 24] : [22, 23, 24]
        try checkReceiptOrder("\(path)", valid: path != .inflated && path != .compressed) { f in
            let wide = try selectPeer(&f, requirements: wideTerms)
            let issue = try #require(f.selection.observation.issue)
            let only = Requirement(issue: pinned(22).issue, outcome: .mergedDelivery)
            try f.select(Candidate(item: "example/review#9", requirements: [only]))
            let narrow = try #require(f.records.selections.first { $0.target.number == 9 })
            let first = path == .allAtOnce ? [22, 23, 24] : [23, 24]
            let final = path == .allAtOnce ? first : first + [22]
            for (position, peer) in [wide, narrow.id, narrow.id].enumerated() {
                f.repository = position == 0 ? pendingRepository(listing: first, issueForEight: issue)
                                             : narrowPeer(issue, listing: [22])
                let reply = try f.submit(.refresh(Refresh(selection: peer)))
                try #require(reply.kind == .refused)
                let saved = try savedEvidence(f, for: reply)
                let carried = position == 0 ? wideTerms : [22]
                try #require(saved.nativeBlockers == nil && saved.observations.first?.issue == issue)
                try #require(saved.observations.first?.prerequisites.map(\.requirement) == carried.map { pinned($0).issue })
                let retained = position == 0 ? first : final
                try #require(f.selection.observation.prerequisites.map(\.requirement) == retained.map { pinned($0).issue })
                try #require(f.selection.revision == (position == 0 || path == .allAtOnce ? 2 : 3))
            }
            try nominateListed(&f, final)
            if path == .inflated { try inflateLastNomination(f) }
            if path == .compressed { try changeRefresh(f, at: f.records.revision) { $0.revision = 2 } }
        }
    }

    enum AliasListing: CaseIterable { case never, beforeAssignment, afterAssignment, assignedFirst, backdated }

    @Test(arguments: AliasListing.allCases)
    func aStaleAliasKeepsTheHoldWithoutAddingItsTerms(_ path: AliasListing) throws {
        try checkReceiptOrder("\(path)", valid: path != .backdated) { f in
            f.repository = linkedRepository()
            try f.admit()
            if path == .assignedFirst { try #require(f.submit(f.assignment()).kind == .committed) }
            let original = try f.selection
            let term = Requirement(issue: pinned(23).issue, outcome: .mergedDelivery)
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [term])
            let listed = path == .beforeAssignment
            f.repository = pendingRepository(listing: listed ? [23] : [])
            let request = try Choice(expected: f.expected, project: "review", candidate: alias)
            let old = try f.prepare(.select(request))
            _ = try f.delegate([AdmissionFixture.item])
            guard case .recorded(let refused, _) = try f.environment.persist(old.decide()) else {
                throw DuskError.stale
            }
            try #require(refused.kind == .refused)
            let saved = try savedEvidence(f, for: refused)
            try #require(saved.nativeBlockers == nil && saved.selection == nil)
            try #require(saved.holds[original.id.uuidString] == .identity)
            try #require(saved.observations.first?.prerequisites.map(\.requirement) == [term.issue])
            let held = try f.selection
            try #require(held.gap == .identity && held.revision == 2)
            try #require(held.observation.prerequisites.map(\.requirement) == (listed ? [term.issue] : []))
            let proof = Refresh(selection: held.id, revision: 2, requirements: [pinned(23)])
            f.repository = linkedRepository(verified: listed ? [23] : [])
            if listed {
                try #require(f.submit(.refresh(proof)).kind == .committed)
            } else {
                try #require(f.prepare(.refresh(proof)).findings.rejection == .stale)
            }
            if path == .assignedFirst { try f.refresh() }
            else { try #require(f.submit(f.assignment()).kind == .committed) }
            let cleared = try f.selection
            try #require(cleared.ready && cleared.revision == 3)
            if !listed && path != .never {
                let authorized = try f.records
                f.repository = pendingRepository(listing: [23])
                try f.refresh()
                let pending = try f.selection
                try #require(pending.revision == 4 && !pending.ready)
                try nominateListed(&f, [23])
                let current = try f.records
                try #require(current.intents == authorized.intents && current.uses == authorized.uses)
                if path == .backdated { try changeRefresh(f, at: f.records.revision) { $0.revision = 2 } }
            }
        }
    }

    /// Discovery reads both aliases from the same snapshot. The second read
    /// must still cover the checks the first one installed.
    private func visitAliases(
        _ f: inout AdmissionFixture, first: RepositoryClient, second: RepositoryClient, masks: [UInt32?]? = nil
    ) throws -> Evidence {
        let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
        let grant = try f.delegate([alias, AdmissionFixture.item])
        f.repository = RepositoryClient(register: first.register, observe: { project, candidate, all, progress in
            let client = candidate.item == alias.item ? first : second
            return try client.observe(project, candidate, all, &progress)
        })
        let reply = try f.submit(f.delegated(grant))
        try #require(reply.kind == .refused)
        let saved = try savedEvidence(f, for: reply)
        try #require(saved.observations.count == 2 && saved.nativeBlockers == masks)
        return saved
    }

    @Test(arguments: [
        (false, Amendment.accepted), (false, .stale), (true, .accepted), (true, .repeated), (true, .stale)
    ])
    func proofRestorationRequiresTheEntireSelection(_ coversAddition: Bool, _ amendment: Amendment) throws {
        try checkReceiptOrder("\(coversAddition), \(amendment)", valid: amendment == .accepted) { f in
            f.repository = linkedRepository()
            try f.admit()
            let id = try f.selection.id
            f.repository = pendingRepository(listing: [23, 24])
            try f.refresh()
            f.repository = linkedRepository(verified: [23], pending: [24])
            let proof = Refresh(selection: id, revision: 2, requirements: [pinned(23)])
            try #require(f.submit(.refresh(proof)).kind == .committed)
            let checked = try f.selection
            let all = [23, 24, 25]
            let second = linkedRepository(verified: [23], pending: coversAddition ? [24, 25] : [24])
            let saved = try visitAliases(&f, first: pendingRepository(listing: all), second: second)
            let keys = all.map { pinned($0).issue }
            try #require(saved.observations[0].prerequisites.map(\.requirement) == keys)
            try #require(saved.observations[1].prerequisites.map(\.requirement) == (coversAddition ? keys : Array(keys.prefix(2))))
            try #require(saved.observations[1].prerequisites[0].verified)
            let held = try f.selection
            try #require(held.gap == .observation && held.revision == checked.revision + 2)
            try #require(held.observation.prerequisites.map(\.requirement) == keys)
            try #require(held.observation.prerequisites.map(\.verified) == [coversAddition, false, false])
            try #require(held.observation.prerequisites.first?.delivery == checked.observation.prerequisites.first?.delivery)
            f.repository = linkedRepository(verified: all)
            let terms = all.map { pinned($0) }
            let full = Refresh(selection: id, revision: held.revision, requirements: terms)
            let request = Refresh(selection: id, revision: held.revision,
                                  requirements: coversAddition ? Array(terms.dropFirst()) : terms)
            if coversAddition { try #require(f.prepare(.refresh(full)).findings.rejection == .stale) }
            try #require(f.submit(.refresh(request)).kind == .committed)
            let at = try f.records.revision
            try #require(f.submit(f.assignment()).kind == .committed)
            if amendment != .accepted {
                try changeRefresh(f, at: at) {
                    if amendment == .repeated { $0.requirements = terms }
                    else { $0.revision = held.revision - 1 }
                }
            }
        }
    }

    enum PendingVisit: CaseIterable { case unchanged, closedTwice, reopened, addedAndReopened }

    @Test(arguments: PendingVisit.allCases, [false, true])
    func eachAliasComparesItsPendingReasonWithThePreviousRead(_ path: PendingVisit, _ altered: Bool) throws {
        try checkReceiptOrder("\(path), \(altered)", valid: !altered) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            let original = try f.selection
            let both = path == .addedAndReopened
            let numbers = both ? [23, 24] : [23]
            let first = pendingRepository(listing: numbers, closed: path == .unchanged ? [] : [23])
            let second = pendingRepository(listing: numbers, closed: path == .closedTwice ? [23] : [])
            let saved = try visitAliases(&f, first: first, second: second)
            let values = saved.observations.compactMap { $0.prerequisites.first?.evidence }
            let changed = path == .reopened || both
            try #require(values.count == 2 && (values.first != values.last) == changed)
            let current = try f.selection
            try #require(current.observation.prerequisites.map(\.requirement) == numbers.map { pinned($0).issue })
            try #require(current.observation.prerequisites.first?.evidence == values.last)
            try #require((current.gap != nil) == changed)
            let advances = changed ? 2 : path == .closedTwice ? 1 : 0
            try #require(original.revision == 2 && current.revision == 2 + advances)
            try nominateListed(&f, numbers)
            let at = try f.records.revision
            try #require(f.submit(f.assignment()).kind == .committed)
            if altered {
                let wrong = path == .unchanged ? 3 : current.revision - 1
                try changeRefresh(f, at: at) { $0.revision = wrong }
            }
        }
    }
}

extension DispatchTransactions {
    private func interruptRefresh(_ f: inout AdmissionFixture, listing: [Int] = []) throws {
        let choice = try f.selection
        let issue = try #require(choice.observation.issue)
        f.repository = RepositoryClient(register: AdmissionFixture.stub().register, observe: { _, _, _, progress in
            var read = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            read.record(issue)
            if listing.isEmpty {
                read.listingFailed = true
            } else {
                read.listingReadOrder = RepositoryClient.nextRead()
                for n in listing { read.blockers[pinned(n).issue] = "issue-\(n)" }
            }
            progress = read
            throw DuskError.observation
        })
        let reply = try f.submit(.refresh(Refresh(selection: choice.id)))
        try #require(reply.kind == .refused)
        let saved = try savedEvidence(f, for: reply)
        try #require(saved.selection == choice.id && saved.gap == .observation)
        try #require(f.selection.gap == .observation)
    }

    enum ListingFailure: CaseIterable { case neither, first, second }

    @Test(arguments: ListingFailure.allCases)
    func aRepeatedHoldCountsOnlyNewBlockers(_ failure: ListingFailure) throws {
        try checkAdmissionHistory("\(failure)") { f in
            f.repository = linkedRepository()
            try f.admit()
            try interruptRefresh(&f, listing: failure == .first ? [22] : [])
            try #require(f.selection.revision == 2)
            try interruptRefresh(&f, listing: failure == .neither ? [] : [22])
            let current = try f.selection
            try #require(current.revision == (failure == .second ? 3 : 2))
            let installed = current.observation.prerequisites.compactMap(\.issueID)
            try #require(installed == (failure == .neither ? [] : ["issue-22"]))
        }
    }

    @Test(arguments: [false, true])
    func directAliasesCannotClearAReverseLinkHold(_ byIssue: Bool) throws {
        try checkAdmissionHistory("issue designation \(byIssue)") { f in
            let linked = linkedRepository()
            if byIssue {
                try f.register()
                f.repository = RepositoryClient(register: linked.register, observe: { project, _, all, read in
                    let value = try linked.observe(project, AdmissionFixture.item, all, &read)
                    read?.reverseIssue = ("issue-17", 17)
                    read?.reverseReadOrder = RepositoryClient.nextRead()
                    read?.resolvedPull = ("pull-7", 7)
                    return value
                })
                try f.select(Candidate(item: "example/review#17", requirements: []))
                try #require(f.submit(.admit(f.allowAdmission())).kind == .committed)
            } else {
                f.repository = linked
                try f.admit()
            }
            try #require(f.selection.reverseIssueNumber == (byIssue ? 17 : nil))
            try interruptRefresh(&f)
            try #require(f.selection.revision == 2)
            let visits = try visitAliases(&f, first: pendingRepository(listing: [23]),
                                         second: pendingRepository(listing: []), masks: [1, 0])
            try #require(visits.observations.map { $0.prerequisites.count } == [1, 0])
            let current = try f.selection
            try #require(current.gap == .observation && current.revision == (byIssue ? 3 : 4))
            try #require(current.observation.prerequisites.map(\.requirement) == [pinned(23).issue])
        }
    }

    @Test(arguments: [false, true])
    func clearedThenRestoredHoldNeedsBothVisits(_ backdated: Bool) throws {
        try checkAdmissionHistory("backdated \(backdated)", valid: !backdated) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            try interruptRefresh(&f)
            try #require(f.selection.revision == 3)
            let visits = try visitAliases(&f, first: pendingRepository(listing: [23]),
                                         second: pendingRepository(listing: [23], closed: [23]))
            let reasons = visits.observations.compactMap { $0.prerequisites.first?.evidence }
            try #require(reasons == ["Blocking issue is open.", "Closure alone does not verify delivery."])
            let current = try f.selection
            try #require(current.gap == .observation && current.revision == 5)
            try nominateListed(&f, [23])
            if backdated { try changeRefresh(f, at: f.records.revision) { $0.revision = 4 } }
        }
    }
}

extension DispatchTransactions {
    private func peerRequirement(_ issue: IssueDigest?, typed: Bool) -> RepositoryClient {
        let base = pendingRepository(listing: issue == nil ? [] : [22], issueForEight: issue)
        return RepositoryClient(register: base.register, observe: { project, candidate, all, progress in
            var value = try base.observe(project, candidate, all, &progress)
            if !typed {
                progress?.dependencies = [:]
                let key = pinned(22).issue
                value.prerequisites = [Check(
                    requirement: key, result: "Deliver patch", verified: false,
                    evidence: "Independent result unverified. A merge cannot establish this result.",
                    next: "Keep this selection pending until independent evidence can be verified.",
                    issueID: progress?.blockers[key])]
            }
            return value
        })
    }

    enum PeerRetry: CaseIterable { case before, blocked, exchanged, typed }

    @Test(arguments: PeerRetry.allCases)
    func retryChecksTheFirstDefiniteListing(_ order: PeerRetry) throws {
        let file: Fixture
        let written: Records
        do {
            var f = try AdmissionFixture.scripted()
            f.repository = linkedRepository()
            let attempt = try f.ambiguousAttempt()
            let issue = try #require(f.selection.observation.issue)
            let typed = order == .typed
            let term = typed ? Requirement(issue: pinned(22).issue, outcome: .mergedDelivery)
                : Requirement(issue: pinned(22).issue, result: "Deliver patch")
            f.repository = peerRequirement(nil, typed: typed)
            try f.select(Candidate(item: "example/review#8", requirements: [term]))
            let peer = try #require(f.records.selections.last)
            let permission = try Change.authorizeRetry(f.retry(attempt, until: 360))
            if order != .blocked { try #require(f.submit(permission).kind == .committed) }
            f.repository = peerRequirement(issue, typed: typed)
            let refresh = Change.refresh(Refresh(selection: peer.id))
            let first = try f.submit(refresh)
            let evidence = try savedEvidence(f, for: first)
            try #require(first.kind == .refused && evidence.nativeBlockers == nil)
            try #require(evidence.observations.first?.prerequisites.first?.issueID == "issue-22")
            try #require(f.selection.observation.prerequisites.first?.issueID == "issue-22")
            if order == .blocked { try #require(f.submit(permission).kind == .refused) }
            try #require(f.submit(refresh).kind == .refused)
            try nominateListed(&f, [22])
            if order == .blocked { try #require(f.submit(permission).kind == .committed) }
            try #require(f.plan().attempt.order.predecessor == attempt.id)
            written = try f.records
            if order == .exchanged || typed { try exchange(f, endingAt: #require(first.revision)) }
            file = f.fixture
        }
        if order == .exchanged {
            try requireIncompatible(file.reference, file: file.file, label: "\(order)")
        } else {
            let reopened = try AdmissionFixture.scripted(file)
            let facts = try reopened.records
            #expect(facts.uses == written.uses && facts.dispatch.attempts == written.dispatch.attempts)
            #expect(try reopened.plan().attempt.order.predecessor == written.dispatch.attempts.first?.id)
        }
    }

    private func unmergedNomination() -> RepositoryClient {
        let base = pendingRepository(listing: [23], closed: [23])
        return RepositoryClient(register: base.register, observe: { project, candidate, all, progress in
            var value = try base.observe(project, candidate, all, &progress)
            let term = try #require(candidate.requirements.first)
            let item = try #require(term.delivery)
            let reference = Check.Delivery(item: item, id: "pull-8", head: nil)
            progress?.dependencies[term.issue]?.delivery = reference
            progress?.dependencies[term.issue]?.pullReadOrder = RepositoryClient.nextRead()
            progress?.dependencies[term.issue]?.observedHead = AdmissionFixture.head
            progress?.dependencies[term.issue]?.rejectedHead = term.head
            progress?.dependencies[term.issue]?.mergeFailure = .notMerged
            var pending = Check.pendingDelivery(term.issue, issueID: "issue-23",
                                                reason: "The expected linked delivery is unverified.")
            pending.delivery = reference
            value.prerequisites = [pending]
            return value
        })
    }

    enum NominationIdentity: CaseIterable { case same, correctedHead, unidentified, switched, renumbered }

    @Test(arguments: NominationIdentity.allCases)
    func aRefusedNominationCanPinTheDeliveryWithoutPinningItsHead(_ path: NominationIdentity) throws {
        let altered = path == .switched || path == .renumbered
        try checkAdmissionHistory("\(path)", valid: !altered) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            let original = try f.selection
            let identified = path != .unidentified
            if identified { f.repository = unmergedNomination() }
            var term = pinned(23, pull: identified ? 8 : 9)
            if path == .correctedHead { term.head = AdmissionFixture.tree }
            let first = Refresh(selection: original.id, revision: original.revision, requirements: [term])
            let reply = try f.submit(.refresh(first))
            try #require(reply.kind == .refused)
            let held = try f.selection
            let pin = held.observation.prerequisites.first?.delivery
            try #require(held.gap == .held && pin?.id == (identified ? "pull-8" : nil) && pin?.head == nil)
            if identified {
                let other = Refresh(selection: held.id, revision: held.revision, requirements: [pinned(23, pull: 9)])
                try #require(f.prepare(.refresh(other)).findings.rejection == .stale)
            }
            let proof = Refresh(selection: held.id, revision: held.revision, requirements: [pinned(23, pull: 8)])
            f.repository = linkedRepository(verified: [23])
            try #require(f.submit(.refresh(proof)).kind == .committed)
            try #require(f.selection.ready)
            if altered {
                let at = try #require(reply.revision)
                if path == .switched {
                    try changeRefresh(f, at: at) { $0.requirements = [pinned(23, pull: 9)] }
                }
                let item = path == .switched ? "example/review#9" : "example/review#8"
                try f.portfolio.database.write { db in
                    try db.execute(sql: """
                        UPDATE evidence SET body=CAST(json_set(CAST(body AS TEXT),
                            '$.observations[0].prerequisites[0].delivery.item', ?,
                            '$.observations[0].prerequisites[0].delivery.id', 'pull-9') AS BLOB)
                        WHERE revision=? AND
                            json_extract(CAST(body AS TEXT),'$.observations[0].prerequisites[0].delivery.id')='pull-8'
                        """, arguments: [item, at])
                    try #require(db.changesCount == 1)
                }
            }
        }
    }
}

extension DispatchTransactions {
    @Test(arguments: [false, true])
    func expiryCanReduceASelectionWithoutAnInterveningRevision(_ expired: Bool) throws {
        try checkAdmissionHistory("expired at commit \(expired)") { f in
            let linked = linkedRepository()
            f.repository = linked
            try f.admit()
            let first = try f.selection
            let issue = try #require(first.observation.issue)
            let peer = Candidate(item: "example/review#10", requirements: [])
            f.time = 108
            try f.select(peer)
            let second = try #require(f.records.selections.last)
            let request = Change.refresh(Refresh(selection: first.id))
            let unavailable = RepositoryClient(register: linked.register, observe: { _, _, _, _ in
                throw DuskError.observation
            })
            f.time = 120
            f.repository = unavailable
            try #require(f.submit(request).kind == .refused)
            try #require(f.selection.revision == 2)
            f.time = 124
            let grant = try f.delegate([AdmissionFixture.item, peer], until: 126)
            f.time = 125
            f.repository = RepositoryClient(register: linked.register, observe: { project, item, all, progress in
                if item.item == peer.item {
                    var read = ObservationProgress(repository: 99, pullID: "pull-10", number: 10)
                    read.record(issue)
                    read.listingReadOrder = RepositoryClient.nextRead()
                    read.blockers[pinned(23).issue] = "issue-23"
                    progress = read
                    throw DuskError.observation
                }
                return try linked.observe(project, item, all, &progress)
            })
            let input = try f.prepare(f.delegated(grant))
            if expired { f.time = 126 }
            guard case .recorded(let refused, let committed) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && saved.sourceRevision == committed.revision - 1)
            try #require(refused.message == (expired ? DuskError.authority : .observation).rawValue)
            try #require(saved.observations.map(\.target) == [first.target])
            for id in [first.id, second.id] {
                try #require(saved.interruptedIssues?[id]?.blockers[pinned(23).issue] == "issue-23")
            }
            try #require(committed.selections.map(\.gap) == [.observation, .observation])
            try #require(committed.selections.map(\.revision) == [expired ? 3 : 4, 2])
            f.time = 130
            f.repository = unavailable
            try #require(f.submit(request).kind == .refused)
            let final = try f.records
            try #require(final.selections.map(\.revision) == [expired ? 3 : 4, 2])
            try #require(final.uses == input.current.uses)
        }
    }

    @Test func aLaterPeerCanRestrictAConfirmedResumeRead() throws {
        try checkAdmissionHistory("conflicting native blocker identities") { f in
            f.repository = pendingRepository(listing: [22])
            try f.register()
            try f.select()
            let first = try f.selection
            let issue = try #require(first.observation.issue)
            f.repository = pendingRepository(listing: [])
            try f.select(Candidate(item: "example/review#8", requirements: []))
            try #require(f.submit(.pause).kind == .committed)
            let reads = pendingRepository(listing: [22], issueForEight: issue)
            f.repository = RepositoryClient(register: reads.register, observe: { project, item, all, progress in
                var value = try reads.observe(project, item, all, &progress)
                if value.target.number == 8 {
                    let key = pinned(22).issue
                    progress?.blockers[key] = "different-22"
                    progress?.dependencies[key] = .init(issueID: "different-22", closed: false)
                    value.prerequisites[0].issueID = "different-22"
                }
                return value
            })
            let reply = try f.submit(.resume(f.expected))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .committed && saved.observations.count == 2)
            try #require(saved.confirmations?[first.id]?.fetchStarted != nil)
            try #require(saved.holds[first.id.uuidString] == .identity)
        }
    }
}

extension DispatchTransactions {
    enum PendingAtFetch: CaseIterable { case changedReason, disputedProof, stalePin, limit }

    @Test(arguments: PendingAtFetch.allCases, [false, true])
    func evenAnInterruptedAmendmentRequiresAnEligibleBlocker(_ path: PendingAtFetch, _ altered: Bool) throws {
        try checkAdmissionHistory("\(path), altered \(altered)", valid: !altered) { f in
            f.repository = linkedRepository()
            try f.admit()
            let initial = try f.selection
            let numbers = path == .limit ? Array(22..<(22 + Requirement.limit)) : [23, 24]
            f.repository = pendingRepository(listing: numbers)
            try f.refresh()
            var term = pinned(23)
            switch path {
            case .changedReason:
                f.repository = pendingRepository(listing: numbers, closed: [23])
                try f.refresh()
                try #require(f.selection.revision == 3)
            case .disputedProof:
                let proof = linkedRepository(verified: [23], pending: [24])
                f.repository = proof
                let verify = Refresh(selection: initial.id, revision: 2, requirements: [term])
                try #require(f.submit(.refresh(verify)).kind == .committed)
                _ = try visitAliases(&f, first: pendingRepository(listing: numbers), second: proof)
                let held = try f.selection
                try #require(held.gap != nil && held.observation.prerequisites[0].verified)
                term = pinned(24)
            case .stalePin:
                f.repository = linkedRepository(verified: [23], pending: [24])
                let delayed = try f.prepare(.refresh(Refresh(selection: initial.id, revision: 2, requirements: [term])))
                try #require(f.submit(.revoke(Revocation(grant: UUID()))).kind == .refused)
                guard case .recorded(let reply, _) = try f.environment.persist(delayed.decide()) else {
                    throw DuskError.stale
                }
                try #require(reply.kind == .refused)
                let saved = try f.selection.observation.prerequisites[0]
                try #require(!saved.verified && saved.delivery?.item == term.delivery)
            case .limit:
                let issue = try #require(initial.observation.issue)
                f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, progress in
                    var read = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                    read.record(issue)
                    read.listingReadOrder = RepositoryClient.nextRead()
                    read.blockers[pinned(54).issue] = "issue-54"
                    progress = read
                    throw DuskError.observation
                })
                try #require(f.submit(.refresh(Refresh(selection: initial.id))).kind == .refused)
                try #require(f.selection.gap == .prerequisiteLimit)
            }
            let prior = try f.selection
            f.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, progress in
                progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                throw DuskError.observation
            })
            var request = Refresh(selection: prior.id, revision: prior.revision, requirements: [term])
            let original = request
            switch path {
            case .changedReason: request.revision = prior.revision - 1
            case .disputedProof: request.requirements = [pinned(23)]
            case .stalePin: request.requirements = [pinned(23, pull: 8)]
            case .limit: request.requirements = [pinned(54)]
            }
            try #require(f.prepare(.refresh(request)).findings.rejection == .stale)
            let reply = try f.submit(.refresh(original))
            let proof = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && proof.interruptedIssues?[prior.id] != nil)
            try #require(f.submit(.refresh(Refresh(selection: prior.id))).kind == .refused)
            if altered { try changeRefresh(f, at: #require(reply.revision)) { $0 = request } }
        }
    }
}

extension DispatchTransactions {
    @Test(arguments: [(30, false), (31, false), (31, true)])
    func onlyRetainedPeerBlockersCanBeNominated(_ occupied: Int, _ altered: Bool) throws {
        try checkAdmissionHistory("\(occupied) blockers, altered \(altered)", valid: !altered) { f in
            f.repository = linkedRepository()
            try f.admit()
            let read = pendingRepository(listing: Array(30..<(30 + occupied)))
            f.repository = read
            try f.refresh()
            let issue = try #require(f.selection.observation.issue)
            f.repository = pendingRepository(listing: [])
            try f.select(Candidate(item: "example/review#8", requirements: []))
            let failed = interrupt(issue, listing: [22, 23])
            f.repository = RepositoryClient(register: read.register, observe: { project, item, all, progress in
                let client = item.item == AdmissionFixture.item.item ? read : failed
                return try client.observe(project, item, all, &progress)
            })
            try #require(f.submit(.resume(f.expected)).kind == .committed)
            let current = try f.selection
            let additions = current.observation.prerequisites.dropFirst(occupied).map(\.requirement)
            let limited = occupied == 31
            try #require(additions == (limited ? [22] : [22, 23]).map { pinned($0).issue })
            try #require(current.revision == 3 && current.gap == (limited ? .prerequisiteLimit : nil))
            f.repository = RepositoryClient(register: read.register, observe: { _, _, _, progress in
                progress = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                throw DuskError.observation
            })
            let request = Refresh(selection: current.id, revision: 3, requirements: [pinned(limited ? 22 : 23)])
            let reply = try f.submit(.refresh(request))
            let evidence = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && evidence.interruptedIssues?[current.id] != nil)
            if altered { try changeRefresh(f, at: #require(reply.revision)) { $0.requirements = [pinned(23)] } }
        }
    }
}

extension DispatchTransactions {
    enum PartialAlias: CaseIterable { case sameIssue, differentIssue, inventedConflict }

    @Test(arguments: PartialAlias.allCases)
    func anInterruptedAliasCanIdentifyAnIssueWithoutNominatingItsPull(_ path: PartialAlias) throws {
        try checkAdmissionHistory("\(path)", valid: path != .inventedConflict, alter: { db, facts in
            if path == .inventedConflict {
                try changeVisits(db, at: facts.revision - 1) { _, _, _, holds in
                    let key = facts.selections[0].id.uuidString
                    try #require(holds[key] == .observation)
                    holds[key] = .identity
                }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            let normal = pendingRepository(listing: [23])
            f.repository = normal
            try f.refresh()
            let term = pinned(23, pull: 8)
            let alias = Candidate(item: AdmissionFixture.item.item, requirements: [term])
            let grant = try f.delegate([alias])
            let issue = try #require(f.selection.observation.issue)
            f.repository = RepositoryClient(register: normal.register, observe: { _, _, _, progress in
                var read = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
                read.record(issue)
                read.dependencies[term.issue] = .init(
                    issueID: path == .differentIssue ? "replacement-23" : "issue-23", closed: true,
                    delivery: .init(item: "example/review#8", id: "pull-8", head: nil))
                progress = read
                throw DuskError.observation
            })
            let reply = try f.submit(f.delegated(grant))
            let evidence = try savedEvidence(f, for: reply)
            let held = try f.selection
            try #require(reply.kind == .refused && evidence.gap == .observation)
            try #require(held.gap == (path == .differentIssue ? .identity : .observation))
            try #require(held.observation.prerequisites.first?.delivery == nil)
            try nominateListed(&f, [23])
        }
    }
}

extension DispatchTransactions {
    enum SharedVisit: CaseIterable { case peerFirst, pullFirst, cleared }

    @Test(arguments: SharedVisit.allCases)
    func anOverlappingPullCountsAsTheFirstVisit(_ path: SharedVisit) throws {
        let peerFirst = path != .pullFirst
        try checkAdmissionHistory("\(path)") { f in
            f.repository = linkedRepository()
            try f.admit()
            let original = try f.selection
            let issue = try #require(original.observation.issue)
            f.repository = pendingRepository(listing: [], issueForEight: issue)
            let peer = Candidate(item: "example/review#8", requirements: [])
            let conflict = try Choice(expected: f.expected, project: "review", candidate: peer)
            try #require(f.submit(.select(conflict)).kind == .refused)
            let held = try f.selection
            try #require(held.revision == 2 && held.gap == .identity)
            let permission = try f.delegate(peerFirst ? [peer, original.candidate] : [original.candidate, peer])
            let reply = try f.submit(f.delegated(permission))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.rechecked == [original.id])
            try #require(saved.observations.map(\.target.number) == (peerFirst ? [8, 7] : [7, 8]))
            try #require(saved.observations.allSatisfy { $0.issue == issue })
            let current = try f.selection
            try #require(current.gap == .identity && current.observation == original.observation)
            try #require(current.revision == (peerFirst ? 2 : 4))
            try #require(f.records.uses.allSatisfy { $0.grant != permission })
            if path == .cleared {
                try f.refresh()
                let refreshed = try f.selection
                try #require(refreshed.ready && refreshed.revision == 3)
            }
        }
    }

    @Test(arguments: [false, true])
    func aCompletedRefreshKeepsItsPendingBlocker(_ removeCheck: Bool) throws {
        try checkAdmissionHistory("remove check \(removeCheck)", valid: !removeCheck, alter: { db, facts in
            if removeCheck {
                try db.execute(sql: """
                    UPDATE selections SET body=CAST(json_remove(CAST(body AS TEXT),
                        '$.observation.prerequisites[0]') AS BLOB)
                    WHERE id=? AND json_extract(CAST(body AS TEXT),
                        '$.observation.prerequisites[0].issueID')='issue-23'
                    """, arguments: [facts.selections[0].id.uuidString])
                try #require(db.changesCount == 1)
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let assigned = try f.records
            try #require(assigned.intents.count == 1 && assigned.uses.count == 2)
            let id = assigned.selections[0].id
            f.repository = pendingRepository(listing: [23])
            let reply = try f.submit(.refresh(Refresh(selection: id)))
            let saved = try savedEvidence(f, for: reply)
            let current = try f.records
            let selection = current.selections[0]
            try #require(reply.kind == .committed && saved.selection == id && selection.revision == 2)
            try #require(saved.observations == [selection.observation] && selection.gap == nil)
            let check = try #require(selection.observation.prerequisites.first)
            try #require(!check.verified && check.issueID == "issue-23" && check.outcome == .mergedDelivery)
            try #require(current.intents == assigned.intents && current.uses == assigned.uses)
            try #require(current.dispatch.attempts.isEmpty && !selection.ready)
        }
    }

    // The pull can fail before it returns an object, or the backlink lookup
    // can fail after the issue, pull and merge have all been identified.
    private enum InterruptedLookup { case early, pull, backlink }

    private func incompleteProof(
        _ issue: IssueDigest, at stage: InterruptedLookup, pull: Int = 7, additionalBlockers: [Int] = [],
        merge: String = AdmissionFixture.tree
    ) -> RepositoryClient {
        RepositoryClient(register: AdmissionFixture.stub().register, observe: { _, candidate, _, progress in
            var read = ObservationProgress(repository: 99, pullID: "pull-\(pull)", number: pull)
            if stage != .early {
                guard let term = candidate.requirements.first(where: { $0.delivery != nil }),
                      let item = term.delivery else { throw DuskError.invalidInput }
                read.record(issue)
                read.listingReadOrder = RepositoryClient.nextRead()
                read.blockers[term.issue] = "issue-23"
                for number in additionalBlockers {
                    read.blockers[pinned(number).issue] = "issue-\(number)"
                }
                var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true, rejectedHead: term.head)
                detail.pullReadOrder = RepositoryClient.nextRead()
                if stage == .pull {
                    detail.failedItem = item
                } else {
                    detail.delivery = .init(item: item, id: "pull-\(try GitHubItem(item).number)", head: nil)
                    detail.observedHead = term.head
                    detail.merge = merge
                    detail.linkReadOrder = RepositoryClient.nextRead()
                }
                read.dependencies[term.issue] = detail
            }
            progress = read
            throw DuskError.observation
        })
    }

    private func interruptedMerge(
        _ issue: IssueDigest, conflict: String, conflictingIssue: String? = nil
    ) -> RepositoryClient {
        RepositoryClient(register: AdmissionFixture.stub().register, observe: { _, candidate, _, progress in
            let terms = candidate.requirements.filter { $0.delivery != nil }
            guard terms.count == 2 else { throw DuskError.invalidInput }
            var read = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            read.record(issue)
            read.listingReadOrder = RepositoryClient.nextRead()
            for term in terms {
                guard let item = term.delivery else { throw DuskError.invalidInput }
                let number = try GitHubItem(term.issue).number
                let issueID = "issue-\(number)"
                read.blockers[term.issue] = issueID
                var detail = ObservationProgress.Dependency(issueID: issueID, closed: true)
                detail.pullReadOrder = RepositoryClient.nextRead()
                detail.delivery = .init(item: item, id: "pull-\(try GitHubItem(item).number)", head: nil)
                detail.observedHead = term.head
                detail.merge = term.issue == (conflictingIssue ?? terms[0].issue) ? conflict : AdmissionFixture.tree
                detail.linkReadOrder = RepositoryClient.nextRead()
                read.dependencies[term.issue] = detail
            }
            let blocker = pinned(24).issue
            read.blockers[blocker] = "issue-24"
            read.failedDetails[blocker] = (issueID: "issue-24", order: RepositoryClient.nextRead())
            progress = read
            throw DuskError.observation
        })
    }

    private enum GrantRosterRead: Sendable, Equatable { case interrupted, complete }

    private func grantRosterRepository(issue: IssueDigest, read: GrantRosterRead) -> RepositoryClient {
        let base = AdmissionFixture.stub()
        let verified = linkedRepository(verified: [23])
        return RepositoryClient(register: base.register, observe: { project, candidate, projects, progress in
            let number = try GitHubItem(candidate.pullRequest ?? candidate.item).number
            if number == 10 {
                var observation = try base.observe(project, candidate, projects, &progress)
                observation.prerequisites = []
                var prefix = ObservationProgress(repository: observation.target.repository,
                    pullID: observation.target.pullID, number: observation.target.number)
                if let item = observation.issue { prefix.record(item) }
                prefix.listingReadOrder = RepositoryClient.nextRead()
                prefix.checkoutReadOrder = RepositoryClient.nextRead()
                progress = prefix
                return observation
            }
            guard number == 7 else { throw DuskError.invalidInput }
            if read == .complete {
                let observation = try verified.observe(project, candidate, projects, &progress)
                progress?.checkoutReadOrder = RepositoryClient.nextRead()
                return observation
            }
            guard let term = candidate.requirements.first(where: { $0.delivery != nil }),
                  let item = term.delivery else { throw DuskError.invalidInput }
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(issue)
            partial.listingReadOrder = RepositoryClient.nextRead()
            partial.blockers[term.issue] = "issue-23"
            var detail = ObservationProgress.Dependency(issueID: "issue-23", closed: true,
                                                        rejectedHead: term.head)
            detail.pullReadOrder = RepositoryClient.nextRead()
            detail.failedItem = item
            partial.dependencies[term.issue] = detail
            progress = partial
            throw DuskError.observation
        })
    }

    private func registerLaterProject(_ f: inout AdmissionFixture) throws {
        let added = Project(
            id: "later", repository: Repository(id: 100, name: "example/tools", defaultBranch: "main"),
            primaryBranch: "main", account: "example",
            checkout: Checkout(
                host: "Mac", root: "/fixture-later", gitDirectory: "/fixture-later/.git",
                commonDirectory: "/fixture-later/.git", branch: "topic",
                origin: "https://github.com/example/tools", commit: AdmissionFixture.head,
                tree: AdmissionFixture.tree),
            routing: Routing(model: "default", effort: "high"))
        let base = AdmissionFixture.stub()
        f.repository = RepositoryClient(register: { _, _ in [AdmissionFixture.project, added] },
                                        observe: base.observe)
        let settings = Settings(format: 1, account: "example", projects: [
            ProjectSettings(id: "review", repository: AdmissionFixture.name, checkout: "/fixture"),
            ProjectSettings(id: "later", repository: "example/tools", checkout: "/fixture-later")
        ])
        let registration = try Registration(
            history: f.fixture.reference.history, revision: f.records.settingsRevision,
            path: "/settings.json", settings: settings)
        try #require(f.submit(.register(registration)).kind == .committed)
    }

    private func interruptedCheckout(
        _ issue: IssueDigest, closed: Bool = false, priorProof: Requirement? = nil
    ) -> RepositoryClient {
        let base = AdmissionFixture.stub()
        return RepositoryClient(register: base.register, observe: { project, candidate, projects, progress in
            guard try GitHubItem(candidate.pullRequest ?? candidate.item).number == 7 else {
                throw DuskError.invalidInput
            }
            var observation = try base.observe(project, candidate, projects, &progress)
            observation.prerequisites = []
            var partial = ObservationProgress(repository: 99, pullID: "pull-7", number: 7)
            partial.record(issue)
            partial.listingReadOrder = RepositoryClient.nextRead()
            if let priorProof {
                guard let item = priorProof.delivery else { throw DuskError.invalidInput }
                let number = try GitHubItem(priorProof.issue).number
                let blocker = IssueDigest(id: "issue-\(number)", number: number,
                    digest: IssueDigest.fingerprint(title: "Dependency", body: "Terms"))
                let detailOrder = RepositoryClient.nextRead()
                partial.dependencyIssues.append(IssueRead(repository: 99, issue: blocker, order: detailOrder))
                var detail = ObservationProgress.Dependency(issueID: blocker.id, closed: true, readOrder: detailOrder)
                detail.pullReadOrder = RepositoryClient.nextRead()
                detail.delivery = .init(item: item, id: "pull-\(try GitHubItem(item).number)", head: nil)
                detail.observedHead = priorProof.head
                detail.merge = AdmissionFixture.tree
                detail.linkReadOrder = RepositoryClient.nextRead()
                partial.dependencies[priorProof.issue] = detail
            }
            let key = pinned(23).issue
            let blocker = IssueDigest(id: "issue-23", number: 23,
                digest: IssueDigest.fingerprint(title: "Dependency", body: "Terms"))
            partial.blockers[key] = blocker.id
            let detailOrder = RepositoryClient.nextRead()
            partial.dependencyIssues.append(IssueRead(repository: 99, issue: blocker, order: detailOrder))
            partial.dependencies[key] = .init(issueID: blocker.id, closed: closed, readOrder: detailOrder)
            partial.checkoutReadOrder = RepositoryClient.nextRead()
            progress = partial
            throw DuskError.observation
        })
    }

    private func checkedRepository(
        checkoutOrder: @escaping @Sendable () throws -> UInt64?, verified: [Requirement] = []
    ) -> RepositoryClient {
        let base = AdmissionFixture.stub()
        return RepositoryClient(register: base.register, observe: { project, candidate, projects, progress in
            var observation = try base.observe(project, candidate, projects, &progress)
            var read = ObservationProgress(repository: observation.target.repository,
                pullID: observation.target.pullID, number: observation.target.number)
            if let issue = observation.issue { read.record(issue) }
            read.listingReadOrder = RepositoryClient.nextRead()
            var checks: [Check] = []
            for term in verified {
                guard let item = term.delivery, let head = term.head else { throw DuskError.invalidInput }
                let number = try GitHubItem(term.issue).number
                let issueID = "issue-\(number)"
                let detailOrder = RepositoryClient.nextRead()
                var detail = ObservationProgress.Dependency(issueID: issueID, closed: true, readOrder: detailOrder)
                detail.pullReadOrder = RepositoryClient.nextRead()
                let delivery = Check.Delivery(item: item, id: "pull-\(try GitHubItem(item).number)",
                    head: head, merge: AdmissionFixture.tree)
                detail.delivery = .init(item: item, id: delivery.id, head: nil)
                detail.observedHead = head
                detail.merge = AdmissionFixture.tree
                detail.linkReadOrder = RepositoryClient.nextRead()
                read.blockers[term.issue] = issueID
                read.dependencyIssues.append(IssueRead(repository: observation.target.repository,
                    issue: IssueDigest(id: issueID, number: number,
                        digest: IssueDigest.fingerprint(title: "Dependency", body: "Terms")), order: detailOrder))
                read.dependencies[term.issue] = detail
                checks.append(Check(requirement: term.issue, result: "Linked merged delivery", verified: true,
                    evidence: Check.Delivery.evidence(item: item, head: head, merge: AdmissionFixture.tree),
                    next: "Recheck on refresh.", outcome: .mergedDelivery, issueID: issueID,
                    delivery: delivery, proofReadOrder: detailOrder))
            }
            observation.prerequisites = checks
            if let sample = try checkoutOrder() { read.checkoutReadOrder = sample }
            progress = read
            return observation
        })
    }

    enum ResumeListing: CaseIterable { case listed, early, explicit }

    @Test(arguments: ResumeListing.allCases, [false, true])
    func resumeDistinguishesANativeAdditionFromAnExplicitTerm(_ path: ResumeListing, _ peerFirst: Bool) throws {
        try checkAdmissionHistory("\(path), peer first \(peerFirst)", valid: path != .early, alter: { db, facts in
            if path == .early {
                try changeAmendment(db, at: facts.revision) { $0.revision = 2 }
            }
        }) { f in
            let key = pinned(23).issue
            let explicit = path == .explicit
            let terms = explicit ? [Requirement(issue: key, outcome: .mergedDelivery)] : []
            let peer = Candidate(item: "example/review#8", requirements: terms)
            f.repository = pendingRepository(listing: [])
            try f.register()
            if peerFirst { try f.select(peer) }
            try admit(7, in: f)
            if !peerFirst { try f.select(peer) }
            let original = try #require(f.records.selections.first { $0.target.number == 7 })
            let issue = try #require(original.observation.issue)
            let plain = pendingRepository(listing: [])
            let other = pendingRepository(listing: explicit ? [] : [23], issueForEight: issue)
            f.repository = RepositoryClient(register: plain.register, observe: { project, item, all, progress in
                let client = item == peer ? other : plain
                return try client.observe(project, item, all, &progress)
            })
            try #require(f.submit(.pause).kind == .committed)
            let reply = try f.submit(.resume(f.expected))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .committed && saved.nativeBlockers == nil)
            try #require(saved.observations.map(\.target.number) == (peerFirst ? [8, 7] : [7, 8]))
            let read = try #require(saved.observations.first { $0.target.number == 8 })
            try #require(read.prerequisites.map(\.issueID) == ["issue-23"])
            let listed = try f.records.selection(original.id)
            try #require(listed.revision == (explicit ? 1 : 2))
            try #require(listed.observation.prerequisites.map(\.evidence) ==
                         (explicit ? [] : ["Listed blocker needs delivery evidence."]))
            f.repository = pendingRepository(listing: [23])
            try #require(f.submit(.refresh(Refresh(selection: original.id))).kind == .committed)
            let detailed = try f.records.selection(original.id)
            try #require(detailed.revision == (explicit ? 2 : 3))
            try #require(detailed.observation.prerequisites.first?.evidence == "Blocking issue is open.")
            f.repository = incompleteProof(issue, at: .early)
            let request = Refresh(selection: original.id, revision: detailed.revision, requirements: [pinned(23)])
            if path == .early {
                var early = request
                early.revision = listed.revision
                try #require(f.prepare(.refresh(early)).findings.rejection == .stale)
            }
            let refused = try f.submit(.refresh(request))
            let failure = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && failure.interruptedIssues?[original.id] != nil)
        }
    }

    enum PartialNomination: CaseIterable { case same, correctedHead, failedLookup, switched }

    @Test(arguments: PartialNomination.allCases)
    func anInterruptedBacklinkReadRetainsTheIdentifiedPull(_ path: PartialNomination) throws {
        var substitute: ObservationProgress?
        try checkAdmissionHistory("\(path)", valid: path != .switched, alter: { db, facts in
            if path == .switched {
                try changeAmendment(db, at: facts.revision - 1) { $0.requirements = [pinned(23)] }
                try changeVisits(db, at: facts.revision - 1) { evidence, _, _, _ in
                    let id = facts.selections[0].id
                    try #require(evidence.interruptedIssues?[id]?.dependencies[pinned(23).issue]?.delivery?.id == "pull-8")
                    let replacement = try #require(substitute)
                    evidence.interruptedIssues?[id] = replacement
                }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            let initial = try f.selection
            let issue = try #require(initial.observation.issue)
            let identified = path != .failedLookup
            f.repository = incompleteProof(issue, at: identified ? .backlink : .pull)
            var term = pinned(23, pull: identified ? 8 : 9)
            if path == .correctedHead { term.head = AdmissionFixture.tree }
            let alternate = Refresh(selection: initial.id, revision: 2, requirements: [pinned(23)])
            if path == .switched {
                substitute = try f.prepare(.refresh(alternate)).findings.interruptedIssues[initial.id]
                try #require(substitute?.dependencies[term.issue]?.delivery?.id == "pull-9")
            }
            let request = Refresh(selection: initial.id, revision: 2, requirements: [term])
            let refusal = try f.submit(.refresh(request))
            let evidence = try savedEvidence(f, for: refusal)
            let partial = try #require(evidence.interruptedIssues?[initial.id]?.dependencies[term.issue])
            let stored = try f.selection
            let check = try #require(stored.observation.prerequisites.first)
            try #require(refusal.kind == .refused && stored.gap == .observation && stored.revision == 3)
            try #require(!check.verified && check.delivery == partial.delivery && check.delivery?.head == nil)
            try #require(identified ? partial.delivery?.id == "pull-8" : partial.failedItem == term.delivery)
            if identified {
                let other = Refresh(selection: initial.id, revision: 3, requirements: [pinned(23)])
                try #require(f.prepare(.refresh(other)).findings.rejection == .stale)
            }
            f.repository = linkedRepository(verified: [23])
            let proof = Refresh(selection: initial.id, revision: 3, requirements: [pinned(23, pull: 8)])
            try #require(f.submit(.refresh(proof)).kind == .committed)
            let complete = try f.selection
            try #require(complete.ready && complete.observation.prerequisites.first?.delivery?.id == "pull-8")
        }
    }

    enum DelayedNomination: CaseIterable { case pending, alreadyVerified, verifiedLater }

    @Test(arguments: DelayedNomination.allCases)
    func aDelayedAmendmentUsesEligibilityAtDiscovery(_ path: DelayedNomination) throws {
        try checkAdmissionHistory("\(path)", valid: path != .alreadyVerified, alter: { db, facts in
            if path == .alreadyVerified {
                try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23)] }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23, 24])
            try f.refresh()
            let initial = try f.selection
            let issue = try #require(initial.observation.issue)
            let verify = Refresh(selection: initial.id, revision: 2, requirements: [pinned(23)])
            let confirmed = linkedRepository(verified: [23], pending: [24])
            if path != .verifiedLater {
                f.repository = confirmed
                try #require(f.submit(.refresh(verify)).kind == .committed)
            }
            let choice = try f.selection
            f.time = 120
            f.repository = incompleteProof(issue, at: .early)
            var request = Refresh(selection: initial.id, revision: choice.revision, requirements: [pinned(23)])
            if path != .verifiedLater {
                try #require(f.prepare(.refresh(request)).findings.rejection == .stale)
                request.requirements = [pinned(24)]
            }
            let delayed = try f.prepare(.refresh(request))
            try #require(delayed.findings.interruptedIssues[initial.id] != nil)
            f.time = 121
            if path == .verifiedLater {
                f.repository = confirmed
                try #require(f.submit(.refresh(verify)).kind == .committed)
            } else {
                try #require(f.submit(.revoke(Revocation(grant: UUID()))).kind == .refused)
            }
            f.time = 122
            guard case .recorded(let refusal, let current) = try f.environment.persist(delayed.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refusal)
            try #require(refusal.kind == .refused && saved.interruptedIssues?[initial.id] != nil)
            try #require(saved.sourceRevision == current.revision - 2)
            try #require(current.selections[0].observation.prerequisites.map(\.verified) == [true, false])
        }
    }

    enum InterruptedRevision: CaseIterable { case repeated, inflated, identified }

    @Test(arguments: InterruptedRevision.allCases)
    func repeatedInterruptionsNeedNewEvidenceToAdvance(_ path: InterruptedRevision) throws {
        try checkAdmissionHistory("\(path)", valid: path != .inflated, alter: { db, facts in
            guard path == .inflated else { return }
            let completed = facts.selections[0]
            try #require(completed.revision == 4)
            try changeAmendment(db, at: facts.revision) { $0.revision = completed.revision }
            try db.execute(sql: """
                UPDATE selections SET body=CAST(json_set(CAST(body AS TEXT),'$.revision',?) AS BLOB) WHERE id=?
                """, arguments: [completed.revision + 1, completed.id.uuidString])
            try #require(db.changesCount == 1)
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            let initial = try f.selection
            let issue = try #require(initial.observation.issue)
            let last: InterruptedLookup = path == .identified ? .backlink : .early
            for (step, lookup) in [InterruptedLookup.pull, .pull, last].enumerated() {
                f.time = 120 + Int64(step)
                f.repository = incompleteProof(issue, at: lookup)
                let request = try Refresh(selection: initial.id, revision: f.selection.revision, requirements: [pinned(23)])
                let reply = try f.submit(.refresh(request))
                let held = try f.selection
                try #require(reply.kind == .refused && held.gap == .observation)
                try #require(held.revision == (lookup == .backlink ? 4 : 3))
                try #require((held.observation.prerequisites[0].delivery != nil) == (lookup == .backlink))
            }
            f.repository = linkedRepository(verified: [23])
            let proof = try Refresh(selection: initial.id, revision: f.selection.revision, requirements: [pinned(23)])
            try #require(f.submit(.refresh(proof)).kind == .committed)
        }
    }

    // Both issues nominate pull 9. A different base contradicts the proof for
    // both. A missing backlink for issue 23 says nothing about issue 24.
    private func sharedDelivery(_ conflict: Bool) -> RepositoryClient {
        let source = linkedRepository(verified: [23, 24], pending: [25])
        return RepositoryClient(register: source.register, observe: { project, item, all, progress in
            var read = try source.observe(project, item, all, &progress)
            let key = pinned(23).issue
            let ref = Check.Delivery(item: "example/review#9", id: "pull-9", head: nil)
            var pending = Check.pendingDelivery(key, issueID: "issue-23",
                                                 reason: "The expected linked delivery is unverified.")
            pending.delivery = ref
            read.prerequisites[0] = pending
            guard let sample = progress?.dependencies[key] else { throw DuskError.invalidInput }
            progress?.dependencies[key] = .init(
                issueID: "issue-23", closed: true, readOrder: sample.readOrder, pullReadOrder: sample.pullReadOrder,
                linkReadOrder: conflict ? nil : sample.linkReadOrder, delivery: ref, rejectedHead: AdmissionFixture.head,
                merge: conflict ? nil : AdmissionFixture.tree, observedHead: AdmissionFixture.head,
                mergeFailure: conflict ? .base : nil)
            return read
        })
    }

    private var changedBase: RepositoryClient {
        changingBase(linkedRepository(verified: [23, 24], pending: [25]))
    }

    private func changingBase(_ source: RepositoryClient) -> RepositoryClient {
        RepositoryClient(register: source.register, observe: { project, item, all, progress in
            let read = try source.observe(project, item, all, &progress)
            let pull = read.target
            let base = PullSide(repository: pull.base.repository, name: pull.base.name, branch: pull.base.branch,
                                commit: String(repeating: "c", count: 64), tree: pull.base.tree)
            let changed = Target(repository: pull.repository, pullID: pull.pullID, number: pull.number,
                                 base: base, head: pull.head, checkout: pull.checkout,
                                 issueID: pull.issueID, state: pull.state)
            return ReviewObservation(target: changed, created: read.created, issue: read.issue,
                                     prerequisites: read.prerequisites)
        })
    }

    enum DisputedProof: CaseIterable { case conflict, renominated, missingLink, earlyLoss }

    @Test(arguments: DisputedProof.allCases, [true, false])
    func nominationNeedsAnInstalledLossOfProof(_ path: DisputedProof, _ changedFirst: Bool) throws {
        let conflict = path == .conflict || path == .renominated
        let altered = path == .renominated || path == .earlyLoss
        try checkAdmissionHistory("\(path), changed first \(changedFirst)", valid: !altered, alter: { db, facts in
            if altered {
                try changeAmendment(db, at: facts.revision) { request in
                    request.revision = 4
                    request.requirements = [pinned(23)]
                }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23, 24, 25])
            try f.refresh()
            let id = try f.selection.id
            let terms = [pinned(23), pinned(24, pull: 9)]
            f.repository = linkedRepository(verified: [23, 24], pending: [25])
            let verify = Refresh(selection: id, revision: 2, requirements: terms)
            try #require(f.submit(.refresh(verify)).kind == .committed)
            let verified = try f.selection
            try #require(verified.revision == 3 && verified.observation.prerequisites.map(\.verified) == [true, true, false])
            let other = sharedDelivery(conflict)
            let saved = try visitAliases(&f, first: changedFirst ? changedBase : other,
                                         second: changedFirst ? other : changedBase)
            try #require(saved.holds[id.uuidString] == .identity)
            try #require(saved.observations[changedFirst ? 0 : 1].target.base != verified.target.base)
            let held = try f.selection
            try #require(held.revision == (conflict ? 4 : 5))
            try #require(held.observation.prerequisites.map(\.verified) == [conflict, true, false])
            let issue = try #require(held.observation.issue)
            f.repository = incompleteProof(issue, at: .early)
            let wrong = Refresh(selection: id, revision: 4, requirements: [pinned(23)])
            try #require(f.prepare(.refresh(wrong)).findings.rejection == .stale)
            let request = Refresh(selection: id, revision: held.revision, requirements: [pinned(conflict ? 25 : 23)])
            let refused = try f.submit(.refresh(request))
            let interruption = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && interruption.interruptedIssues?[id] != nil)
            try #require(f.selection.observation.prerequisites == held.observation.prerequisites)
        }
    }
}

extension DispatchTransactions {
    @Test func scriptedReadsShareOneOrderAcrossProviders() async throws {
        var f = try AdmissionFixture.scripted()
        let term = pinned(23)
        f.repository = linkedRepository(verified: [23])
        try f.register()
        try f.select(Candidate(item: AdmissionFixture.item.item, requirements: [term]))
        let original = try f.records
        let selection = try f.selection
        let issue = try #require(selection.observation.issue)
        let refresh = Refresh(selection: selection.id)
        let request = try OwnerRequest(command: .refresh, input: Wire.encode(refresh), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        let effects = try f.environment
        let input = try await blocking { try effects.prepare(job) }
        guard case .observed(let prepared) = input else { throw DuskError.storage }
        let read = try #require(prepared.findings.observed.first)
        let proof = try #require(read.progress.dependencies[term.issue])
        let start = read.fetchStarted
        #expect([read.progress.issueReadOrder, read.progress.listingReadOrder, proof.readOrder,
                 proof.pullReadOrder, proof.linkReadOrder] == [start + 1, start + 2, start + 3, start + 4, start + 5])
        #expect(read.value.prerequisites.first?.proofReadOrder == proof.readOrder)

        var interrupted = f
        interrupted.repository = incompleteProof(issue, at: .backlink)
        let partial = try interrupted.prepare(.refresh(refresh)).findings
        let retained = try #require(partial.interruptedIssues[selection.id])
        let detail = try #require(retained.dependencies[term.issue])
        #expect([retained.issueReadOrder, retained.listingReadOrder, detail.readOrder,
                 detail.pullReadOrder, detail.linkReadOrder] == [start + 7, start + 8, start + 9, start + 10, start + 11])

        // The stub returns an issue without progress. Discovery supplies that sample.
        f.repository = AdmissionFixture.stub()
        let fallback = try #require(f.prepare(.refresh(refresh)).findings.observed.first)
        #expect(fallback.fetchStarted == start + 12)
        #expect(fallback.progress.issueReadOrder == fallback.fetchStarted + 1)
        #expect(try f.records == original)
    }

    @Test func aFailedLookupRequiresAStrictlyLaterFetch() throws {
        let f = try AdmissionFixture.scripted()
        try f.register()
        try f.select()
        let selection = try f.selection
        let refresh = Change.refresh(Refresh(selection: selection.id))
        let earlier = try #require(f.prepare(refresh).findings.observed.first)
        var offline = f
        offline.repository = RepositoryClient(register: f.repository.register, observe: { _, _, _, _ in
            throw DuskError.observation
        })
        let failure = try offline.prepare(refresh).findings
        let lost = try #require(failure.failedStarts[selection.id])
        let later = try #require(f.prepare(refresh).findings.observed.first)
        try #require(earlier.fetchStarted < lost && lost < later.fetchStarted)
        var tied = Evidence.Confirmation(later)
        tied.fetchStarted = lost
        #expect(failure.targetConflict(for: selection, since: Evidence.Confirmation(later)) == .superseded)
        #expect(failure.targetConflict(for: selection, since: tied) == .unresolved)
        #expect(failure.targetConflict(for: selection, since: Evidence.Confirmation(earlier)) == .unresolved)
        #expect(try f.selection == selection)
    }
}

extension DispatchTransactions {
    // Fail after reading the shared issue. A resume attributes the failure to
    // its own member. A delegated choice can also revisit the other selection.
    private func interruptedPeer(
        _ number: Int, issue: IssueDigest, blockers: [String: String], completing other: RepositoryClient
    ) -> RepositoryClient {
        RepositoryClient(register: other.register, observe: { project, item, all, progress in
            guard try GitHubItem(item.item).number == number else {
                return try other.observe(project, item, all, &progress)
            }
            var read = ObservationProgress(repository: 99, pullID: "pull-\(number)", number: number)
            read.record(issue)
            if blockers.isEmpty {
                read.listingFailed = true
            } else {
                read.listingReadOrder = RepositoryClient.nextRead()
                read.blockers = blockers
            }
            progress = read
            throw DuskError.observation
        })
    }

    private func requestProof(_ number: Int, for choice: Selection, in f: inout AdmissionFixture) throws {
        let issue = try #require(choice.observation.issue)
        f.repository = incompleteProof(issue, at: .early)
        // Keep the nominated pull fixed when comparing two different blockers.
        let request = Refresh(selection: choice.id, revision: choice.revision, requirements: [pinned(number, pull: 9)])
        let reply = try f.submit(.refresh(request))
        let saved = try savedEvidence(f, for: reply)
        let expected: DuskError = choice.gap == .prerequisiteLimit ? .prerequisiteLimit : .observation
        try #require(reply.kind == .refused && saved.gap == expected)
        try #require(saved.interruptedIssues?[choice.id]?.number == choice.target.number)
    }

    enum LastSlot: CaseIterable { case peerFirst, peerLast, delegated }
    enum SlotRequest: CaseIterable { case retained, overflow, early }

    @Test(arguments: LastSlot.allCases, SlotRequest.allCases)
    func theFirstApplicableListingFillsTheLastSlot(_ path: LastSlot, _ request: SlotRequest) throws {
        try checkVisit("last slot \(path) \(request)", valid: request == .retained, alter: { db, facts in
            if request != .retained {
                try changeAmendment(db, at: facts.revision) {
                    if request == .overflow { $0.requirements = [pinned(24, pull: 9)] }
                    else { $0.revision = path == .delegated ? 3 : 2 }
                }
            }
        }) { f in
            let peer = Candidate(item: "example/review#8", requirements: [])
            let empty = pendingRepository(listing: [])
            f.repository = empty
            try f.register()
            if path == .peerFirst { try f.select(peer) }
            try admit(7, in: f)
            let primary = try #require(f.records.selections.first { $0.target.number == 7 })
            let issue = try #require(primary.observation.issue)
            let prior = Array(100...130)
            f.repository = pendingRepository(listing: prior)
            let refresh = Change.refresh(Refresh(selection: primary.id))
            try #require(f.submit(refresh).kind == .committed)
            let occupied = try f.records.selection(primary.id)
            try #require(occupied.revision == 2 && occupied.observation.prerequisites.count == 31)
            if path == .peerLast {
                f.repository = empty
                try f.select(peer)
            }
            let failure = [pinned(24).issue: "issue-24"]
            let reply: Reply
            if path == .delegated {
                let grant = try f.delegate([peer, AdmissionFixture.item])
                let read = pendingRepository(listing: [23], issueForEight: issue)
                f.repository = interruptedPeer(7, issue: issue, blockers: failure, completing: read)
                reply = try f.submit(f.delegated(grant))
                try #require(reply.kind == .refused)
            } else {
                let read = changingBase(pendingRepository(listing: [23]))
                f.repository = interruptedPeer(8, issue: issue, blockers: failure, completing: read)
                reply = try f.submit(.resume(f.expected))
                try #require(reply.kind == .committed)
            }
            let saved = try savedEvidence(f, for: reply)
            let records = try f.records
            let held = try records.selection(primary.id)
            try #require(saved.nativeBlockers == nil && saved.rechecked == records.selections.map(\.id))
            try #require(saved.observations.map(\.target.number) == [path == .delegated ? 8 : 7])
            try #require(saved.observations.first?.prerequisites.last?.issueID == "issue-23")
            let interrupted = try #require(saved.interruptedIssues?.values.first)
            try #require(interrupted.blockers == failure && interrupted.number == (path == .delegated ? 7 : 8))
            try #require(held.gap == .prerequisiteLimit && held.revision == (path == .delegated ? 4 : 3))
            let expected = (prior + [23]).map { "issue-\($0)" }
            try #require(held.observation.prerequisites.compactMap(\.issueID) == expected)
            try #require(records.uses.count == 1 && records.intents.isEmpty)
            let wrong = Refresh(selection: primary.id, revision: held.revision, requirements: [pinned(24, pull: 9)])
            try #require(f.prepare(.refresh(wrong)).findings.rejection == .stale)
            let early = Refresh(selection: primary.id, revision: held.revision - 1, requirements: [pinned(23)])
            try #require(f.prepare(.refresh(early)).findings.rejection == .stale)
            try requestProof(23, for: held, in: &f)
        }
    }
}

extension DispatchTransactions {
    private func blockerRead(id: String, listed: Bool) -> RepositoryClient {
        let read = pendingRepository(listing: listed ? [23] : [])
        return RepositoryClient(register: read.register, observe: { project, item, all, progress in
            var value = try read.observe(project, item, all, &progress)
            let key = pinned(23).issue
            guard value.prerequisites.map(\.requirement) == [key],
                  let detail = progress?.dependencies[key] else { throw DuskError.invalidInput }
            if listed { progress?.blockers[key] = id }
            progress?.dependencies[key] = .init(issueID: id, closed: false, readOrder: detail.readOrder)
            value.prerequisites[0].issueID = id
            return value
        })
    }

    enum SharedIdentity: CaseIterable {
        case first, reversed, overwritten, restoredHold, noConflict, unlisted, missedVisit, extraVisit
    }

    @Test(arguments: SharedIdentity.allCases)
    func aLaterConflictKeepsTheFirstIdentityAndCountsEachVisit(_ path: SharedIdentity) throws {
        let held = path != .first && path != .reversed && path != .overwritten
        let changed = path == .overwritten || path == .missedVisit || path == .extraVisit
        try checkVisit("shared identity \(path)", valid: !changed, alter: { db, facts in
            if changed {
                try editSelection(db, facts.selections[0].id) { selection in
                    if path == .overwritten { selection.observation.prerequisites[0].issueID = "other-23" }
                    else { selection.revision = path == .missedVisit ? 4 : 6 }
                }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            let peer = Candidate(item: "example/review#10", requirements: [])
            if held {
                f.repository = pendingRepository(listing: [23])
                try f.refresh()
            }
            try f.select(peer)
            if held { try interruptRefresh(&f) }
            let original = try f.selection
            let issue = try #require(original.observation.issue)
            try #require(original.revision == (held ? 3 : 1) && original.gap == (held ? .observation : nil))
            let first = path == .reversed || (held && path != .noConflict) ? "other-23" : "issue-23"
            let later = first == "issue-23" ? "other-23" : "issue-23"
            let listing = held ? [:] : [pinned(23).issue: later]
            let read = changingBase(blockerRead(id: first, listed: path != .unlisted))
            f.repository = interruptedPeer(10, issue: issue, blockers: listing, completing: read)
            let grant = try f.delegate([AdmissionFixture.item, peer])
            let proposal = try f.prepare(f.delegated(grant)).decide()
            let visits = proposal.input.findings.observed
            let completed = try #require(visits.first)
            try #require(completed.value.target.base != original.target.base)
            try #require(completed.progress.blockers[pinned(23).issue] == (path == .unlisted ? nil : first))
            try #require(completed.value.prerequisites.first?.issueID == first)
            guard case .recorded(let reply, let records) = try f.environment.persist(proposal) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.nativeBlockers == nil)
            try #require(saved.interruptedIssues?[original.id]?.blockers == listing)
            let retained = try records.selection(original.id)
            let expected: DuskError = path == .noConflict || path == .unlisted ? .observation : .identity
            try #require(saved.holds[original.id.uuidString] == expected && retained.gap == expected)
            try #require(retained.revision == (held ? 5 : 2))
            try #require(retained.observation.prerequisites.map(\.issueID) == [held ? "issue-23" : first])
            try #require(records.uses.count == 1 && records.intents.isEmpty)
        }
    }

    enum AliasMask: CaseIterable { case native, explicit, invented }

    @Test(arguments: AliasMask.allCases)
    func theComparisonMaskDistinguishesAListingFromANominatedTerm(_ path: AliasMask) throws {
        let listed = path == .native
        try checkVisit("compared listing \(path)", valid: path != .invented, alter: { db, facts in
            if path == .invented {
                try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23)] }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [24])
            try f.refresh()
            let source = linkedRepository(verified: [23])
            f.repository = RepositoryClient(register: source.register, observe: { project, item, all, progress in
                let read = try source.observe(project, item, all, &progress)
                if listed { progress?.blockers[pinned(23).issue] = "issue-23" }
                return read
            })
            let aliases = ["example/review#7", "https://github.com/example/review/pull/7"]
                .map { Candidate(item: $0, requirements: [pinned(23)]) }
            let permission = try f.delegate(aliases)
            let reply = try f.submit(f.delegated(permission))
            let saved = try savedEvidence(f, for: reply)
            let mask: UInt32 = listed ? 1 : 0
            try #require(reply.kind == .refused && saved.nativeBlockers == [mask, mask])
            // Both aliases omit the previous check for 24. The writer holds the
            // incomplete read before comparing the two sets of terms.
            try #require(saved.observations.map { $0.prerequisites.map(\.issueID) } == [["issue-23"], ["issue-23"]])
            let choice = try f.selection
            try #require(choice.gap == .observation && choice.revision == 3)
            let expected = listed ? ["issue-24", "issue-23"] : ["issue-24"]
            try #require(choice.observation.prerequisites.compactMap(\.issueID) == expected)
            try #require(choice.observation.prerequisites.allSatisfy { !$0.verified && $0.delivery == nil })
            try requestProof(listed ? 23 : 24, for: choice, in: &f)
        }
    }
}

extension DispatchTransactions {
    enum RepeatedHold: CaseIterable { case unchanged, changed, wrongRevision }

    @Test(arguments: RepeatedHold.allCases)
    func aFailedListingStillRecordsEditsBeforeAdmission(_ path: RepeatedHold) throws {
        try checkVisit("pending digest \(path)", valid: path != .wrongRevision, alter: { db, facts in
            if path == .wrongRevision { try editSelection(db, facts.selections[0].id) { $0.revision = 2 } }
        }) { f in
            let source = pendingRepository(listing: [])
            f.repository = source
            try f.register()
            try f.select()
            try interruptRefresh(&f)
            let held = try f.selection
            let prior = try #require(held.observation.issue)
            try #require(held.revision == 2)
            let edit = IssueDigest(id: prior.id, number: prior.number,
                                   digest: IssueDigest.fingerprint(title: "Edited", body: "Terms"))
            let current = path == .unchanged ? prior : edit
            f.repository = interruptedPeer(7, issue: current, blockers: [:], completing: source)
            let reply = try f.submit(.refresh(Refresh(selection: held.id)))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.gap == .observation)
            try #require(saved.interruptedIssues?[held.id]?.issue == current)
            let final = try f.selection
            try #require(final.revision == (path == .unchanged ? 2 : 3) && final.gap == held.gap)
            try #require(final.observation.issue == current)
            let records = try f.records
            try #require(records.tasks.isEmpty && records.assessments.isEmpty && records.uses.isEmpty)
        }
    }

    @Test(arguments: RepeatedHold.allCases)
    func aFullSelectionStillTracksPendingReasons(_ path: RepeatedHold) throws {
        try checkVisit("capacity details \(path)", valid: path != .wrongRevision, alter: { db, facts in
            if path == .wrongRevision { try editSelection(db, facts.selections[0].id) { $0.revision = 3 } }
        }) { f in
            let source = pendingRepository(listing: [])
            f.repository = source
            try f.admit()
            f.repository = pendingRepository(listing: Array(100...131))
            try f.refresh()
            let full = try f.selection
            let issue = try #require(full.observation.issue)
            try #require(full.revision == 2 && full.observation.prerequisites.count == 32)
            let request = Change.refresh(Refresh(selection: full.id))
            f.repository = interruptedPeer(7, issue: issue, blockers: [pinned(132).issue: "issue-132"], completing: source)
            try #require(f.submit(request).kind == .refused)
            let held = try f.selection
            try #require(held.revision == 3 && held.gap == .prerequisiteLimit)
            f.repository = pendingRepository(listing: [], closed: path == .unchanged ? [] : [100])
            let reply = try f.submit(request)
            let saved = try savedEvidence(f, for: reply)
            let final = try f.selection
            try #require(reply.kind == .refused && saved.gap == .prerequisiteLimit)
            try #require(saved.observations == [final.observation] && final.gap == held.gap)
            try #require(final.revision == (path == .unchanged ? 3 : 4))
            let reason = path == .unchanged ? "Blocking issue is open." : "Closure alone does not verify delivery."
            try #require(final.observation.prerequisites.first?.evidence == reason)
            try #require(final.observation.prerequisites.dropFirst() == full.observation.prerequisites.dropFirst())
        }
    }
}

extension DispatchTransactions {
    enum ClosureRead: CaseIterable { case reopened, closed, independent, unmapped, changedWinner }

    private func rankingReads(_ state: ClosureRead) -> RepositoryClient {
        let verified = linkedRepository(verified: [23])
        let closed = state == .closed || state == .changedWinner
        let peer = pendingRepository(listing: [], closed: closed ? [23] : [])
        let plain = pendingRepository(listing: [])
        return RepositoryClient(register: plain.register, observe: { project, item, all, progress in
            if item.item == AdmissionFixture.item.item {
                return try verified.observe(project, item, all, &progress)
            }
            guard let term = item.requirements.first, state == .independent || state == .unmapped else {
                return try peer.observe(project, item, all, &progress)
            }
            var read = try plain.observe(project, Candidate(item: item.item, requirements: []), all, &progress)
            if let result = term.result {
                read.prerequisites = [Check(requirement: term.issue, result: result, verified: false,
                    evidence: "Independent result unverified. A merge cannot establish this result.",
                    next: "Keep this selection pending until independent evidence can be verified.")]
            } else {
                read.prerequisites = [.pendingDelivery(term.issue, issueID: nil, reason: "Missing verified project mapping.")]
            }
            return read
        })
    }

    @Test(arguments: ClosureRead.allCases)
    func aReopenedBlockerDisputesTheHigherRankedAlias(_ state: ClosureRead) throws {
        var reopened: Check?
        try checkVisit("ranking \(state)", valid: state != .changedWinner, alter: { db, records in
            if state == .changedWinner {
                try changeVisits(db, at: records.revision) { _, reads, _, _ in
                    let earlier = try #require(reads[1].prerequisites.first)
                    let later = try #require(reopened)
                    try #require(earlier == .pendingDelivery(pinned(23).issue, issueID: "issue-23",
                                                            reason: "Closure alone does not verify delivery."))
                    try #require(later == .pendingDelivery(pinned(23).issue, issueID: "issue-23",
                                                          reason: "Blocking issue is open."))
                    reads[1].prerequisites[0] = later
                }
            }
        }) { f in
            try f.register()
            let term = pinned(23)
            let other: Requirement
            switch state {
            case .reopened: other = term
            case .closed, .changedWinner: other = Requirement(issue: term.issue, outcome: .mergedDelivery)
            case .independent: other = Requirement(issue: term.issue, result: "Verify the export")
            case .unmapped: other = Requirement(issue: "example/unknown#23", outcome: .mergedDelivery)
            }
            let first = Candidate(item: "example/review#7", requirements: [term], order: 1)
            let second = Candidate(item: "https://github.com/example/review/pull/7", requirements: [other], order: 2)
            let independent = Candidate(item: "example/review#10", requirements: [], order: 3)
            let permission = try f.delegate([first, second, independent])
            let select = try f.delegated(permission)
            if state == .changedWinner {
                f.repository = rankingReads(.reopened)
                let alternate = try f.prepare(select).decide()
                try #require(alternate.selection?.candidate == independent && alternate.evidence.observations.count == 3)
                let checks = alternate.evidence.observations[1].prerequisites
                try #require(checks.count == 1)
                reopened = checks[0]
            }
            f.repository = rankingReads(state)
            let proposal = try f.prepare(select).decide()
            let visits = proposal.input.findings.observed
            try #require(visits.map(\.value.target.number) == [7, 7, 10])
            try #require(visits[0].progress.dependencies[term.issue]?.closed == true)
            let sample = visits[1].progress.dependencies[term.issue]
            if state == .independent || state == .unmapped {
                try #require(sample == nil)
            } else {
                try #require(sample?.closed == (state != .reopened))
                try #require(sample?.pullReadOrder == nil)
            }
            guard case .recorded(let reply, let records) = try f.environment.persist(proposal) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(saved.nativeBlockers == [0, 0, nil] && saved.deliveryConflicts == nil)
            try #require(reply.kind == .committed && records.selections.count == 1)
            let winner = try #require(records.selections.first)
            try #require(winner.candidate == (state == .reopened ? independent : first))
            try #require(saved.selection == winner.id && reply.reference == winner.id.uuidString)
            try #require(records.uses == [GrantUse(grant: permission, operation: winner.id, at: f.time)])
        }
    }
}

extension DispatchTransactions {
    @Test(arguments: [false, true])
    func aFirstSelectionCanHoldConflictingReadsOfOneDelivery(_ conflict: Bool) throws {
        try checkVisit("direct shared delivery \(conflict)") { f in
            f.repository = sharedDelivery(conflict)
            try f.register()
            let terms = [pinned(23), pinned(24, pull: 9)]
            let candidate = Candidate(item: AdmissionFixture.item.item, requirements: terms)
            let order = try Choice(expected: f.expected, project: "review", candidate: candidate)
            let proposal = try f.prepare(.select(order)).decide()
            let read = try #require(proposal.input.findings.observed.first)
            let disagreement = read.deliveryConflict(in: read.value)
            try #require(disagreement?.fact == (conflict ? .base : nil))
            guard case .recorded(let reply, let records) = try f.environment.persist(proposal) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            let selected = try #require(records.selections.first)
            try #require(reply.kind == .committed && saved.selection == selected.id)
            try #require(selected.revision == 1 && !selected.ready && selected.gap == (conflict ? .identity : nil))
            try #require(saved.gap == selected.gap && records.uses.isEmpty)
            let checks = selected.observation.prerequisites
            try #require(checks.map(\.verified) == [false, true, false])
            try #require(checks.compactMap(\.delivery?.id) == ["pull-9", "pull-9"])
        }
    }

    enum LaterProof: CaseIterable { case retained, conflictLast, renominated, missingBacklink }

    @Test(arguments: LaterProof.allCases)
    func anUnchangedAliasPreservesTheProofHeldByAConflict(_ path: LaterProof) throws {
        let conflict = path != .missingBacklink
        try checkVisit("unchanged proof \(path)", valid: path != .renominated, alter: { db, facts in
            if path == .renominated {
                try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23)] }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23, 24, 25])
            try f.refresh()
            let terms = [pinned(23), pinned(24, pull: 9)]
            let unchanged = linkedRepository(verified: [23, 24], pending: [25])
            f.repository = unchanged
            let verify = try Refresh(selection: f.selection.id, revision: 2, requirements: terms)
            try #require(f.submit(.refresh(verify)).kind == .committed)
            let before = try f.selection
            try #require(before.revision == 3)
            let changed = sharedDelivery(conflict)
            let first = path == .conflictLast ? unchanged : changed
            let second = path == .conflictLast ? changed : unchanged
            let saved = try visitAliases(&f, first: first, second: second)
            let expected = [[false, true, false], [true, true, false]]
            let sequence = path == .conflictLast ? Array(expected.reversed()) : expected
            try #require(saved.observations.map { $0.prerequisites.map(\.verified) } == sequence)
            let after = try f.selection
            try #require(after.gap == (conflict ? .identity : .observation) && after.revision == (conflict ? 4 : 5))
            try #require(after.observation.prerequisites.map(\.verified) == [true, true, false])
            if conflict { try #require(after.observation == before.observation) }
            let premature = Refresh(selection: after.id, revision: after.revision, requirements: [pinned(23)])
            try #require(f.prepare(.refresh(premature)).findings.rejection == .stale)
            try requestProof(25, for: after, in: &f)
        }
    }
}

extension DispatchTransactions {
    enum StoredMerge: CaseIterable { case explicit, omitted, contradictory }

    // The ordinary observer supplies the merge. This synthetic read keeps the
    // canonical evidence intact while omitting the optional field on one check.
    private func mergeReads(omitting: Bool, alias: Candidate) -> RepositoryClient {
        let verified = linkedRepository(verified: [22, 23])
        let changed = changingBase(verified)
        return RepositoryClient(register: verified.register, observe: { project, item, all, progress in
            if item.pullRequest != nil { return try changed.observe(project, item, all, &progress) }
            var value = try verified.observe(project, item, all, &progress)
            progress?.listingReadOrder = nil
            if omitting { value.prerequisites[0].delivery?.merge = nil }
            if item.item == alias.item {
                let term = pinned(23, pull: 8)
                let ref = Check.Delivery(item: "example/review#8", id: "pull-8", head: nil)
                var pending = Check.pendingDelivery(term.issue, issueID: "issue-23",
                                                   reason: "The expected linked delivery is unverified.")
                pending.delivery = ref
                value.prerequisites[1] = pending
                progress?.dependencies[term.issue]?.delivery = ref
                progress?.dependencies[term.issue]?.rejectedHead = term.head
            }
            return value
        })
    }

    @Test(arguments: StoredMerge.allCases)
    func aSyntheticMergeOmissionCanAffectTheNextAliasInTheBatch(_ path: StoredMerge) throws {
        let omitted = path == .omitted
        try checkVisit("synthetic merge \(path)", valid: path != .contradictory, alter: { db, facts in
            if path == .contradictory {
                try changeVisits(db, at: facts.revision) { _, observations, _, _ in
                    let check = observations[0].prerequisites[0]
                    let delivery = try #require(check.delivery)
                    let merge = try delivery.verifiedMerge(in: check.evidence)
                    try #require(delivery.merge == merge && merge != AdmissionFixture.head)
                    observations[0].prerequisites[0].delivery?.merge = AdmissionFixture.head
                }
            }
        }) { f in
            let terms = [pinned(22)]
            let original = Candidate(item: "example/review#7", requirements: terms)
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: terms)
            let paired = Candidate(item: "https://github.com/example/review/issues/17",
                                   pullRequest: alias.item, requirements: terms)
            f.repository = linkedRepository(verified: [22])
            try f.register()
            try f.select(original)
            try #require(f.submit(.admit(f.allowAdmission())).kind == .committed)
            f.repository = linkedRepository(verified: [22], pending: [23])
            try f.refresh()
            f.repository = linkedRepository(verified: [22, 23])
            let proof = try Refresh(selection: f.selection.id, revision: 2, requirements: [pinned(23, pull: 8)])
            try #require(f.submit(.refresh(proof)).kind == .committed)
            let before = try f.selection
            try #require(before.revision == 3 && before.ready)
            let grant = try f.delegate([original, alias, paired])
            f.repository = mergeReads(omitting: omitted, alias: alias)
            let proposal = try f.prepare(f.delegated(grant)).decide()
            let raw = try #require(proposal.rechecked.first?.selection)
            let checks = raw.observation.prerequisites
            try #require(raw.gap == .identity && raw.revision == 5)
            try #require(checks.map(\.verified) == [true, omitted])
            let first = try #require(checks.first)
            let pin = try #require(first.delivery)
            try #require(pin.merge == (omitted ? nil : AdmissionFixture.tree))
            try #require(try pin.verifiedMerge(in: first.evidence) == AdmissionFixture.tree)
            guard case .recorded(let reply, _) = try f.environment.persist(proposal) else { throw DuskError.stale }
            let evidence = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && evidence.observations.count == 3)
            try #require(evidence.observations[1].prerequisites.map(\.verified) == [true, false])
            try #require(evidence.observations[2].target.base != before.target.base)
            let stored = try f.selection
            try #require(stored.observation.prerequisites.first?.delivery?.merge == AdmissionFixture.tree)
            try #require(stored.observation.prerequisites.map(\.verified) == [true, omitted])
        }
    }
}

extension DispatchTransactions {
    enum LateBlocker: CaseIterable { case pending, removed, newerProof }

    @Test(arguments: LateBlocker.allCases)
    func aStalePlainRefreshRetainsTheNewlyObservedBlocker(_ path: LateBlocker) throws {
        try checkVisit("stale pending \(path)", valid: path != .removed, alter: { db, facts in
            if path == .removed {
                try editSelection(db, facts.selections[0].id) { selection in
                    try #require(selection.observation.prerequisites.map(\.issueID) == ["issue-23"])
                    selection.observation.prerequisites.removeFirst()
                }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let assigned = try f.records
            let operation = try #require(assigned.intents.first?.operation)
            try #require(assigned.uses.count == 2 && assigned.dispatchAllowed(operation, at: f.time))
            let id = assigned.selections[0].id
            let refresh = Change.refresh(Refresh(selection: id))
            var delayed = f
            delayed.repository = pendingRepository(listing: [23])
            let earlier = try delayed.prepare(refresh)
            let sample = try #require(earlier.findings.observed.first)
            try #require(sample.progress.blockers == [pinned(23).issue: "issue-23"])
            try #require(sample.value.prerequisites.map(\.verified) == [false])
            if path == .newerProof {
                f.repository = delayed.repository
                try f.refresh()
                try nominateListed(&f, [23])
            } else {
                try f.refresh()
                try #require(f.selection == assigned.selections[0])
            }
            let current = try f.records
            guard case .recorded(let reply, let retained) = try f.environment.persist(earlier.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            try #require(saved.sourceRevision == assigned.revision && saved.sourceRevision < current.revision)
            try #require(saved.observations == [sample.value])
            let choice = try retained.selection(id)
            let verified = path == .newerProof
            try #require(choice.revision == (verified ? 3 : 2) && choice.gap == nil)
            try #require(choice.observation.prerequisites.map(\.issueID) == ["issue-23"])
            try #require(choice.observation.prerequisites.map(\.verified) == [verified])
            try #require(retained.dispatchAllowed(operation, at: f.time) == verified)
            try #require(retained.intents == assigned.intents && retained.uses == assigned.uses)
            try #require(retained.dispatch.attempts.isEmpty)
        }
    }

    enum ExplicitDelivery: CaseIterable { case original, correctedHead, unspecified, switched, rejectedBeforeFetch }

    @Test(arguments: ExplicitDelivery.allCases)
    func anOpenIssueKeepsTheExplicitDeliveryBeforeAnyLookup(_ path: ExplicitDelivery) throws {
        try checkVisit("original nomination \(path)", valid: path != .switched, alter: { db, facts in
            if path == .switched {
                try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23, pull: 9)] }
            }
        }) { f in
            f.repository = pendingRepository(listing: [23])
            try f.register()
            let nomination = pinned(23, pull: 8)
            var original = nomination
            if path == .correctedHead { original.head = AdmissionFixture.tree }
            if path == .unspecified { original = Requirement(issue: nomination.issue, outcome: .mergedDelivery) }
            try f.select(Candidate(item: AdmissionFixture.item.item, requirements: [original]))
            let first = try f.selection
            let check = try #require(first.observation.prerequisites.first)
            try #require(!check.verified && check.delivery == nil && check.issueID == "issue-23")
            try #require(first.revision == 1 && first.candidate.requirements == [original])
            f.repository = incompleteProof(try #require(first.observation.issue), at: .early)
            let other = Refresh(selection: first.id, revision: 1, requirements: [pinned(23, pull: 9)])
            let attempted = try f.prepare(.refresh(other))
            let unbound = path == .unspecified
            try #require(attempted.findings.rejection == (unbound ? nil : .stale))
            let same = Refresh(selection: first.id, revision: 1, requirements: [nomination])
            let request = path == .rejectedBeforeFetch || unbound ? other : same
            let reply = try f.submit(.refresh(request))
            let evidence = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && evidence.observations.isEmpty)
            if path == .rejectedBeforeFetch {
                try #require(evidence.interruptedIssues == nil && evidence.gap == nil)
                try #require(f.selection == first)
            } else {
                try #require(evidence.interruptedIssues?[first.id]?.number == 7 && evidence.gap == .observation)
                let held = try f.selection
                try #require(held.revision == 2 && held.candidate == first.candidate)
                try #require(held.observation == first.observation && held.gap == .observation)
                if path == .correctedHead {
                    f.repository = linkedRepository(verified: [23])
                    let correction = Refresh(selection: first.id, revision: 2, requirements: [nomination])
                    try #require(f.submit(.refresh(correction)).kind == .committed)
                    let verified = try f.selection
                    try #require(verified.ready && verified.candidate.requirements == [nomination])
                }
            }
            let facts = try f.records
            try #require(facts.tasks.isEmpty && facts.uses.isEmpty && facts.intents.isEmpty)
        }
    }
}

extension DispatchTransactions {
    /// Return the late reply after a separate refusal advances the store.
    /// The intervening command does not change any selection or permission.
    private func refuseAfterUnrelatedWrite(_ input: Prepared, in f: inout AdmissionFixture) throws -> Evidence {
        f.time += 1
        try #require(f.submit(.revoke(Revocation(grant: UUID()))).kind == .refused)
        let intervening = try f.records
        try #require(intervening.selections == input.current.selections)
        try #require(intervening.grants == input.current.grants && intervening.uses == input.current.uses)
        f.time += 1
        guard case .recorded(let reply, let latest) = try f.environment.persist(input.decide()) else {
            throw DuskError.stale
        }
        let saved = try savedEvidence(f, for: reply)
        try #require(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
        try #require(saved.sourceRevision == input.current.revision && latest.revision == input.current.revision + 2)
        try #require(latest.grants == intervening.grants && latest.uses == intervening.uses)
        try #require(latest.intents == intervening.intents && latest.dispatch.attempts.isEmpty)
        return saved
    }

    private func unmappedBlocker(listed: Bool) -> RepositoryClient {
        let source = linkedRepository()
        return RepositoryClient(register: source.register, observe: { project, candidate, all, progress in
            var value = try source.observe(project, candidate, all, &progress)
            let key = "example/unmapped#22"
            let id = listed ? "unmapped-22" : nil
            if let id {
                progress?.blockers[key] = id
            } else if !candidate.requirements.contains(where: { $0.issue == key }) {
                throw DuskError.invalidInput
            }
            value.prerequisites = [.pendingDelivery(key, issueID: id, reason: "Missing verified project mapping.")]
            return value
        })
    }

    enum ReducedAlias: CaseIterable { case directFirst, issueFirst, changedReason, premature }

    @Test(arguments: ReducedAlias.allCases)
    func repeatedAliasesKeepTheDetailedPendingReason(_ path: ReducedAlias) throws {
        try checkVisit("reduced aliases \(path)", valid: path != .premature, alter: { db, facts in
            if path == .premature { try changeAmendment(db, at: facts.revision) { $0.revision = 1 } }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            let initial = try f.selection
            let alias = Candidate(item: "https://github.com/example/review/issues/17",
                                  pullRequest: "https://github.com/example/review/pull/7", requirements: [])
            let roster = path == .issueFirst ? [alias, AdmissionFixture.item] : [AdmissionFixture.item, alias]
            let grant = try f.delegate(roster, until: 111)
            let mapped = path == .changedReason
            let source = mapped ? pendingRepository(listing: [22]) : unmappedBlocker(listed: true)
            f.repository = source
            f.time = 110
            let input = try f.prepare(f.delegated(grant))
            try #require(input.findings.observed.map(\.candidate) == roster)
            f.time = 111
            guard case .recorded(let reply, let current) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            let reduced = try current.selection(initial.id)
            let check = try #require(reduced.observation.prerequisites.first)
            try #require(reply.kind == .refused && reply.message == DuskError.authority.rawValue)
            try #require(saved.sourceRevision == current.revision - 1 && saved.rechecked == [initial.id])
            try #require(saved.observations.map(\.prerequisites) == [[check], [check]])
            try #require(check.evidence == (mapped ? "Blocking issue is open." : "Missing verified project mapping."))
            try #require(check.issueID == (mapped ? "issue-22" : "unmapped-22"))
            try #require(reduced.revision == 2 && reduced.gap == nil && current.uses == input.current.uses)

            f.time = 112
            f.repository = mapped ? pendingRepository(listing: [], closed: [22]) : unmappedBlocker(listed: false)
            let refresh = Change.refresh(Refresh(selection: initial.id))
            let next = try f.submit(refresh)
            let lookup = try savedEvidence(f, for: next)
            try #require(next.kind == .committed && lookup.observations.count == 1)
            let detailed = try f.selection
            if mapped {
                try #require(detailed.observation.prerequisites.first?.evidence == "Closure alone does not verify delivery.")
            } else {
                try #require(lookup.observations[0].prerequisites.first?.issueID == nil && detailed == reduced)
                f.repository = source
            }
            try f.refresh()
            try #require(f.selection == detailed)
            try #require(detailed.revision == (mapped ? 3 : 2))
            let proof = Requirement(issue: check.requirement, outcome: .mergedDelivery,
                                    delivery: mapped ? "example/review#23" : "example/unmapped#23",
                                    head: AdmissionFixture.head)
            let amend = Refresh(selection: initial.id, revision: detailed.revision, requirements: [proof])
            f.repository = incompleteProof(try #require(initial.observation.issue), at: .early)
            let refused = try f.submit(.refresh(amend))
            let interruption = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && interruption.interruptedIssues?[initial.id]?.number == 7)
            let final = try f.selection
            try #require(final.revision == detailed.revision + 1 && final.gap == .observation)
            try #require(final.observation == detailed.observation)
        }
    }

    enum DelayedProof: CaseIterable { case refused, omitted, newerProof }

    @Test(arguments: DelayedProof.allCases)
    func aFailedAmendmentRetainsOnlyTheNewListing(_ path: DelayedProof) throws {
        try checkVisit("reduced listing \(path)", valid: path != .omitted, alter: { db, facts in
            if path == .omitted {
                try editSelection(db, facts.selections[0].id) { selection in
                    try #require(selection.observation.prerequisites.last?.issueID == "issue-24")
                    selection.observation.prerequisites.removeLast()
                }
            }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            let assigned = try f.records
            let operation = try #require(assigned.intents.first?.operation)
            f.repository = pendingRepository(listing: [23])
            try f.refresh()
            let before = try f.selection
            try #require(before.revision == 2 && before.candidate.requirements.isEmpty)
            f.repository = pendingRepository(listing: [23, 24])
            let amendment = Refresh(selection: before.id, revision: 2, requirements: [pinned(23, pull: 11)])
            let input = try f.prepare(.refresh(amendment))
            let sample = try #require(input.findings.observed.first)
            try #require(sample.value.prerequisites.map(\.evidence) == Array(repeating: "Blocking issue is open.", count: 2))
            let proposal = input.decide()
            let placeholder = try #require(proposal.selection?.observation.prerequisites.last)
            try #require(proposal.selection?.gap == .held && placeholder.issueID == "issue-24")
            try #require(placeholder.evidence == "Listed blocker needs delivery evidence.")
            let saved: Evidence
            if path == .newerProof {
                try f.refresh()
                try nominateListed(&f, [23, 24])
                let confirmed = try f.selection
                guard case .recorded(let late, _) = try f.environment.persist(proposal) else { throw DuskError.stale }
                saved = try savedEvidence(f, for: late)
                try #require(late.kind == .refused && late.message == DuskError.stale.rawValue)
                try #require(confirmed.revision == 4 && confirmed.ready)
                try #require(f.selection == confirmed)
            } else {
                saved = try refuseAfterUnrelatedWrite(input, in: &f)
                let held = try f.selection
                try #require(held.revision == 3 && held.gap == .held)
                try #require(held.observation.prerequisites == before.observation.prerequisites + [placeholder])
            }
            try #require(saved.observations == [sample.value] && saved.sourceRevision == input.current.revision)
            let final = try f.records
            try #require(final.intents == assigned.intents && final.uses == assigned.uses)
            try #require(final.dispatchAllowed(operation, at: f.time) == (path == .newerProof))
        }
    }
}

extension DispatchTransactions {
    enum HeldTerms: CaseIterable { case amended, repeated, interrupted, admitted, uncounted }

    @Test(arguments: HeldTerms.allCases)
    func capacityRefusalKeepsTheTermsOfACompletedAmendment(_ path: HeldTerms) throws {
        try checkVisit("capacity terms \(path)", valid: path != .uncounted, alter: { db, facts in
            if path == .uncounted { try editSelection(db, facts.selections[0].id) { $0.revision = 2 } }
        }) { f in
            let source = pendingRepository(listing: [])
            let full = pendingRepository(listing: Array(100...131))
            if path == .admitted {
                f.repository = source
                try f.admit()
                f.repository = full
                try f.refresh()
            } else {
                f.repository = full
                try f.register()
                try f.select()
            }
            let original = try f.selection
            let issue = try #require(original.observation.issue)
            try #require(original.revision == (path == .admitted ? 2 : 1))
            try #require(original.observation.prerequisites.count == 32 && original.candidate.requirements.isEmpty)
            f.repository = interruptedPeer(7, issue: issue, blockers: [pinned(132).issue: "issue-132"], completing: source)
            try #require(f.submit(.refresh(Refresh(selection: original.id))).kind == .refused)
            let held = try f.selection
            try #require(held.revision == original.revision + 1 && held.gap == .prerequisiteLimit)
            let terms = [pinned(100, pull: 11)]
            let request = Refresh(selection: held.id, revision: held.revision, requirements: terms)
            f.repository = path == .interrupted ? incompleteProof(issue, at: .early) : source
            let reply = try f.submit(.refresh(request))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.gap == .prerequisiteLimit)
            let changed = try f.selection
            try #require(changed.gap == .prerequisiteLimit && changed.observation == held.observation)
            if path == .interrupted {
                try #require(saved.observations.isEmpty && saved.interruptedIssues?[held.id]?.number == 7)
                try #require(changed == held)
            } else {
                try #require(saved.observations == [held.observation])
                if path == .admitted {
                    try #require(changed == held)
                    try #require(f.task.prerequisites.isEmpty)
                } else {
                    try #require(changed.candidate.requirements == terms && changed.revision == 3)
                }
            }
            if path == .repeated {
                let repeatRequest = Refresh(selection: held.id, revision: changed.revision, requirements: terms)
                let again = try f.submit(.refresh(repeatRequest))
                let detail = try savedEvidence(f, for: again)
                try #require(again.kind == .refused && detail.observations == [held.observation])
                try #require(f.selection == changed)
            }
        }
    }

    enum HeldDelivery: CaseIterable { case interrupted, reversed, missingBacklink, premature }

    @Test(arguments: HeldDelivery.allCases)
    func aLaterInterruptionPreservesTheEarlierDeliveryDecision(_ path: HeldDelivery) throws {
        try checkVisit("interrupted shared delivery \(path)", valid: path != .premature, alter: { db, facts in
            if path == .premature { try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23)] } }
        }) { f in
            f.repository = linkedRepository()
            try f.admit()
            f.repository = pendingRepository(listing: [23, 24, 25])
            try f.refresh()
            f.repository = linkedRepository(verified: [23, 24], pending: [25])
            let terms = [pinned(23), pinned(24, pull: 9)]
            let confirm = try Refresh(selection: f.selection.id, revision: 2, requirements: terms)
            try #require(f.submit(.refresh(confirm)).kind == .committed)
            let confirmed = try f.selection
            try #require(confirmed.revision == 3 && confirmed.gap == nil)
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            let roster = path == .reversed ? [AdmissionFixture.item, alias] : [alias, AdmissionFixture.item]
            let grant = try f.delegate(roster)
            let conflict = path != .missingBacklink
            let source = sharedDelivery(conflict)
            f.repository = RepositoryClient(register: source.register, observe: { project, item, all, progress in
                guard item.item == alias.item else { throw DuskError.observation }
                return try source.observe(project, item, all, &progress)
            })
            let input = try f.prepare(f.delegated(grant))
            let failedFirst = path == .reversed
            try #require(input.findings.observed.count == (failedFirst ? 0 : 1))
            try #require(input.findings.failedCandidate == AdmissionFixture.item && input.findings.gap == .observation)
            if let visit = input.findings.observed.first {
                try #require(visit.deliveryConflict(in: visit.value)?.fact == (conflict ? .base : nil))
            }
            guard case .recorded(let reply, let current) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.observations == input.findings.observed.map(\.value))
            try #require(saved.interruptedIssues == nil && current.uses == input.current.uses)
            let held = try current.selection(confirmed.id)
            try #require(held.revision == (failedFirst ? 4 : 5) && held.gap == .observation)
            let checks = held.observation.prerequisites
            try #require(checks.map(\.verified) == [conflict, true, false])
            try #require(checks.prefix(2).map(\.delivery?.id) == ["pull-9", "pull-9"])
            if conflict { try #require(held.observation == confirmed.observation) }
            // A failure on the first alias stops discovery. A later conflict needs a new command.
            var latest = held
            if failedFirst {
                f.repository = source
                let retry = try f.submit(.refresh(Refresh(selection: held.id)))
                latest = try f.selection
                try #require(retry.kind == .refused && latest.gap == .identity && latest.revision == 5)
                try #require(latest.observation == confirmed.observation)
            }
            let amend = Refresh(selection: held.id, revision: latest.revision, requirements: [pinned(23)])
            try #require(f.prepare(.refresh(amend)).findings.rejection == (conflict ? .stale : nil))
            try requestProof(25, for: latest, in: &f)
        }
    }
}

extension DispatchTransactions {
    /// Issue 17 names the review. Its reverse link and the delivery for blocker 23
    /// are separate lookups, even if the reverse link now points to another pull.
    private func viaIssue(_ source: RepositoryClient, pull: Int = 7) -> RepositoryClient {
        RepositoryClient(register: source.register, observe: { project, candidate, all, progress in
            guard candidate.item == "example/review#17" else { throw DuskError.invalidInput }
            let order = RepositoryClient.nextRead()
            let resolved = Candidate(item: "example/review#\(pull)", requirements: candidate.requirements)
            defer {
                progress?.reverseIssue = ("issue-17", 17)
                progress?.reverseReadOrder = order
                progress?.resolvedPull = ("pull-\(pull)", pull)
            }
            return try source.observe(project, resolved, all, &progress)
        })
    }

    private func pendingDelivery(_ f: inout AdmissionFixture, byIssue: Bool = false) throws -> Selection {
        if byIssue {
            f.repository = viaIssue(linkedRepository())
            try f.register()
            try f.select(Candidate(item: "example/review#17", requirements: []))
            try #require(f.submit(.admit(f.allowAdmission())).kind == .committed)
        } else {
            f.repository = linkedRepository()
            try f.admit()
        }
        let source = pendingRepository(listing: [23])
        f.repository = byIssue ? viaIssue(source) : source
        try f.refresh()
        let selection = try f.selection
        try #require(selection.revision == 2 && selection.gap == nil && selection.candidate.requirements.isEmpty)
        try #require(selection.reverseIssueNumber == (byIssue ? 17 : nil))
        try #require(selection.observation.prerequisites.map(\.issueID) == ["issue-23"])
        try #require(selection.observation.prerequisites[0].delivery == nil)
        return selection
    }

    enum ReturnedLookup: CaseIterable { case interrupted, reverseLinkChanged, stale, changedBase }

    @Test(arguments: ReturnedLookup.allCases, [false, true])
    func theReturnedDeliveryMustMatchTheRequestedPull(_ path: ReturnedLookup, _ substituted: Bool) throws {
        try checkVisit("returned delivery \(path) \(substituted)", valid: !substituted, alter: { db, facts in
            if substituted {
                try changeAmendment(db, at: facts.revision - 1) { $0.requirements = [pinned(23, pull: 12)] }
            }
        }) { f in
            let partial = path == .interrupted || path == .reverseLinkChanged
            let first = try pendingDelivery(&f, byIssue: partial)
            let issue = try #require(first.observation.issue)
            let number = path == .reverseLinkChanged ? 10 : 7
            if partial {
                f.repository = viaIssue(incompleteProof(issue, at: .backlink, pull: number), pull: number)
            } else {
                let proof = linkedRepository(verified: [23])
                let source = path == .changedBase ? changingBase(proof) : proof
                f.repository = RepositoryClient(register: source.register, observe: { project, item, all, progress in
                    let result = try source.observe(project, item, all, &progress)
                    // The lookup records the object before the backlink check. Only the
                    // completed result binds the verified head and merge to that object.
                    let key = pinned(23).issue
                    guard let link = progress?.dependencies[key]?.delivery else { throw DuskError.invalidInput }
                    progress?.dependencies[key]?.delivery = .init(item: link.item, id: link.id, head: nil)
                    return result
                })
            }
            let terms = [pinned(23, pull: 11)]
            let request = Refresh(selection: first.id, revision: 2, requirements: terms)
            let saved: Evidence
            if path == .stale {
                let input = try f.prepare(.refresh(request))
                saved = try refuseAfterUnrelatedWrite(input, in: &f)
                try #require(saved.selection == nil && saved.rechecked == [first.id])
            } else {
                let reply = try f.submit(.refresh(request))
                try #require(reply.kind == .refused)
                saved = try savedEvidence(f, for: reply)
            }
            if partial {
                let read = try #require(saved.interruptedIssues?[first.id])
                try #require(read.number == number && saved.observations.isEmpty)
                try #require(read.dependencies[pinned(23).issue]?.delivery?.id == "pull-11")
            } else {
                let check = try #require(saved.observations.first?.prerequisites.first)
                try #require(check.verified && check.delivery?.id == "pull-11")
                try #require(check.delivery?.head == AdmissionFixture.head)
            }
            let retained = try f.selection
            let pending = try #require(retained.observation.prerequisites.first)
            try #require(retained.revision == 3 && !pending.verified && pending.delivery?.head == nil)
            try #require(pending.delivery?.id == (number == 7 ? "pull-11" : nil))
            try #require(retained.gap == (partial ? .observation : (path == .stale ? nil : .identity)))
            let again = incompleteProof(issue, at: number == 7 ? .early : .backlink)
            f.repository = partial ? viaIssue(again) : again
            let retry = Refresh(selection: first.id, revision: 3, requirements: terms)
            let late = try f.submit(.refresh(retry))
            let followUp = try savedEvidence(f, for: late)
            try #require(late.kind == .refused && followUp.interruptedIssues?[first.id]?.number == 7)
            let end = try f.selection
            try #require(end.gap == .observation && end.revision == (path == .interrupted ? 3 : 4))
            try #require(end.observation.prerequisites.first?.delivery?.id == "pull-11")
        }
    }

    enum ReducedLookup: CaseIterable { case identified, correctedHead, substituted, failedPull }

    @Test(arguments: ReducedLookup.allCases)
    func anInterruptedNominationOnlyBindsAnIdentifiedObject(_ path: ReducedLookup) throws {
        try checkVisit("reduced nomination \(path)", valid: path != .substituted, alter: { db, facts in
            if path == .substituted {
                try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23, pull: 12)] }
            }
        }) { f in
            let first = try pendingDelivery(&f)
            let issue = try #require(first.observation.issue)
            let identified = path != .failedPull
            f.repository = incompleteProof(issue, at: identified ? .backlink : .pull)
            let term = pinned(23, pull: 11)
            let request = Refresh(selection: first.id, revision: 2, requirements: [term])
            let input = try f.prepare(.refresh(request))
            let saved = try refuseAfterUnrelatedWrite(input, in: &f)
            let detail = try #require(saved.interruptedIssues?[first.id]?.dependencies[term.issue])
            try #require(detail.failedItem == (identified ? nil : term.delivery))
            try #require(detail.delivery?.id == (identified ? "pull-11" : nil))
            let held = try f.selection
            let check = try #require(held.observation.prerequisites.first)
            try #require(held.revision == 3 && held.gap == .observation && !check.verified)
            try #require(check.delivery?.id == detail.delivery?.id && check.delivery?.head == nil)
            f.repository = incompleteProof(issue, at: .early)
            let replacement = pinned(23, pull: 12)
            let switchPull = Refresh(selection: first.id, revision: 3, requirements: [replacement])
            try #require(f.prepare(.refresh(switchPull)).findings.rejection == (identified ? .stale : nil))
            var next = identified ? term : replacement
            if path == .correctedHead { next.head = AdmissionFixture.tree }
            let reply = try f.submit(.refresh(Refresh(selection: first.id, revision: 3, requirements: [next])))
            let last = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && last.interruptedIssues?[first.id]?.number == 7)
            try #require(f.selection == held)
        }
    }
}

extension DispatchTransactions {
    enum LookupAuthority: CaseIterable { case headless, supplied, corrected }

    @Test(arguments: LookupAuthority.allCases)
    func aHeadlessDeliveryNeedsAnAmendmentBeforeVerification(_ path: LookupAuthority) throws {
        let label = "first verification \(path)"
        let prepare: (inout AdmissionFixture) throws -> Void = { f in
            let first = try pendingDelivery(&f)
            let issue = try #require(first.observation.issue)
            let term = pinned(23, pull: 11)
            var initial = term
            if path == .corrected { initial.head = AdmissionFixture.tree }
            f.repository = incompleteProof(issue, at: .backlink)
            let request = Refresh(selection: first.id, revision: 2, requirements: [initial])
            try #require(f.submit(.refresh(request)).kind == .refused)
            let identified = try f.selection
            let pin = try #require(identified.observation.prerequisites.first?.delivery)
            try #require(identified.revision == 3 && pin.id == "pull-11" && pin.head == nil)
            f.repository = incompleteProof(issue, at: .early)
            let proof = Refresh(selection: first.id, revision: 3, requirements: [term])
            try #require(f.submit(.refresh(proof)).kind == .refused)
            try #require(f.selection == identified)
            let source = linkedRepository(verified: [23])
            let plain = Change.refresh(Refresh(selection: first.id))
            if path == .headless {
                f.repository = injectingProof(term, into: source, listed: false)
                try #require(f.submit(plain).kind == .committed)
            } else {
                f.repository = source
                try #require(f.submit(.refresh(proof)).kind == .committed)
            }
            let verified = try f.selection
            let check = try #require(verified.observation.prerequisites.first)
            try #require(verified.revision == 4 && verified.ready && check.delivery?.head == term.head)
            f.repository = source
            try #require(f.submit(plain).kind == .committed)
            try #require(f.selection == verified)
        }
        if path == .headless {
            try checkUnsupportedLookup(label, prepare: prepare)
        } else {
            try checkVisit(label, prepare: prepare)
        }
    }

    /// Only the test observer sees the extra proof input. The request, stored terms
    /// and all earlier observations still describe what the caller supplied.
    private func injectingProof(_ term: Requirement, into source: RepositoryClient, listed: Bool) -> RepositoryClient {
        RepositoryClient(register: source.register, observe: { project, candidate, all, progress in
            var amended = candidate
            if listed {
                guard !candidate.requirements.contains(where: { $0.issue == term.issue }) else {
                    throw DuskError.invalidInput
                }
                amended.requirements.append(term)
            } else {
                guard let index = amended.requirements.firstIndex(where: { $0.issue == term.issue }),
                      amended.requirements[index].head == nil, amended.requirements[index].delivery == nil
                else { throw DuskError.invalidInput }
                amended.requirements[index] = term
            }
            let value = try source.observe(project, amended, all, &progress)
            if listed { progress?.blockers[term.issue] = "issue-24" }
            return value
        })
    }

    enum NewDelivery: CaseIterable { case pending, laterAmendment, unsolicited }

    @Test(arguments: NewDelivery.allCases)
    func aNewlyListedBlockerNeedsItsOwnProofInput(_ path: NewDelivery) throws {
        let label = "new delivery \(path)"
        let prepare: (inout AdmissionFixture) throws -> Void = { f in
            let first = try pendingDelivery(&f)
            let another = pinned(24, pull: 11)
            let proof = linkedRepository(verified: [23, 24])
            let extra = path == .unsolicited
            f.repository = extra ? injectingProof(another, into: proof, listed: true)
                                 : linkedRepository(verified: [23], pending: [24])
            let amend = Refresh(selection: first.id, revision: 2, requirements: [pinned(23, pull: 8)])
            let reply = try f.submit(.refresh(amend))
            let saved = try savedEvidence(f, for: reply)
            let after = try f.selection
            try #require(reply.kind == .committed && after.revision == 3 && after.candidate.requirements.isEmpty)
            try #require(saved.observations == [after.observation])
            try #require(after.observation.prerequisites.map(\.verified) == [true, extra])
            try #require(after.observation.prerequisites.map(\.delivery?.id) == ["pull-8", extra ? "pull-11" : nil])
            if path == .laterAmendment {
                f.repository = proof
                let next = Refresh(selection: first.id, revision: 3, requirements: [another])
                try #require(f.submit(.refresh(next)).kind == .committed)
                let verified = try f.selection
                try #require(verified.ready && verified.revision == 4)
                try f.refresh()
                try #require(f.selection == verified)
            }
        }
        if path == .unsolicited {
            try checkUnsupportedLookup(label, prepare: prepare)
        } else {
            try checkVisit(label, prepare: prepare)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func aPendingSiblingCannotBorrowAnAmendment(_ refusedAdmission: Bool, _ omitted: Bool) throws {
        try checkVisit("pending sibling \(refusedAdmission) \(omitted)", valid: !omitted, alter: { db, facts in
            if omitted {
                try changeAmendment(db, at: facts.revision - 1) { $0.requirements?.removeLast() }
            }
        }) { f in
            let first = try pendingDelivery(&f)
            let terms = [pinned(23, pull: 8), pinned(24, pull: 11)]
            f.repository = linkedRepository(verified: [23], pending: [24])
            let amend = Refresh(selection: first.id, revision: 2, requirements: [terms[0]])
            try #require(f.submit(.refresh(amend)).kind == .committed)
            let partial = try f.selection
            try #require(partial.revision == 3 && partial.observation.prerequisites.map(\.verified) == [true, false])
            f.repository = pendingRepository(listing: [23, 24])
            if refusedAdmission {
                let other = try Admission(expected: f.expected, selection: first.id, revision: 3, grant: UUID())
                let reply = try f.submit(.admit(other))
                try #require(reply.kind == .refused && reply.message == DuskError.conflict.rawValue)
            } else {
                try f.refresh()
            }
            let regressed = try f.selection
            try #require(regressed.revision == 4 && regressed.observation.prerequisites.map(\.verified) == [false, false])
            try #require(regressed.observation.prerequisites.map(\.delivery?.head) == [AdmissionFixture.head, nil])
            try interruptRefresh(&f)
            try #require(f.selection.revision == 5)
            f.repository = linkedRepository(verified: [23, 24])
            let both = Refresh(selection: first.id, revision: 5, requirements: terms)
            let reply = try f.submit(.refresh(both))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .committed && reply.revision == 10)
            try #require(saved.observations.first?.prerequisites.map(\.delivery?.id) == ["pull-8", "pull-11"])
            let confirmed = try f.selection
            try #require(confirmed.revision == 6 && confirmed.ready && confirmed.candidate.requirements.isEmpty)
            try interruptRefresh(&f)
            let final = try f.selection
            try #require(final.revision == 7 && final.observation == confirmed.observation)
        }
    }
}

extension DispatchTransactions {
    @Test(arguments: [false, true], [false, true])
    func aReducedRefreshKeepsItsOriginalRecipient(_ linked: Bool, _ redirected: Bool) throws {
        try checkVisit("reduced recipient \(linked) \(redirected)", valid: !redirected, alter: { db, facts in
            if redirected {
                let first = try #require(facts.selections.first { $0.target.number == 7 })
                let peer = try #require(facts.selections.first { $0.target.number == 9 })
                try redirectRefresh(db, at: facts.revision - (linked ? 1 : 0), from: first.id, to: peer.id)
            }
        }) { f in
            f.repository = linked ? linkedRepository() : independentPulls
            try f.admit()
            try f.select(Candidate(item: "example/review#9", requirements: []))
            let initial = try f.records
            let first = try #require(initial.selections.first { $0.target.number == 7 })
            let peer = try #require(initial.selections.first { $0.target.number == 9 })
            try #require(first.target.issueID == (linked ? "issue-17" : nil))
            try #require(peer.target.issueID == (linked ? "issue-19" : nil))
            let request: Refresh
            if linked {
                f.repository = pendingRepository(listing: [23])
                for id in [first.id, peer.id] {
                    try #require(f.submit(.refresh(Refresh(selection: id))).kind == .committed)
                }
                f.repository = linkedRepository(verified: [23])
                request = Refresh(selection: first.id, revision: 2, requirements: [pinned(23, pull: 11)])
            } else {
                f.repository = changingBase(independentPulls)
                request = Refresh(selection: first.id)
            }
            let input = try f.prepare(.refresh(request))
            let other = try input.current.selection(peer.id)
            try #require(other.revision == (linked ? 2 : 1))
            let saved = try refuseAfterUnrelatedWrite(input, in: &f)
            try #require(saved.selection == nil && saved.rechecked == [first.id])
            try #require(saved.observations.map(\.target.number) == [7])
            let after = try f.records
            try #require(after.selection(peer.id) == other)
            let held = try after.selection(first.id)
            if linked {
                try #require(held.revision == 3 && held.gap == nil)
                let pin = try #require(held.observation.prerequisites.first?.delivery)
                try #require(pin.id == "pull-11" && pin.head == nil)
                f.repository = incompleteProof(try #require(held.observation.issue), at: .early)
                let next = Refresh(selection: first.id, revision: 3, requirements: request.requirements)
                try #require(f.submit(.refresh(next)).kind == .refused)
                let final = try f.records
                try #require(final.selection(first.id).revision == 4)
                try #require(final.selection(peer.id) == other)
            } else {
                try #require(held.revision == 2 && held.gap == .identity)
                try #require(held.observation == first.observation && saved.holds[first.id.uuidString] == .identity)
            }
        }
    }
}

extension DispatchTransactions {
    enum ResolutionOrder: CaseIterable { case earlier, tied, later }

    // A bare number can resolve to an issue before its nominated pull fails
    // the backlink check. Only a strictly newer read settles that failure.
    @Test(arguments: [false, true], ResolutionOrder.allCases)
    func aBareNumberCanReachAnotherPullBeforeTheLinkFails(_ redirect: Bool, _ order: ResolutionOrder) throws {
        try checkVisit("bare resolution \(redirect) \(order)") { f in
            f.repository = linkedRepository()
            try f.admit()
            try #require(f.submit(f.assignment()).kind == .committed)
            f.repository = linkedRepository(pending: [22])
            try f.refresh()
            let before = try f.records
            let original = try #require(before.selections.first)
            let operation = try #require(before.intents.first?.operation)
            let target = original.target
            try #require(before.revision == 7 && original.revision == 2 && !original.ready)
            try #require(original.candidate == AdmissionFixture.item && original.reverseIssueNumber == nil)
            try #require(target.number == 7 && original.observation.prerequisites.first?.issueID == "issue-22")

            let proof = linkedRepository(verified: [22])
            var failing = f
            failing.repository = RepositoryClient(register: proof.register, observe: { _, item, _, progress in
                guard item.item == AdmissionFixture.item.item else { throw DuskError.invalidInput }
                let number = redirect ? 9 : 7
                var read = ObservationProgress(repository: 99, pullID: "pull-\(number)", number: number)
                read.barePull = (7, redirect ? nil : target.pullID)
                if redirect {
                    read.reverseIssue = ("issue-7", 7)
                }
                read.reverseReadOrder = RepositoryClient.nextRead()
                if redirect {
                    read.resolvedPull = ("pull-9", 9)
                }
                let base = target.base
                let head = target.head
                read.pullReadOrder = RepositoryClient.nextRead()
                read.pull = ((base.repository, base.name, base.branch, base.commit),
                             (head.repository, head.name, head.branch, head.commit), target.state)
                read.linkReadOrder = RepositoryClient.nextRead()
                progress = read
                throw DuskError.identity
            })
            let lookup = failing
            let tick = try #require(lookup.repository.sample)
            @Sendable func failure() throws -> Prepared {
                let beforeFetch = tick()
                let input = try lookup.prepare(.refresh(Refresh(selection: original.id)))
                let partial = try #require(input.findings.interruptedIssues[original.id])
                let reverse = try #require(partial.reverseReadOrder)
                let pull = try #require(partial.pullReadOrder)
                let link = try #require(partial.linkReadOrder)
                // Discovery takes the first tick for fetchStarted, then calls the observer.
                try #require(reverse == beforeFetch + 2 && reverse < pull && pull < link)
                return input
            }

            let early = try order == .earlier ? failure() : nil
            let overlap = LockIsolated<Prepared?>(nil)
            f.repository = RepositoryClient(register: proof.register, observe: { project, item, all, progress in
                let pull: UInt64
                let link: UInt64
                if order == .tied {
                    // Both fetches are open at the shared sample. A backlink tie
                    // comes after both pull reads. A redirect tie precedes the link.
                    let firstPull = redirect ? nil : RepositoryClient.nextRead()
                    let nested = try failure()
                    overlap.setValue(nested)
                    let partial = try #require(nested.findings.interruptedIssues[original.id])
                    pull = try #require(firstPull ?? partial.reverseReadOrder)
                    link = try redirect ? RepositoryClient.nextRead() : #require(partial.linkReadOrder)
                } else {
                    pull = RepositoryClient.nextRead()
                    link = RepositoryClient.nextRead()
                }
                let value = try proof.observe(project, item, all, &progress)
                progress?.pullReadOrder = pull
                progress?.linkReadOrder = link
                return value
            })
            let request = Refresh(selection: original.id, revision: 2, requirements: [pinned(22)])
            let supply = try f.prepare(.refresh(request))
            let observed = try #require(supply.findings.observed.first)
            let read = observed.progress
            let pull = try #require(read.pullReadOrder)
            let link = try #require(read.linkReadOrder)
            try #require(observed.fetchStarted < pull && pull < link)
            let confirmation = redirect ? pull : link
            let delayed = try order == .later ? failure() : #require(early ?? overlap.value)
            let failed = try #require(delayed.findings.interruptedIssues[original.id])
            let sample = try #require(redirect ? delayed.findings.unresolvedPulls[original.id] : failed.linkReadOrder)
            switch order {
            case .earlier: try #require(sample < confirmation)
            case .tied: try #require(sample == confirmation)
            case .later: try #require(sample > confirmation)
            }

            guard case .recorded(let accepted, let confirmed) = try f.environment.persist(supply.decide()),
                  case .recorded(let reply, let current) = try f.environment.persist(delayed.decide()) else {
                throw DuskError.stale
            }
            let proven = try confirmed.selection(original.id)
            let held = try current.selection(original.id)
            let saved = try savedEvidence(f, for: reply)
            let interrupted = try #require(saved.interruptedIssues?[original.id])
            let unsettled = order != .earlier
            try #require(accepted.kind == .committed && accepted.revision == 8)
            try #require(proven.ready && proven.revision == 3 && proven.target == target)
            try #require(proven.observation.prerequisites.first?.delivery?.id == "pull-8")
            try #require(reply.revision == 9 && reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            try #require(saved.sourceRevision == 7 && saved.observations.isEmpty)
            try #require(interrupted.number == (redirect ? 9 : 7) && interrupted.pullID == failed.pullID)
            try #require(interrupted.blockers.isEmpty && interrupted.dependencies.isEmpty)
            try #require(saved.rechecked == (unsettled ? [original.id] : []))
            try #require(saved.holds[original.id.uuidString] == (unsettled ? .identity : nil))
            try #require(held.target == target && held.observation == proven.observation)
            try #require(held.revision == (unsettled ? 4 : 3) && held.ready == !unsettled)
            try #require(current.dispatchAllowed(operation, at: 499) == !unsettled)
            try f.select(Candidate(item: "https://github.com/example/review/pull/7", requirements: []))
            let final = try f.records
            let settled = try final.selection(original.id)
            try #require(final.revision == 10 && settled.revision == (unsettled ? 5 : 3))
            try #require(settled.ready && settled.target == target && settled.observation == proven.observation)
            try #require(final.uses == before.uses && final.intents == before.intents && final.tasks == before.tasks)
            try #require([499, 500, 3720].map { final.dispatchAllowed(operation, at: $0) } == [true, false, false])
        }
    }

    enum PullFailure: CaseIterable { case requested, otherPull, otherRepository }

    @Test(arguments: PullFailure.allCases)
    func anExplicitPullFailureStillNamesTheRequestedItem(_ path: PullFailure) throws {
        try checkVisit("explicit failure \(path)", valid: path == .requested, alter: { db, facts in
            guard path != .requested else { return }
            let id = facts.selections[0].id
            try changeVisits(db, at: facts.revision) { e, _, _, _ in
                e.interruptedIssues?[id] = ObservationProgress(repository: path == .otherRepository ? 101 : 99,
                                                              number: path == .otherPull ? 9 : 7)
            }
        }) { f in
            let client = linkedRepository()
            f.repository = client
            try f.register()
            try f.select(Candidate(item: "https://github.com/example/review/pull/7", requirements: []))
            let original = try f.selection
            f.repository = RepositoryClient(register: client.register, observe: { _, _, _, progress in
                progress = ObservationProgress(repository: 99, number: 7)
                progress?.pullReadOrder = RepositoryClient.nextRead()
                throw DuskError.observation
            })
            let reply = try f.submit(.refresh(Refresh(selection: original.id)))
            let saved = try savedEvidence(f, for: reply)
            let failed = try #require(saved.interruptedIssues?[original.id])
            try #require(failed.repository == 99 && failed.number == 7 && failed.pullID == nil)
            try #require(reply.kind == .refused && saved.observations.isEmpty)
            let held = try f.selection
            try #require(held.revision == 2 && held.gap == .observation && held.target == original.target)
        }
    }
}

extension DispatchTransactions {
    enum FailedProof: CaseIterable { case unmerged, repeated, correctedHead, changedBase, substituted }

    @Test(arguments: FailedProof.allCases)
    func aRefusedProofCanStillIdentifyTheDelivery(_ path: FailedProof) throws {
        try checkVisit("identified refusal \(path)", valid: path != .substituted, alter: { db, facts in
            if path == .substituted {
                try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23, pull: 12)] }
            }
        }) { f in
            let limit = path != .changedBase && path != .substituted
            let term = pinned(limit ? 100 : 23, pull: 11)
            let original: Selection
            if limit {
                f.repository = linkedRepository()
                try f.admit()
                f.repository = pendingRepository(listing: Array(100...131))
                try f.refresh()
                let full = try f.selection
                let issue = try #require(full.observation.issue)
                try #require(full.revision == 2 && full.observation.prerequisites.count == 32)
                f.repository = interruptedPeer(7, issue: issue, blockers: [pinned(132).issue: "issue-132"],
                                               completing: f.repository)
                try #require(f.submit(.refresh(Refresh(selection: full.id))).kind == .refused)
                original = try f.selection
                try #require(original.gap == .prerequisiteLimit && original.revision == 3)
            } else {
                original = try pendingDelivery(&f)
            }

            let source = limit ? pendingRepository(listing: [], closed: [100], unmerged: term)
                               : changingBase(linkedRepository(verified: [23]))
            let object = Check.Delivery(item: "example/review#11", id: "pull-11", head: nil)
            f.repository = RepositoryClient(register: source.register, observe: { project, item, all, progress in
                guard item.requirements.contains(term) else { throw DuskError.invalidInput }
                let result = try source.observe(project, item, all, &progress)
                if !limit { progress?.dependencies[term.issue]?.delivery = object }
                return result
            })
            let request = Refresh(selection: original.id, revision: original.revision, requirements: [term])
            let input = try f.prepare(.refresh(request))
            if limit {
                let read = try #require(input.findings.observed.first)
                let detail = try #require(read.progress.dependencies[term.issue])
                let pull = try #require(detail.pullReadOrder)
                try #require(read.fetchStarted < detail.readOrder && detail.readOrder < pull)
                var previous = pull
                for number in 101...131 {
                    let next = try #require(read.progress.dependencies[pinned(number).issue])
                    try #require(next.readOrder > previous && next.pullReadOrder == nil)
                    previous = next.readOrder
                }
            }
            guard case .recorded(let reply, _) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            let returned = try #require(saved.observations.first?.prerequisites.first { $0.requirement == term.issue })
            try #require(reply.kind == .refused && saved.gap == (limit ? .prerequisiteLimit : .identity))
            try #require(returned.verified == !limit && returned.delivery?.id == object.id)
            var expected = original
            let slot = try #require(expected.observation.prerequisites.firstIndex { $0.requirement == term.issue })
            try #require(expected.observation.prerequisites[slot].delivery == nil)
            expected.observation.prerequisites[slot].delivery = object
            expected.gap = saved.gap
            expected.revision += 1
            let retained = try f.selection
            try #require(retained == expected && !retained.ready)
            if path == .unmerged { return }

            let issue = try #require(original.observation.issue)
            if path != .repeated { f.repository = incompleteProof(issue, at: .early) }
            let other = Refresh(selection: original.id, revision: retained.revision, requirements: [pinned(limit ? 100 : 23, pull: 12)])
            try #require(f.prepare(.refresh(other)).findings.rejection == .stale)
            var next = term
            if path == .correctedHead { next.head = AdmissionFixture.tree }
            let retry = Refresh(selection: original.id, revision: retained.revision, requirements: [next])
            let response = try f.submit(.refresh(retry))
            let detail = try savedEvidence(f, for: response)
            try #require(response.kind == .refused)
            if path == .repeated {
                try #require(detail.observations == saved.observations)
            } else {
                try #require(detail.interruptedIssues?[original.id]?.dependencies.isEmpty == true)
            }
            if limit {
                try #require(f.selection == retained)
            } else {
                expected.gap = .observation
                expected.revision += 1
                try #require(f.selection == expected)
            }
        }
    }
}

extension DispatchTransactions {
    private func confirmSharedPull(_ f: inout AdmissionFixture, listed: Bool) throws -> Selection {
        f.repository = linkedRepository()
        try f.admit()
        f.repository = pendingRepository(listing: listed ? [23, 24, 25] : [23, 24])
        try f.refresh()
        f.repository = linkedRepository(verified: [23, 24], pending: listed ? [25] : [])
        let terms = [pinned(23), pinned(24, pull: 9)]
        let request = try Refresh(selection: f.selection.id, revision: 2, requirements: terms)
        try #require(f.submit(.refresh(request)).kind == .committed)
        let confirmed = try f.selection
        try #require(confirmed.revision == 3 && confirmed.gap == nil)
        let checks = confirmed.observation.prerequisites
        try #require(checks.prefix(2).allSatisfy { $0.verified && $0.delivery?.id == "pull-9" })
        try #require(checks.count == (listed ? 3 : 2))
        return confirmed
    }

    enum RepeatedDispute: CaseIterable { case aliasFirst, bareFirst, missingBacklink, premature }

    @Test(arguments: RepeatedDispute.allCases)
    func successiveDisputesKeepEachRetainedProof(_ path: RepeatedDispute) throws {
        try checkVisit("successive disputes \(path)", valid: path != .premature, alter: { db, facts in
            if path == .premature { try changeAmendment(db, at: facts.revision) { $0.requirements = [pinned(23)] } }
        }) { f in
            let confirmed = try confirmSharedPull(&f, listed: true)
            let alias = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            let bare = AdmissionFixture.item
            let roster = path == .bareFirst ? [bare, alias] : [alias, bare]
            let grant = try f.delegate(roster)
            let before = try f.records
            let conflict = path != .missingBacklink
            let source = sharedDelivery(conflict)
            f.repository = RepositoryClient(register: source.register, observe: { project, item, all, progress in
                guard item.item == roster[0].item else { throw DuskError.observation }
                return try source.observe(project, item, all, &progress)
            })
            for revision in [5, 7] {
                let input = try f.prepare(f.delegated(grant))
                try #require(input.findings.observed.count == 1 && input.findings.failedCandidate == roster[1])
                let visit = try #require(input.findings.observed.first)
                try #require(visit.candidate == roster[0] && input.findings.gap == .observation)
                try #require(visit.deliveryConflict(in: visit.value)?.fact == (conflict ? .base : nil))
                guard case .recorded(let reply, let current) = try f.environment.persist(input.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: reply)
                try #require(reply.kind == .refused && saved.observations == [visit.value])
                try #require(saved.rechecked == [confirmed.id] && saved.holds[confirmed.id.uuidString] == .observation)
                try #require(current.grants == before.grants && current.uses == before.uses)
                let held = try current.selection(confirmed.id)
                try #require(held.revision == revision && held.gap == .observation)
                let checks = held.observation.prerequisites
                try #require(checks.map(\.verified) == [conflict, true, false])
                try #require(checks.prefix(2).map(\.delivery?.id) == ["pull-9", "pull-9"])
                if conflict { try #require(held.observation == confirmed.observation) }
            }
            let latest = try f.selection
            let request = Refresh(selection: latest.id, revision: 7, requirements: [pinned(23)])
            try #require(f.prepare(.refresh(request)).findings.rejection == (conflict ? .stale : nil))
            try requestProof(25, for: latest, in: &f)
            try #require(f.selection == latest)
        }
    }

    @Test(arguments: [false, true])
    func aDelayedConflictRetainsOnlyTheEvidenceItInstalled(_ conflict: Bool) throws {
        try checkVisit("delayed conflict \(conflict)") { f in
            let confirmed = try confirmSharedPull(&f, listed: false)
            f.repository = sharedDelivery(conflict)
            let input = try f.prepare(.refresh(Refresh(selection: confirmed.id)))
            let detail = try #require(input.findings.observed.first)
            try #require(detail.progress.blockers[pinned(25).issue] == "issue-25")
            try #require(detail.value.prerequisites.last?.evidence == "Blocking issue is open.")
            let proposed = try #require(input.decide().selection)
            let added = try #require(proposed.observation.prerequisites.last)
            try #require(added.issueID == "issue-25" && !added.verified)
            try #require(added.evidence == (conflict ? "Listed blocker needs delivery evidence." : "Blocking issue is open."))
            let saved = try refuseAfterUnrelatedWrite(input, in: &f)
            let held = try f.selection
            try #require(saved.observations == [detail.value] && saved.rechecked == [confirmed.id])
            try #require(held.revision == 4 && held.gap == .observation)
            try #require(saved.holds[confirmed.id.uuidString] == held.gap)
            try #require(held.observation.prerequisites == confirmed.observation.prerequisites + [added])
        }
    }
}

extension DispatchTransactions {
    enum AdmissionLookup: CaseIterable { case pending, supplied, injected }

    @Test(arguments: AdmissionLookup.allCases)
    func aRefusedAdmissionStillNeedsTheInputsForItsProof(_ path: AdmissionLookup) throws {
        let label = "repeat proof \(path)"
        let prepare: (inout AdmissionFixture) throws -> Void = { f in
            let first = try pendingDelivery(&f)
            let issue = try #require(first.observation.issue)
            let term = pinned(23, pull: 11)
            let proof = linkedRepository(verified: [23])
            f.repository = path == .supplied ? proof : incompleteProof(issue, at: .backlink)
            let amendment = Refresh(selection: first.id, revision: 2, requirements: [term])
            let reply = try f.submit(.refresh(amendment))
            try #require(reply.kind == (path == .supplied ? .committed : .refused))
            let before = try f.records
            let original = try before.selection(first.id)
            let pin = try #require(original.observation.prerequisites.first?.delivery)
            try #require(original.revision == 3 && pin.id == "pull-11")
            try #require(pin.head == (path == .supplied ? term.head : nil))
            switch path {
            case .pending: f.repository = pendingRepository(listing: [23], closed: [23])
            case .supplied: f.repository = proof
            case .injected: f.repository = injectingProof(term, into: proof, listed: false)
            }
            let repeatRequest = try Admission(expected: f.expected, selection: first.id, revision: 3, grant: UUID())
            let refused = try f.submit(.admit(repeatRequest))
            let evidence = try savedEvidence(f, for: refused)
            let read = try #require(evidence.observations.first?.prerequisites.first)
            try #require(refused.kind == .refused && refused.message == DuskError.conflict.rawValue)
            try #require(read.verified == (path != .pending))
            let after = try f.records
            let saved = try after.selection(first.id)
            try #require(saved.revision == (path == .supplied ? 3 : 4) && saved.gap == nil)
            try #require(saved.ready == read.verified && saved.observation.prerequisites.first?.delivery?.id == "pull-11")
            try #require(after.grants == before.grants && after.uses == before.uses && after.tasks == before.tasks)
        }
        if path == .injected {
            try checkUnsupportedLookup(label, prepare: prepare)
        } else {
            try checkVisit(label, prepare: prepare)
        }
    }

    @Test(arguments: [false, true], [false, true])
    func anUnrelatedRevocationCannotChangeTheOnlyDeliveryLookup(_ revoked: Bool, _ replaced: Bool) throws {
        let term = pinned(23, pull: 11)
        try checkVisit("delegated lookup \(revoked) \(replaced)", valid: !replaced, alter: { db, facts in
            if replaced {
                let id = facts.selections[0].id
                try changeVisits(db, at: facts.revision) { e, _, _, _ in
                    e.interruptedIssues?[id]?.dependencies[term.issue]?.failedItem = "example/review#12"
                }
            }
        }) { f in
            let candidate = Candidate(item: AdmissionFixture.item.item, requirements: [term])
            f.repository = pendingRepository(listing: [23])
            try f.register()
            try f.select(candidate)
            let first = try f.selection
            let issue = try #require(first.observation.issue)
            try #require(first.revision == 1 && !first.ready && first.candidate == candidate)
            let other = try f.delegate([Candidate(item: "example/review#19", requirements: [])])
            let grant = try f.delegate([candidate])
            if revoked {
                try #require(f.submit(.revoke(Revocation(grant: other))).kind == .committed)
                let blocked = try f.prepare(f.delegated(other))
                try #require(blocked.findings.observed.isEmpty && blocked.findings.interruptedIssues.isEmpty)
                try #require(blocked.findings.rejection != nil)
            }
            f.repository = incompleteProof(issue, at: .pull)
            let input = try f.prepare(f.delegated(grant))
            try #require(input.findings.failedCandidate == candidate && input.findings.observed.isEmpty)
            guard case .recorded(let reply, let latest) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            let detail = try #require(saved.interruptedIssues?[first.id]?.dependencies[term.issue])
            try #require(reply.kind == .refused && saved.rechecked == [first.id])
            try #require(detail.closed && detail.failedItem == term.delivery && detail.delivery == nil)
            try #require(latest.uses.isEmpty && latest.grants == input.current.grants)
            let held = try latest.selection(first.id)
            try #require(held.revision == 2 && held.gap == .observation && held.observation == first.observation)
        }
    }
}

extension DispatchTransactions {
    enum CoverageLoss: CaseIterable { case beforeAmendment, duringSelection }

    @Test(arguments: CoverageLoss.allCases, [false, true])
    func aReducedReadRecordsTheHoldItFound(_ loss: CoverageLoss, _ removed: Bool) throws {
        try checkVisit("retained hold \(loss) \(removed)", valid: !removed, alter: { db, facts in
            if removed {
                try changeVisits(db, at: facts.revision) { _, _, roster, holds in
                    try #require(roster.count == 1)
                    let previous = holds.removeValue(forKey: roster[0].uuidString)
                    try #require(previous == .observation && holds.isEmpty)
                }
            }
        }) { f in
            let saved: Evidence
            switch loss {
            case .beforeAmendment:
                let first = try pendingDelivery(&f)
                try interruptRefresh(&f)
                let held = try f.selection
                let issue = try #require(first.observation.issue)
                try #require(held.gap == .observation && held.revision == 3)
                f.repository = incompleteProof(issue, at: .backlink)
                let request = Refresh(selection: first.id, revision: 3, requirements: [pinned(23, pull: 11)])
                let late = try f.prepare(.refresh(request))
                saved = try refuseAfterUnrelatedWrite(late, in: &f)
                let updated = try f.selection
                let check = try #require(updated.observation.prerequisites.first)
                try #require(updated.revision == 4 && !check.verified)
                try #require(check.delivery?.id == "pull-11" && check.delivery?.head == nil)
            case .duringSelection:
                try f.admit()
                let first = try f.selection
                let issue = try #require(first.observation.issue)
                f.time = 115
                let grant = try f.delegate([AdmissionFixture.item])
                f.time = 120
                f.repository = interruptedPeer(7, issue: issue, blockers: [pinned(23).issue: "issue-23"],
                                               completing: f.repository)
                let late = try f.prepare(f.delegated(grant))
                try #require(late.current.revision == 6 && late.findings.gap == .observation)
                f.time = 125
                try interruptRefresh(&f)
                let intervening = try f.records
                let gap = try intervening.selection(first.id)
                try #require(intervening.revision == 7 && gap.revision == 2 && gap.gap == .observation)
                guard case .recorded(let reply, let latest) = try f.environment.persist(late.decide()) else {
                    throw DuskError.stale
                }
                try #require(reply.revision == 8 && reply.kind == .refused && reply.message == DuskError.stale.rawValue)
                saved = try savedEvidence(f, for: reply)
                try #require(saved.sourceRevision == 6 && saved.observedAt == 120)
                try #require(saved.interruptedIssues?[first.id]?.blockers == [pinned(23).issue: "issue-23"])
                let updated = try latest.selection(first.id)
                let checks = updated.observation.prerequisites
                try #require(updated.revision == 3 && checks.map(\.verified) == [true, false])
                try #require(checks.last?.issueID == "issue-23" && checks.last?.evidence == "Listed blocker needs delivery evidence.")
                try #require(latest.grants == late.current.grants && latest.uses == late.current.uses)
                try #require(latest.intents == late.current.intents)
            }
            let retained = try f.selection
            try #require(retained.gap == .observation && !retained.ready)
            try #require(saved.rechecked == [retained.id] && saved.holds == [retained.id.uuidString: .observation])
        }
    }

    // The scripted observer can return a proof with no matching input. Such
    // histories isolate the initial lookup from a later disagreement on resume.
    private func singleDelivery(_ term: Requirement, injected: Bool) -> RepositoryClient {
        let source = AdmissionFixture.stub()
        return RepositoryClient(register: source.register, observe: { project, item, all, progress in
            guard item.requirements == (injected ? [] : [term]), let delivery = term.delivery,
                  let head = term.head else { throw DuskError.invalidInput }
            var value = try source.observe(project, item, all, &progress)
            let target = value.target
            let id = "issue-\(try GitHubItem(term.issue).number)"
            let object = "pull-\(try GitHubItem(delivery).number)"
            let proof = Check.Delivery(item: delivery, id: object, head: head, merge: AdmissionFixture.tree)
            var read = ObservationProgress(repository: 99, pullID: target.pullID, number: target.number)
            if let issue = value.issue { read.record(issue) }
            read.listingReadOrder = RepositoryClient.nextRead()
            read.blockers[term.issue] = id
            let order = RepositoryClient.nextRead()
            read.dependencies[term.issue] = .init(issueID: id, closed: true, readOrder: order,
                pullReadOrder: RepositoryClient.nextRead(), linkReadOrder: RepositoryClient.nextRead(),
                delivery: .init(item: delivery, id: object, head: nil), merge: AdmissionFixture.tree, observedHead: head)
            value.prerequisites = [Check(requirement: term.issue, result: "Linked merged delivery", verified: true,
                evidence: Check.Delivery.evidence(item: delivery, head: head, merge: AdmissionFixture.tree),
                next: "Recheck on refresh.", outcome: .mergedDelivery, issueID: id, delivery: proof, proofReadOrder: order)]
            progress = read
            return value
        })
    }

    @Test(arguments: [false, true])
    func anInterruptedPeerCanDisputeANativeListingWithoutLosingProof(_ conflict: Bool) throws {
        try checkVisit("interrupted listing \(conflict)") { f in
            let term = pinned(23, pull: 11)
            let source = singleDelivery(term, injected: false)
            f.repository = source
            try f.register()
            try f.select(Candidate(item: "example/review#7", requirements: [term]))
            try f.select(Candidate(item: "example/review#8", requirements: [term]))
            let before = try f.records
            let first = try #require(before.selections.first { $0.target.number == 7 })
            let peer = try #require(before.selections.first { $0.target.number == 8 })
            let issue = try #require(first.observation.issue)
            try #require(issue.id == "issue-17" && peer.observation.issue?.id == "issue-18")
            try #require(first.ready && peer.ready && first.revision == 1 && peer.revision == 1)
            try #require(f.submit(.pause).kind == .committed)
            let listed = conflict ? "different-23" : "issue-23"
            f.repository = interruptedPeer(8, issue: issue, blockers: [term.issue: listed], completing: source)
            let reply = try f.submit(.resume(f.expected))
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .committed && saved.observations.count == 1)
            try #require(saved.confirmations?[first.id]?.fetchStarted != nil)
            try #require(saved.interruptedIssues?[peer.id]?.blockers == [term.issue: listed])
            try #require(saved.holds[first.id.uuidString] == (conflict ? .identity : nil))
            try #require(saved.holds[peer.id.uuidString] == .observation)
            let final = try f.records
            let confirmed = try final.selection(first.id)
            let interrupted = try final.selection(peer.id)
            try #require(confirmed.observation == first.observation && interrupted.observation == peer.observation)
            try #require(confirmed.revision == (conflict ? 2 : 1) && confirmed.ready == !conflict)
            try #require(interrupted.revision == 2 && interrupted.gap == .observation)
            try #require(final.grants == before.grants && final.uses == before.uses)
        }
    }

    @Test(arguments: [7, 8])
    func anInitialListingDoesNotSupplyItsOwnDelivery(_ number: Int) throws {
        try checkUnsupportedLookup("initial proof \(number)") { f in
            let term = number == 7 ? pinned(22) : pinned(23, pull: 11)
            f.repository = singleDelivery(term, injected: true)
            try f.register()
            try f.select(Candidate(item: "example/review#\(number)", requirements: []))
            let first = try f.selection
            try #require(first.candidate.requirements.isEmpty && first.revision == 1)
            try #require(first.target.number == number && first.ready)
            let check = try #require(first.observation.prerequisites.first)
            try #require(check.verified && check.requirement == term.issue && check.delivery?.item == term.delivery)
        }
    }
}

extension DispatchTransactions {
    @Test(arguments: [false, true])
    func aCompletedRedirectMustLinkBackToTheRequestedNumber(_ wrongLink: Bool) throws {
        try checkVisit("completed redirect \(wrongLink)", valid: !wrongLink, alter: { db, facts in
            if wrongLink {
                try changeVisits(db, at: facts.revision) { _, reads, _, _ in
                    let issue = try #require(reads[0].issue)
                    try #require(issue.number == 7 && reads[0].target.number == 9)
                    reads[0].issue = IssueDigest(id: issue.id, number: 12, digest: issue.digest)
                }
            }
        }) { f in
            let client = linkedRepository(verified: [22])
            f.repository = client
            try f.register()
            try f.select(Candidate(item: AdmissionFixture.item.item, requirements: [pinned(22)]))
            let original = try f.selection
            try #require(original.ready && original.revision == 1 && original.reverseIssueNumber == nil)
            try #require(original.target.number == 7 && original.observation.prerequisites[0].delivery?.id == "pull-8")

            // The bare item now resolves as an issue. Its closing pull passes the backlink check.
            f.repository = RepositoryClient(register: client.register, observe: { project, item, all, progress in
                guard item.item == AdmissionFixture.item.item else { throw DuskError.invalidInput }
                let reverse = RepositoryClient.nextRead()
                let pull = RepositoryClient.nextRead()
                let link = RepositoryClient.nextRead()
                let resolved = Candidate(item: "example/review#9", requirements: item.requirements)
                let result = try client.observe(project, resolved, all, &progress)
                let issue = IssueDigest(id: "issue-7", number: 7,
                                        digest: IssueDigest.fingerprint(title: "Review", body: "Terms"))
                let found = result.target
                let target = Target(repository: found.repository, pullID: found.pullID, number: found.number,
                                    base: found.base, head: found.head, checkout: found.checkout,
                                    issueID: issue.id, state: found.state)
                progress?.barePull = (7, nil)
                progress?.reverseReadOrder = reverse
                progress?.reverseIssue = (issue.id, issue.number)
                progress?.resolvedPull = (target.pullID, target.number)
                progress?.pullReadOrder = pull
                progress?.linkReadOrder = link
                progress?.linkResolved = true
                progress?.issue = issue
                progress?.checkoutReadOrder = RepositoryClient.nextRead()
                return ReviewObservation(target: target, created: result.created, issue: issue,
                                         prerequisites: result.prerequisites)
            })
            let reply = try f.submit(.refresh(Refresh(selection: original.id)))
            let saved = try savedEvidence(f, for: reply)
            let read = try #require(saved.observations.first)
            try #require(read.target.number == 9 && read.issue?.number == 7 && read.target.issueID == read.issue?.id)
            try #require(reply.kind == .refused && saved.gap == .identity && saved.interruptedIssues == nil)
            var expected = original
            expected.gap = .identity
            expected.revision += 1
            try #require(f.selection == expected && !expected.ready)
            let records = try f.records
            try #require(records.uses.isEmpty && records.intents.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func anOrdinaryRefusalCanIdentifyAnUnmergedPull(_ identified: Bool) throws {
        try checkVisit("ordinary refusal \(identified)") { f in
            let term = pinned(23, pull: 11)
            let open = pendingRepository(listing: [23])
            f.repository = open
            try f.register()
            try f.select(Candidate(item: AdmissionFixture.item.item, requirements: [term]))
            let original = try f.selection
            try #require(original.revision == 1 && original.observation.prerequisites[0].delivery == nil)
            let request = Change.refresh(Refresh(selection: original.id))
            f.repository = changingBase(open)
            try #require(f.submit(request).kind == .refused)
            var expected = original
            expected.revision = 2
            expected.gap = .identity
            try #require(f.selection == expected)
            if identified {
                f.repository = changingBase(pendingRepository(listing: [23], closed: [23], unmerged: term))
                expected.observation.prerequisites[0].delivery = .init(item: "example/review#11", id: "pull-11", head: nil)
                expected.revision = 3
            }
            for _ in 0..<2 {
                let reply = try f.submit(request)
                let saved = try savedEvidence(f, for: reply)
                let read = try #require(saved.observations.first)
                try #require(reply.kind == .refused && saved.gap == .identity && read.target.base != original.target.base)
                try #require(!read.prerequisites[0].verified && read.prerequisites[0].delivery == expected.observation.prerequisites[0].delivery)
                try #require(f.selection == expected && !expected.ready)
            }
            let records = try f.records
            try #require(records.uses.isEmpty && records.intents.isEmpty)
        }
    }

    enum ReopenedRead: CaseIterable { case conflict, missingLink, conflictFirst, conflictLast }

    @Test(arguments: ReopenedRead.allCases)
    func aReopenedBlockerStillSharesTheOtherDeliveryProof(_ path: ReopenedRead) throws {
        try checkVisit("reopened delivery \(path)") { f in
            let confirmed = try confirmSharedPull(&f, listed: true)
            let reopened = linkedRepository(verified: [23, 24], pending: [25], reopened: 23)
            f.repository = reopened
            try f.refresh()
            let before = try f.records
            let pending = try before.selection(confirmed.id)
            let checks = pending.observation.prerequisites
            try #require(pending.revision == 4 && pending.gap == nil && !pending.ready)
            try #require(checks.map(\.verified) == [false, true, false])
            try #require(checks[0].evidence == "Blocking issue is open." && checks[0].delivery == checks[1].delivery)
            let conflict = path != .missingLink
            let changed = sharedDelivery(conflict)
            switch path {
            case .conflict, .missingLink:
                f.repository = changed
                for _ in 0..<(conflict ? 2 : 1) {
                    try #require(f.submit(.pause).kind == .committed)
                    let input = try f.prepare(.resume(f.expected))
                    let read = try #require(input.findings.observed.first)
                    try #require(read.deliveryConflict(in: read.value)?.fact == (conflict ? .base : nil))
                    guard case .recorded(let reply, _) = try f.environment.persist(input.decide()) else {
                        throw DuskError.stale
                    }
                    let evidence = try savedEvidence(f, for: reply)
                    try #require(reply.kind == .committed && evidence.rechecked == [pending.id])
                    try #require(evidence.holds[pending.id.uuidString] == (conflict ? .identity : nil))
                    try #require(f.selection.revision == 5)
                }
            case .conflictFirst, .conflictLast:
                let first = path == .conflictFirst
                let evidence = try visitAliases(&f, first: first ? changed : reopened, second: first ? reopened : changed)
                try #require(evidence.observations[first ? 0 : 1].prerequisites[0].evidence != checks[0].evidence)
                try #require(evidence.holds[pending.id.uuidString] == .identity)
            }
            let final = try f.records
            let held = try final.selection(pending.id)
            try #require(held.revision == 5 && held.gap == (conflict ? .identity : nil) && !held.ready)
            let saved = held.observation.prerequisites
            try #require(!saved[0].verified && saved[0].delivery == checks[0].delivery && saved[1] == checks[1])
            try #require(saved[0].evidence == (conflict ? checks[0].evidence : "The expected linked delivery is unverified."))
            try #require(final.uses == before.uses && final.intents == before.intents)
        }
    }

    @Test(arguments: PullFailure.allCases)
    func aResumeInterruptionBelongsToItsExplicitPull(_ path: PullFailure) throws {
        try checkVisit("resume lookup \(path)", valid: path == .requested, alter: { db, facts in
            if path != .requested {
                let id = facts.selections[0].id
                try changeVisits(db, at: facts.revision) { e, _, _, _ in
                    e.interruptedIssues?[id] = ObservationProgress(repository: path == .otherRepository ? 101 : 99,
                                                                  number: path == .otherPull ? 9 : 7)
                }
            }
        }) { f in
            let source = linkedRepository()
            f.repository = source
            try f.register()
            let pull = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            try f.select(pull)
            let original = try f.selection
            try #require(f.submit(.pause).kind == .committed)
            f.repository = RepositoryClient(register: source.register, observe: { _, item, _, progress in
                guard item == pull else { throw DuskError.invalidInput }
                progress = ObservationProgress(repository: 99, number: 7)
                progress?.pullReadOrder = RepositoryClient.nextRead()
                throw DuskError.observation
            })
            let reply = try f.submit(.resume(f.expected))
            let saved = try savedEvidence(f, for: reply)
            let failed = try #require(saved.interruptedIssues?[original.id])
            try #require(reply.kind == .committed && saved.rechecked == [original.id] && saved.observations.isEmpty)
            try #require(failed.repository == 99 && failed.number == 7 && failed.dependencies.isEmpty)
            try #require(saved.holds == [original.id.uuidString: .observation])
            var expected = original
            expected.gap = .observation
            expected.revision += 1
            let records = try f.records
            try #require(f.selection == expected && !records.paused && records.uses.isEmpty)
        }
    }

    @Test(arguments: AdmissionLookup.allCases)
    func anAssignmentCannotProvideItsOwnProofInput(_ path: AdmissionLookup) throws {
        let label = "assignment lookup \(path)"
        let prepare: (inout AdmissionFixture) throws -> Void = { f in
            let first = try pendingDelivery(&f)
            let term = pinned(23, pull: 11)
            let issue = try #require(first.observation.issue)
            f.repository = incompleteProof(issue, at: .backlink)
            let request = Refresh(selection: first.id, revision: 2, requirements: [term])
            try #require(f.submit(.refresh(request)).kind == .refused)
            let held = try f.selection
            let pin = try #require(held.observation.prerequisites.first?.delivery)
            try #require(held.revision == 3 && pin.id == "pull-11" && pin.head == nil)
            let proof = linkedRepository(verified: [23])
            switch path {
            case .pending: f.repository = pendingRepository(listing: [23], closed: [23])
            case .supplied:
                f.repository = proof
                let supply = Refresh(selection: first.id, revision: held.revision, requirements: [term])
                try #require(f.submit(.refresh(supply)).kind == .committed)
            case .injected: f.repository = injectingProof(term, into: proof, listed: false)
            }
            let before = try f.records
            let source = f.repository
            f.repository = RepositoryClient(register: source.register, observe: { project, input, all, progress in
                let lookup = try #require(input.requirements.first)
                try #require(lookup.issue == term.issue && lookup.head == (path == .supplied ? term.head : nil))
                try #require(lookup.delivery == (path == .supplied ? term.delivery : nil))
                return try source.observe(project, input, all, &progress)
            })
            try #require(before.intents.isEmpty && before.uses.count == 1)
            let reply = try f.submit(f.assignment())
            let evidence = try savedEvidence(f, for: reply)
            let observed = try #require(evidence.observations.first?.prerequisites.first)
            let after = try f.records
            let selection = try after.selection(first.id)
            let verified = path != .pending
            try #require(observed.verified == verified && selection.ready == verified && selection.revision == 4)
            try #require(after.dispatch.attempts.isEmpty && before.tasks == after.tasks)
            if verified {
                let intent = try #require(after.intents.first)
                try #require(reply.kind == .committed && observed.delivery?.head == term.head)
                try #require(after.intents.count == 1 && after.uses.count == 2 && after.grants.count == 2)
                try #require(intent.delivery == .unsent && !after.dispatchAllowed(intent.operation, at: 500))
            } else {
                try #require(reply.kind == .refused && after.intents.isEmpty)
                try #require(after.uses == before.uses && after.grants == before.grants)
            }
        }
        if path == .injected {
            try checkUnsupportedLookup(label, prepare: prepare)
        } else {
            try checkVisit(label, prepare: prepare)
        }
    }

    enum NamedLookup: CaseIterable { case eligible, substituted, precondition, revokedLater }

    @Test(arguments: NamedLookup.allCases)
    func aRevokedPermissionCannotExplainAnInterruptedLookup(_ path: NamedLookup) throws {
        let term = pinned(23, pull: 11)
        try checkVisit("named permission \(path)", valid: path != .substituted, alter: { db, facts in
            if path == .substituted {
                let revoked = try #require(facts.grants.first { $0.revokedAt != nil })
                try db.execute(sql: """
                    UPDATE receipts SET normalized=CAST(json_set(CAST(normalized AS TEXT),'$.select._0.grant',?) AS BLOB)
                    WHERE revision=?
                    """, arguments: [revoked.id.uuidString, facts.revision])
                try #require(db.changesCount == 1)
            }
        }) { f in
            let candidate = Candidate(item: AdmissionFixture.item.item, requirements: [term])
            f.repository = pendingRepository(listing: [23])
            try f.register()
            try f.select(candidate)
            let first = try f.selection
            let other = try f.delegate([Candidate(item: "example/review#19", requirements: [])])
            let active = try f.delegate([candidate])
            let revoked = path == .revokedLater ? active : other
            let remove = Change.revoke(Revocation(grant: revoked))
            if path != .revokedLater { try #require(f.submit(remove).kind == .committed) }
            f.repository = incompleteProof(try #require(first.observation.issue), at: .pull)
            let named = path == .precondition ? other : active
            let input = try f.prepare(f.delegated(named))
            if path == .revokedLater { try #require(f.submit(remove).kind == .committed) }
            let live = try f.records
            let blocked = try f.prepare(f.delegated(revoked))
            try #require(blocked.findings.rejection != nil && blocked.findings.interruptedIssues.isEmpty)
            guard case .recorded(let reply, let after) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.sourceRevision == input.current.revision)
            try #require(after.grants == live.grants && after.uses.isEmpty && after.intents.isEmpty)
            if path == .precondition {
                try #require(input.findings.rejection != nil && saved.rechecked.isEmpty)
                try #require(saved.observations.isEmpty && saved.interruptedIssues?.isEmpty != false)
                try #require(after.selection(first.id) == first)
            } else {
                let failed = try #require(saved.interruptedIssues?[first.id]?.dependencies[term.issue])
                try #require(input.findings.failedCandidate == candidate && failed.failedItem == term.delivery)
                try #require(saved.rechecked == [first.id] && saved.holds == [first.id.uuidString: .observation])
                let held = try after.selection(first.id)
                try #require(held.revision == 2 && held.gap == .observation && held.observation == first.observation)
            }
        }
    }

    enum GrantedPullLookup: CaseIterable {
        case intact, substituted, unknownProject, unknownProjectAddedLater, unknownClaimed
    }

    @Test(arguments: GrantedPullLookup.allCases)
    func anInterruptedLookupStaysWithItsExplicitPull(_ path: GrantedPullLookup) throws {
        let term = pinned(23, pull: 11)
        let pullSeven = Candidate(item: "https://github.com/example/review/pull/7", requirements: [term])
        let pullNineteen = Candidate(item: "https://github.com/example/review/pull/19", requirements: [term])
        let sevenItem = try GitHubItem(pullSeven.item)
        let nineteenItem = try GitHubItem(pullNineteen.item)
        try #require(pullSeven.pullRequest == nil && pullNineteen.pullRequest == nil)
        try #require(sevenItem.kind == .pull && nineteenItem.kind == .pull)
        var claimedPartial: ObservationProgress?
        try checkVisit("explicit pull interruption", valid: path != .substituted && path != .unknownClaimed,
            alter: { db, facts in
                if path == .substituted {
                    let replacement = try #require(facts.grants.first { grant in
                        guard case .selection(let scope) = grant.scope else { return false }
                        return scope.candidates == [pullNineteen] && grant.revokedAt == nil
                    })
                    try db.execute(sql: """
                        UPDATE receipts SET normalized=CAST(json_set(CAST(normalized AS TEXT), '$.select._0.grant', ?) AS BLOB)
                        WHERE revision=?
                        """, arguments: [replacement.id.uuidString, facts.revision])
                    try #require(db.changesCount == 1)
                } else if path == .unknownClaimed {
                    let id = try #require(facts.selections.first?.id)
                    let partial = try #require(claimedPartial)
                    try changeVisits(db, at: facts.revision) { evidence, _, roster, holds in
                        evidence.interruptedIssues = [id: partial]
                        roster = [id]
                        holds = [id.uuidString: .observation]
                    }
                }
            }) { f in
            f.repository = linkedRepository(verified: [23])
            try f.register()
            try f.select(pullSeven)
            let selected = try f.selection
            let sevenGrant = try f.delegate([pullSeven])
            let nineteenGrant = try f.delegate([pullNineteen])
            let grants = try f.records.grants
            let seven = try #require(grants.first { $0.id == sevenGrant })
            let nineteen = try #require(grants.first { $0.id == nineteenGrant })
            try #require(seven.revokedAt == nil && nineteen.revokedAt == nil)
            guard case .selection(let sevenScope) = seven.scope,
                  case .selection(let nineteenScope) = nineteen.scope else { throw DuskError.authority }
            try #require(sevenScope.candidates == [pullSeven] && nineteenScope.candidates == [pullNineteen])
            try #require(pullSeven.requirements == pullNineteen.requirements)

            if path == .unknownProject || path == .unknownClaimed || path == .unknownProjectAddedLater {
                let project = path == .unknownProjectAddedLater ? "later" : "missing"
                if path == .unknownClaimed {
                    f.repository = incompleteProof(try #require(selected.observation.issue), at: .pull)
                    let partialRead = try f.prepare(f.delegated(sevenGrant))
                    claimedPartial = try #require(partialRead.findings.interruptedIssues[selected.id])
                }
                let unknown = try Choice(expected: f.expected, project: project, candidate: pullSeven)
                let refused = try f.prepare(.select(unknown))
                try #require(refused.findings.observed.isEmpty)
                try #require(refused.findings.interruptedIssues.isEmpty)
                guard case .recorded(let reply, let after) = try f.environment.persist(refused.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: reply)
                try #require(reply.kind == .refused)
                try #require(after.selection(selected.id) == selected && after.uses.isEmpty)
                if path == .unknownProjectAddedLater { try registerLaterProject(&f) }
                try #require(saved.rechecked.isEmpty && saved.holds.isEmpty)
                try #require(saved.observations.isEmpty && saved.interruptedIssues?.isEmpty != false)
                let finalSelection = try f.selection
                let finalRecords = try f.records
                try #require(finalSelection == selected && finalRecords.uses.isEmpty)
                return
            }

            f.repository = incompleteProof(try #require(selected.observation.issue), at: .pull)
            let input = try f.prepare(f.delegated(sevenGrant))
            try #require(input.findings.failedCandidate == pullSeven)
            let partial = try #require(input.findings.interruptedIssues[selected.id])
            try #require(partial.repository == selected.target.repository && partial.number == 7)
            try #require(partial.dependencies[term.issue]?.failedItem == term.delivery)
            guard case .recorded(let reply, _) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.interruptedIssues?[selected.id] != nil)
            try #require(saved.rechecked == [selected.id] && saved.holds == [selected.id.uuidString: .observation])
        }
    }

    enum StaleResumeLookup: CaseIterable { case matching, otherRepository, otherPull }

    @Test(arguments: StaleResumeLookup.allCases)
    func aStaleResumeChecksItsInterruptedPull(_ path: StaleResumeLookup) throws {
        try checkVisit("stale resume interrupted read", valid: path == .matching, alter: { db, facts in
            guard path != .matching else { return }
            let id = try #require(facts.selections.first?.id)
            try changeVisits(db, at: facts.revision) { evidence, _, _, _ in
                let partial = try #require(evidence.interruptedIssues?[id])
                let replacement = ObservationProgress(
                    repository: path == .otherRepository ? 101 : partial.repository,
                    pullID: partial.pullID,
                    number: path == .otherPull ? 9 : partial.number)
                var retained = replacement
                retained.issue = partial.issue
                retained.issueReadOrder = partial.issueReadOrder
                retained.blockers = partial.blockers
                retained.dependencies = partial.dependencies
                evidence.interruptedIssues?[id] = retained
            }
        }) { f in
            let term = pinned(23, pull: 11)
            let candidate = Candidate(item: "https://github.com/example/review/pull/7", requirements: [term])
            f.repository = linkedRepository(verified: [23])
            try f.register()
            try f.select(candidate)
            let selected = try f.selection
            let issue = try #require(selected.observation.issue)

            f.repository = incompleteProof(issue, at: .backlink)
            let initialRefusal = try f.submit(.refresh(Refresh(selection: selected.id)))
            let heldEvidence = try savedEvidence(f, for: initialRefusal)
            let held = try f.records.selection(selected.id)
            try #require(initialRefusal.kind == .refused && held.gap == .observation)
            try #require(heldEvidence.rechecked.isEmpty && heldEvidence.holds.isEmpty)

            try #require(f.submit(.pause).kind == .committed)
            let paused = try f.records
            let pausedSelection = try paused.selection(selected.id)
            try #require(paused.paused && pausedSelection.gap == .observation)

            f.repository = incompleteProof(issue, at: .backlink)
            let resume = try f.prepare(.resume(f.expected))
            let partial = try #require(resume.findings.interruptedIssues[selected.id])
            try #require(partial.repository == selected.target.repository && partial.number == 7)
            try #require(partial.dependencies[term.issue]?.delivery?.id == "pull-11")

            let intervening = try f.submit(.revoke(Revocation(grant: UUID())))
            try #require(intervening.kind == .refused)
            let afterIntervening = try f.records
            try #require(afterIntervening.paused)

            guard case .recorded(let refused, let after) = try f.environment.persist(resume.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            let current = try after.selection(selected.id)
            try #require(refused.kind == .refused && refused.message == DuskError.stale.rawValue)
            try #require(saved.sourceRevision == resume.current.revision)
            try #require(saved.interruptedIssues?[selected.id] != nil)
            try #require(saved.rechecked.isEmpty && saved.holds.isEmpty)
            try #require(current.gap == .observation && current.observation == held.observation)
            try #require(after.paused)
        }
    }

    enum UnchangedVisitHistory: CaseIterable { case intact, holdOmitted }

    @Test(arguments: UnchangedVisitHistory.allCases)
    func anUnchangedVisitCannotSupersedeAnInterruptedBacklink(_ path: UnchangedVisitHistory) throws {
        let term = pinned(23, pull: 11)
        var delayedRevision: Int?
        try checkVisit("unchanged visit after interrupted backlink", valid: path == .intact, alter: { db, facts in
            guard path == .holdOmitted else { return }
            let revision = try #require(delayedRevision)
            let id = try #require(facts.selections.first?.id)
            try changeVisits(db, at: revision) { evidence, _, ids, holds in
                try #require(ids == [id])
                try #require(evidence.interruptedIssues?[id]?.dependencies[term.issue] != nil)
                try #require(holds.removeValue(forKey: id.uuidString) == .observation)
            }
        }) { f in
            let first = try pendingDelivery(&f)
            let issue = try #require(first.observation.issue)
            try #require(first.revision == 2)

            f.repository = pendingRepository(listing: [23])
            let unchanged = try f.prepare(.refresh(Refresh(selection: first.id, revision: first.revision)))
            let ordinaryRead = try #require(unchanged.findings.observed.first)
            try #require(ordinaryRead.value.target == first.target)

            f.repository = incompleteProof(issue, at: .backlink)
            let late = try f.prepare(.refresh(Refresh(
                selection: first.id, revision: first.revision, requirements: [term])))
            let failed = try #require(late.findings.interruptedIssues[first.id]?.dependencies[term.issue])
            try #require(failed.delivery?.id == "pull-11" && failed.linkReadOrder != nil)

            guard case .recorded(let ordinary, _) = try f.environment.persist(unchanged.decide()) else {
                throw DuskError.stale
            }
            try #require(ordinary.kind == .committed)
            try #require(f.selection == first)
            let ordinaryEvidence = try savedEvidence(f, for: ordinary)
            try #require(ordinaryEvidence.confirmations?[first.id]?.deliveries?[term.issue] == nil)

            guard case .recorded(let refused, let current) = try f.environment.persist(late.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && refused.message == DuskError.stale.rawValue)
            try #require(saved.sourceRevision == late.current.revision)
            try #require(saved.rechecked == [first.id] && saved.holds == [first.id.uuidString: .observation])
            let held = try current.selection(first.id)
            try #require(held.revision == 3 && held.gap == .observation && !held.ready)
            delayedRevision = refused.revision

            f.repository = linkedRepository(verified: [23])
            try #require(f.submit(.refresh(Refresh(selection: first.id, revision: 3, requirements: [term]))).kind
                         == .committed)
            let verified = try f.selection
            try #require(verified.revision == 4 && verified.ready && verified.gap == nil)
            try #require(verified.observation.prerequisites.first?.delivery?.head == term.head)
        }
    }

    enum AdvancedInterruptedVisit: CaseIterable { case refresh, select }

    @Test(arguments: AdvancedInterruptedVisit.allCases)
    func anAdvancedSelectionCanOmitAGenericInterruptedHold(_ path: AdvancedInterruptedVisit) throws {
        try checkVisit("advanced selection after interrupted listing \(path)", valid: true) { f in
            f.repository = pendingRepository(listing: [])
            try f.register()
            let candidate = Candidate(item: "https://github.com/example/review/pull/7", requirements: [])
            try f.select(candidate)
            let selected = try f.selection
            let issue = try #require(selected.observation.issue)
            let term = pinned(23, pull: 11)
            let interrupted = RepositoryClient(register: AdmissionFixture.stub().register,
                observe: { _, _, _, progress in
                    var read = ObservationProgress(repository: selected.target.repository,
                        pullID: selected.target.pullID, number: selected.target.number)
                    read.record(issue)
                    read.listingReadOrder = RepositoryClient.nextRead()
                    read.blockers[term.issue] = "issue-23"
                    read.failedDetails[term.issue] = ("issue-23", RepositoryClient.nextRead())
                    progress = read
                    throw DuskError.observation
                })
            var delayed = f
            delayed.repository = interrupted
            let failureReader = delayed
            let failedChange: Change
            switch path {
            case .refresh:
                failedChange = .refresh(Refresh(selection: selected.id, revision: selected.revision))
            case .select:
                failedChange = .select(try Choice(expected: f.expected, project: "review", candidate: candidate))
            }
            let late = try failureReader.prepare(failedChange)
            try #require(late.findings.interruptedIssues[selected.id]?.blockers[term.issue] == "issue-23")

            f.repository = pendingRepository(listing: [24])
            let advanced = try f.submit(.refresh(Refresh(selection: selected.id)))
            try #require(advanced.kind == .committed)
            let middle = try f.selection
            try #require(middle.revision == selected.revision + 1 && middle.gap == nil)
            try #require(middle.observation.prerequisites.map(\.issueID) == ["issue-24"])
            try #require(middle.observation.prerequisites.allSatisfy { !$0.verified })

            guard case .recorded(let refused, let after) = try f.environment.persist(late.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            let current = try after.selection(selected.id)
            try #require(refused.kind == .refused && refused.message == DuskError.stale.rawValue)
            try #require(saved.rechecked == [selected.id] && saved.holds.isEmpty)
            try #require(current.revision == middle.revision + 1 && current.gap == nil)
            try #require(Set(current.observation.prerequisites.map(\.issueID)) == ["issue-23", "issue-24"])
            try #require(current.observation.prerequisites.allSatisfy { !$0.verified })
        }
    }

    enum BacklinkOrder: CaseIterable { case earlier, tied, later }

    @Test(arguments: BacklinkOrder.allCases)
    func anInterveningBacklinkMustFollowTheInterruptedRead(_ order: BacklinkOrder) throws {
        let term = pinned(23, pull: 11)
        let shouldSupersede = order == .later
        var delayedRevision: Int?
        try checkVisit("backlink order \(order)", valid: shouldSupersede, alter: { db, facts in
            guard !shouldSupersede else { return }
            let revision = try #require(delayedRevision)
            let id = try #require(facts.selections.first?.id)
            try changeVisits(db, at: revision) { evidence, _, ids, holds in
                try #require(ids == [id])
                try #require(evidence.interruptedIssues?[id]?.dependencies[term.issue] != nil)
                try #require(holds.removeValue(forKey: id.uuidString) == .observation)
            }
        }) { f in
            let first = try pendingDelivery(&f)
            let issue = try #require(first.observation.issue)
            let request = Refresh(selection: first.id, revision: first.revision, requirements: [term])
            let lookup = f
            var interrupted = lookup
            interrupted.repository = incompleteProof(issue, at: .backlink, additionalBlockers: [24])
            let failureReader = interrupted
            let tick = try #require(failureReader.repository.sample)
            let delayed = LockIsolated<Prepared?>(nil)
            let failureStart = LockIsolated<UInt64?>(nil)

            @Sendable func failure() throws -> Prepared {
                let beforeFetch = tick()
                failureStart.setValue(beforeFetch)
                let input = try failureReader.prepare(.refresh(request))
                let partial = try #require(input.findings.interruptedIssues[first.id])
                let dependency = try #require(partial.dependencies[term.issue])
                let pullRead = try #require(dependency.pullReadOrder)
                let linkRead = try #require(dependency.linkReadOrder)
                let issueRead = try #require(partial.issueReadOrder)
                let listingRead = try #require(partial.listingReadOrder)
                try #require(partial.blockers[pinned(24).issue] == "issue-24")
                try #require(beforeFetch < issueRead && issueRead < listingRead)
                try #require(listingRead < dependency.readOrder && dependency.readOrder < pullRead)
                try #require(pullRead < linkRead)
                return input
            }

            let linkIsEarlier = order == .earlier
            let linkIsTied = order == .tied
            f.repository = linkedRepository(verified: [23], linkOrder: { key in
                try #require(key == term.issue)
                let earlierLink = linkIsEarlier ? RepositoryClient.nextRead() : nil
                let nested = try failure()
                delayed.setValue(nested)
                let failedLink = try #require(nested.findings.interruptedIssues[first.id]?
                    .dependencies[term.issue]?.linkReadOrder)
                if linkIsTied { return failedLink }
                if let earlierLink { return earlierLink }
                return RepositoryClient.nextRead()
            })
            let confirmed = try f.prepare(.refresh(request))
            let failed = try #require(delayed.value)
            let completed = try #require(confirmed.findings.observed.first)
            let dependency = try #require(completed.progress.dependencies[term.issue])
            let confirmedIssue = try #require(completed.progress.issueReadOrder)
            let confirmedPull = try #require(dependency.pullReadOrder)
            let confirmedOrder = try #require(dependency.linkReadOrder)
            let partial = try #require(failed.findings.interruptedIssues[first.id])
            let failedDependency = try #require(partial.dependencies[term.issue])
            let failedIssue = try #require(partial.issueReadOrder)
            let failedListing = try #require(partial.listingReadOrder)
            let failedPull = try #require(failedDependency.pullReadOrder)
            let failedOrder = try #require(failedDependency.linkReadOrder)
            let beforeFetch = try #require(failureStart.value)
            try #require(completed.fetchStarted < confirmedIssue && confirmedIssue < dependency.readOrder)
            try #require(dependency.readOrder < confirmedPull && confirmedPull < beforeFetch)
            try #require(beforeFetch < failedIssue && failedIssue < failedListing)
            try #require(failedListing < failedDependency.readOrder && failedDependency.readOrder < failedPull)
            try #require(failedPull < failedOrder)
            switch order {
            case .earlier: try #require(confirmedOrder < failedOrder)
            case .tied: try #require(confirmedOrder == failedOrder)
            case .later: try #require(confirmedOrder > failedOrder)
            }

            guard case .recorded(let confirmedReply, _) = try f.environment.persist(confirmed.decide()),
                  case .recorded(let refused, _) = try f.environment.persist(failed.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            try #require(confirmedReply.kind == .committed)
            try #require(refused.kind == .refused && refused.message == DuskError.stale.rawValue)
            try #require((saved.holds[first.id.uuidString] == .observation) == !shouldSupersede)
            try #require(saved.rechecked == [first.id])
            delayedRevision = refused.revision
        }
    }

    enum LaterVerification: CaseIterable { case recorded, omitted, superseded }

    @Test(arguments: LaterVerification.allCases)
    func laterVerificationCannotEraseAnEarlierRequiredHold(_ path: LaterVerification) throws {
        try checkVisit("later verification \(path)", valid: path != .omitted, alter: { db, facts in
            if path == .omitted {
                try changeVisits(db, at: facts.revision - 1) { _, _, ids, holds in
                    try #require(ids == [facts.selections[0].id])
                    let prior = holds.removeValue(forKey: ids[0].uuidString)
                    try #require(prior == .observation && holds.isEmpty)
                }
            }
        }) { f in
            let first = try pendingDelivery(&f)
            let term = pinned(23, pull: 11)
            f.repository = incompleteProof(try #require(first.observation.issue), at: .backlink)
            let request = Refresh(selection: first.id, revision: 2, requirements: [term])
            let late = try f.prepare(.refresh(request))
            let detail = try #require(late.findings.interruptedIssues[first.id]?.dependencies[term.issue])
            let proof = linkedRepository(verified: [23])
            try #require(detail.delivery?.id == "pull-11" && detail.delivery?.head == nil && first.gap == nil)
            let failed = try #require(detail.linkReadOrder)
            if path == .superseded {
                f.repository = proof
                let fresh = try f.prepare(.refresh(request))
                let visit = try #require(fresh.findings.observed.first)
                try #require(visit.fetchStarted > failed)
                guard case .recorded(let accepted, let proven) = try f.environment.persist(fresh.decide()),
                      case .recorded(let refused, let final) = try f.environment.persist(late.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: refused)
                try #require(accepted.kind == .committed && refused.kind == .refused)
                try #require(saved.rechecked.isEmpty && saved.holds.isEmpty && final.selections == proven.selections)
            } else {
                let saved = try refuseAfterUnrelatedWrite(late, in: &f)
                try #require(saved.rechecked == [first.id] && saved.holds == [first.id.uuidString: .observation])
                let held = try f.selection
                let pin = try #require(held.observation.prerequisites.first?.delivery)
                try #require(held.gap == .observation && held.revision == 3 && !held.ready)
                try #require(pin == detail.delivery)
                f.repository = proof
                let verify = Refresh(selection: first.id, revision: 3, requirements: [term])
                try #require(f.submit(.refresh(verify)).kind == .committed)
            }
            let final = try f.records
            let verified = try final.selection(first.id)
            try #require(verified.revision == (path == .superseded ? 3 : 4) && verified.ready && verified.gap == nil)
            try #require(verified.observation.prerequisites.first?.delivery?.head == term.head)
            try #require(final.uses == late.current.uses && final.intents.isEmpty)
        }
    }
}

extension DispatchTransactions {
    enum SelectionGrantBinding: CaseIterable {
        case intact, spentAtSource, pairedIssue, completedPrefix
        case settingsBefore, settingsClaimed, settingsAfter
    }

    @Test(arguments: SelectionGrantBinding.allCases)
    func aSelectionGrantUsesItsSourceOrderedCandidates(_ path: SelectionGrantBinding) throws {
        if path == .settingsBefore || path == .settingsClaimed || path == .settingsAfter {
            try checkSelectionGrantSettings(path)
            return
        }
        let term = pinned(23, pull: 11)
        let primary = Candidate(item: "https://github.com/example/review/pull/7", requirements: [term])
        var replacementGrant: UUID?
        try checkVisit("source ordered selection grant \(path)", valid: path == .intact, alter: { db, facts in
            guard path != .intact else { return }
            let replacement = try #require(replacementGrant)
            try db.execute(sql: """
                UPDATE receipts SET normalized=CAST(json_set(CAST(normalized AS TEXT), '$.select._0.grant', ?) AS BLOB)
                WHERE revision=?
                """, arguments: [replacement.uuidString, facts.revision])
            try #require(db.changesCount == 1)
        }) { f in
            try f.register()
            let active: UUID
            if path == .spentAtSource {
                let spent = try f.delegate([primary])
                f.repository = linkedRepository(verified: [23])
                try #require(f.submit(f.delegated(spent)).kind == .committed)
                replacementGrant = spent
                active = try f.delegate([primary])
            } else {
                f.repository = linkedRepository(verified: [23])
                try f.select(primary)
                switch path {
                case .pairedIssue:
                    let paired = Candidate(item: "https://github.com/example/review/issues/17",
                        pullRequest: primary.item, requirements: [term])
                    let other = Candidate(item: "https://github.com/example/review/issues/19",
                        pullRequest: primary.item, requirements: [term])
                    replacementGrant = try f.delegate([other])
                    active = try f.delegate([paired])
                case .completedPrefix:
                    let ten = Candidate(item: "https://github.com/example/review/pull/10", requirements: [])
                    let thirteen = Candidate(item: "https://github.com/example/review/pull/13", requirements: [])
                    replacementGrant = try f.delegate([thirteen, primary])
                    active = try f.delegate([ten, primary])
                case .intact:
                    active = try f.delegate([primary])
                case .spentAtSource:
                    throw DuskError.incompatible
                case .settingsBefore, .settingsClaimed, .settingsAfter:
                    throw DuskError.incompatible
                }
            }

            let selected = try f.selection
            let issue = try #require(selected.observation.issue)
            f.repository = path == .completedPrefix
                ? grantRosterRepository(issue: issue, read: .interrupted)
                : incompleteProof(issue, at: .pull)
            let input = try f.prepare(f.delegated(active))
            let partial = try #require(input.findings.interruptedIssues[selected.id])
            try #require(partial.repository == selected.target.repository && partial.number == 7)
            if path == .completedPrefix {
                try #require(input.findings.observed.map(\.value.target.number) == [10])
            } else {
                try #require(input.findings.observed.isEmpty)
            }
            guard case .recorded(let refused, let after) = try f.environment.persist(input.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && saved.interruptedIssues?[selected.id] != nil)
            try #require(saved.rechecked == [selected.id] && saved.holds == [selected.id.uuidString: .observation])
            try #require(after.uses.count == (path == .spentAtSource ? 1 : 0))
        }
    }

    private func checkSelectionGrantSettings(_ path: SelectionGrantBinding) throws {
        var replacementGrant: UUID?
        let term = pinned(23, pull: 11)
        let primary = Candidate(item: "https://github.com/example/review/pull/7", requirements: [term])

        func prepareSelection(_ f: inout AdmissionFixture) throws -> (selection: Selection, grant: UUID, issue: IssueDigest) {
            try f.register()
            f.repository = pendingRepository(listing: [23])
            let selectedReply = try f.submit(.select(Choice(expected: f.expected, project: "review", candidate: primary)))
            try #require(selectedReply.kind == .committed)
            let selectedEvidence = try savedEvidence(f, for: selectedReply)
            let pending = try #require(selectedEvidence.observations.first?.prerequisites.first {
                $0.requirement == term.issue
            })
            try #require(pending.outcome == .mergedDelivery && !pending.verified && pending.issueID == "issue-23")
            let selection = try f.selection
            let grant = try f.delegate([primary])
            let issue = try #require(selection.observation.issue)
            return (selection, grant, issue)
        }

        if path == .settingsClaimed {
            try checkVisit("source settings current grant parent", valid: true) { f in
                let initial = try prepareSelection(&f)
                try registerLaterProject(&f)
                let currentGrant = try f.delegate([primary])
                f.repository = incompleteProof(initial.issue, at: .pull)
                let interrupted = try f.prepare(f.delegated(currentGrant))
                try #require(interrupted.findings.interruptedIssues[initial.selection.id]?.number == 7)
                guard case .recorded(let reply, let after) = try f.environment.persist(interrupted.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: reply)
                try #require(reply.kind == .refused && saved.rechecked == [initial.selection.id])
                try #require(saved.holds == [initial.selection.id.uuidString: .observation])
                try #require(after.uses.isEmpty)
            }
        }

        try checkVisit("source settings for selection grant \(path)", valid: path != .settingsClaimed,
            alter: { db, facts in
                guard path == .settingsClaimed else { return }
                let replacement = try #require(replacementGrant)
                try db.execute(sql: """
                    UPDATE receipts SET normalized=CAST(json_set(CAST(normalized AS TEXT), '$.select._0.grant', ?) AS BLOB)
                    WHERE revision=?
                    """, arguments: [replacement.uuidString, facts.revision])
                try #require(db.changesCount == 1)
            }) { f in
            let initial = try prepareSelection(&f)

            f.repository = incompleteProof(initial.issue, at: .pull)
            if path == .settingsAfter {
                let interrupted = try f.prepare(f.delegated(initial.grant))
                try #require(interrupted.findings.interruptedIssues[initial.selection.id]?.number == 7)
                try registerLaterProject(&f)
                guard case .recorded(let reply, let after) = try f.environment.persist(interrupted.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: reply)
                try #require(reply.kind == .refused && saved.rechecked == [initial.selection.id])
                try #require(saved.holds == [initial.selection.id.uuidString: .observation])
                try #require(Set(after.projects.map(\.id)) == ["review", "later"])
                return
            }

            if path == .settingsClaimed {
                try registerLaterProject(&f)
                let currentGrant = try f.delegate([primary])
                f.repository = incompleteProof(initial.issue, at: .pull)
                let interrupted = try f.prepare(f.delegated(currentGrant))
                try #require(interrupted.findings.interruptedIssues[initial.selection.id]?.number == 7)
                replacementGrant = initial.grant
                guard case .recorded(let reply, let after) = try f.environment.persist(interrupted.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: reply)
                try #require(reply.kind == .refused && saved.rechecked == [initial.selection.id])
                try #require(saved.holds == [initial.selection.id.uuidString: .observation])
                try #require(after.uses.isEmpty)
                return
            }
            try registerLaterProject(&f)
            let stale = try f.prepare(f.delegated(initial.grant))
            try #require(stale.findings.observed.isEmpty)
            try #require(stale.findings.interruptedIssues.isEmpty)
            guard case .recorded(let reply, let after) = try f.environment.persist(stale.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: reply)
            try #require(reply.kind == .refused && saved.rechecked.isEmpty && saved.holds.isEmpty)
            try #require(after.selection(initial.selection.id) == initial.selection && after.uses.isEmpty)
        }
    }

    @Test func aSelectionGrantSpentAfterItsSourceCanExplainAnInterruption() throws {
        let term = pinned(23, pull: 11)
        let primary = Candidate(item: "https://github.com/example/review/pull/7", requirements: [term])
        try checkVisit("source eligible grant spent later", valid: true) { f in
            f.repository = linkedRepository(verified: [23])
            try f.register()
            try f.select(primary)
            let selected = try f.selection
            let issue = try #require(selected.observation.issue)
            let ten = Candidate(item: "https://github.com/example/review/pull/10", requirements: [])
            let grant = try f.delegate([ten, primary])

            f.repository = grantRosterRepository(issue: issue, read: .interrupted)
            let interrupted = try f.prepare(f.delegated(grant))
            try #require(interrupted.current.uses.isEmpty)
            try #require(interrupted.findings.observed.map(\.value.target.number) == [10])
            try #require(interrupted.findings.interruptedIssues[selected.id]?.number == 7)

            f.repository = grantRosterRepository(issue: issue, read: .complete)
            let consumed = try f.submit(f.delegated(grant))
            let afterUse = try f.records
            try #require(consumed.kind == .committed && afterUse.uses.count == 1)
            try #require(afterUse.selections.map(\.target.number) == [7, 10])
            guard case .recorded(let refused, let afterRefusal) = try f.environment.persist(interrupted.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            try #require(refused.kind == .refused && saved.sourceRevision == interrupted.current.revision)
            try #require(refused.revision == consumed.revision.map { $0 + 1 })
            try #require(afterRefusal.uses == afterUse.uses)
            try #require(saved.interruptedIssues?[selected.id]?.number == 7)
        }
    }

    enum MergeConfirmationOrder: CaseIterable {
        case earlier, tied, later, between
        case siblingEarlier, siblingTied, siblingLater
    }

    @Test(arguments: MergeConfirmationOrder.allCases)
    func aSavedMergeNeedsLaterConfirmationOfTheSamePull(_ order: MergeConfirmationOrder) throws {
        let term = pinned(22, pull: 10)
        let siblingOrder = order == .siblingEarlier || order == .siblingTied || order == .siblingLater
        let sibling = pinned(23, pull: order == .between || siblingOrder ? 10 : 11)
        let interruptedAt = order == .between ? sibling.issue : term.issue
        let conflict = String(repeating: "c", count: 64)
        let conflictIssue = siblingOrder ? sibling.issue : term.issue
        let superseded = order == .later || order == .between || order == .siblingLater
        var reductionRevision: Int?
        try checkVisit("saved merge order \(order)", valid: superseded, alter: { db, facts in
            guard !superseded else { return }
            let revision = try #require(reductionRevision)
            let id = try #require(facts.selections.first?.id)
            try changeVisits(db, at: revision) { _, _, ids, holds in
                try #require(ids == [id])
                try #require(holds.removeValue(forKey: id.uuidString) == .observation)
            }
        }) { f in
            f.repository = linkedRepository(verified: [22, 23])
            try f.register()
            try f.select(Candidate(item: "https://github.com/example/review/pull/7", requirements: [term, sibling]))
            let selected = try f.selection
            let request = Refresh(selection: selected.id, revision: selected.revision)
            var failureReader = f
            failureReader.repository = interruptedMerge(
                try #require(selected.observation.issue), conflict: conflict, conflictingIssue: conflictIssue)
            let interruptedReader = failureReader
            let delayed = LockIsolated<Prepared?>(nil)
            f.repository = linkedRepository(
                verified: siblingOrder ? [22] : [22, 23], pending: siblingOrder ? [23] : [], pullOrder: { key in
                guard key == interruptedAt else { return RepositoryClient.nextRead() }
                let failed = try interruptedReader.prepare(.refresh(request))
                delayed.setValue(failed)
                let partial = try #require(failed.findings.interruptedIssues[selected.id])
                let failedOrder = try #require(partial.dependencies[conflictIssue]?.pullReadOrder)
                if siblingOrder {
                    switch order {
                    case .siblingEarlier: return failedOrder - 1
                    case .siblingTied: return failedOrder
                    case .siblingLater: return failedOrder + 1
                    default: throw DuskError.incompatible
                    }
                }
                switch order {
                case .earlier: return failedOrder - 1
                case .tied: return failedOrder
                case .later: return failedOrder + 1
                case .between: return RepositoryClient.nextRead()
                default: throw DuskError.incompatible
                }
            })
            let confirmed = try f.prepare(.refresh(request))
            let failed = try #require(delayed.value)
            let partial = try #require(failed.findings.interruptedIssues[selected.id])
            try #require(partial.dependencies[conflictIssue]?.merge == conflict)
            try #require(partial.dependencies[term.issue]?.observedHead == term.head)
            try #require(partial.dependencies[term.issue]?.rejectedHead == nil)
            try #require(partial.dependencies[sibling.issue]?.rejectedHead == nil)
            try #require(partial.blockers[pinned(24).issue] == "issue-24")
            try #require(partial.failedDetails[pinned(24).issue]?.issueID == "issue-24")
            let confirmation = try #require(confirmed.findings.observed.first?.progress.dependencies[term.issue])
            try #require(confirmation.delivery?.id == partial.dependencies[term.issue]?.delivery?.id)
            let failedOrder = try #require(partial.dependencies[conflictIssue]?.pullReadOrder)
            let confirmedOrder = try #require(confirmation.pullReadOrder)
            if siblingOrder {
                let pending = try #require(confirmed.findings.observed.first?.progress.dependencies[sibling.issue])
                try #require(pending.delivery == nil && pending.pullReadOrder == nil)
                let expected = order == .siblingEarlier ? failedOrder - 1
                    : order == .siblingTied ? failedOrder : failedOrder + 1
                try #require(confirmedOrder == expected)
                try #require(partial.dependencies[sibling.issue]?.delivery?.id == "pull-10")
            } else if order == .between {
                let siblingConfirmation = try #require(confirmed.findings.observed.first?.progress.dependencies[sibling.issue])
                let siblingOrder = try #require(siblingConfirmation.pullReadOrder)
                try #require(confirmedOrder < failedOrder && siblingOrder > failedOrder)
                try #require(siblingConfirmation.delivery == confirmation.delivery)
            } else {
                let siblingConfirmation = try #require(confirmed.findings.observed.first?.progress.dependencies[sibling.issue])
                let expected = order == .earlier ? failedOrder - 1 : order == .tied ? failedOrder : failedOrder + 1
                try #require(confirmedOrder == expected)
                try #require(siblingConfirmation.delivery != confirmation.delivery)
            }

            guard case .recorded(let confirmedReply, _) = try f.environment.persist(confirmed.decide()),
                  case .recorded(let refused, _) = try f.environment.persist(failed.decide()) else {
                throw DuskError.stale
            }
            let saved = try savedEvidence(f, for: refused)
            try #require(confirmedReply.kind == .committed && refused.kind == .refused)
            try #require(saved.interruptedIssues?[selected.id]?.dependencies[term.issue]?.observedHead == nil)
            try #require(saved.interruptedIssues?[selected.id]?.dependencies[conflictIssue]?.merge == conflict)
            try #require((saved.holds[selected.id.uuidString] == .observation) == !superseded)
            try #require(saved.rechecked == [selected.id])
            reductionRevision = refused.revision
        }
    }

    enum CheckoutConfirmationOrder: CaseIterable { case earlier, tied, later, missing }
    enum CheckoutInterruptedCommand: CaseIterable { case refresh, select }

    @Test(arguments: CheckoutConfirmationOrder.allCases, CheckoutInterruptedCommand.allCases)
    func aLaterCheckoutCanExplainACompletedInterruptedRead(
        _ order: CheckoutConfirmationOrder, _ command: CheckoutInterruptedCommand
    ) throws {
        func verify(
            closed: Bool, priorProof: Bool = false, amended: Bool = false, lateFetch: Bool = false
        ) throws {
            let superseded = order == .later
            let proof = pinned(22, pull: 12)
            let hasProof = priorProof || amended
            var reductionRevision: Int?
            var confirmationRevision: Int?
            try checkVisit(
                "completed checkout order \(order) \(command) closed \(closed) proof \(priorProof) amended \(amended) late fetch \(lateFetch)",
                valid: superseded && !lateFetch, alter: { db, facts in
                    if lateFetch {
                        let revision = try #require(confirmationRevision)
                        let id = try #require(facts.selections.first?.id)
                        try changeVisits(db, at: revision) { evidence, _, _, _ in
                            var read = try #require(evidence.confirmations?[id])
                            let fetch = try #require(read.fetchStarted)
                            let issue = try #require(read.issue)
                            let listing = try #require(read.listing)
                            let checkout = try #require(read.checkout)
                            try #require(fetch < issue && issue < listing && listing < checkout)
                            read.fetchStarted = checkout + 1
                            evidence.confirmations?[id] = read
                        }
                        return
                    }
                    guard !superseded else { return }
                    let revision = try #require(reductionRevision)
                    let id = try #require(facts.selections.first?.id)
                    try changeVisits(db, at: revision) { _, _, ids, holds in
                        try #require(ids == [id])
                        try #require(holds.removeValue(forKey: id.uuidString) == .observation)
                    }
                }) { f in
                f.repository = linkedRepository(verified: priorProof ? [22] : [], pending: amended ? [22] : [])
                try f.register()
                try f.select(Candidate(item: "https://github.com/example/review/pull/7",
                    requirements: priorProof ? [proof] : []))
                let selected = try f.selection
                if amended {
                    let pending = try #require(selected.observation.prerequisites.first { $0.requirement == proof.issue })
                    try #require(!pending.verified && pending.outcome == .mergedDelivery && pending.delivery == nil)
                }
                let request = Refresh(selection: selected.id, revision: selected.revision,
                                      requirements: amended ? [proof] : nil)
                let failedChange: Change = switch command {
                case .refresh: .refresh(request)
                case .select: .select(try Choice(expected: f.expected, project: "review", candidate: selected.candidate))
                }
                var failureReader = f
                failureReader.repository = interruptedCheckout(try #require(selected.observation.issue),
                    closed: closed, priorProof: hasProof ? proof : nil)
                let interruptedReader = failureReader
                let delayed = LockIsolated<Prepared?>(nil)
                f.repository = checkedRepository(checkoutOrder: {
                    let failed = try interruptedReader.prepare(failedChange)
                    delayed.setValue(failed)
                    let partial = try #require(failed.findings.interruptedIssues[selected.id])
                    let lowerBounds = [partial.issueReadOrder].compactMap { $0 } + partial.dependencies.values.flatMap { detail in
                        [detail.readOrder, detail.pullReadOrder, detail.linkReadOrder].compactMap { $0 }
                    }
                    let lower = try #require(lowerBounds.max())
                    switch order {
                    case .earlier: return lower - 1
                    case .tied: return lower
                    case .later: return try #require(partial.checkoutReadOrder).advanced(by: 1)
                    case .missing: return nil
                    }
                }, verified: hasProof ? [proof] : [])
                let confirmed = try f.prepare(.refresh(request))
                let failed = try #require(delayed.value)
                let partial = try #require(failed.findings.interruptedIssues[selected.id])
                let detail = try #require(partial.dependencies[pinned(23).issue])
                try #require(detail.closed == closed && detail.delivery == nil)
                if hasProof {
                    try #require(Set(partial.blockers.keys) == [pinned(23).issue])
                    try #require(Set(partial.dependencies.keys) == [proof.issue, pinned(23).issue])
                }
                if priorProof {
                    let savedProof = try #require(partial.dependencies[proof.issue])
                    try #require(savedProof.closed && savedProof.delivery?.id == "pull-12")
                    try #require(savedProof.pullReadOrder != nil && savedProof.linkReadOrder != nil)
                    try #require(savedProof.merge == AdmissionFixture.tree && savedProof.rejectedHead == nil)
                }
                if order == .later {
                    try #require(confirmed.findings.observed.first?.progress.checkoutReadOrder == partial.checkoutReadOrder?.advanced(by: 1))
                }
                try #require(partial.checkoutReadOrder != nil)

                guard case .recorded(let confirmedReply, _) = try f.environment.persist(confirmed.decide()) else {
                    throw DuskError.stale
                }
                confirmationRevision = confirmedReply.revision
                if order == .later && hasProof {
                    let confirmationEvidence = try savedEvidence(f, for: confirmedReply)
                    let read = try #require(confirmationEvidence.confirmations?[selected.id])
                    let fetch = try #require(read.fetchStarted)
                    let issue = try #require(read.issue)
                    let listing = try #require(read.listing)
                    let checkout = try #require(read.checkout)
                    let confirmedProof = try #require(read.deliveries?[proof.issue])
                    try #require(fetch < issue && issue < listing)
                    try #require(listing < confirmedProof.issue && confirmedProof.issue < confirmedProof.pull)
                    try #require(confirmedProof.pull < confirmedProof.link && confirmedProof.link < checkout)
                    try #require(confirmedProof.issueID == "issue-22")
                    try #require(confirmedProof.delivery.item == proof.delivery)
                }
                guard case .recorded(let refused, let current) = try f.environment.persist(failed.decide()) else {
                    throw DuskError.stale
                }
                let saved = try savedEvidence(f, for: refused)
                let retained = try current.selection(selected.id)
                try #require(confirmedReply.kind == .committed && refused.kind == .refused)
                try #require(saved.interruptedIssues?[selected.id]?.checkoutReadOrder == nil)
                let confirmedRevision = try #require(confirmedReply.revision)
                let refusedRevision = try #require(refused.revision)
                try #require(saved.sourceRevision == failed.current.revision && confirmedRevision < refusedRevision)
                try #require((saved.holds[selected.id.uuidString] == .observation) == !superseded)
                try #require(retained.gap == (superseded ? nil : .observation))
                reductionRevision = refused.revision
            }
        }

        try verify(closed: false)
        try verify(closed: false, priorProof: true)
        if order == .later {
            if command == .refresh {
                try verify(closed: true)
                try verify(closed: false, amended: true)
                try verify(closed: false, priorProof: true, lateFetch: true)
            }
        }
    }
}
