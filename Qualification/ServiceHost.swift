import Darwin
import Dependencies
import DuskInterface
@testable import DuskService
import Foundation

/// This executable links the Debug service objects. Only this composition
/// root knows about markers, controlled peers or synthetic repositories.
private struct Fixture: Codable, Sendable {
    let run: UUID
    let history: UUID
    let resources: [UUID]
    let projects: [Project]
    let slots: Int

    func client(_ root: String, mode: String) -> ExecutionClient {
        let accepts: @Sendable (ScratchScope) -> Bool = { scratch in
            scratch.run == run && resources.contains(scratch.resource) && [128, 256].contains(scratch.maximumBytes)
        }
        return ExecutionClient(
            capacity: mode == "parked" ? 0 : slots,
            supports: { intent in
                intent.scope.responsibility == .controlledAppend && intent.scope.scratch.map(accepts) == true
            },
            permitsScratch: accepts,
            connect: { order in
                guard order.history == history, let scratch = order.scope.scratch, accepts(scratch),
                      order.scope.responsibility == .controlledAppend else { throw DuskError.unauthorized }
                let peer = try LocalReceiver(path: root + "/tap").channel()
                guard mode == "cancel", order.target.number == 7 else { return peer }
                return ExecutionClient.Connection(capabilities: peer.capabilities, initiate: peer.initiate) { data in
                    let request = try Wire.decode(ReceiverRequest.self, from: data)
                    let marker = root + "/cancel-" + order.attempt.uuidString
                    if request.action == .inspect, FileManager.default.fileExists(atPath: marker),
                       let fd = try? FileIdentity.openPrivate(marker + ".seen", flags: O_CREAT | O_EXCL | O_WRONLY) {
                        close(fd)
                        throw CancellationError()
                    }
                    return try peer.exchange(data)
                }
            },
            observe: { order in
                let peer = try LocalReceiver(path: root + "/eye")
                return try Wire.decode(EffectObservation.self, from: peer.exchange(Wire.encode(order)))
            })
    }

    var repository: RepositoryClient {
        RepositoryClient(register: { registration, _ in
            guard registration.settings.projects.map(\.id) == projects.map(\.id),
                  registration.settings.preventIdleSleep != true else { throw DuskError.invalidInput }
            return projects
        }, observe: { project, candidate, _, _ in
            guard projects.contains(project) else { throw DuskError.identity }
            let number = try GitHubItem(candidate.item, repository: project.repository.name).number
            let side = PullSide(repository: project.repository.id, name: project.repository.name,
                                branch: project.checkout.branch, commit: project.checkout.commit,
                                tree: project.checkout.tree)
            let base = PullSide(repository: side.repository, name: side.name, branch: "main",
                                commit: side.commit, tree: side.tree)
            let target = Target(repository: side.repository, pullID: "PR\(number)", number: number,
                                base: base, head: side, checkout: project.checkout, issueID: nil, state: .open)
            return ReviewObservation(target: target, created: "2026-01-01T00:00:00Z", prerequisites: [])
        })
    }
}

private struct Authorization: Decodable {
    let candidate: String
    let run: UUID
    let driver: pid_t
    let `case`: String

    func verify(_ run: UUID, mode: String) throws {
        guard self.run == run, driver == getppid(), candidate.count == 64, candidate.allSatisfy(\.isHexDigit)
        else { throw DuskError.unauthorized }
        if mode == "ordinary" { return }
        let writers = self.case.hasPrefix("writers-")
        let controls = self.case.hasSuffix("-idle") || self.case.hasSuffix("-loaded")
        if mode == "parked" && (writers || controls) { return }
        if writers && (mode == "cancel" || mode.hasPrefix("race,")) { return }
        let points = ["before-commit": "1", "after-commit": "2", "after-claim": "3", "after-receipt": "5"]
        if points[self.case] == mode { return }
        if controls && (self.case.hasPrefix("before-") && mode.hasPrefix("6,")
                        || self.case.hasPrefix("middle-") && mode.hasPrefix("7,")) { return }
        throw DuskError.unauthorized
    }
}

private final class Witness: @unchecked Sendable {
    let bytes: UnsafeMutableRawPointer
    let selected: DispatchObserver.Boundary
    let point: UInt8
    let run: UUID
    let target: UUID?

    init(file: String, point: UInt8, run: UUID, target: UUID?) throws {
        switch point {
        case 1: selected = .writingIntent
        case 2: selected = .committedIntent
        case 3: selected = .claimed
        case 5: selected = .received
        case 6: selected = .beforeValidation
        case 7: selected = .validated
        default: throw DuskError.invalidInput
        }
        self.point = point
        self.run = run
        self.target = target
        let fd = try FileIdentity.openPrivate(file, flags: O_RDWR)
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size == 4096,
              let mapping = mmap(nil, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0),
              mapping != MAP_FAILED, mapping.load(as: UInt8.self) == 0
        else { throw DuskError.unsafePath }
        bytes = mapping
        bytes.storeBytes(of: getpid(), toByteOffset: 4, as: pid_t.self)
        bytes.storeBytes(of: run.uuid, toByteOffset: 16, as: uuid_t.self)
    }

