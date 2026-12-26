import Clocks
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation
import Testing
import os

@Suite struct Frameworks {
    @Test @MainActor func missingOrMismatchedBindingsFailBeforeUse() throws {
        let first = try AdmissionFixture()
        let other = try AdmissionFixture()
        let before = try first.records
        #expect(throws: DuskError.storage) { try RequestEffects() }
        withDependencies {
            $0.bind(first.portfolio, date: .constant(.distantPast), uuid: .incrementing)
        } operation: {
            #expect(throws: DuskError.observation) { try RequestEffects() }
        }
        withDependencies(first.install) {
            #expect(throws: DuskError.wrongHistory) { try Controller(facts: other.records) }
        }
        #expect(try first.records == before)
    }

    @Test func simultaneousStoresKeepTheirBindingsThroughReconciliation() async throws {
        // Both reads must reach the blocking queue before either can return.
        let reads = DispatchGroup()
        reads.enter()
        reads.enter()
        async let left: Void = exerciseStore(seed: 10, barrier: reads)
        async let right: Void = exerciseStore(seed: 30, barrier: reads)
        _ = try await (left, right)
    }

    @MainActor private func exerciseStore(seed: Int, barrier: DispatchGroup) async throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let grant = try fixture.delegate([AdmissionFixture.item])
        let choice = try Choice(expected: fixture.expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: UUID())
        let counter = OSAllocatedUnfairLock(initialState: 0)
        let ids = UUIDGenerator.incrementing
        for _ in 0..<seed { _ = ids() }
        let controller = try withDependencies {
            $0.bind(fixture.portfolio, date: .constant(Date(timeIntervalSince1970: Double(seed + 100))), uuid: ids)
            $0.repositoryClient = RepositoryClient(
                register: fixture.repository.register, observe: { project, candidate, projects, progress in
                    let n = counter.withLock { $0 += 1; return $0 }
                    if n == 1 {
                        barrier.leave()
                        guard barrier.wait(timeout: .now() + 5) == .success else { throw DuskError.observation }
                    }
                    let source = AdmissionFixture.stub(title: "Read \(seed)/\(n)")
                    return try source.observe(project, candidate, projects, &progress)
                })
        } operation: {
            try Controller(facts: fixture.records)
        }

