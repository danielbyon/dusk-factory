import DuskInterface
@testable import DuskService
import Foundation
import Testing

@Suite struct RepositoryIdentity {
    @Test(arguments: ["sha1", "sha256"])
    func verifiedOpenAndMergedHead(_ format: String) throws {
        let fixture = try RepositoryFixture(format: format)
        let project = try fixture.register()
        #expect(project.checkout.commit == fixture.head)
        #expect(project.checkout.tree == fixture.tree)
        #expect(project.checkout.root == fixture.checkout.path)
        #expect(project.routing == Routing(model: "custom", effort: "high", tier: "standard"))
        let observed = try fixture.observe(project)
        #expect(observed.target.state == .open)
        #expect(observed.target.number == 7)
        #expect(observed.target.head.tree == fixture.tree)
        #expect(observed.target.checkout == project.checkout)
        let alias = Candidate(item: "example/review#17", pullRequest: "example/review#7", requirements: [])
        #expect(try fixture.observe(project, candidate: alias) == observed)
        for form in ["example/review#7", "example/review#17", "https://github.com/example/review/issues/17"] {
            let choice = Candidate(item: form, requirements: [])
            #expect(try fixture.observe(project, candidate: choice) == observed)
        }
        try fixture.write("item17", fixture.read("item17").replacingOccurrences(of: "false", with: "true"))
        #expect(throws: DuskError.identity) {
            try fixture.observe(project, candidate: Candidate(item: "example/review#17", requirements: []))
        }
        try fixture.updatePull(state: "closed")
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        try fixture.updatePull(merged: true, state: "closed")
        try fixture.updateIssue(state: "closed")
        let closed = try fixture.observe(project)
        #expect(closed.target.state == .merged(commit: fixture.head))
        #expect(closed.target != observed.target)
        #expect(closed.target.head == observed.target.head)
    }

    @Test func unrelatedIssueMetadataDoesNotTriggerReassessment() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        let original = try fixture.observe(project)
        let response = try fixture.read("issue17")
        try fixture.write("issue17", response.replacingOccurrences(
            of: #""state":"open""#,
            with: #""comments":19,"updated_at":"2026-11-04T05:40:00Z","state":"open""#))
        #expect(try fixture.read("issue17") != response)
        #expect(try fixture.observe(project) == original)
    }

    @Test func verifyHeadRepositoryIndependentlyForAFork() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        try fixture.updatePull(headID: 42)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        try fixture.updatePull(headID: 42, headName: "fork/review")
        try fixture.write("fork", #"{"id":41,"full_name":"fork/review","default_branch":"main"}"#)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        try fixture.write("fork", #"{"id":42,"full_name":"fork/review","default_branch":"main"}"#)
        let observed = try fixture.observe(project)
        #expect(observed.target.head.repository == 42)
        #expect(observed.target.base.repository == 99)
    }

    @Test func incompleteOrContradictoryObservation() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        try fixture.updateLinks(count: 2)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        let explicit = Candidate(item: "example/review#17", pullRequest: "example/review#7", requirements: [])
        #expect(try fixture.observe(project, candidate: explicit).issue?.number == 17)
        try fixture.updateLinks(incomplete: true)
        #expect(throws: DuskError.observation) { try fixture.observe(project) }
        try fixture.updateLinks(errors: true)
        #expect(throws: DuskError.observation) { try fixture.observe(project) }
        try fixture.updateLinks()
        try fixture.write("issue17", #"{"node_id":"I17","number":17,"state":"open","title":"Missing body"}"#)
        #expect(throws: (any Error).self) { try fixture.observe(project) }
        try fixture.updateIssue()
        try fixture.updatePull(baseID: 100)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        try fixture.updatePull(headOverride: String(repeating: "f", count: 64))
        #expect(throws: DuskError.observation) { try fixture.observe(project) }
        try fixture.updatePull()
        try fixture.write("commit", #"{"sha":"\#(fixture.head)","tree":{"sha":"\#(fixture.head)"}}"#)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        try fixture.write("repository", #"{"id":99,"full_name":"example/review","default_branch":"renamed"}"#)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        try fixture.write("account", #"{"login":"other"}"#)
        #expect(throws: DuskError.identity) { try fixture.register() }
        #expect(try !fixture.read("reads").contains("unexpected"))
    }

    @Test func readTimeoutReapsOnlyTheFixtureTool() throws {
        let fixture = try RepositoryFixture()
        let tools = try fixture.tools
        try fixture.write("gh", """
            #!/bin/sh
            trap '' TERM
            printf '%s' "$$" > "$HOME/timed-out"
            exec /bin/sleep 8
            """, mode: 0o700)
        let start = ContinuousClock.now
        #expect(throws: DuskError.observation) { try tools.run(tools.gh, [], timeoutMilliseconds: 500) }
        let pid = try #require(Int32(fixture.read("timed-out")))
        #expect(ContinuousClock.now - start < .seconds(6))
        #expect(kill(pid, 0) == -1)
        #expect(errno == ESRCH)
    }

    @Test func dirtyRootIsRejected() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        try Data("unknown".utf8).write(to: fixture.checkout.appendingPathComponent("untracked"))
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
    }

    @Test func rejectFiltersOnOtherwiseCleanCheckout() throws {
        let fixture = try RepositoryFixture()
        _ = try fixture.register()
        let config = fixture.checkout.appendingPathComponent(".git/config")
        let prior = try String(contentsOf: config, encoding: .utf8)
        try (prior + "\n[filter \"danger\"]\nclean = /usr/bin/false\n").write(
            to: config, atomically: true, encoding: .utf8)
        #expect(throws: DuskError.identity) { try fixture.tools.checkout(root: fixture.checkout.path, repository: "example/review") }
        #expect(throws: DuskError.unsafePath) {
            try fixture.tools.checkout(root: fixture.checkout.path + "/../review", repository: "example/review")
        }
        #expect(throws: DuskError.invalidInput) {
            try GitHubItem("https://github.com/other/review/pull/7", repository: "example/review")
        }
    }

    @Test func settingsCannotComeFromAnEnclosingOrLinkedCheckout() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        let tools = try fixture.tools
        try tools.validateSettingsLocation(fixture.settingsFile.path, managed: [project.checkout])
        #expect(throws: DuskError.unsafePath) {
            try tools.validateSettingsLocation(fixture.folder.appendingPathComponent("account").path, managed: [])
        }
        #expect(throws: DuskError.unsafePath) {
            try tools.validateSettingsLocation(fixture.checkout.appendingPathComponent(".git/config").path,
                                               managed: [project.checkout])
        }
        // A second mapping with a physically separate root can still share this configuration clone.
        let linked = try tools.run(tools.git, [
            "-C", fixture.settingsFile.deletingLastPathComponent().path, "rev-parse",
            "--path-format=absolute", "--git-common-dir",
        ])
        let clone = Checkout(
            host: "Mac", root: "/unrelated", gitDirectory: "/unrelated/.git",
            commonDirectory: String(decoding: linked, as: UTF8.self).trimmingCharacters(in: .newlines),
            branch: "topic", origin: "example", commit: fixture.head, tree: fixture.tree)
        #expect(throws: DuskError.unsafePath) {
            try tools.validateSettingsLocation(fixture.settingsFile.path, managed: [clone])
        }
        let request = Registration(history: UUID(), revision: 1, path: fixture.settingsFile.path,
                                   settings: fixture.settings)
        // A previously registered clone still protects its siblings if the new document omits it.
        let reads = try fixture.read("reads")
        #expect(throws: DuskError.unsafePath) { try RepositoryClient.using(tools).register(request, [clone]) }
        #expect(try fixture.read("reads") == reads)
    }

    @Test(arguments: ["--assume-unchanged", "--skip-worktree", "dirty", "sparse"])
    func hiddenOrIncompleteWorktreesFailBothReads(_ mode: String) throws {
        let fixture = try RepositoryFixture(tracked: true)
        let tools = try fixture.tools
        func git(_ arguments: String...) throws -> String {
            let output = try tools.run(tools.git, ["-C", fixture.checkout.path] + arguments)
            return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .newlines)
        }
        try #require(git("ls-files", "-v") == "H tracked.txt")
        let project = try fixture.register()
        try #require(fixture.observe(project).ready)
        if mode == "sparse" {
            _ = try git("config", "core.sparseCheckout", "true")
        } else {
            if mode != "dirty" { _ = try git("update-index", mode, "--", "tracked.txt") }
            try Data("Different bytes".utf8).write(to: fixture.checkout.appendingPathComponent("tracked.txt"))
            let expected = try git("rev-parse", "HEAD:tracked.txt")
            try #require(git("hash-object", "--no-filters", "tracked.txt") != expected)
        }
        let status = try git("status", "--porcelain=v1", "--untracked-files=all")
        try #require(status.isEmpty == (mode != "dirty"))
        if mode.hasPrefix("--") {
            let expected = mode == "--assume-unchanged" ? "h tracked.txt" : "S tracked.txt"
            try #require(git("ls-files", "-v") == expected)
        }
        let paths = [".git/index", ".git/config", "tracked.txt"].map { fixture.checkout.appendingPathComponent($0) }
        let before = try paths.map { try Data(contentsOf: $0) }
        #expect(throws: DuskError.identity) { try fixture.register() }
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        let after = try paths.map { try Data(contentsOf: $0) }
        #expect(after == before)
    }

    @Test func matchingTreeCannotSubstituteForMatchingCommit() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        let other = String(repeating: "4", count: fixture.head.count)
        try #require(fixture.head != other)
        try fixture.updatePull(headOverride: other)
        try fixture.updateLinks(headOverride: other)
        try fixture.write("merge-" + other, #"{"sha":"\#(other)","tree":{"sha":"\#(fixture.tree)"}}"#)
        #expect(throws: DuskError.identity) { try fixture.observe(project) }
        #expect(try fixture.read("reads").contains("merge-" + other))
    }

    @Test func explicitDeliveryCanAcquireProofWithoutANativeBlocker() throws {
        let source = try RepositoryFixture()
        var fixture = try AdmissionFixture()
        fixture.repository = try RepositoryClient.using(source.tools)
        let registration = Registration(history: fixture.fixture.reference.history, revision: 0,
                                        path: source.settingsFile.path, settings: source.settings)
        try #require(fixture.submit(.register(registration)).kind == .committed)
        try source.updateIssue(number: 22)
        try source.updatePull(merged: true, state: "closed", number: 8)
        try source.updateLinks(number: 8)
        var candidate = source.candidate
        candidate.requirements = [Requirement(issue: "example/review#22", outcome: .mergedDelivery)]
        try fixture.select(candidate)
        let pending = try fixture.selection
        #expect(!pending.ready)
        #expect(pending.observation.prerequisites.first?.evidence.contains("open") == true)

        try source.updateIssue(number: 22, state: "closed")
        try fixture.refresh()
        let closed = try fixture.selection
        #expect(!closed.ready && closed.revision > pending.revision)
        let proof = Requirement(issue: "https://github.com/example/review/issues/22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: source.head)
        let unrelated = Requirement(issue: "example/review#23", outcome: .mergedDelivery,
                                    delivery: proof.delivery, head: proof.head)
        let changed = Refresh(selection: closed.id, revision: closed.revision, requirements: [unrelated])
        #expect(try fixture.submit(.refresh(changed)).message == DuskError.stale.rawValue)
        #expect(try fixture.selection == closed)
        let correction = Refresh(selection: closed.id, revision: closed.revision, requirements: [proof])
        #expect(try fixture.submit(.refresh(correction)).kind == .committed)
        let ready = try fixture.selection
        #expect(ready.id == pending.id && ready.ready)
        #expect(ready.candidate.requirements.first?.issue == "example/review#22")
        #expect(ready.candidate.requirements.first?.delivery == proof.delivery)
        #expect(try fixture.submit(.refresh(Refresh(selection: ready.id, revision: ready.revision,
                                                    requirements: [proof]))).kind == .refused)
        #expect(try fixture.records.uses.isEmpty)
    }

    @Test func explicitAndNativeRequirementsShareOneBound() throws {
        let source = try RepositoryFixture()
        let project = try source.register()
        try source.updateIssue(number: 22, state: "closed")
        try source.write("blockers", "[[\(source.read("issue22"))]]")
        var candidate = source.candidate
        candidate.requirements = (100..<131).map {
            Requirement(issue: "example/review#\($0)", result: "Independent evidence")
        }
        let accepted = try source.observe(project, candidate: candidate)
        #expect(accepted.prerequisites.count == 32)
        candidate.requirements.append(Requirement(issue: "example/review#132", result: "Another check"))
        #expect(throws: DuskError.observation) { try source.observe(project, candidate: candidate) }
        candidate.requirements.removeLast()
        candidate.requirements.append(Requirement(issue: "example/review#22", outcome: .mergedDelivery))
        #expect(try source.observe(project, candidate: candidate).prerequisites == accepted.prerequisites)
        candidate.requirements.append(Requirement(issue: "example/review#132", result: "Another check"))
        #expect(throws: DuskError.invalidInput) { try source.observe(project, candidate: candidate) }
    }

    @Test func reverseLinkMustIdentifyTheSamePullRequest() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        let alias = Candidate(item: "https://github.com/example/review/issues/17", requirements: [])
        try #require(fixture.observe(project, candidate: alias).target.pullID == "PR7")
        let original = try fixture.read("item17")
        let different = original.replacingOccurrences(of: "PR7", with: "PR-other")
        try #require(original != different)
        try fixture.write("item17", different)
        #expect(throws: DuskError.identity) { try fixture.observe(project, candidate: alias) }
        try fixture.write("item17", original.replacingOccurrences(of: "I17", with: "I-other"))
        #expect(throws: DuskError.identity) { try fixture.observe(project, candidate: alias) }
        try fixture.write("item7", fixture.read("item7").replacingOccurrences(of: "PR7", with: "PR-other"))
        #expect(throws: DuskError.identity) { try fixture.observe(project, candidate: AdmissionFixture.item) }
    }

    @Test func nativeBlockerMustMatchTheIssueBehindTheProof() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        try fixture.updateIssue(number: 22, state: "closed")
        try fixture.updatePull(merged: true, state: "closed", number: 8)
        try fixture.updateLinks(number: 8)
        let issue = try fixture.read("issue22")
        let different = issue.replacingOccurrences(of: "I22", with: "I-other")
        try #require(issue != different)
        var explicit = fixture.candidate
        explicit.requirements = [Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                             delivery: "example/review#8", head: fixture.head)]
        try fixture.write("blockers", "[[\(issue)]]")
        try #require(fixture.observe(project, candidate: explicit).ready)
        let pull = try fixture.read("pull8")
        let wrongBase = pull.replacingOccurrences(of: #""ref":"main""#, with: #""ref":"other""#)
        try #require(pull != wrongBase)
        try fixture.write("pull8", wrongBase)
        #expect(try !fixture.observe(project, candidate: explicit).ready)
        try fixture.write("pull8", pull)
        let original = try fixture.read("links8")
        let missing = original.replacingOccurrences(of: "PR8", with: "PR-other")
        try #require(original != missing)
        try fixture.write("links8", missing)
        #expect(throws: DuskError.observation) { try fixture.observe(project, candidate: explicit) }
        try fixture.write("links8", original)
        for listing in ["[[\(different)]]", "[[\(issue)],[\(different)]]"] {
            try fixture.write("blockers", listing)
            #expect(throws: DuskError.identity) { try fixture.observe(project) }
            #expect(throws: DuskError.identity) { try fixture.observe(project, candidate: explicit) }
        }
    }

    @Test(arguments: [false, true])
    func interruptedListingBindsAnExistingRequirement(_ delayed: Bool) throws {
        let source = try RepositoryFixture()
        var fixture = try AdmissionFixture()
        fixture.repository = try .using(source.tools)
        let registration = Registration(history: fixture.fixture.reference.history, revision: 0,
                                        path: source.settingsFile.path, settings: source.settings)
        try #require(fixture.submit(.register(registration)).kind == .committed)
        // The explicit dependency has no verified project mapping. Only the listing
        // identifies its issue, even if another repository uses the same number.
        let key = "example/dependency#22"
        var candidate = source.candidate
        candidate.requirements = [Requirement(issue: key, outcome: .mergedDelivery)]
        try fixture.select(candidate)
        let initial = try fixture.selection
        try #require(initial.observation.prerequisites.first?.issueID == nil && !initial.ready)
        try source.updateIssue(number: 22)
        let local = try source.read("issue22")
        let linked = local.replacingOccurrences(of: "example/review", with: "example/dependency")
            .replacingOccurrences(of: "I22", with: "I-dependency")
        try source.write("blockers", "[[\(linked),\(local)]]")
        try source.write("issue22", "")
        let request = Change.refresh(Refresh(selection: initial.id))
        let read = try fixture.prepare(request).decide()
        try #require(read.input.findings.gap == .observation)
        try #require(read.input.findings.interruptedIssues[initial.id]?.blockers[key] == "I-dependency")
        if delayed { _ = try fixture.delegate([source.candidate]) }
        guard case .recorded(let receipt, _) = try fixture.environment.persist(read) else {
            Issue.record("Lost the incomplete observation.")
            return
        }
        #expect(receipt.kind == .refused)
        try source.write("issue22", local)
        try source.write("blockers", "[[]]")
        try fixture.refresh()
        let retained = try fixture.selection
        #expect(!retained.ready && retained.observation.prerequisites.count == 2)
        #expect(retained.observation.prerequisites.first { $0.requirement == key }?.issueID == "I-dependency")
        let replaced = linked.replacingOccurrences(of: "I-dependency", with: "I-different")
        try source.write("blockers", "[[\(replaced)]]")
        #expect(try fixture.submit(request).message == DuskError.identity.rawValue)
        #expect(try fixture.selection.observation == retained.observation)
        #expect(try fixture.records.uses.isEmpty)
    }

    @Test func nativePrerequisiteRequiresDeliveryAndEvidence() throws {
        let fixture = try RepositoryFixture()
        let project = try fixture.register()
        try fixture.updateIssue(number: 22, state: "closed")
        try fixture.write("blockers", "[[],[\(fixture.read("issue22"))]]")
        let closed = try fixture.observe(project)
        #expect(!closed.ready)
        #expect(closed.prerequisites.count == 1)
        #expect(closed.prerequisites.first?.evidence.contains("Closure alone") == true)
        try fixture.updatePull(merged: true, state: "closed", number: 8)
        try fixture.updateLinks(number: 8)
        var proof = Requirement(issue: "example/review#22", outcome: .mergedDelivery,
                                delivery: "example/review#8", head: fixture.head)
        var candidate = fixture.candidate
        candidate.requirements = [proof]
        let verified = try fixture.observe(project, candidate: candidate)
        #expect(verified.ready)
        #expect(verified.prerequisites.first?.evidence.contains(fixture.head) == true)
        var conflicting = proof
        conflicting.result = "Independent report"
        candidate.requirements = [conflicting]
        #expect(throws: DuskError.invalidInput) { try fixture.observe(project, candidate: candidate) }
        var textOnly = proof
        textOnly.outcome = nil
        textOnly.result = verified.prerequisites.first?.result
        candidate.requirements = [textOnly]
        #expect(try !fixture.observe(project, candidate: candidate).ready)
        candidate.requirements = [proof]
        let links = try fixture.read("links8")
        for mismatch in [
            links.replacingOccurrences(of: "I22", with: "I23"),
            links.replacingOccurrences(of: #""number":22"#, with: #""number":23"#),
            links.replacingOccurrences(of: "example/review", with: "other/review"),
        ] {
            try #require(links != mismatch)
            try fixture.write("links8", mismatch)
            #expect(try !fixture.observe(project, candidate: candidate).ready)
        }
        try fixture.updateLinks(number: 8, incomplete: true)
        #expect(throws: DuskError.observation) { try fixture.observe(project, candidate: candidate) }
        try fixture.updateLinks(number: 8)
        proof.head = String(repeating: "a", count: 64)
        candidate.requirements = [proof]
        #expect(try !fixture.observe(project, candidate: candidate).ready)
        try fixture.write("blockers", "[]")
        #expect(throws: DuskError.observation) { try fixture.observe(project) }
    }
}
