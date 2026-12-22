import Foundation
import Darwin

extension FilmProtocol {
    /// The lock and device header only need the local machine name. Avoid
    /// Foundation's hostname resolution on every new headless process.
    public static let localHostName: String = {
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buffer, buffer.count - 1) == 0, buffer[0] != 0 else { return "localhost" }
        return String(cString: buffer)
    }()
}

public struct FilmLockHolder: Codable, Sendable {
    public let pid: Int32
    public let host: String
    public let coreVersion: String
    public let socketPath: String?

    public static func read(package: URL) -> Self? {
        let path = package.appendingPathComponent(".core.lock").path
        let fd = Darwin.open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= 8192 else { return nil }
        var data = Data(count: Int(info.st_size))
        let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard n == data.count else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

/// Never unlink the lock file. A concurrent opener may already have its inode.
/// The kernel releases ownership on crash and the next owner replaces the record.
public final class FilmPackageLock: Sendable {
    private let fd: Int32
    public let holder: FilmLockHolder

    public init(package: URL, socketPath: String? = nil) throws {
        let record = FilmLockHolder(pid: getpid(), host: FilmProtocol.localHostName,
                                    coreVersion: FilmProtocol.coreVersion, socketPath: socketPath)
        let data = try JSONEncoder().encode(record)
        let path = package.appendingPathComponent(".core.lock").path
        let handle = Darwin.open(path, O_CLOEXEC | O_CREAT | O_NOFOLLOW | O_RDWR | O_NONBLOCK, 0o600)
        guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            var info = stat()
            guard fstat(handle, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else {
                throw POSIXError(.EINVAL)
            }
            guard flock(handle, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw RPCError.locked(FilmLockHolder.read(package: package)) }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard ftruncate(handle, 0) == 0,
                  data.withUnsafeBytes({ Darwin.write(handle, $0.baseAddress, $0.count) }) == data.count else {
                throw POSIXError(.EIO)
            }
        } catch {
            Darwin.close(handle)
            throw error
        }
        holder = record
        fd = handle
    }

    deinit { Darwin.close(fd) }
}
