import ComposableArchitecture
import Dependencies
import DuskInterface
import Foundation

/// A client can disconnect without cancelling an accepted request. The reply closure is
/// process-local. Durable identity and recovery live in the receipt, independent of this job.
struct Job: Sendable {
    let id: UUID
    let caller: String
    let request: OwnerRequest
    let reply: @Sendable (Reply) -> Void
    private(set) var retryReads: [UUID: IssueRead.Batch] = [:]
    private(set) var priorComparison: RankingAttempt?
    private(set) var earlierComparison: RankingAttempt?

    /// A retry may stop at a precondition or reach only some of the original
    /// issues. Keep each selection's last batch with its own comparison baseline.
    func retrying(_ proposal: Proposal) -> Self {
        var next = self
        // The reducer allows two retries. Each can carry its own unsettled
        // comparison, never a prior winner or a grant use.
        if let comparison = proposal.comparisonForRetry {
            next.earlierComparison = proposal.priorComparison
            next.priorComparison = comparison
        } else {
            next.earlierComparison = proposal.earlierComparison
            next.priorComparison = proposal.priorComparison
        }
        let input = proposal.input
        for selection in input.current.selections where proposal.confirmations[selection.id]?.samples != nil {
            guard let baseline = selection.observation.issue else { continue }
            let samples = input.findings.issueReads.filter { $0.matches(selection) }.map {
                IssueRead(repository: $0.repository, issue: $0.issue, order: $0.order)
            }
            next.retryReads[selection.id] = .init(
                target: selection.target, baseline: baseline, revision: input.current.revision,
                time: input.time, samples: samples)
        }
        return next
    }

    func decide(_ input: Prepared) -> Proposal {
        var proposal = input.decide()
        proposal.retryReads = retryReads.filter { proposal.confirmations[$0.key]?.samples == nil }
        // Only the fresh observation participates in ranking. Settle earlier
        // disputes individually after the current decision is complete.
        let pending = [earlierComparison, priorComparison].compactMap { $0?.remaining(after: input) }
        proposal.priorComparison = pending.last
        proposal.earlierComparison = pending.dropLast().last
        return proposal
    }
}

private enum PortfolioKey: DependencyKey {
    static let liveValue: Portfolio? = nil
    static let testValue: Portfolio? = nil
}

private enum RepositoryKey: DependencyKey {
    static let liveValue: RepositoryClient? = nil
    static let testValue: RepositoryClient? = nil
}

extension DependencyValues {
    fileprivate var servicePortfolio: Portfolio? { self[PortfolioKey.self] }

    var repositoryClient: RepositoryClient? {
        get { self[RepositoryKey.self] }
        set { self[RepositoryKey.self] = newValue }
    }

    /// Opening the database and acquiring ownership precede composition. Require the
    /// generators here so a test cannot silently inherit system time or random IDs.
    mutating func bind(_ portfolio: Portfolio, date: DateGenerator, uuid: UUIDGenerator) {
        self[PortfolioKey.self] = portfolio
        self.date = date
        self.uuid = uuid
    }
}

/// Capture the store's dependencies before entering the blocking queue. The writer
/// needs a fresh wall-clock reading even when preparation started much earlier.
struct RequestEffects: Sendable {
    let portfolio: Portfolio
    private let repository: RepositoryClient
    let execution: ExecutionClient?
    let observer: DispatchObserver
    let now: @Sendable () -> Int64
    let uuid: UUIDGenerator

    init() throws {
        @Dependency(\.servicePortfolio) var bound
        @Dependency(\.repositoryClient) var client
        @Dependency(\.date) var date
        @Dependency(\.uuid) var ids
        guard let bound else { throw DuskError.storage }
        guard let client else { throw DuskError.observation }
        @Dependency(\.executionClient) var clientForExecution
        @Dependency(\.dispatchObserver) var observerForDispatch
        execution = clientForExecution
        observer = observerForDispatch
        portfolio = bound
        repository = client
        now = { [date] in Int64(date.now.timeIntervalSince1970) }
        uuid = ids
    }

    enum Input: Sendable {
        case reply(Reply)
        case observed(Prepared)
    }

