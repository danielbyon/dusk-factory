import CustomDump
import Darwin
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation
import GRDB
import Testing

@Suite struct ServiceFaults {
    @Test func unavailableAndDuplicateOwnersWithConcurrentClients() throws {
        let fixture = try RunningFixture()
        let commands = ["--json", "status"] + fixture.location
        let absent = try fixture.client(commands)
        #expect(absent.status == 1)
        #expect(String(decoding: absent.stderr, as: UTF8.self).contains(DuskError.unavailable.rawValue))
        let owner = try fixture.start()
        let original = try fixture.inspect()
        let malformed = OwnerRequest(command: .status, input: Data(), requestID: UUID())
        #expect(throws: DuskError.unavailable) { try OwnerChannel.perform(malformed, on: fixture.reference) }
        let oversized = OwnerRequest(command: .pause, input: Data(count: Wire.inputLimit + 1), requestID: UUID())
        #expect(throws: DuskError.invalidInput) { try OwnerChannel.perform(oversized, on: fixture.reference) }
        let clients = try (0..<4).map { _ in
            try ControlledProcess(Fixture.executable("dusk"), commands,
                                  directory: fixture.source.folder, environment: fixture.source.environment)
        }
        let loser = try fixture.launch(paused: true).wait(seconds: 4)
        #expect(loser.status == 1)
        #expect(String(decoding: loser.stderr, as: UTF8.self).contains(DuskError.busy.rawValue))
        for client in clients {
            let result = try client.wait()
            #expect(result.status == 0)
            #expect(try result.output()["revision"] as? Int == original.revision)
        }
        let after = try fixture.inspect()
        #expect(!after.paused && after.revision == original.revision)
        #expect(try owner.wait(stopping: true).status == 0)
        let successor = try fixture.start(paused: true)
        #expect(try fixture.inspect().paused)
        let paused = try successor.wait(stopping: true)
        let receipt = try JSONDecoder().decode(Reply.self, from: paused.stdout)
        let request = try #require(receipt.requestID)
        let recovered = try fixture.client(["service", "recover-launch"] + fixture.location + [request.uuidString])
        expectNoDifference(try JSONDecoder().decode(Reply.self, from: recovered.stdout), receipt)
        let again = try fixture.start()
        #expect(try fixture.inspect().paused)
        #expect(try again.wait(stopping: true).status == 0)
    }

    @Test func mismatchedLaunchAndCapabilityNeverWrite() throws {
        let fixture = try RunningFixture()
        let path = URL(fileURLWithPath: fixture.reference.directory).appendingPathComponent("portfolio.sqlite")
        let original = try Data(contentsOf: path)
        let wrong = try fixture.client([
            "service", "start", fixture.reference.directory, UUID().uuidString, "--paused",
        ])
        #expect(wrong.status == 1)
        #expect(String(decoding: wrong.stderr, as: UTF8.self).contains(DuskError.wrongHistory.rawValue))
        #expect(try Data(contentsOf: path) == original)
        let process = try fixture.start()
        let mistaken = try fixture.client(["pause", fixture.reference.directory, UUID().uuidString])
        #expect(mistaken.status == 1)
        #expect(try !fixture.inspect().paused)
        let key = fixture.reference.capability
        let keyBytes = try Data(contentsOf: URL(fileURLWithPath: key))
        try Data(repeating: 0, count: 32).write(to: URL(fileURLWithPath: key))
        let unauthenticated = try fixture.client(["--json", "pause"] + fixture.location)
        #expect(unauthenticated.status == 1)
        #expect(String(decoding: unauthenticated.stderr, as: UTF8.self).contains(DuskError.unauthorized.rawValue))
        try keyBytes.write(to: URL(fileURLWithPath: key))
        #expect(try !fixture.inspect().paused)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: key)
        #expect(try fixture.client(["status"] + fixture.location).status == 1)
        #expect(try process.wait(stopping: true).status == 0)
        let unsafe = try fixture.launch(paused: true).wait(seconds: 4)
        #expect(unsafe.status == 1)
        #expect(try Data(contentsOf: path) == original)
    }

