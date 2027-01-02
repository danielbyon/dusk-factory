import Clocks
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import SystemConfiguration
import Testing
import os

extension ServiceFaults {
    @Test func refreshOfPairedIssueAndPullKeepsOneReview() throws {
        let client = try RunningFixture()
        let source = client.source
        let owner = try client.start()
        try client.send("project register", ["0", source.settingsFile.path])
        let pair = Candidate(item: "https://github.com/example/review/issues/17",
                             pullRequest: source.candidate.item, requirements: [])
        try client.change("select", Choice(expected: client.inspect().expected, project: "review", candidate: pair))
        let first = try #require(client.inspect().pending.first?.selection)
        let refresh = Refresh(selection: first.id)
        try source.updateLinks(count: 0)
        try client.change("refresh", refresh, accepted: false)
        let waiting = try client.inspect()
        #expect(waiting.managedCount == 0 && waiting.reviews.isEmpty)
        #expect(waiting.pending.map(\.selection.id) == [first.id])
        #expect(waiting.pending.first?.selection.gap == .identity)

        try source.updateLinks()
        try client.change("refresh", refresh)
        let eligible = try client.inspect()
        let current = try #require(eligible.pending.first?.selection)
        try #require(current.ready && current.target == first.target)
        let scope = AdmissionScope(selection: current.id, revision: current.revision, head: source.head,
                                   agreement: AdmissionFixture.agreement)
        let permit = Permission(expected: eligible.expected, scope: scope, validUntil: 4_000_000_000, useLimit: 1)
        let approval = try client.change("authorize-admission", permit)
        let grant = try #require(approval.reference.flatMap(UUID.init(uuidString:)))
        try client.change("admit", Admission(expected: client.inspect().expected, selection: current.id,
                                               revision: current.revision, grant: grant))
        _ = try client.authorize(client.inspect())
        let admitted = try client.inspect()
        let original = try #require(admitted.reviews.first)
        try #require(original.authorized.verified && original.technicallyReady)

        try source.updateLinks(count: 0)
        try client.change("refresh", refresh, accepted: false)
        let held = try client.inspect()
        #expect(held.managedCount == 1 && held.pending.isEmpty)
        let review = try #require(client.inspect("task show", original.task.id).reviews.first)
        #expect(!review.authorized.verified && !review.technicallyReady && review.selection.gap == .identity)
        #expect(review.task == original.task && review.intents == original.intents && held.uses == admitted.uses)
        try source.updateLinks()
        try client.change("refresh", refresh)
        let restored = try client.inspect()
        #expect(restored.pending.isEmpty && restored.reviews.first?.authorized.verified == true)
        #expect(restored.reviews.first?.intents == original.intents && restored.uses == admitted.uses)
        #expect(try owner.wait(stopping: true).status == 0)
        try client.checkNoWorker()
    }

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

