import Darwin
@testable import DuskInterface
@testable import DuskService
import Foundation
import Testing

/// Receive a real CLI request before the service decoder normalizes its document.
/// Each listener has its own directory, history and in-memory challenge secret.
private final class CommandPeer {
    let fixture: Fixture
    let socket: Int32
    private let secret = OwnerChannel.randomBytes()

    init() throws {
        fixture = try Fixture()
        guard mkdir(fixture.root.path, 0o700) == 0 else { throw DuskError.storage }
        socket = try OwnerChannel.listen(fixture.reference, secret: secret)
    }

    deinit { close(socket) }

    var location: [String] {
        [fixture.root.path, fixture.reference.history.uuidString.lowercased()]
    }

    func launch(_ arguments: [String], rejectDiagnostic: Bool = false) throws -> ControlledProcess {
        try ControlledProcess(Fixture.executable("dusk"), arguments, directory: fixture.root,
                              rejectDiagnostic: rejectDiagnostic)
    }

    func ready(timeout: Int32 = 0) throws -> Bool {
        var source = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        let result = poll(&source, 1, timeout)
        guard result >= 0 else { throw DuskError.unavailable }
        return result == 1
    }

    func receive(_ reply: (OwnerRequest) throws -> Reply?) throws -> OwnerRequest {
        try #require(try ready(timeout: 5_000))
        let fd = accept(socket, nil, nil)
        try #require(fd >= 0)
        defer { close(fd) }
        let message = try OwnerChannel.receive(on: fd, reference: fixture.reference, secret: secret)
        if let response = try reply(message.request) { try message.respond(response, on: fd) }
        return message.request
    }
}

@Suite struct CLICompatibility {
    @Test func commandsSendExactAuthenticatedInputs() throws {
        let peer = try CommandPeer()
        let file = peer.fixture.root.appendingPathComponent("--help \"draft\".json").path
        let document = Data(" {\n  \"value\": 0.500, \"text\": \"é\" \n}\n".utf8)
        try document.write(to: URL(fileURLWithPath: file), options: .withoutOverwriting)
        let history = peer.fixture.reference.history
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let path = try encoder.encode(file)
        let registration = Data("{\"history\":\"\(history)\",\"revision\":-2,\"path\":".utf8)
            + path + Data(",\"settings\":".utf8) + document + Data("}".utf8)
        let record = Data("{\"path\":".utf8) + path + Data(",\"record\":".utf8) + document + Data("}".utf8)
        let id = UUID()
        let argument = [id.uuidString.lowercased()]
        let encoded = try Wire.encode(id)
        let cases: [(String, OwnerCommand, [String], Data)] = [
            ("status", .status, [], Data()),
            ("authority", .authority, [], Data()),
            ("authority", .authority, argument, encoded),
            ("task", .task, argument, encoded),
            ("task show", .task, argument, encoded),
            ("receipt", .receipt, argument, encoded),
            ("register", .register, ["-2", file], registration),
            ("project register", .register, ["-02", file], registration),
            ("select", .select, [file], document),
            ("admit", .admit, [file], document),
            ("refresh", .refresh, [file], document),
            ("pause", .pause, [], Data()),
            ("resume", .resume, [file], document),
            ("revoke", .revoke, [file], document),
            ("authorize-selection", .authorizeSelection, [file], document),
            ("authorize-admission", .authorizeAdmission, [file], document),
            ("authorize-assignment", .authorizeAssignment, [file], document),
            ("record-assessment", .recordAssessment, [file], record),
        ]
        for (spelling, command, tail, input) in cases {
            let words = spelling.components(separatedBy: " ")
            let child = try peer.launch(["--json"] + words + peer.location + tail)
            let request = try peer.receive {
                Reply(command.readsOnly ? .inspection : .committed, "Accepted", requestID: $0.requestID)
            }
            let result = try child.wait()
            #expect(request.command == command)
            #expect(request.input == input)
            #expect((request.requestID == nil) == command.readsOnly)
            let announcement = request.requestID.map { "Request \($0)\n" } ?? ""
            #expect(String(decoding: result.stderr, as: UTF8.self) == announcement)
            let reply = try JSONDecoder().decode(Reply.self, from: result.stdout)
            #expect(result.status == 0 && reply.requestID == request.requestID)
            #expect(reply.kind == (command.readsOnly ? .inspection : .committed))
        }
    }

    @Test func onlyExplicitLocalHelpCanInterceptArguments() throws {
        let peer = try CommandPeer()
        for option in ["-h", "--help"] {
            let help = try peer.launch([option]).wait()
            #expect(help.status == 0 && help.stderr.isEmpty)
            let text = String(decoding: help.stdout, as: UTF8.self)
            for phrase in ["--json", "service recover-launch", "task [show]", "authorize-assignment", "receipt"] {
                #expect(text.contains(phrase))
            }
        }
        let loc = peer.location
        let id = UUID().uuidString
        var invalid = [
            [], ["help"], ["--json", "--help"], ["-j", "status"] + loc, ["--", "status"] + loc,
            ["--json", "--json", "pause"] + loc, ["pause", "--json"] + loc,
            ["pause"] + loc + ["--json"], ["--json", "service", "start"] + loc,
            ["service", "start"] + loc + ["--help"], ["service", "init"] + loc,
            ["task", "show"] + loc, ["task"] + loc + ["invalid"],
            ["receipt"] + loc + [id, id], ["authority"] + loc + [id, id],
            ["project", "register"] + loc + ["0.0", "x"], ["select"] + loc,
            ["register"] + loc + ["9223372036854775808", "x"],
        ]
        for value in ["--experimental-dump-help", "--help", "-h", "--generate-completion-script", "--version", "--"] {
            invalid += [[value, "extra"], ["status"] + loc + [value], ["task", loc[0], "bad", value]]
            let literal = try peer.launch(["admit"] + loc + [value]).wait()
            #expect(literal.status == 1 && literal.stdout.isEmpty)
            #expect(literal.stderr == Data((DuskError.unsafePath.rawValue + "\n").utf8))
        }
        for words in invalid {
            let result = try peer.launch(words).wait()
            #expect(result.status == 1 && result.stdout.isEmpty)
            #expect(result.stderr == Data((DuskError.invalidInput.rawValue + "\n").utf8))
        }
        #expect(try !peer.ready())
    }

