import Darwin
import DuskInterface
import Foundation

@main
struct CLI {
    static func main() {
        do {
            let arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.first == "service" {
                guard let path = Bundle.main.executableURL?.resolvingSymlinksInPath()
                    .deletingLastPathComponent().appendingPathComponent("dusk-service").path
                else { throw DuskError.unavailable }
                // Keep the foreground process and its signal handling under the Owner's control.
                execv(path, CommandLine.unsafeArgv.advanced(by: 1))
                throw DuskError.unavailable
            }
            var tokens = arguments[...]
            let json = tokens.first == "--json"
            if json { tokens = tokens.dropFirst() }
            guard let first = tokens.popFirst() else { throw DuskError.invalidInput }
            let name: String
            if first == "project", tokens.first == "register" {
                name = "register"
                tokens = tokens.dropFirst()
            } else if first == "task", tokens.first == "show" {
                name = "task"
                tokens = tokens.dropFirst()
            } else {
                name = first
            }
            guard let command = OwnerCommand(rawValue: name), let root = tokens.popFirst(),
                  let history = tokens.popFirst().flatMap(UUID.init(uuidString:))
            else { throw DuskError.invalidInput }
            let reference = PortfolioReference(directory: root, history: history)
            let data = try input(command, history: history, arguments: Array(tokens))
            let id = command.readsOnly ? nil : UUID()
            if let id {
                try FileHandle.standardError.write(contentsOf: Data("Request \(id)\n".utf8))
            }
            let request = OwnerRequest(command: command, input: data, requestID: id)
            let reply = try OwnerChannel.perform(request, on: reference)
            do {
                try render(reply, json: json)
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

    private static func input(
        _ command: OwnerCommand, history: UUID, arguments: [String]
    ) throws -> Data {
        switch command {
        case .status, .pause:
            guard arguments.isEmpty else { throw DuskError.invalidInput }
            return Data()
        case .authority where arguments.isEmpty:
            return Data()
        case .task, .receipt, .authority:
            guard arguments.count == 1, let id = UUID(uuidString: arguments[0]) else { throw DuskError.invalidInput }
            return try Wire.encode(id)
        case .register:
            guard arguments.count == 2, let revision = Int(arguments[0]) else { throw DuskError.invalidInput }
            let file = arguments[1]
            let document = try FileIdentity.document(file)
            return Data("{\"history\":".utf8) + (try Wire.encode(history))
                + Data(",\"revision\":\(revision),\"path\":".utf8) + (try Wire.encode(file))
                + Data(",\"settings\":".utf8) + document + Data("}".utf8)
        case .recordAssessment:
            guard arguments.count == 1 else { throw DuskError.invalidInput }
            let file = arguments[0]
            return Data("{\"path\":".utf8) + (try Wire.encode(file))
                + Data(",\"record\":".utf8) + (try FileIdentity.document(file)) + Data("}".utf8)
        default:
            guard arguments.count == 1 else { throw DuskError.invalidInput }
            return try FileIdentity.document(arguments[0])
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
