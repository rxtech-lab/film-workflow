import Foundation
import Darwin

/// Daemons retain a shared kernel lock even with --no-attach. Sparkle's
/// exclusive lock protects the app bundle across all CLI clients and films.
/// The file has no liveness information to go stale after an abnormal exit.
public final class CoreUpdateLease: Sendable {
    private let fd: Int32

    public init(installing: Bool) throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
        let folder = support.appendingPathComponent("com.rxlab.film-workflow")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let path = folder.appendingPathComponent("filmstudio-update.lock").path
        let handle = Darwin.open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard handle >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(handle, (installing ? LOCK_EX : LOCK_SH) | LOCK_NB) == 0 else {
            Darwin.close(handle)
            throw RPCError(-32005, installing ? "filmstudio-core is active" : "Film Studio is updating")
        }
        fd = handle
    }

    deinit { Darwin.close(fd) }
}
