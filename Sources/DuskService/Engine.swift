import ComposableArchitecture
import DuskInterface
import Foundation

/// A client can disconnect without cancelling an accepted request. The reply closure is
/// process-local. Durable identity and recovery live in the receipt, independent of this job.
struct Job: Sendable {
    let id: UUID
    let caller: String
    let request: OwnerRequest
    let reply: @Sendable (Reply) -> Void
}

struct EngineEnvironment: Sendable {
    let portfolio: Portfolio
    let repository: RepositoryClient
    var now: @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }
    var uuid: @Sendable () -> UUID = { UUID() }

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
                return .recorded(reply, try portfolio.load())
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

    let environment: EngineEnvironment

    var body: some ReducerOf<Self> {
        Reduce { state, action in
            switch action {
            case .submitted(let job, let retries):
                state.pending.insert(job.id)
                return .run { [environment] send in
                    do {
                        switch try await blocking({ try environment.prepare(job) }) {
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
                let proposal = input.decide()
                return .run { [environment] send in
                    do {
                        switch try await blocking({ try environment.persist(proposal) }) {
                        case .stale where retries > 0:
                            await send(.submitted(job, retries: retries - 1))
                        case .stale:
                            throw DuskError.stale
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
    private let uuid: @Sendable () -> UUID

    init(_ environment: EngineEnvironment, facts: Records) {
        store = Store(initialState: Engine.State(committed: facts)) { Engine(environment: environment) }
        uuid = environment.uuid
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
            guard reply.revision != nil else { throw DuskError.storage }
        }
    }
}
