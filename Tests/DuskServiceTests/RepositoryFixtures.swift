import Clocks
import DuskInterface
@testable import DuskService
import Foundation
import Testing

/// The settings contract excludes Dusk and managed checkouts. Allocate a fresh private
/// directory and record custody beside the test outputs. Never reuse an existing path.
private struct PrivateSettings {
    static let parent: Result<URL, any Error> = Result {
        // A sandboxed runner can allow exactly one new directory in advance.
        // Never accept a path or reuse an earlier run's settings.
        let id: UUID
        if let input = ProcessInfo.processInfo.environment["DUSK_TEST_SETTINGS_ID"] {
            guard let parsed = UUID(uuidString: input), parsed.uuidString == input else { throw DuskError.unsafePath }
            id = parsed
        } else {
            id = UUID()
        }
        let root = URL(fileURLWithPath: "/private/tmp")
            .appendingPathComponent("dusk-settings-" + id.uuidString)
        guard mkdir(root.path, 0o700) == 0 else { throw DuskError.unsafePath }
        try FileIdentity.directory(root.path)
        print("Private settings fixture root", root.path)
        return root
    }

    static func folder(for source: URL) throws -> URL {
        let base = try parent.get()
        let url = base.appendingPathComponent(source.lastPathComponent)
        guard mkdir(url.path, 0o700) == 0 else { throw DuskError.unsafePath }
        try FileIdentity.directory(url.path)
        try Data(url.path.utf8).write(to: source.appendingPathComponent("settings-location"))
        return url
    }
}

/// Real local Git objects and a controlled substitute for the external gh executable. No
/// credential, remote Git fetch, or network service is needed. The executable accepts only
/// the expected reads and records their names independently of the service.
struct RepositoryFixture: Sendable {
    let folder: URL
    let checkout: URL
    let head: String
    let tree: String
    let git: URL
    let settings: Settings
    let settingsFile: URL

    var candidate: Candidate { Candidate(item: "https://github.com/example/review/pull/7", requirements: []) }
    var environment: [String: String] {
        ["PATH": folder.path + ":" + git.deletingLastPathComponent().path + ":/usr/bin:/bin",
         "HOME": folder.path, "GIT_TERMINAL_PROMPT": "0"]
    }