    func prepare(_ job: Job) throws -> Input {
        guard job.request.input.count <= Wire.inputLimit else { throw DuskError.invalidInput }
        if job.request.command.readsOnly {
            return .reply(try portfolio.inspect(job.request, caller: job.caller, time: now()))
        }
        guard let id = job.request.requestID else { throw DuskError.invalidInput }
        let instruction = try Instruction(caller: job.caller, request: id, change: Change(job.request))
        // Check historical disposition before any observation or evaluation of current authority.
        let current: Records
        do {
            if let original = try portfolio.lookup(instruction) { return .reply(original) }
            current = try portfolio.load()
        } catch DuskError.conflict {
            throw DuskError.conflict
        } catch {
            portfolio.handoff.failed(instruction)
            throw instruction.change.restrictive ? DuskError.uncertain : DuskError.storage
        }
        let findings = repository.discover(instruction, in: current, portfolio: portfolio.reference, at: now())
        var input = Prepared(
            instruction: instruction, current: current, findings: findings, time: now(),
            newID: uuid(), operation: uuid())
        let scope: ScratchScope? = switch instruction.change {
        case .authorizeAssignment(let grant): grant.scope.scratch
        case .replaceAssignment(let replacement): replacement.permission.scope.scratch
        default: nil
        }
        if let scope, execution?.permitsScratch(scope) == true { input.permittedScratch = scope }
        return .observed(input)
    }

    func persist(_ proposal: Proposal) throws -> Commit {
        do {
            return try portfolio.commit(proposal, now: now, observer: observer)
        } catch DuskError.conflict {
            throw DuskError.conflict
        } catch {
            // The call may have lost its return after a successful commit. Do not repeat the
            // write on an unknown outcome, even if the current view looks unchanged.
            if let reply = try? portfolio.lookup(proposal.input.instruction) {
                // The receipt establishes the decision independently of the current view.
                guard let facts = try? portfolio.load() else { return .recovered(reply) }
                return .recorded(reply, facts)
            }
            if (try? portfolio.load()) == nil { portfolio.handoff.failed(proposal.input.instruction) }
            throw DuskError.uncertain
        }
    }

    var dispatch: DispatchEffects? {
        guard let execution else { return nil }
        return DispatchEffects(portfolio: portfolio, client: execution, observer: observer, now: now, uuid: uuid)
    }

    func scan() throws -> Records {
        // Resolve local writes in their original identities before the probe
        // can reopen dispatch. Recovery never contacts the receiver.
        let generation = portfolio.handoff.generation
        for restriction in portfolio.handoff.pending {
            let snapshot = try portfolio.database.read { db in
                try portfolio.verifyOwnership(db)
                let records = try portfolio.readRecords(db)
                try portfolio.validateRecovery(records, in: db)
                return records
            }
            let prepared = Prepared(instruction: restriction, current: snapshot, findings: Findings(),
                                    time: now(), newID: uuid(), operation: uuid())
            _ = try persist(prepared.decide())
        }
        for pending in portfolio.handoff.pendingObservations {
            try portfolio.observe(pending.key.attempt, pending.input, request: pending.request, time: pending.time, now: now)
        }
        return try portfolio.handoff.reconciled(through: generation, in: portfolio) ?? portfolio.load()
    }
}

/// Subprocess waits and synchronous SQLite operations run on a blocking queue, away from
/// the main actor and Swift's cooperative executor.
func blocking<T: Sendable>(_ work: @Sendable @escaping () throws -> T) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
            continuation.resume(with: Result(catching: work))
        }
    }
}

@Reducer
struct Engine {
    @ObservableState
    struct State: Equatable {
        var committed: Records
        var pending: Set<UUID> = []
        var enabled = false
        var scanning = false
        var pendingNotification: DiscoveryTrigger?
        var observing = Set<UUID>()
        var controlling = Set<UUID>()
        var cursor = 0
        var controlCursor = 0
        var suspended = false
        var storageFailures = 0

        // Retry failed controls behind peers that have not had a turn yet.
        mutating func controlBatch(_ waiting: [UUID]) -> [UUID] {
            guard !waiting.isEmpty, controlling.count < 4 else { return [] }
            var next: [UUID] = []
            for _ in waiting.indices {
                let index = controlCursor % waiting.count
                controlCursor = (index + 1) % waiting.count
                let id = waiting[index]
                if controlling.insert(id).inserted { next.append(id) }
                if controlling.count == 4 { break }
            }
            return next
        }

        mutating func accept(_ records: Records?) {
            if let records, records.history == committed.history, records.revision > committed.revision {
                committed = records
            }
        }
    }