    @Test func lostReplyAndRetryAfterPause() throws {
        let fixture = try RunningFixture()
        let process = try fixture.start()
        _ = try fixture.admit()
        let before = try fixture.inspect()
        let review = try #require(before.reviews.first)
        let scope = AssignmentScope(
            task: review.task.id, revision: review.task.revision, head: fixture.source.head,
            recipient: review.task.agreement.responsible, responsibility: .readOnlyReview,
            evidence: review.task.agreement.evidence)
        let permit = Permission(expected: before.expected, scope: scope,
                                validUntil: Int64(Date().timeIntervalSince1970) + 3600, useLimit: 1)
        let id = UUID()
        let request = try OwnerRequest(command: .authorizeAssignment, input: Wire.encode(permit), requestID: id)
        // Exercise the actual transport and discard the answer after sending. Recover by caller and ID.
        _ = try OwnerChannel.submit(request, on: fixture.reference)
        let accepted = try awaitReceipt(fixture, id: id)
        let committed = try fixture.inspect()
        #expect(committed.uses.count == before.uses.count + 1)
        #expect(committed.reviews.first?.intents.count == 1)
        #expect(try process.wait(stopping: true).status == 0)
        let restarted = try fixture.start()
        try fixture.send("pause")
        let paused = try fixture.inspect()
        let original = try OwnerChannel.perform(request, on: fixture.reference)
        expectNoDifference(original, accepted)
        let conflict = try OwnerChannel.perform(
            OwnerRequest(command: .pause, input: Data(), requestID: id), on: fixture.reference)
        #expect(conflict.kind == .refused)
        #expect(conflict.message == DuskError.conflict.rawValue)
        let after = try fixture.inspect()
        #expect(after.revision == paused.revision)
        expectNoDifference(after.uses, committed.uses)
        expectNoDifference(after.reviews.first?.intents, committed.reviews.first?.intents)
        #expect(try restarted.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }

    private func awaitReceipt(_ fixture: RunningFixture, id: UUID) throws -> Reply {
        let deadline = ContinuousClock.now + .seconds(5)
        var recovered: Reply?
        repeat {
            let query = try OwnerRequest(command: .receipt, input: Wire.encode(id))
            let result = try OwnerChannel.perform(query, on: fixture.reference)
            if result.kind == .committed { recovered = result; break }
            Thread.sleep(forTimeInterval: 0.02)
        } while ContinuousClock.now < deadline
        return try #require(recovered)
    }

    @Test func interruptedDelegationAndPendingSelectionAcrossRestarts() throws {
        let fixture = try RunningFixture()
        let first = try fixture.start()
        try fixture.send("project register", ["0", fixture.source.settingsFile.path])
        let validity = Int64(Date().timeIntervalSince1970) + 3600
        let scope = SelectionScope(project: "review", candidates: [fixture.source.candidate], exclusions: [])
        let grant = try fixture.change("authorize-selection", Permission(
            expected: fixture.inspect().expected, scope: scope, validUntil: validity, useLimit: 1))
        let permission = try #require(grant.reference.flatMap(UUID.init(uuidString:)))
        let choice = try Choice(expected: fixture.inspect().expected, project: "review", grant: permission)
        let id = UUID()
        let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: id)
        #expect(try first.wait(stopping: true).status == 0)

        // Inject a transaction interruption against the stopped portfolio. The hook is not
        // part of the wire protocol. A fresh process must see neither a choice nor a use.
        do {
            let portfolio = try Portfolio(fixture.reference)
            let tools = try fixture.source.tools
            let env = try withDependencies {
                $0.bind(portfolio, date: .constant(Date()), uuid: .incrementing)
                $0.repositoryClient = .using(tools)
            } operation: {
                try RequestEffects()
            }
            let job = Job(id: UUID(), caller: OwnerID.current, request: request, reply: { _ in })
            guard case .observed(let input) = try env.prepare(job) else {
                Issue.record("Unexpected receipt before selection")
                return
            }
            let proposal = input.decide()
            try #require(proposal.use?.grant == permission)
            let before = try portfolio.load()
            #expect(throws: DuskError.storage) {
                try portfolio.commit(proposal, now: env.now) { throw DuskError.storage }
            }
            expectNoDifference(try portfolio.load(), before)
            #expect(try portfolio.receipt(id) == nil)
        }

        let second = try fixture.start()
        let rolledBack = try fixture.inspect()
        #expect(rolledBack.pending.isEmpty && rolledBack.uses.isEmpty)
        _ = try OwnerChannel.submit(request, on: fixture.reference)
        let saved = try awaitReceipt(fixture, id: id)
        let chosen = try #require(saved.reference.flatMap(UUID.init(uuidString:)))
        #expect(try second.wait(stopping: true).status == 0)

        // A positive selection observation is not permission to ignore a later blocker.
        try fixture.source.updateIssue(number: 22, state: "closed")
        try fixture.source.write("blockers", "[[\(fixture.source.read("issue22"))]]")
        let third = try fixture.start()
        expectNoDifference(try OwnerChannel.perform(request, on: fixture.reference), saved)
        let waiting = try fixture.inspect()
        let unresolved = try #require(waiting.pending.first)
        #expect(waiting.managedCount == 0 && waiting.pending.count == 1)
        #expect(unresolved.reason.contains("Closure alone"))
        #expect(unresolved.selection.id == chosen)
        #expect(waiting.uses.map(\.grant) == [permission])
        #expect(waiting.uses.map(\.operation) == [chosen])

