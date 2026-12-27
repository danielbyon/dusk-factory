import Clocks
import Dependencies
import DuskInterface
import Foundation

public enum ServiceMain {
    /// Only the child opens the portfolio. The supervisor retains the exact
    /// paused-start request so a restart can recover its original receipt.
    package static func foreground(_ arguments: [String]) async throws -> Int32 {
        if arguments.isEmpty {
            guard LoginSetup.mac.status() != .unavailable else { throw DuskError.invalidInput }
            guard let reference = try LoginSetup.mac.launch() else { return 0 }
            return try await ServiceSupervisor().run(.init(reference: reference, pauseRequest: nil), login: .mac)
        }
        if arguments.first == "start" {
            guard arguments.count == 3 || arguments.count == 4 && arguments[3] == "--paused",
                  let history = UUID(uuidString: arguments[2]) else { throw DuskError.invalidInput }
            let reference = PortfolioReference(directory: arguments[1], history: history)
            try OwnerChannel.validate(reference)
            @Dependency(\.uuid) var uuid
            let request = arguments.count == 4 ? uuid() : nil
            if let request { try announce(reference, request: request) }
            return try await ServiceSupervisor().run(.init(reference: reference, pauseRequest: request), login: nil)
        }
        if arguments.first == "own" {
            // Do not inherit the supervisor's ignored signals during startup.
            signal(SIGINT, SIG_DFL)
            signal(SIGTERM, SIG_DFL)
            guard arguments.count == 3 || arguments.count == 4 else { throw DuskError.invalidInput }
            let request = arguments.count == 4 ? UUID(uuidString: arguments[3]) : nil
            guard arguments.count == 3 || request != nil else { throw DuskError.invalidInput }
            try await run(["start", arguments[1], arguments[2]], pauseRequest: request)
        } else {
            try await run(arguments)
        }
        return 0
    }

    public static func run(_ arguments: [String]) async throws {
        try await run(arguments, pauseRequest: nil)
    }

    private static func run(_ arguments: [String], pauseRequest: UUID?) async throws {
        @Dependency(\.uuid) var uuid
        if arguments.first == "login" {
            let status = try LoginSetup.mac.configure(Array(arguments.dropFirst()))
            let result = status == .unavailable ? DuskError.loginUnavailable.rawValue : status.rawValue
            try FileHandle.standardOutput.write(contentsOf: Data((result + "\n").utf8))
            return
        }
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
            let request = pauseRequest ?? uuid()
            if arguments.count == 4 { try announce(reference, request: request) }
            let portfolio = try Portfolio(reference)
            if arguments.count == 4 || pauseRequest != nil {
                let recovered = try portfolio.receipt(request) != nil
                let receipt = try portfolio.startPaused(request: request)
                if !recovered { try output(receipt) }
            }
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
