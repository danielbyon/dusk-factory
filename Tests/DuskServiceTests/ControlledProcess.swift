import Darwin
import DuskInterface
import Foundation
import Testing

struct ToolResult {
    let status: Int32
    let stdout: Data
    let stderr: Data

    func output() throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: stdout) as? [String: Any])
    }
}

/// Own one child and its output files. A timeout fails the test even if termination
/// subsequently succeeds. Never signal a process discovered from a name or a pid file.
final class ControlledProcess {
    private let child = Process()
    private let finished = DispatchSemaphore(value: 0)
    private let output: URL
    private let diagnostic: URL
    private var started = false
    private var reaped = false
    private let operation: String

    init(_ binary: URL, _ arguments: [String], directory: URL, environment: [String: String] = [:],
         input: Data? = nil, rejectOutput: Bool = false, rejectDiagnostic: Bool = false) throws {
        operation = "\(binary.lastPathComponent) \(arguments.prefix(2).joined(separator: " "))"
        let name = UUID().uuidString
        output = directory.appendingPathComponent(name + ".out")
        diagnostic = directory.appendingPathComponent(name + ".err")
        let fileManager = FileManager.default
        guard fileManager.createFile(atPath: output.path, contents: nil),
              fileManager.createFile(atPath: diagnostic.path, contents: nil) else { throw DuskError.storage }
        // Restrict only this child's selected descriptor. The host keeps both streams.
        let out = try rejectOutput ? FileHandle(forReadingFrom: output) : FileHandle(forWritingTo: output)
        let err = try rejectDiagnostic ? FileHandle(forReadingFrom: diagnostic) : FileHandle(forWritingTo: diagnostic)
        defer { try? out.close(); try? err.close() }
        child.standardOutput = out
        child.standardError = err
        child.standardInput = FileHandle.nullDevice
        if let input {
            let url = directory.appendingPathComponent(name + ".in")
            try input.write(to: url)
            child.standardInput = try FileHandle(forReadingFrom: url)
        }
        if let expected = ProcessInfo.processInfo.environment["DUSK_TEST_BUILD"],
           ["dusk", "dusk-service"].contains(binary.lastPathComponent) {
            let intended = URL(fileURLWithPath: expected).appendingPathComponent(binary.lastPathComponent)
            guard binary.resolvingSymlinksInPath().path == intended.resolvingSymlinksInPath().path
            else { throw DuskError.unsafePath }
        }
        child.executableURL = binary
        child.currentDirectoryURL = directory
        child.arguments = arguments
        // Put instrumented service and CLI profiles beside the parent Swift Testing
        // profile. SwiftPM merges this run's files into the native coverage report.
        let parent = ProcessInfo.processInfo.environment["LLVM_PROFILE_FILE"]
        let product = Fixture.executable("dusk").deletingLastPathComponent()
        let coverage = product.appendingPathComponent("codecov")
        let profiles = parent != nil && fileManager.fileExists(atPath: coverage.path) ? coverage : directory
        child.environment = environment.merging([
            "SWIFT_BACKTRACE": "enable=no",
            "LLVM_PROFILE_FILE": profiles.appendingPathComponent("\(name)-%p-%m.profraw").path,
        ]) { _, local in local }
        child.terminationHandler = { [finished] _ in finished.signal() }
        try child.run()
        started = true
    }

    var running: Bool { child.isRunning }

    func interrupt() throws {
        guard started, !reaped, child.isRunning else { throw DuskError.unavailable }
        child.interrupt()
    }

    func wait(seconds: Int = 15, stopping: Bool = false) throws -> ToolResult {
        guard !reaped else { throw DuskError.invalidInput }
        let pid = child.processIdentifier
        if stopping {
            if child.isRunning { child.terminate() }
            else { Issue.record("Unexpected early exit of \(operation) (PID \(pid)).") }
        }
        let timeout = finished.wait(timeout: .now() + .seconds(seconds)) == .timedOut
        if timeout {
            Issue.record("Timed out after \(seconds)s waiting for \(operation) (PID \(pid)).")
            if child.isRunning { child.terminate() }
            if finished.wait(timeout: .now() + 2) == .timedOut {
                if child.isRunning { _ = kill(pid, SIGKILL) }
                guard finished.wait(timeout: .now() + 5) == .success else {
                    Issue.record("Could not confirm exit of \(operation) (PID \(pid)).")
                    throw DuskError.uncertain
                }
            }
        }
        reaped = true
        guard !timeout, child.terminationReason == .exit else {
            Issue.record("Abnormal exit of \(operation), PID \(pid), status \(child.terminationStatus).")
            throw DuskError.uncertain
        }
        return try ToolResult(status: child.terminationStatus, stdout: Data(contentsOf: output),
                              stderr: Data(contentsOf: diagnostic))
    }

    deinit {
        if started && !reaped { _ = try? wait(seconds: 3, stopping: child.isRunning) }
    }
}
