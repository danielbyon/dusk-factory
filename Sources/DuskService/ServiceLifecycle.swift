import Clocks
import Dependencies
import DuskInterface
import Foundation

public enum ServiceMain {
    public static func run(_ arguments: [String]) async throws {
        @Dependency(\.uuid) var uuid
        guard arguments.count >= 2 else { throw DuskError.invalidInput }
        let root = arguments[1]
        switch arguments[0] {
        case "init" where arguments.count == 2:
            let reference = PortfolioReference(directory: root, history: uuid())
            try OwnerChannel.validate(reference)
            let request = uuid()
            try announce(reference, request: request)
            let portfolio = try Portfolio(reference, initialize: request)
            guard let receipt = try portfolio.receipt(request) else { throw DuskError.uncertain }
            try output(receipt)
        case "recover-launch" where arguments.count == 4:
            guard let history = UUID(uuidString: arguments[2]),
                  let request = UUID(uuidString: arguments[3]) else { throw DuskError.invalidInput }
            let portfolio = try Portfolio(PortfolioReference(directory: root, history: history))
            guard let receipt = try portfolio.receipt(request) else { throw DuskError.notFound }
            try output(receipt)
        case "start" where arguments.count == 3 || arguments.count == 4:
            guard let history = UUID(uuidString: arguments[2]),
                  arguments.count == 3 || arguments[3] == "--paused" else { throw DuskError.invalidInput }
            let reference = PortfolioReference(directory: root, history: history)
            try OwnerChannel.validate(reference)
            let paused = arguments.count == 4
            let request = uuid()
            if paused { try announce(reference, request: request) }
            let portfolio = try Portfolio(reference)
            if paused { try output(portfolio.startPaused(request: request)) }
            let facts = try portfolio.load()
            let controller = try await withDependencies { values in
                values.bind(portfolio, date: values.date, uuid: uuid)
                if values.context == .live, values.repositoryClient == nil {
                    values.repositoryClient = .live(clock: AnyClock(values.suspendingClock))
                }
            } operation: {
                try await Controller(facts: facts)
            }
            @Dependency(\.makeOperationalLog) var makeLog
            let log = makeLog()
            do {
                try await controller.reconcile()
                log.record(.completed)
            } catch {
                log.record(.failed)
                throw error
            }
            try await OwnerConnection(reference: reference, controller: controller, log: log).serve()
        default:
            throw DuskError.invalidInput
        }
    }

    private static func announce(_ reference: PortfolioReference, request: UUID) throws {
        let message = try Wire.encode(reference)
        try FileHandle.standardError.write(contentsOf: message + Data(" request \(request)\n".utf8))
    }

    private static func output(_ receipt: Reply) throws {
        do {
            try FileHandle.standardOutput.write(contentsOf: Wire.encode(receipt) + Data([10]))
        } catch {
            // The launch receipt already exists, even if the caller lost its output.
            throw DuskError.launchOutput
        }
    }
}
