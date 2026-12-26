import Clocks
import Darwin
import DuskInterface
import Foundation
import SystemConfiguration

/// One awake-time budget covers every poll and the final exit wait. Dispatch
/// uptime and the service's SuspendingClock both exclude system sleep. Keep the
/// earliest absolute cutoff even if an injected clock stops advancing.
struct ObservationDeadline {
    private let clock: AnyClock<Duration>
    private let end: AnyClock<Duration>.Instant
    private var cutoff: DispatchTime

    init(clock: AnyClock<Duration>, milliseconds: Int, start: DispatchTime = .now()) {
        self.clock = clock
        end = clock.now.advanced(by: .milliseconds(milliseconds))
        cutoff = start + .milliseconds(milliseconds)
    }

    mutating func exitLimit(at now: DispatchTime = .now()) throws -> DispatchTime {
        let remaining = clock.now.duration(to: end)
        guard remaining > .zero, now < cutoff else { throw DuskError.observation }
        let (seconds, attoseconds) = remaining.components
        let nanos = seconds * 1_000_000_000 + attoseconds / 1_000_000_000
        cutoff = min(cutoff, now + .nanoseconds(Int(clamping: nanos)))
        return cutoff
    }

    mutating func pollMilliseconds(at now: DispatchTime = .now()) throws -> Int32 {
        let limit = try exitLimit(at: now)
        return Int32(clamping: (limit.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
    }
}

/// Resolve tools from the service environment. The checkout supplies neither a command string
/// nor the working directory of the service. Never return subprocess output in a diagnostic.
struct ObservationTools: Sendable {
    let git: URL
    let gh: URL
    let environment: [String: String]

    private let clock: AnyClock<Duration>

    init(environment: [String: String], clock: AnyClock<Duration>) throws {
        self.clock = clock
        let paths = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
        func executable(_ name: String) throws -> URL {
            for directory in paths {
                let url = URL(fileURLWithPath: String(directory)).appendingPathComponent(name)
                    .resolvingSymlinksInPath()
                if FileManager.default.isExecutableFile(atPath: url.path) {
                    var info = stat()
                    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                          info.st_mode & 0o022 == 0, [0, geteuid()].contains(info.st_uid)
                    else { throw DuskError.unsafePath }
                    return url
                }
            }
            throw DuskError.observation
        }
        git = try executable("git")
        gh = try executable("gh")
        let allowed: Set<String> = [
            "PATH", "HOME", "LANG", "TMPDIR", "GH_CONFIG_DIR", "GH_TOKEN", "GITHUB_TOKEN",
            "XDG_CONFIG_HOME", "GH_HOST",
        ]
        self.environment = environment.filter { allowed.contains($0.key) }
    }

    func run(_ executable: URL, _ arguments: [String], timeoutMilliseconds: Int = 20_000) throws -> Data {
        var env = environment
        if executable == git {
            env = [
                "PATH": "/usr/bin:/bin", "LANG": "C", "GIT_OPTIONAL_LOCKS": "0",
                "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_TERMINAL_PROMPT": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_NO_REPLACE_OBJECTS": "1",
            ]
        } else {
            guard (env["GH_HOST"] ?? "github.com").lowercased() == "github.com" else {
                throw DuskError.identity
            }
            env["GH_PROMPT_DISABLED"] = "1"
            env["GH_NO_UPDATE_NOTIFIER"] = "1"
            env["GH_PAGER"] = "cat"
        }
        let process = Process()
        let pipe = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = env
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        defer { try? pipe.fileHandleForReading.close() }

        // Bound both ends of the wait. A tool can close stdout before exiting, or leave
        // a pipe open after exit. Neither case should strand a service connection.
        var deadline = ObservationDeadline(clock: clock, milliseconds: timeoutMilliseconds)
        do {
            var output = Data()
            let fd = pipe.fileHandleForReading.fileDescriptor
            var source = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            var bytes = [UInt8](repeating: 0, count: 65536)
            while true {
                let wait = try deadline.pollMilliseconds()
                let ready = Darwin.poll(&source, 1, wait)
                if ready < 0 && errno == EINTR { continue }
                guard ready > 0 else { throw DuskError.observation }
                let count = Darwin.read(fd, &bytes, bytes.count)
                if count < 0 && errno == EINTR { continue }
                guard count >= 0, output.count + count <= 4 * 1024 * 1024 else { throw DuskError.observation }
                if count == 0 { break }
                output.append(contentsOf: bytes.prefix(count))
            }
            guard try finished.wait(timeout: deadline.exitLimit()) == .success,
                  process.terminationReason == .exit, process.terminationStatus == 0 else {
                throw DuskError.observation
            }
            return output
        } catch {
            let pid = process.processIdentifier
            if process.isRunning {
                process.terminate()
                if finished.wait(timeout: .now() + 1) == .timedOut && process.isRunning {
                    _ = kill(pid, SIGKILL)
                    guard finished.wait(timeout: .now() + 3) == .success else { throw DuskError.uncertain }
                }
            }
            throw DuskError.observation
        }
    }

    /// The settings file may be versioned privately. Every containing Git worktree matters,
    /// including outer checkouts around a nested private repository. Linked worktrees share
    /// a common directory even when there is no physical path overlap between their roots.
    func validateSettingsLocation(_ path: String, managed: [Checkout]) throws {
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              FileIdentity.canonical(path),
              !managed.contains(where: { item in
                  [item.root, item.gitDirectory, item.commonDirectory].contains { path.hasPrefix($0 + "/") }
              }) else { throw DuskError.unsafePath }
        var parent = URL(fileURLWithPath: path).deletingLastPathComponent()
        while parent.path != "/" {
            if FileManager.default.fileExists(atPath: parent.appendingPathComponent(".git").path) {
                let options = ["-C", parent.path, "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"]
                let data = try run(git, options + ["rev-parse", "--path-format=absolute", "--git-common-dir"])
                let common = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
                let primary = URL(fileURLWithPath: common).deletingLastPathComponent()
                let names = try run(git, options + ["remote", "-v"])
                let remotes = String(decoding: names, as: UTF8.self).lowercased()
                guard common.hasPrefix("/"), !managed.contains(where: { $0.commonDirectory == common }),
                      ![parent, primary].contains(where: {
                          FileManager.default.fileExists(atPath: $0.appendingPathComponent("Sources/DuskService").path)
                      }), !remotes.contains("danielbyon/dusk-factory") else { throw DuskError.unsafePath }
            }
            parent.deleteLastPathComponent()
        }
    }

    /// The configured Mac name is one local DNS label. A network-derived alias
    /// can change between service processes even when the checkout has not moved.
    static func hostName(_ label: String?) throws -> String {
        guard let label, (1...63).contains(label.utf8.count),
              label.first != "-", label.last != "-",
              label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") })
        else { throw DuskError.identity }
        return label.lowercased() + ".local"
    }

    func checkout(root: String, repository: String) throws -> Checkout {
        guard root.hasPrefix("/"), !root.utf8.contains(0),
              FileIdentity.canonical(root),
              ![git, gh].contains(where: { $0.path.hasPrefix(root + "/") })
        else { throw DuskError.unsafePath }

        func read(_ arguments: String...) throws -> String {
            let data = try run(git, [
                "-C", root, "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null",
                "-c", "core.untrackedCache=false",
            ] + arguments)
            guard var value = String(data: data, encoding: .utf8) else { throw DuskError.identity }
            if value.last == "\n" { value.removeLast() }
            return value
        }

        let keys = try read("config", "--local", "--no-includes", "--name-only", "--list")
            .lowercased().split(separator: "\n")
        guard !keys.contains(where: {
            $0.hasPrefix("filter.") || $0.hasPrefix("include.") || $0.hasPrefix("includeif.")
                || $0 == "extensions.worktreeconfig" || $0 == "core.worktree"
                || $0 == "core.sparsecheckout" || $0 == "core.sparsecheckoutcone" || $0 == "index.sparse"
        }) else { throw DuskError.identity }
        let origin = try read("config", "--local", "--get-all", "remote.origin.url")
        let origins = ["https://github.com/", "git@github.com:", "ssh://git@github.com/"]
            .flatMap { [$0 + repository, $0 + repository + ".git"] }
        guard origins.contains(origin),
              try read("rev-parse", "--show-toplevel") == root,
              try read("rev-parse", "--is-inside-work-tree") == "true",
              try read("status", "--porcelain=v1", "--untracked-files=all", "--ignore-submodules=none").isEmpty
        else { throw DuskError.identity }
        // Status can omit changes to marked entries and to unpopulated submodules.
        // Require ordinary tracked files or symlinks. A gitlink describes another
        // repository whose contents this checkout check cannot establish.
        let entries = try read("ls-files", "--cached", "-v", "--stage", "-z")
        guard entries.isEmpty || (entries.last == "\0" && entries.split(separator: "\0").allSatisfy {
            $0.hasPrefix("H 100644 ") || $0.hasPrefix("H 100755 ") || $0.hasPrefix("H 120000 ")
        }) else { throw DuskError.identity }
        let gitDirectory = try read("rev-parse", "--absolute-git-dir")
        let common = try read("rev-parse", "--path-format=absolute", "--git-common-dir")
        let ids = try read("rev-parse", "HEAD^{commit}", "HEAD^{tree}").split(separator: "\n").map(String.init)
        guard ids.count == 2, ids.allSatisfy(\.isObjectID), ids[0].count == ids[1].count,
              [gitDirectory, common].allSatisfy(FileIdentity.canonical)
        else { throw DuskError.identity }
        return Checkout(
            host: try Self.hostName(SCDynamicStoreCopyLocalHostName(nil) as String?),
            root: root, gitDirectory: gitDirectory,
            commonDirectory: common, branch: try read("rev-parse", "--abbrev-ref", "HEAD"),
            origin: origin, commit: ids[0], tree: ids[1])
    }
}

extension String {
    var isObjectID: Bool {
        [40, 64].contains(utf8.count) && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