    enum Action {
        case submitted(Job, retries: Int)
        case observed(Job, Prepared, retries: Int)
        case finished(UUID, Records?, receipt: Reply? = nil)
        case ready
        case discover
        case scanned(Records?, DiscoveryTrigger)
        case dispatched(UUID, Records?)
        case controlled(UUID, Records?)
        case shutdown
    }

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .submitted(let job, let retries):
                state.pending.insert(job.id)
                return .run { send in
                    do {
                        let effects = try RequestEffects()
                        switch try await blocking({ try effects.prepare(job) }) {
                        case .reply(let reply):
                            await send(.finished(job.id, nil))
                            job.reply(reply)
                        case .observed(let input):
                            await send(.observed(job, input, retries: retries))
                        }
                    } catch {
                        await send(.finished(job.id, nil))
                        job.reply(Self.failure(error, for: job))
                    }
                }
            case .observed(let job, let input, let retries):
                let proposal = job.decide(input)
                return .run { send in
                    do {
                        let effects = try RequestEffects()
                        switch try await blocking({ try effects.persist(proposal) }) {
                        case .stale where retries > 0:
                            await send(.submitted(job.retrying(proposal), retries: retries - 1))
                        case .stale:
                            throw DuskError.stale
                        case .recovered(let receipt):
                            await send(.finished(job.id, nil))
                            job.reply(receipt)
                        case .recorded(let receipt, let facts):
                            await send(.finished(job.id, facts, receipt: receipt))
                            job.reply(receipt)
                        }
                    } catch {
                        await send(.finished(job.id, nil))
                        job.reply(Self.failure(error, for: job))
                    }
                }
            case .finished(let id, let committed, let receipt):
                state.pending.remove(id)
                state.accept(committed)
                guard state.enabled, committed != nil, let request = receipt?.requestID,
                      let revision = receipt?.revision else { return .none }
                return Self.scan(&state, .notification(request: request, revision: revision))
            case .ready:
                state.enabled = true
                return Self.scan(&state, .startup)
            case .discover:
                return Self.scan(&state, .monitor)
            case .scanned(let snapshot, let trigger):
                state.scanning = false
                let pending = state.pendingNotification
                state.pendingNotification = nil
                guard let snapshot, snapshot.history == state.committed.history else {
                    state.storageFailures = min(state.storageFailures + 1, 5)
                    return .none
                }
                state.storageFailures = 0
                state.accept(snapshot)
                guard !state.suspended, let effects = try? RequestEffects().dispatch else { return .none }
                let work = Self.schedule(&state, effects: effects, trigger: trigger)
                guard let pending else { return work }
                return .merge(work, Self.scan(&state, pending))
            case .dispatched(let id, let committed):
                state.observing.remove(id)
                state.accept(committed)
                return .none
            case .controlled(let id, let committed):
                state.controlling.remove(id)
                state.accept(committed)
                return .none
            case .shutdown:
                state.suspended = true
                return .none
            }
        }
    }

    private static func scan(_ state: inout State, _ trigger: DiscoveryTrigger) -> Effect<Action> {
        guard !state.suspended else { return .none }
        if state.scanning {
            // A read already in flight may predate the commit. One follow-up
            // scan covers the queued notifications without relabeling that read.
            if case .notification = trigger { state.pendingNotification = trigger }
            return .none
        }
        state.scanning = true
        return .run { send in
            let effects = try RequestEffects()
            do {
                let facts = try await blocking { try effects.scan() }
                await send(.scanned(facts, trigger))
            } catch {
                effects.portfolio.handoff.failed()
                await send(.scanned(nil, trigger))
            }
        }
    }

    // A wake, a receipt and the periodic omission check all arrive here.
    // Bound concurrent observations and rotate the scan past unavailable peers.
    private static func schedule(
        _ state: inout State, effects: DispatchEffects, trigger: DiscoveryTrigger
    ) -> Effect<Action> {
        let facts = state.committed
        var work: [Effect<Action>] = []
        // A receiver can withhold its ordinary reply. Keep a separate bounded
        // path for controls so the outstanding observation cannot block Stop.
        let waiting = facts.dispatch.attempts.filter(facts.requiresControl).map(\.id)
        for id in state.controlBatch(waiting) {
            work.append(.run { send in
                let next = try? await blocking { try effects.reconcile(id, controlOnly: true) }
                await send(.controlled(id, next))
            })
        }
        let pending = facts.dispatch.attempts.filter { attempt in
            facts.dispatch.needsInspection(attempt) && !facts.requiresControl(attempt)
                && !state.observing.contains(attempt.id) && !state.controlling.contains(attempt.id)
        }
        if !pending.isEmpty {
            let start = state.cursor % pending.count
            let ordered = Array(pending[start...]) + pending[..<start]
            for attempt in ordered.prefix(max(0, 4 - state.observing.count)) {
                let id = attempt.id
                state.observing.insert(id)
                state.cursor &+= 1
                work.append(.run { send in
                    let next = try? await blocking { try effects.reconcile(id) }
                    await send(.dispatched(id, next))
                })
            }
        }
        if state.observing.count < 8, let blocked = effects.portfolio.handoff.blockedStarts,
           let plan = try? facts.nextClaim(at: effects.now(), id: effects.uuid(), capacity: effects.client.capacity,
                                           excluding: blocked, avoiding: effects.portfolio.handoff.pendingWriters,
                                           supports: effects.client.supports) {
            let id = plan.attempt.id
            state.observing.insert(id)
            work.append(.run { send in
                let next = try? await blocking { try effects.start(plan, trigger: trigger) }
                await send(.dispatched(id, next))
            })
        }
        return .merge(work)
    }

    private static func failure(_ error: any Error, for job: Job) -> Reply {
        let problem = error as? DuskError ?? .storage
        return Reply(problem == .uncertain ? .uncertain : .refused, problem.rawValue,
                     requestID: job.request.requestID)
    }
}

