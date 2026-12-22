import Foundation
import Darwin

/// Local sockets never come from an untrusted package path. Recompute the path
/// from the actual directory's device and inode, then verify the recorded peer.
public enum RPCSocket {
    public static func path(for package: URL) throws -> String {
        var info = stat()
        guard stat(package.path, &info) == 0 else { throw posix() }
        let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask,
                                                appropriateFor: nil, create: true)
        let identity = "\(info.st_dev):\(info.st_ino)"
        let hash = identity.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let name = String(hash, radix: 16) + ".sock"
        let folder = cache.appendingPathComponent("com.rxlab.film-workflow", isDirectory: true)
        let preferred = folder.appendingPathComponent("sockets", isDirectory: true)
        let directory = preferred.appendingPathComponent(name).path.utf8.count < 104
            ? preferred : cache.appendingPathComponent("rxfs", isDirectory: true)
        let path = directory.appendingPathComponent(name).path
        guard path.utf8.count < 104 else { throw POSIXError(.ENAMETOOLONG) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard lstat(directory.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), chmod(directory.path, 0o700) == 0 else { throw POSIXError(.EACCES) }
        return path
    }

    private static func posix() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private static func withSocket(_ path: String, connect: Bool) throws -> Int32 {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [UInt8(0)]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw posix() }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect ? Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) :
                          Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            let error = posix()
            Darwin.close(fd)
            throw error
        }
        configure(fd)
        return fd
    }

    private static func configure(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
    }

    private static func sameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0
        var gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == geteuid()
    }

    static func attach(_ package: URL, holder: FilmLockHolder) throws -> FileHandle? {
        guard let path = holder.socketPath, path == (try self.path(for: package)) else { return nil }
        let fd: Int32
        do { fd = try withSocket(path, connect: true) }
        catch let error as POSIXError where [.ENOENT, .ECONNREFUSED].contains(error.code) { return nil }
        var pid: pid_t = 0
        var size = socklen_t(MemoryLayout.size(ofValue: pid))
        // A simultaneous opener may have replaced a stale record between
        // the initial read and connect. Authenticate against the live record.
        guard sameUser(fd), getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0,
              let current = FilmLockHolder.read(package: package),
              current.socketPath == path, pid == current.pid else {
            Darwin.close(fd)
            throw RPCError.locked(holder)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    public static func removeStaleSocket(_ path: String) {
        var info = stat()
        if lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid() {
            unlink(path)
        }
    }

    /// Call only after acquiring the corresponding kernel lock.
    public static func listen(path: String, accept: @escaping @Sendable (FileHandle) -> Void) throws -> DispatchSourceRead {
        removeStaleSocket(path)
        let listener = try withSocket(path, connect: false)
        guard Darwin.listen(listener, 32) == 0, fcntl(listener, F_SETFL, O_NONBLOCK) == 0 else {
            let error = posix()
            Darwin.close(listener)
            throw error
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: listener,
                                                  queue: DispatchQueue(label: "film.core.accept"))
        source.setEventHandler {
            while true {
                let fd = Darwin.accept(listener, nil, nil)
                guard fd >= 0 else { return }
                guard sameUser(fd), fcntl(fd, F_SETFL, 0) == 0 else { Darwin.close(fd); continue }
                configure(fd)
                accept(FileHandle(fileDescriptor: fd, closeOnDealloc: true))
            }
        }
        source.setCancelHandler { Darwin.close(listener) }
        source.resume()
        return source
    }
}
