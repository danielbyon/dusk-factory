import Darwin
import Foundation

/// Every service instance and client checks the same private directory and file identities.
package struct FileIdentity: Equatable, Sendable {
    private let device: dev_t
    private let inode: ino_t

    package init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    /// Foundation can present /private/tmp as /tmp. Compare filesystem representations
    /// directly so a canonical input remains valid and a symlink spelling stays rejected.
    package static func canonical(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else { return false }
        defer { free(resolved) }
        return String(cString: resolved).utf8.elementsEqual(path.utf8)
    }

    @discardableResult
    package static func directory(_ path: String) throws -> Self {
        guard canonical(path) else { throw DuskError.unsafePath }
        return try check(path, type: S_IFDIR, permissions: 0o700)
    }

    @discardableResult
    package static func check(
        _ path: String, type: mode_t = S_IFREG, permissions: mode_t = 0o600
    ) throws -> Self {
        var info = stat()
        guard !path.utf8.contains(0), lstat(path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == type, info.st_mode & 0o7777 == permissions,
              type == S_IFDIR || info.st_nlink == 1 else { throw DuskError.unsafePath }
        return Self(info)
    }

    @discardableResult
    package static func check(_ fd: Int32, matches expected: Self) throws -> Self {
        var info = stat()
        guard fstat(fd, &info) == 0, Self(info) == expected else { throw DuskError.unsafePath }
        return expected
    }

    package static func document(_ path: String) throws -> Data {
        var info = stat()
        guard path.hasPrefix("/"), !path.utf8.contains(0),
              canonical(path),
              lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o022 == 0, info.st_size > 0, info.st_size <= Wire.inputLimit
        else { throw DuskError.unsafePath }
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw DuskError.unsafePath }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        try check(fd, matches: Self(info))
        guard let contents = try file.read(upToCount: Wire.inputLimit + 1),
              contents.count == info.st_size else { throw DuskError.invalidInput }
        return contents
    }

    package static func openPrivate(_ path: String, flags: Int32) throws -> Int32 {
        let fd = Darwin.open(path, flags | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw DuskError.unsafePath }
        do {
            try check(fd, matches: check(path))
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }
}