@MainActor
final class Controller {
    private let store: StoreOf<Engine>
    private let uuid: UUIDGenerator
    nonisolated let handoff: HandoffGate
    private let clock: any Clock<Duration>
    private let hasReceiver: Bool
    private let sleepControl: SleepControl

    init(facts: Records) throws {
        let effects = try RequestEffects()
        guard effects.portfolio.reference.history == facts.history else { throw DuskError.wrongHistory }
        @Dependency(\.continuousClock) var elapsed
        @Dependency(\.sleepControl) var power
        sleepControl = power
        clock = elapsed
        hasReceiver = effects.execution != nil
        handoff = effects.portfolio.handoff
        uuid = effects.uuid
        store = Store(initialState: Engine.State(committed: facts)) { Engine() }
    }

    func submit(_ request: OwnerRequest, caller: String) async -> Reply {
        await withCheckedContinuation { continuation in
            let job = Job(id: uuid(), caller: caller, request: request) { continuation.resume(returning: $0) }
            store.send(.submitted(job, retries: 2))
        }
    }

    func discover() { store.send(.discover) }

    func monitor() async {
        var power = SleepControl.Monitor(sleepControl)
        defer { power.update(enabled: false, active: false) }
        if hasReceiver { store.send(.ready) }
        await Self.poll {
            guard !store.suspended else { return nil }
            if hasReceiver || !handoff.available { discover() }
            let facts = store.committed
            let active = facts.dispatch.attempts.contains {
                $0.active && $0.terminal == nil && $0.contact == .connected
            }
            power.update(enabled: facts.appliedSettings?.preventIdleSleep == true, active: active && handoff.available)
            return store.storageFailures
        } sleep: { delay in
            try await clock.sleep(for: delay)
        }
    }

    /// Recompute the delay after each scan. Cancellation while waiting must
    /// end the monitor before it can start another scan.
    static func poll(scan: () -> Int?, sleep: (Duration) async throws -> Void) async {
        while !Task.isCancelled, let failures = scan() {
            do { try await sleep(.milliseconds(200 << failures)) }
            catch { break }
        }
    }

    func shutdown() async {
        store.send(.shutdown)
        while store.scanning || !store.observing.isEmpty || !store.controlling.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Scan selections rather than the outbox. A review with no assignment permission has
    /// an open obligation and no intent, and must remain discoverable after every restart.
    func reconcile() async throws {
        for selection in store.committed.selections {
            let input = try Wire.encode(Refresh(selection: selection.id))
            let request = OwnerRequest(command: .refresh, input: input, requestID: uuid())
            let reply = await submit(request, caller: OwnerID.reconciler)
            // Recovery of a durable receipt alone cannot establish that the
            // controller has the facts it needs to finish startup.
            guard let revision = reply.revision, store.committed.revision >= revision else {
                throw DuskError.storage
            }
        }
    }
}
