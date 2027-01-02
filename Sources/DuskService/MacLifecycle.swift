import Darwin
import Dependencies
import DuskInterface
import Foundation
import IOKit.ps
import ServiceManagement

/// Keep the handler empty. The dispatch source handles the signal, and exec
/// restores the child's default disposition.
private let dispatchSignalNoOp: @convention(c) (Int32) -> Void = { _ in }

/// macOS owns registration. All cooperating setup and launch processes
/// read it alongside the selected portfolio under the same private lock.
struct LoginSetup: Sendable {
    enum Status: String, Sendable { case disabled, enabled, approvalRequired, unavailable }
    /// Only a concurrent lock owner is retryable by the service supervisor.
    enum LockContention: Error { case busy }
    let directory: String?
    let registration: @Sendable () -> Status
    let register: @Sendable (PortfolioReference) throws -> Void
    let unregister: @Sendable () throws -> Void

    private func locked<T>(_ work: (String) throws -> T) throws -> T {
        guard let directory else { throw DuskError.loginUnavailable }
        if mkdir(directory, 0o700) != 0 && errno != EEXIST { throw DuskError.unsafePath }
        let folder = try FileIdentity.directory(directory)
        let path = directory + "/login.lock"
        let fd = try FileIdentity.openPrivate(path, flags: O_RDWR | O_CREAT | O_NONBLOCK)
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            guard errno == EWOULDBLOCK || errno == EAGAIN else { throw DuskError.loginUnavailable }
            throw LockContention.busy
        }
        defer { _ = flock(fd, LOCK_UN) }
        guard try FileIdentity.directory(directory) == folder else { throw DuskError.unsafePath }
        try FileIdentity.check(fd, matches: FileIdentity.check(path))
        return try work(directory + "/login.json")
    }

    private func existing(_ path: String) throws -> FileIdentity? {
        var info = stat()
        if lstat(path, &info) == 0 { return try FileIdentity.check(path) }
        guard errno == ENOENT else { throw DuskError.unsafePath }
        return nil
    }

    func status() -> Status { (try? configure(["status"])) ?? .unavailable }

    private func withExternalLock<T>(_ work: (String) throws -> T) throws -> T {
        do { return try locked(work) }
        catch is LockContention { throw DuskError.loginUnavailable }
    }

    func configure(_ arguments: [String]) throws -> Status {
        if directory == nil && arguments == ["status"] { return .unavailable }
        return try withExternalLock { path in
            let before = registration()
            let pending = path + ".pending"
            let staged = try existing(pending)
            if arguments == ["status"] { return staged == nil ? before : .unavailable }
            guard before != .unavailable else { throw DuskError.loginUnavailable }
            if arguments == ["disable"] {
                if before != .disabled { try unregister() }
                let after = registration()
                if let staged, after == .disabled { try discard(pending, matching: staged) }
                return after
            }
            guard arguments.count == 3, arguments[0] == "enable",
                  let id = UUID(uuidString: arguments[2]) else { throw DuskError.invalidInput }
            let reference = PortfolioReference(directory: arguments[1], history: id)
            try FileIdentity.directory(reference.directory)
            try OwnerChannel.validate(reference)
            try FileIdentity.check(reference.directory + "/portfolio.sqlite")
            guard before == .disabled, staged == nil else { throw DuskError.held }
            let previous = try existing(path)
            let identity = try stage(reference, at: pending)
            do {
                try register(reference)
            } catch {
                if registration() == .disabled { try discard(pending, matching: identity) }
                throw DuskError.loginUnavailable
            }
            let after = registration()
            guard after == .enabled || after == .approvalRequired else {
                if after == .disabled { try discard(pending, matching: identity) }
                throw DuskError.loginUnavailable
            }
            guard try existing(path) == previous, try FileIdentity.check(pending) == identity,
                  rename(pending, path) == 0 else { throw DuskError.unsafePath }
            return after
        }
    }

    // Keep the old reference intact until registration succeeds. A surviving
    // pending file blocks launch if registration or rollback was inconclusive.
    private func stage(_ reference: PortfolioReference, at path: String) throws -> FileIdentity {
        let data = try Wire.encode(reference)
        let fd = try FileIdentity.openPrivate(path, flags: O_CREAT | O_EXCL | O_WRONLY)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        try file.synchronize()
        return try FileIdentity.check(fd, matches: FileIdentity.check(path))
    }

    private func discard(_ path: String, matching identity: FileIdentity) throws {
        guard try FileIdentity.check(path) == identity, unlink(path) == 0 else { throw DuskError.unsafePath }
    }

    func launch() throws -> PortfolioReference? {
        do { return try launchForSupervision() }
        catch is LockContention { throw DuskError.loginUnavailable }
    }

    func launchForSupervision() throws -> PortfolioReference? {
        try locked { path in
            guard try existing(path + ".pending") == nil else { throw DuskError.loginUnavailable }
            guard registration() == .enabled else { return nil }
            try FileIdentity.check(path)
            return try Wire.decode(PortfolioReference.self, from: FileIdentity.document(path))
        }
    }

    func initialLaunchForSupervision() throws -> PortfolioReference? {
        // Unbundled setup is unavailable before any login state can be read.
        guard directory != nil else { throw DuskError.invalidInput }
        return try locked { path -> PortfolioReference? in
            let status = registration()
            let pending: FileIdentity?
            do { pending = try existing(path + ".pending") }
            catch { throw DuskError.invalidInput }
            guard pending == nil else { throw DuskError.invalidInput }
            guard status != .unavailable else { throw DuskError.invalidInput }
            guard status == .enabled else { return nil }
            try FileIdentity.check(path)
            return try Wire.decode(PortfolioReference.self, from: FileIdentity.document(path))
        }
    }

    private static var bundled: Bool {
        let main = Bundle.main
        return main.bundleURL.pathExtension == "app" && main.bundleIdentifier == "org.dusk-factory.service"
            && main.executableURL?.lastPathComponent == "dusk-service"
    }

    // Register the main app. Registering a helper can launch it immediately
    // and unregistering a helper can also terminate a running service.
    static let mac = Self(
        directory: bundled ? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Dusk Factory").path : nil,
        registration: {
            switch SMAppService.mainApp.status {
            case .enabled: return .enabled
            case .notRegistered: return .disabled
            case .requiresApproval: return .approvalRequired
            default: return .unavailable
            }
        },
        register: { _ in
            do { try SMAppService.mainApp.register() }
            catch { throw DuskError.loginUnavailable }
        },
        unregister: {
            do { try SMAppService.mainApp.unregister() }
            catch { throw DuskError.loginUnavailable }
        })
}

