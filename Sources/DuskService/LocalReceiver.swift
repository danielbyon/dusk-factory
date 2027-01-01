import Darwin
import DuskInterface
import Foundation

/// One local exchange per connection. The receiver announces its capabilities
/// first. It must have the service user's identity and a private socket.
final class LocalReceiver: Sendable {
    private let descriptor: Int32

    init(path: String) throws {
        let parent = (path as NSString).deletingLastPathComponent
        try FileIdentity.directory(parent)
        let identity = try FileIdentity.check(path, type: S_IFSOCK)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = path.utf8CString
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw DuskError.unsafePath }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes.map(UInt8.init(bitPattern:))) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DuskError.unavailable }
        do {
            var one: Int32 = 1
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
            else { throw DuskError.unavailable }
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else { throw DuskError.unavailable }
            var user = uid_t()
            var group = gid_t()
            guard getpeereid(fd, &user, &group) == 0, user == geteuid(),
                  try FileIdentity.check(path, type: S_IFSOCK) == identity else { throw DuskError.unauthorized }
            descriptor = fd
        } catch {
            close(fd)
            throw error
        }
    }

    deinit { close(descriptor) }

    func channel() throws -> ExecutionClient.Connection {
        let capabilities = try Wire.decode(ReceiverCapabilities.self, from: receive())
        return ExecutionClient.Connection(capabilities: capabilities, initiate: send, exchange: exchange)
    }

    func exchange(_ input: Data) throws -> Data {
        try send(input)
        return try receive()
    }

    private func send(_ input: Data) throws {
        guard input.count <= Wire.inputLimit else { throw DuskError.invalidInput }
        let frame = input + Data([10])
        try Self.sendFrame(frame) { bytes, count in
            Darwin.send(descriptor, bytes, count, MSG_DONTWAIT)
        }
    }

    /// Advances through bytes accepted by one nonblocking connection. A short
    /// positive write sends only its suffix; errors and no progress stay uncertain.
    static func sendFrame(_ frame: Data, using send: (UnsafeRawPointer, Int) -> Int) throws {
        try frame.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { throw DuskError.uncertain }
            var offset = 0
            while offset < bytes.count {
                let remaining = bytes.count - offset
                let count = send(base.advanced(by: offset), remaining)
                guard count > 0, count <= remaining else { throw DuskError.uncertain }
                offset += count
            }
        }
    }

    private func receive() throws -> Data {
        let end = DispatchTime.now() + .milliseconds(500)
        var descriptor = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while bytes.count <= Wire.inputLimit {
            let now = DispatchTime.now()
            guard now < end else { throw DuskError.uncertain }
            let remaining = Int32((end.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
            let available = poll(&descriptor, 1, remaining)
            if available < 0 && errno == EINTR { continue }
            guard available > 0 else { throw DuskError.uncertain }
            let count = recv(descriptor.fd, &buffer, buffer.count, 0)
            if count < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard count > 0 else { throw DuskError.uncertain }
            if let end = buffer[..<count].firstIndex(of: 10) {
                guard end == count - 1, bytes.count + end <= Wire.inputLimit else { throw DuskError.invalidInput }
                bytes.append(contentsOf: buffer[..<end])
                return bytes
            }
            bytes.append(contentsOf: buffer[..<count])
        }
        throw DuskError.invalidInput
    }
}
