import Foundation

/// The history comes from the Owner's launch reference, never from the database being opened.
package struct PortfolioReference: Codable, Sendable, Equatable {
    package let directory: String
    package let history: UUID

    package init(directory: String, history: UUID) {
        self.directory = directory
        self.history = history
    }

    package var socket: String { directory + "/ctl" }
    package var capability: String { directory + "/owner.key" }
}

package enum DuskError: String, Error, Codable, Sendable {
    case loginUnavailable = "Login startup unavailable. Use the signed Dusk Factory app and check Login Items in System Settings."
    case invalidInput = "Invalid or unsupported input. Check the command and its fields."
    case startEnvelopeTooLarge = "The serialized start request exceeds the receiver input limit. Shorten the agreement evidence before admitting work."
    case unsafePath = "Check the canonical path, file type, owner and private permissions."
    case busy = "Another service owns this portfolio. Inspect that service before retrying."
    case incompatible = "The portfolio or migration history is incompatible. Preserve the original files."
    case wrongHistory = "The portfolio history differs from the launch reference."
    case unsafeOpen = "SQLite could not verify the original file and required access mode."
    case unavailable = "No verified service response. Inspect the service or start it explicitly."
    case launchOutput = "Could not display the receipt. Use dusk service recover-launch with the original directory, history and request ID."
    case unauthorized = "The Owner connection could not be authenticated."
    case uncertain = "Delivery uncertain. Recover the receipt before issuing another instruction."
    case conflict = "The request ID already identifies different contents or preconditions."
    case notFound = "No matching record at this cutoff. Inspect the current state."
    case storage = "Storage unavailable. Check the selected portfolio and preserve the original files."
    case stale = "The relevant revision changed. Inspect the current terms before deciding."
    case identity = "GitHub or checkout identity changed. Reconcile the mapping before continuing."
    case observation = "Incomplete external evidence. Check the account, repository and prerequisites."
    case authority = "No single current grant covers this operation."
    case prerequisiteLimit = "More than 32 prerequisites apply. Reconcile the selection before continuing."
    case held = "The action is restricted. Inspect the outstanding gates."
}

package enum OwnerCommand: String, Codable, Sendable {
    case register, select, admit, refresh, pause, resume, revoke
    case authorizeSelection = "authorize-selection"
    case authorizeAdmission = "authorize-admission"
    case authorizeAssignment = "authorize-assignment"
    case recordAssessment = "record-assessment"
    case status, task, authority, receipt, operation, stop
    case replaceAssignment = "replace-assignment"
    case authorizeRetry = "authorize-retry"

    package var readsOnly: Bool {
        switch self {
        case .status, .task, .authority, .receipt, .operation: true
        default: false
        }
    }
}

package struct OwnerRequest: Codable, Sendable {
    package let command: OwnerCommand
    package let requestID: UUID?
    package let input: Data

    package init(command: OwnerCommand, input: Data, requestID: UUID? = nil) {
        self.command = command
        self.input = input
        self.requestID = requestID
    }
}

package struct Reply: Codable, Equatable, Sendable {
    package enum Kind: String, Codable, Sendable {
        case inspection, committed, refused, uncertain
    }

    package let kind: Kind
    package let message: String
    package let requestID: UUID?
    package let reference: String?
    package let revision: Int?
    package let payload: Data?

    package init(
        _ kind: Kind, _ message: String, requestID: UUID? = nil,
        reference: String? = nil, revision: Int? = nil, payload: Data? = nil
    ) {
        self.kind = kind
        self.message = message
        self.requestID = requestID
        self.reference = reference
        self.revision = revision
        self.payload = payload
    }
}

/// Wire values and receipts share one stable representation. The command payload excludes transport
/// details such as the connection nonce, so a retry can survive a service restart.
package enum Wire {
    package static let version = 1
    package static let inputLimit = 256 * 1024

    package static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    /// Codable normally ignores extra keys. Reject them at the boundary, including nested role
    /// assertions. Counting object members also catches duplicate keys hidden by JSON parsers.
    package static func decode<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            guard String(data: data, encoding: .utf8) != nil else { throw DuskError.invalidInput }
            let decoded = try JSONDecoder().decode(type, from: data)
            let normalized = try encode(decoded)
            guard normalized != data else { return decoded }
            let original = try JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed)
            let canonical = try JSONSerialization.jsonObject(with: normalized, options: .fragmentsAllowed)
            guard (original as? NSObject)?.isEqual(canonical) == true,
                  members(in: data) == members(in: normalized)
            else { throw DuskError.invalidInput }
            return decoded
        } catch {
            throw DuskError.invalidInput
        }
    }

    private static func members(in data: Data) -> Int {
        var count = 0
        var quoted = false
        var escaped = false
        for byte in data {
            if escaped { escaped = false }
            else if quoted && byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { count += 1 }
        }
        return count
    }
}
