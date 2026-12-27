import Clocks
import DuskInterface
import Foundation

struct GitHubItem: Hashable, Sendable {
    enum Kind: String { case issues, pull }
    let repository: String
    let number: Int
    let kind: Kind?

    init(_ input: String, repository required: String? = nil) throws {
        let digits: String
        if input.hasPrefix("https://github.com/") {
            let components = input.dropFirst("https://github.com/".count)
                .split(separator: "/", omittingEmptySubsequences: false)
            guard components.count == 4, let type = Kind(rawValue: String(components[2])) else {
                throw DuskError.invalidInput
            }
            repository = components[0] + "/" + components[1]
            digits = String(components[3])
            kind = type
        } else {
            let fields = input.split(separator: "#", omittingEmptySubsequences: false)
            guard fields.count == 2 else { throw DuskError.invalidInput }
            repository = String(fields[0])
            digits = String(fields[1])
            kind = nil
        }
        guard Self.validRepository(repository), required == nil || required == repository,
              let value = Int(digits), value > 0, String(value) == digits else { throw DuskError.invalidInput }
        number = value
    }

    var key: String { "\(repository)#\(number)" }

    static func validRepository(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && parts.allSatisfy { part in
            !part.isEmpty && part != ".." && part != "." && part.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0))
            }
        }
    }

    static func validate(_ candidate: Candidate, repository: String) throws {
        let primary = try Self(candidate.item, repository: repository)
        if let link = candidate.pullRequest {
            let pull = try Self(link, repository: repository)
            guard primary.kind != .pull, pull.kind != .issues, primary.number != pull.number else {
                throw DuskError.invalidInput
            }
        }
        guard candidate.requirements.count <= Requirement.limit else { throw DuskError.invalidInput }
        var seen: Set<String> = []
        for requirement in candidate.requirements {
            let item = try Self(requirement.issue)
            let validResult = requirement.outcome == nil
                ? requirement.result?.isMeaningful == true : requirement.result == nil
            guard item.kind != .pull, validResult, seen.insert(item.key).inserted,
                  (requirement.delivery == nil) == (requirement.head == nil)
            else { throw DuskError.invalidInput }
            if let delivery = requirement.delivery {
                guard try Self(delivery, repository: item.repository).kind != .issues,
                      requirement.head?.isObjectID == true else { throw DuskError.invalidInput }
            }
        }
    }
}

extension RepositoryClient {
    static func using(_ tools: ObservationTools) -> RepositoryClient {
        RepositoryClient(
            register: { try GitHub(tools: tools).register($0, prior: $1) },
            observe: { try GitHub(tools: tools).observe($0, candidate: $1, projects: $2, progress: &$3) })
    }

    static func live(clock: AnyClock<Duration>) -> RepositoryClient {
        @Sendable func github() throws -> GitHub {
            let tools = try ObservationTools(environment: ProcessInfo.processInfo.environment, clock: clock)
            return GitHub(tools: tools)
        }
        return RepositoryClient(
            register: { try github().register($0, prior: $1) },
            observe: { try github().observe($0, candidate: $1, projects: $2, progress: &$3) })
    }
}

// GitHub response types stay private. In particular, no Codable evidence model can retain the
// title or body of an issue. The observation boundary returns a fingerprint instead.
private struct GitHub {
    let tools: ObservationTools

    struct Account: Decodable { let login: String }
    struct Repo: Decodable { let id: Int64; let full_name: String; let default_branch: String }
    struct Commit: Decodable {
        struct Tree: Decodable { let sha: String }
        let sha: String
        let tree: Tree
    }
    struct Pull: Decodable {
        struct Side: Decodable {
            struct Identity: Decodable { let id: Int64; let full_name: String }
            let repo: Identity
            let ref: String
            let sha: String

            var reference: ObservationProgress.Reference { (repo.id, repo.full_name, ref, sha) }
        }
        let node_id: String
        let number: Int
        let state: String
        let created_at: String
        let base: Side
        let head: Side
        let merged: Bool
        let merge_commit_sha: String?
    }

