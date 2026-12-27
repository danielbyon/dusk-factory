import DuskInterface
@testable import DuskService
import Foundation
import Testing
import os

@Suite struct LifecycleControls {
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
        let reference = PortfolioReference(directory: "/disposable", history: UUID())
        let launch = ServiceSupervisor.Launch(reference: reference, pauseRequest: nil)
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
            status: { registration.withLock { $0 } }, load: { fixture.reference },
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
        let status = OSAllocatedUnfairLock(initialState: LoginSetup.Status.enabled)
        let starts = OSAllocatedUnfairLock(initialState: 0)
        let reference = PortfolioReference(directory: "/disposable", history: UUID())
        let login = LoginSetup(status: { status.withLock { $0 } }, load: { reference },
                               register: { _ in Issue.record("Unexpected registration") },
                               unregister: { Issue.record("Unexpected removal") })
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