    @Test func lostAndRefusedRepliesNeverTriggerAutomaticResubmission() throws {
        let peer = try CommandPeer()
        for reply in [Reply.Kind.refused, .uncertain, nil] {
            let child = try peer.launch(["pause"] + peer.location)
            let request = try peer.receive { request in
                reply.map { Reply($0, "Check the receipt", requestID: request.requestID) }
            }
            let id = try #require(request.requestID)
            let result = try child.wait()
            #expect(result.status == 1)
            let diagnostic = String(decoding: result.stderr, as: UTF8.self)
            #expect(diagnostic.hasPrefix("Request \(id)\n"))
            if let reply {
                let output = String(decoding: result.stdout, as: UTF8.self)
                #expect(output.contains(reply.rawValue) && output.contains("Check the receipt"))
            } else {
                #expect(result.stdout.isEmpty && diagnostic.contains(DuskError.uncertain.rawValue))
            }
            #expect(try !peer.ready())
        }
    }

    @Test func failedAnnouncementStopsBeforeSubmissionOrLaunch() throws {
        let peer = try CommandPeer()
        let failed = try peer.launch(["pause"] + peer.location, rejectDiagnostic: true).wait()
        #expect(failed.status == 1 && failed.stdout.isEmpty && failed.stderr.isEmpty)
        #expect(try !peer.ready())

        let disk = try Fixture()
        let start = try peer.launch(["service", "init", disk.root.path], rejectDiagnostic: true).wait()
        #expect(start.status == 1 && start.stdout.isEmpty && start.stderr.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: disk.root.path))
        let initial = try disk.create().load()
        let location = [disk.root.path, disk.reference.history.uuidString]
        let paused = try peer.launch(["service", "start"] + location + ["--paused"], rejectDiagnostic: true).wait()
        #expect(paused.status == 1 && paused.stdout.isEmpty && paused.stderr.isEmpty)
        #expect(try Portfolio(disk.reference).load() == initial)
    }
}

extension CLICompatibility {
    @Test func incompletePublicationLeavesTheLastValidLaunchIntact() throws {
        let disk = try Fixture()
        let reference = disk.reference
        try #require(mkdir(disk.root.path, 0o700) == 0)

        func shortWrite() throws {
            let socket = try OwnerChannel.listen(reference, secret: Data(count: 1))
            close(socket)
        }
        func interrupt(previous: FileIdentity?) throws {
            try OwnerChannel.publishCapability(reference) { file in
                try file.write(contentsOf: Data(count: 1))
                var info = stat()
                try #require(fstat(file.fileDescriptor, &info) == 0 && info.st_size == 1)
                if let previous {
                    #expect(FileIdentity(info) != previous)
                    #expect(try FileIdentity.check(reference.capability) == previous)
                } else {
                    #expect(lstat(reference.capability, &info) != 0 && errno == ENOENT)
                }
                throw DuskError.storage
            }
        }
        func launch() throws -> FileIdentity {
            try OwnerChannel.validate(reference)
            let socket = try OwnerChannel.listen(reference, secret: OwnerChannel.randomBytes())
            defer { close(socket) }
            try OwnerChannel.validate(reference)
            return try FileIdentity.check(reference.capability)
        }

        #expect(throws: DuskError.storage) { try interrupt(previous: nil) }
        #expect(throws: DuskError.unsafePath) { try shortWrite() }
        var info = stat()
        try #require(lstat(reference.capability, &info) != 0 && errno == ENOENT)
        let first = try launch()
        #expect(throws: DuskError.storage) { try interrupt(previous: first) }
        #expect(throws: DuskError.unsafePath) { try shortWrite() }
        #expect(try FileIdentity.check(reference.capability) == first)
        #expect(try launch() != first)
        let invalid = try Fixture()
        try #require(mkdir(invalid.root.path, 0o700) == 0)
        let path = invalid.reference.capability
        let fd = try FileIdentity.openPrivate(path, flags: O_WRONLY | O_CREAT | O_EXCL)
        close(fd)
        let existing = try FileIdentity.check(path)
        #expect(throws: DuskError.unsafePath) { try OwnerChannel.validate(invalid.reference) }
        #expect(throws: DuskError.unsafePath) {
            try OwnerChannel.publishCapability(invalid.reference) { _ in Issue.record("Existing file was invalid.") }
        }
        #expect(try FileIdentity.check(path) == existing)
    }
}
