import DuskInterface
@testable import DuskService
import Foundation
import SystemConfiguration
import Testing

extension ServiceFaults {
    @Test(arguments: ["clear", "blocked", "appears", "disappears", "issue first", "different terms"], [false, true])
    func rankOnlyConsistentAliases(_ listing: String, _ alternate: Bool) throws {
        let client = try RunningFixture()
        let source = client.source
        try source.updateIssue(number: 22, state: "closed")
        let blocked = try "[[\(source.read("issue22"))]]"
        try source.write("blockers", ["blocked", "disappears"].contains(listing) ? blocked : "[[]]")
        try source.write("next", ["blocked", "appears", "issue first"].contains(listing) ? blocked : "[[]]")
        let extra = Requirement(issue: "example/review#41", result: "Independent review")
        let alias = Candidate(item: "https://github.com/example/review/issues/17",
                              requirements: listing == "different terms" ? [extra] : [])
        var items = listing == "issue first" ? [alias, source.candidate] : [source.candidate, alias]
        if alternate {
            try source.updatePull(number: 9)
            try source.updateLinks(number: 9, count: 0)
            items.append(Candidate(item: "https://github.com/example/review/pull/9", requirements: []))
        }
        let owner = try client.start()
        try client.send("project register", ["0", source.settingsFile.path])
        let scope = SelectionScope(project: "review", candidates: items, exclusions: [])
        let permission = try Permission(expected: client.inspect().expected, scope: scope,
                                        validUntil: Int64(Date().timeIntervalSince1970) + 3600, useLimit: 1)
        let allowed = try client.change("authorize-selection", permission)
        let grant = try #require(allowed.reference.flatMap(UUID.init(uuidString:)))
        let before = try client.inspect()
        try #require(before.pending.isEmpty && before.managedCount == 0 && before.uses.isEmpty)
        let choice = Choice(expected: before.expected, project: "review", grant: grant)
        let eligible = listing == "clear" || listing == "different terms"
        let expected: Int? = eligible ? 7 : alternate ? 9 : nil
        let reply = try client.change("select", choice, accepted: expected != nil)
        let after = try client.inspect()
        let reads = try source.read("reads").split(separator: "\n")
        #expect(reads.filter { $0 == "pull7" }.count == 2 && reads.contains("next") && reads.contains("item17"))
        #expect(after.managedCount == 0)
        if let expected {
            let winner = try #require(after.pending.first?.selection)
            #expect(after.pending.count == 1 && winner.target.number == expected)
            #expect(winner.ready && winner.grant == grant)
            #expect(after.uses.map(\.grant) == [grant] && after.uses.first?.operation == winner.id)
            #expect(after.permissions.first?.remainingUses == 0)
        } else {
            #expect(reply.kind == .refused && after.pending.isEmpty && after.uses.isEmpty)
            #expect(after.permissions.first?.remainingUses == 1)
        }
        let lookup = try client.send("receipt", [#require(reply.requestID).uuidString], accepted: expected != nil)
        #expect(try JSONDecoder().decode(Reply.self, from: JSONSerialization.data(withJSONObject: lookup)) == reply)
        #expect(try owner.wait(stopping: true).status == 0)
        try client.checkNoWorker()
    }

    @Test(arguments: [31, 32])
    func nativeListingOutlivesConflictingAlias(_ count: Int) throws {
        let client = try RunningFixture()
        let source = client.source
        let owner = try client.start()
        _ = try client.admit()
        _ = try client.authorize(client.inspect())
        let before = try client.inspect()
        let original = try #require(before.reviews.first)
        try #require(original.authorized.verified && original.selection.observation.prerequisites.isEmpty)
        try source.updateIssue(number: 22, state: "closed")
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        let terms = (100..<(100 + count)).map { Requirement(issue: "example/review#\($0)", result: "Independent evidence") }
        let alias = Candidate(item: "https://github.com/example/review/issues/17", requirements: terms)
        let choice = Choice(expected: before.expected, project: "review", candidate: alias)
        let failed = try client.change("select", choice, accepted: false)
        #expect(failed.message == (count == 32 ? DuskError.observation : DuskError.identity).rawValue)
        let trace = try source.read("reads")
        #expect(trace.contains("item17") && trace.contains("issue17\nblockers"))
        let held = try #require(client.inspect().reviews.first)
        #expect(!held.authorized.verified && held.selection.gap != nil)
        #expect(held.selection.observation.prerequisites.map(\.issueID) == ["I22"])

        try source.write("blockers", "[[]]")
        try client.change("refresh", Refresh(selection: original.selection.id))
        let after = try client.inspect()
        let review = try #require(after.reviews.first)
        #expect(!review.authorized.verified && !review.technicallyReady && review.selection.gap == nil)
        #expect(review.selection.observation.prerequisites.map(\.issueID) == ["I22"])
        #expect(review.selection.candidate == original.selection.candidate && review.task == original.task)
        #expect(review.intents == original.intents && after.uses == before.uses && after.grants == before.grants)
        #expect(try owner.wait(stopping: true).status == 0)
        try client.checkNoWorker()
    }

    @Test(arguments: ["closed", "other checkout", "other pull"])
    func verifiedIssueEditSurvivesTargetRefusal(_ reason: String) throws {
        let client = try RunningFixture()
        let source = client.source
        let owner = try client.start()
        _ = try client.admit()
        _ = try client.authorize(client.inspect())
        let before = try client.inspect()
        let original = try #require(before.reviews.first)
        let title = "EditedDuringIneligibility"
        try source.updateIssue(title: title, state: reason == "closed" ? "closed" : "open")
        if reason == "closed" {
            try client.change("refresh", Refresh(selection: original.selection.id), accepted: false)
        } else {
            // A second PR links the original issue. Its own head may fail checkout verification.
            let other = reason == "other checkout" ? String(repeating: "9", count: source.head.count) : source.head
            try source.updatePull(number: 8, headOverride: other)
            try source.updateLinks(headOverride: other)
            let links = try source.read("links7")
                .replacingOccurrences(of: "PR7", with: "PR8")
                .replacingOccurrences(of: #""number":7"#, with: #""number":8"#)
            try source.write("links8", links)
            if other != source.head {
                try source.write("merge-" + other, #"{"sha":"\#(other)","tree":{"sha":"\#(source.tree)"}}"#)
            }
            let second = Candidate(item: "https://github.com/example/review/pull/8", requirements: [])
            let order = Choice(expected: before.expected, project: "review", candidate: second)
            try client.change("select", order, accepted: false)
            #expect(try source.read("reads").contains("pull8\nlinks8\nissue17\nblockers"))
            if reason == "other checkout" { #expect(try source.read("reads").contains("merge-" + other)) }
            try source.updateLinks()
        }
        let held = try #require(client.inspect().reviews.first)
        #expect(held.selection.target == original.selection.target && !held.authorized.verified)
        #expect(held.selection.observation.issue?.digest == IssueDigest.fingerprint(title: title, body: "UniqueBodyProbe"))
        #expect(held.task.baseline?.changes == 1)
        try source.updateIssue()
        #expect(try owner.wait(stopping: true).status == 0)
        let restarted = try client.start()
        let current = try client.inspect()
        let restored = try #require(current.reviews.first)
        #expect(current.managedCount == 1 && current.pending.isEmpty && current.uses == before.uses)
        #expect(restored.selection.observation == original.selection.observation && restored.selection.gap == nil)
        #expect(restored.task.baseline?.changes == 2 && !restored.authorized.verified)
        #expect(restored.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
        #expect(restored.task.agreement == original.task.agreement && restored.intents == original.intents)
        #expect(try restarted.wait(stopping: true).status == 0)
        try client.checkNoWorker()
    }
}

extension RepositoryIdentity {
    private func registeredReview(_ source: RepositoryFixture) throws -> AdmissionFixture {
        var fixture = try AdmissionFixture()
        fixture.repository = try .using(source.tools)
        let registration = Registration(history: fixture.fixture.reference.history, revision: 0,
                                        path: source.settingsFile.path, settings: source.settings)
        try #require(fixture.submit(.register(registration)).kind == .committed)
        return fixture
    }

    @Test(arguments: [false, true])
    func changedUnlinkedPullCannotCreateASecondSelection(_ delegated: Bool) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        try source.updateLinks(count: 0)
        try fixture.select(source.candidate)
        let original = try fixture.selection
        try #require(original.target.issueID == nil)
        let pull = try source.read("pull7")
        let links = try source.read("links7")
        try source.write("pull7", pull.replacingOccurrences(of: "PR7", with: "replacement"))
        try source.write("links7", links.replacingOccurrences(of: "PR7", with: "replacement"))
        let command: Change
        if delegated {
            command = try fixture.delegated(fixture.delegate([source.candidate]))
        } else {
            command = try .select(Choice(expected: fixture.expected, project: "review", candidate: source.candidate))
        }
        let refusal = try fixture.submit(command)
        #expect(refusal.kind == .refused)
        let held = try fixture.records
        #expect(held.selections.map(\.id) == [original.id] && held.tasks.isEmpty && held.uses.isEmpty)
        #expect(held.selections.first?.gap == .identity && held.selections.first?.target == original.target)
        try source.write("pull7", pull)
        try source.write("links7", links)
        try fixture.refresh()
        #expect(try fixture.selection.ready && fixture.selection.id == original.id)
    }

    @Test(arguments: ["link", "head", "commit"])
    func pendingDeliveryKeepsItsObservedObject(_ failure: String) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let pull = try source.read("pull8")
        let links = try source.read("links8")
        let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        var candidate = source.candidate
        candidate.requirements = [proof]
        if failure == "link" { try source.updateLinks(number: 8, count: 0) }
        if failure == "head" { candidate.requirements[0].head = String(repeating: "4", count: source.head.count) }
        if failure == "commit" { try source.updateIssue(number: 22) }
        try fixture.select(candidate)
        let original = try fixture.selection
        try #require(!original.ready)
        let request = Change.refresh(Refresh(selection: original.id))
        if failure == "commit" {
            try source.updateIssue(number: 22, state: "closed")
            let commit = try source.read("commit")
            try source.write("commit", "")
            #expect(try fixture.submit(request).kind == .refused)
            try source.write("commit", commit)
        }
        let pending = try fixture.selection
        #expect(!pending.ready && pending.observation.prerequisites.first?.verified == false)
        try source.write("pull8", pull.replacingOccurrences(of: "PR8", with: "other"))
        try source.write("links8", links.replacingOccurrences(of: "PR8", with: "other"))
        func correctHead() throws -> Change {
            let active = try fixture.selection
            return .refresh(Refresh(selection: active.id, revision: active.revision, requirements: [proof]))
        }
        let replacement = try fixture.submit(failure == "head" ? correctHead() : request)
        #expect(replacement.message == DuskError.identity.rawValue)
        #expect(try !fixture.selection.ready)
        try source.write("pull8", pull)
        try source.write("links8", links)
        let restored = try fixture.submit(failure == "head" ? correctHead() : request)
        #expect(restored.kind == .committed)
        #expect(try fixture.selection.ready && fixture.selection.id == original.id)
        #expect(try fixture.selection.observation.prerequisites.first?.delivery?.id == "PR8")
        #expect(try fixture.records.uses.isEmpty)
    }

    @Test(arguments: [false, true])
    func interruptedExplicitDependencyKeepsItsIdentity(_ delayed: Bool) throws {
        let source = try RepositoryFixture()
        let dependency = try RepositoryFixture()
        let fixture = try registeredReview(source)
        // No linked issue or native listing can supply an identity for this prerequisite.
        try source.updateLinks(count: 0)
        var candidate = source.candidate
        let project = "example/dependency"
        candidate.requirements = [Requirement(issue: project + "#22", outcome: .mergedDelivery,
                                               delivery: project + "#8", head: source.head)]
        try fixture.select(candidate)
        let original = try fixture.selection
        try #require(!original.ready && original.observation.prerequisites.first?.issueID == nil)
        let origin = try ControlledProcess(
            dependency.git, ["-C", dependency.checkout.path, "remote", "set-url", "origin", "https://github.com/" + project + ".git"],
            directory: dependency.folder, environment: dependency.environment).wait()
        try #require(origin.status == 0)
        let mapping = ProjectSettings(id: "dependency", repository: project, checkout: dependency.checkout.path)
        let settings = Settings(format: 1, account: "example", projects: source.settings.projects + [mapping])
        let updated = source.settingsFile.deletingLastPathComponent().appendingPathComponent("mapped.json")
        try Wire.encode(settings).write(to: updated, options: .withoutOverwriting)
        try source.write("dependency", #"{"id":100,"full_name":"example/dependency","default_branch":"main"}"#)
        let change = try Registration(history: fixture.fixture.reference.history, revision: fixture.records.settingsRevision,
                                      path: updated.path, settings: settings)
        try #require(fixture.submit(.register(change)).kind == .committed)
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        for name in ["issue22", "pull8", "links8"] {
            let data = try source.read(name).replacingOccurrences(of: "example/review", with: project)
                .replacingOccurrences(of: #""id":99"#, with: #""id":100"#)
            try source.write(name, data)
        }
        let commit = try source.read("commit")
        try source.write("commit", "")
        let request = Change.refresh(Refresh(selection: original.id))
        let proposal = try fixture.prepare(request).decide()
        try #require(source.read("reads").hasSuffix("issue22\npull8\nlinks8\ncommit\n"))
        try #require(proposal.refusal == .observation)
        if delayed { _ = try fixture.delegate([source.candidate]) }
        guard case .recorded(let refusal, _) = try fixture.environment.persist(proposal) else {
            Issue.record("The interrupted dependency needs a durable hold.")
            return
        }
        #expect(refusal.kind == .refused)
        let pending = try #require(fixture.selection.observation.prerequisites.first)
        #expect(pending.issueID == "I22" && !pending.verified)
        try source.write("commit", commit)
        let issue = try source.read("issue22")
        let links = try source.read("links8")
        try source.write("issue22", issue.replacingOccurrences(of: "I22", with: "other"))
        try source.write("links8", links.replacingOccurrences(of: "I22", with: "other"))
        #expect(try fixture.submit(request).message == DuskError.identity.rawValue)
        #expect(try !fixture.selection.ready)
        try source.write("issue22", issue)
        try source.write("links8", links)
        try fixture.refresh()
        #expect(try fixture.selection.ready && fixture.selection.id == original.id)
        #expect(try fixture.records.uses.isEmpty)
    }
}

extension RepositoryIdentity {
    @Test(arguments: ["before assessment", "after assessment", "return to snapshot"], [false, true])
    func orderIssueReadsAtDiscovery(_ ordering: String, _ interrupted: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let refusal: Reply
        let late = ordering != "before assessment"
        do {
            var reader = try registeredReview(source)
            disk = reader.fixture
            try reader.select(source.candidate)
            try #require(reader.submit(.admit(reader.allowAdmission())).kind == .committed)
            try #require(reader.submit(reader.assignment()).kind == .committed)
            let original = try reader.records
            reader.time = 120
            try source.updateIssue(title: "B")
            try reader.refresh()
            let snapshot = try reader.task
            try #require(snapshot.baseline?.changes == 1)
            let assessor = reader
            let repository = reader.repository

            // The reader already has B in its database snapshot. Run a second client on
            // either side of the actual issue read, before the first proposal can commit.
            reader.repository = RepositoryClient(register: repository.register, observe: { project, candidate, projects, progress in
                func assess() throws {
                    try source.write("blockers", "[[]]")
                    if ordering == "return to snapshot" {
                        try source.updateIssue(title: "C")
                        try assessor.refresh()
                    } else {
                        try source.updateIssue(title: "B")
                    }
                    let relay = try assessor.relay(.noImpact)
                    try disk.reference.retainTurn(relay.record)
                    try #require(assessor.submit(.recordAssessment(relay)).kind == .committed)
                    try #require(assessor.gate().verified)
                }
                if late { try assess() }
                try source.updateIssue(title: ordering == "return to snapshot" ? "B" : "C")
                if interrupted { try source.write("blockers", "[]") }
                let response = Result { try repository.observe(project, candidate, projects, &progress) }
                if !late { try assess() }
                return try response.get()
            })
            let refresh = try Refresh(selection: reader.selection.id)
            let request = try OwnerRequest(command: .refresh, input: Wire.encode(refresh), requestID: UUID())
            let job = Job(id: UUID(), caller: OwnerID.current, request: request, reply: { _ in })
            guard case .observed(let prepared) = try reader.environment.prepare(job) else {
                Issue.record("Refresh skipped the controlled read.")
                return
            }
            instruction = prepared.instruction
            try #require(prepared.current.tasks.first == snapshot && prepared.time == 120)
            try #require(prepared.findings.gap == (interrupted ? .observation : nil))
            let assessed = try assessor.records
            try #require(assessed.assessments.count == 1)
            guard case .recorded(let response, let committed) = try reader.environment.persist(prepared.decide()) else {
                Issue.record("The observed edit needs a durable disposition.")
                return
            }
            refusal = response
            #expect(response.kind == .refused && response.message == DuskError.stale.rawValue)
            #expect(committed.assessments == assessed.assessments && committed.intents == original.intents)
            #expect(committed.grants == original.grants && committed.uses == original.uses)
            #expect(try reader.gate().verified == !late)
            if late {
                let last = ordering == "return to snapshot" ? "B" : "C"
                #expect(try reader.selection.observation.issue?.digest == IssueDigest.fingerprint(
                    title: last, body: "UniqueBodyProbe"))
                #expect(try reader.task.baseline?.pendingChanges == true)
                #expect(committed.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
            } else {
                #expect(committed.tasks == assessed.tasks && committed.selections == assessed.selections)
                #expect(committed.obligations == assessed.obligations)
            }
            saved = try reader.records
            guard case .reply(let replay) = try reader.environment.prepare(job) else {
                Issue.record("Replay started another external read.")
                return
            }
            #expect(replay == response)
        }

        var resumed = try AdmissionFixture(disk)
        resumed.repository = try .using(source.tools)
        resumed.time = 120
        #expect(try resumed.portfolio.lookup(instruction) == refusal)
        #expect(try resumed.records == saved)
        try source.write("blockers", "[[]]")
        try source.updateIssue(title: ordering == "return to snapshot" ? "C" : "B")
        try resumed.refresh()
        #expect(try resumed.gate().verified == !late)
        #expect(try resumed.records.uses == saved.uses)
    }

    @Test func originalSelectionAtCapacityKeepsItsHold() throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        var candidate = source.candidate
        candidate.requirements = (100..<131).map {
            Requirement(issue: "example/review#\($0)", result: "Independent report")
        }
        try fixture.select(candidate)
        let id = try fixture.selection.id
        let request = Change.refresh(Refresh(selection: id))
        try source.updateIssue(number: 22)
        try source.updateIssue(number: 23)
        let two = try "[[\(source.read("issue22")),\(source.read("issue23"))]]"
        try source.write("blockers", two)
        #expect(try fixture.submit(request).kind == .refused)
        let full = try fixture.selection
        #expect(full.observation.prerequisites.count == 32 && full.gap != nil)
        #expect(full.observation.prerequisites.last?.issueID == "I22")
        try source.write("blockers", "[[]]")
        #expect(try fixture.submit(request).kind == .refused)
        let held = try fixture.selection
        #expect(held.id == id && held.candidate == candidate && held.gap != nil && !held.ready)
        #expect(held.observation.prerequisites.count == 32)
    }
}

extension RepositoryIdentity {
    @Test(arguments: ["reopened", "link lost", "different delivery", "different issue", "equivalent", "extra term"])
    func compareCommonProofsAcrossDesignations(_ change: String) throws {
        let source = try RepositoryFixture()
        var fixture = try registeredReview(source)
        for number in [22, 23] { try source.updateIssue(number: number, state: "closed") }
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        for number in [8, 9] {
            try source.updatePull(merged: true, state: "closed", number: number)
            try source.updateLinks(number: number)
        }
        let secondLink = try source.read("links9").replacingOccurrences(of: "I22", with: "I23")
            .replacingOccurrences(of: #""number":22"#, with: #""number":23"#)
        try source.write("links9", secondLink)
        let name = "example/review"
        let url = "https://github.com/" + name
        var pull = source.candidate
        pull.requirements = [
            Requirement(issue: name + "#22", outcome: .mergedDelivery, delivery: name + "#8", head: source.head),
            Requirement(issue: name + "#23", outcome: .mergedDelivery, delivery: name + "#9", head: source.head),
        ]
        var alias = Candidate(item: url + "/issues/17", requirements: [
            Requirement(issue: url + "/issues/23", outcome: .mergedDelivery, delivery: url + "/pull/9", head: source.head),
            Requirement(issue: url + "/issues/22", outcome: .mergedDelivery, delivery: url + "/pull/8", head: source.head),
        ])
        if change == "extra term" {
            alias.requirements.append(Requirement(issue: name + "#24", result: "Independent evidence"))
        }
        let repository = fixture.repository
        fixture.repository = RepositoryClient(register: repository.register, observe: { project, candidate, projects, progress in
            if candidate.item == url + "/issues/17" {
                switch change {
                case "reopened":
                    try source.updateIssue(number: 22)
                    try source.write("blockers", "[[\(source.read("issue22"))]]")
                case "link lost":
                    try source.updateLinks(number: 8, count: 0)
                case "different delivery":
                    for key in ["pull8", "links8"] {
                        try source.write(key, source.read(key).replacingOccurrences(of: "PR8", with: "replacement"))
                    }
                case "different issue":
                    for key in ["issue23", "links9"] {
                        try source.write(key, source.read(key).replacingOccurrences(of: "I23", with: "replacement"))
                    }
                default: break
                }
            }
            return try repository.observe(project, candidate, projects, &progress)
        })
        let grant = try fixture.delegate([pull, alias])
        let prepared = try fixture.prepare(fixture.delegated(grant))
        let reads = prepared.findings.observed
        try #require(reads.count == 2 && reads[0].value.ready)
        try #require(reads[1].value.ready == ["equivalent", "different delivery", "different issue"].contains(change))
        guard case .recorded(let reply, let facts) = try fixture.environment.persist(prepared.decide()) else {
            Issue.record("Expected a durable selection decision.")
            return
        }
        let allowed = change == "equivalent" || change == "extra term"
        #expect(reply.kind == (allowed ? .committed : .refused))
        #expect(facts.selections.map(\.candidate) == (allowed ? [pull] : []))
        #expect(facts.uses.map(\.grant) == (allowed ? [grant] : []))
    }
}

extension RepositoryIdentity {
    @Test(arguments: [false, true], ["open", "open interrupted", "link", "link interrupted"])
    func orderBlockerDetailAgainstDelivery(_ later: Bool, _ failureMode: String) throws {
        let interrupted = failureMode.hasSuffix("interrupted")
        let missingLink = failureMode.hasPrefix("link")
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let failure: Reply
        let instruction: Instruction
        do {
            var reader = try registeredReview(source)
            disk = reader.fixture
            try reader.select(source.candidate)
            try #require(reader.submit(.admit(reader.allowAdmission())).kind == .committed)
            try #require(reader.submit(reader.assignment()).kind == .committed)
            let original = try reader.records
            try source.updateIssue(number: 22, state: "closed")
            try source.write("blockers", "[[\(source.read("issue22"))]]")
            try reader.refresh()
            let initial = try reader.selection
            try #require(!initial.ready && initial.observation.prerequisites.first?.issueID == "I22")
            try source.updatePull(merged: true, state: "closed", number: 8)
            try source.updateLinks(number: 8)
            let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                    delivery: "example/review#8", head: source.head)
            let supply = Refresh(selection: initial.id, revision: initial.revision, requirements: [proof])
            if missingLink {
                try #require(reader.submit(.refresh(supply)).kind == .committed)
                try #require(reader.gate().verified)
                try source.updateIssue(number: 22)
                try source.write("blockers", "[[\(source.read("issue22"))]]")
                try reader.refresh()
                try #require(!reader.gate().verified)
            }
            let pending = try reader.selection
            let supplier = reader
            let repository = reader.repository
            let commit = try source.read("commit")

            reader.repository = RepositoryClient(register: repository.register, observe: { project, candidate, projects, progress in
                func supplyDelivery() throws {
                    try source.updateIssue(number: 22, state: "closed")
                    try source.write("blockers", "[[\(source.read("issue22"))]]")
                    try source.write("commit", commit)
                    try source.updateLinks(number: 8)
                    let update = missingLink ? Refresh(selection: pending.id) : supply
                    try #require(supplier.submit(.refresh(update)).kind == .committed)
                    try #require(supplier.gate().verified)
                }
                if later { try supplyDelivery() }
                try source.updateIssue(number: 22, state: missingLink ? "closed" : "open")
                if missingLink { try source.updateLinks(number: 8, count: 0) }
                try source.write("blockers", "[[\(source.read("issue22"))]]")
                if interrupted { try source.write("commit", "") }
                let response = Result { try repository.observe(project, candidate, projects, &progress) }
                if !later { try supplyDelivery() }
                return try response.get()
            })
            let prepared = try reader.prepare(.refresh(Refresh(selection: pending.id)))
            try #require(prepared.current.selections.first == pending)
            try #require(prepared.findings.gap == (interrupted ? .observation : nil))
            if !interrupted {
                let check = try #require(prepared.findings.observed.first?.value.prerequisites.first)
                try #require(!check.verified && check.evidence.contains(missingLink ? "unverified" : "open"))
            }
            let proven = try supplier.selection
            try #require(proven.ready && proven.revision > pending.revision)
            instruction = prepared.instruction
            guard case .recorded(let reply, let records) = try reader.environment.persist(prepared.decide()) else {
                Issue.record("The stale request needs its own receipt.")
                return
            }
            saved = records
            failure = reply
            #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            #expect(try reader.gate().verified == !later)
            let current = try reader.selection
            #expect(current.ready == !later)
            #expect(current.observation.prerequisites.first?.delivery == proven.observation.prerequisites.first?.delivery)
            if !later { #expect(current == proven) }
            #expect(records.tasks == original.tasks && records.intents == original.intents && records.uses == original.uses)
            #expect(records.grants == original.grants && current.candidate == pending.candidate)
            guard case .recorded(let replay, let same) = try reader.environment.persist(prepared.decide()) else {
                Issue.record("Replay lost the stale refusal.")
                return
            }
            #expect(replay == reply && same == records)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == failure)
        #expect(try reopened.gate().verified == !later)
        try source.write("commit", #"{"sha":"\#(source.head)","tree":{"sha":"\#(source.tree)"}}"#)
        try source.write("blockers", "[[]]")
        try reopened.refresh()
        #expect(try reopened.gate().verified == !later)
        try source.updateIssue(number: 22, state: "closed")
        try source.updateLinks(number: 8)
        try reopened.refresh()
        #expect(try reopened.gate().verified)
        #expect(try reopened.records.uses == saved.uses && reopened.records.intents == saved.intents)
    }
}

extension RepositoryIdentity {
    @Test func configuredMacNameHasOneExactBinding() throws {
        #expect(try ObservationTools.hostName("Review-Mac-2") == "review-mac-2.local")
        #expect(try ObservationTools.hostName(String(repeating: "a", count: 63)).hasSuffix(".local"))
        let invalid: [String?] = [nil, "", " ", "bad name", "bad\n", "not.local", "bad_name",
                                  "-bad", "bad-", "é", String(repeating: "a", count: 64)]
        for name in invalid {
            #expect(throws: DuskError.identity) { try ObservationTools.hostName(name) }
        }

        let source = try RepositoryFixture()
        let project = try source.register()
        let configured = try #require(SCDynamicStoreCopyLocalHostName(nil) as String?)
        let exact = configured.lowercased() + ".local"
        let observed = try source.observe(project)
        let matchesExpectedHost = observed.target.checkout.host == exact && project.checkout.host == exact
        #expect(matchesExpectedHost)
        for changed in [exact + ".other", exact.uppercased()] {
            let old = project.checkout
            let alternate = Checkout(host: changed, root: old.root, gitDirectory: old.gitDirectory,
                                     commonDirectory: old.commonDirectory, branch: old.branch,
                                     origin: old.origin, commit: old.commit, tree: old.tree)
            let mismatched = Project(id: project.id, repository: project.repository,
                                     primaryBranch: project.primaryBranch, account: project.account,
                                     checkout: alternate, routing: project.routing)
            #expect(throws: DuskError.identity) { try source.observe(mismatched) }
        }
    }
}

extension RepositoryIdentity {
    @Test func unrequestedDeliveryDoesNotInvalidateANewerProof() throws {
        let source = try RepositoryFixture()
        var reader = try registeredReview(source)
        try reader.select(source.candidate)
        try #require(reader.submit(.admit(reader.allowAdmission())).kind == .committed)
        try #require(reader.submit(reader.assignment()).kind == .committed)
        try source.updateIssue(number: 22, state: "closed")
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        try reader.refresh()
        let pending = try reader.selection
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        let supply = Refresh(selection: pending.id, revision: pending.revision, requirements: [proof])
        let supplier = reader
        let repository = reader.repository
        reader.repository = RepositoryClient(register: repository.register, observe: { project, candidate, projects, progress in
            try #require(supplier.submit(.refresh(supply)).kind == .committed)
            try #require(candidate.requirements.first?.delivery == nil)
            return try repository.observe(project, candidate, projects, &progress)
        })
        let observed = try reader.prepare(.refresh(Refresh(selection: pending.id)))
        try #require(observed.findings.observed.first?.value.prerequisites.first?.verified == false)
        let current = try supplier.records
        _ = try reader.environment.persist(observed.decide())
        #expect(try reader.gate().verified)
        #expect(try reader.records.selections == current.selections && reader.records.uses == current.uses)
    }

    @Test func repeatOfVerifiedProofKeepsTheSelectionRevision() throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        var candidate = source.candidate
        candidate.requirements = [Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                               delivery: "example/review#8", head: source.head)]
        try fixture.select(candidate)
        let original = try fixture.selection
        try #require(original.ready)
        let alias = Candidate(item: "https://github.com/example/review/issues/17", requirements: candidate.requirements)
        let grant = try fixture.delegate([candidate, alias])
        #expect(try fixture.submit(fixture.delegated(grant)).kind == .refused)
        #expect(try fixture.selection == original)
        #expect(try fixture.records.uses.isEmpty)
    }
}
