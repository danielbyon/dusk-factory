import Dependencies
import Logging
import os

/// The service records only completed lifecycle transitions. Request data and
/// error descriptions have no place in a lifecycle event.
struct OperationalLog: Sendable {
    enum Event: String, Sendable {
        case completed, failed, listening, drained

        var phase: String {
            switch self {
            case .completed, .failed: "reconciliation"
            case .listening: "listener"
            case .drained: "shutdown"
            }
        }

        var message: Logging.Logger.Message {
            switch self {
            case .completed: "Startup reconciliation completed"
            case .failed: "Startup reconciliation failed"
            case .listening: "Listener established"
            case .drained: "Listener closed and clients drained"
            }
        }
    }

    private let logger: Logging.Logger

    init(handler: any LogHandler) {
        logger = Logging.Logger(label: "dusk.service", factory: { _ in handler })
    }

    func record(_ event: Event) {
        logger.log(
            level: .notice, event.message,
            metadata: ["phase": .string(event.phase), "outcome": .string(event.rawValue)],
            source: "", file: "", function: "", line: 0)
    }
}

/// Recover the typed event before writing to the system log. Even a caller
/// using the handler directly cannot forward arbitrary text or extra fields.
struct LifecycleHandler: LogHandler {
    let write: @Sendable (OperationalLog.Event) -> Void
    var logLevel: Logging.Logger.Level = .notice

    // SwiftLog gives each logger copy its own metadata. The service leaves
    // this empty. Only the fields on the event itself can reach the sink.
    var metadata: Logging.Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        guard event.level == .notice, event.error == nil,
              event.source.isEmpty, event.file.isEmpty, event.function.isEmpty, event.line == 0,
              let fields = event.metadata, fields.count == 2,
              case .string(let outcome) = fields["outcome"],
              case .string(let phase) = fields["phase"],
              let known = OperationalLog.Event(rawValue: outcome),
              phase == known.phase, event.message == known.message else { return }
        write(known)
    }
}

private enum OperationalLogKey: DependencyKey {
    static let liveValue: @Sendable () -> OperationalLog = {
        let output = os.Logger(subsystem: "dusk.service", category: "lifecycle")
        return OperationalLog(handler: LifecycleHandler { event in
            output.notice("\(event.message.description, privacy: .public) phase=\(event.phase, privacy: .public) outcome=\(event.rawValue, privacy: .public)")
        })
    }

    static let testValue: @Sendable () -> OperationalLog = unimplemented(
        "makeOperationalLog", placeholder: OperationalLog(handler: SwiftLogNoOpLogHandler()))
}

extension DependencyValues {
    /// Each service start creates its own handler without changing the process-wide logger.
    var makeOperationalLog: @Sendable () -> OperationalLog {
        get { self[OperationalLogKey.self] }
        set { self[OperationalLogKey.self] = newValue }
    }
}