    deinit { munmap(bytes, 4096) }

    func reached(_ boundary: DispatchObserver.Boundary, _ operation: UUID, _ attempt: UUID?) throws {
        guard boundary == selected, target == nil || target == operation else { return }
        guard bytes.load(fromByteOffset: 2, as: UInt8.self) == 0 else { throw DuskError.held }
        guard bytes.load(as: UInt8.self) == 0 else { return }
        // The transaction witness uses only the preallocated slot and a
        // process stop. The driver must independently establish child status.
        bytes.storeBytes(of: operation.uuid, toByteOffset: 32, as: uuid_t.self)
        if let attempt { bytes.storeBytes(of: attempt.uuid, toByteOffset: 48, as: uuid_t.self) }
        bytes.storeBytes(of: point, as: UInt8.self)
        if point <= 5 {
            raise(SIGSTOP)
            return
        }
        // These two barriers apply only to this dispatch, outside every
        // write and the final handoff lock. A missed release fails the run.
        let limit = DispatchTime.now() + .seconds(20)
        while bytes.load(fromByteOffset: 1, as: UInt8.self) == 0 {
            if DispatchTime.now() >= limit {
                bytes.storeBytes(of: UInt8(1), toByteOffset: 2, as: UInt8.self)
                throw DuskError.held
            }
            usleep(1_000)
        }
    }
}

@main
struct QualificationHost {
    static func main() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 3 || args.count == 4, args[0] == "--disposable",
              let run = UUID(uuidString: args[2]) else { throw DuskError.invalidInput }
        let root = args[1]
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().path
        guard root == source + "/.build/q" + run.uuidString.prefix(12) else { throw DuskError.unsafePath }
        try FileIdentity.directory(root)
        let fixture = try Wire.decode(Fixture.self, from: FileIdentity.document(root + "/fixture.json"))
        guard fixture.run == run, (1...2).contains(fixture.slots),
              fixture.projects.allSatisfy({ $0.checkout.root.hasPrefix(root + "/") })
        else { throw DuskError.identity }
        let mode = args.count == 4 ? args[3] : "ordinary"
        let authorization = try JSONDecoder().decode(Authorization.self, from: FileIdentity.document(root + "/armed.json"))
        try authorization.verify(run, mode: mode)
        var observer = DispatchObserver()
        if mode.hasPrefix("race,") {
            guard let operation = UUID(uuidString: String(mode.dropFirst(5))) else { throw DuskError.invalidInput }
            // Hold distinct discovery proposals before either enters the writer.
            // A command and a recovery scan can then contend for the same work.
            observer.reached = { boundary, target, attempt in
                guard case .preparedClaim(let trigger, let revision) = boundary,
                      target == operation, let attempt else { return }
                let origin: String = switch trigger {
                case .startup: "startup"
                case .monitor: "monitor"
                case .notification(let request, let commit): "notification_\(request.uuidString)_\(commit)"
                }
                let file = root + "/proposal-\(operation.uuidString)-\(attempt.uuidString)_\(revision)_\(origin)"
                let fd = try FileIdentity.openPrivate(file, flags: O_CREAT | O_EXCL | O_WRONLY)
                close(fd)
                let limit = DispatchTime.now() + .seconds(8)
                while !FileManager.default.fileExists(atPath: root + "/race-release") {
                    if DispatchTime.now() >= limit {
                        let expired = try FileIdentity.openPrivate(file + ".expired", flags: O_CREAT | O_EXCL | O_WRONLY)
                        close(expired)
                        throw DuskError.held
                    }
                    usleep(1_000)
                }
            }
        } else if !["ordinary", "parked", "cancel"].contains(mode) {
            let fields = mode.split(separator: ",")
            guard let first = fields.first, let point = UInt8(first) else { throw DuskError.invalidInput }
            let target = fields.count == 2 ? UUID(uuidString: String(fields[1])) : nil
            guard point <= 5 ? fields.count == 1 : target != nil else { throw DuskError.invalidInput }
            let witness = try Witness(file: root + "/marker", point: point, run: run, target: target)
            observer.reached = witness.reached
        }
        try await withDependencies {
            $0.repositoryClient = fixture.repository
            $0.executionClient = fixture.client(root, mode: mode)
            $0.dispatchObserver = observer
            $0.sleepControl = SleepControl(externalPower: { false }, prevent: { {} })
        } operation: {
            try await ServiceMain.run(["start", root + "/db", fixture.history.uuidString])
        }
    }
}
