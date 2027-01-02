import DuskInterface
@testable import DuskService
import Darwin
import Foundation
import Testing
import os

@Suite struct LifecycleControls {
    enum RecoveryRegistrationChange: String, CaseIterable, Sendable {
        case contention
        case pending
        case corrupt
        case changed
        case disabled
        case startupPending
        case startupCorrupt
        case startupUnavailable
        case startupDisabled
    }

    @Test func disabledRegistrationAfterReturnKeepsThePreviousSelection() throws {
        let first = try Fixture()
        let other = try Fixture()
        _ = try first.create()
        _ = try other.create()
        let directory = try Fixture().root
        let status = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let setup = LoginSetup(directory: directory.path, registration: { status.withLock { $0 } }, register: { value in
            if value == first.reference { status.withLock { $0 = .enabled } }
        }, unregister: { status.withLock { $0 = .disabled } })
        #expect(try setup.configure(["enable", first.root.path, first.reference.history.uuidString]) == .enabled)
        #expect(try setup.configure(["disable"]) == .disabled)
        #expect(throws: DuskError.loginUnavailable) {
            try setup.configure(["enable", other.root.path, other.reference.history.uuidString])
        }
        #expect(!FileManager.default.fileExists(atPath: directory.path + "/login.json.pending"))
        status.withLock { $0 = .enabled }
        #expect(try setup.launch() == first.reference)
    }

    @Test func competingLoginChangesCannotReplaceTheWinner() throws {
        let first = try Fixture()
        let second = try Fixture()
        _ = try first.create()
        _ = try second.create()
        let directory = try Fixture().root.path
        let status = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let competitor = LoginSetup(directory: directory, registration: { status.withLock { $0 } },
                                     register: { _ in Issue.record("Second registration entered") },
                                     unregister: { status.withLock { $0 = .disabled } })
        let setup = LoginSetup(directory: directory, registration: { status.withLock { $0 } }, register: { reference in
            #expect(reference == first.reference)
            let another = ["enable", second.root.path, second.reference.history.uuidString]
            #expect(throws: DuskError.loginUnavailable) { try competitor.configure(another) }
            status.withLock { $0 = .enabled }
            #expect(throws: DuskError.loginUnavailable) { try competitor.launch() }
            #expect(throws: DuskError.loginUnavailable) { try competitor.configure(["disable"]) }
        }, unregister: { Issue.record("Unexpected removal") })
        let enable = ["enable", first.root.path, first.reference.history.uuidString]
        #expect(try setup.configure(enable) == .enabled)
        #expect(try competitor.launch() == first.reference)
        #expect(throws: DuskError.held) {
            try competitor.configure(["enable", second.root.path, second.reference.history.uuidString])
        }
        #expect(try setup.launch() == first.reference)
    }

    @Test func failedRegistrationPreservesThePreviousSelection() throws {
        let first = try Fixture()
        let second = try Fixture()
        _ = try first.create()
        _ = try second.create()
        let directory = try Fixture().root
        let file = directory.appendingPathComponent("login.json")
        let status = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let setup = LoginSetup(directory: directory.path, registration: { status.withLock { $0 } }, register: { value in
            guard value == first.reference else { throw DuskError.loginUnavailable }
            status.withLock { $0 = .approvalRequired }
        }, unregister: { status.withLock { $0 = .disabled } })
        let rejected = ["enable", second.root.path, second.reference.history.uuidString]
        #expect(throws: DuskError.loginUnavailable) { try setup.configure(rejected) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try setup.configure(["enable", first.root.path, first.reference.history.uuidString]) == .approvalRequired)
        #expect(try setup.launch() == nil)
        let original = try Data(contentsOf: file)
        #expect(try setup.configure(["disable"]) == .disabled)
        #expect(throws: DuskError.loginUnavailable) { try setup.configure(rejected) }
        #expect(try Data(contentsOf: file) == original)
        status.withLock { $0 = .enabled }
        #expect(try setup.launch() == first.reference)
    }

    @Test(arguments: [false, true])
    func unresolvedRegistrationWithholdsLaunch(_ rollbackFails: Bool) throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let directory = try Fixture().root.path
        let status = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let setup = LoginSetup(directory: directory, registration: { status.withLock { $0 } }, register: { _ in
            if rollbackFails {
                // The staged file no longer has a unique private name.
                try FileManager.default.linkItem(atPath: directory + "/login.json.pending", toPath: directory + "/other")
            } else {
                status.withLock { $0 = .enabled }
            }
            throw DuskError.loginUnavailable
        }, unregister: { Issue.record("A failed enable cannot remove a registration") })
        let command = ["enable", fixture.root.path, fixture.reference.history.uuidString]
        #expect(throws: rollbackFails ? DuskError.unsafePath : .loginUnavailable) { try setup.configure(command) }
        status.withLock { $0 = .enabled }
        #expect(setup.status() == .unavailable)
        #expect((try? setup.launch()) == nil)
    }

    @Test @MainActor func manualRestartKeepsThePausedRequestAndWaitsForExit() async throws {
        let fixture = try Fixture()
        let portfolio = try fixture.create()
        let launch = ServiceSupervisor.Launch(reference: fixture.reference, pauseRequest: UUID())
        let waits = OSAllocatedUnfairLock(initialState: 0)
        var receipts: [Reply] = []
        let exit = try await ServiceSupervisor().supervise(launch, login: nil) { child in
            #expect(child.arguments == launch.arguments)
            #expect(waits.withLock { $0 } == receipts.count)
            receipts.append(try portfolio.startPaused(request: #require(child.pauseRequest)))
            return receipts.count == 1 ? .signal(SIGABRT) : .exit(0)
        } delay: {
            waits.withLock { $0 += 1 }
        }
        #expect(exit == 0 && waits.withLock { $0 } == 1)
        try #require(receipts.count == 2)
        #expect(receipts[0] == receipts[1])
        #expect(try portfolio.load().revision == receipts[0].revision)
    }

    @Test func foregroundInterruptDrainsTheOnlyOwnerAndPreservesPause() throws {
        let work = try RunningFixture()
        let supervisor = try work.start(paused: true)
        let initial = try work.inspect()
        #expect(initial.paused)
        let other = try work.launch().wait()
        #expect(other.status == 1 && other.stdout.isEmpty)
        #expect(try work.inspect().revision == initial.revision)
        try supervisor.interrupt()
        let result = try supervisor.wait()
        #expect(result.status == 0)
        let launch = try Wire.decode(Reply.self, from: result.stdout)
        #expect(launch.kind == .committed && launch.revision == initial.revision)
        let after = try work.start()
        let restored = try work.inspect()
        #expect(restored.paused && restored.revision == initial.revision)
        #expect(try after.wait(stopping: true).status == 0)
    }

    @Test @MainActor func manualStopsAndRejectedStartsNeverRelaunch() async throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let launch = ServiceSupervisor.Launch(reference: fixture.reference, pauseRequest: nil)
        let stopped = ServiceSupervisor()
        let registration = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let stopDuringRead = OSAllocatedUnfairLock(initialState: false)
        let directory = try Fixture().root
        let login = LoginSetup(directory: directory.path, registration: {
            if stopDuringRead.withLock({ $0 }) {
                MainActor.assumeIsolated { stopped.stop(SIGTERM) }
            }
            return registration.withLock { $0 }
        }, register: { _ in
            registration.withLock { $0 = .enabled }
        }, unregister: {
            registration.withLock { $0 = .disabled }
        })
        #expect(try login.configure(["enable", fixture.root.path, fixture.reference.history.uuidString]) == .enabled)
        stopDuringRead.withLock { $0 = true }
        var starts = 0
        let stoppedStatus = try await stopped.supervise(launch, login: login) { _ in
            starts += 1
            return .exit(0)
        } delay: {
            Issue.record("Login validation does not wait for retry")
        }
        #expect(stoppedStatus == 0 && starts == 0)
        for (end, expected) in [(ServiceSupervisor.End.exit(1), Int32(1)),
                                (.signal(SIGTERM), 0), (.signal(SIGINT), 0), (.exit(0), 0)] {
            let status = try await ServiceSupervisor().supervise(launch, login: nil) { _ in end } delay: {
                Issue.record("Unexpected relaunch")
                throw DuskError.held
            }
            #expect(status == expected)
        }
        for number in [SIGINT, SIGTERM] {
            let supervisor = ServiceSupervisor()
            let status = try await supervisor.supervise(launch, login: nil) { _ in
                supervisor.stop(number)
                return .signal(SIGABRT)
            } delay: {
                Issue.record("Shutdown must also suppress recovery")
            }
            #expect(status == 0)
        }
    }

    @Test @MainActor func registrationDoesNotStartOrStopAService() async throws {
        let fixture = try Fixture()
        let portfolio = try fixture.create()
        let original = try portfolio.load()
        let registration = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let directory = fixture.root.path
        let login = LoginSetup(
            directory: try Fixture().root.path, registration: { registration.withLock { $0 } },
            register: { reference in
                #expect(reference == fixture.reference)
                registration.withLock { $0 = .approvalRequired }
            },
            unregister: { registration.withLock { $0 = .disabled } })
        #expect(try login.configure(["status"]) == .disabled)
        #expect(try login.configure(["enable", directory, fixture.reference.history.uuidString]) == .approvalRequired)
        #expect(try login.launch() == nil)
        registration.withLock { $0 = .enabled }
        #expect(try login.configure(["status"]) == .enabled)
        #expect(starts.withLock { $0 } == 0)
        let launch = ServiceSupervisor.Launch(reference: fixture.reference, pauseRequest: nil)
        let status = try await ServiceSupervisor().supervise(launch, login: login) { child async throws -> ServiceSupervisor.End in
            #expect(child.reference == fixture.reference)
            let count = starts.withLock { $0 += 1; return $0 }
            if count == 1 { return .signal(SIGABRT) }
            #expect(try login.configure(["disable"]) == .disabled)
            #expect(try portfolio.load() == original)
            return .exit(0)
        } delay: {}
        #expect(status == 0)
        #expect(starts.withLock { $0 } == 2)
        #expect(try login.launch() == nil)
        #expect(try portfolio.load() == original)
    }

    @Test @MainActor func disablingAfterConfirmedExitPreventsRelaunch() async throws {
        let status = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let fixture = try Fixture()
        _ = try fixture.create()
        let reference = fixture.reference
        let login = LoginSetup(directory: try Fixture().root.path, registration: { status.withLock { $0 } },
                               register: { _ in status.withLock { $0 = .enabled } },
                               unregister: { Issue.record("Unexpected removal") })
        #expect(try login.configure(["enable", reference.directory, reference.history.uuidString]) == .enabled)
        let launch = ServiceSupervisor.Launch(reference: reference, pauseRequest: nil)
        let exit = try await ServiceSupervisor().supervise(launch, login: login) { _ in
            starts.withLock { $0 += 1 }
            return .signal(SIGABRT)
        } delay: {
            status.withLock { $0 = .disabled }
        }
        #expect(exit == 0)
        #expect(starts.withLock { $0 } == 1)
        status.withLock { $0 = .unavailable }
        #expect(throws: DuskError.loginUnavailable) { try login.configure(["disable"]) }
    }

    @Test(.serialized, arguments: [
        RecoveryRegistrationChange.contention, .pending, .corrupt, .changed, .disabled,
        .startupPending, .startupCorrupt, .startupUnavailable, .startupDisabled
    ])
    @MainActor func supervisorRetriesOnlyTransientLoginLockContention(
        _ change: RecoveryRegistrationChange
    ) async throws {
        let fixture = try Fixture()
        _ = try fixture.create()
        let directory = try Fixture().root.path
        let registration = OSAllocatedUnfairLock(initialState: LoginSetup.Status.disabled)
        let login = LoginSetup(
            directory: directory, registration: { registration.withLock { $0 } },
            register: { _ in registration.withLock { $0 = .enabled } },
            unregister: { registration.withLock { $0 = .disabled } })
        #expect(try login.configure(["enable", fixture.root.path, fixture.reference.history.uuidString]) == .enabled)

        let launch = ServiceSupervisor.Launch(reference: fixture.reference, pauseRequest: nil)
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let delays = OSAllocatedUnfairLock(initialState: 0)
        let heldDescriptor = OSAllocatedUnfairLock(initialState: Int32(-1))
        if change == .contention {
            let descriptor = try FileIdentity.openPrivate(directory + "/login.lock", flags: O_RDWR | O_NONBLOCK)
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                throw DuskError.loginUnavailable
            }
            heldDescriptor.withLock { $0 = descriptor }
        } else if change == .startupPending {
            let descriptor = try FileIdentity.openPrivate(
                directory + "/login.json.pending", flags: O_CREAT | O_EXCL | O_WRONLY)
            close(descriptor)
        } else if change == .startupCorrupt {
            try Data("not a portfolio reference".utf8)
                .write(to: URL(fileURLWithPath: directory + "/login.json"), options: [])
        } else if change == .startupUnavailable {
            registration.withLock { $0 = .unavailable }
        } else if change == .startupDisabled {
            registration.withLock { $0 = .disabled }
        }
        defer {
            let descriptor = heldDescriptor.withLock { $0 }
            if descriptor >= 0 {
                _ = flock(descriptor, LOCK_UN)
                close(descriptor)
            }
        }

        var result: Int32?
        var failure: String?
        do {
            let initial: ServiceSupervisor.Launch? = switch change {
            case .contention, .startupPending, .startupCorrupt, .startupUnavailable, .startupDisabled: nil
            default: launch
            }
            result = try await ServiceSupervisor().supervise(initial, login: login) { child in
                #expect(child.reference == launch.reference)
                let count = starts.withLock { value in value += 1; return value }
                return count == 1 ? .signal(SIGABRT) : .exit(0)
            } delay: {
                let count = delays.withLock { value in value += 1; return value }
                switch change {
                case .contention:
                    if count == 1 {
                        let descriptor = heldDescriptor.withLock { value in let saved = value; value = -1; return saved }
                        guard descriptor >= 0 else { throw DuskError.unsafePath }
                        _ = flock(descriptor, LOCK_UN)
                        close(descriptor)
                    } else if count == 2 {
                        let descriptor = try FileIdentity.openPrivate(
                            directory + "/login.lock", flags: O_RDWR | O_NONBLOCK)
                        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                            close(descriptor)
                            throw DuskError.loginUnavailable
                        }
                        heldDescriptor.withLock { $0 = descriptor }
                    } else if count == 3 {
                        let descriptor = heldDescriptor.withLock { value in
                            let saved = value
                            value = -1
                            return saved
                        }
                        guard descriptor >= 0 else { throw DuskError.unsafePath }
                        _ = flock(descriptor, LOCK_UN)
                        close(descriptor)
                    } else {
                        throw DuskError.held
                    }
                case .pending:
                    guard count == 1 else { throw DuskError.held }
                    let descriptor = try FileIdentity.openPrivate(
                        directory + "/login.json.pending", flags: O_CREAT | O_EXCL | O_WRONLY)
                    close(descriptor)
                case .corrupt:
                    guard count == 1 else { throw DuskError.held }
                    try Data("not a portfolio reference".utf8)
                        .write(to: URL(fileURLWithPath: directory + "/login.json"), options: [])
                case .changed:
                    guard count == 1 else { throw DuskError.held }
                    let replacement = try Fixture()
                    _ = try replacement.create()
                    #expect(try login.configure(["disable"]) == .disabled)
                    #expect(try login.configure([
                        "enable", replacement.root.path, replacement.reference.history.uuidString
                    ]) == .enabled)
                case .disabled:
                    guard count == 1 else { throw DuskError.held }
                    registration.withLock { $0 = .disabled }
                case .startupPending, .startupCorrupt, .startupUnavailable, .startupDisabled:
                    Issue.record("Initial login rejection must not retry")
                    throw DuskError.held
                }
            }
        } catch let error as DuskError {
            failure = error.rawValue
        }

        switch change {
        case .contention:
            #expect(failure == nil)
            #expect(result == 0)
            #expect(starts.withLock { $0 } == 2)
            #expect(delays.withLock { $0 } == 3)
        case .pending:
            #expect(failure == DuskError.loginUnavailable.rawValue)
            #expect(starts.withLock { $0 } == 1)
            #expect(delays.withLock { $0 } == 1)
        case .corrupt:
            #expect(failure == DuskError.invalidInput.rawValue)
            #expect(starts.withLock { $0 } == 1)
            #expect(delays.withLock { $0 } == 1)
        case .disabled:
            #expect(failure == nil)
            #expect(result == 0)
            #expect(starts.withLock { $0 } == 1)
            #expect(delays.withLock { $0 } == 1)
        case .changed:
            #expect(failure == nil)
            #expect(result == 0)
            #expect(starts.withLock { $0 } == 1)
            #expect(delays.withLock { $0 } == 1)
        case .startupPending, .startupUnavailable:
            #expect(failure == DuskError.invalidInput.rawValue)
            #expect(starts.withLock { $0 } == 0)
            #expect(delays.withLock { $0 } == 0)
        case .startupCorrupt:
            #expect(failure == DuskError.invalidInput.rawValue)
            #expect(starts.withLock { $0 } == 0)
            #expect(delays.withLock { $0 } == 0)
        case .startupDisabled:
            #expect(failure == nil)
            #expect(result == 0)
            #expect(starts.withLock { $0 } == 0)
            #expect(delays.withLock { $0 } == 0)
        }
    }

    @Test func unbundledServiceExplainsWhySetupIsUnavailable() throws {
        let work = try RepositoryFixture()
        let query = try ControlledProcess(Fixture.executable("dusk"), ["service", "login", "status"],
                                          directory: work.folder, environment: work.environment)
        let result = try query.wait()
        #expect(result.status == 0)
        #expect(String(decoding: result.stdout, as: UTF8.self) == DuskError.loginUnavailable.rawValue + "\n")
    }

    @Test func idleSleepNeedsAllThreeConditionsAndReleasesOnce() {
        let external = OSAllocatedUnfairLock(initialState: false)
        let trace = OSAllocatedUnfairLock(initialState: [String]())
        let control = SleepControl(externalPower: { external.withLock { $0 } }) {
            trace.withLock { $0.append("begin") }
            return { trace.withLock { $0.append("end") } }
        }
        var monitor = SleepControl.Monitor(control)
        monitor.update(enabled: true, active: true)
        external.withLock { $0 = true }
        monitor.update(enabled: true, active: false)
        monitor.update(enabled: false, active: true)
        #expect(trace.withLock { $0 }.isEmpty)
        for release in 0..<3 {
            external.withLock { $0 = true }
            monitor.update(enabled: true, active: true)
            monitor.update(enabled: true, active: true)
            if release == 0 { external.withLock { $0 = false } }
            monitor.update(enabled: release != 1, active: release != 2)
            monitor.update(enabled: false, active: false)
        }
        #expect(trace.withLock { $0 } == ["begin", "end", "begin", "end", "begin", "end"])
    }
}