    init(format: String = "sha256", tracked: Bool = false, gitlink: Bool = false) throws {
        let directory = try Fixture(suffix: "-source").root
        folder = directory
        checkout = directory.appendingPathComponent("review")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        settingsFile = try PrivateSettings.folder(for: directory).appendingPathComponent("settings.json")
        let command = try #require((ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin")
            .split(separator: ":").map { URL(fileURLWithPath: String($0)).appendingPathComponent("git") }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) })
        git = command
        func run(_ args: [String], bytes: Data? = nil) throws -> String {
            let child = try ControlledProcess(command, args, directory: directory,
                environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
                              "HOME": directory.path, "PATH": "/usr/bin:/bin"], input: bytes)
            let result = try child.wait()
            try #require(result.status == 0, "Fixture Git failed for \(args.first ?? "")")
            return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = try run(["init", "-q", "--initial-branch=main", settingsFile.deletingLastPathComponent().path])
        _ = try run(["init", "-q", "--initial-branch=topic", "--object-format=" + format, "review"])
        _ = try run(["-C", "review", "remote", "add", "origin", "https://github.com/example/review.git"])
        if gitlink {
            // A parent can be clean even though the nested checkout is empty.
            let target = String(repeating: "a", count: format == "sha1" ? 40 : 64)
            try FileManager.default.createDirectory(at: checkout.appendingPathComponent("vendor"),
                                                    withIntermediateDirectories: false)
            _ = try run(["-C", "review", "update-index", "--add", "--cacheinfo", "160000,\(target),vendor"])
            tree = try run(["-C", "review", "write-tree"])
        } else if tracked {
            try Data("Tracked bytes".utf8).write(to: checkout.appendingPathComponent("tracked.txt"))
            _ = try run(["-C", "review", "update-index", "--add", "--", "tracked.txt"])
            tree = try run(["-C", "review", "write-tree"])
        } else {
            tree = try run(["-C", "review", "hash-object", "-t", "tree", "-w", "--stdin"], bytes: Data())
        }
        let object = """
            tree \(tree)
            author Fixture <fixture@example.invalid> 1700000000 +0000
            committer Fixture <fixture@example.invalid> 1700000000 +0000

            Controlled object

            """
        head = try run(["-C", "review", "hash-object", "-t", "commit", "-w", "--stdin"], bytes: Data(object.utf8))
        _ = try run(["-C", "review", "update-ref", "refs/heads/topic", head])
        settings = Settings(
            format: 1, account: "example", defaults: Routing(model: "default", effort: "low", tier: "standard"),
            orchestrator: Routing(effort: "medium"), projects: [
                ProjectSettings(id: "review", repository: "example/review", checkout: checkout.path,
                                defaults: Routing(model: "custom"), orchestrator: Routing(effort: "high")),
            ])
        try Wire.encode(settings).write(to: settingsFile)
        try write("gh", Self.gh, mode: 0o700)
        try write("codex", "#!/bin/sh\nprintf 'worker started\\n' >> \"$HOME/worker\"\nexit 1\n", mode: 0o700)
        try write("account", #"{"login":"example"}"#)
        try write("repository", #"{"id":99,"full_name":"example/review","default_branch":"main"}"#)
        try write("branch", #"{"name":"main"}"#)
        try write("commit", #"{"sha":"\#(head)","tree":{"sha":"\#(tree)"}}"#)
        try updatePull()
        try updateIssue()
        try updateLinks()
        try write("blockers", "[[]]")
        try write("item7", #"{"data":{"repository":{"issueOrPullRequest":{"__typename":"PullRequest","id":"PR7","number":7}}}}"#)
        try write("item17", """
            {"data":{"repository":{"issueOrPullRequest":{"__typename":"Issue","id":"I17","number":17,
            "closedByPullRequestsReferences":{"totalCount":1,"pageInfo":{"hasNextPage":false},"nodes":[
            {"id":"PR7","number":7,"repository":{"nameWithOwner":"example/review"}}]}}}}}
            """)
    }

    func write(_ file: String, _ text: String, mode: Int = 0o600) throws {
        let url = folder.appendingPathComponent(file)
        try Data(text.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
    }

    func read(_ file: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(file), encoding: .utf8)
    }

    func updatePull(merged: Bool = false, state: String = "open", number: Int = 7,
                    headOverride: String? = nil, baseID: Int = 99, headID: Int = 99,
                    headName: String = "example/review", merge: String? = nil) throws {
        let data = """
            {"node_id":"PR\(number)","number":\(number),"state":"\(state)","created_at":"2026-12-10T12:00:00Z",
             "merged":\(merged),"merge_commit_sha":"\(merge ?? head)",
             "base":{"repo":{"id":\(baseID),"full_name":"example/review"},"ref":"main","sha":"\(head)"},
             "head":{"repo":{"id":\(headID),"full_name":"\(headName)"},"ref":"topic","sha":"\(headOverride ?? head)"}}
            """
        try write("pull\(number)", data)
    }

    func updateLinks(number: Int = 7, count: Int = 1, incomplete: Bool = false, errors: Bool = false,
                     headOverride: String? = nil) throws {
        let issue = number == 7 ? 17 : 22
        let nodes = (0..<count).map { i in
            #"{"id":"I\#(issue + i)","number":\#(issue + i),"repository":{"nameWithOwner":"example/review"}}"#
        }.joined(separator: ",")
        try write("links\(number)", """
            {"data":{"repository":{"pullRequest":{"id":"PR\(number)","number":\(number),
            "headRefOid":"\(headOverride ?? head)","baseRefOid":"\(head)","closingIssuesReferences":{
            "totalCount":\(count),"pageInfo":{"hasNextPage":\(incomplete)},"nodes":[\(nodes)]}}}}
            \(errors ? ",\"errors\":[{}]" : "")}
            """)
    }

    func updateIssue(number: Int = 17, title: String = "UniqueTitleProbe", body: String = "UniqueBodyProbe",
                     state: String = "open") throws {
        let raw = """
            {"node_id":"I\(number)","number":\(number),"title":"\(title)","body":"\(body)",
            "state":"\(state)","repository_url":"https://api.github.com/repos/example/review"}
            """
        try write("issue\(number)", raw)
    }

    var tools: ObservationTools {
        get throws { try ObservationTools(environment: environment, clock: AnyClock(SuspendingClock())) }
    }

    func register(_ settings: Settings? = nil) throws -> Project {
        let request = Registration(history: UUID(), revision: 0, path: settingsFile.path, settings: settings ?? self.settings)
        let client = try RepositoryClient.using(tools)
        return try #require(client.register(request, []).first)
    }

    func observe(_ project: Project, candidate: Candidate? = nil) throws -> ReviewObservation {
        var linked: ObservationProgress?
        return try RepositoryClient.using(tools).observe(project, candidate ?? self.candidate, [project], &linked)
    }

    private static let gh = #"""
        #!/bin/sh
        set -eu
        test "$1" = api && test "$2" = --hostname && test "$3" = github.com || exit 81
        shift 3
        case "$1" in
          user) file=account ;;
          repos/example/review) file=repository ;;
          repos/example/dependency) file=dependency ;;
          repos/example/review/branches/main|repos/example/dependency/branches/main) file=branch ;;
          repos/fork/review) file=fork ;;
          repos/example/review/git/commits/*|repos/fork/review/git/commits/*)
            file=commit
            if test -f "$HOME/merge-${1##*/}"; then file="merge-${1##*/}"; fi ;;
          repos/example/review/pulls/6) file=pull6 ;;
          repos/example/review/pulls/7) file=pull7 ;;
          repos/example/review/pulls/8|repos/example/dependency/pulls/8) file=pull8 ;;
          repos/example/review/pulls/9) file=pull9 ;;
          repos/example/review/issues/17) file=issue17 ;;
          repos/example/review/issues/23) file=issue23 ;;
          repos/example/review/issues/22|repos/example/dependency/issues/22) file=issue22 ;;
          --paginate)
            test "$2" = --slurp || exit 82
            case "$3" in
              'repos/example/review/issues/17/dependencies/blocked_by?per_page=100'|\
              'repos/example/review/issues/22/dependencies/blocked_by?per_page=100') ;;
              *) exit 82 ;;
            esac
            file=blockers
            if test -f "$HOME/next" && /usr/bin/grep -qx blockers "$HOME/reads"; then file=next; fi ;;
          graphql)
            case "$3" in
              "query=query("*closingIssuesReferences*) prefix=links ;;
              "query=query("*issueOrPullRequest*) prefix=item ;;
              *) exit 83 ;;
            esac
            for arg in "$@"; do
              case "$arg" in number=6) file="$prefix"6 ;; number=7) file="$prefix"7 ;; number=8) file="$prefix"8 ;; number=9) file="$prefix"9 ;; number=17) file="$prefix"17 ;; esac
            done ;;
          *) printf 'unexpected\n' >> "$HOME/reads"; exit 84 ;;
        esac
        if test "$file" = pull8 && test -f "$HOME/second-pull8" && /usr/bin/grep -qx pull8 "$HOME/reads"; then
          file=second-pull8
        fi
        if test "$file" = pull8 && test -f "$HOME/issue23-pull8" && test "$(/usr/bin/tail -n 1 "$HOME/reads")" = issue23; then
          file=issue23-pull8
        fi
        printf '%s\n' "$file" >> "$HOME/reads"
        exec /bin/cat "$HOME/$file"
        """#
}
