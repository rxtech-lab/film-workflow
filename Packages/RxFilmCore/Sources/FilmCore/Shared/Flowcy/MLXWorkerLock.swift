import Darwin
import Foundation

/// A single local video worker fits in unified memory. Covers Python workers
/// too, and is released by the kernel if an owning film daemon crashes.
nonisolated final class MLXWorkerLock {
    private let descriptor: Int32

    init(directory: URL = FileStorage.appSupportURL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appending(path: "mlx-worker.lock")
        let fd = open(path.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(fd)
            if failure == EWOULDBLOCK { throw LocalVideoGenError.busy(projectName: "another film") }
            throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
        }
        self.descriptor = fd
    }

    deinit { close(descriptor) }
}