    struct Issue: Decodable {
        enum Key: CodingKey { case node_id, number, state, title, body, pull_request, repository_url }
        let fingerprint: IssueDigest
        let state: String
        let repositoryURL: String

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            guard values.contains(.body), !values.contains(.pull_request) else { throw DuskError.identity }
            let title = try values.decode(String.self, forKey: .title)
            let body = try values.decodeIfPresent(String.self, forKey: .body)
            fingerprint = IssueDigest(
                id: try values.decode(String.self, forKey: .node_id),
                number: try values.decode(Int.self, forKey: .number),
                digest: IssueDigest.fingerprint(title: title, body: body))
            state = try values.decode(String.self, forKey: .state)
            repositoryURL = try values.decode(String.self, forKey: .repository_url)
        }
    }

    struct LinkResult: Decodable {
        struct Marker: Decodable {}
        struct Response: Decodable {
            struct Source: Decodable { let pullRequest: LinkSource }
            let repository: Source
        }
        struct LinkSource: Decodable {
            struct Connection: Decodable {
                struct Page: Decodable { let hasNextPage: Bool }
                let pageInfo: Page
                let totalCount: Int
                let nodes: [Link]
            }
            let id: String
            let number: Int
            let headRefOid: String
            let baseRefOid: String
            let closingIssuesReferences: Connection
        }
        struct Link: Decodable {
            struct Source: Decodable { let nameWithOwner: String }
            let id: String
            let number: Int
            let repository: Source
        }
        let data: Response
        let errors: [Marker]?
    }

    func query<T: Decodable>(_ arguments: [String]) throws -> T {
        let data = try tools.run(tools.gh, ["api", "--hostname", "github.com"] + arguments)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func verify(_ name: String, account: String) throws -> Repository {
        guard GitHubItem.validRepository(name), account.isMeaningful,
              try (query(["user"]) as Account).login == account else { throw DuskError.identity }
        let repository: Repo = try query(["repos/" + name])
        guard repository.id > 0, repository.full_name == name, repository.default_branch.isMeaningful else {
            throw DuskError.identity
        }
        return Repository(id: repository.id, name: name, defaultBranch: repository.default_branch)
    }

    func verifyBranch(_ branch: String, repository: Repository) throws {
        struct Branch: Decodable { let name: String }
        guard branch.isMeaningful,
              let encoded = branch.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              try (query(["repos/\(repository.name)/branches/\(encoded)"]) as Branch).name == branch
        else { throw DuskError.identity }
    }

    func register(_ input: Registration, prior: [Checkout]) throws -> [Project] {
        let settings = input.settings
        guard settings.format == 1, settings.account.isMeaningful, (1...32).contains(settings.projects.count),
              input.path.hasPrefix("/"), !input.path.utf8.contains(0),
              FileIdentity.canonical(input.path)
        else { throw DuskError.invalidInput }
        // An edited document cannot opt out of the previously committed boundaries by
        // dropping a project. Verify both sets of roots before contacting GitHub.
        let mappings = try settings.projects.map { entry in
            try tools.checkout(root: entry.checkout, repository: entry.repository)
        }
        try tools.validateSettingsLocation(input.path, managed: prior + mappings)
        let source = try FileIdentity.document(input.path)
        guard source.count <= Wire.inputLimit,
              try Wire.decode(Settings.self, from: source) == settings else { throw DuskError.stale }
        return try zip(settings.projects, mappings).map { entry, mapping in
            let account = entry.account ?? settings.account
            let routing = Routing.resolve(entry.orchestrator, entry.defaults, settings.orchestrator, settings.defaults)
            guard entry.id.isMeaningful,
                  [routing.model, routing.effort, routing.tier].compactMap({ $0 }).allSatisfy(\.isMeaningful)
            else { throw DuskError.invalidInput }
            let repository = try verify(entry.repository, account: account)
            let primary = entry.primaryBranch ?? repository.defaultBranch
            try verifyBranch(primary, repository: repository)
            return Project(id: entry.id, repository: repository, primaryBranch: primary,
                           account: account, checkout: mapping, routing: routing)
        }
    }

    struct Resolved {
        let number: Int
        var pullID: String?
        var issue: Int?
        var issueID: String?
    }

    /// Resolve a bare repository number without interpreting a failed PR lookup as an issue.
    /// A unique reverse link is only a candidate until the PR independently points back.
    func resolve(
        _ item: GitHubItem, progress: inout ObservationProgress
    ) throws -> Resolved {
        if item.kind == .pull { return Resolved(number: item.number) }
        struct Result: Decodable {
            struct Response: Decodable {
                struct Repo: Decodable { let issueOrPullRequest: Item }
                let repository: Repo
            }
            struct Item: Decodable {
                let __typename: String
                let id: String
                let number: Int
                let closedByPullRequestsReferences: LinkResult.LinkSource.Connection?
            }
            let data: Response
            let errors: [LinkResult.Marker]?
        }
        let document = """
            query($owner:String!, $name:String!, $number:Int!) {
              repository(owner:$owner,name:$name) {
                issueOrPullRequest(number:$number) {
                  __typename
                  ... on PullRequest { id number }
                  ... on Issue {
                    id number
                    closedByPullRequestsReferences(first:100,includeClosedPrs:true) {
                      totalCount pageInfo { hasNextPage } nodes { id number repository { nameWithOwner } }
                    }
                  }
                }
              }
            }
            """
        // Before resolving a bare number, we know which object was requested.
        // A failed lookup cannot establish its kind or supply a replacement ID.
        if item.kind == nil { progress.barePull = (item.number, nil) }
        progress.reverseIssue = (nil, item.number)
        defer { progress.reverseReadOrder = DispatchTime.now().uptimeNanoseconds }
        let response: Result = try graph(document, repository: item.repository, number: item.number)
        let object = response.data.repository.issueOrPullRequest
        guard response.errors == nil, object.number == item.number else { throw DuskError.observation }
        guard object.id.isMeaningful else { throw DuskError.identity }
        if object.__typename == "PullRequest", item.kind != .issues {
            progress.barePull = (item.number, object.id)
            return Resolved(number: item.number, pullID: object.id)
        }
        guard object.__typename == "Issue" else { throw DuskError.identity }
        progress.reverseIssue = (object.id, object.number)
        guard let links = object.closedByPullRequestsReferences,
              !links.pageInfo.hasNextPage, links.totalCount == links.nodes.count else { throw DuskError.identity }
        guard links.nodes.count == 1, let linked = links.nodes.first, linked.id.isMeaningful,
              linked.repository.nameWithOwner == item.repository, linked.number > 0
        else { throw DuskError.identity }
        progress.resolvedPull = (linked.id, linked.number)
        return Resolved(number: linked.number, pullID: linked.id, issue: item.number, issueID: object.id)
    }

    func graph<T: Decodable>(_ queryText: String, repository: String, number: Int) throws -> T {
        let parts = repository.split(separator: "/")
        guard parts.count == 2 else { throw DuskError.identity }
        return try query([
            "graphql", "-f", "query=" + queryText, "-f", "owner=\(parts[0])", "-f", "name=\(parts[1])",
            "-F", "number=\(number)",
        ])
    }

    func observe(
        _ project: Project, candidate: Candidate, projects: [Project], progress: inout ObservationProgress?
    ) throws -> ReviewObservation {
        let repo = project.repository
        try GitHubItem.validate(candidate, repository: repo.name)
        var read = ObservationProgress(repository: repo.id, pullID: nil, number: nil)
        defer { progress = read }
        do {
            defer { read.repositoryReadOrder = DispatchTime.now().uptimeNanoseconds }
            guard try verify(repo.name, account: project.account) == repo else { throw DuskError.identity }
        } catch {
            read.mappingFailure = .repository
            throw error
        }
        do {
            defer { read.branchReadOrder = DispatchTime.now().uptimeNanoseconds }
            try verifyBranch(project.primaryBranch, repository: repo)
        } catch {
            read.mappingFailure = .branch
            throw error
        }
        let item = try GitHubItem(candidate.item, repository: repo.name)
        let selected: Resolved
        if let explicit = candidate.pullRequest {
            selected = try Resolved(number: GitHubItem(explicit, repository: repo.name).number, issue: item.number)
        } else {
            selected = try resolve(item, progress: &read)
        }
        // The request identifies the PR we tried to read. A failed response
        // can hold that PR, but it cannot establish an object ID.
        read.number = selected.number
        let pull: Pull
        do {
            defer { read.pullReadOrder = DispatchTime.now().uptimeNanoseconds }
            pull = try query(["repos/\(repo.name)/pulls/\(selected.number)"])
        }
        guard pull.number == selected.number, pull.node_id.isMeaningful,
              pull.base.repo.id == repo.id, pull.base.repo.full_name == repo.name else { throw DuskError.identity }
        read.pullID = pull.node_id
        guard selected.pullID == nil || selected.pullID == pull.node_id,
              ISO8601DateFormatter().date(from: pull.created_at) != nil else { throw DuskError.identity }
        if pull.head.repo.full_name == repo.name {
            guard pull.head.repo.id == repo.id else { throw DuskError.identity }
        } else {
            let fork = try verify(pull.head.repo.full_name, account: project.account)
            guard fork.id == pull.head.repo.id, fork.id != repo.id else { throw DuskError.identity }
        }
        let state: Target.State
        switch (pull.state, pull.merged, pull.merge_commit_sha) {
        case ("open", false, _):
            state = .open
        case ("closed", true, let merge?) where merge.isObjectID:
            let marker: Commit = try query(["repos/\(repo.name)/git/commits/\(merge)"])
            guard marker.sha == merge, marker.tree.sha.isObjectID else { throw DuskError.identity }
            state = .merged(commit: merge)
        default:
            throw DuskError.identity
        }
        read.pull = (pull.base.reference, pull.head.reference, state)
        let links: [LinkResult.Link]
        do {
            defer { read.linkReadOrder = DispatchTime.now().uptimeNanoseconds }
            links = try linkedIssues(pull)
        }
        let linked: LinkResult.Link?
        if let issueNumber = selected.issue {
            let matches = links.filter { $0.number == issueNumber && $0.repository.nameWithOwner == repo.name }
            guard matches.count == 1 else { throw DuskError.identity }
            linked = matches.first
        } else {
            guard links.count <= 1 else { throw DuskError.identity }
            linked = links.first
        }
        read.linkResolved = linked == nil
        var requirements = candidate.requirements
        if let linked {
            guard linked.repository.nameWithOwner == repo.name, linked.number > 0, linked.id.isMeaningful,
                  selected.issueID == nil || selected.issueID == linked.id else { throw DuskError.identity }
            let path = "repos/\(repo.name)/issues/\(linked.number)"
            read.linkResolved = true
            let issue: Issue
            do {
                issue = try query([path])
                guard issue.fingerprint.id == linked.id, issue.fingerprint.number == linked.number,
                      issue.repositoryURL == "https://api.github.com/repos/" + repo.name else { throw DuskError.identity }
            } catch {
                // Only the forward link establishes which issue we tried to read.
                read.failedIssue = (linked.id, linked.number, DispatchTime.now().uptimeNanoseconds)
                throw error
            }
            read.record(issue.fingerprint)
            guard issue.state == "open" || (pull.merged && issue.state == "closed") else {
                read.ineligibleIssue = true
                throw DuskError.identity
            }
            do {
                defer { read.listingReadOrder = DispatchTime.now().uptimeNanoseconds }
                try readBlockers(path, for: project, projects: projects, into: &read)
            } catch {
                read.listingFailed = true
                throw error
            }
            let known = try Set(requirements.map { try GitHubItem($0.issue).key })
            let added = read.blockers.keys.filter { !known.contains($0) }.sorted()
            guard requirements.count + added.count <= Requirement.limit else { throw DuskError.observation }
            requirements += added.map { Requirement(issue: $0, outcome: .mergedDelivery) }
        }
        let checks = try requirements.map {
            try check($0, projects: projects, account: project.account, read: &read)
        }
        // Sample success and failure before returning to the caller, which
        // might wait for another writer before it submits this observation.
        defer { read.checkoutReadOrder = DispatchTime.now().uptimeNanoseconds }
        let base = try side(pull.base)
        let head = try side(pull.head)
        let checkout = try tools.checkout(root: project.checkout.root, repository: repo.name)
        guard checkout == project.checkout, checkout.commit == head.commit,
              checkout.tree == head.tree else { throw DuskError.identity }
        let target = Target(repository: repo.id, pullID: pull.node_id, number: pull.number,
                            base: base, head: head, checkout: checkout, issueID: read.issue?.id, state: state)
        return ReviewObservation(target: target, created: pull.created_at, issue: read.issue, prerequisites: checks)
    }

    /// Publish the native list only after every page agrees on issue identities.
    private func readBlockers(
        _ path: String, for project: Project, projects: [Project], into read: inout ObservationProgress
    ) throws {
        let pages: [[Issue]] = try query(["--paginate", "--slurp", path + "/dependencies/blocked_by?per_page=100"])
        guard !pages.isEmpty else { throw DuskError.observation }
        var blockers: [String: String] = [:]
        var listed: [IssueRead] = []
        var keysByID: [String: String] = [:]
        let prefix = "https://api.github.com/repos/"
        for blocker in pages.joined() {
            guard blocker.repositoryURL.hasPrefix(prefix) else { throw DuskError.identity }
            let key = "\(blocker.repositoryURL.dropFirst(prefix.count))#\(blocker.fingerprint.number)"
            let id = blocker.fingerprint.id
            guard id.isMeaningful, (try? GitHubItem(key).key) == key,
                  blockers[key] == nil || blockers[key] == id,
                  keysByID[id] == nil || keysByID[id] == key else { throw DuskError.identity }
            blockers[key] = id
            keysByID[id] = key
            if let mapping = projects.first(where: {
                $0.account == project.account && blocker.repositoryURL == prefix + $0.repository.name
            }) {
                listed.append(IssueRead(repository: mapping.repository.id, issue: blocker.fingerprint,
                                        order: DispatchTime.now().uptimeNanoseconds))
            }
        }
        read.blockers = blockers
        read.dependencyIssues = listed
    }

    func side(_ side: Pull.Side) throws -> PullSide {
        guard side.repo.id > 0, GitHubItem.validRepository(side.repo.full_name),
              side.sha.isObjectID, side.ref.isMeaningful else { throw DuskError.identity }
        let commit: Commit = try query(["repos/\(side.repo.full_name)/git/commits/\(side.sha)"])
        guard commit.sha == side.sha, commit.tree.sha.isObjectID, commit.tree.sha.count == side.sha.count
        else { throw DuskError.identity }
        return PullSide(repository: side.repo.id, name: side.repo.full_name, branch: side.ref,
                        commit: side.sha, tree: commit.tree.sha)
    }

    func linkedIssues(_ pull: Pull) throws -> [LinkResult.Link] {
        let document = """
            query($owner:String!, $name:String!, $number:Int!) {
              repository(owner:$owner,name:$name) {
                pullRequest(number:$number) {
                  id number baseRefOid headRefOid closingIssuesReferences(first:100) {
                    totalCount pageInfo { hasNextPage } nodes { id number repository { nameWithOwner } }
                  }
                }
              }
            }
            """
        let response: LinkResult = try graph(document, repository: pull.base.repo.full_name, number: pull.number)
        let source = response.data.repository.pullRequest
        let links = source.closingIssuesReferences
        guard response.errors == nil, pull.node_id.isMeaningful, source.id == pull.node_id, source.number == pull.number,
              source.baseRefOid == pull.base.sha, source.headRefOid == pull.head.sha,
              !links.pageInfo.hasNextPage, links.totalCount == links.nodes.count
        else { throw DuskError.observation }
        return links.nodes
    }

    func check(
        _ required: Requirement, projects: [Project], account: String, read: inout ObservationProgress
    ) throws -> Check {
        let item = try GitHubItem(required.issue)
        var issueID = read.blockers[item.key]
        guard required.outcome == .mergedDelivery, required.result == nil else {
            guard let result = required.result else { throw DuskError.invalidInput }
            return Check(requirement: item.key, result: result, verified: false,
                         evidence: "Independent result unverified. A merge cannot establish this result.",
                         next: "Keep this selection pending until independent evidence can be verified.", issueID: issueID)
        }
        func pending(_ reason: String) -> Check {
            var check = Check.pendingDelivery(item.key, issueID: issueID, reason: reason)
            check.delivery = read.dependencies[item.key]?.delivery
            if check.delivery != nil {
                // Record a failed check only for the nominated delivery and expected head.
                // Missing proof input says nothing about a concurrent successful check.
                read.dependencies[item.key]?.rejectedHead = required.head
            }
            return check
        }
        guard let project = projects.first(where: { $0.repository.name == item.repository }),
              project.account == account else { return pending("Missing verified project mapping.") }
        let path = "repos/\(item.repository)"
        let issue: Issue
        do {
            guard try verify(item.repository, account: account) == project.repository else { throw DuskError.identity }
            issue = try query(["\(path)/issues/\(item.number)"])
            guard issue.repositoryURL == "https://api.github.com/" + path, issue.fingerprint.number == item.number,
                  issue.fingerprint.id.isMeaningful, issueID == nil || issueID == issue.fingerprint.id
            else { throw DuskError.identity }
        } catch {
            read.failedDetails[item.key] = (issueID, DispatchTime.now().uptimeNanoseconds)
            throw error
        }
        issueID = issue.fingerprint.id
        let detail = ObservationProgress.Dependency(issueID: issue.fingerprint.id, closed: issue.state == "closed")
        read.dependencies[item.key] = detail
        read.dependencyIssues.append(IssueRead(repository: project.repository.id, issue: issue.fingerprint,
                                               order: detail.readOrder))
        guard issue.state == "closed" else { return pending("Blocking issue is open.") }
        guard let delivery = required.delivery, let expected = required.head else {
            return pending("Closure alone does not verify delivery.")
        }
        let link = try GitHubItem(delivery, repository: item.repository)
        let pull: Pull
        do {
            defer { read.dependencies[item.key]?.pullReadOrder = DispatchTime.now().uptimeNanoseconds }
            pull = try query(["\(path)/pulls/\(link.number)"])
            guard pull.number == link.number, pull.base.repo.id == project.repository.id,
                  pull.base.repo.full_name == item.repository, pull.node_id.isMeaningful,
                  pull.head.sha.isObjectID else { throw DuskError.identity }
        } catch {
            read.dependencies[item.key]?.failedItem = link.key
            read.dependencies[item.key]?.rejectedHead = expected
            throw error
        }
        read.dependencies[item.key]?.delivery = .init(item: link.key, id: pull.node_id, head: nil)
        read.dependencies[item.key]?.observedHead = pull.head.sha
        func unverified(_ reason: DeliveryConflict.Fact) -> Check {
            read.dependencies[item.key]?.mergeFailure = reason
            return pending("The expected linked delivery is unverified.")
        }
        guard pull.base.ref == project.primaryBranch else { return unverified(.base) }
        guard pull.state == "closed", pull.merged else { return unverified(.notMerged) }
        guard let merge = pull.merge_commit_sha, merge.isObjectID else { return unverified(.missingMerge) }
        read.dependencies[item.key]?.merge = merge
        guard pull.head.sha == expected else { return pending("The expected linked delivery is unverified.") }
        let links: [LinkResult.Link]
        do {
            defer { read.dependencies[item.key]?.linkReadOrder = DispatchTime.now().uptimeNanoseconds }
            links = try linkedIssues(pull)
        } catch {
            read.dependencies[item.key]?.rejectedHead = expected
            throw error
        }
        let matches = links.filter {
            $0.id == issueID || ($0.number == item.number && $0.repository.nameWithOwner == item.repository)
        }
        guard matches.count == 1, let closed = matches.first, closed.id == issueID,
              closed.number == item.number, closed.repository.nameWithOwner == item.repository
        else { return pending("The expected linked delivery is unverified.") }
        return Check(requirement: item.key, result: "Linked merged delivery", verified: true,
                     evidence: Check.Delivery.evidence(item: link.key, head: expected, merge: merge),
                     next: "Recheck on refresh.",
                     outcome: .mergedDelivery, issueID: issueID,
                     delivery: .init(item: link.key, id: pull.node_id, head: expected, merge: merge),
                     proofReadOrder: detail.readOrder)
    }
}