    @Test(arguments: ["closed", "other checkout", "other pull", "refresh", "refresh checkout", "authorize"])
    func verifiedIssueEditSurvivesTargetRefusal(_ reason: String) throws {
        let client = try RunningFixture()
        let source = client.source
        let owner = try client.start()
        _ = try client.admit()
        _ = try client.authorize(client.inspect())
        let before = try client.inspect()
        let original = try #require(before.reviews.first)
        let second = Candidate(item: "https://github.com/example/review/pull/8", requirements: [])
        let order = Choice(expected: before.expected, project: "review", candidate: second)
        let existing = reason.hasPrefix("refresh") || reason == "authorize"
        if existing {
            try source.updatePull(number: 8)
            try source.updateLinks(number: 8, count: 0)
            try client.change("select", order)
        }
        let title = "EditedDuringIneligibility"
        try source.updateIssue(title: title, state: reason == "closed" ? "closed" : "open")
        if reason == "closed" {
            try client.change("refresh", Refresh(selection: original.selection.id), accepted: false)
        } else {
            // A second PR links the original issue. Its own head may fail checkout verification.
            let other = reason.hasSuffix("checkout") ? String(repeating: "9", count: source.head.count) : source.head
            try source.updatePull(number: 8, headOverride: other)
            try source.updateLinks(headOverride: other)
            try source.linkSecondPullToFirstIssue()
            if other != source.head {
                try source.write("merge-" + other, #"{"sha":"\#(other)","tree":{"sha":"\#(source.tree)"}}"#)
            }
            if existing {
                let state = try client.inspect()
                let unlinked = try #require(state.pending.first?.selection)
                try #require(unlinked.target.number == 8 && unlinked.target.issueID == nil)
                if reason == "authorize" {
                    let scope = AdmissionScope(selection: unlinked.id, revision: unlinked.revision,
                                               head: source.head, agreement: AdmissionFixture.agreement)
                    let grant = Permission(expected: state.expected, scope: scope, validUntil: 4_000_000_000, useLimit: 1)
                    try client.change("authorize-admission", grant, accepted: false)
                } else {
                    try client.change("refresh", Refresh(selection: unlinked.id), accepted: false)
                }
                let refused = try client.inspect()
                #expect(refused.pending.first?.selection.target == unlinked.target)
                #expect(refused.pending.first?.selection.gap == .identity)
                #expect(refused.grants == state.grants)
                try source.updatePull(number: 8)
                try source.updateLinks(number: 8, count: 0)
            } else {
                try client.change("select", order, accepted: false)
            }
            #expect(try source.read("reads").contains("pull8\nlinks8\nissue17\nblockers"))
            if reason.hasSuffix("checkout") { #expect(try source.read("reads").contains("merge-" + other)) }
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
        #expect(current.managedCount == 1 && current.pending.count == (existing ? 1 : 0) && current.uses == before.uses)
        #expect(restored.selection.observation == original.selection.observation && restored.selection.gap == nil)
        #expect(restored.task.baseline?.changes == 2 && !restored.authorized.verified)
        #expect(restored.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
        #expect(restored.task.agreement == original.task.agreement && restored.intents == original.intents)
        #expect(try restarted.wait(stopping: true).status == 0)
        try client.checkNoWorker()
    }
}

private extension RepositoryFixture {
    func linkSecondPullToFirstIssue() throws {
        let links = try read("links7")
            .replacingOccurrences(of: "PR7", with: "PR8")
            .replacingOccurrences(of: #""number":7"#, with: #""number":8"#)
        try write("links8", links)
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

    @Test(arguments: ["refresh", "interrupted", "stale"])
    func conflictingPullKeepsTheOriginalIssuesNativeBlockers(_ mode: String) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        try fixture.select(source.candidate)
        try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
        try #require(fixture.submit(fixture.assignment()).kind == .committed)
        let before = try fixture.records
        let linked = try fixture.selection
        try source.updatePull(number: 8)
        try source.updateLinks(number: 8, count: 0)
        let extra = Requirement(issue: "example/review#23", result: "Only requested for PR8")
        try fixture.select(Candidate(item: "https://github.com/example/review/pull/8", requirements: [extra]))
        let other = try #require(fixture.records.selections.last)
        try #require(other.target.number == 8 && other.target.issueID == nil)
        try #require(fixture.gate().verified)
        try source.linkSecondPullToFirstIssue()
        try source.updateIssue(number: 22)
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        if mode == "interrupted" { try source.write("issue22", "") }
        let command = Change.refresh(Refresh(selection: other.id))
        let read = try fixture.prepare(command)
        try #require(source.read("reads").contains("pull8\nlinks8\nissue17\nblockers"))
        try #require(read.findings.gap == (mode == "interrupted" ? .observation : nil))
        if mode == "stale" { _ = try fixture.delegate([source.candidate]) }
        guard case .recorded(let reply, _) = try fixture.environment.persist(read.decide()) else {
            Issue.record("The conflicting target needs a durable refusal.")
            return
        }
        #expect(reply.kind == .refused)
        #expect(try !fixture.gate().verified)
        try source.updateIssue(number: 22)
        try source.write("blockers", "[[]]")
        try fixture.refresh()
        let retained = try fixture.selection
        #expect(retained.target == linked.target && retained.candidate == linked.candidate)
        #expect(retained.observation.prerequisites.map(\.issueID) == ["I22"])
        #expect(try !fixture.gate().verified)
        #expect(try fixture.records.tasks == before.tasks && fixture.records.intents == before.intents)
        #expect(try fixture.records.uses == before.uses)
    }

    @Test(arguments: ["detail", "detail interrupted", "detail stale", "new selection",
                      "listing", "listing interrupted", "listing then original", "wrong object", "listing wrong object", "resume"])
    func dependentPullCannotHideAnIssueEdit(_ path: String) throws {
        let source = try RepositoryFixture()
        var fixture = try registeredReview(source)
        try fixture.select(source.candidate)
        try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
        try #require(fixture.submit(fixture.assignment()).kind == .committed)
        let before = try fixture.records
        let linked = try fixture.selection
        let listed = path.hasPrefix("listing")
        let interrupted = path.hasSuffix("interrupted")
        let wrong = path.hasSuffix("wrong object")
        let requirement = Requirement(issue: "example/review#17", outcome: .mergedDelivery)
        let other = Candidate(item: "https://github.com/example/review/pull/8",
                              requirements: listed ? [] : [requirement])
        try source.updatePull(number: 8)
        try source.updateLinks(number: 8, count: listed ? 1 : 0)
        try source.updateIssue(number: 22)
        if path != "new selection" { try fixture.select(other) }
        try #require(fixture.gate().verified)

        let commit = try source.read("commit")
        let original = try source.read("issue17")
        try source.updateIssue(body: "Transient dependency body")
        if wrong {
            try source.write("issue17", source.read("issue17").replacingOccurrences(of: "I17", with: "different"))
        }
        if listed {
            try source.write("blockers", "[[\(source.read("issue17"))]]")
            if interrupted { try source.write("issue17", "") }
            if path == "listing then original" { try source.write("issue17", original) }
        } else if interrupted {
            try source.write("commit", "")
        }
        let command: Change
        if path == "new selection" {
            command = try .select(Choice(expected: fixture.expected, project: "review", candidate: other))
        } else if path == "resume" {
            try #require(fixture.submit(.pause).kind == .committed)
            let repository = fixture.repository
            fixture.repository = RepositoryClient(register: repository.register, observe: { project, candidate, projects, progress in
                if candidate == other { try source.updateIssue(body: "Transient dependency body") }
                else { try source.updateIssue() }
                return try repository.observe(project, candidate, projects, &progress)
            })
            command = try .resume(fixture.expected)
        } else {
            let choice = try #require(fixture.records.selections.last)
            try #require(choice.target.number == 8)
            command = .refresh(Refresh(selection: choice.id))
        }
        let request = try fixture.prepare(command)
        try #require(source.read("reads").contains(listed ? "issue22\nblockers" : "pull8\nlinks8"))
        try #require(request.findings.gap == (interrupted ? .observation : nil))
        let stale = path == "detail stale"
        if stale { _ = try fixture.delegate([source.candidate]) }
        guard case .recorded(let receipt, let after) = try fixture.environment.persist(request.decide()) else {
            Issue.record("The conflicting observation was lost.")
            return
        }
        #expect(receipt.kind == (stale || interrupted || (wrong && !listed) ? .refused : .committed))
        #expect(try fixture.portfolio.lookup(request.instruction) == receipt)
        #expect(after.tasks.count == 1 && after.selections.count == 2)
        #expect(after.selections.first?.target == linked.target && after.selections.last?.candidate == other)
        #expect(after.intents == before.intents && after.uses == before.uses)
        #expect(after.tasks.first?.baseline?.changes == (wrong ? 0 : path == "listing then original" ? 2 : 1))
        #expect(try fixture.gate().verified == wrong)
        fixture.repository = try .using(source.tools)
        try source.write("commit", commit)
        try source.write("blockers", "[[]]")
        try source.write("issue17", original)
        try fixture.refresh()
        #expect(try fixture.task.baseline?.changes == (wrong ? 0 : 2))
        #expect(try fixture.gate().verified == wrong)
        #expect(try fixture.selection.observation == linked.observation)
        #expect(try fixture.task.agreement == before.tasks.first?.agreement)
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

    private func newlyMappedDependency(_ source: RepositoryFixture) throws -> AdmissionFixture {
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
        return fixture
    }

    @Test(arguments: ["I22", "PR8"])
    func staleSuccessfulReadPinsBothDependencyObjectsWithoutGrantingCredit(_ object: String) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let request: Instruction
        let receipt: Reply
        let saved: Records
        do {
            let fixture = try newlyMappedDependency(source)
            disk = fixture.fixture
            let initial = try fixture.selection
            let scope = AdmissionScope(selection: initial.id, revision: initial.revision,
                                       head: source.head, agreement: AdmissionFixture.agreement)
            let grant = try Permission(expected: fixture.expected, scope: scope, validUntil: 500, useLimit: 1)
            let command = Change.authorizeAdmission(grant)
            let proposal = try fixture.prepare(command).decide()
            request = proposal.input.instruction
            try #require(proposal.refusal == .stale && proposal.selection?.ready == true)
            _ = try fixture.delegate([source.candidate])
            let current = try fixture.records
            switch try fixture.environment.persist(proposal) {
            case .recorded(let reply, _), .recovered(let reply): receipt = reply
            case .stale: receipt = try fixture.submit(command, id: request.request)
            }
            saved = try fixture.records
            #expect(receipt.kind == .refused && receipt.message == DuskError.stale.rawValue)
            #expect(saved.grants == current.grants && saved.uses == current.uses && saved.tasks.isEmpty)
            let held = try #require(fixture.selection.observation.prerequisites.first)
            #expect(held.issueID == "I22" && held.delivery?.id == "PR8")
            #expect(!held.verified && held.delivery?.head == nil)
            #expect(try fixture.selection.candidate == initial.candidate)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.portfolio.lookup(request) == receipt)
        #expect(try reopened.records == saved)
        let refresh = try Change.refresh(Refresh(selection: reopened.selection.id))
        let detail = object == "I22" ? "issue22" : "pull8"
        let original = try source.read(detail)
        let links = try source.read("links8")
        try source.write(detail, original.replacingOccurrences(of: object, with: "other"))
        try source.write("links8", links.replacingOccurrences(of: object, with: "other"))
        #expect(try reopened.submit(refresh).message == DuskError.identity.rawValue)
        #expect(try !reopened.selection.ready)
        try source.write(detail, original)
        try source.write("links8", links)
        try reopened.refresh()
        #expect(try reopened.selection.ready)
        #expect(try reopened.records.grants == saved.grants && reopened.records.uses == saved.uses)
    }

    @Test(arguments: [false, true])
    func interruptedExplicitDependencyKeepsItsIdentity(_ delayed: Bool) throws {
        let source = try RepositoryFixture()
        let fixture = try newlyMappedDependency(source)
        let original = try fixture.selection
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
    @Test(arguments: ["before assessment", "after assessment", "return to snapshot",
                      "dependency before", "dependency after", "linked before", "linked after"], [false, true])
    func orderIssueReadsAtDiscovery(_ ordering: String, _ interrupted: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let refusal: Reply
        let late = !ordering.contains("before")
        let dependency = ordering.hasPrefix("dependency")
        let relinked = ordering.hasPrefix("linked")
        let related = dependency || relinked
        let returning = related || ordering == "return to snapshot"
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
            var inspected = try reader.selection.id
            if related {
                try source.updatePull(number: 8)
                try source.updateLinks(number: 8, count: 0)
                let check = Requirement(issue: "example/review#17", outcome: .mergedDelivery)
                try reader.select(Candidate(item: "https://github.com/example/review/pull/8",
                                            requirements: dependency ? [check] : []))
                let unlinked = try #require(reader.records.selections.last)
                try #require(unlinked.target.number == 8 && unlinked.target.issueID == nil)
                inspected = unlinked.id
                if relinked {
                    try source.linkSecondPullToFirstIssue()
                }
            }
            let commit = try source.read("commit")
            let snapshot = try reader.task
            try #require(snapshot.baseline?.changes == 1)
            let assessor = reader
            let repository = reader.repository

            // The reader already has B in its database snapshot. Run a second client on
            // either side of the actual issue read, before the first proposal can commit.
            reader.repository = RepositoryClient(register: repository.register, observe: { project, candidate, projects, progress in
                func assess() throws {
                    try source.write("blockers", "[[]]")
                    if returning {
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
                try source.updateIssue(title: returning ? "B" : "C")
                if interrupted {
                    if dependency { try source.write("commit", "") }
                    else { try source.write("blockers", "[]") }
                }
                let response = Result { try repository.observe(project, candidate, projects, &progress) }
                if !late {
                    if dependency && interrupted { try source.write("commit", commit) }
                    try assess()
                }
                return try response.get()
            })
            let refresh = Refresh(selection: inspected)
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
                let last = returning ? "B" : "C"
                #expect(try reader.selection.observation.issue?.digest == IssueDigest.fingerprint(
                    title: last, body: "UniqueBodyProbe"))
                #expect(try reader.task.baseline?.pendingChanges == true)
                #expect(committed.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
            } else {
                #expect(committed.tasks == assessed.tasks && committed.selections.first == assessed.selections.first)
                #expect(committed.obligations == assessed.obligations)
            }
            if related {
                #expect(committed.selections.last?.target == assessed.selections.last?.target)
                if relinked { #expect(committed.selections.last?.ready == false) }
            }
            saved = try reader.records
            guard case .reply(let replay) = try reader.environment.prepare(job) else {
                Issue.record("Replay started another external read.")
                return
            }
            #expect(replay == response)
            if dependency && interrupted && late { try source.write("commit", commit) }
        }

        var resumed = try AdmissionFixture(disk)
        resumed.repository = try .using(source.tools)
        resumed.time = 120
        #expect(try resumed.portfolio.lookup(instruction) == refusal)
        #expect(try resumed.records == saved)
        try source.write("blockers", "[[]]")
        try source.updateIssue(title: returning ? "C" : "B")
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
    @Test(arguments: ["reopened", "link lost", "different delivery", "different issue",
                      "different merge", "different head", "equivalent", "extra term"])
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
        let alternate = String(repeating: "b", count: source.head.count)
        if change == "different head" { alias.requirements[1].head = alternate }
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
                case "different merge":
                    try source.updatePull(merged: true, state: "closed", number: 8, merge: alternate)
                case "different head":
                    try source.updatePull(merged: true, state: "closed", number: 8, headOverride: alternate)
                    try source.updateLinks(number: 8, headOverride: alternate)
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
        try #require(reads[1].value.ready == ["equivalent", "different delivery", "different issue",
                                                "different merge", "different head"].contains(change))
        guard case .recorded(let reply, let facts) = try fixture.environment.persist(prepared.decide()) else {
            Issue.record("Expected a durable selection decision.")
            return
        }
        let allowed = change == "equivalent" || change == "extra term"
        #expect(reply.kind == (allowed ? .committed : .refused))
        #expect(facts.selections.map(\.candidate) == (allowed ? [pull] : []))
        #expect(facts.uses.map(\.grant) == (allowed ? [grant] : []))
        #expect(try fixture.portfolio.lookup(prepared.instruction) == reply)
    }
}

extension RepositoryIdentity {
    @Test(arguments: [false, true], ["open", "open interrupted", "link", "link interrupted", "checkout",
                                     "repeat open", "repeat link", "repeat open interrupted", "repeat checkout",
                                     "target", "repeat target", "unlinked", "repeat unlinked",
                                     "paired", "repeat paired", "ambiguous", "repeat ambiguous", "closed", "repeat closed",
                                     "unlinked detail", "target detail", "merged detail",
                                     "issue state", "repeat issue state", "no reverse", "repeat no reverse",
                                     "two reverse", "repeat two reverse", "new reverse", "repeat new reverse",
                                     "default", "repeat default", "branch", "repeat branch",
                                     "wrong base", "repeat wrong base", "forward head", "repeat forward head",
                                     "pull response", "links response", "partial reverse", "repeat partial reverse",
                                     "missing reverse", "wrong reverse", "missing blocker", "wrong blocker",
                                     "repeat missing blocker", "repeat wrong blocker"])
    func orderBlockerDetailAgainstDelivery(_ later: Bool, _ failureMode: String) throws {
        let interrupted = failureMode.hasSuffix("interrupted")
        let repeated = failureMode.hasPrefix("repeat")
        let missingLink = failureMode.split(separator: " ").contains("link")
        let checkout = failureMode.hasSuffix("checkout")
        let paired = failureMode.hasSuffix("paired")
        let ambiguous = failureMode.hasSuffix("ambiguous")
        let closed = failureMode.hasSuffix("closed")
        let unlinked = paired || failureMode.split(separator: " ").contains("unlinked")
        let failedDetail = failureMode.hasSuffix("detail")
        let issueState = failureMode.hasSuffix("issue state")
        let reverse = failureMode.hasSuffix("reverse")
        let blockerLookup = failureMode.hasSuffix("blocker")
        let moved = failureMode.hasSuffix("default") || failureMode.hasSuffix("branch")
        let mapping = failureMode.hasSuffix("branch") ? "branch" : "repository"
        let wrongBase = failureMode.hasSuffix("wrong base")
        let badResponse = failureMode.hasSuffix("forward head") || failureMode.hasSuffix("response")
            || failureMode == "missing reverse" || failureMode.hasSuffix("missing blocker")
        let refusedTarget = paired || ambiguous || closed || issueState || reverse || moved
            || wrongBase || badResponse || blockerLookup
        let target = refusedTarget || unlinked || failedDetail || failureMode.hasSuffix("target")
        let source = try RepositoryFixture()
        let originalLinks = try source.read("item17")
        let originalRepo = try source.read(mapping)
        let disk: Fixture
        let saved: Records
        let failure: Reply
        let instruction: Instruction
        do {
            var reader = try registeredReview(source)
            disk = reader.fixture
            let item = failureMode.hasSuffix("no reverse") || failureMode == "missing reverse"
                ? "example/review#17" : "https://github.com/example/review/issues/17"
            let candidate = paired || issueState || reverse
                ? Candidate(item: item, pullRequest: reverse ? nil : source.candidate.item, requirements: [])
                : source.candidate
            try reader.select(candidate)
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
            if missingLink || repeated {
                try #require(reader.submit(.refresh(supply)).kind == .committed)
                try #require(reader.gate().verified)
            }
            if missingLink && !repeated {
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
                    if moved { try source.write(mapping, originalRepo) }
                    if issueState { try source.updateIssue() }
                    if reverse { try source.write("item17", originalLinks) }
                    try source.updateIssue(number: 22, state: "closed")
                    try source.write("blockers", "[[\(source.read("issue22"))]]")
                    try source.write("commit", commit)
                    try source.updateLinks(number: 8)
                    try source.updatePull()
                    try source.updateLinks()
                    let update = missingLink || repeated ? Refresh(selection: pending.id) : supply
                    try #require(supplier.submit(.refresh(update)).kind == .committed)
                    try #require(supplier.gate().verified)
                }
                if later { try supplyDelivery() }
                try source.updateIssue(number: 22, state: missingLink || checkout || target ? "closed" : "open")
                if missingLink { try source.updateLinks(number: 8, count: 0) }
                if issueState {
                    try source.updateIssue(state: "closed")
                } else if wrongBase {
                    try source.updatePull(baseID: 101)
                } else if failureMode.hasSuffix("forward head") {
                    try source.updateLinks(headOverride: String(repeating: "9", count: source.head.count))
                } else if failureMode == "pull response" {
                    try source.write("pull7", "")
                } else if failureMode == "links response" {
                    try source.updateLinks(incomplete: true)
                } else if moved {
                    try source.write(mapping, originalRepo.replacingOccurrences(of: "main", with: "new-default"))
                } else if failureMode.hasSuffix("partial reverse") {
                    try source.write("item17", originalLinks.replacingOccurrences(of: "false", with: "true"))
                } else if failureMode == "missing reverse" {
                    try source.write("item17", "")
                } else if failureMode == "wrong reverse" {
                    try source.write("item17", originalLinks.replacingOccurrences(of: "I17", with: "other-I17"))
                } else if failureMode.hasSuffix("new reverse") {
                    try source.updatePull(number: 9)
                    try source.updateLinks(number: 9, count: 0)
                    try source.write("item17", originalLinks.replacingOccurrences(of: "PR7", with: "PR9")
                        .replacingOccurrences(of: #""number":7"#, with: #""number":9"#))
                } else if reverse {
                    let count = failureMode.hasSuffix("no reverse") ? 0 : 2
                    let nodes = (7..<(7 + count)).map { number in
                        #"{"id":"PR\#(number)","number":\#(number),"repository":{"nameWithOwner":"example/review"}}"#
                    }.joined(separator: ",")
                    try source.write("item17", """
                        {"data":{"repository":{"issueOrPullRequest":{"__typename":"Issue","id":"I17","number":17,
                        "closedByPullRequestsReferences":{"totalCount":\(count),"pageInfo":{"hasNextPage":false},
                        "nodes":[\(nodes)]}}}}}
                        """)
                } else if unlinked {
                    try source.updateLinks(count: 0)
                } else if ambiguous {
                    try source.updateLinks(count: 2)
                } else if closed || failureMode == "merged detail" {
                    try source.updatePull(merged: failureMode == "merged detail", state: "closed")
                } else if target && !blockerLookup {
                    try source.write("pull7", source.read("pull7").replacingOccurrences(of: "topic", with: "retargeted"))
                }
                if checkout {
                    // The provider agrees on another commit with the same tree as the checkout.
                    let head = String(repeating: "9", count: source.head.count)
                    try source.updatePull(headOverride: head)
                    try source.updateLinks(headOverride: head)
                    try source.write("merge-" + head, #"{"sha":"\#(head)","tree":{"sha":"\#(source.tree)"}}"#)
                }
                try source.write("blockers", "[[\(source.read("issue22"))]]")
                if interrupted { try source.write("commit", "") }
                if failedDetail || failureMode.hasSuffix("missing blocker") {
                    try source.write("issue22", "")
                } else if blockerLookup {
                    // The listing identifies I22. The detail response contradicts it.
                    try source.write("issue22", source.read("issue22").replacingOccurrences(of: "I22", with: "other-I22"))
                }
                let response = Result { try repository.observe(project, candidate, projects, &progress) }
                if !later { try supplyDelivery() }
                return try response.get()
            })
            let prepared = try reader.prepare(.refresh(Refresh(selection: pending.id)))
            try #require(prepared.current.selections.first == pending)
            let expectedGap: DuskError? = badResponse || interrupted || failedDetail ? .observation
                : checkout || refusedTarget ? .identity : nil
            try #require(prepared.findings.gap == expectedGap)
            if checkout {
                let read = try #require(prepared.findings.interruptedIssues[pending.id])
                try #require(read.dependencies[proof.issue]?.closed == true)
                try #require(source.read("reads").contains("merge-" + String(repeating: "9", count: source.head.count)))
            } else if refusedTarget || failedDetail {
                try #require(prepared.decide().selection?.gap == expectedGap)
            } else if target {
                let changed = try #require(prepared.findings.observed.first?.value.target)
                try #require(changed.head.commit == pending.target.head.commit)
                try #require(unlinked ? changed.issueID == nil : changed.head.branch == "retargeted")
                try #require(prepared.decide().selection?.gap == .identity)
            } else if !interrupted {
                let check = try #require(prepared.findings.observed.first?.value.prerequisites.first)
                try #require(!check.verified && check.evidence.contains(missingLink ? "unverified" : "open"))
            }
            let proven = try supplier.selection
            try #require(proven.ready)
            try #require(repeated ? proven.revision == pending.revision : proven.revision > pending.revision)
            instruction = prepared.instruction
            guard case .recorded(let reply, let records) = try reader.environment.persist(prepared.decide()) else {
                Issue.record("The stale request needs its own receipt.")
                return
            }
            saved = records
            failure = reply
            #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            #expect(try reader.gate().verified == !later)
            let status = OwnerRequest(command: .status, input: Data())
            let snapshot = try reader.portfolio.inspect(status, caller: OwnerID.current, time: reader.time)
            let view = try Wire.decode(Inspection.self, from: #require(snapshot.payload))
            #expect(view.pending.isEmpty && view.managedCount == 1)
            let currentReview = try #require(view.reviews.first)
            #expect(currentReview.technicallyReady == !later)
            #expect(currentReview.authorized.verified == !later)
            #expect(currentReview.intents == original.intents)
            let current = try reader.selection
            #expect(current.ready == !later)
            if blockerLookup && later {
                #expect(current.gap != nil)
                #expect(current.observation.prerequisites.first?.issueID == "I22")
            } else if (checkout || target) && later {
                #expect(current.gap == (expectedGap ?? .identity))
            }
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
        if failedDetail || blockerLookup { try source.updateIssue(number: 22, state: "closed") }
        if moved { try source.write(mapping, originalRepo) }
        if issueState { try source.updateIssue() }
        if reverse {
            // A PR-only alias cannot tell us whether the issue still resolves uniquely.
            let other = try Choice(expected: reopened.expected, project: "review", candidate: source.candidate)
            let alias = try reopened.submit(.select(other))
            #expect(alias.kind == (later ? .refused : .committed))
            #expect(try reopened.gate().verified == !later)
            #expect(try reopened.selection == saved.selections.first)
            try source.write("item17", originalLinks)
        }
        try source.updatePull()
        try source.updateLinks()
        try reopened.refresh()
        #expect(try reopened.gate().verified == (!later || checkout || target))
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
    @Test(arguments: ["prior link", "later link", "prior issue", "later issue",
                      "no dependencies", "no dependencies checkout", "rollback"])
    func overlappingTargetsUseTheRelevantCheck(_ mode: String) throws {
        let source = try RepositoryFixture()
        let reader = try registeredReview(source)
        try reader.select(source.candidate)
        try #require(reader.submit(.admit(reader.allowAdmission())).kind == .committed)
        try #require(reader.submit(reader.assignment()).kind == .committed)
        let original = try reader.records
        let issueState = mode.hasSuffix("issue")
        let delivering = mode.hasSuffix("link") || issueState
        let checkout = mode.hasSuffix("checkout")
        if delivering {
            try source.updateIssue(number: 22, state: "closed")
            try source.write("blockers", "[[\(source.read("issue22"))]]")
            try reader.refresh()
        }
        let initial = try reader.selection
        let command = Change.refresh(Refresh(selection: initial.id))
        let first = try reader.prepare(command)
        let initialLink = try #require(first.findings.observed.first?.progress.linkReadOrder)
        let initialIssue = try #require(first.findings.observed.first?.progress.issueReadOrder)
        let commit = try source.read("commit")
        if checkout { try source.write("commit", "") }
        else if issueState { try source.updateIssue(state: "closed") }
        else { try source.updateLinks(count: 0) }
        let conflict = try reader.prepare(command)
        try #require(conflict.decide().selection?.gap == (checkout ? .observation : .identity))
        if checkout { try source.write("commit", commit) }
        else if issueState { try source.updateIssue() }
        else { try source.updateLinks() }

        var supplier = reader
        let positive: Change
        if delivering {
            try source.updatePull(merged: true, state: "closed", number: 8)
            try source.updateLinks(number: 8)
            let requirement = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                          delivery: "example/review#8", head: source.head)
            positive = .refresh(Refresh(selection: initial.id, revision: initial.revision, requirements: [requirement]))
            if mode == "prior link" || issueState {
                // The link can be read before the conflict and the blocker after it.
                // Place the issue read on either side using samples from this same PR.
                let repo = reader.repository
                supplier.repository = RepositoryClient(register: repo.register, observe: { project, candidate, projects, progress in
                    let observed = try repo.observe(project, candidate, projects, &progress)
                    progress?.linkReadOrder = initialLink
                    if mode == "prior issue" { progress?.issueReadOrder = initialIssue }
                    return observed
                })
            }
        } else {
            positive = command
        }
        let proposed = try supplier.prepare(positive)
        try #require(proposed.decide().selection?.ready == true)
        if delivering {
            let conflictTime = try #require(issueState
                ? conflict.findings.interruptedIssues[initial.id]?.issueReadOrder
                : conflict.findings.observed.first?.progress.linkReadOrder)
            let accepted = try #require(proposed.findings.observed.first)
            let checked = try #require(issueState ? accepted.progress.issueReadOrder : accepted.progress.linkReadOrder)
            let blockerTime = try #require(accepted.value.prerequisites.first?.proofReadOrder)
            try #require(initialLink < conflictTime && conflictTime < blockerTime)
            try #require((checked < conflictTime) == mode.hasPrefix("prior"))
        }
        if mode == "rollback" {
            #expect(throws: DuskError.storage) {
                _ = try supplier.portfolio.commit(proposed.decide(), now: { 120 }, beforeCommit: { throw DuskError.storage })
            }
            #expect(try supplier.portfolio.lookup(proposed.instruction) == nil)
        } else {
            guard case .recorded(let reply, _) = try supplier.environment.persist(proposed.decide()) else {
                Issue.record("The successful observation did not commit.")
                return
            }
            try #require(reply.kind == .committed)
        }
        try #require(reader.gate().verified)
        _ = try reader.delegate([source.candidate])
        guard case .recorded(let receipt, let saved) = try reader.environment.persist(conflict.decide()) else {
            Issue.record("The conflicting read was discarded.")
            return
        }
        let held = mode.hasPrefix("prior") || mode == "rollback"
        #expect(receipt.kind == .refused && receipt.message == DuskError.stale.rawValue)
        #expect(try reader.gate().verified == !held)
        #expect(try reader.selection.ready == !held)
        if delivering { #expect(try reader.selection.observation.prerequisites.first?.verified == true) }
        if !held && !delivering { #expect(try reader.selection.revision == initial.revision) }
        #expect(saved.uses == original.uses && saved.intents == original.intents)
        #expect(try reader.portfolio.lookup(conflict.instruction) == receipt)
    }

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
        #expect(try Wire.encode(fixture.selection) == Wire.encode(original))
        #expect(try fixture.records.uses.isEmpty)
    }
}

extension RepositoryIdentity {
    @Test(arguments: ["sha1", "sha256"])
    func unpopulatedGitlinkCannotQualifyAParent(_ format: String) throws {
        let source = try RepositoryFixture(format: format, gitlink: true)
        let tools = try source.tools
        let root = source.checkout.path
        let status = try tools.run(tools.git, ["-C", root, "status", "--porcelain=v1", "--ignore-submodules=none"])
        try #require(status.isEmpty)
        let listing = try tools.run(tools.git, ["-C", root, "ls-files", "--stage"])
        try #require(String(decoding: listing, as: UTF8.self).hasPrefix("160000 "))
        let index = source.checkout.appendingPathComponent(".git/index")
        let before = try Data(contentsOf: index)
        let local = try #require(SCDynamicStoreCopyLocalHostName(nil) as String?)
        let mapping = Checkout(host: try ObservationTools.hostName(local), root: root,
                               gitDirectory: root + "/.git", commonDirectory: root + "/.git", branch: "topic",
                               origin: "https://github.com/example/review.git", commit: source.head, tree: source.tree)
        let project = Project(id: "review", repository: AdmissionFixture.project.repository, primaryBranch: "main",
                              account: "example", checkout: mapping, routing: AdmissionFixture.project.routing)
        #expect(throws: DuskError.identity) { try source.register() }
        #expect(throws: DuskError.identity) { try source.observe(project) }
        #expect(try Data(contentsOf: index) == before)
    }
}

extension RepositoryIdentity {
    @Test(arguments: [false, true])
    func unchangedIssueReadOrdersTheDigestWithoutAssessingAnEdit(_ later: Bool) throws {
        let disk: Fixture
        let saved: Records
        do {
            var fixture = try AdmissionFixture.scripted()
            try fixture.admit()
            try fixture.submit(fixture.assignment())
            disk = fixture.fixture
            let before = try fixture.records
            let original = try fixture.selection
            let refresh = Change.refresh(Refresh(selection: original.id))
            let concurrent = fixture
            let changed = AdmissionFixture.stub(body: "Transient text")
            fixture.repository = RepositoryClient(register: changed.register, observe: { project, candidate, projects, progress in
                if later { try concurrent.refresh() }
                let result = try changed.observe(project, candidate, projects, &progress)
                progress = ObservationProgress(repository: result.target.repository, pullID: result.target.pullID,
                                               number: result.target.number)
                if let issue = result.issue { progress?.record(issue) }
                if !later { try concurrent.refresh() }
                return result
            })
            let delayed = try fixture.prepare(refresh)
            let edited = try #require(delayed.findings.observed.first?.value.issue)
            try #require(edited != original.observation.issue)
            try #require(fixture.selection == original)
            guard case .recorded(let reply, let records) = try fixture.environment.persist(delayed.decide()) else {
                Issue.record("Lost an edit during an unchanged refresh.")
                return
            }
            saved = records
            #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            #expect(try fixture.selection.observation.issue == (later ? edited : original.observation.issue))
            #expect(try !fixture.gate().verified && fixture.task.baseline?.pendingChanges == true)
            #expect(records.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
            #expect(records.intents == before.intents && records.uses == before.uses)
            #expect(try fixture.portfolio.lookup(delayed.instruction) == reply)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try !reopened.gate().verified)
    }

    @Test(arguments: ["grant", "use"])
    func expiryRetainsRelatedHoldsWithoutNewAuthority(_ path: String) throws {
        try checkExpiry(path, edit: "during")
    }

    @Test(arguments: ["grant", "use"], ["before", "after"])
    func expiryPreservesUnchangedReads(_ path: String, _ edit: String) throws {
        try checkExpiry(path, edit: edit)
    }

    @Test(arguments: ["grant", "use"], ["before", "after"])
    func obsoletePreconditionKeepsRelatedConfirmation(_ path: String, _ edit: String) throws {
        try checkExpiry(path, edit: edit, obsolete: true)
    }

    private func checkExpiry(_ path: String, edit: String, obsolete: Bool = false) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let refusal: Reply
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            let use = path == "use"
            let state = use ? "closed" : "open"
            try source.updatePull(merged: use, state: state)
            try source.updateIssue(state: state)
            try fixture.select(source.candidate)
            try fixture.submit(.admit(fixture.allowAdmission()))
            try fixture.submit(fixture.assignment())
            try #require(fixture.gate().verified)
            try source.updatePull(number: 8)
            try source.updateLinks(number: 8, count: 0)
            let dependency = Requirement(issue: "example/review#17", outcome: .mergedDelivery,
                                         delivery: use ? "example/review#7" : nil, head: use ? source.head : nil)
            try fixture.select(Candidate(item: "https://github.com/example/review/pull/8", requirements: [dependency]))
            let other = try #require(fixture.records.selections.last)
            try #require(other.target.number == 8 && other.ready == use)
            let scope = AdmissionScope(selection: other.id, revision: other.revision, head: source.head,
                                       agreement: AdmissionFixture.agreement)
            let grant = try Permission(expected: fixture.expected, scope: scope, validUntil: 101, useLimit: 1)
            var command = Change.authorizeAdmission(grant)
            if use {
                let id = UUID()
                try #require(fixture.submit(command, newID: id).kind == .committed)
                command = try .admit(Admission(expected: fixture.expected, selection: other.id,
                                               revision: other.revision, grant: id))
            }
            let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
            func transient() throws -> Prepared {
                try source.updateIssue(body: "Temporary update", state: state)
                return try fixture.prepare(refresh)
            }
            // PR8 reads PR7's issue as a prerequisite. Vary whether the edit
            // appears on that read or a separate refresh on either side of it.
            let early = try edit == "before" ? transient() : nil
            if edit == "during" { try source.updateIssue(body: "Temporary update", state: state) }
            else { try source.updateIssue(state: state) }
            let proposal = try fixture.prepare(command).decide()
            let delayed = try edit == "after" ? transient() : early
            instruction = proposal.input.instruction
            try #require(proposal.refusal == nil && (use ? proposal.use != nil : proposal.permission != nil))
            let changed = proposal.rechecked.first?.reassessment?.disposition == .required
            try #require(changed == (edit == "during"))
            if obsolete { _ = try fixture.delegate([source.candidate]) }
            let before = try fixture.records
            let outcome = try fixture.portfolio.commit(proposal, now: { obsolete ? 100 : 101 })
            let reply: Reply
            let records: Records
            switch outcome {
            case .recorded(let result, let current):
                reply = result
                records = current
            case .stale where obsolete:
                // The original precondition fails before a retry can read the issue again.
                let retry = try fixture.prepare(command, id: instruction.request)
                try #require(retry.findings.issueReads.isEmpty && retry.decide().refusal == .stale)
                reply = try fixture.submit(command, id: instruction.request)
                records = try fixture.records
            default:
                Issue.record("The writer lost a related observation.")
                return
            }
            refusal = reply
            let reason: DuskError = obsolete ? .stale : .authority
            #expect(reply.kind == .refused && reply.message == reason.rawValue)
            #expect(records.grants == before.grants && records.uses == before.uses)
            #expect(records.intents == before.intents && records.authorityRevision == before.authorityRevision)
            #expect(records.tasks.count == 1 && records.selections.last == other)
            if let delayed {
                #expect(records.tasks == before.tasks && records.selections == before.selections)
                let prior = try #require(before.selections.first)
                let confirmation = try #require(proposal.input.findings.issueReads.first { $0.matches(prior) })
                let sample = try #require(delayed.findings.issueReads.first)
                try #require(confirmation.issue == prior.observation.issue && sample.issue != confirmation.issue)
                try #require((sample.order < confirmation.order) == (edit == "before"))
                guard case .recorded(let stale, let held) = try fixture.environment.persist(delayed.decide()) else {
                    Issue.record("The delayed edit lost its receipt.")
                    return
                }
                #expect(stale.kind == .refused && stale.message == DuskError.stale.rawValue)
                #expect(try fixture.selection.observation.issue == (edit == "before" ? confirmation.issue : sample.issue))
                #expect(try fixture.task.baseline?.changes == 1)
                #expect(held.uses == before.uses && held.intents == before.intents && held.grants == before.grants)
                #expect(try fixture.submit(refresh, id: delayed.instruction.request) == stale)
                #expect(try fixture.records == held)
            } else {
                try source.updateIssue(state: state)
                try fixture.refresh()
                #expect(try fixture.task.baseline?.changes == 2)
            }
            #expect(try !fixture.gate().verified)
            saved = try fixture.records
            #expect(try fixture.submit(command, id: instruction.request) == reply)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.portfolio.lookup(instruction) == refusal)
        #expect(try reopened.records == saved)
        #expect(try !reopened.gate().verified)
    }
}

extension RepositoryIdentity {
    @Test(arguments: [false, true])
    func recheckKeepsTheSharedPinWhenTheFirstBlockerReopens(_ linked: Bool) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        for number in [22, 23] { try source.updateIssue(number: number, state: "closed") }
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let candidate = Candidate(item: source.candidate.item, requirements: [22, 23].map {
            Requirement(issue: "example/review#\($0)", outcome: .mergedDelivery,
                        delivery: "example/review#8", head: source.head)
        })
        try fixture.select(candidate)
        let original = try fixture.selection
        try #require(original.observation.prerequisites.map(\.verified) == [true, false])
        let refresh = Change.refresh(Refresh(selection: original.id))

        // Reopened I22 skips the PR read. Its earlier merge still constrains
        // the PR8 response for I23, whether or not I23 has its closing link.
        try source.updateIssue(number: 22)
        try source.updatePull(merged: true, state: "closed", number: 8,
                              merge: String(repeating: "c", count: source.head.count))
        try source.updateLinks(number: 8, count: linked ? 2 : 1)
        let change = try fixture.prepare(refresh)
        let result = try #require(change.findings.observed.first)
        try #require(result.value.prerequisites.map(\.verified) == [false, linked])
        try #require(result.progress.dependencies["example/review#22"]?.delivery == nil)
        guard case .recorded(let receipt, let saved) = try fixture.environment.persist(change.decide())
        else { throw DuskError.storage }
        #expect(receipt.kind == .refused && receipt.message == DuskError.identity.rawValue)
        #expect(saved.selections[0].gap == .identity && saved.selections[0].observation == original.observation)
        #expect(try fixture.portfolio.lookup(change.instruction) == receipt)

        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8, count: 2)
        #expect(try fixture.submit(refresh).kind == .committed)
        #expect(try fixture.selection.ready)
        #expect(try fixture.records.uses.isEmpty)
    }

    @Test(arguments: ["merge", "requested", "link"])
    func directPendingDeliveryCanBeCorrected(_ response: String) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        for number in [22, 23] { try source.updateIssue(number: number, state: "closed") }
        let other = String(repeating: "f", count: source.head.count)
        try source.updatePull(merged: true, state: "closed", number: 8, merge: response == "merge" ? other : nil)
        try source.write("issue23-pull8", source.read("pull8"))
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        var candidate = source.candidate
        candidate.requirements = [
            Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                        delivery: "example/review#8", head: source.head),
            Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                        delivery: "https://github.com/example/review/pull/8",
                        head: response == "requested" ? other : source.head),
        ]
        try fixture.select(candidate)
        let status = try Inspection(fixture.records, id: nil, time: fixture.time)
        let initial = try #require(status.pending.first?.selection)
        #expect(status.managedCount == 0 && !initial.ready)
        #expect(initial.gap == (response == "merge" ? .identity : nil))
        #expect(initial.observation.prerequisites.last?.delivery?.head == nil)
        let refresh = Change.refresh(Refresh(selection: initial.id))
        let reply = try fixture.submit(refresh)
        if response == "merge" {
            #expect(reply.kind == .refused && reply.message == DuskError.identity.rawValue)
        } else {
            #expect(reply.kind == .committed)
        }
        let pending = try fixture.selection
        #expect(pending == initial)
        try source.write("issue23-pull8", source.read("pull8"))
        try source.updateLinks(number: 8, count: 2)
        var correction = candidate.requirements[1]
        correction.head = source.head
        let supply = Refresh(selection: pending.id, revision: pending.revision, requirements: [correction])
        let accepted = try fixture.submit(.refresh(supply))
        #expect(accepted.kind == .committed)
        let corrected = try fixture.selection
        #expect(corrected.id == initial.id && corrected.ready && corrected.revision == pending.revision + 1)
        #expect(try fixture.submit(refresh).kind == .committed)
        #expect(try fixture.selection == corrected)
        let after = try fixture.records
        #expect(after.tasks.isEmpty && after.uses.isEmpty && after.grants.isEmpty)
    }

