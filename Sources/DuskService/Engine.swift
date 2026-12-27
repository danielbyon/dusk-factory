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
    let now: @Sendable () -> Int64
    let uuid: UUIDGenerator

    init() throws {
        @Dependency(\.servicePortfolio) var bound
        @Dependency(\.repositoryClient) var client
        @Dependency(\.date) var date
        @Dependency(\.uuid) var ids
        guard let bound else { throw DuskError.storage }
        guard let client else { throw DuskError.observation }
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
        if let original = try portfolio.lookup(instruction) { return .reply(original) }
        let current = try portfolio.load()
        let findings = repository.discover(instruction, in: current, portfolio: portfolio.reference, at: now())
        return .observed(Prepared(
            instruction: instruction, current: current, findings: findings, time: now(),
            newID: uuid(), operation: uuid()))
    }

    func persist(_ proposal: Proposal) throws -> Commit {
        do {
            return try portfolio.commit(proposal, now: now)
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
            throw DuskError.uncertain
        }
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
    }

    enum Action {
        case submitted(Job, retries: Int)
        case observed(Job, Prepared, retries: Int)
        case finished(UUID, Records?)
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
                            await send(.finished(job.id, facts))
                            job.reply(receipt)
                        }
                    } catch {
                        await send(.finished(job.id, nil))
                        job.reply(Self.failure(error, for: job))
                    }
                }
            case .finished(let id, let committed):
                state.pending.remove(id)
                if let committed, committed.history == state.committed.history,
                   committed.revision > state.committed.revision {
                    state.committed = committed
                }
                return .none
            }
        }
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

    init(facts: Records) throws {
        let effects = try RequestEffects()
        guard effects.portfolio.reference.history == facts.history else { throw DuskError.wrongHistory }
        uuid = effects.uuid
        store = Store(initialState: Engine.State(committed: facts)) { Engine() }
    }

    func submit(_ request: OwnerRequest, caller: String) async -> Reply {
        await withCheckedContinuation { continuation in
            let job = Job(id: uuid(), caller: caller, request: request) { continuation.resume(returning: $0) }
            store.send(.submitted(job, retries: 2))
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