/// The foreground process only supervises its own child. Its exit status,
/// never the age of a heartbeat or a socket failure, permits a restart. A stop
/// received during login validation prevents the pending launch from starting.
@MainActor
final class ServiceSupervisor {
    struct Launch: Equatable, Sendable {
        let reference: PortfolioReference
        let pauseRequest: UUID?

        var arguments: [String] {
            ["own", reference.directory, reference.history.uuidString] + (pauseRequest.map { [$0.uuidString] } ?? [])
        }
    }

    enum End {
        case exit(Int32)
        case signal(Int32)
    }

    private var child: Process?
    private var stopping = false
    private var backoff: Task<Void, Error>?

    func stop(_ number: Int32) {
        stopping = true
        backoff?.cancel()
        guard let child, child.isRunning else { return }
        if number == SIGINT { child.interrupt() } else { child.terminate() }
    }

    private func waitForRetry(_ delay: @escaping @Sendable () async throws -> Void) async throws -> Bool {
        guard !stopping else { return false }
        let wait = Task { try await delay() }
        backoff = wait
        defer { backoff = nil }
        do {
            try await wait.value
            return !stopping
        } catch is CancellationError where stopping {
            return false
        }
    }

    func supervise(
        _ initialLaunch: Launch?, login: LoginSetup?,
        start: @MainActor (Launch) async throws -> End,
        delay: @escaping @Sendable () async throws -> Void
    ) async throws -> Int32 {
        var launch = initialLaunch
        while !stopping {
            if launch == nil {
                guard let login else { throw DuskError.invalidInput }
                do {
                    guard let reference = try login.initialLaunchForSupervision() else { return 0 }
                    launch = Launch(reference: reference, pauseRequest: nil)
                } catch is LoginSetup.LockContention {
                    guard try await waitForRetry(delay) else { return 0 }
                    continue
                }
            }
            guard let launch else { return 0 }
            if let login {
                do {
                    if try login.launchForSupervision() != launch.reference { break }
                } catch is LoginSetup.LockContention {
                    guard try await waitForRetry(delay) else { return 0 }
                    continue
                }
            }
            guard !stopping else { return 0 }
            switch try await start(launch) {
            case let .exit(status): return status
            case .signal(SIGTERM), .signal(SIGINT): return 0
            case .signal:
                guard try await waitForRetry(delay) else { break }
            }
        }
        return 0
    }