        func admission(_ view: Inspection) throws -> Admission {
            let selection = try #require(view.pending.first?.selection)
            let scope = AdmissionScope(selection: chosen, revision: selection.revision, head: fixture.source.head,
                                       agreement: AdmissionFixture.agreement)
            let decision = try fixture.change("authorize-admission", Permission(
                expected: view.expected, scope: scope, validUntil: validity, useLimit: 1))
            let grant = try #require(decision.reference.flatMap(UUID.init(uuidString:)))
            return try Admission(expected: fixture.inspect().expected, selection: chosen,
                                 revision: selection.revision, grant: grant)
        }
        let early = try admission(waiting)
        let refusal = try fixture.change("admit", early, accepted: false)
        #expect(refusal.message == DuskError.held.rawValue)
        #expect(try third.wait(stopping: true).status == 0)

        let fourth = try fixture.start()
        let retained = try fixture.inspect()
        expectNoDifference(retained.uses, waiting.uses)
        #expect(retained.managedCount == 0 && retained.pending.first?.selection.id == chosen)
        try fixture.source.updatePull(merged: true, state: "closed", number: 8)
        try fixture.source.updateLinks(number: 8)
        let outcome = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                  delivery: "example/review#8", head: fixture.source.head)
        var incorrect = outcome
        incorrect.head = String(repeating: "a", count: fixture.source.head.count)
        try fixture.change("refresh", Refresh(selection: chosen, revision: unresolved.selection.revision,
                                              requirements: [incorrect]))
        let awaitingProof = try #require(fixture.inspect().pending.first?.selection)
        #expect(!awaitingProof.ready && awaitingProof.revision > unresolved.selection.revision)
        let outdated = try admission(fixture.inspect())
        #expect(try fourth.wait(stopping: true).status == 0)

        let fifth = try fixture.start()
        let stable = try fixture.inspect()
        #expect(stable.pending.first?.selection == awaitingProof)
        #expect(stable.uses == waiting.uses)
        try fixture.change("refresh", Refresh(selection: chosen, revision: unresolved.selection.revision,
                                              requirements: [outcome]), accepted: false)
        var different = outcome
        different.delivery = "example/review#9"
        try fixture.change("refresh", Refresh(selection: chosen, revision: awaitingProof.revision,
                                              requirements: [different]), accepted: false)
        #expect(try fixture.inspect().pending.first?.selection == awaitingProof)
        try fixture.change("refresh", Refresh(selection: chosen, revision: awaitingProof.revision,
                                              requirements: [outcome]))
        let resolved = try #require(fixture.inspect().pending.first?.selection)
        #expect(resolved.ready && resolved.revision > awaitingProof.revision)
        #expect(try fixture.change("admit", outdated, accepted: false).message == DuskError.stale.rawValue)
        let stale = try fixture.change("admit", early, accepted: false)
        #expect(stale.message == DuskError.stale.rawValue)
        let eligible = try admission(fixture.inspect())
        try fixture.change("admit", eligible)
        let admitted = try fixture.inspect()
        #expect(admitted.managedCount == 1 && admitted.pending.isEmpty)
        #expect(admitted.uses.map(\.grant) == [permission, eligible.grant])
        #expect(admitted.reviews.first?.selection.id == chosen)
        #expect(admitted.reviews.first?.obligations.count == 1)
        #expect(admitted.reviews.first?.authorized.evidence == "Missing assignment grant.")
        #expect(admitted.reviews.first?.intents.isEmpty == true)
        let accepted = try #require(admitted.reviews.first?.task)
        try #require(accepted.prerequisites.first?.verified == true)
        try fixture.source.updateIssue(number: 22)
        try fixture.change("refresh", Refresh(selection: chosen))
        let reopened = try #require(fixture.inspect().reviews.first)
        #expect(!reopened.selection.ready && reopened.task == accepted)
        let replace = Refresh(selection: chosen, revision: reopened.selection.revision, requirements: [outcome])
        #expect(try fixture.change("refresh", replace, accepted: false).message == DuskError.stale.rawValue)
        try fixture.source.updateIssue(number: 22, state: "closed")
        try fixture.change("refresh", Refresh(selection: chosen))
        let restored = try #require(fixture.inspect().reviews.first)
        #expect(restored.selection.ready && restored.task == accepted)
        expectNoDifference(try fixture.receipt(id), saved)
        #expect(try fifth.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }

    @Test func aliasesCannotRemoveAPreviouslyObservedNativeBlocker() throws {
        let fixture = try RunningFixture()
        let source = fixture.source
        let service = try fixture.start()
        try fixture.send("project register", ["0", source.settingsFile.path])
        try source.updateIssue(number: 22, state: "closed")
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        let first = try Choice(expected: fixture.inspect().expected, project: "review", candidate: source.candidate)
        try fixture.change("select", first)
        let waiting = try #require(fixture.inspect().pending.first?.selection)
        try #require(!waiting.ready && waiting.candidate.requirements.isEmpty)
        try #require(waiting.observation.prerequisites.map(\.requirement) == ["example/review#22"])
        try source.write("blockers", "[[]]")
        let alias = Candidate(item: "https://github.com/example/review/issues/17", requirements: [])
        for item in [source.candidate, alias] {
            let again = try Choice(expected: fixture.inspect().expected, project: "review", candidate: item)
            let receipt = try fixture.change("select", again)
            #expect(receipt.reference == waiting.id.uuidString)
            #expect(try fixture.inspect().pending.first?.selection == waiting)
        }
        let scope = SelectionScope(project: "review", candidates: [alias], exclusions: [])
        let grant = try fixture.change("authorize-selection", Permission(
            expected: fixture.inspect().expected, scope: scope,
            validUntil: Int64(Date().timeIntervalSince1970) + 3600, useLimit: 1))
        let id = try #require(grant.reference.flatMap(UUID.init(uuidString:)))
        try fixture.change("select", Choice(expected: fixture.inspect().expected, project: "review", grant: id),
                           accepted: false)
        #expect(try fixture.inspect().pending.first?.selection == waiting)
        #expect(try service.wait(stopping: true).status == 0)
        let restarted = try fixture.start()
        let view = try fixture.inspect()
        #expect(view.pending.first?.selection == waiting)
        #expect(view.managedCount == 0 && view.pending.count == 1 && view.uses.isEmpty)
        #expect(try restarted.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }

    @Test func independentOutcomeCannotBeReplacedByDeliveryEvidence() throws {
        let fixture = try RunningFixture()
        let service = try fixture.start()
        let source = fixture.source
        try fixture.send("project register", ["0", source.settingsFile.path])
        try source.updateIssue(number: 22, state: "closed")
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        var candidate = source.candidate
        let report = Requirement(issue: "example/review#22", result: "Independent platform qualification report",
                                 delivery: "example/review#8", head: source.head)
        candidate.requirements = [report]
        let select = try Choice(expected: fixture.inspect().expected, project: "review", candidate: candidate)
        try fixture.change("select", select)
        let initial = try fixture.inspect()
        let waiting = try #require(initial.pending.first)
        #expect(waiting.reason.contains("Independent result unverified"))
        let selected = waiting.selection
        #expect(!selected.ready)
        #expect(selected.observation.prerequisites.first?.result == report.result)
        let scope = AdmissionScope(selection: selected.id, revision: selected.revision, head: source.head,
                                   agreement: AdmissionFixture.agreement)
        let permission = Permission(expected: initial.expected, scope: scope,
                                    validUntil: Int64(Date().timeIntervalSince1970) + 3600, useLimit: 1)
        let permit = try fixture.change("authorize-admission", permission)
        let grant = try #require(permit.reference.flatMap(UUID.init(uuidString:)))
        let decision = try Admission(expected: fixture.inspect().expected, selection: selected.id,
                                     revision: selected.revision, grant: grant)
        #expect(try fixture.change("admit", decision, accepted: false).message == DuskError.held.rawValue)
        #expect(try service.wait(stopping: true).status == 0)

        try source.write("blockers", "[[]]")
        let restarted = try fixture.start()
        let delivery = Requirement(issue: "https://github.com/example/review/issues/22", outcome: .mergedDelivery,
                                   delivery: report.delivery, head: report.head)
        try fixture.change("refresh", Refresh(selection: selected.id, revision: selected.revision,
                                              requirements: [delivery]), accepted: false)
        candidate.requirements = [delivery]
        try fixture.change("select", Choice(expected: fixture.inspect().expected, project: "review",
                                             candidate: candidate), accepted: false)
        try fixture.change("refresh", Refresh(selection: selected.id))
        try fixture.change("admit", decision, accepted: false)
        let held = try fixture.inspect()
        #expect(held.pending.first?.selection.candidate.requirements == [report])
        #expect(held.pending.first?.selection.ready == false)
        #expect(held.managedCount == 0 && held.reviews.isEmpty && held.uses.isEmpty)
        #expect(try restarted.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }

    @Test func issueEditSurvivesAFailedBlockerReadAndReturnToOriginal() throws {
        let fixture = try RunningFixture()
        let source = fixture.source
        let first = try fixture.start()
        _ = try fixture.admit()
        _ = try fixture.authorize(fixture.inspect())
        let before = try fixture.inspect()
        let original = try #require(before.reviews.first)
        try #require(original.authorized.verified)
        let refresh = Refresh(selection: original.selection.id)
        let title = "EditBeforeBlockerFailure"
        try source.updateIssue(title: title)
        let issue = try source.read("issue17")
        try source.write("issue17", issue.replacingOccurrences(of: "I17", with: "I-other"))
        let conflict = try fixture.change("refresh", refresh, accepted: false)
        #expect(conflict.message == DuskError.identity.rawValue)
        let untrusted = try #require(fixture.inspect().reviews.first)
        #expect(untrusted.task == original.task && untrusted.selection.observation == original.selection.observation)

        try source.write("issue17", issue)
        try source.write("blockers", "[]")
        let gap = try fixture.change("refresh", refresh, accepted: false)
        #expect(gap.message == DuskError.observation.rawValue)
        let interrupted = try #require(fixture.inspect().reviews.first)
        #expect(interrupted.selection.gap == .observation && !interrupted.authorized.verified)
        #expect(interrupted.selection.observation.issue?.digest == IssueDigest.fingerprint(
            title: title, body: "UniqueBodyProbe"))
        #expect(interrupted.task.baseline?.changes == 1)
        #expect(interrupted.selection.target == original.selection.target)
        #expect(interrupted.selection.observation.prerequisites == original.selection.observation.prerequisites)
        let obsolete = try Assessment(
            task: interrupted.task.id, revision: interrupted.task.revision,
            agreementRevision: interrupted.task.agreementRevision,
            issue: #require(interrupted.selection.observation.issue), author: interrupted.task.agreement.responsible,
            assessmentReference: "session-77/review/partial", assessedAt: Int64(Date().timeIntervalSince1970),
            finding: .noImpact, rationale: "Review scope unchanged.", affected: [.review])
        try fixture.reference.retainTurn(obsolete)
        #expect(try first.wait(stopping: true).status == 0)

        try source.updateIssue()
        try source.write("blockers", "[[]]")
        let second = try fixture.start()
        let after = try fixture.inspect()
        let current = try #require(after.reviews.first)
        #expect(current.selection.gap == nil && current.selection.observation == original.selection.observation)
        #expect(current.task.baseline?.changes == 2)
        #expect(current.task.agreement == original.task.agreement)
        #expect(current.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
        #expect(!current.authorized.verified)
        #expect(current.intents == original.intents && after.uses == before.uses)
        let receipt = try fixture.send("receipt", [#require(gap.requestID).uuidString], accepted: false)
        #expect(try JSONDecoder().decode(Reply.self, from: JSONSerialization.data(withJSONObject: receipt)) == gap)
        let stale = try fixture.change("record-assessment", obsolete, accepted: false)
        #expect(stale.message == DuskError.stale.rawValue)
        #expect(try fixture.inspect().reviews.first?.assessments.isEmpty == true)
        #expect(try second.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
        try checkNoIssueCopies(fixture, probes: [title, "UniqueTitleProbe", "UniqueBodyProbe"])
    }

    @Test func proveNewBlockerAfterAdmissionWithoutChangingTheAgreement() throws {
        let fixture = try RunningFixture()
        let source = fixture.source
        let first = try fixture.start()
        _ = try fixture.admit()
        _ = try fixture.authorize(fixture.inspect())
        let before = try fixture.inspect()
        let original = try #require(before.reviews.first)
        try #require(original.authorized.verified && original.task.prerequisites.isEmpty)
        try source.updateIssue(number: 22, state: "closed")
        let issue = try source.read("issue22")
        try source.write("blockers", "[[\(issue)]]")
        let id = original.selection.id
        try fixture.change("refresh", Refresh(selection: id))
        let held = try #require(fixture.inspect().reviews.first)
        try #require(!held.authorized.verified && held.selection.revision > original.selection.revision)
        #expect(held.selection.observation.prerequisites.first?.outcome == .mergedDelivery)
        #expect(held.selection.observation.prerequisites.first?.verified == false)
        try source.write("blockers", "[[]]")
        #expect(try first.wait(stopping: true).status == 0)

        let second = try fixture.start()
        let retained = try #require(fixture.inspect().reviews.first)
        #expect(retained.selection == held.selection && !retained.authorized.verified)
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        let proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        func submit(_ evidence: Requirement, revision: Int, accept: Bool = false) throws -> Reply {
            try fixture.change("refresh", Refresh(selection: id, revision: revision, requirements: [evidence]),
                               accepted: accept)
        }
        _ = try submit(proof, revision: original.selection.revision)
        let other = Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                                delivery: proof.delivery, head: proof.head)
        _ = try submit(other, revision: held.selection.revision)
        let independent = Requirement(issue: proof.issue, result: "Separate qualification")
        _ = try submit(independent, revision: held.selection.revision)
        #expect(try fixture.inspect().reviews.first?.selection == held.selection)

        // Even after the native listing disappears, a different issue at the same
        // repository and number cannot satisfy the outstanding obligation.
        let links = try source.read("links8")
        try source.write("issue22", issue.replacingOccurrences(of: "I22", with: "I-other"))
        try source.write("links8", links.replacingOccurrences(of: "I22", with: "I-other"))
        let mismatch = try submit(proof, revision: held.selection.revision)
        #expect(mismatch.message == DuskError.identity.rawValue)
        let conflicted = try #require(fixture.inspect().reviews.first)
        #expect(!conflicted.authorized.verified && conflicted.selection.candidate == original.selection.candidate)
        try source.write("issue22", issue)
        try source.write("links8", links)
        var wrong = proof
        wrong.head = String(repeating: "a", count: source.head.count)
        let wrongHead = try submit(wrong, revision: conflicted.selection.revision)
        #expect(wrongHead.message == DuskError.held.rawValue)
        let pending = try #require(fixture.inspect().reviews.first)
        #expect(!pending.authorized.verified && pending.selection.candidate == original.selection.candidate)
        try fixture.send("pause")
        let supplied = try submit(proof, revision: pending.selection.revision, accept: true)
        let resolved = try #require(fixture.inspect().reviews.first)
        #expect(resolved.selection.ready && !resolved.authorized.verified)
        #expect(resolved.selection.observation.prerequisites.first?.verified == true)
        #expect(resolved.selection.candidate == original.selection.candidate)
        try fixture.change("resume", fixture.inspect().expected)
        #expect(try fixture.inspect().reviews.first?.authorized.verified == true)
        #expect(try second.wait(stopping: true).status == 0)

        let third = try fixture.start()
        let after = try fixture.inspect()
        let reopened = try #require(after.reviews.first)
        #expect(reopened.authorized.verified && reopened.selection == resolved.selection)
        #expect(reopened.task == original.task && reopened.intents == original.intents)
        #expect(after.grants == before.grants && after.uses == before.uses)
        #expect(try fixture.receipt(#require(supplied.requestID)) == supplied)

        // Consistent new responses still cannot substitute a different PR object.
        let pull = try source.read("pull8")
        try source.write("pull8", pull.replacingOccurrences(of: "PR8", with: "PR-other"))
        try source.write("links8", links.replacingOccurrences(of: "PR8", with: "PR-other"))
        let replacement = try fixture.change("refresh", Refresh(selection: id), accepted: false)
        #expect(replacement.message == DuskError.identity.rawValue)
        #expect(try fixture.inspect().reviews.first?.authorized.verified == false)
        try source.write("pull8", pull)
        try source.write("links8", links)
        try fixture.change("refresh", Refresh(selection: id))
        #expect(try fixture.inspect().reviews.first?.authorized.verified == true)
        #expect(try third.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }

    @Test func attributedIssueAssessmentAndIntentSurviveRestart() throws {
        let fixture = try RunningFixture()
        let original = try fixture.start()
        _ = try fixture.admit()
        _ = try fixture.authorize(fixture.inspect())
        let before = try fixture.inspect()
        let review = try #require(before.reviews.first)
        let query = Refresh(selection: review.selection.id)
        try fixture.source.updateIssue(title: "ChangedTitleProbe")
        try fixture.change("refresh", query)
        let pending = try #require(fixture.inspect().reviews.first)
        #expect(!pending.authorized.verified)
        #expect(pending.task.baseline?.changes == 1)
        #expect(pending.task.agreement == review.task.agreement)
        #expect(try original.wait(stopping: true).status == 0)

        let restarted = try fixture.start()
        let active = try #require(fixture.inspect().reviews.first)
        #expect(!active.authorized.verified)
        #expect(active.task.baseline?.issue == review.task.baseline?.issue)
        func assessment(_ state: Inspection.Review, _ role: RoleBinding) throws -> Assessment {
            try Assessment(
                task: state.task.id, revision: state.task.revision,
                agreementRevision: state.task.agreementRevision,
                issue: #require(state.selection.observation.issue),
                author: role, assessmentReference: "session-77/review/\(state.task.revision)",
                assessedAt: Int64(Date().timeIntervalSince1970), finding: .noImpact,
                rationale: "No change to the missing-input criterion.", affected: [.review])
        }
        let unbound = RoleBinding(orchestrator: "unrelated", roleReference: "assignment/77")
        try fixture.change("record-assessment", assessment(active, unbound), accepted: false)
        try fixture.source.updateIssue(title: "ChangedTitleProbe", body: "ChangedBodyProbe")
        let role = review.task.agreement.responsible
        let obsolete = try assessment(active, role)
        let unsupported = try fixture.change("record-assessment", obsolete, accepted: false)
        #expect(unsupported.message == DuskError.held.rawValue)
        #expect(try fixture.inspect().reviews.first?.task == active.task)
        try fixture.reference.retainTurn(obsolete)
        let stale = try fixture.change("record-assessment", obsolete, accepted: false)
        #expect(stale.message == DuskError.stale.rawValue)
        let updated = try #require(fixture.inspect().reviews.first)
        #expect(updated.task.baseline?.changes == 2)
        #expect(updated.assessments.isEmpty)
        let current = try assessment(updated, role)
        let proof = try fixture.reference.retainTurn(current)
        let recorded = try fixture.change("record-assessment", current)
        let after = try fixture.inspect()
        #expect(after.reviews.first?.authorized.verified == true)
        expectNoDifference(after.reviews.first?.intents, review.intents)
        expectNoDifference(after.uses, before.uses)
        #expect(try restarted.wait(stopping: true).status == 0)

        let final = try fixture.start()
        let qualified = try #require(fixture.inspect().reviews.first)
        #expect(qualified.authorized.verified)
        #expect(qualified.assessments.count == 1)
        #expect(qualified.assessments.first?.record.author == role)
        #expect(qualified.assessments.first?.submittedBy == OwnerID.current)
        #expect(qualified.assessments.first?.sourceDigest.count == 64)
        #expect(qualified.assessments.first?.verification?.digest == proof)
        #expect(try fixture.receipt(#require(recorded.requestID)) == recorded)
        expectNoDifference(qualified.intents, review.intents)
        #expect(try final.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
        try checkNoIssueCopies(fixture, probes: [
            "UniqueTitleProbe", "UniqueBodyProbe", "ChangedTitleProbe", "ChangedBodyProbe",
        ])
    }

    private func checkNoIssueCopies(_ fixture: RunningFixture, probes: [String]) throws {
        let directory = URL(fileURLWithPath: fixture.reference.directory)
        var files = try FileManager.default.contentsOfDirectory(at: fixture.source.folder, includingPropertiesForKeys: nil)
            .filter { ["out", "err"].contains($0.pathExtension) }
        let storage = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("portfolio.sqlite") }
        try #require(storage.contains { $0.lastPathComponent == "portfolio.sqlite" })
        files.append(contentsOf: storage)
        for file in files {
            let bytes = try Data(contentsOf: file)
            for probe in probes {
                #expect(bytes.range(of: Data(probe.utf8)) == nil)
            }
        }
    }

    @Test func explicitMergedReviewKeepsTheOriginalHeadAndMergeEvidence() throws {
        let fixture = try RunningFixture()
        let merge = String(repeating: "c", count: fixture.source.head.count)
        try fixture.source.write("merge-" + merge, #"{"sha":"\#(merge)","tree":{"sha":"\#(fixture.source.tree)"}}"#)
        try fixture.source.updatePull(merged: true, state: "closed", merge: merge)
        try fixture.source.updateIssue(state: "closed")
        let process = try fixture.start()
        try fixture.send("project register", ["0", fixture.source.settingsFile.path])
        let choice = try Choice(expected: fixture.inspect().expected, project: "review",
                                candidate: Candidate(item: "example/review#7", requirements: []))
        try fixture.change("select", choice)
        let view = try fixture.inspect()
        let selection = try #require(view.pending.first?.selection)
        #expect(selection.target.state == .merged(commit: merge))
        #expect(selection.target.head.commit == fixture.source.head)
        #expect(selection.target.head.commit != merge)
        #expect(selection.grant == nil && view.uses.isEmpty && view.grants.isEmpty)
        try fixture.source.updatePull(state: "closed")
        try fixture.change("refresh", Refresh(selection: selection.id), accepted: false)
        let held = try #require(fixture.inspect().pending.first?.selection)
        #expect(held.gap == .identity)
        #expect(held.target == selection.target)
        #expect(try process.wait(stopping: true).status == 0)
        try fixture.checkNoWorker()
    }

    @Test func simultaneousIdenticalSubmissionsSpendOnce() async throws {
        let fixture = try RunningFixture()
        let service = try fixture.start()
        _ = try fixture.admit()
        let before = try fixture.inspect()
        let review = try #require(before.reviews.first)
        let scope = AssignmentScope(
            task: review.task.id, revision: review.task.revision, head: fixture.source.head,
            recipient: review.task.agreement.responsible, responsibility: .readOnlyReview,
            evidence: review.task.agreement.evidence)
        let grant = Permission(expected: before.expected, scope: scope,
                               validUntil: Int64(Date().timeIntervalSince1970) + 3600, useLimit: 1)
        let request = try OwnerRequest(command: .authorizeAssignment, input: Wire.encode(grant), requestID: UUID())
        let replies = try await withThrowingTaskGroup(of: Reply.self) { group in
            for _ in 0..<4 {
                group.addTask { try OwnerChannel.perform(request, on: fixture.reference) }
            }
            var collected: [Reply] = []
            for try await response in group { collected.append(response) }
            return collected
        }
        #expect(replies.count == 4)
        #expect(replies.allSatisfy { $0 == replies.first && $0.kind == .committed })
        let after = try fixture.inspect()
        #expect(after.uses.count == before.uses.count + 1)
        #expect(after.grants.count == before.grants.count + 1)
        #expect(after.reviews.first?.intents.count == 1)
        #expect(try service.wait(stopping: true).status == 0)
    }

    @Test func shortSocketBoundAndDifferentPortfolio() throws {
        let fixture = try Fixture()
        let length = 99 - fixture.root.path.utf8.count
        try #require(length > 0)
        let valid = fixture.root.path + String(repeating: "q", count: length)
        let invalid = valid + "x"
        try OwnerChannel.validate(PortfolioReference(directory: valid, history: UUID()))
        #expect(throws: DuskError.unsafePath) {
            try OwnerChannel.validate(PortfolioReference(directory: invalid, history: UUID()))
        }
        let result = try ControlledProcess(Fixture.executable("dusk"), ["service", "init", invalid],
                                           directory: fixture.root.deletingLastPathComponent()).wait()
        #expect(result.status == 1)
        #expect(!FileManager.default.fileExists(atPath: invalid))
    }
}