        // The caller has already left the override scope when the store handles the job.
        let reply = await controller.submit(request, caller: OwnerID.current)
        try #require(reply.kind == .committed)
        let choiceID = UUID(seed + 1)
        #expect(reply.reference == choiceID.uuidString)
        #expect(try fixture.selection.selectedAt == Int64(seed + 100))
        #expect(try fixture.records.uses.map(\.grant) == [grant])
        try await controller.reconcile()
        let scan = try Instruction(caller: OwnerID.reconciler, request: UUID(seed + 3),
                                   change: .refresh(Refresh(selection: choiceID)))
        #expect(try fixture.portfolio.lookup(scan)?.kind == .committed)
        let digest = IssueDigest.fingerprint(title: "Read \(seed)/2", body: "Terms")
        #expect(try fixture.selection.observation.issue?.digest == digest)
        let snapshot = try fixture.records
        #expect(await controller.submit(request, caller: OwnerID.current) == reply)
        #expect(counter.withLock { $0 } == 2)
        #expect(try fixture.records == snapshot)
    }

    @Test @MainActor func staleRetryReusesTheSameScopedClients() async throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let grant = try fixture.delegate([AdmissionFixture.item])
        let choice = try Choice(expected: fixture.expected, project: "review", grant: grant)
        let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: UUID())
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let controller = try withDependencies {
            fixture.install(in: &$0)
            $0.repositoryClient = RepositoryClient(
                register: fixture.repository.register, observe: { project, candidate, projects, progress in
                    let n = reads.withLock { $0 += 1; return $0 }
                    if n == 1 {
                        let refusal = try fixture.submit(.refresh(Refresh(selection: UUID())))
                        try #require(refusal.kind == .refused)
                    }
                    let source = AdmissionFixture.stub(title: "Attempt \(n)")
                    return try source.observe(project, candidate, projects, &progress)
                })
        } operation: {
            try Controller(facts: fixture.records)
        }

        let reply = await controller.submit(request, caller: OwnerID.current)
        try #require(reply.kind == .committed)
        #expect(reads.withLock { $0 } == 2)
        #expect(try fixture.selection.id == UUID(3))
        #expect(try fixture.selection.selectedAt == fixture.time)
        let second = IssueDigest.fingerprint(title: "Attempt 2", body: "Terms")
        #expect(try fixture.selection.observation.issue?.digest == second)
        #expect(try fixture.records.uses.map(\.grant) == [grant])
        #expect(await controller.submit(request, caller: OwnerID.current) == reply)
        #expect(reads.withLock { $0 } == 2)
    }

    @Test @MainActor func permissionExpiresAtTheWriter() async throws {
        let fixture = try AdmissionFixture()
        try fixture.register()
        let grant = try fixture.delegate([AdmissionFixture.item], until: 102)
        let choice = try Choice(expected: fixture.expected, project: "review", grant: grant)
        let id = UUID()
        let request = try OwnerRequest(command: .select, input: Wire.encode(choice), requestID: id)
        // Discovery starts at 100, preparation finishes at 101 and the writer sees 102.
        let epoch = OSAllocatedUnfairLock(initialState: 100)
        let controller = try withDependencies {
            fixture.install(in: &$0)
            $0.date = DateGenerator {
                epoch.withLock { tick in
                    defer { tick += 1 }
                    return Date(timeIntervalSince1970: Double(tick))
                }
            }
        } operation: {
            try Controller(facts: fixture.records)
        }
        let reply = await controller.submit(request, caller: OwnerID.current)
        #expect(reply.kind == .refused && reply.message == DuskError.authority.rawValue)
        #expect(try fixture.portfolio.receipt(id) == reply)
        #expect(try fixture.records.uses.isEmpty)
        #expect(try fixture.records.selections.isEmpty)
        let final = epoch.withLock { $0 }
        #expect(final >= 103)
        #expect(await controller.submit(request, caller: OwnerID.current) == reply)
        #expect(epoch.withLock { $0 } == final)
    }

    @Test func pollsAndExitShareOneAwakeTimeBudget() async throws {
        let fixture = try AdmissionFixture()
        let clock = TestClock<Duration>()
        let wall = OSAllocatedUnfairLock(initialState: 100.0)
        let (effects, elapsed) = try withDependencies {
            fixture.install(in: &$0)
            $0.date = DateGenerator { Date(timeIntervalSince1970: wall.withLock { $0 }) }
            $0.suspendingClock = clock
        } operation: {
            @Dependency(\.suspendingClock) var suspended
            return (try RequestEffects(), AnyClock(suspended))
        }
        let start = DispatchTime.now()
        var deadline = ObservationDeadline(clock: elapsed, milliseconds: 20_000, start: start)
        let absolute = start + .seconds(20)
        #expect(effects.now() == 100)
        wall.withLock { $0 = 500 }
        #expect(effects.now() == 500)
        #expect(try deadline.exitLimit(at: start) == absolute)
        wall.withLock { $0 = 50 }
        await clock.advance(by: .seconds(18))
        #expect(effects.now() == 50)
        let tick = start + .seconds(18)
        let remaining = try deadline.pollMilliseconds(at: tick)
        #expect((2000...2001).contains(remaining))
        // Even a frozen test clock cannot renew a wait after an interrupted poll.
        #expect(try deadline.exitLimit(at: tick + .seconds(1)) == absolute)
        #expect(throws: DuskError.observation) { try deadline.exitLimit(at: absolute) }

        var short = ObservationDeadline(clock: AnyClock(clock), milliseconds: 800, start: start)
        await clock.advance(by: .milliseconds(750))
        let timeout = try short.pollMilliseconds(at: start)
        #expect((50...51).contains(timeout))
        #expect(try short.exitLimit(at: start + .milliseconds(10)) == start + .milliseconds(50))
        await clock.advance(by: .milliseconds(50))
        #expect(throws: DuskError.observation) { try short.pollMilliseconds(at: start) }
        #expect(throws: DuskError.observation) { try short.exitLimit(at: start) }
    }

    @Test func toolOutputBoundIncludesExactlyFourMiB() throws {
        let fixture = try RepositoryFixture()
        let tools = try fixture.tools
        try fixture.write("gh", """
            #!/bin/sh
            printf '%s' "$$" > "$HOME/emitter"
            exec /usr/bin/head -c "$1" /dev/zero
            """, mode: 0o700)
        let size = 4 * 1024 * 1024
        let bytes = try tools.run(tools.gh, [String(size)])
        #expect(bytes.count == size)
        #expect(throws: DuskError.observation) { try tools.run(tools.gh, [String(size + 1)]) }
        let pid = try #require(Int32(fixture.read("emitter")))
        #expect(kill(pid, 0) == -1)
        #expect(errno == ESRCH)
    }

    @Test func closedOutputDoesNotEndTheExitWait() throws {
        let fixture = try RepositoryFixture()
        let tools = try fixture.tools
        try fixture.write("gh", """
            #!/bin/sh
            printf '%s' "$$" > "$HOME/waiting"
            exec 1>&-
            exec /bin/sleep 8
            """, mode: 0o700)
        let start = SuspendingClock.now
        #expect(throws: DuskError.observation) { try tools.run(tools.gh, [], timeoutMilliseconds: 500) }
        let elapsed = SuspendingClock.now - start
        #expect(elapsed >= .milliseconds(450) && elapsed < .seconds(6))
        let pid = try #require(Int32(fixture.read("waiting")))
        #expect(kill(pid, 0) == -1)
        #expect(errno == ESRCH)
    }

    @Test func inheritedPipeCannotExtendTheRead() async throws {
        let fixture = try RepositoryFixture()
        let tools = try fixture.tools
        // The parent exits successfully. The short-lived descendant retains stdout
        // and exits on its own. Observe both lifetimes without signalling either PID.
        try fixture.write("gh", """
            #!/bin/sh
            printf '%s' "$$" > "$HOME/parent"
            /bin/sleep 2 &
            printf '%s' "$!" > "$HOME/writer"
            exit 0
            """, mode: 0o700)
        #expect(throws: DuskError.observation) { try tools.run(tools.gh, [], timeoutMilliseconds: 500) }
        let parent = try #require(Int32(fixture.read("parent")))
        let writer = try #require(Int32(fixture.read("writer")))
        #expect(kill(parent, 0) == -1)
        #expect(errno == ESRCH)
        #expect(kill(writer, 0) == 0)
        let clock = SuspendingClock()
        let cutoff = clock.now + .seconds(5)
        while kill(writer, 0) == 0 && clock.now < cutoff {
            try await clock.sleep(for: .milliseconds(20))
        }
        #expect(kill(writer, 0) == -1)
        #expect(errno == ESRCH)
    }
}