    func run(_ launch: Launch?, login: LoginSetup?) async throws -> Int32 {
        @Dependency(\.continuousClock) var clock
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, dispatchSignalNoOp)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { self.stop(number) } }
            source.resume()
            return source
        }
        defer { for source in signals { source.cancel() } }
        return try await supervise(launch, login: login, start: startChild) { [clock] in
            try await clock.sleep(for: .seconds(10))
        }
    }

    private func startChild(_ launch: Launch) async throws -> End {
        guard !stopping else { return .exit(0) }
        guard let executable = Bundle.main.executableURL else { throw DuskError.unavailable }
        let current = Process()
        current.executableURL = executable
        current.arguments = launch.arguments
        child = current
        defer { child = nil }
        return try await withCheckedThrowingContinuation { continuation in
            current.terminationHandler = { process in
                let status = process.terminationStatus
                continuation.resume(returning: process.terminationReason == .exit ? .exit(status) : .signal(status))
            }
            do { try current.run() }
            catch { continuation.resume(throwing: DuskError.unavailable) }
        }
    }
}

struct SleepControl: Sendable {
    let externalPower: @Sendable () -> Bool
    let prevent: @Sendable () -> @Sendable () -> Void

    static let mac = Self(
        externalPower: {
            guard let sources = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let type = IOPSGetProvidingPowerSourceType(sources)?.takeUnretainedValue()
            else { return false }
            return type as String == kIOPMACPowerKey
        },
        prevent: {
            let token = Activity()
            return { token.end() }
        })

    // ProcessInfo owns the opaque token. The monitor is its only caller.
    private final class Activity: @unchecked Sendable {
        private let token = ProcessInfo.processInfo.beginActivity(
            options: .idleSystemSleepDisabled, reason: "Dusk is managing active work on external power.")
        func end() { ProcessInfo.processInfo.endActivity(token) }
    }

    struct Monitor {
        let control: SleepControl
        private var release: (@Sendable () -> Void)?

        init(_ control: SleepControl) { self.control = control }

        mutating func update(enabled: Bool, active: Bool) {
            if enabled && active && control.externalPower() {
                if release == nil { release = control.prevent() }
            } else {
                release?()
                release = nil
            }
        }
    }
}

private enum SleepKey: DependencyKey {
    static let liveValue = SleepControl.mac
    static let testValue = SleepControl(externalPower: { false }, prevent: { {} })
}

extension DependencyValues {
    var sleepControl: SleepControl {
        get { self[SleepKey.self] }
        set { self[SleepKey.self] = newValue }
    }
}