extension ServiceFaults {
    @Test(arguments: [false, true])
    func recoverDecisionAfterOutputFailure(_ json: Bool) throws {
        let fixture = try RunningFixture()
        let service = try fixture.start()
        let arguments = (json ? ["--json"] : []) + ["pause"] + fixture.location
        let result = try ControlledProcess(
            Fixture.executable("dusk"), arguments, directory: fixture.source.folder,
            environment: fixture.source.environment, rejectOutput: true).wait()
        let diagnostic = String(decoding: result.stderr, as: UTF8.self)
        let line = try #require(diagnostic.split(separator: "\n").first)
        let id = try #require(UUID(uuidString: String(line.dropFirst("Request ".count))))
        #expect(result.status == 1 && result.stdout.isEmpty)
        #expect(diagnostic.contains("dusk receipt"))
        #expect(!diagnostic.contains(DuskError.invalidInput.rawValue))
        let receipt = try fixture.receipt(id)
        #expect(receipt.kind == .committed && receipt.requestID == id)
        let view = try fixture.inspect()
        #expect(view.paused && view.revision == receipt.revision)
        #expect(try service.wait(stopping: true).status == 0)
    }

    @Test func recoverLaunchAfterOutputFailure() throws {
        let directory = try Fixture().root
        let tool = Fixture.executable("dusk")
        let cwd = directory.deletingLastPathComponent()
        var history: UUID?
        for phase in ["init", "start"] {
            var args = ["service", phase, directory.path]
            if let history { args += [history.uuidString, "--paused"] }
            let result = try ControlledProcess(tool, args, directory: cwd, rejectOutput: true).wait()
            let diagnostic = String(decoding: result.stderr, as: UTF8.self)
            let line = try #require(diagnostic.split(separator: "\n").first)
            let fields = line.components(separatedBy: " request ")
            try #require(fields.count == 2)
            let reference = try JSONDecoder().decode(PortfolioReference.self, from: Data(fields[0].utf8))
            let request = try #require(UUID(uuidString: fields[1]))
            if let history { #expect(reference.history == history) }
            history = reference.history
            #expect(result.status == 1 && result.stdout.isEmpty)
            #expect(diagnostic.contains("dusk service recover-launch"))
            #expect(!diagnostic.contains(DuskError.storage.rawValue))
            let recovery = ["service", "recover-launch", directory.path, reference.history.uuidString, fields[1]]
            let recovered = try ControlledProcess(tool, recovery, directory: cwd).wait()
            let reply = try JSONDecoder().decode(Reply.self, from: recovered.stdout)
            #expect(recovered.status == 0 && reply.kind == .committed && reply.requestID == request)
            let records = try Portfolio(reference).load()
            #expect(records.paused == (phase == "start") && records.revision == reply.revision)
        }
    }
}
