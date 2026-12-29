import ConcurrencyExtras
import Darwin
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation
import Logging
import Testing
import os

private struct RecordingHandler: LogHandler {
    let entries = OSAllocatedUnfairLock(initialState: [LogEvent]())
    var ready: AsyncStream<Void>.Continuation?
    var logLevel: Logging.Logger.Level = .trace
    var metadata: Logging.Logger.Metadata = [:]

    subscript(metadataKey key: String) -> Logging.Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    func log(event: LogEvent) {
        entries.withLock { $0.append(event) }
        if event.metadata?["outcome"] == "listening" { ready?.yield() }
    }

    var events: [LogEvent] { entries.withLock { $0 } }

    func matches(_ expected: [(String, String, String)]) -> Bool {
        let records = events
        return records.count == expected.count && zip(records, expected).allSatisfy { event, fields in
            event.level == .notice && event.message.description == fields.0 && event.error == nil
                && event.metadata == ["phase": .string(fields.1), "outcome": .string(fields.2)]
                && event.source.isEmpty && event.file.isEmpty && event.function.isEmpty && event.line == 0
        }
    }
}

@Suite struct OperationalLogging {
    private enum Unexpected: Error {
        case startupSucceeded, events, acceptedInput, shutdown, handshake
    }

    @Test func handlerAcceptsOnlyKnownEvents() throws {
        let capture = RecordingHandler()
        let log = OperationalLog(handler: capture)
        let expected: [OperationalLog.Event] = [.completed, .failed, .listening, .drained]
        for event in expected { log.record(event) }
        #expect(capture.matches([
            ("Startup reconciliation completed", "reconciliation", "completed"),
            ("Startup reconciliation failed", "reconciliation", "failed"),
            ("Listener established", "listener", "listening"),
            ("Listener closed and clients drained", "shutdown", "drained"),
        ]))

        let written = OSAllocatedUnfairLock(initialState: [OperationalLog.Event]())
        let handler = LifecycleHandler { event in written.withLock { $0.append(event) } }
        let valid = try #require(capture.events.first)
        enum Sensitive: Error { case privateCause }
        let changes: [(inout LogEvent) -> Void] = [
            { $0.metadata?["path"] = "/private/DoNotLog" },
            { $0.metadata?["phase"] = "shutdown" },
            { $0.metadata?["outcome"] = "failed" },
            { $0.metadata?["outcome"] = .stringConvertible("completed") },
            { $0.metadata = nil },
            { $0.message = "PrivateIssueText" },
            { $0.error = Sensitive.privateCause },
            { $0.level = .debug },
            { $0.source = "PrivateCaller" },
            { $0.file = "/private/Source" },
            { $0.function = "PrivateCommand" },
            { $0.line = 1 },
        ]
        for change in changes {
            var event = valid
            change(&event)
            handler.log(event: event)
        }
        #expect(written.withLock { $0.isEmpty })
        for event in capture.events { handler.log(event: event) }
        #expect(written.withLock { $0 } == expected)
    }

    @Test func copiedLoggersKeepPrivateMetadataOutOfTheSink() {
        let written = OSAllocatedUnfairLock(initialState: [OperationalLog.Event]())
        var first = Logging.Logger(label: "fixture", factory: { _ in
            LifecycleHandler { event in written.withLock { $0.append(event) } }
        })
        first.logLevel = .debug
        first[metadataKey: "only-on"] = "first"
        var second = first
        second.logLevel = .error
        second[metadataKey: "only-on"] = "second"
        #expect(first.logLevel == .debug)
        #expect(second.logLevel == .error)
        #expect(first[metadataKey: "only-on"] == "first")
        #expect(second[metadataKey: "only-on"] == "second")

        // Even matching logger-level fields cannot supply a missing event. Extra
        // fields on the logger must not displace the event's own metadata either.
        second.logLevel = .notice
        second.handler.metadata = ["phase": "shutdown", "outcome": "drained"]
        #expect(first.handler.metadata == ["only-on": "first"])
        #expect(second.handler.metadata == ["phase": "shutdown", "outcome": "drained"])
        second.log(level: .notice, "Listener closed and clients drained",
                   source: "", file: "", function: "", line: 0)
        first.log(level: .notice, "Listener established", metadata: ["phase": "listener", "outcome": "listening"],
                  source: "", file: "", function: "", line: 0)
        second.log(level: .notice, "Startup reconciliation completed",
                   metadata: ["phase": "reconciliation", "outcome": "completed"],
                   source: "", file: "", function: "", line: 0)
        #expect(written.withLock { $0 } == [.listening, .completed])
    }

    @Test func serviceScopesKeepTheirOwnHandlers() async {
        let first = RecordingHandler()
        let second = RecordingHandler()
        let leftReady = AsyncStream<Void>.makeStream()
        let rightReady = AsyncStream<Void>.makeStream()
        let entered = LockIsolated(0)
        @Sendable func record(
            _ event: OperationalLog.Event, in handler: RecordingHandler,
            ready: AsyncStream<Void>.Continuation, peer: AsyncStream<Void>
        ) async {
            await withDependencies {
                $0.makeOperationalLog = { OperationalLog(handler: handler) }
            } operation: {
                @Dependency(\.makeOperationalLog) var makeLog
                entered.withValue { $0 += 1 }
                ready.finish()
                for await _ in peer {}
                #expect(entered.value == 2)
                makeLog().record(event)
            }
        }
        async let left: Void = record(.listening, in: first, ready: leftReady.continuation, peer: rightReady.stream)
        async let right: Void = record(.failed, in: second, ready: rightReady.continuation, peer: leftReady.stream)
        _ = await (left, right)
        #expect(first.matches([("Listener established", "listener", "listening")]))
        #expect(second.matches([("Startup reconciliation failed", "reconciliation", "failed")]))
    }

    private static func seed(two: Bool) throws -> PortfolioReference {
        let fixture = try AdmissionFixture()
        try fixture.register()
        try fixture.select()
        if two { try fixture.select(Candidate(item: "example/review#9", requirements: [])) }
        try #require(try fixture.records.selections.count == (two ? 2 : 1))
        return fixture.fixture.reference
    }

    @Test func failedReconciliationNeverReportsListening() async throws {
        let reference = try Self.seed(two: true)
        let result = try await #require(processExitsWith: .success, observing: [
            \.standardOutputContent, \.standardErrorContent,
        ]) { [reference = reference as PortfolioReference] in
            // Reuse a request ID for two different startup refreshes. The second
            // cannot commit. Bound the child even if a regression starts a listener.
            alarm(20)
            let capture = RecordingHandler()
            do {
                try await withDependencies {
                    $0.makeOperationalLog = { OperationalLog(handler: capture) }
                    $0.uuid = .constant(UUID(700))
                    $0.date = .constant(Date(timeIntervalSince1970: 120))
                    $0.repositoryClient = AdmissionFixture.stub(title: "UnpublishedTitle", body: "PrivateTerms")
                } operation: {
                    try await ServiceMain.run(["start", reference.directory, reference.history.uuidString])
                }
                throw Unexpected.startupSucceeded
            } catch DuskError.storage {
                guard capture.matches([("Startup reconciliation failed", "reconciliation", "failed")])
                else { throw Unexpected.events }
            }
            alarm(0)
        }
        #expect(result.standardOutputContent.isEmpty && result.standardErrorContent.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: reference.socket))
    }

    @Test func listenerRejectsTrafficAndDrainsSilently() async throws {
        let reference = try Self.seed(two: false)
        let result = try await #require(processExitsWith: .success, observing: [
            \.standardOutputContent, \.standardErrorContent,
        ]) { [reference = reference as PortfolioReference] in
            // Only this child installs the service's signal handlers and signals itself.
            alarm(20)
            let (ready, start) = AsyncStream<Void>.makeStream()
            let capture = RecordingHandler(ready: start)
            let service = Task {
                defer { start.finish() }
                try await withDependencies {
                    $0.makeOperationalLog = { OperationalLog(handler: capture) }
                    $0.uuid = .incrementing
                    // The listener's monitor sleeps until the next scan or shutdown.
                    $0.continuousClock = ContinuousClock()
                    $0.date = .constant(Date(timeIntervalSince1970: 120))
                    $0.repositoryClient = AdmissionFixture.stub(title: "SensitiveTitle", body: "SecretIssueBody")
                } operation: {
                    try await ServiceMain.run(["start", reference.directory, reference.history.uuidString])
                }
            }
            var iterator = ready.makeAsyncIterator()
            guard await iterator.next() != nil else { throw DuskError.unavailable }
            try await blocking {
                try Self.malformedConnection(to: reference.socket)
                let request = OwnerRequest(command: .pause, input: Data("PrivateCapability".utf8), requestID: UUID())
                guard try OwnerChannel.perform(request, on: reference).kind == .refused else {
                    throw Unexpected.acceptedInput
                }
            }
            guard capture.events.count == 2, kill(getpid(), SIGTERM) == 0 else { throw Unexpected.shutdown }
            try await service.value
            guard capture.matches([
                ("Startup reconciliation completed", "reconciliation", "completed"),
                ("Listener established", "listener", "listening"),
                ("Listener closed and clients drained", "shutdown", "drained"),
            ]) else { throw Unexpected.events }
            alarm(0)
        }
        #expect(result.standardOutputContent.isEmpty && result.standardErrorContent.isEmpty)
    }

    /// Send an invalid length before authentication. Wait for rejection before
    /// checking the event sequence so the failure cannot arrive after the assertion.
    private static func malformedConnection(to path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DuskError.unavailable }
        defer { close(fd) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw DuskError.unsafePath }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let payload = Data("PrivateUnauthenticatedBytes".utf8)
        guard connected == 0, payload.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, 0) }) == payload.count
        else { throw DuskError.unavailable }
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, 0)
        guard count == 0 || (count < 0 && errno == ECONNRESET) else { throw Unexpected.handshake }
    }
}
