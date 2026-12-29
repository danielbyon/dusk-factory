import Clocks
import ComposableArchitecture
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

    @Test(arguments: [false, true])
    @MainActor func losingAdmissionKeepsItsReadOnTheSameJob(_ laterEdit: Bool) async throws {
        let id = UUID()
        let (fixture, admission, losing, delayed, admitted) = try prepareAdmissions(id, laterEdit: laterEdit)
        let refresh = delayed.instruction.change
        let edit = try #require(delayed.findings.issueReads.first)
        let last = try #require(losing.findings.issueReads.first)

        // Resume the real effect after observation, then wait for the retry and its receipt.
        let request = try OwnerRequest(command: .admit, input: Wire.encode(admission), requestID: id)
        let replies = OSAllocatedUnfairLock(initialState: [Reply]())
        let job = Job(id: UUID(), caller: OwnerID.current, request: request) { reply in
            replies.withLock { $0.append(reply) }
        }
        let store = TestStore(initialState: Engine.State(committed: admitted, pending: [job.id]), useMainSerialExecutor: false) {
            Engine()
        } withDependencies: {
            fixture.install(in: &$0)
            $0.repositoryClient = RepositoryClient(register: fixture.repository.register, observe: { _, _, _, _ in
                Issue.record("An obsolete admission must stop before another read.")
                throw DuskError.observation
            })
        }
        await store.send(.observed(job, losing, retries: 2))
        await store.receive(\.submitted)
        await store.receive(\.observed)
        await store.receive(\.finished) {
            $0.pending.remove(job.id)
            $0.committed = (try? fixture.records) ?? admitted
        }
        await store.finish()
        let receipt = try #require(try fixture.portfolio.lookup(losing.instruction))
        #expect(replies.withLock { $0 } == [receipt])
        #expect(receipt.kind == .refused && receipt.message == DuskError.stale.rawValue)
        #expect(store.state.committed.tasks == admitted.tasks && store.state.committed.selections == admitted.selections)
        guard case .recorded(let reply, let held) = try fixture.environment.persist(delayed.decide()) else {
            throw DuskError.storage
        }
        #expect(reply.kind == .refused && reply.message == DuskError.stale.rawValue)
        #expect(held.selections[0].observation.issue == (laterEdit ? edit.issue : last.issue))
        #expect(held.tasks[0].baseline?.changes == 1 && held.tasks[0].needsAssessment(held.selections[0]))
        #expect(held.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
        #expect(held.intents.isEmpty && held.uses == admitted.uses && held.grants == admitted.grants)
        #expect(held.authorityRevision == admitted.authorityRevision)
        #expect(try fixture.submit(.admit(admission), id: id) == receipt)
        #expect(try fixture.submit(refresh, id: delayed.instruction.request) == reply)
        #expect(try fixture.records == held)
        #expect(try fixture.portfolio.receipt(id) == receipt)
    }

    private func prepareAdmissions(_ id: UUID, laterEdit: Bool) throws
        -> (AdmissionFixture, Admission, Prepared, Prepared, Records) {
        let fixture = try AdmissionFixture.scripted()
        try fixture.register()
        try fixture.select()
        let admission = try fixture.allowAdmission()
        let winner = try fixture.prepare(.admit(admission))
        let refresh = Change.refresh(Refresh(selection: admission.selection))
        var editor = fixture
        editor.repository = AdmissionFixture.stub(body: "Transient edit")
        let early = try laterEdit ? nil : editor.prepare(refresh)
        let losing = try fixture.prepare(.admit(admission), id: id)
        let delayed = try early ?? editor.prepare(refresh)
        let first = try #require(winner.findings.issueReads.first)
        let edit = try #require(delayed.findings.issueReads.first)
        let last = try #require(losing.findings.issueReads.first)
        try #require(first.issue == last.issue && edit.issue != first.issue)
        try #require(first.order < edit.order && first.order < last.order)
        try #require(edit.order != last.order)
        try #require((edit.order > last.order) == laterEdit)
        guard case .recorded(let ok, let admitted) = try fixture.environment.persist(winner.decide()),
              ok.kind == .committed else { throw DuskError.storage }
        try #require(admitted.tasks.count == 1 && admitted.uses.count == 1 && admitted.intents.isEmpty)
        try #require(admitted.uses.first?.grant == admission.grant)

        return (fixture, admission, losing, delayed, admitted)
    }

    @Test(arguments: ["before load", "after load", "after receipt"], [false, true])
    func resubmittedAdmissionOrdersOverlappingEdits(_ placement: String, _ laterEdit: Bool) throws {
        let disk: Fixture
        let saved: Records
        let receipt: Reply
        let id = UUID()
        do {
            let (fixture, admission, losing, edit, admitted) = try prepareAdmissions(id, laterEdit: laterEdit)
            disk = fixture.fixture
            let request = try OwnerRequest(command: .admit, input: Wire.encode(admission), requestID: id)
            let job = Job(id: UUID(), caller: OwnerID.current, request: request) { _ in }
            let effects = try fixture.environment
            let first = job.decide(losing)
            guard case .stale = try effects.persist(first) else {
                Issue.record("The competing admission must retry.")
                return
            }
            try #require(try fixture.records == admitted)
            let resubmitted = job.retrying(first)
            func commitEdit() throws -> Reply {
                guard case .recorded(let refused, let held) = try effects.persist(edit.decide()) else {
                    throw DuskError.storage
                }
                #expect(refused.kind == .refused && refused.message == DuskError.stale.rawValue)
                #expect(held.tasks[0].needsAssessment(held.selections[0]))
                #expect(held.tasks[0].baseline?.changes == 1)
                return refused
            }
            var other: Reply?
            if placement == "before load" { other = try commitEdit() }
            guard case .observed(let input) = try effects.prepare(resubmitted) else { throw DuskError.storage }
            try #require(input.findings.rejection == .stale && input.findings.issueReads.isEmpty)
            if placement == "after load" { other = try commitEdit() }
            let retry = resubmitted.decide(input)
            var result = try effects.persist(retry)
            if case .stale = result {
                let final = resubmitted.retrying(retry)
                guard case .observed(let next) = try effects.prepare(final) else { throw DuskError.storage }
                result = try effects.persist(final.decide(next))
            }
            guard case .recorded(let refused, _) = result else { throw DuskError.storage }
            receipt = refused
            #expect(receipt.kind == .refused && receipt.message == DuskError.stale.rawValue)
            if placement == "after receipt" { other = try commitEdit() }

            saved = try fixture.records
            let latest = laterEdit ? edit : losing
            #expect(saved.selections[0].observation.issue == latest.findings.issueReads.first?.issue)
            #expect(saved.tasks.count == 1 && saved.tasks[0].needsAssessment(saved.selections[0]))
            #expect(saved.obligations.contains { $0.kind == .reassessment && $0.disposition == .required })
            #expect(saved.uses == admitted.uses && saved.grants == admitted.grants && saved.intents.isEmpty)
            #expect(saved.authorityRevision == admitted.authorityRevision && saved.revision == admitted.revision + 2)
            #expect(try fixture.submit(.admit(admission), id: id) == receipt)
            #expect(try fixture.submit(edit.instruction.change, id: edit.instruction.request) == other)
            #expect(try fixture.records == saved)
        }
        let reopened = try AdmissionFixture(disk)
        #expect(try reopened.records == saved)
        #expect(try reopened.portfolio.receipt(id) == receipt)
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
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)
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

    @Test(.timeLimit(.minutes(1))) @MainActor
    func monitorBacksOffUntilRecoveryAndStopsOnCancellation() async throws {
        let fixture = try AdmissionFixture()
        let facts = try fixture.records
        let store = Store(initialState: Engine.State(committed: facts)) { Engine() } withDependencies: {
            fixture.install(in: &$0)
            $0.executionClient = nil
        }
        let clock = TestClock<Duration>()
        let (waits, signal) = AsyncStream<(Duration, TestClock<Duration>.Instant)>.makeStream()
        let monitor = Task { @MainActor in
            defer { signal.finish() }
            var scans = 0
            var cancelled = false
            await Controller.poll {
                scans += 1
                return store.storageFailures
            } sleep: { delay in
                let deadline = clock.now.advanced(by: delay)
                signal.yield((delay, deadline))
                do { try await clock.sleep(until: deadline) }
                catch {
                    cancelled = error is CancellationError
                    throw error
                }
            }
            return (scans, cancelled)
        }
        defer { monitor.cancel() }

        var iterator = waits.makeAsyncIterator()
        let intervals = [200, 400, 800, 1600, 3200, 6400, 6400, 200]
        for (step, milliseconds) in intervals.enumerated() {
            let (delay, deadline) = try #require(await iterator.next())
            try #require(delay == .milliseconds(milliseconds))
            guard step < intervals.count - 1 else { break }
            store.send(.scanned(step == intervals.count - 2 ? facts : nil, .monitor))
            // Move past the announced deadline even if the sleeper has yet to register.
            await clock.advance(to: deadline.advanced(by: .nanoseconds(1)))
        }
        monitor.cancel()
        let (scans, cancelled) = await monitor.value
        #expect(cancelled && scans == intervals.count)
        #expect(store.storageFailures == 0)
        #expect(try fixture.records == facts)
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