    @Test(arguments: ["merge", "fallback", "object", "head", "open", "base", "missing", "requested", "link"], [false, true])
    func pendingAliasStillChecksTheSharedDelivery(_ response: String, _ reverse: Bool) throws {
        try checkPendingAlias(response, reverse: reverse)
    }

    @Test(arguments: [false, true])
    func fallbackEvidenceRollsBackWithTheChoice(_ reverse: Bool) throws {
        try checkPendingAlias("fallback", reverse: reverse, interrupt: true)
    }

    @Test(arguments: [false, true], [false, true])
    func explicitProofAlsoAppearsInOneListing(_ reverse: Bool, _ alternate: Bool) throws {
        try checkPendingAlias(alternate ? "requested" : "link", reverse: reverse, listed: true)
    }

    // These are the positions in the stored checks, including independent
    // requirements. An unlinked PR has no native listing.
    private func checkListings(_ body: Data, _ expected: [UInt32?]) throws {
        let current = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(current.nativeBlockers == expected)
        var document = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        document.removeValue(forKey: "nativeBlockers")
        let legacy = try JSONDecoder().decode(Evidence.self, from: JSONSerialization.data(withJSONObject: document))
        #expect(legacy.nativeBlockers == nil)
        #expect(legacy.observations == current.observations)
    }

    @Test func expiredFallbackKeepsTheConflictOnItsOwnReceipt() throws {
        try checkExpiredChoice(listing: false, existingReview: true)
    }

    @Test(arguments: [false, true])
    func expiredFallbackWithoutEarlierReviews(_ listing: Bool) throws {
        try checkExpiredChoice(listing: listing, existingReview: false)
    }

    @Test func expiredFallbackWithAnEarlierReviewRetainsTheListing() throws {
        try checkExpiredChoice(listing: true, existingReview: true)
    }

    @Test(arguments: [false, true], [false, true])
    func expiryAfterAnInterveningReceiptKeepsTheAttempt(_ changedAuthority: Bool, _ fallback: Bool) throws {
        try checkExpiredChoice(listing: true, existingReview: false, intervening: (changedAuthority, fallback))
    }

    @Test(arguments: [false, true])
    func attributedExpiryRequiresFreshRanking(_ existingReview: Bool) throws {
        try checkExpiredChoice(listing: true, existingReview: existingReview, equivalent: true)
    }

    private func checkExpiredChoice(
        listing: Bool, existingReview: Bool, equivalent: Bool = false,
        intervening: (authority: Bool, fallback: Bool)? = nil
    ) throws {
        let (disk, instruction, reply, saved) = try writeChoiceAtExpiry(
            listing: listing, existingReview: existingReview, equivalent: equivalent, intervening: intervening)
        let body = try replayChoice(disk, instruction, reply, saved)
        if equivalent {
            try checkListings(body, existingReview ? [0, 0, nil, nil] : [0, 0, nil])
        } else {
            try checkDeliveryEvidence(body, response: listing ? "link" : "open", reverse: false, peerCheck: 0)
            if listing {
                var masks: [UInt32?] = [1, 0]
                if existingReview { masks.append(nil) }
                if intervening?.fallback != false { masks.append(nil) }
                try checkListings(body, masks)
            }
        }
    }

