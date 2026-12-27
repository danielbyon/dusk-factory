import CryptoKit
import Darwin
import Foundation

/// One operation per authenticated local connection. Both peers check the kernel's effective
/// user ID. A per-launch secret authenticates the portfolio and two fresh challenges before
/// the client transmits any command. A process with full access to the Owner's files can
/// impersonate this controller. This boundary does not isolate malicious same-user processes.
package enum OwnerChannel {
    private static let challengeLength = 32
    private static let responseLimit = 8 * 1024 * 1024

    /// Darwin reserves a fixed-size sun_path, including the terminating NUL. Check it before
    /// initialization or a paused launch can write anything.
    package static func validate(_ reference: PortfolioReference) throws {
        guard !reference.directory.utf8.contains(0), reference.directory.hasPrefix("/"),
              reference.socket.utf8CString.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path)
        else { throw DuskError.unsafePath }
        var info = stat()
        if lstat(reference.socket, &info) == 0 {
            try FileIdentity.check(reference.socket, type: S_IFSOCK)
        }
        _ = try capabilityIdentity(reference.capability)
    }

    package static func randomBytes() -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<challengeLength).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    private static func capabilityIdentity(_ path: String) throws -> FileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            guard errno == ENOENT else { throw DuskError.unsafePath }
            return nil
        }
        let identity = try FileIdentity.check(path)
        guard FileIdentity(info) == identity, info.st_size == challengeLength else { throw DuskError.unsafePath }
        return identity
    }

    /// Until rename succeeds, the listener has either its previous complete
    /// capability or no published file. Never repair an invalid file in place.
    static func publishCapability(_ reference: PortfolioReference, write: (FileHandle) throws -> Void) throws {
        let directory = try FileIdentity.directory(reference.directory)
        let destination = reference.capability
        let previous = try capabilityIdentity(destination)
        let temporary = destination + "." + UUID().uuidString
        let fd = try FileIdentity.openPrivate(temporary, flags: O_WRONLY | O_CREAT | O_EXCL)
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let identity = try FileIdentity.check(fd, matches: FileIdentity.check(temporary))
        defer {
            if (try? FileIdentity.check(temporary)) == identity { _ = unlink(temporary) }
        }
        try write(file)
        try file.close()
        guard try FileIdentity.directory(reference.directory) == directory,
              try capabilityIdentity(temporary) == identity,
              try capabilityIdentity(destination) == previous,
              renamex_np(temporary, destination, previous == nil ? UInt32(RENAME_EXCL) : 0) == 0
        else { throw DuskError.unsafePath }
    }

    package static func listen(_ reference: PortfolioReference, secret: Data) throws -> Int32 {
        try FileIdentity.directory(reference.directory)
        let socket = try makeSocket()
        do {
            var info = stat()
            if lstat(reference.socket, &info) == 0 {
                try FileIdentity.check(reference.socket, type: S_IFSOCK)
                guard unlink(reference.socket) == 0 else { throw DuskError.unsafePath }
            }
            try address(reference.socket) { Darwin.bind(socket, $0, $1) }
            guard chmod(reference.socket, 0o600) == 0 else { throw DuskError.unsafePath }
            try FileIdentity.check(reference.socket, type: S_IFSOCK)
            try publishCapability(reference) { try $0.write(contentsOf: secret) }
            guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0, Darwin.listen(socket, 16) == 0 else {
                throw DuskError.unavailable
            }
            return socket
        } catch {
            close(socket)
            throw error
        }
    }

    package static func perform(_ request: OwnerRequest, on reference: PortfolioReference) throws -> Reply {
        try submit(request, on: reference).response()
    }

    /// Closing the connection only ends the local wait. It does not send a cancellation.
    package final class Submission {
        private let fd: Int32
        private let prefix: Data
        private let secret: Data
        private let readsOnly: Bool

        fileprivate init(fd: Int32, prefix: Data, secret: Data, readsOnly: Bool) {
            self.fd = fd
            self.prefix = prefix
            self.secret = secret
            self.readsOnly = readsOnly
        }

        package func response() throws -> Reply {
            do {
                return try readResponse(prefix: prefix, key: secret, readsOnly: readsOnly) {
                    try receiveFrame(fd, limit: responseLimit)
                }
            } catch {
                throw readsOnly ? DuskError.unavailable : DuskError.uncertain
            }
        }

        deinit { close(fd) }
    }

    package static func submit(_ request: OwnerRequest, on reference: PortfolioReference) throws -> Submission {
        try FileIdentity.directory(reference.directory)
        guard access(reference.socket, F_OK) == 0 else { throw DuskError.unavailable }
        try FileIdentity.check(reference.socket, type: S_IFSOCK)
        try FileIdentity.check(reference.capability)
        let secret = try FileIdentity.document(reference.capability)
        guard secret.count == challengeLength else { throw DuskError.unauthorized }
        let socket = try makeSocket()
        var transferred = false
        defer { if !transferred { close(socket) } }
        try address(reference.socket) { Darwin.connect(socket, $0, $1) }
        try configure(socket, timeout: 5)
        let challenge = randomBytes()
        try sendFrame(socket, challenge)
        let handshake = try receiveFrame(socket, limit: 64)
        let tag = challenge + (try Wire.encode(reference))
        let nonce = try verify(handshake, prefix: tag, key: secret)
        guard nonce.count == challengeLength else { throw DuskError.unauthorized }
        let payload = try Wire.encode(Envelope(version: Wire.version, request: request))
        guard request.input.count <= Wire.inputLimit else { throw DuskError.invalidInput }
        do {
            try configure(socket, timeout: 90)
            try sendFrame(socket, sign(payload, prefix: nonce, key: secret))
            transferred = true
            return Submission(fd: socket, prefix: nonce + challenge, secret: secret, readsOnly: request.command.readsOnly)
        } catch {
            throw request.command.readsOnly ? DuskError.unavailable : DuskError.uncertain
        }
    }

    package struct AuthenticatedRequest: Sendable {
        package let request: OwnerRequest
        private let secret: Data
        private let prefix: Data

        fileprivate init(_ request: OwnerRequest, secret: Data, prefix: Data) {
            self.request = request
            self.secret = secret
            self.prefix = prefix
        }

        package func respond(_ reply: Reply, on socket: Int32) throws {
            try writeResponse(reply, prefix: prefix, key: secret) { try sendFrame(socket, $0) }
        }
    }

    package static func receive(
        on socket: Int32, reference: PortfolioReference, secret: Data
    ) throws -> AuthenticatedRequest {
        guard fcntl(socket, F_SETFL, 0) == 0 else { throw DuskError.unavailable }
        try configure(socket, timeout: 5)
        let challenge = try receiveFrame(socket, limit: challengeLength)
        guard challenge.count == challengeLength else { throw DuskError.unauthorized }
        let nonce = randomBytes()
        try sendFrame(socket, sign(nonce, prefix: challenge + Wire.encode(reference), key: secret))
        let frame = try receiveFrame(socket, limit: 2 * Wire.inputLimit)
        let data = try verify(frame, prefix: nonce, key: secret)
        let envelope = try Wire.decode(Envelope.self, from: data)
        guard envelope.version == Wire.version, envelope.request.input.count <= Wire.inputLimit,
              envelope.request.command.readsOnly == (envelope.request.requestID == nil)
        else { throw DuskError.invalidInput }
        return AuthenticatedRequest(envelope.request, secret: secret, prefix: nonce + challenge)
    }

    /// A small response has the original single-frame representation. Only an inspection
    /// may span frames. Encode the immutable snapshot once, then authenticate each fragment,
    /// its continuation marker and the preceding tag under this connection's challenge.
    /// A dropped, repeated or reordered fragment can never yield a partial inspection.
    private enum Fragment: UInt8 { case more = 0, last = 1 }
    private static let tagLength = 32

    static func writeResponse(
        _ reply: Reply, prefix: Data, key: Data, send: (Data) throws -> Void
    ) throws {
        let bytes = try Wire.encode(reply)
        if bytes.count <= responseLimit - tagLength {
            try send(sign(bytes, prefix: prefix, key: key))
            return
        }
        guard reply.kind == .inspection else { throw DuskError.invalidInput }
        let capacity = responseLimit - tagLength - 1
        var context = prefix
        for start in stride(from: 0, to: bytes.count, by: capacity) {
            let end = min(bytes.count, start + capacity)
            let marker: Fragment = end < bytes.count ? .more : .last
            let part = Data([marker.rawValue]) + bytes[start..<end]
            let frame = sign(part, prefix: context, key: key)
            try send(frame)
            context = prefix + frame.prefix(tagLength)
        }
    }

    static func readResponse(
        prefix: Data, key: Data, readsOnly: Bool, receive: () throws -> Data
    ) throws -> Reply {
        var context = prefix
        var bytes = Data()
        while true {
            let frame = try receive()
            let part = try verify(frame, prefix: context, key: key)
            // A standalone JSON object never starts with a binary continuation marker.
            if bytes.isEmpty && part.first != Fragment.more.rawValue {
                return try Wire.decode(Reply.self, from: part)
            }
            guard readsOnly, part.count > 1, let first = part.first,
                  let marker = Fragment(rawValue: first),
                  marker == .last || frame.count == responseLimit else { throw DuskError.invalidInput }
            bytes.append(part.dropFirst())
            if marker == .last {
                let reply = try Wire.decode(Reply.self, from: bytes)
                guard reply.kind == .inspection else { throw DuskError.invalidInput }
                return reply
            }
            context = prefix + frame.prefix(tagLength)
        }
    }

    private struct Envelope: Codable {
        let version: Int
        let request: OwnerRequest
    }

    private static func sign(_ payload: Data, prefix: Data, key: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: prefix + payload, using: SymmetricKey(data: key))
        return Data(mac) + payload
    }

    private static func verify(_ frame: Data, prefix: Data, key: Data) throws -> Data {
        let mac = frame.prefix(tagLength)
        let payload = Data(frame.dropFirst(tagLength))
        guard HMAC<SHA256>.isValidAuthenticationCode(
            mac, authenticating: prefix + payload, using: SymmetricKey(data: key)
        ) else { throw DuskError.unauthorized }
        return payload
    }

    private static func makeSocket() throws -> Int32 {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DuskError.unavailable }
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            close(fd)
            throw DuskError.unavailable
        }
        return fd
    }

    private static func configure(_ fd: Int32, timeout: Int) throws {
        var user = uid_t()
        var group = gid_t()
        guard getpeereid(fd, &user, &group) == 0, user == geteuid() else { throw DuskError.unauthorized }
        var flag: Int32 = 1
        var duration = timeval(tv_sec: timeout, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &flag, socklen_t(MemoryLayout<Int32>.size)) == 0,
              setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &duration, size) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &duration, size) == 0
        else { throw DuskError.unavailable }
    }

    private static func address(_ path: String, _ operation: (UnsafePointer<sockaddr>, socklen_t) -> Int32) throws {
        var location = sockaddr_un()
        location.sun_family = sa_family_t(AF_UNIX)
        location.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: location.sun_path) else { throw DuskError.unsafePath }
        withUnsafeMutableBytes(of: &location.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        let result = withUnsafePointer(to: &location) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                operation($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw DuskError.unavailable }
    }

    private static func sendFrame(_ fd: Int32, _ payload: Data) throws {
        guard payload.count <= responseLimit else { throw DuskError.invalidInput }
        var count = UInt32(payload.count).bigEndian
        let frame = withUnsafeBytes(of: &count) { Data($0) } + payload
        try frame.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw DuskError.invalidInput }
            var written = 0
            while written < bytes.count {
                let n = send(fd, base.advanced(by: written), bytes.count - written, 0)
                if n == -1 && errno == EINTR { continue }
                guard n > 0 else { throw DuskError.unavailable }
                written += n
            }
        }
    }

    private static func receiveFrame(_ fd: Int32, limit: Int) throws -> Data {
        func receive(_ length: Int) throws -> Data {
            var bytes = Data(count: length)
            try bytes.withUnsafeMutableBytes { buffer in
                guard let base = buffer.baseAddress else { throw DuskError.invalidInput }
                var read = 0
                while read < length {
                    let n = recv(fd, base.advanced(by: read), length - read, 0)
                    if n == -1 && errno == EINTR { continue }
                    guard n > 0 else { throw DuskError.unavailable }
                    read += n
                }
            }
            return bytes
        }
        let count = try receive(4).reduce(0) { ($0 << 8) | Int($1) }
        guard (1...limit).contains(count) else { throw DuskError.invalidInput }
        return try receive(count)
    }
}
