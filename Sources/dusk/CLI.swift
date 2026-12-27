import ArgumentParser
import Darwin
import DuskInterface
import Foundation

/// Only the first word can be an option. Pass the rest as literal values so
/// ArgumentParser cannot reinterpret a filename or consume a service argument.
private struct Invocation: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "dusk",
        abstract: "Inspect a portfolio or submit one Owner decision.",
        usage: """
            dusk [--json] <command> DIR HISTORY [arguments]
            dusk service init DIR
            dusk service start DIR HISTORY [--paused]
            dusk service recover-launch DIR HISTORY REQUEST
            dusk service login status|disable
            dusk service login enable DIR HISTORY
            """,
        discussion: """
            DIR is the absolute portfolio directory. Keep the HISTORY UUID printed
            at initialization. Put --json before the command. Use receipt to check a
            request before repeating a decision whose reply you missed.

            Inspect the portfolio
              status DIR HISTORY
              authority DIR HISTORY [TASK]
              task [show] DIR HISTORY TASK
              receipt DIR HISTORY REQUEST
              operation DIR HISTORY OPERATION

            Make a decision
              [project] register DIR HISTORY REVISION FILE
              pause DIR HISTORY
              <decision> DIR HISTORY FILE

            Decisions that take a JSON file
              authorize-selection, select, authorize-admission, admit, refresh,
              authorize-assignment, record-assessment, revoke, resume,
              stop, authorize-retry, replace-assignment

            Use UUIDs for TASK and REQUEST, the current settings revision for
            REVISION and an absolute path for FILE. Pause leaves inspection available.
            """)

    enum Route: ExpressibleByArgument {
        case project
        case owner(OwnerCommand)

        init?(argument: String) {
            if argument == "project" {
                self = .project
            } else if let command = OwnerCommand(rawValue: argument) {
                self = .owner(command)
            } else {
                return nil
            }
        }
    }

    @Flag(name: .long, help: "Write the service reply as JSON.") var json = false
    @Argument(help: .hidden) var route: Route
    @Argument(help: .hidden) var operands: [String] = []

    static func read(_ words: [String]) throws -> Self {
        var literal = words
        literal.insert("--", at: min(1, words.count))
        return try parse(literal)
    }

    private struct Location: ParsableArguments {
        @Argument var directory: String
        @Argument(transform: identifier) var history: UUID

        var reference: PortfolioReference {
            PortfolioReference(directory: directory, history: history)
        }
    }

    private struct Lookup: ParsableArguments {
        @OptionGroup var location: Location
        @Argument(transform: identifier) var id: UUID
    }

    private struct Authority: ParsableArguments {
        @OptionGroup var location: Location
        @Argument(transform: identifier) var task: UUID?
    }

    private struct Registration: ParsableArguments {
        @OptionGroup var location: Location
        @Argument var revision: Int
        @Argument var file: String
    }

    private struct Document: ParsableArguments {
        @OptionGroup var location: Location
        @Argument var file: String
    }

    private static func identifier(_ word: String) throws -> UUID {
        guard let id = UUID(uuidString: word) else { throw DuskError.invalidInput }
        return id
    }

    func input() throws -> (OwnerCommand, PortfolioReference, Data) {
        // The two long spellings reserve their second word even when operands are missing.
        let command: OwnerCommand
        let values: [String]
        switch route {
        case .project:
            guard operands.first == "register" else { throw DuskError.invalidInput }
            command = .register
            values = ["--"] + operands.dropFirst()
        case .owner(.task) where operands.first == "show":
            command = .task
            values = ["--"] + operands.dropFirst()
        case .owner(let name):
            command = name
            values = ["--"] + operands
        }

        switch command {
        case .status, .pause:
            return (command, try Location.parse(values).reference, Data())
        case .authority:
            let fields = try Authority.parse(values)
            return (command, fields.location.reference, try fields.task.map(Wire.encode) ?? Data())
        case .task, .receipt, .operation:
            let fields = try Lookup.parse(values)
            return (command, fields.location.reference, try Wire.encode(fields.id))
        case .register:
            let fields = try Registration.parse(values)
            let document = try FileIdentity.document(fields.file)
            let data = Data("{\"history\":".utf8) + (try Wire.encode(fields.location.history))
                + Data(",\"revision\":\(fields.revision),\"path\":".utf8) + (try Wire.encode(fields.file))
                + Data(",\"settings\":".utf8) + document + Data("}".utf8)
            return (command, fields.location.reference, data)
        case .select, .admit, .refresh, .resume, .revoke, .authorizeSelection, .authorizeAdmission,
             .authorizeAssignment, .recordAssessment, .stop, .authorizeRetry, .replaceAssignment:
            let fields = try Document.parse(values)
            let document = try FileIdentity.document(fields.file)
            if command == .recordAssessment {
                let data = Data("{\"path\":".utf8) + (try Wire.encode(fields.file))
                    + Data(",\"record\":".utf8) + document + Data("}".utf8)
                return (command, fields.location.reference, data)
            }
            return (command, fields.location.reference, document)
        }
    }
}

