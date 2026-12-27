import Darwin
import Dependencies
import DuskInterface
import Foundation
import IOKit.ps
import ServiceManagement

/// Only macOS can say whether login startup is enabled. The launch reference
/// identifies an existing portfolio and gives no permission to start one.
struct LoginSetup: Sendable {
    enum Status: String, Sendable { case disabled, enabled, approvalRequired, unavailable }
    let status: @Sendable () -> Status
    let load: @Sendable () throws -> PortfolioReference
    let register: @Sendable (PortfolioReference) throws -> Void
    let unregister: @Sendable () throws -> Void

    func configure(_ arguments: [String]) throws -> Status {
        let before = status()
        if arguments == ["status"] { return before }
        guard before != .unavailable else { throw DuskError.loginUnavailable }
        if arguments == ["disable"] {
            if before != .disabled { try unregister() }
        } else {
            guard arguments.count == 3, arguments[0] == "enable",
                  let id = UUID(uuidString: arguments[2]) else { throw DuskError.invalidInput }
            let reference = PortfolioReference(directory: arguments[1], history: id)
            try FileIdentity.directory(reference.directory)
            try OwnerChannel.validate(reference)
            try FileIdentity.check(reference.directory + "/portfolio.sqlite")
            guard before == .disabled else { throw DuskError.held }
            try register(reference)
        }
        return status()
    }

    func launch() throws -> PortfolioReference? {
        guard status() == .enabled else { return nil }
        return try load()
    }

    private static var bundled: Bool {
        let main = Bundle.main
        return main.bundleURL.pathExtension == "app" && main.bundleIdentifier == "org.dusk-factory.service"
            && main.executableURL?.lastPathComponent == "dusk-service"
    }

    private static func location(create: Bool) throws -> String {
        let folder = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Dusk Factory").path
        if create && mkdir(folder, 0o700) != 0 && errno != EEXIST { throw DuskError.unsafePath }
        try FileIdentity.directory(folder)
        return folder + "/login.json"
    }

    // Register the main app. Registering a helper can launch it immediately
    // and unregistering a helper can also terminate a running service.
    static let mac = Self(
        status: {
            guard bundled else { return .unavailable }
            switch SMAppService.mainApp.status {
            case .enabled: return .enabled
            case .notRegistered: return .disabled
            case .requiresApproval: return .approvalRequired
            default: return .unavailable
            }
        },
        load: {
            let path = try location(create: false)
            try FileIdentity.check(path)
            return try Wire.decode(PortfolioReference.self, from: FileIdentity.document(path))
        },
        register: { reference in
            guard bundled else { throw DuskError.loginUnavailable }
            let path = try location(create: true)
            if FileManager.default.fileExists(atPath: path) { try FileIdentity.check(path) }
            let data = try Wire.encode(reference)
            let temporary = path + "." + UUID().uuidString
            let fd = try FileIdentity.openPrivate(temporary, flags: O_CREAT | O_EXCL | O_WRONLY)
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard rename(temporary, path) == 0 else { throw DuskError.unsafePath }
            do { try SMAppService.mainApp.register() }
            catch { throw DuskError.loginUnavailable }
        },
        unregister: {
            guard bundled else { throw DuskError.loginUnavailable }
            do { try SMAppService.mainApp.unregister() }
            catch { throw DuskError.loginUnavailable }
        })

}

/// The foreground process only supervises its own child. Its exit status,
/// never the age of a heartbeat or a socket failure, permits a restart.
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

    func supervise(
        _ launch: Launch, login: LoginSetup?,
        start: (Launch) async throws -> End,
        delay: @escaping @Sendable () async throws -> Void
    ) async throws -> Int32 {
        while !stopping {
            if let login, try login.launch() != launch.reference { break }
            switch try await start(launch) {
            case let .exit(status): return status
            case .signal(SIGTERM), .signal(SIGINT): return 0
            case .signal:
                guard !stopping else { break }
                let wait = Task { try await delay() }
                backoff = wait
                do { try await wait.value }
                catch is CancellationError where stopping { return 0 }
                backoff = nil
            }
        }
        return 0
    }

    func run(_ launch: Launch, login: LoginSetup?) async throws -> Int32 {
        @Dependency(\.continuousClock) var clock
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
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