    private func deliveryAliases(
        _ source: RepositoryFixture, listing: Bool, preferProof: Bool = false
    ) throws -> [Candidate] {
        for number in [22, 23] { try source.updateIssue(number: number, state: "closed") }
        if listing {
            try source.write("blockers", "[[\(source.read("issue22"))]]")
            try source.write("next", "[[]]")
        } else {
            try source.updatePull(number: 8)
            try source.write("issue23-pull8", source.read("pull8"))
        }
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let proof = Candidate(item: source.candidate.item, requirements: [
            Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                        delivery: "example/review#8", head: source.head),
        ], order: preferProof ? 1 : nil)
        let peer = Candidate(item: "example/review#17", requirements: [
            Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                        delivery: "example/review#8", head: source.head),
        ])
        return [proof, peer]
    }

    private func unlinked(_ number: Int, in source: RepositoryFixture) throws -> Candidate {
        try source.updatePull(number: number)
        try source.updateLinks(number: number, count: 0)
        return Candidate(item: "https://github.com/example/review/pull/\(number)", requirements: [])
    }

    private func choiceJob(_ fixture: AdmissionFixture, named: UUID) throws -> Job {
        let choice = try Choice(expected: fixture.expected, project: "review", grant: named)
        let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: UUID())
        return Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
    }

    // A separate refusal advances the revision without changing authority.
    private func interruptChoice(_ job: Job, in fixture: AdmissionFixture) throws -> (Job, Proposal) {
        let effects = try fixture.environment
        guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
        let proposal = job.decide(input)
        try #require(proposal.rechecked.isEmpty && proposal.use != nil)
        try #require(fixture.submit(fixture.delegated(UUID())).kind == .refused)
        let before = try fixture.records
        guard case .stale = try effects.persist(proposal) else {
            Issue.record("A receipt alone should allow rediscovery under a valid permission.")
            throw DuskError.stale
        }
        #expect(try fixture.records == before)
        #expect(try fixture.portfolio.lookup(input.instruction) == nil)
        return (job.retrying(proposal), proposal)
    }

    @Test(arguments: ["expired", "delivery", "revision", "second receipt", "partial", "disjoint",
                      "replaced", "settled", "fresh"])
    func comparisonSurvivesTerminalRetry(_ mode: String) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let attempted: Prepared
        let next: Prepared
        let receipt: Reply
        let saved: Records
        let disjoint = mode == "disjoint"
        let partial = disjoint || mode == "partial"
        do {
            var fixture = try registeredReview(source)
            disk = fixture.fixture
            var options = try deliveryAliases(source, listing: mode != "delivery", preferProof: mode == "fresh")
                + [unlinked(6, in: source)]
            if disjoint { options.insert(try unlinked(9, in: source), at: 0) }
            let grant = try fixture.delegate(options, until: 101)
            let job = try choiceJob(fixture, named: grant)
            var (retry, proposal) = try interruptChoice(job, in: fixture)
            try #require(proposal.selection?.target.number == 6 && proposal.use?.grant == grant)
            var masks: [UInt32?] = [mode == "delivery" ? 0 : 1, 0, nil]
            if disjoint { masks.insert(nil, at: 0) }
            try #require(proposal.evidence.nativeBlockers == masks)
            if mode == "replaced" || mode == "settled" {
                // Both listings now agree. Only the replaced case has a new
                // disagreement, this time about the nominated delivery.
                if mode == "replaced" { _ = try deliveryAliases(source, listing: false) }
                (retry, proposal) = try interruptChoice(retry, in: fixture)
                try #require(proposal.evidence.nativeBlockers == [0, 0, nil])
                try #require(proposal.evidence.priorComparison == nil)
                try #require((proposal.evidence.deliveryConflicts != nil) == (mode == "replaced"))
            }
            attempted = proposal.input
            switch mode {
            case "revision": _ = try fixture.delegate([source.candidate])
            case "partial": try source.write("item17", "{}")
            case "disjoint": try source.write("pull7", "{}")
            case "fresh": break
            default: fixture.time = 101
            }
            let effects = try fixture.environment
            guard case .observed(let input) = try effects.prepare(retry) else { throw DuskError.storage }
            next = input
            if mode == "second receipt" {
                try #require(fixture.submit(fixture.delegated(UUID())).kind == .refused)
            }
            let before = try fixture.records
            let final = retry.decide(input)
            try #require(input.instruction.request == attempted.instruction.request)
            try #require(input.instruction.caller == attempted.instruction.caller)
            if mode == "expired" {
                enum Interrupted: Error { case writer }
                #expect(throws: Interrupted.writer) {
                    try fixture.portfolio.commit(final, now: { 101 }) { throw Interrupted.writer }
                }
                #expect(try fixture.records == before)
                #expect(try fixture.portfolio.lookup(input.instruction) == nil)
                #expect(try decision(fixture, at: before.revision + 1) == nil)
            }
            guard case .recorded(let reply, let after) = try effects.persist(final) else {
                Issue.record("Lost the terminal disposition after retry.")
                throw DuskError.storage
            }
            receipt = reply
            saved = after
            if mode == "fresh" {
                #expect(reply.kind == .committed)
                #expect(after.selections.map(\.target.number) == [7])
                #expect(after.uses.map(\.grant) == [grant])
                #expect(after.authorityRevision == before.authorityRevision + 1)
            } else {
                let reason: DuskError = mode == "revision" ? .stale : (partial ? .observation : .authority)
                #expect(reply.kind == .refused && reply.message == reason.rawValue && reply.reference == nil)
                #expect(after.selections.isEmpty && after.uses.isEmpty)
                #expect(after.authorityRevision == before.authorityRevision)
                #expect(input.findings.observed.count == (partial ? 1 : 0))
                if disjoint { #expect(input.findings.observed.first?.value.target.number == 9) }
            }
            #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
        }
        let body = try replayChoice(disk, attempted.instruction, receipt, saved)
        let current = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(current.sourceRevision == next.current.revision)
        #expect(current.observations == next.findings.observed.map(\.value))
        if mode == "fresh" { try checkListings(body, [0, 0, nil]) }
        else { #expect(current.nativeBlockers == nil && current.deliveryConflicts == nil) }
        if mode == "fresh" || mode == "settled" {
            #expect(current.priorComparison == nil)
            return
        }
        let prior = try #require(current.priorComparison)
        #expect(prior.sourceRevision == attempted.current.revision && prior.observedAt == attempted.time)
        #expect(prior.operation == attempted.operation && prior.operation != next.operation)
        let expected = attempted.findings.observed.map { $0.value.target.number == 7 ? $0.value : nil }
        #expect(prior.observations == expected)
        let delivery = mode == "delivery" || mode == "replaced"
        var masks: [UInt32?] = [delivery ? 0 : 1, 0, nil]
        if disjoint { masks.insert(nil, at: 0) }
        #expect(prior.nativeBlockers == masks)
        if delivery {
            let conflicts = try #require(prior.deliveryConflicts)
            try #require(conflicts.count == 1)
            let conflict = conflicts[0]
            #expect(conflict.proof == 0 && conflict.peer == 1 && conflict.fact == .notMerged)
            #expect(conflict.proofCheck == 0 && conflict.peerCheck == 0)
        } else {
            #expect(prior.deliveryConflicts == nil)
        }
        var document = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        document.removeValue(forKey: "priorComparison")
        let legacy = try JSONDecoder().decode(Evidence.self, from: JSONSerialization.data(withJSONObject: document))
        #expect(legacy.priorComparison == nil && legacy.observations == current.observations)
    }

    // Let the original, still-valid proposal lose a write race. On the retry
    // the two PR designations can both succeed without repeating the disputed read.
    @Test(arguments: ["lost link", "new issue", "new pull", "agreed", "new winner",
                      "reopened", "one open", "new delivery", "same delivery"])
    func retryMustObserveTheSameFact(_ mode: String) throws {
        let source = try RepositoryFixture()
        let listing = ["lost link", "new issue", "new pull", "agreed", "new winner"].contains(mode)
        let wins = mode == "new winner"
        let disk: Fixture
        let original: Prepared
        let current: Prepared
        let receipt: Reply
        let saved: Records
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            let aliases = try deliveryAliases(source, listing: listing, preferProof: true)
            let peer = Candidate(item: "example/review#7",
                                 requirements: aliases[listing ? 0 : 1].requirements)
            let options = try [aliases[0], peer, unlinked(6, in: source)]
            let grant = try fixture.delegate(options, until: 101)
            let (retry, first) = try interruptChoice(choiceJob(fixture, named: grant), in: fixture)
            original = first.input
            try #require(first.selection?.target.number == 6)
            try #require(first.evidence.nativeBlockers == [listing ? 1 : 0, 0, nil])
            // Even an exact match cannot settle itself. These are still the
            // original reads, before the job has begun its second discovery.
            let carried = try #require(retry.priorComparison)
            #expect(carried.remaining(after: original) != nil)
            if listing {
                try #require(original.findings.observed.prefix(2).allSatisfy { $0.value.ready })
            } else {
                try #require(first.evidence.deliveryConflicts?.first?.fact == .notMerged)
            }
            switch mode {
            case "lost link", "new winner": try source.updateLinks(count: 0)
            case "new issue":
                for file in ["issue17", "links7"] {
                    try source.write(file, source.read(file).replacingOccurrences(of: "I17", with: "other"))
                }
            case "new pull":
                for file in ["item7", "pull7", "links7"] {
                    try source.write(file, source.read(file).replacingOccurrences(of: "PR7", with: "other"))
                }
            case "reopened", "one open":
                if mode == "reopened" { try source.updateIssue(number: 22) }
                try source.updateIssue(number: 23)
            case "new delivery", "same delivery":
                try source.updateLinks(number: 8, count: 2)
                if mode == "new delivery" {
                    for file in ["pull8", "links8"] {
                        try source.write(file, source.read(file).replacingOccurrences(of: "PR8", with: "other"))
                    }
                }
                try source.write("issue23-pull8", source.read("pull8"))
            default: break
            }
            let before = try fixture.records
            let effects = try wins ? fixture.environment : expiringDuringDiscovery(fixture)
            guard case .observed(let input) = try effects.prepare(retry) else { throw DuskError.storage }
            current = input
            let observed = input.findings.observed
            try #require(input.findings.rejection == nil && input.findings.gap == nil)
            try #require(observed.map(\.candidate) == options)
            if mode == "lost link" || wins {
                #expect(observed.prefix(2).allSatisfy {
                    $0.value.ready && $0.value.issue == nil && $0.progress.listingReadOrder == nil
                })
            } else if mode == "reopened" || mode == "one open" {
                #expect(observed[1].progress.dependencies["example/review#23"]?.pullReadOrder == nil)
                #expect(observed[1].value.prerequisites.first?.delivery == nil)
            } else {
                #expect(observed.prefix(2).allSatisfy { $0.value.ready })
            }
            let proposal = retry.decide(input)
            if mode == "lost link" || wins {
                enum Interrupted: Error { case writer }
                #expect(throws: Interrupted.writer) {
                    try fixture.portfolio.commit(proposal, now: { input.time }) { throw Interrupted.writer }
                }
                #expect(try fixture.records == before)
                #expect(try fixture.portfolio.lookup(input.instruction) == nil)
                #expect(try decision(fixture, at: before.revision + 1) == nil)
            }
            guard case .recorded(let reply, let after) = try effects.persist(proposal) else {
                throw DuskError.storage
            }
            receipt = reply
            saved = after
            if wins {
                #expect(reply.kind == .committed && after.selections.map(\.target.number) == [7])
                #expect(after.uses.map(\.grant) == [grant])
            } else {
                #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue)
                #expect(reply.reference == nil && after.uses.isEmpty && after.selections.isEmpty)
            }
            #expect(after.authorityRevision == before.authorityRevision + (wins ? 1 : 0))
            #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
        }
        let reads = try source.read("reads")
        let body = try replayChoice(disk, original.instruction, receipt, saved)
        #expect(try source.read("reads") == reads)
        let evidence = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(evidence.sourceRevision == current.current.revision)
        #expect(evidence.observations == current.findings.observed.map(\.value))
        if mode == "agreed" || mode == "same delivery" {
            #expect(evidence.priorComparison == nil)
        } else {
            let earlier = try #require(evidence.priorComparison)
            checkAttempt(earlier, original, positions: [0, 1])
            #expect(earlier.nativeBlockers == [listing ? 1 : 0, 0, nil])
            #expect((earlier.deliveryConflicts?.first?.fact == .notMerged) == !listing)
        }
    }

    private func checkAttempt(_ comparison: Evidence.Comparison, _ original: Prepared, positions: Set<Int>) {
        #expect(comparison.operation == original.operation && comparison.observedAt == original.time)
        #expect(comparison.sourceRevision == original.current.revision)
        let expected = original.findings.observed.map { positions.contains($0.position) ? $0.value : nil }
        #expect(comparison.observations == expected)
    }

    @Test(arguments: [false, true])
    func twoUnresolvedAttemptsStaySeparate(_ listingFirst: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let original: Prepared
        let second: Prepared
        let receipt: Reply
        let saved: Records
        do {
            var fixture = try registeredReview(source)
            disk = fixture.fixture
            let aliases = try deliveryAliases(source, listing: listingFirst)
            if !listingFirst { try source.updateLinks(count: 0) }
            let peer = Candidate(item: "example/review#7", requirements: aliases[1].requirements)
            let grant = try fixture.delegate([aliases[0], peer, unlinked(6, in: source)], until: 101)
            let (retry, first) = try interruptChoice(choiceJob(fixture, named: grant), in: fixture)
            original = first.input
            try #require(first.selection?.target.number == 6)
            _ = try deliveryAliases(source, listing: !listingFirst)
            try source.updateLinks(count: listingFirst ? 0 : 1)
            if !listingFirst { try source.updateIssue(number: 23) }
            let (last, next) = try interruptChoice(retry, in: fixture)
            second = next.input
            try #require(next.selection?.target.number == 6)
            let native = listingFirst ? first.evidence : next.evidence
            let delivery = listingFirst ? next.evidence : first.evidence
            try #require(native.nativeBlockers == [1, 0, nil])
            try #require(delivery.deliveryConflicts?.first?.fact == .notMerged)
            let before = try fixture.records
            fixture.time = 101
            let effects = try fixture.environment
            guard case .observed(let input) = try effects.prepare(last),
                  case .recorded(let reply, let after) = try effects.persist(last.decide(input))
            else { throw DuskError.storage }
            receipt = reply
            saved = after
            #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue && reply.reference == nil)
            #expect(input.findings.observed.isEmpty && after.authorityRevision == before.authorityRevision)
            #expect(after.tasks.isEmpty && after.intents.isEmpty)
            #expect(after.uses.isEmpty && after.selections.isEmpty && after.grants == before.grants)
        }
        let body = try replayChoice(disk, original.instruction, receipt, saved)
        let evidence = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(evidence.observations.isEmpty && evidence.nativeBlockers == nil && evidence.deliveryConflicts == nil)
        let recent = try #require(evidence.priorComparison)
        checkAttempt(recent, second, positions: [0, 1])
        let document = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let first = try #require(document["earlierComparison"])
        let earlier = try JSONDecoder().decode(Evidence.Comparison.self, from: JSONSerialization.data(withJSONObject: first))
        checkAttempt(earlier, original, positions: [0, 1])
        #expect(evidence.earlierComparison?.operation == original.operation)
        #expect(earlier.sourceRevision < recent.sourceRevision && recent.sourceRevision < evidence.sourceRevision)
        let native = listingFirst ? earlier : recent
        let delivery = listingFirst ? recent : earlier
        #expect(native.nativeBlockers == [1, 0, nil] && native.deliveryConflicts == nil)
        #expect(delivery.nativeBlockers == nil && delivery.deliveryConflicts?.count == 1)
        let conflict = try #require(delivery.deliveryConflicts?.first)
        #expect(conflict.fact == .notMerged && conflict.proof == 0 && conflict.peer == 1)
    }

    // PR7 disagrees about a native listing. PR9 disagrees about PR8's state.
    // Each retry can settle just one pair, leaving holes at the original indices.
    @Test(arguments: [false, true])
    func retryResolvesOnlyTheCoveredPair(_ keepListing: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let first: Prepared
        let saved: Records
        let receipt: Reply
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            let aliases = try deliveryAliases(source, listing: true)
            _ = try deliveryAliases(source, listing: false)
            let proof = aliases[0].requirements
            let second = Candidate(item: "example/review#7", requirements: proof)
            var third = try unlinked(9, in: source)
            third.requirements = proof
            try source.write("item9", source.read("item7").replacingOccurrences(of: "7", with: "9"))
            let last = Candidate(item: "example/review#9", requirements: aliases[1].requirements)
            let options = try [aliases[0], second, third, last, unlinked(6, in: source)]
            let grant = try fixture.delegate(options, until: 101)
            let (retry, proposal) = try interruptChoice(choiceJob(fixture, named: grant), in: fixture)
            first = proposal.input
            try #require(proposal.selection?.target.number == 6)
            try #require(proposal.evidence.nativeBlockers == [1, 0, nil, nil, nil])
            try #require(proposal.evidence.deliveryConflicts?.first?.proof == 2)
            if keepListing {
                try source.updateLinks(count: 0)
                try source.write("issue23-pull8", source.read("pull8"))
                try source.updateLinks(number: 8, count: 2)
            } else {
                try source.updateIssue(number: 23)
            }
            let before = try fixture.records
            let effects = try expiringDuringDiscovery(fixture)
            guard case .observed(let input) = try effects.prepare(retry) else { throw DuskError.storage }
            try #require(input.findings.observed.map(\.candidate) == options)
            let updated = retry.decide(input)
            #expect(updated.evidence.deliveryConflicts == nil)
            if keepListing { #expect(updated.evidence.nativeBlockers == nil) }
            else { #expect(updated.evidence.nativeBlockers == [0, 0, nil, nil, nil]) }
            guard case .recorded(let reply, let after) = try effects.persist(updated) else { throw DuskError.storage }
            receipt = reply
            saved = after
            #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue && reply.reference == nil)
            #expect(after.uses.isEmpty && after.selections.isEmpty && after.authorityRevision == before.authorityRevision)
            #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
        }
        let body = try replayChoice(disk, first.instruction, receipt, saved)
        let current = try JSONDecoder().decode(Evidence.self, from: body)
        let prior = try #require(current.priorComparison)
        checkAttempt(prior, first, positions: keepListing ? [0, 1] : [2, 3])
        if keepListing {
            #expect(prior.nativeBlockers == [1, 0, nil, nil, nil] && prior.deliveryConflicts == nil)
        } else {
            #expect(prior.nativeBlockers == nil)
            let conflict = try #require(prior.deliveryConflicts?.first)
            #expect(conflict.proof == 2 && conflict.peer == 3 && conflict.fact == .notMerged)
        }
    }

    // A retry can read both nominations without comparing them. A new blocker
    // can make both pending, or a changed issue can stop comparison at the target.
    @Test(arguments: ["target", "listing", "closure", "link", "nomination",
                      "object", "head", "base", "notMerged", "missingMerge", "merge"], [false, true])
    func retryNeedsAgreementOnTheDisputedFact(_ fact: String, _ agrees: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let original: Prepared
        let current: Prepared
        let receipt: Reply
        let saved: Records
        let delivery = DeliveryConflict.Fact(rawValue: fact)
        let masks: [UInt32?]? = fact == "target" ? nil : [fact == "listing" ? 1 : 0, 0, nil]
        do {
            var fixture = try registeredReview(source)
            disk = fixture.fixture
            let aliases = try deliveryAliases(source, listing: false)
            let other = String(repeating: "b", count: source.head.count)
            var terms = aliases[delivery == nil ? 0 : 1].requirements
            if fact == "nomination" { terms[0].head = other }
            let peer = Candidate(item: aliases[1].item, requirements: terms)
            let fallback = try unlinked(6, in: source)
            let options = [aliases[0], peer, fallback]
            let grant = try fixture.delegate(options, until: 101)
            let client = fixture.repository
            let merged = try source.read("pull8")
            let pending: String
            switch delivery {
            case .object: pending = merged.replacingOccurrences(of: "PR8", with: "other")
            case .head: pending = merged.replacingOccurrences(of: source.head, with: other)
            case .base: pending = merged.replacingOccurrences(of: #""main""#, with: #""other""#)
            case .missingMerge, .merge:
                let oid = delivery == .missingMerge ? "" : other
                pending = merged.replacingOccurrences(of: #""merge_commit_sha":"\#(source.head)""#,
                                                       with: #""merge_commit_sha":"\#(oid)""#)
            default: pending = try source.read("issue23-pull8")
            }
            let listed = try "[[\(source.read("issue22"))]]"
            let additional = try "[[\(source.read("issue23"))]]"

            func responses(retry: Bool) -> RepositoryClient {
                RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                    if candidate == fallback {
                        return try client.observe(project, candidate, projects, &progress)
                    }
                    let second = candidate == peer
                    let differs = second && !(retry && agrees)
                    if delivery != nil {
                        try source.write("issue23-pull8", differs ? pending : merged)
                        if delivery == .object {
                            try source.updateLinks(number: 8)
                            if differs {
                                let link = try source.read("links8").replacingOccurrences(of: "PR8", with: "other")
                                try source.write("links8", link)
                            }
                        }
                    } else if fact == "listing" {
                        try source.write("blockers", differs ? "[[]]" : listed)
                    } else if fact == "closure" {
                        try source.updateIssue(number: 22, state: differs ? "open" : "closed")
                    } else if fact == "nomination" {
                        // The peer's requested head misses, so it has a PR read but no link read.
                        // On retry, a reopened issue can skip even that PR read.
                        try source.updateIssue(number: 22, state: retry && differs ? "open" : "closed")
                        try source.updateLinks(number: 8, count: retry ? 0 : 1)
                    } else if fact == "link" {
                        try source.updateLinks(number: 8, count: differs ? 0 : 1)
                    }
                    if retry && (delivery != nil || fact == "target") { try source.write("blockers", additional) }
                    if delivery == nil {
                        let changed = fact == "target" ? differs : (retry && second)
                        if changed { try source.updateIssue(title: "Temporary edit") }
                        else { try source.updateIssue() }
                    }
                    return try client.observe(project, candidate, projects, &progress)
                })
            }

            fixture.repository = responses(retry: false)
            let (retry, first) = try interruptChoice(choiceJob(fixture, named: grant), in: fixture)
            original = first.input
            try #require(first.selection?.target.number == 6 && first.use?.grant == grant)
            try #require(first.evidence.nativeBlockers == masks)
            try #require(first.evidence.deliveryConflicts?.first?.fact == delivery)
            let conflict = try #require(first.disputes.first)
            switch conflict.fact {
            case .target: try #require(fact == "target")
            case .listing: try #require(fact == "listing")
            case .delivery(let recorded): try #require(recorded.fact == delivery)
            case .checks: try #require(["closure", "link", "nomination"].contains(fact))
            }

            fixture.repository = responses(retry: true)
            let before = try fixture.records
            let effects = try expiringDuringDiscovery(fixture)
            guard case .observed(let input) = try effects.prepare(retry) else { throw DuskError.storage }
            current = input
            let reads = input.findings.observed
            try #require(input.findings.rejection == nil && input.findings.gap == nil)
            try #require(reads.map(\.candidate) == options)
            let a = reads[0], b = reads[1]
            if let delivery {
                try #require(!a.value.ready && !b.value.ready)
                try #require(a.progress.blockers == ["example/review#23": "I23"])
                try #require(b.progress.blockers == a.progress.blockers)
                let pin = try #require(a.value.prerequisites.first?.delivery)
                let detail = try #require(b.progress.dependencies["example/review#23"])
                try #require(detail.pullReadOrder != nil && detail.delivery != nil)
                #expect(detail.disagreement(with: pin) == (agrees ? nil : delivery))
                #expect(b.value.prerequisites.first?.verified == false)
            } else if fact == "target" {
                try #require(!a.value.ready && !b.value.ready)
                #expect((a.value.issue == b.value.issue) == agrees)
            } else {
                try #require(a.value.issue != b.value.issue)
                if fact == "nomination" {
                    let prior = try #require(original.findings.observed[1].progress.dependencies["example/review#22"])
                    try #require(prior.pullReadOrder != nil && prior.linkReadOrder == nil)
                    try #require(!a.value.ready && !b.value.ready)
                    #expect((b.progress.dependencies["example/review#22"]?.pullReadOrder != nil) == agrees)
                } else if fact == "listing" {
                    try #require(a.value.ready && b.value.ready)
                    #expect((a.progress.blockers == b.progress.blockers) == agrees)
                } else {
                    let detail = try #require(b.progress.dependencies["example/review#22"])
                    #expect(detail.closed == (fact == "link" || agrees))
                    #expect(b.value.ready == agrees)
                }
            }
            let proposal = retry.decide(input)
            try #require(proposal.evidence.deliveryConflicts == nil && proposal.evidence.nativeBlockers == nil)
            guard case .recorded(let reply, let after) = try effects.persist(proposal) else {
                throw DuskError.storage
            }
            receipt = reply
            saved = after
            #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue && reply.reference == nil)
            #expect(after.authorityRevision == before.authorityRevision && after.grants == before.grants)
            #expect(after.uses.isEmpty && after.selections.isEmpty && after.tasks.isEmpty && after.intents.isEmpty)
        }
        let reads = try source.read("reads")
        let body = try replayChoice(disk, original.instruction, receipt, saved)
        #expect(try source.read("reads") == reads)
        let evidence = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(evidence.sourceRevision == current.current.revision && evidence.observedAt == current.time)
        #expect(evidence.observations == current.findings.observed.map(\.value))
        #expect(evidence.deliveryConflicts == nil && evidence.nativeBlockers == nil && evidence.earlierComparison == nil)
        if agrees {
            #expect(evidence.priorComparison == nil)
        } else {
            let prior = try #require(evidence.priorComparison)
            checkAttempt(prior, original, positions: [0, 1])
            #expect(prior.nativeBlockers == masks)
            #expect(prior.deliveryConflicts?.first?.fact == delivery)
        }
    }

    @Test func laterTargetConflictKeepsTheEarlierListing() throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let first: Prepared
        let second: Prepared
        let saved: Records
        let receipt: Reply
        do {
            var fixture = try registeredReview(source)
            disk = fixture.fixture
            let aliases = try deliveryAliases(source, listing: true)
            let peer = Candidate(item: "example/review#7", requirements: aliases[0].requirements)
            let options = try [aliases[0], peer, unlinked(6, in: source)]
            let grant = try fixture.delegate(options, until: 101)
            let (retry, original) = try interruptChoice(choiceJob(fixture, named: grant), in: fixture)
            first = original.input
            try #require(original.evidence.nativeBlockers == [1, 0, nil])
            let client = fixture.repository
            let blocked = try source.read("blockers")
            fixture.repository = RepositoryClient(register: client.register, observe: { project, item, projects, progress in
                try source.write("next", item == peer ? "[[]]" : blocked)
                if item == peer { try source.updateIssue(title: "Temporary edit") }
                return try client.observe(project, item, projects, &progress)
            })
            let (last, newer) = try interruptChoice(retry, in: fixture)
            second = newer.input
            let pair = second.findings.observed
            try #require(pair[0].value.issue != pair[1].value.issue)
            try #require(pair[0].progress.blockers != pair[1].progress.blockers)
            try #require(newer.evidence.nativeBlockers == nil)
            let before = try fixture.records
            fixture.time = 101
            let effects = try fixture.environment
            guard case .observed(let input) = try effects.prepare(last),
                  case .recorded(let reply, let after) = try effects.persist(last.decide(input))
            else { throw DuskError.storage }
            saved = after
            receipt = reply
            #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue && reply.reference == nil)
            #expect(after.authorityRevision == before.authorityRevision && after.grants == before.grants)
            #expect(after.uses.isEmpty && after.selections.isEmpty && after.tasks.isEmpty && after.intents.isEmpty)
        }
        let body = try replayChoice(disk, first.instruction, receipt, saved)
        let evidence = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(evidence.observations.isEmpty && evidence.nativeBlockers == nil)
        let target = try #require(evidence.priorComparison)
        checkAttempt(target, second, positions: [0, 1])
        #expect(target.nativeBlockers == nil)
        let listing = try #require(evidence.earlierComparison)
        checkAttempt(listing, first, positions: [0, 1])
        #expect(listing.nativeBlockers == [1, 0, nil])
    }

    @Test func bothGrantsUseOneWriterCutoff() throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        let options = try [unlinked(9, in: source), unlinked(6, in: source)]
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        for id in ids { _ = try fixture.delegate(options, until: 101, id: id, limit: 2) }
        let job = try choiceJob(fixture, named: ids[1])
        guard case .observed(let input) = try fixture.environment.prepare(job) else { throw DuskError.storage }
        let proposed = job.decide(input)
        let ticks = OSAllocatedUnfairLock(initialState: 100)
        let clock: @Sendable () -> Int64 = {
            ticks.withLock { value in
                defer { value += 1 }
                return Int64(value)
            }
        }
        guard case .recorded(let receipt, let records) = try fixture.portfolio.commit(proposed, now: clock),
              case .recorded(let replay, let after) = try fixture.portfolio.commit(proposed, now: clock) else {
            Issue.record("Both grants covered the choice at the writer cutoff.")
            return
        }
        #expect(receipt.kind == .committed && receipt == replay && after == records)
        #expect(after.uses.map(\.grant) == [ids[0]] && after.selections.map(\.target.number) == [6])
        #expect(ticks.withLock { $0 } == 101)
    }

    // The first sample authorizes discovery. The second checks the returned observations.
    private func expiringDuringDiscovery(_ fixture: AdmissionFixture) throws -> RequestEffects {
        let clock = OSAllocatedUnfairLock(initialState: 100)
        return try withDependencies {
            fixture.install(in: &$0)
            $0.date = DateGenerator {
                clock.withLock { tick in
                    defer { tick = 101 }
                    return Date(timeIntervalSince1970: Double(tick))
                }
            }
        } operation: { try RequestEffects() }
    }

    @Test(arguments: ["named entry", "named discovery", "named writer",
                      "attributed entry", "attributed discovery", "attributed writer"],
          ["plain", "prior", "aliases", "both"])
    func namedAndAttributedExpiry(_ boundary: String, _ context: String) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let instruction: Instruction
        let receipt: Reply
        let saved: Records
        let namedExpires = boundary.hasPrefix("named")
        let writer = boundary.hasSuffix("writer")
        let prior = context == "prior" || context == "both"
        let aliases = context == "aliases" || context == "both"
        do {
            var fixture = try registeredReview(source)
            disk = fixture.fixture
            let existing = try unlinked(9, in: source)
            if prior { try fixture.select(existing) }
            var options = try [existing, unlinked(6, in: source)]
            if aliases {
                options += [source.candidate, Candidate(item: "example/review#17", requirements: [])]
            }
            let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            let lower = try fixture.delegate(options, until: namedExpires ? 500 : 101, id: ids[0], limit: 2)
            let named = try fixture.delegate(options, until: namedExpires ? 101 : 500, id: ids[1], limit: 2)
            let job = try choiceJob(fixture, named: named)
            if boundary.hasSuffix("entry") { fixture.time = 101 }
            let effects = try boundary.hasSuffix("discovery") ? expiringDuringDiscovery(fixture) : fixture.environment
            guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
            instruction = input.instruction
            let proposal = job.decide(input)
            let stopped = namedExpires && boundary.hasSuffix("entry")
            try #require(input.findings.observed.map(\.candidate) == (stopped ? [] : options))
            try #require(input.time == (writer ? 100 : 101))
            if writer {
                try #require(proposal.use?.grant == lower && proposal.selection?.target.number == 6)
                try #require(proposal.rechecked.count == (prior ? 1 : 0))
            }
            let before = try fixture.records
            fixture.time = 101
            let atCutoff = try fixture.environment
            var result = try atCutoff.persist(proposal)
            if !namedExpires && writer {
                try #require(try fixture.portfolio.lookup(instruction) == nil)
                guard case .stale = result else {
                    Issue.record("Expiry of the attributed grant must allow a fresh choice.")
                    return
                }
                #expect(try fixture.records == before)
                let retry = job.retrying(proposal)
                guard case .observed(let next) = try atCutoff.prepare(retry) else { throw DuskError.storage }
                try #require(next.findings.observed.map(\.candidate) == options)
                result = try atCutoff.persist(retry.decide(next))
            }
            guard case .recorded(let reply, let after) = result else { throw DuskError.storage }
            receipt = reply
            saved = after
            if namedExpires {
                #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue && reply.reference == nil)
                #expect(after.authorityRevision == before.authorityRevision)
                #expect(after.uses.isEmpty && after.selections == before.selections)
            } else {
                #expect(reply.kind == .committed)
                #expect(after.uses.map(\.grant) == [named])
                #expect(after.selections.filter { $0.grant == named }.map(\.target.number) == [6])
                #expect(after.authorityRevision == before.authorityRevision + 1)
            }
            #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
        }
        _ = try replayChoice(disk, instruction, receipt, saved)
    }

    @Test(arguments: [false, true], ["expiry", "interrupted", "other receipt"])
    func completedComparisonsBeforeRefusal(_ listing: Bool, _ boundary: String) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let instruction: Instruction
        let receipt: Reply
        let saved: Records
        let interrupted = boundary == "interrupted"
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            let options = try deliveryAliases(source, listing: listing) + [unlinked(6, in: source)]
            let named = try fixture.delegate(options, until: 101)
            let job = try choiceJob(fixture, named: named)
            if interrupted { try source.write("pull6", "{}") }
            let effects = try interrupted ? fixture.environment : expiringDuringDiscovery(fixture)
            guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
            instruction = input.instruction
            try #require(input.findings.observed.count == (interrupted ? 2 : 3))
            let proposed = job.decide(input)
            let reason: DuskError = interrupted ? .observation : .authority
            try #require(proposed.refusal == reason && proposed.use == nil)
            if boundary == "other receipt" {
                try #require(fixture.submit(fixture.delegated(UUID())).kind == .refused)
            }
            let before = try fixture.records
            guard case .recorded(let reply, let after) = try effects.persist(proposed) else {
                Issue.record("The terminal refusal lost the completed comparison.")
                throw DuskError.storage
            }
            saved = after
            receipt = reply
            #expect(reply.kind == .refused && reply.message == reason.rawValue && reply.reference == nil)
            #expect(after.uses.isEmpty && after.selections.isEmpty && after.authorityRevision == before.authorityRevision)
            #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
        }
        let body = try replayChoice(disk, instruction, receipt, saved)
        var masks: [UInt32?] = [listing ? 1 : 0, 0]
        if !interrupted { masks.append(nil) }
        try checkListings(body, masks)
        try checkDeliveryEvidence(body, response: listing ? "link" : "open", reverse: false, peerCheck: 0)
    }

    @Test(arguments: ["discovery", "writer", "held", "named conflict", "attributed conflict"])
    func recheckAtSelectionCutoff(_ mode: String) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let instruction: Instruction
        let receipt: Reply
        let saved: Records
        let conflict = mode.hasSuffix("conflict")
        let held = mode == "held"
        do {
            var fixture = try registeredReview(source)
            disk = fixture.fixture
            var existing = try unlinked(9, in: source)
            if !conflict {
                try source.updateIssue(number: 22)
                existing.requirements = [
                    Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head),
                ]
            }
            try fixture.select(existing)
            let previous = try fixture.selection
            try #require(previous.ready == conflict)
            if conflict {
                try source.updatePull(merged: true, state: "closed", number: 9)
            } else {
                try source.updateIssue(number: 22, state: "closed")
                try source.updatePull(merged: true, state: "closed", number: 8)
                try source.updateLinks(number: 8)
            }
            let options = try held ? [existing] : [existing, unlinked(6, in: source)]
            let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
            let attributedExpires = mode == "attributed conflict"
            if !held {
                _ = try fixture.delegate(options, until: attributedExpires ? 101 : 500, id: ids[0], limit: 2)
            }
            let named = try fixture.delegate(options, until: held || attributedExpires ? 500 : 101,
                                             id: ids[1], limit: held ? 1 : 2)
            let job = try choiceJob(fixture, named: named)
            let effects = try mode == "discovery" ? expiringDuringDiscovery(fixture) : fixture.environment
            guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
            instruction = input.instruction
            try #require(input.findings.observed.map(\.candidate) == options)
            let proposed = job.decide(input)
            if conflict { try #require(proposed.rechecked.first?.selection.gap == .identity) }
            else { try #require(input.findings.observed.first?.value.ready == true) }
            if !held && mode != "discovery" { try #require(proposed.use?.grant == ids[0]) }
            let before = try fixture.records
            fixture.time = 101
            guard case .recorded(let reply, let after) = try fixture.environment.persist(proposed) else {
                throw DuskError.storage
            }
            saved = after
            receipt = reply
            let reason: DuskError = held ? .held : .authority
            #expect(reply.kind == .refused && reply.message == reason.rawValue && reply.reference == nil)
            #expect(after.uses.isEmpty && after.authorityRevision == before.authorityRevision)
            #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
            try #require(after.selections.map(\.id) == [previous.id])
            let current = after.selections[0]
            #expect(current.ready == held)
            if conflict {
                #expect(current.gap == .identity && current.observation == previous.observation)
            } else {
                let check = try #require(current.observation.prerequisites.first)
                #expect(check.delivery?.id == "PR8" && check.verified == held)
                #expect(check.delivery?.head == (held ? source.head : nil))
                #expect(check.delivery?.merge == (held ? source.head : nil))
            }
        }
        _ = try replayChoice(disk, instruction, receipt, saved)
    }

    private func writeChoiceAtExpiry(
        listing: Bool, existingReview: Bool, equivalent: Bool, intervening: (authority: Bool, fallback: Bool)?
    ) throws -> (Fixture, Instruction, Reply, Records) {
        let source = try RepositoryFixture()
        var fixture = try registeredReview(source)
        for number in [6, 9] {
            try source.updatePull(number: number)
            try source.updateLinks(number: number, count: 0)
        }
        let existing = Candidate(item: "https://github.com/example/review/pull/9", requirements: [])
        if existingReview { try fixture.select(existing) }
        var options = try deliveryAliases(source, listing: listing, preferProof: equivalent)
        let alternate = Candidate(item: "https://github.com/example/review/pull/6", requirements: [])
        if existingReview { options.append(existing) }
        if intervening?.fallback != false { options.append(alternate) }
        let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
        let grant = try fixture.delegate(options, until: 101, id: ids[0], limit: equivalent ? 2 : 1)
        let named = equivalent ? try fixture.delegate(options, id: ids[1], limit: 2) : grant
        let job = try choiceJob(fixture, named: named)
        guard case .observed(let input) = try fixture.environment.prepare(job) else { throw DuskError.storage }
        let proposal = job.decide(input)
        if intervening?.fallback == false {
            try #require(proposal.refusal == .held && proposal.selection == nil && proposal.use == nil)
        } else {
            try #require(proposal.selection?.candidate == alternate && proposal.use?.grant == grant)
        }
        try #require(input.findings.observed.map(\.candidate) == options)
        if let intervening {
            if intervening.authority {
                _ = try fixture.delegate([alternate])
            } else {
                try #require(fixture.submit(fixture.delegated(UUID())).kind == .refused)
            }
        }
        let before = try fixture.records
        fixture.time = 101
        let effects = try fixture.environment
        if listing && !existingReview && !equivalent && intervening == nil {
            enum Interrupted: Error { case writer }
            #expect(throws: Interrupted.writer) {
                try fixture.portfolio.commit(proposal, now: { 101 }) { throw Interrupted.writer }
            }
            #expect(try fixture.records == before)
            #expect(try fixture.portfolio.lookup(input.instruction) == nil)
            #expect(try decision(fixture, at: before.revision + 1) == nil)
        }
        let result = try effects.persist(proposal)
        if equivalent {
            // Only the attributed permission expired. A new read now makes
            // PR7 eligible, so reusing the proposed fallback would be wrong.
            guard case .stale = result else {
                Issue.record("The still-valid named grant needs a fresh choice.")
                throw DuskError.authority
            }
            #expect(try fixture.records == before)
            #expect(try fixture.portfolio.lookup(input.instruction) == nil)
            let retry = job.retrying(proposal)
            guard case .observed(let next) = try effects.prepare(retry),
                  case .recorded(let reply, let saved) = try effects.persist(retry.decide(next)) else {
                throw DuskError.storage
            }
            #expect(reply.kind == .committed && saved.uses.map(\.grant) == [named])
            #expect(saved.selections.first(where: { $0.grant == named })?.target.number == 7)
            #expect(saved.authorityRevision == before.authorityRevision + 1)
            #expect(saved.grants == before.grants && saved.tasks.isEmpty && saved.intents.isEmpty)
            #expect(try fixture.portfolio.lookup(input.instruction) == reply)
            return (fixture.fixture, input.instruction, reply, saved)
        }
        try #require(try fixture.portfolio.lookup(input.instruction) != nil)
        guard case .recorded(let reply, let after) = result else { throw DuskError.storage }
        let reason: DuskError = intervening?.authority == true ? .stale : .authority
        #expect(reply.kind == .refused && reply.message == reason.rawValue && reply.reference == nil)
        #expect(after.selections == before.selections && after.uses.isEmpty)
        #expect(after.authorityRevision == before.authorityRevision)
        #expect(after.grants == before.grants && after.tasks.isEmpty && after.intents.isEmpty)
        let stored = try decision(fixture, at: after.revision)
        let body = try #require(stored)
        let evidence = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(evidence.sourceRevision == input.current.revision)
        try #require(evidence.observations == input.findings.observed.map(\.value))
        #expect(try fixture.submit(input.instruction.change, id: input.instruction.request) == reply)
        #expect(try fixture.records == after)
        return (fixture.fixture, input.instruction, reply, after)
    }

    @Test(arguments: ["empty", "both", "first", "second", "last bit", "incomplete"])
    func sharedExplicitRequirementUsesStoredPositions(_ listing: String) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let blocked = try "[[\(source.read("issue22"))]]"
        let first = listing == "both" || listing == "first"
        let second = ["both", "second", "last bit"].contains(listing)
        try source.write("blockers", first ? blocked : "[[]]")
        try source.write("next", listing == "incomplete" ? "[]" : (second ? blocked : "[[]]"))
        func delivery(_ issue: String) -> Requirement {
            Requirement(issue: issue, outcome: .mergedDelivery, delivery: "example/review#8", head: source.head)
        }
        let proof = Candidate(item: source.candidate.item, requirements: [delivery("example/review#22")], order: 1)
        var terms = [Requirement]()
        if listing == "last bit" {
            terms = (100..<131).map { Requirement(issue: "example/review#\($0)", result: "Separate result") }
        }
        terms.append(delivery("https://github.com/example/review/issues/22"))
        let alias = Candidate(item: "example/review#17", requirements: terms, order: 2)
        let grant = try fixture.delegate([proof, alias])
        let input = try fixture.prepare(fixture.delegated(grant))
        let proposal = input.decide()
        if listing == "second" {
            enum Interrupted: Error { case writer }
            #expect(throws: Interrupted.writer) {
                try fixture.portfolio.commit(proposal, now: { 100 }) { throw Interrupted.writer }
            }
            #expect(try fixture.records == input.current)
            #expect(try fixture.portfolio.lookup(input.instruction) == nil)
            #expect(try decision(fixture, at: input.current.revision + 1) == nil)
        }
        guard case .recorded(let reply, let saved) = try fixture.environment.persist(proposal) else {
            throw DuskError.storage
        }
        let stored = try decision(fixture, at: saved.revision)
        let body = try #require(stored)
        let evidence = try JSONDecoder().decode(Evidence.self, from: body)
        #expect(evidence.deliveryConflicts == nil)
        #expect(try fixture.portfolio.lookup(input.instruction) == reply)
        if listing == "incomplete" {
            #expect(reply.kind == .refused && saved.uses.isEmpty)
            #expect(evidence.observations.count == 1 && evidence.gap == .observation)
            let object = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(object["nativeBlockers"] == nil)
            return
        }
        let eligible = first == second
        #expect(reply.kind == (eligible ? .committed : .refused))
        #expect(saved.selections.map(\.candidate) == (eligible ? [proof] : []))
        #expect(saved.uses.map(\.grant) == (eligible ? [grant] : []))
        #expect(evidence.observations.map { $0.prerequisites.last?.issueID } == ["I22", "I22"])
        #expect(evidence.observations.allSatisfy { $0.prerequisites.last?.verified == true })
        let bit: UInt32 = listing == "last bit" ? (1 << 31) : 1
        try checkListings(body, [first ? 1 : 0, second ? bit : 0])
    }

    private func decision(_ fixture: AdmissionFixture, at revision: Int) throws -> Data? {
        try fixture.portfolio.database.read { db in
            try Data.fetchOne(db, sql: "SELECT body FROM evidence WHERE revision = ?", arguments: [revision])
        }
    }

    private func checkPendingAlias(
        _ response: String, reverse: Bool, interrupt: Bool = false, listed: Bool = false
    ) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let receipt: Reply
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            for number in [22, 23] { try source.updateIssue(number: number, state: "closed") }
            let other = String(repeating: "f", count: source.head.count)
            let deliveryDisputed = response != "requested" && response != "link"
            let disputed = deliveryDisputed || listed
            if listed {
                let blocked = try "[[\(source.read("issue22"))]]"
                try source.write("blockers", reverse ? "[[]]" : blocked)
                try source.write("next", reverse ? blocked : "[[]]")
            }
            let fallback = response == "fallback" || response == "requested"
            let merge = ["merge": other, "fallback": other, "missing": ""][response]
            try source.updatePull(merged: response != "open", state: response == "open" ? "open" : "closed",
                                  number: 8, headOverride: response == "head" ? other : nil, merge: merge)
            var peer = try source.read("pull8")
            if response == "object" { peer = peer.replacingOccurrences(of: "PR8", with: "other") }
            if response == "base" { peer = peer.replacingOccurrences(of: "\"main\"", with: "\"other\"") }
            try source.write("issue23-pull8", peer)
            try source.updatePull(merged: true, state: "closed", number: 8)
            try source.updateLinks(number: 8) // The PR closes I22, but not I23.
            let eligible = Candidate(item: source.candidate.item, requirements: [
                Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                            delivery: "example/review#8", head: source.head),
            ], order: 1)
            var pending = Candidate(item: "example/review#17", requirements: [
                Requirement(issue: "https://github.com/example/review/issues/23", outcome: .mergedDelivery,
                            delivery: "https://github.com/example/review/pull/8",
                            head: ["requested", "object"].contains(response) ? other : source.head),
            ], order: 2)
            let alternative = Candidate(item: "https://github.com/example/review/pull/6", requirements: [], order: 3)
            if interrupt {
                pending.requirements.insert(Requirement(issue: "example/review#21", result: "Independent check"), at: 0)
            }
            var options = reverse ? [pending, eligible] : [eligible, pending]
            if fallback {
                try source.updatePull(number: 6)
                try source.updateLinks(number: 6, count: 0)
                options.append(alternative)
            }
            let grant = try fixture.delegate(options)
            let before = try fixture.records
            let request = try fixture.prepare(fixture.delegated(grant))
            instruction = request.instruction
            let reads = request.findings.observed
            try #require(reads.map(\.candidate) == options)
            let ready = try #require(reads.first { $0.candidate == eligible })
            let held = try #require(reads.first { $0.candidate == pending })
            let proof = try #require(ready.value.prerequisites.first?.delivery)
            let detail = try #require(held.progress.dependencies["example/review#23"])
            try #require(ready.value.ready && !held.value.ready && proof.merge == source.head)
            try #require(held.value.prerequisites.first?.delivery?.head == nil)
            try #require(detail.delivery?.item == proof.item && detail.contradictsPull(proof) == deliveryDisputed)
            try #require(ready.value.prerequisites.count == 1)
            try #require(ready.progress.blockers == (listed ? ["example/review#22": "I22"] : [:]))
            try #require(held.progress.blockers.isEmpty)
            #expect(ready.contradicts(held) == disputed)
            #expect(held.contradicts(ready) == disputed)
            if response == "merge" || response == "fallback" {
                try #require(detail.merge == other && detail.linkReadOrder != nil)
            }

            let proposal = request.decide()
            if interrupt {
                enum Interruption: Error { case beforeCommit }
                let time = fixture.time
                #expect(throws: Interruption.beforeCommit) {
                    try fixture.portfolio.commit(proposal, now: { time }) {
                        throw Interruption.beforeCommit
                    }
                }
                #expect(try fixture.records == before)
                #expect(try fixture.portfolio.lookup(instruction) == nil)
                #expect(try decision(fixture, at: before.revision + 1) == nil)
            }
            guard case .recorded(let reply, let after) = try fixture.environment.persist(proposal) else {
                throw DuskError.storage
            }
            saved = after
            receipt = reply
            let expected = disputed ? (fallback ? [alternative] : []) : [eligible]
            #expect(after.selections.map(\.candidate) == expected)
            #expect(reply.kind == (expected.isEmpty ? .refused : .committed))
            #expect(after.uses.map(\.grant) == (expected.isEmpty ? [] : [grant]))
            #expect(after.authorityRevision == before.authorityRevision + expected.count)
            #expect(after.tasks.isEmpty && after.intents.isEmpty && after.grants == before.grants)
            #expect(reply == Reply(expected.isEmpty ? .refused : .committed,
                                   expected.isEmpty ? DuskError.held.rawValue : "Selection recorded.",
                                   requestID: instruction.request, reference: after.selections.first?.id.uuidString,
                                   revision: before.revision + 1))
            #expect(try fixture.submit(instruction.change, id: instruction.request) == reply)
            #expect(try fixture.records == after)
        }
        let body = try replayChoice(disk, instruction, receipt, saved)
        try checkDeliveryEvidence(body, response: response, reverse: reverse, peerCheck: interrupt ? 1 : 0)
        if response == "link" || response == "requested" {
            var masks: [UInt32?] = [listed ? 1 : 0, 0]
            if reverse { masks.reverse() }
            if response == "requested" { masks.append(nil) }
            try checkListings(body, masks)
        }
    }

    private func replayChoice(
        _ disk: Fixture, _ instruction: Instruction, _ receipt: Reply, _ saved: Records
    ) throws -> Data {
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        let revision = try #require(receipt.revision)
        let stored = try decision(reopened, at: revision)
        let body = try #require(stored)
        guard case .select(let order) = instruction.change else { throw DuskError.invalidInput }
        let request = try OwnerRequest(command: .select, input: Wire.encode(order), requestID: instruction.request)
        let job = Job(id: UUID(), caller: instruction.caller, request: request) { _ in }
        guard case .reply(let replay) = try reopened.environment.prepare(job) else {
            Issue.record("Replaying a recorded choice started another observation.")
            throw DuskError.storage
        }
        #expect(replay == receipt)
        #expect(try decision(reopened, at: revision) == body)
        #expect(try reopened.records == saved)
        return body
    }

    // Check the stored decision without consulting the response files. Only
    // the reason and positions within this attempt belong in the conflict.
    private func checkDeliveryEvidence(_ body: Data, response: String, reverse: Bool, peerCheck: Int) throws {
        var document = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let conflicts = document.removeValue(forKey: "deliveryConflicts")
        let expected = ["merge": "merge", "fallback": "merge", "object": "object", "head": "head",
                        "open": "notMerged", "base": "base", "missing": "missingMerge"]
        if let fact = expected[response] {
            let record: NSDictionary = ["proof": reverse ? 1 : 0, "proofCheck": 0,
                                        "peer": reverse ? 0 : 1, "peerCheck": peerCheck, "fact": fact]
            #expect(conflicts as? [NSDictionary] == [record])
        } else {
            #expect(conflicts == nil)
        }
        let decoder = JSONDecoder()
        let evidence = try decoder.decode(Evidence.self, from: body)
        let older = try decoder.decode(Evidence.self, from: JSONSerialization.data(withJSONObject: document))
        #expect(older.deliveryConflicts == nil)
        #expect(older.observations == evidence.observations)
        #expect(evidence.observations[reverse ? 1 : 0].prerequisites[0].issueID == "I22")
        let pending = evidence.observations[reverse ? 0 : 1].prerequisites[peerCheck]
        #expect(pending.issueID == "I23" && pending.delivery?.item == "example/review#8")
        #expect(!pending.verified && pending.delivery?.head == nil && pending.delivery?.merge == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func oneDeliveryMustAgreeAcrossDifferentBlockers(_ separate: Bool, _ conflict: Bool) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        for number in [22, 23] { try source.updateIssue(number: number, state: "closed") }
        try source.updatePull(merged: true, state: "closed", number: 8, merge: String(repeating: "c", count: 64))
        if conflict { try source.write("second-pull8", source.read("pull8")) }
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8, count: 2)
        let first = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        let second = Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                                 delivery: "https://github.com/example/review/pull/8", head: source.head)
        var primary = source.candidate
        primary.requirements = separate ? [first] : [first, second]
        let alias = Candidate(item: "example/review#17", requirements: [second])
        let grant = try fixture.delegate(separate ? [primary, alias] : [primary])
        let request = try fixture.prepare(fixture.delegated(grant))
        let checks = request.findings.observed.flatMap(\.value.prerequisites)
        try #require(checks.count == 2 && checks.allSatisfy(\.verified))
        let merges = request.findings.observed.flatMap { $0.progress.dependencies.values.compactMap(\.merge) }
        try #require(Set(merges).count == (conflict ? 2 : 1))
        guard case .recorded(let reply, let saved) = try fixture.environment.persist(request.decide()) else {
            Issue.record("Missing delegated decision.")
            return
        }
        #expect(reply.kind == (conflict ? .refused : .committed))
        #expect(saved.uses.map(\.grant) == (conflict ? [] : [grant]))
        #expect(saved.selections.count == (conflict ? 0 : 1))
        #expect(try fixture.portfolio.lookup(request.instruction) == reply)
    }

    @Test(arguments: [false, true], [false, true])
    func independentNominationsKeepTheEligibleAlias(_ reverse: Bool, _ alternate: Bool) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        try source.updateIssue(number: 22, state: "closed")
        for number in [8, 9] {
            try source.updatePull(merged: true, state: "closed", number: number)
            try source.updateLinks(number: number, count: number == 8 ? 1 : 0)
        }
        let eligible = Candidate(item: source.candidate.item, requirements: [
            Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                        delivery: "example/review#8", head: source.head),
        ], order: 1)
        let missing = Candidate(item: "example/review#17", requirements: [
            Requirement(issue: "https://github.com/example/review/issues/22", outcome: .mergedDelivery,
                        delivery: "https://github.com/example/review/pull/9", head: source.head),
        ], order: 2)
        var options = reverse ? [missing, eligible] : [eligible, missing]
        if alternate {
            try source.updatePull(number: 6)
            try source.updateLinks(number: 6, count: 0)
            options.append(Candidate(item: "https://github.com/example/review/pull/6", requirements: [], order: 3))
        }
        let grant = try fixture.delegate(options)
        let request = try fixture.prepare(fixture.delegated(grant))
        try #require(request.findings.observed.count == options.count)
        try #require(request.findings.observed.first { $0.candidate == missing }?.value.ready == false)
        try #require(request.findings.observed.first { $0.candidate == eligible }?.value.ready == true)
        guard case .recorded(let reply, let saved) = try fixture.environment.persist(request.decide()) else {
            Issue.record("Missing selection receipt.")
            return
        }
        #expect(reply.kind == .committed && saved.selections.map(\.candidate) == [eligible])
        #expect(saved.uses.map(\.grant) == [grant])
        #expect(try fixture.portfolio.lookup(request.instruction) == reply)
    }

    private func reviewWithBlocker(
        _ source: RepositoryFixture, prove: Bool, candidate: Candidate? = nil
    ) throws -> (AdmissionFixture, Refresh) {
        let fixture = try registeredReview(source)
        try fixture.select(candidate ?? source.candidate)
        try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
        try #require(fixture.submit(fixture.assignment()).kind == .committed)
        try source.updateIssue(number: 22, state: "closed")
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        try fixture.refresh()
        let initial = try fixture.selection
        try #require(!initial.ready && initial.observation.prerequisites.first?.issueID == "I22")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                 delivery: "example/review#8", head: source.head)
        let supply = Refresh(selection: initial.id, revision: initial.revision, requirements: [proof])
        if prove {
            try #require(fixture.submit(.refresh(supply)).kind == .committed)
            try #require(fixture.gate().verified)
        }
        return (fixture, supply)
    }

    private func missingTools(_ fixture: AdmissionFixture) -> AdmissionFixture {
        // The production resolver fails on an empty search path before
        // the client can read any repository or start a child process.
        var missing = fixture
        missing.repository = RepositoryClient(register: fixture.repository.register, observe: { _, _, _, _ in
            _ = try ObservationTools(environment: [:], clock: AnyClock(SuspendingClock()))
            throw DuskError.invalidInput
        })
        return missing
    }

    @Test func toolFailureStaysWithTheRequestedReview() throws {
        let source = try RepositoryFixture()
        let (fixture, _) = try reviewWithBlocker(source, prove: true)
        let before = try fixture.records
        let missing = missingTools(fixture)
        let unrelated = Candidate(item: "https://github.com/example/review/pull/6", requirements: [])
        let other = Choice(expected: before.expected, project: "review", candidate: unrelated)
        let invalid = Candidate(item: "https://github.com/example/other/pull/7", requirements: [])
        let wrong = Choice(expected: before.expected, project: "review", candidate: invalid)
        let unknown = Choice(expected: before.expected, project: "review", grant: UUID())
        #expect(try missing.submit(.select(other)).message == DuskError.observation.rawValue)
        #expect(try missing.submit(.select(unknown)).message == DuskError.authority.rawValue)
        #expect(try missing.submit(.select(wrong)).message == DuskError.invalidInput.rawValue)
        let saved = try fixture.records
        #expect(saved.selections == before.selections && saved.tasks == before.tasks)
        #expect(saved.uses == before.uses && saved.grants == before.grants && saved.intents == before.intents)
        #expect(try fixture.gate().verified)
    }

    @Test(arguments: ["refresh", "issue alias", "failure first"], [false, true])
    func toolFailureOverlapsAProof(_ route: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let failed: Instruction
        let refusal: Reply
        let proof: Prepared
        let proofReply: Reply
        let nomination: [Requirement]?
        let failureFirst = route == "failure first"
        let held = later || failureFirst
        do {
            let (fixture, supply) = try reviewWithBlocker(source, prove: false)
            disk = fixture.fixture
            nomination = supply.requirements
            let effects = try fixture.environment
            let refresh = Refresh(selection: supply.selection)
            let alias = Candidate(item: "example/review#17", requirements: [])
            let choice = try Choice(expected: fixture.expected, project: "review", candidate: alias)
            let select = route == "issue alias"
            let request = try OwnerRequest(command: select ? .select : .refresh,
                                           input: select ? Wire.encode(choice) : Wire.encode(refresh), requestID: UUID())
            let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
            let unchanged = try fixture.prepare(.refresh(refresh))
            guard case .observed(let first) = try effects.prepare(job) else { throw DuskError.storage }
            let proposal = job.decide(first)
            guard case .recorded(let ok, let before) = try effects.persist(unchanged.decide()),
                  ok.kind == .committed, case .stale = try effects.persist(proposal) else { throw DuskError.storage }
            let retry = job.retrying(proposal)
            try #require(retry.retryReads[supply.selection] != nil)
            let missing = missingTools(fixture)
            let early = try later ? fixture.prepare(.refresh(supply)) : nil
            guard case .observed(let fresh) = try missing.environment.prepare(retry) else { throw DuskError.storage }
            failed = fresh.instruction
            try #require(fresh.findings.observed.isEmpty && fresh.findings.gap == .observation)
            try #require(fresh.findings.issueReads.isEmpty)
            proof = try early ?? fixture.prepare(.refresh(supply))
            try #require(proof.current == fresh.current && fresh.current == before)
            try #require(proof.decide().selection?.ready == true)
            let failureOrder = try #require(fresh.findings.failedStarts[supply.selection])
            let read = try #require(proof.findings.observed.first)
            try #require((failureOrder > read.fetchStarted) == later)
            if !later {
                // A successful read of the repository does not date tool setup.
                // An attempt already starting at the failure cannot clear it.
                var coincident = Evidence.Confirmation(read)
                coincident.fetchStarted = failureOrder
                try #require((coincident.repository ?? 0) > failureOrder)
                let conflict = fresh.findings.targetConflict(for: before.selections[0], since: coincident)
                guard case .unresolved = conflict else {
                    Issue.record("Setup needs a strictly later attempt.")
                    return
                }
            }
            let failure = retry.decide(fresh)
            func commit(_ proposal: Proposal) throws -> Reply {
                guard case .recorded(let reply, _) = try effects.persist(proposal) else { throw DuskError.storage }
                return reply
            }
            if failureFirst {
                refusal = try commit(failure)
                proofReply = try commit(proof.decide())
            } else {
                proofReply = try commit(proof.decide())
                try #require(fixture.gate().verified)
                refusal = try commit(failure)
            }
            saved = try fixture.records
            let view = try #require(Inspection(saved, id: nil, time: fixture.time).reviews.first)
            #expect(refusal.kind == .refused && refusal.message == DuskError.observation.rawValue)
            #expect(refusal.reference == nil && proofReply.kind == (failureFirst ? .refused : .committed))
            #expect(view.selection.gap == (held ? .observation : nil))
            #expect(view.technicallyReady == !held && view.authorized.verified == !held)
            #expect(saved.tasks == before.tasks && saved.intents == before.intents)
            #expect(saved.uses == before.uses && saved.grants == before.grants)
            #expect(saved.authorityRevision == before.authorityRevision)
            guard case .reply(let replay) = try effects.prepare(retry) else { throw DuskError.storage }
            #expect(replay == refusal)
            #expect(try fixture.records == saved)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.portfolio.lookup(failed) == refusal)
        #expect(try reopened.portfolio.lookup(proof.instruction) == proofReply)
        #expect(try reopened.records == saved)
        #expect(try reopened.gate().verified == !held)
        let live = try reopened.selection
        let recovery = Refresh(selection: live.id, revision: failureFirst ? live.revision : nil,
                               requirements: failureFirst ? nomination : nil)
        let fresh = try reopened.submit(.refresh(recovery))
        #expect(fresh.kind == .committed && fresh.reference == live.id.uuidString)
        #expect(try reopened.gate().verified)
        #expect(try reopened.records.uses == saved.uses)
    }

    @Test(arguments: ["missing", "errors", "number", "kind", "redirect", "object", "alias", "held"], [false, true])
    func barePullLookupUsesTheRequestedNumber(_ failure: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let bare = Candidate(item: "example/review#7", requirements: [])
        let item = try source.read("item7")
        let alias = failure == "alias"
        let clearing = failure == "held"
        let disk: Fixture
        let saved: Records
        let receipt: Reply
        let instruction: Instruction
        do {
            let (initialReader, supply) = try reviewWithBlocker(source, prove: clearing, candidate: alias ? nil : bare)
            var reader = initialReader
            disk = reader.fixture
            let refresh = Change.refresh(Refresh(selection: supply.selection))
            if clearing {
                try source.write("item7", "")
                let failed = try reader.submit(refresh)
                try #require(failed.kind == .refused && failed.message == DuskError.observation.rawValue)
                try source.write("item7", item)
            }
            let original = try reader.records
            try #require(!reader.gate().verified)
            let supplier = reader
            let client = reader.repository
            let confirmation = clearing ? refresh : .refresh(supply)
            reader.repository = RepositoryClient(register: client.register, observe: { project, input, projects, progress in
                func confirm() throws {
                    try source.write("item7", item)
                    try #require(supplier.submit(confirmation).kind == .committed)
                    try #require(supplier.gate().verified)
                }
                if later { try confirm() }
                let response: String
                switch failure {
                case "number": response = item.replacingOccurrences(of: #""number":7"#, with: #""number":8"#)
                case "kind": response = item.replacingOccurrences(of: #""PullRequest""#, with: #""Issue""#)
                case "redirect":
                    // An issue response nominates a different PR, which has no link back.
                    try source.updatePull(number: 9)
                    try source.updateLinks(number: 9, count: 0)
                    response = try source.read("item17")
                        .replacingOccurrences(of: "PR7", with: "PR9")
                        .replacingOccurrences(of: #""number":7"#, with: #""number":9"#)
                        .replacingOccurrences(of: "17", with: "7")
                case "object": response = item.replacingOccurrences(of: "PR7", with: "different")
                case "errors": response = item.replacingOccurrences(of: #"{"data""#, with: #"{"errors":[{}],"data""#)
                default: response = ""
                }
                try source.write("item7", response)
                let result = Result { try client.observe(project, input, projects, &progress) }
                if !later { try confirm() }
                return try result.get()
            })
            let request = try alias ? Change.select(Choice(expected: reader.expected, project: "review", candidate: bare)) : refresh
            let delayed = try reader.prepare(request)
            try #require(delayed.findings.gap != nil)
            if failure == "redirect" {
                try #require(delayed.findings.interruptedIssues[supply.selection]?.number == 9)
            }
            let proven = try supplier.selection
            try #require(proven.ready && proven.revision > original.selections[0].revision)
            instruction = delayed.instruction
            guard case .recorded(let reply, let records) = try reader.environment.persist(delayed.decide()) else {
                Issue.record("Missing stale lookup refusal.")
                return
            }
            saved = records
            receipt = reply
            #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            #expect(try reader.selection.ready == !later)
            #expect(try reader.gate().verified == !later)
            let status = try reader.portfolio.inspect(OwnerRequest(command: .status, input: Data()),
                                                      caller: OwnerID.current, time: reader.time)
            let view = try Wire.decode(Inspection.self, from: #require(status.payload))
            #expect(view.reviews.first?.authorized.verified == !later && view.managedCount == 1)
            #expect(records.selections.count == 1 && records.selections.first?.target == proven.target)
            #expect(records.selections.first?.observation == proven.observation)
            #expect(records.uses == original.uses && records.intents == original.intents && records.tasks == original.tasks)
            guard case .recorded(let replay, let same) = try reader.environment.persist(delayed.decide()) else {
                Issue.record("Missing lookup receipt on replay.")
                return
            }
            #expect(replay == reply && same == records)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try reopened.gate().verified == !later)
        // A direct read of the pinned PR can settle the failed lookup.
        try reopened.select(source.candidate)
        #expect(try reopened.gate().verified)
        #expect(try reopened.records.uses == saved.uses)
    }

    @Test func staleNominationRetainsOnlyTheIdentifiedObject() throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let receipt: Reply
        do {
            let (fixture, supply) = try reviewWithBlocker(source, prove: false)
            disk = fixture.fixture
            let observed = try fixture.prepare(.refresh(supply))
            instruction = observed.instruction
            try #require(observed.decide().selection?.ready == true)
            _ = try fixture.delegate([source.candidate])
            let before = try fixture.records
            let pull = try source.read("pull8")
            let links = try source.read("links8")
            for key in ["pull8", "links8"] {
                try source.write(key, source.read(key).replacingOccurrences(of: "PR8", with: "replacement"))
            }
            switch try fixture.environment.persist(observed.decide()) {
            case .recorded(let reply, _), .recovered(let reply): receipt = reply
            case .stale:
                receipt = try fixture.submit(instruction.change, id: instruction.request)
            }
            #expect(receipt.kind == .refused)
            let pending = try #require(fixture.selection.observation.prerequisites.first)
            #expect(!pending.verified && pending.delivery?.head == nil && pending.delivery?.id == "PR8")
            #expect(try !fixture.gate().verified)
            #expect(try fixture.selection.candidate == before.selections.first?.candidate)
            let replacement = try Refresh(selection: supply.selection, revision: fixture.selection.revision,
                                          requirements: supply.requirements)
            #expect(try fixture.submit(.refresh(replacement)).kind == .refused)
            saved = try fixture.records
            #expect(before.uses == saved.uses && before.grants == saved.grants && before.tasks == saved.tasks)
            #expect(try fixture.submit(instruction.change, id: instruction.request) == receipt)
            #expect(try fixture.records == saved)
            try source.write("pull8", pull)
            try source.write("links8", links)
        }
        var resumed = try AdmissionFixture(disk)
        resumed.repository = try .using(source.tools)
        #expect(try resumed.records == saved)
        #expect(try resumed.portfolio.lookup(instruction) == receipt)
        #expect(try !resumed.gate().verified)
        let current = try resumed.selection
        let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        let retry = Refresh(selection: current.id, revision: current.revision, requirements: [proof])
        #expect(try resumed.submit(.refresh(retry)).kind == .committed)
        #expect(try resumed.gate().verified && resumed.records.uses == saved.uses)
        #expect(try resumed.records.intents == saved.intents)
    }

    @Test(arguments: [false, true])
    func verifiedMergeCannotChangeOnRefresh(_ temporarilyOpen: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let original: Records
        let receipt: Reply
        let request = UUID()
        do {
            let (fixture, _) = try reviewWithBlocker(source, prove: true)
            disk = fixture.fixture
            original = try fixture.records
            let selection = try fixture.selection
            let legacy = try Wire.encode(selection)
            let publicValue = try Wire.decode(Selection.self, from: legacy)
            #expect(publicValue.observation.prerequisites.first?.delivery?.merge == nil)
            // The preceding format stored only the service's exact delivery
            // evidence, as the public view still does.
            if temporarilyOpen {
                try fixture.portfolio.database.write { db in
                    try db.execute(sql: "UPDATE selections SET body=? WHERE id=?",
                                   arguments: [legacy, selection.id.uuidString])
                }
                #expect(try fixture.selection == selection)
            }
            try fixture.refresh()
            #expect(try fixture.records.selections == original.selections)
            if temporarilyOpen {
                try source.updateIssue(number: 22)
                try fixture.refresh()
                try #require(!fixture.gate().verified)
                try source.updateIssue(number: 22, state: "closed")
            }
            try source.updatePull(merged: true, state: "closed", number: 8, merge: String(repeating: "b", count: 64))
            receipt = try fixture.submit(.refresh(Refresh(selection: fixture.selection.id)), id: request)
            #expect(receipt.message == DuskError.identity.rawValue)
            #expect(try !fixture.selection.ready && !fixture.gate().verified)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try !reopened.gate().verified)
        #expect(try reopened.portfolio.receipt(request) == receipt)
        try source.updatePull(merged: true, state: "closed", number: 8)
        try reopened.refresh()
        #expect(try reopened.gate().verified)
        #expect(try reopened.selection.observation.prerequisites.first?.evidence ==
                original.selections.first?.observation.prerequisites.first?.evidence)
        #expect(try reopened.records.uses == original.uses && reopened.records.intents == original.intents)
    }
}

extension RepositoryIdentity {
    @Test(arguments: [false, true])
    func aDirectAliasDoesNotReplaceReverseEvidence(_ confirmReverse: Bool) throws {
        let source = try RepositoryFixture()
        let fixture = try registeredReview(source)
        let issue = Candidate(item: "example/review#17", requirements: [])
        try fixture.select(issue)
        try fixture.submit(.admit(fixture.allowAdmission()))
        try fixture.submit(fixture.assignment())
        let before = try fixture.records
        let selected = try fixture.selection
        let links = try source.read("item17")
        try source.write("item17", """
            {"data":{"repository":{"issueOrPullRequest":{"__typename":"Issue","id":"I17","number":17,
            "closedByPullRequestsReferences":{"totalCount":0,"pageInfo":{"hasNextPage":false},"nodes":[]}}}}}
            """)
        let delayed = try fixture.prepare(.refresh(Refresh(selection: selected.id)))
        try #require(delayed.findings.unresolvedLinks[selected.id] != nil)
        try source.write("item17", links)
        if confirmReverse { try fixture.refresh() }
        try fixture.select(source.candidate)
        try #require(fixture.selection == selected)
        guard case .recorded(let receipt, let records) = try fixture.environment.persist(delayed.decide()) else {
            Issue.record("Missing reverse lookup disposition.")
            return
        }
        #expect(receipt.kind == .refused)
        #expect(try fixture.gate().verified == confirmReverse)
        #expect(try fixture.selection.ready == confirmReverse)
        #expect(records.uses == before.uses && records.intents == before.intents)
        #expect(try fixture.portfolio.lookup(delayed.instruction) == receipt)
    }

    @Test(arguments: [false, true], [false, true])
    func staleBlockerReadPreservesTheLatestFingerprint(_ laterEdit: Bool, _ interrupted: Bool) throws {
        let disk: Fixture
        let saved: Records
        let edit: Instruction
        let reply: Reply
        do {
            let fixture = try AdmissionFixture.scripted()
            try fixture.admit()
            try fixture.submit(fixture.assignment())
            disk = fixture.fixture
            let original = try fixture.selection
            let refresh = Change.refresh(Refresh(selection: original.id))
            var edited = fixture
            edited.repository = AdmissionFixture.stub(body: "Transient edit")
            let early = try laterEdit ? nil : edited.prepare(refresh)
            var reader = fixture
            let client = fixture.repository
            let key = "example/review#23"
            reader.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                var value = try client.observe(project, candidate, projects, &progress)
                var read = ObservationProgress(repository: value.target.repository, pullID: value.target.pullID,
                                               number: value.target.number)
                if let issue = value.issue { read.record(issue) }
                read.blockers = [key: "I23"]
                progress = read
                if interrupted { throw DuskError.observation }
                value.prerequisites.append(.pendingDelivery(key, issueID: "I23", reason: "Needs verification."))
                return value
            })
            let blocker = try reader.prepare(refresh)
            let transient = try early ?? edited.prepare(refresh)
            let sample = try #require(blocker.findings.issueReads.first)
            let change = try #require(transient.findings.issueReads.first)
            try #require(sample.issue == original.observation.issue && change.issue != sample.issue)
            try #require(change.order != sample.order)
            try #require((change.order > sample.order) == laterEdit)
            _ = try fixture.delegate([AdmissionFixture.item])
            let before = try fixture.records
            guard case .recorded(let first, let held) = try fixture.environment.persist(blocker.decide()) else {
                Issue.record("A newly observed blocker needs a durable hold.")
                return
            }
            try #require(first.kind == .refused && first.message == DuskError.stale.rawValue)
            try #require(held.selections.first?.observation.prerequisites.last?.issueID == "I23")
            try #require(held.tasks == before.tasks)
            guard case .recorded(let second, let current) = try fixture.environment.persist(transient.decide()) else {
                Issue.record("The transient edit needs a durable refusal.")
                return
            }
            edit = transient.instruction
            reply = second
            saved = current
            #expect(second.kind == .refused && second.message == DuskError.stale.rawValue)
            #expect(try fixture.selection.observation.issue == (laterEdit ? change.issue : sample.issue))
            #expect(try fixture.task.baseline?.pendingChanges == true)
            #expect(try !fixture.gate().verified)
            #expect(current.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
            #expect(current.intents == before.intents && current.uses == before.uses && current.grants == before.grants)
            #expect(try fixture.submit(refresh, id: blocker.instruction.request) == first)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.portfolio.lookup(edit) == reply)
        #expect(try reopened.records == saved)
        #expect(try !reopened.gate().verified)
    }

    private func admittedDelivery(_ source: RepositoryFixture) throws -> AdmissionFixture {
        let fixture = try registeredReview(source)
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        try fixture.select(Candidate(item: source.candidate.item, requirements: [proof]))
        try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
        try #require(fixture.submit(fixture.assignment()).kind == .committed)
        return fixture
    }

    @Test(arguments: ["merge", "object", "observed head", "missing pull", "open pull", "different base",
                      "requested head", "missing link", "agree"], [false, true])
    func sharedDeliveryInCompetingProofs(_ response: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let receipt: Reply
        let wrongInput = ["requested head", "open pull", "different base"].contains(response)
        let held = later && !["requested head", "missing link", "agree"].contains(response)
        do {
            let fixture = try admittedDelivery(source)
            disk = fixture.fixture
            try source.updateIssue(number: 23, state: "closed")
            try source.write("blockers", "[[\(source.read("issue23"))]]")
            try fixture.refresh()
            let pending = try fixture.selection
            let before = try fixture.records
            let old = try #require(pending.observation.prerequisites.first)
            try #require(old.verified && old.issueID == "I22" && old.delivery?.merge == source.head)
            try #require(pending.observation.prerequisites.last?.issueID == "I23" && !pending.ready)
            try #require(before.intents.count == 1)
            try #require(try !fixture.gate().verified)

            // Only the second PR8 read varies. The winner uses PR9 for I23.
            let other = String(repeating: "f", count: source.head.count)
            try source.updatePull(merged: true, state: "closed", number: 9,
                                  merge: String(repeating: "c", count: source.head.count))
            try source.updateLinks(number: 9)
            try source.write("links9", source.read("links9").replacingOccurrences(of: "I22", with: "I23")
                .replacingOccurrences(of: "\"number\":22", with: "\"number\":23"))
            try source.updateLinks(number: 8, count: response == "missing link" ? 1 : 2)
            let pull = try source.read("pull8")
            let second: String
            switch response {
            case "merge":
                second = pull.replacingOccurrences(of: "\"merge_commit_sha\":\"\(source.head)\"",
                                                   with: "\"merge_commit_sha\":\"\(other)\"")
            case "object": second = pull.replacingOccurrences(of: "PR8", with: "OTHER8")
            case "observed head":
                second = pull.replacingOccurrences(of: "\"topic\",\"sha\":\"\(source.head)\"",
                                                   with: "\"topic\",\"sha\":\"\(other)\"")
            case "missing pull": second = ""
            case "open pull":
                second = pull.replacingOccurrences(of: "\"closed\"", with: "\"open\"")
                    .replacingOccurrences(of: "\"merged\":true", with: "\"merged\":false")
            case "different base": second = pull.replacingOccurrences(of: "\"main\"", with: "\"other\"")
            default: second = pull
            }
            try source.write("issue23-pull8", second)
            func supply(_ delivery: String, head: String) throws -> Prepared {
                let proof = Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                                        delivery: delivery, head: head)
                return try fixture.prepare(.refresh(Refresh(selection: pending.id, revision: pending.revision,
                                                            requirements: [proof])))
            }
            let winner = "example/review#9"
            let first = try later ? supply(winner, head: source.head) : nil
            let delayed = try supply("https://github.com/example/review/pull/8",
                                     head: wrongInput ? other : source.head)
            let checked = try first ?? supply(winner, head: source.head)
            let result = try #require(checked.findings.observed.first)
            let progress = delayed.findings.observed.first?.progress ?? delayed.findings.interruptedIssues[pending.id]
            let shared = try #require(progress?.dependencies["example/review#23"])
            let time = try #require(shared.pullReadOrder)
            let confirmed = try #require(result.progress.dependencies["example/review#22"]?.pullReadOrder)
            try #require((time > confirmed) == later)
            try #require(progress?.dependencies["example/review#22"]?.merge == source.head)
            let alternate = try #require(result.value.prerequisites.last?.delivery)
            try #require(alternate.item == winner && alternate.merge != old.delivery?.merge)
            if wrongInput {
                try #require(shared.observedHead == source.head && shared.rejectedHead == other)
                try #require(shared.delivery?.id == old.delivery?.id && shared.linkReadOrder == nil)
                try #require((shared.merge != nil) == (response == "requested head"))
            }
            if response == "merge" {
                try #require(shared.merge == other && shared.delivery?.id == old.delivery?.id)
                try #require(delayed.decide().refusal == .identity)
            }
            if response == "missing pull" { try #require(shared.failedItem == old.delivery?.item) }
            if response == "missing link" { try #require(shared.linkReadOrder != nil && shared.rejectedHead != nil) }

            guard case .recorded(let ok, let stable) = try fixture.environment.persist(checked.decide()),
                  ok.kind == .committed else { throw DuskError.storage }
            let proven = stable.selections[0]
            try #require(proven.ready && proven.revision > pending.revision)
            try #require(try fixture.gate().verified)
            instruction = delayed.instruction
            guard case .recorded(let stale, let records) = try fixture.environment.persist(delayed.decide()) else {
                throw DuskError.storage
            }
            receipt = stale
            saved = records
            #expect(stale.kind == .refused && stale.message == DuskError.stale.rawValue && stale.reference == nil)
            #expect(records.selections[0].observation == proven.observation)
            #expect(records.selections[0].revision == proven.revision + (held ? 1 : 0))
            #expect(records.tasks == before.tasks && records.intents == before.intents)
            #expect(records.uses == before.uses && records.grants == before.grants)
            #expect(records.authorityRevision == before.authorityRevision)
            let view = try #require(Inspection(records, id: nil, time: fixture.time).reviews.first)
            #expect(view.technicallyReady == !held && view.authorized.verified == !held)
            #expect(try fixture.submit(instruction.change, id: instruction.request) == receipt)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try reopened.gate().verified == !held)
    }

    @Test(arguments: ["merge", "issue", "link"])
    func laterSharedPullOnlyConfirmsThePull(_ conflict: String) throws {
        let source = try RepositoryFixture()
        let fixture = try admittedDelivery(source)
        try source.updateIssue(number: 23, state: "closed")
        try source.write("blockers", "[[\(source.read("issue23"))]]")
        try source.updateLinks(number: 8, count: 2)
        try fixture.refresh()
        let pending = try fixture.selection
        let proof = Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        let supply = Change.refresh(Refresh(selection: pending.id, revision: pending.revision, requirements: [proof]))
        let key = "example/review#22"
        let first = try fixture.prepare(supply)
        let early = try #require(first.findings.observed.first?.progress.dependencies[key])
        if conflict == "merge" {
            try source.updatePull(merged: true, state: "closed", number: 8,
                                  merge: String(repeating: "f", count: source.head.count))
        } else if conflict == "issue" {
            try source.updateIssue(number: 22)
        } else {
            try source.updateLinks(number: 8, count: 0)
        }
        let delayed = try fixture.prepare(.refresh(Refresh(selection: pending.id)))
        let middle = try #require(delayed.findings.observed.first?.progress.dependencies[key])
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8, count: 2)

        // The winner completes its I22 reads before the disagreement, then checks
        // the same PR for I23. Retain the actual samples for each blocker.
        var supplier = fixture
        let client = fixture.repository
        supplier.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
            defer { progress?.dependencies[key] = early }
            return try client.observe(project, candidate, projects, &progress)
        })
        let winner = try supplier.prepare(supply)
        let last = try #require(winner.findings.observed.first?.progress.dependencies["example/review#23"])
        let start = try #require(early.linkReadOrder)
        let end = middle.linkReadOrder ?? middle.pullReadOrder ?? middle.readOrder
        try #require(start < middle.readOrder && end < last.readOrder)
        guard case .recorded(let ok, let current) = try fixture.environment.persist(winner.decide()),
              ok.kind == .committed else { throw DuskError.storage }
        try #require(try fixture.gate().verified)
        guard case .recorded(let stale, let saved) = try fixture.environment.persist(delayed.decide()) else {
            throw DuskError.storage
        }
        #expect(stale.kind == .refused && stale.message == DuskError.stale.rawValue)
        #expect(try fixture.gate().verified == (conflict == "merge"))
        #expect(saved.selections[0].observation == current.selections[0].observation)
        #expect(saved.tasks == current.tasks && saved.intents == current.intents && saved.uses == current.uses)
    }

    @Test(arguments: ["legacy", "explicit", "explicit pending", "legacy match", "explicit match"])
    func retainedMergeMustAgreeWithTheAcceptedDelivery(_ mode: String) throws {
        let source = try RepositoryFixture()
        let conflict = !mode.hasSuffix("match")
        let merge = conflict ? String(repeating: "f", count: source.head.count) : source.head
        let disk: Fixture
        let admitted: Records
        let selection: UUID
        do {
            let fixture = try admittedDelivery(source)
            disk = fixture.fixture
            admitted = try fixture.records
            var retained = try fixture.selection
            selection = retained.id
            try source.updatePull(merged: true, state: "closed", number: 8, merge: merge)
            // Only the saved selection changes. No refresh receipt supports a different merge.
            retained.observation = try source.observe(fixture.records.projects[0], candidate: retained.candidate)
            let proof = try #require(retained.observation.prerequisites.first)
            try #require(proof.verified && proof.delivery?.merge == merge)
            if mode == "explicit pending" {
                var pending = Check.pendingDelivery(proof.requirement, issueID: proof.issueID, reason: "Reopened")
                pending.delivery = proof.delivery
                retained.observation.prerequisites = [pending]
            }
            let encoder = JSONEncoder()
            let explicit = mode.hasPrefix("explicit")
            encoder.userInfo[Check.Delivery.storing] = explicit
            let bytes = try encoder.encode(retained)
            let prior = try JSONDecoder().decode(Selection.self, from: bytes)
            try #require(prior.observation.prerequisites.first?.delivery?.merge == (explicit ? merge : nil))
            try fixture.portfolio.database.write { db in
                try db.execute(sql: "UPDATE selections SET body=? WHERE id=?",
                               arguments: [bytes, selection.uuidString])
                try #require(db.changesCount == 1)
            }
            try #require(admitted.dispatch.attempts.isEmpty)
            print("Retained merge", mode, disk.root.lastPathComponent)
        }
        if conflict {
            try DispatchTransactions().requireIncompatible(disk.reference, file: disk.file, label: mode)
            return
        }
        let request = UUID()
        let command = Change.refresh(Refresh(selection: selection))
        let reply: Reply
        let saved: Records
        do {
            var reader = try AdmissionFixture(disk)
            reader.repository = try .using(source.tools)
            let loaded = try reader.selection
            #expect(loaded.observation.prerequisites.first?.delivery?.merge == source.head)
            #expect(loaded.ready)
            #expect(try reader.gate().verified)
            #expect(try reader.records.revision == admitted.revision)
            reply = try reader.submit(command, id: request)
            #expect(reply.kind == .committed)
            saved = try reader.records
            #expect(try reader.gate().verified)
            #expect(saved.tasks == admitted.tasks && saved.uses == admitted.uses && saved.intents == admitted.intents)
            #expect(try reader.submit(command, id: request) == reply)
            #expect(try reader.records == saved)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.receipt(request) == reply)
        #expect(try reopened.gate().verified)
        try source.updatePull(merged: true, state: "closed", number: 8,
                              merge: String(repeating: "f", count: source.head.count))
        let refused = try reopened.submit(command)
        #expect(refused.kind == .refused && refused.message == DuskError.identity.rawValue)
        #expect(try !reopened.gate().verified)
        #expect(try reopened.selection.observation.prerequisites.first?.delivery?.merge == source.head)
        try source.updatePull(merged: true, state: "closed", number: 8)
        try reopened.refresh()
        #expect(try reopened.gate().verified)
        let restored = try reopened.selection
        try reopened.refresh()
        #expect(try reopened.selection == restored)
        #expect(try reopened.records.tasks == admitted.tasks && reopened.records.intents == admitted.intents)
        #expect(try reopened.records.uses == admitted.uses && reopened.records.dispatch.attempts.isEmpty)
    }

    @Test(arguments: [false, true])
    func pendingLegacyDeliveryRemembersTheAcceptedMerge(_ changed: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let admitted: Records
        do {
            let fixture = try admittedDelivery(source)
            disk = fixture.fixture
            admitted = try fixture.records
            try #require(fixture.gate().verified)
            try source.updateIssue(number: 22)
            try fixture.refresh()
            let pending = try fixture.selection
            try #require(!pending.ready)
            try #require(!fixture.gate().verified)
            // The earlier writer used the wire encoder for selection rows.
            // The blocker reopened before the first read by the new service.
            let bytes = try Wire.encode(pending)
            let prior = try Wire.decode(Selection.self, from: bytes)
            let check = try #require(prior.observation.prerequisites.first)
            try #require(!check.verified && check.delivery?.head == source.head && check.delivery?.merge == nil)
            try fixture.portfolio.database.write { db in
                try db.execute(sql: "UPDATE selections SET body=? WHERE id=?",
                               arguments: [bytes, pending.id.uuidString])
            }
        }
        let saved: Records
        let request = UUID()
        let reply: Reply
        do {
            var reopened = try AdmissionFixture(disk)
            reopened.repository = try .using(source.tools)
            try #require(!reopened.gate().verified)
            try source.updateIssue(number: 22, state: "closed")
            if changed {
                try source.updatePull(merged: true, state: "closed", number: 8,
                                      merge: String(repeating: "f", count: source.head.count))
            }
            let command = try Change.refresh(Refresh(selection: reopened.selection.id))
            reply = try reopened.submit(command, id: request)
            saved = try reopened.records
            #expect(reply.kind == (changed ? .refused : .committed))
            if changed { #expect(reply.message == DuskError.identity.rawValue) }
            #expect(try reopened.gate().verified == !changed)
            #expect(saved.selections.first?.observation.prerequisites.first?.delivery?.merge == source.head)
            #expect(saved.tasks == admitted.tasks && saved.uses == admitted.uses && saved.intents == admitted.intents)
            #expect(try reopened.submit(command, id: request) == reply)
            #expect(try reopened.records == saved)
        }
        var recovered = try AdmissionFixture(disk)
        recovered.repository = try .using(source.tools)
        #expect(try recovered.records == saved)
        #expect(try recovered.portfolio.receipt(request) == reply)
        try source.updatePull(merged: true, state: "closed", number: 8)
        try recovered.refresh()
        #expect(try recovered.gate().verified)
        #expect(try recovered.records.tasks == admitted.tasks)
    }

    @Test func legacyPendingProofCannotBorrowAnUnrelatedAcceptance() throws {
        let source = try RepositoryFixture()
        let (fixture, _) = try reviewWithBlocker(source, prove: true)
        let task = try fixture.task
        try #require(task.prerequisites.isEmpty)
        try source.updateIssue(number: 22)
        try fixture.refresh()
        let pending = try fixture.selection
        try #require(!pending.ready)
        let legacy = try Wire.encode(pending)
        try fixture.portfolio.database.write { db in
            try db.execute(sql: "UPDATE selections SET body=? WHERE id=?",
                           arguments: [legacy, pending.id.uuidString])
        }
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8,
                              merge: String(repeating: "f", count: source.head.count))
        let reply = try fixture.submit(.refresh(Refresh(selection: pending.id)))
        #expect(reply.kind == .refused && reply.message == DuskError.identity.rawValue)
        #expect(try !fixture.gate().verified)
        #expect(try fixture.task == task)
    }

    @Test(arguments: ["merge", "missing link", "failed pull"], [false, true])
    func explicitIssueConflictCannotSettleALaterPullConflict(_ failure: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let receipt: Reply
        let instruction: Instruction
        let held = later && failure != "missing link"
        do {
            let fixture = try admittedDelivery(source)
            disk = fixture.fixture
            let before = try fixture.records
            let key = "example/review#22"
            let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
            let issue = try source.read("issue22")
            let other = issue.replacingOccurrences(of: "I22", with: "J22")
            @Sendable func conflictingResponse() throws {
                try source.write("issue22", other)
                switch failure {
                case "merge":
                    try source.updatePull(merged: true, state: "closed", number: 8,
                                          merge: String(repeating: "f", count: source.head.count))
                case "failed pull": try source.write("pull8", "")
                default: try source.updateLinks(number: 8, count: 0)
                }
            }
            @Sendable func recheck() throws -> Prepared {
                try source.write("issue22", issue)
                try source.updatePull(merged: true, state: "closed", number: 8)
                try source.updateLinks(number: 8)
                return try fixture.prepare(refresh)
            }

            // The observer samples the fetch, linked issue and dependency in that order.
            // Pause inside the dependency sample, after reading J22 but before querying PR8.
            let samples = OSAllocatedUnfairLock(initialState: [UInt64]())
            let middle = OSAllocatedUnfairLock(initialState: Result<Prepared, Error>?.none)
            try conflictingResponse()
            var reader = fixture
            reader.repository.sample = {
                let tick = DispatchTime.now().uptimeNanoseconds
                let position = samples.withLock { $0.append(tick); return $0.count }
                if later && position == 3 {
                    let result = Result {
                        let checked = try recheck()
                        try conflictingResponse()
                        return checked
                    }
                    middle.withLock { $0 = result }
                }
                return tick
            }
            let delayed = try reader.prepare(refresh)
            let checked: Prepared
            if later {
                let result = middle.withLock { $0 }
                checked = try #require(result).get()
            } else {
                checked = try recheck()
            }
            let confirmedVisit = try #require(checked.findings.observed.first)
            let success = try #require(confirmedVisit.progress.dependencies[key])
            let progress = try #require(delayed.findings.observed.first?.progress
                ?? delayed.findings.interruptedIssues[before.selections[0].id])
            let negative = try #require(progress.dependencies[key])
            try #require(negative.issueID == "J22" && negative.closed && success.issueID == "I22")
            let ticks = samples.withLock { $0 }
            try #require(ticks.count == 3)
            try #require(progress.issueReadOrder == ticks[1] && negative.readOrder == ticks[2])
            let listing = try #require(progress.listingReadOrder)
            try #require(ticks[0] < ticks[1] && ticks[1] < listing && listing < negative.readOrder)
            let linked = try #require(confirmedVisit.progress.issueReadOrder)
            let confirmedListing = try #require(confirmedVisit.progress.listingReadOrder)
            try #require(confirmedVisit.fetchStarted < linked && linked < confirmedListing)
            let pull = try #require(negative.pullReadOrder)
            let confirmed = try #require(success.pullReadOrder)
            try #require(confirmedListing < success.readOrder && success.readOrder < confirmed)
            try #require(negative.readOrder < pull && negative.readOrder < confirmedVisit.fetchStarted)
            if later {
                try #require(confirmed < pull)
            } else {
                try #require(pull < confirmedVisit.fetchStarted)
            }
            if failure == "merge" {
                try #require(negative.delivery == success.delivery && negative.merge != success.merge)
            } else if failure == "failed pull" {
                try #require(negative.failedItem == success.delivery?.item && delayed.findings.gap != nil)
                try #require(negative.rejectedHead == source.head && progress.blockers[key] == nil)
            } else {
                try #require(negative.linkReadOrder != nil && negative.merge == success.merge)
            }
            guard case .recorded(let ok, let stable) = try fixture.environment.persist(checked.decide()) else {
                Issue.record("Missing proof confirmation.")
                return
            }
            try #require(ok.kind == .committed && stable.selections == before.selections)
            instruction = delayed.instruction
            guard case .recorded(let stale, let records) = try fixture.environment.persist(delayed.decide()) else {
                Issue.record("Missing issue conflict receipt.")
                return
            }
            saved = records
            receipt = stale
            #expect(stale.kind == .refused && stale.message == DuskError.stale.rawValue)
            #expect(try fixture.gate().verified == !held)
            #expect(try fixture.selection.ready == !held)
            #expect(try fixture.selection.revision == before.selections[0].revision + (held ? 1 : 0))
            #expect(records.uses == before.uses && records.intents == before.intents && records.tasks == before.tasks)
            #expect(records.selections.first?.observation == before.selections.first?.observation)
            #expect(try fixture.submit(refresh, id: instruction.request) == receipt)
            #expect(try fixture.records == saved)
            try #require(records.dispatch.attempts.isEmpty)
            let evidence = try decision(fixture, at: records.revision)
            let body = try #require(evidence)
            let recorded = try JSONDecoder().decode(Evidence.self, from: body)
            let id = before.selections[0].id
            try #require(recorded.sourceRevision == before.revision)
            try #require(recorded.rechecked == (held ? [id] : []))
            print("Issue conflict", failure, later, disk.root.lastPathComponent,
                  ticks, listing, pull, confirmedVisit.fetchStarted, linked, confirmedListing, success.readOrder, confirmed)
            if failure == "failed pull" {
                let expected: [String: DuskError] = held ? [id.uuidString: .observation] : [:]
                try #require(recorded.holds == expected)
                if held {
                    let history = DispatchTransactions()
                    try history.checkVisit("missing failed pull hold", valid: false, alter: { db, _ in
                        try history.changeVisits(db, at: records.revision) { _, _, _, holds in
                            let removed = holds.removeValue(forKey: id.uuidString)
                            try #require(removed == .observation)
                        }
                    }, prepare: { $0 = fixture })
                }
            }
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try reopened.gate().verified == !held)
    }

    @Test(arguments: ["missing", "incomplete", "different object"], [false, true])
    func mergeAndClosingLinkHaveSeparateReadTimes(_ failure: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let receipt: Reply
        let instruction: Instruction
        let held = later && failure != "different object"
        do {
            let (fixture, _) = try reviewWithBlocker(source, prove: true)
            disk = fixture.fixture
            let before = try fixture.records
            let key = "example/review#22"
            let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
            func conflictingPull() throws {
                try source.updatePull(merged: true, state: "closed", number: 8,
                                      merge: String(repeating: "f", count: source.head.count))
                if failure == "different object" {
                    for file in ["pull8", "links8"] {
                        try source.write(file, source.read(file).replacingOccurrences(of: "PR8", with: "otherPR"))
                    }
                }
            }
            try conflictingPull()
            let first = try fixture.prepare(refresh)
            let early = try #require(first.findings.observed.first?.progress.dependencies[key])
            func recheck() throws -> Prepared {
                try source.updatePull(merged: true, state: "closed", number: 8)
                try source.updateLinks(number: 8)
                return try fixture.prepare(refresh)
            }
            let middle = try later ? recheck() : nil
            try source.updateLinks(number: 8, count: 0, incomplete: failure == "incomplete")
            try conflictingPull()
            var reader = fixture
            let client = fixture.repository
            // Keep the first PR response and vary when its backlink arrives.
            reader.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                defer {
                    progress?.dependencies[key]?.readOrder = early.readOrder
                    progress?.dependencies[key]?.pullReadOrder = early.pullReadOrder
                }
                return try client.observe(project, candidate, projects, &progress)
            })
            let delayed = try reader.prepare(refresh)
            let checked = try middle ?? recheck()
            let success = try #require(checked.findings.observed.first?.progress.dependencies[key])
            let details = delayed.findings.observed.first?.progress ?? delayed.findings.interruptedIssues[before.selections[0].id]
            let negative = try #require(details?.dependencies[key])
            try #require(negative.delivery == early.delivery && negative.merge == early.merge)
            try #require(negative.merge != success.merge)
            let earlyPull = try #require(negative.pullReadOrder)
            let confirmedPull = try #require(success.pullReadOrder)
            try #require(earlyPull < confirmedPull)
            if failure == "incomplete" {
                try #require(delayed.findings.gap == .observation)
            } else {
                let link = try #require(negative.linkReadOrder)
                let confirmedLink = try #require(success.linkReadOrder)
                try #require((link > confirmedLink) == later)
            }
            guard case .recorded(let reply, let current) = try fixture.environment.persist(checked.decide()) else {
                Issue.record("Missing recheck receipt.")
                return
            }
            try #require(reply.kind == .committed && current.selections == before.selections)
            instruction = delayed.instruction
            guard case .recorded(let stale, let records) = try fixture.environment.persist(delayed.decide()) else {
                Issue.record("Missing conflict receipt.")
                return
            }
            saved = records
            receipt = stale
            #expect(stale.kind == .refused && stale.message == DuskError.stale.rawValue)
            #expect(try fixture.gate().verified == !held)
            #expect(try fixture.selection.ready == !held)
            #expect(records.uses == before.uses && records.intents == before.intents)
            #expect(records.selections.first?.observation == before.selections.first?.observation)
            #expect(try fixture.submit(refresh, id: instruction.request) == stale)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try reopened.gate().verified == !held)
    }

    @Test(arguments: ["backlink", "object", "merge", "wrong base", "partial links"], [false, true])
    func overlappingProofChecksOrderEachFact(_ fact: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let (fixture, _) = try reviewWithBlocker(source, prove: true)
        let initial = try fixture.records
        try source.updateIssue(number: 22)
        try fixture.refresh()
        try #require(!fixture.gate().verified)
        try source.updateIssue(number: 22, state: "closed")
        let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
        let first = try fixture.prepare(refresh)
        let key = "example/review#22"
        let order = try #require(first.findings.observed.first?.progress.dependencies[key]?.readOrder)
        let repo = fixture.repository
        var split = fixture
        // Both clients see the same closed issue. The client that finishes last
        // had read that issue before the other client checked the delivery.
        split.repository = RepositoryClient(register: repo.register, observe: { project, candidate, projects, progress in
            defer { progress?.dependencies[key]?.readOrder = order }
            var value = try repo.observe(project, candidate, projects, &progress)
            if value.ready { value.prerequisites[0].proofReadOrder = order }
            return value
        })
        let earlier = try later ? fixture.prepare(refresh) : nil
        switch fact {
        case "wrong base":
            try source.updatePull(merged: true, state: "closed", number: 8, baseID: 101)
        case "partial links":
            try source.updateLinks(number: 8, incomplete: true)
        case "object":
            for file in ["pull8", "links8"] {
                try source.write(file, source.read(file).replacingOccurrences(of: "PR8", with: "otherPR"))
            }
        case "merge":
            try source.updatePull(merged: true, state: "closed", number: 8, merge: String(repeating: "f", count: 64))
        default:
            try source.updateLinks(number: 8, count: 0)
        }
        let delayed = try (later ? split : fixture).prepare(refresh)
        let evidence = delayed.findings.observed.first?.progress ?? delayed.findings.interruptedIssues[initial.selections[0].id]
        let negative = try #require(evidence?.dependencies[key])
        try #require(negative.closed)
        if fact == "wrong base" {
            try #require(delayed.findings.gap == .identity && negative.delivery == nil)
        } else {
            try #require(negative.delivery?.item == "example/review#8")
        }
        if fact == "partial links" { try #require(delayed.findings.gap == .observation) }
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let positive = try earlier ?? split.prepare(refresh)
        guard case .recorded(let committed, _) = try fixture.environment.persist(positive.decide()) else {
            Issue.record("Delivery was not applied.")
            return
        }
        try #require(committed.kind == .committed)
        try #require(fixture.gate().verified)
        let proven = try fixture.selection
        guard case .recorded(let refusal, let saved) = try fixture.environment.persist(delayed.decide()) else {
            Issue.record("Conflicting delivery needs a durable refusal.")
            return
        }
        #expect(refusal.kind == .refused)
        #expect(try fixture.gate().verified == !later)
        #expect(try fixture.selection.ready == !later)
        #expect(try fixture.selection.observation.prerequisites == proven.observation.prerequisites)
        if !later { #expect(try fixture.selection == proven) }
        #expect(initial.uses == saved.uses && initial.intents == saved.intents)
        #expect(try fixture.portfolio.lookup(delayed.instruction) == refusal)
        try fixture.refresh()
        #expect(try fixture.gate().verified)
    }
}

extension RepositoryIdentity {
    @Test(arguments: ["missing", "incomplete", "other object", "other head"], [false, true])
    func orderForwardLinkIndependentlyOfBranch(_ failure: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let receipt: Reply
        let hold = later && !failure.hasPrefix("other")
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            let pair = Candidate(item: "example/review#17", pullRequest: source.candidate.item, requirements: [])
            try fixture.select(pair)
            try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
            try #require(fixture.submit(fixture.assignment()).kind == .committed)
            let original = try fixture.records
            let selected = try fixture.selection
            let refresh = Change.refresh(Refresh(selection: selected.id))

            func disagree() throws {
                let head = failure == "other head" ? String(repeating: "9", count: source.head.count) : nil
                try source.updatePull(headOverride: head)
                try source.write("pull7", source.read("pull7").replacingOccurrences(of: "topic", with: "moved"))
                try source.updateLinks(count: 0, incomplete: failure == "incomplete", headOverride: head)
                if failure == "other object" {
                    for key in ["pull7", "links7"] {
                        try source.write(key, source.read(key).replacingOccurrences(of: "PR7", with: "otherPR"))
                    }
                }
            }
            func confirm() throws -> Prepared {
                try source.updatePull()
                try source.updateLinks()
                return try fixture.prepare(refresh)
            }

            // One reader starts with a conflicting REST branch. The other reader
            // confirms the target either before or after the first one's link query.
            try disagree()
            let first = try fixture.prepare(refresh)
            let pull = try #require(first.findings.interruptedIssues[selected.id]?.pullReadOrder)
            let middle = try later ? confirm() : nil
            try disagree()
            var reader = fixture
            let client = fixture.repository
            reader.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                defer { progress?.pullReadOrder = pull }
                return try client.observe(project, candidate, projects, &progress)
            })
            let delayed = try reader.prepare(refresh)
            let positive = try middle ?? confirm()
            let failed = try #require(delayed.findings.interruptedIssues[selected.id])
            let success = try #require(positive.findings.observed.first?.progress)
            try #require(failed.pull?.head.branch == "moved" && !failed.linkResolved)
            let okPull = try #require(success.pullReadOrder)
            let okLink = try #require(success.linkReadOrder)
            let missing = try #require(failed.linkReadOrder)
            try #require(pull < okPull && (missing > okLink) == later)
            guard case .recorded(let reply, let stable) = try fixture.environment.persist(positive.decide()) else {
                Issue.record("The target confirmation lost its receipt.")
                return
            }
            try #require(reply.kind == .committed && stable.selections == original.selections)
            instruction = delayed.instruction
            guard case .recorded(let refusal, let records) = try fixture.environment.persist(delayed.decide()) else {
                Issue.record("Missing link refusal.")
                return
            }
            saved = records
            receipt = refusal
            #expect(refusal.kind == .refused && refusal.message == DuskError.stale.rawValue)
            #expect(try fixture.gate().verified == !hold)
            #expect(try fixture.selection.ready == !hold)
            #expect(try fixture.selection.revision == selected.revision + (hold ? 1 : 0))
            #expect(records.uses == original.uses && records.intents == original.intents && records.tasks == original.tasks)
            #expect(try fixture.submit(refresh, id: instruction.request) == refusal)
            #expect(try fixture.records == saved)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try reopened.records == saved)
        #expect(try reopened.gate().verified == !hold)
        try source.updatePull()
        try source.updateLinks()
        try reopened.refresh()
        #expect(try reopened.gate().verified)
    }

    @Test(arguments: [false, true], [false, true])
    func unchangedSnapshotDoesNotInvalidateAnAssessment(_ returned: Bool, _ committed: Bool) throws {
        try checkReversion(returned, committed: committed, confirmAgain: false)
    }

    @Test(arguments: [false, true], [false, true])
    func reversionBeforeAnUnchangedConfirmation(_ returned: Bool, _ committed: Bool) throws {
        try checkReversion(returned, committed: committed, confirmAgain: true)
    }

    private func checkReversion(_ returned: Bool, committed: Bool, confirmAgain: Bool) throws {
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let reply: Reply
        do {
            var reader = try AdmissionFixture.scripted()
            try reader.admit()
            try reader.submit(reader.assignment())
            disk = reader.fixture
            let original = try reader.selection
            var edit = reader
            edit.repository = AdmissionFixture.stub(body: "Observed change")
            let writer = edit
            let client = reader.repository
            reader.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                func publishEdit() throws {
                    try writer.refresh()
                    if committed {
                        let relay = try writer.relay(.noImpact)
                        try writer.fixture.reference.retainTurn(relay.record)
                        try #require(writer.submit(.recordAssessment(relay)).kind == .committed)
                    }
                }
                if returned { try publishEdit() }
                let value = try client.observe(project, candidate, projects, &progress)
                progress = ObservationProgress(repository: project.repository.id)
                if let issue = value.issue { progress?.record(issue) }
                if !returned { try publishEdit() }
                return value
            })
            let delayed = try reader.prepare(.refresh(Refresh(selection: original.id)))
            if confirmAgain {
                // A later matching read controls the display. It does not assess an intervening edit.
                let stable = try writer.records
                try writer.refresh()
                let confirmed = try writer.records
                try #require(confirmed.tasks == stable.tasks && confirmed.selections == stable.selections)
            }
            let current = try writer.records
            let changed = try writer.selection
            let prior = try writer.task
            let sample = try #require(delayed.findings.issueReads.first)
            let order = try #require(prior.baseline?.issueReadOrder)
            try #require(sample.issue == original.observation.issue && sample.issue != changed.observation.issue)
            try #require(sample.order != order)
            try #require((sample.order > order) == returned)
            let prepared: Prepared?
            if committed {
                prepared = nil
            } else {
                let relay = try writer.relay(.noImpact)
                try disk.reference.retainTurn(relay.record)
                prepared = try writer.prepare(.recordAssessment(relay))
                try #require(prepared?.decide().assessment != nil)
            }
            instruction = delayed.instruction
            guard case .recorded(let refusal, let records) = try reader.environment.persist(delayed.decide()) else {
                Issue.record("Missing disposition for an overlapping refresh.")
                return
            }
            reply = refusal
            #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            let displayOriginal = returned && !confirmAgain
            #expect(try writer.selection.observation.issue == (displayOriginal ? sample.issue : changed.observation.issue))
            #expect(try writer.task.revision == prior.revision + (returned ? 1 : 0))
            #expect(try writer.task.baseline?.changes == (returned ? 2 : 1))
            #expect(try writer.gate().verified == (committed && !returned))
            if !returned { #expect(records.selections == current.selections && records.tasks == current.tasks) }
            #expect(records.grants == current.grants && records.uses == current.uses && records.intents == current.intents)
            #expect(try writer.portfolio.lookup(instruction) == reply)
            if let prepared {
                // Prepare again against current facts with the original request and assessment.
                let live = displayOriginal ? AdmissionFixture.stub() : writer.repository
                var assessor = writer
                assessor.repository = live
                let result = try assessor.submit(prepared.instruction.change, id: prepared.instruction.request)
                #expect(result.kind == (returned ? .refused : .committed))
            }
            saved = try writer.records
            #expect(try writer.gate().verified == !returned)
            guard case .recorded(let replay, let same) = try writer.environment.persist(delayed.decide()) else {
                Issue.record("Missing stale receipt on replay.")
                return
            }
            #expect(replay == reply && same == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == reply)
        #expect(try reopened.gate().verified == !returned)
    }

    @Test(arguments: [false, true], [false, true])
    func repeatedDependencyReadsOfOneReversion(_ newestFirst: Bool, _ interrupted: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        do {
            var reader = try registeredReview(source)
            disk = reader.fixture
            try reader.select(source.candidate)
            try reader.submit(.admit(reader.allowAdmission()))
            try reader.submit(reader.assignment())
            try source.updatePull(number: 8)
            try source.updateLinks(number: 8, count: 0)
            let dependency = Requirement(issue: "example/review#17", outcome: .mergedDelivery)
            try reader.select(Candidate(item: "https://github.com/example/review/pull/8", requirements: [dependency]))
            let other = try #require(reader.records.selections.last)
            try #require(other.target.number == 8)
            let request = Change.refresh(Refresh(selection: other.id))
            let writer = reader
            let client = reader.repository
            let commit = try source.read("commit")
            // Both dependency reads see A after B was assessed. They arrive at
            // the writer after another refresh has confirmed B again.
            reader.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                try source.updateIssue(body: "Transient dependency body")
                try writer.refresh()
                let relay = try writer.relay(.noImpact)
                try writer.fixture.reference.retainTurn(relay.record)
                try #require(writer.submit(.recordAssessment(relay)).kind == .committed)
                try source.updateIssue()
                if interrupted { try source.write("commit", "") }
                return try client.observe(project, candidate, projects, &progress)
            })
            let first = try reader.prepare(request)
            try #require(first.findings.gap == (interrupted ? .observation : nil))
            try source.write("commit", commit)
            let second = try writer.prepare(request)
            let old = try #require(first.findings.issueReads.first)
            let next = try #require(second.findings.issueReads.first)
            try #require(old.issue == next.issue && old.order < next.order)
            try source.updateIssue(body: "Transient dependency body")
            try writer.refresh()
            let before = try writer.records
            try #require(writer.gate().verified)
            try #require(before.selections[0].observation.issue != old.issue)
            for read in newestFirst ? [second, first] : [first, second] {
                guard case .recorded(let reply, let records) = try writer.environment.persist(read.decide()) else {
                    Issue.record("Missing overlapping dependency receipt.")
                    return
                }
                #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
                #expect(records.selections[0].observation.issue == before.selections[0].observation.issue)
                #expect(records.selections[0].revision == before.selections[0].revision + 1)
                #expect(records.tasks[0].revision == before.tasks[0].revision + 1)
                #expect(records.tasks[0].baseline?.changes == 2)
                #expect(records.uses == before.uses && records.intents == before.intents && records.grants == before.grants)
                #expect(try !writer.gate().verified)
                #expect(try writer.portfolio.lookup(read.instruction) == reply)
            }
            saved = try writer.records
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try !reopened.gate().verified)
    }

    @Test(arguments: [false, true])
    func failedDetailNeedsALaterIssueCheck(_ later: Bool) throws {
        let source = try RepositoryFixture()
        let (fixture, _) = try reviewWithBlocker(source, prove: true)
        let original = try fixture.records
        let key = "example/review#22"
        let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
        let first = try fixture.prepare(refresh)
        let early = try #require(first.findings.observed.first?.progress.dependencies[key]?.readOrder)
        try source.write("issue22", "")
        let delayed = try fixture.prepare(refresh)
        let repeated = try fixture.prepare(refresh)
        let problem = try #require(delayed.findings.interruptedIssues[fixture.selection.id])
        let failed = try #require(problem.failedDetails[key]?.order)
        try #require(problem.failedDetails[key]?.issueID == "I22")
        try #require(problem.dependencies[key] == nil && early < failed)

        // Keep the successful delivery PR and closing link after the failure.
        // Only the order of the issue detail changes.
        try source.updateIssue(number: 22, state: "closed")
        var other = fixture
        let client = fixture.repository
        other.repository = RepositoryClient(register: client.register, observe: { project, item, projects, progress in
            let result = try client.observe(project, item, projects, &progress)
            if !later { progress?.dependencies[key]?.readOrder = early }
            return result
        })
        let success = try other.prepare(refresh)
        let proof = try #require(success.findings.observed.first?.progress.dependencies[key])
        try #require((proof.readOrder > failed) == later)
        let pull = try #require(proof.pullReadOrder)
        try #require(pull > failed)
        guard case .recorded(let receipt, let stable) = try other.environment.persist(success.decide()) else {
            Issue.record("Missing confirmation.")
            return
        }
        try #require(receipt.kind == .committed && stable.selections == original.selections)
        for request in [delayed, repeated] {
            guard case .recorded(let refusal, let current) = try fixture.environment.persist(request.decide()) else {
                Issue.record("Missing detail refusal.")
                return
            }
            #expect(refusal.kind == .refused && refusal.message == DuskError.stale.rawValue)
            #expect(try fixture.gate().verified == later)
            #expect(try fixture.selection.revision == original.selections[0].revision + (later ? 0 : 1))
            #expect(current.uses == original.uses && current.tasks == original.tasks && current.intents == original.intents)
            #expect(try fixture.portfolio.lookup(request.instruction) == refusal)
        }
    }

    @Test(arguments: ["proof", "expired selection"], [false, true])
    func terminalRetryKeepsTheLastIssueRead(_ path: String, _ laterEdit: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let receipt: Reply
        do {
            let (fixture, supply) = try reviewWithBlocker(source, prove: false)
            disk = fixture.fixture
            let proof = Change.refresh(supply)
            let other: Change
            if path == "proof" {
                other = proof
            } else {
                let grant = try fixture.delegate([source.candidate], until: 101)
                other = try fixture.delegated(grant)
            }
            let refresh = Change.refresh(Refresh(selection: supply.selection))
            func transient() throws -> Prepared {
                try source.updateIssue(body: "Transient edit")
                return try fixture.prepare(refresh)
            }
            let first = try fixture.prepare(proof)
            let early = try laterEdit ? nil : transient()
            try source.updateIssue()
            let last = try fixture.prepare(other)
            let delayed = try early ?? transient()
            let original = try #require(first.findings.issueReads.first)
            let edit = try #require(delayed.findings.issueReads.first)
            let confirmation = try #require(last.findings.issueReads.first)
            try #require(original.issue == confirmation.issue && edit.issue != original.issue)
            try #require(original.order < edit.order && original.order < confirmation.order)
            try #require((edit.order > confirmation.order) == laterEdit)
            guard case .recorded(let ok, let current) = try fixture.environment.persist(first.decide()) else {
                Issue.record("Missing proof receipt.")
                return
            }
            try #require(ok.kind == .committed && current.selections[0].ready)
            try #require(current.selections[0].revision > first.current.selections[0].revision)
            try #require(current.authorityRevision == last.current.authorityRevision)
            var writer = fixture
            if path == "expired selection" { writer.time = 101 }
            instruction = last.instruction
            let rejected = try writer.prepare(other, id: instruction.request)
            let reason: DuskError = path == "proof" ? .stale : .authority
            try #require(rejected.findings.rejection == reason && rejected.findings.issueReads.isEmpty)
            switch try writer.environment.persist(last.decide()) {
            case .stale: receipt = try writer.submit(other, id: instruction.request)
            case .recorded(let result, _): receipt = result
            case .recovered:
                Issue.record("The refusal must include current facts.")
                return
            }
            #expect(receipt.kind == .refused && receipt.message == reason.rawValue)
            let refused = try writer.records
            #expect(refused.tasks == current.tasks && refused.selections == current.selections)
            #expect(try writer.gate().verified)
            guard case .recorded(let held, let records) = try writer.environment.persist(delayed.decide()) else {
                Issue.record("Missing delayed edit receipt.")
                return
            }
            saved = records
            #expect(held.kind == .refused && held.message == DuskError.stale.rawValue)
            #expect(records.selections[0].observation.issue == (laterEdit ? edit.issue : confirmation.issue))
            #expect(records.tasks[0].baseline?.changes == 1)
            #expect(records.authorityRevision == current.authorityRevision && records.grants == current.grants)
            #expect(records.uses == current.uses && records.intents == current.intents)
            #expect(try !writer.gate().verified)
            #expect(try writer.submit(other, id: instruction.request) == receipt)
            #expect(try writer.submit(refresh, id: delayed.instruction.request) == held)
            #expect(try writer.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try !reopened.gate().verified)
    }

    @Test(arguments: ["before load", "after load", "after receipt"], [false, true])
    func selectionExpiresBetweenAttempts(_ placement: String, _ laterEdit: Bool) throws {
        let disk: Fixture
        let saved: Records
        let receipt: Reply
        let instruction: Instruction
        do {
            // Advancing the grant clock must leave the order of the three reads intact.
            var fixture = try AdmissionFixture.scripted()
            disk = fixture.fixture
            try fixture.admit()
            try #require(fixture.submit(fixture.assignment()).kind == .committed)
            let grant = try fixture.delegate([AdmissionFixture.item], until: 101)
            let choice = try Choice(expected: fixture.expected, project: "review", grant: grant)
            let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: UUID())
            let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
            let effects = try fixture.environment
            let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
            let first = try fixture.prepare(refresh)
            var editor = fixture
            editor.repository = AdmissionFixture.stub(body: "Transient edit")
            let early = try laterEdit ? nil : editor.prepare(refresh)
            guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
            instruction = input.instruction
            let edit = try early ?? editor.prepare(refresh)
            let original = try #require(first.findings.issueReads.first)
            let sample = try #require(edit.findings.issueReads.first)
            let confirmation = try #require(input.findings.issueReads.first)
            try #require(original.issue == confirmation.issue && original.issue != sample.issue)
            try #require(original.order < sample.order && original.order < confirmation.order)
            try #require(sample.order != confirmation.order)
            try #require((sample.order > confirmation.order) == laterEdit)
            guard case .recorded(let ok, let current) = try effects.persist(first.decide()),
                  ok.kind == .committed else { throw DuskError.storage }
            let initial = job.decide(input)
            try #require(effects.now() == 100 && current.authorityRevision == input.current.authorityRevision)
            guard case .stale = try effects.persist(initial) else {
                Issue.record("A valid named grant must allow rediscovery.")
                return
            }
            try #require(try fixture.portfolio.lookup(instruction) == nil)
            try #require(try fixture.records == current)
            let retry = job.retrying(initial)
            fixture.time = 101
            let expired = try fixture.environment
            func commitEdit() throws -> Reply {
                guard case .recorded(let held, _) = try expired.persist(edit.decide()) else { throw DuskError.storage }
                #expect(held.kind == .refused && held.message == DuskError.stale.rawValue)
                return held
            }
            var other: Reply?
            if placement == "before load" { other = try commitEdit() }
            guard case .observed(let next) = try expired.prepare(retry) else { throw DuskError.storage }
            try #require(next.findings.rejection == .authority && next.findings.issueReads.isEmpty)
            if placement == "after load" { other = try commitEdit() }
            let proposal = retry.decide(next)
            var result = try expired.persist(proposal)
            if case .stale = result {
                let final = retry.retrying(proposal)
                guard case .observed(let last) = try expired.prepare(final) else { throw DuskError.storage }
                result = try expired.persist(final.decide(last))
            }
            guard case .recorded(let refused, _) = result else { throw DuskError.storage }
            receipt = refused
            #expect(refused.kind == .refused && refused.message == DuskError.authority.rawValue)
            #expect(refused.reference == nil && refused.requestID == instruction.request)
            if placement == "after receipt" { other = try commitEdit() }
            saved = try fixture.records
            #expect(saved.selections[0].observation.issue == (laterEdit ? sample.issue : confirmation.issue))
            #expect(saved.tasks[0].needsAssessment(saved.selections[0]))
            #expect(saved.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
            #expect(saved.authorityRevision == current.authorityRevision && saved.revision == current.revision + 2)
            #expect(saved.uses == current.uses && saved.grants == current.grants && saved.intents == current.intents)
            #expect(!saved.uses.contains { $0.grant == grant })
            #expect(try !fixture.gate().verified)
            guard case .reply(let replay) = try expired.prepare(retry) else { throw DuskError.storage }
            #expect(replay == receipt)
            #expect(try fixture.submit(refresh, id: edit.instruction.request) == other)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try !reopened.gate().verified)
    }

    @Test(arguments: ["missing", "complete", "later edit"])
    func retryKeepsEachIssueRead(_ path: String) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let instruction: Instruction
        let receipt: Reply
        let saved: Records
        do {
            let fixture = try registeredReview(source)
            disk = fixture.fixture
            try fixture.select(source.candidate)
            try #require(fixture.submit(.admit(fixture.allowAdmission())).kind == .committed)
            try #require(fixture.submit(fixture.assignment()).kind == .committed)
            try source.updateIssue(number: 22)
            try source.updatePull(number: 9)
            try source.updateLinks(number: 9)
            try source.updatePull(number: 8)
            try source.updateLinks(number: 8, count: 0)
            let other = Candidate(item: "https://github.com/example/review/pull/9", requirements: [])
            let dependency = Requirement(issue: "example/review#17", outcome: .mergedDelivery)
            let blocked = Candidate(item: "https://github.com/example/review/pull/8", requirements: [dependency])
            let grant = try fixture.delegate([other, blocked])
            let choice = try Choice(expected: fixture.expected, project: "review", grant: grant)
            let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: UUID())
            let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
            let effects = try fixture.environment
            let refreshID = try fixture.selection.id
            let refresh = Change.refresh(Refresh(selection: refreshID))
            let first = try fixture.prepare(refresh)
            func transient() throws -> Prepared {
                try source.updateIssue(body: "Transient edit")
                return try fixture.prepare(refresh)
            }
            let early = try path == "later edit" ? nil : transient()
            try source.updateIssue()
            guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
            instruction = input.instruction
            let edit = try early ?? transient()
            let sample = try #require(edit.findings.issueReads.first)
            let original = try #require(input.findings.issueReads.first { $0.issue.number == 17 })
            try #require((sample.order > original.order) == (path == "later edit"))
            let ready = job.decide(input)
            try #require(ready.selection?.target.number == 9 && ready.use?.grant == grant)
            guard case .recorded(let ok, let before) = try effects.persist(first.decide()),
                  ok.kind == .committed, case .stale = try effects.persist(ready) else { throw DuskError.storage }

            // PR9 still resolves I22. Only the PR8 lookup can confirm I17.
            let retry = job.retrying(ready)
            let success = path == "complete"
            if success { try source.updateIssue(body: "Current edit") }
            else { try source.write("pull8", "") }
            guard case .observed(let next) = try effects.prepare(retry) else { throw DuskError.storage }
            try #require(next.findings.issueReads.first?.issue.number == 22)
            let latest = next.findings.issueReads.first { $0.issue.number == 17 }
            try #require((latest != nil) == success && (next.findings.gap == nil) == success)
            guard case .recorded(let reply, let recorded) = try effects.persist(retry.decide(next)) else {
                throw DuskError.storage
            }
            receipt = reply
            if success {
                #expect(reply.kind == .committed && recorded.uses.filter { $0.grant == grant }.count == 1)
            } else {
                #expect(reply.kind == .refused && reply.message == next.findings.gap?.rawValue && reply.reference == nil)
                #expect(recorded.uses == before.uses && recorded.selections == before.selections)
                #expect(recorded.authorityRevision == before.authorityRevision)
            }
            guard case .recorded(let held, let records) = try effects.persist(edit.decide()) else {
                throw DuskError.storage
            }
            saved = records
            #expect(held.kind == .refused && held.message == DuskError.stale.rawValue)
            let expected = path == "later edit" ? sample.issue : latest?.issue ?? original.issue
            #expect(try records.selection(refreshID).observation.issue == expected)
            #expect(try !fixture.gate().verified)
            #expect(records.grants == before.grants && records.intents == before.intents && records.uses == recorded.uses)
            guard case .reply(let replay) = try effects.prepare(retry) else { throw DuskError.storage }
            #expect(replay == receipt)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
    }

    @Test(arguments: [false, true])
    func retryRetainsTheFreshHoldOnTheSameReview(_ alias: Bool) throws {
        var fixture = try AdmissionFixture.scripted()
        try fixture.admit()
        try #require(fixture.submit(fixture.assignment()).kind == .committed)
        let refresh = try Refresh(selection: fixture.selection.id)
        let choice = try Choice(expected: fixture.expected, project: "review", candidate: AdmissionFixture.item)
        let request = try OwnerRequest(command: alias ? .select : .refresh,
                                       input: alias ? Wire.encode(choice) : Wire.encode(refresh), requestID: UUID())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
        let effects = try fixture.environment
        let first = try fixture.prepare(.refresh(refresh))
        var editor = fixture
        editor.repository = AdmissionFixture.stub(body: "Temporary edit")
        let edit = try editor.prepare(.refresh(refresh))
        guard case .observed(let input) = try effects.prepare(job) else { throw DuskError.storage }
        let initial = job.decide(input)
        guard case .recorded(let ok, let original) = try effects.persist(first.decide()),
              ok.kind == .committed, case .stale = try effects.persist(initial),
              case .recorded(_, let changed) = try effects.persist(edit.decide()) else { throw DuskError.storage }
        try #require(changed.tasks[0].baseline?.changes == 1)
        try #require(changed.selections[0].observation.issue != original.selections[0].observation.issue)

        // The retry fails before it can replace the issue sample.
        fixture.time = 105
        fixture.repository = RepositoryClient(register: fixture.repository.register, observe: { _, _, _, _ in
            throw DuskError.observation
        })
        let retry = job.retrying(initial)
        guard case .observed(let fresh) = try fixture.environment.prepare(retry),
              case .recorded(let refused, let held) = try fixture.environment.persist(retry.decide(fresh))
        else { throw DuskError.storage }
        #expect(refused.kind == .refused && refused.message == DuskError.observation.rawValue)
        #expect(held.selections[0].gap == .observation && held.selections[0].revision == changed.selections[0].revision + 1)
        #expect(held.selections[0].observation.issue == original.selections[0].observation.issue)
        #expect(held.tasks[0].baseline?.changes == 2 && held.tasks[0].baseline?.lastChangeAt == input.time)
        #expect(held.uses == original.uses && held.intents == original.intents && held.grants == original.grants)
        #expect(try !fixture.gate().verified)
        #expect(try fixture.portfolio.lookup(input.instruction) == refused)
    }

    @Test func unchangedStaleRefreshCanStillRetry() throws {
        let fixture = try AdmissionFixture.scripted()
        try fixture.admit()
        try fixture.submit(fixture.assignment())
        let refresh = try Change.refresh(Refresh(selection: fixture.selection.id))
        let delayed = try fixture.prepare(refresh)
        _ = try fixture.delegate([AdmissionFixture.item])
        let before = try fixture.records
        guard case .stale = try fixture.environment.persist(delayed.decide()) else {
            Issue.record("An unchanged read consumed the ordinary retry.")
            return
        }
        #expect(try fixture.portfolio.lookup(delayed.instruction) == nil)
        #expect(try fixture.records == before)
        let retry = try fixture.submit(refresh, id: delayed.instruction.request)
        #expect(retry.kind == .committed)
        #expect(try fixture.records.selections == before.selections && fixture.records.tasks == before.tasks)
        #expect(try fixture.records.uses == before.uses && fixture.gate().verified)
    }

    @Test(arguments: ["missing issue", "wrong issue", "missing listing", "wrong listing", "other issue"], [false, true])
    func linkedIssueAndListingFinishAfterTheLink(_ failure: String, _ later: Bool) throws {
        let source = try RepositoryFixture()
        let disk: Fixture
        let saved: Records
        let instruction: Instruction
        let receipt: Reply
        let listing = failure.hasSuffix("listing")
        let other = failure == "other issue"
        let hold = later && !other
        do {
            var reader = try registeredReview(source)
            disk = reader.fixture
            try reader.select(Candidate(item: "example/review#17", pullRequest: source.candidate.item, requirements: []))
            try reader.submit(.admit(reader.allowAdmission()))
            try reader.submit(reader.assignment())
            try source.updateIssue(number: 22, state: "closed")
            let blocker = try source.read("issue22")
            try source.write("blockers", "[[\(blocker)]]")
            try reader.refresh()
            let pending = try reader.selection
            try #require(!pending.ready && pending.observation.prerequisites.first?.issueID == "I22")
            let refresh = Change.refresh(Refresh(selection: pending.id))
            let start = try reader.prepare(refresh)
            let original = try #require(start.findings.observed.first?.progress)
            let link = try #require(original.linkReadOrder)
            let detail = try #require(original.issueReadOrder)
            try source.updatePull(merged: true, state: "closed", number: 8)
            try source.updateLinks(number: 8)
            let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                    delivery: "example/review#8", head: source.head)
            let supplier = reader
            let client = reader.repository
            reader.repository = RepositoryClient(register: client.register, observe: { project, candidate, projects, progress in
                func supply() throws {
                    try source.updateLinks()
                    try source.updateIssue()
                    try source.write("blockers", "[[\(blocker)]]")
                    let delivery = Refresh(selection: pending.id, revision: pending.revision, requirements: [proof])
                    try #require(supplier.submit(.refresh(delivery)).kind == .committed)
                    try #require(supplier.gate().verified)
                }
                if later { try supply() }
                if other {
                    try source.write("links7", source.read("links7").replacingOccurrences(of: "I17", with: "other"))
                } else if listing {
                    let conflict = blocker.replacingOccurrences(of: "I22", with: "different")
                    try source.write("blockers", failure == "missing listing" ? "" : "[[\(blocker),\(conflict)]]")
                } else {
                    let invalid = try source.read("issue17").replacingOccurrences(of: "I17", with: "different")
                    try source.write("issue17", failure == "missing issue" ? "" : invalid)
                }
                let result = Result { try client.observe(project, candidate, projects, &progress) }
                // The REST PR and forward link finished first. Only the
                // requested issue detail or native listing finished later.
                progress?.pullReadOrder = original.pullReadOrder
                progress?.linkReadOrder = link
                if listing { progress?.issueReadOrder = detail }
                if !later { try supply() }
                return try result.get()
            })
            let delayed = try reader.prepare(refresh)
            let failed = try #require(delayed.findings.interruptedIssues[pending.id])
            try #require(delayed.findings.gap == (failure.hasPrefix("missing") ? .observation : .identity))
            try #require(failed.blockers.isEmpty && failed.linkReadOrder == link)
            try #require(listing ? failed.issue == pending.observation.issue : failed.issue == nil)
            let proven = try supplier.records
            try #require(proven.selections.first?.ready == true)
            let order = try #require(listing ? failed.listingReadOrder : failed.failedIssue?.order)
            let confirmations = try reader.portfolio.database.read { db in
                try Evidence.confirmations(in: db, since: delayed.current.revision)
            }
            let confirmed = try #require(confirmations[pending.id])
            let matching = try #require(listing ? confirmed.listing : confirmed.issue)
            try #require((order > matching) == later && link < matching)
            try #require(failed.listingFailed == listing)
            instruction = delayed.instruction
            guard case .recorded(let reply, let records) = try reader.environment.persist(delayed.decide()) else {
                Issue.record("Missing receipt for an interrupted read.")
                return
            }
            saved = records
            receipt = reply
            #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
            #expect(try reader.gate().verified == !hold)
            #expect(try reader.selection.ready == !hold)
            #expect(records.selections.first?.observation == proven.selections.first?.observation)
            #expect(records.tasks == proven.tasks && records.uses == proven.uses && records.intents == proven.intents)
            if !hold { #expect(records.selections == proven.selections) }
            guard case .recorded(let replay, let same) = try reader.environment.persist(delayed.decide()) else {
                Issue.record("The receipt was not replayed.")
                return
            }
            #expect(replay == reply && same == records)
        }
        var reopened = try AdmissionFixture(disk)
        reopened.repository = try .using(source.tools)
        #expect(try reopened.portfolio.lookup(instruction) == receipt)
        #expect(try reopened.records == saved)
        #expect(try reopened.gate().verified == !hold)
        try source.updateLinks()
        try source.updateIssue()
        try source.write("blockers", "[[]]")
        try reopened.refresh()
        #expect(try reopened.gate().verified)
        #expect(try reopened.records.uses == saved.uses && reopened.records.intents == saved.intents)
    }
}