@main
struct CLI {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == "service" {
                guard arguments.count > 1, arguments[1] != "own" else { throw DuskError.invalidInput }
                guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath()
                    .deletingLastPathComponent().appendingPathComponent("dusk-service").path
                else { throw DuskError.unavailable }
                // Keep the foreground process and its signal handling under the Owner's control.
                execv(path, CommandLine.unsafeArgv.advanced(by: 1))
                throw DuskError.unavailable
            }
            if arguments == ["--help"] || arguments == ["-h"] {
                try FileHandle.standardOutput.write(contentsOf: Data(Invocation.helpMessage().utf8))
                return
            }
            let options = try Invocation.read(arguments)
            let (command, reference, data) = try options.input()
            let id = command.readsOnly ? nil : UUID()
            if let id {
                try FileHandle.standardError.write(contentsOf: Data("Request \(id)\n".utf8))
            }
            let request = OwnerRequest(command: command, input: data, requestID: id)
            let reply = try OwnerChannel.perform(request, on: reference)
            do {
                try render(reply, json: options.json)
            } catch {
                // The service has replied. Repeating a mutation to see its output can apply it twice.
                let message = (reply.requestID ?? id).map {
                    "Could not display the reply. Use dusk receipt with request \($0) before retrying."
                } ?? "Could not display the inspection. Retry this read."
                try? FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8))
                exit(1)
            }
            if reply.kind == .refused || reply.kind == .uncertain { exit(1) }
        } catch {
            let reason = (error as? DuskError ?? .invalidInput).rawValue
            try? FileHandle.standardError.write(contentsOf: Data((reason + "\n").utf8))
            exit(1)
        }
    }

    private static func render(_ reply: Reply, json: Bool) throws {
        var fields = try JSONSerialization.jsonObject(with: Wire.encode(reply)) as? [String: Any] ?? [:]
        if let payload = reply.payload {
            fields["payload"] = try JSONSerialization.jsonObject(with: payload)
        }
        let bytes: Data
        if json {
            bytes = try JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes])
                + Data([10])
        } else {
            var text = reply.message + "\n"
            fields.removeValue(forKey: "message")
            show(fields, indent: "", to: &text)
            bytes = Data(text.utf8)
        }
        try FileHandle.standardOutput.write(contentsOf: bytes)
    }

    private static func show(_ value: Any, indent: String, to text: inout String) {
        switch value {
        case let record as [String: Any]:
            if !indent.isEmpty { print(to: &text) }
            for key in record.keys.sorted() {
                guard let item = record[key] else { continue }
                print("\(indent)\(key)", terminator: "  ", to: &text)
                show(item, indent: indent + "  ", to: &text)
            }
        case let list as [Any]:
            if list.isEmpty { print("[]", to: &text) }
            for (index, item) in list.enumerated() {
                print("\n\(indent)\(index + 1).", to: &text)
                show(item, indent: indent + "  ", to: &text)
            }
        default:
            print(value, to: &text)
        }
    }
}
