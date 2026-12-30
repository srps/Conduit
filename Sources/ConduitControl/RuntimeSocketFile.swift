// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation

/// Why the control socket could not be opened. The host shows the text to the user, so each case says what to do or what failed.
package enum RuntimeSocketError: Error, Equatable, LocalizedError {
    case pathTooLong(String)
    /// Another process serves this path, or holds the lock that guards it.
    case inUse(String)
    /// Something that is not a socket is at the path. It is left alone.
    case notASocket(String)
    case system(step: String, code: Int32)

    package var errorDescription: String? {
        switch self {
        case .pathTooLong(let path):
            "The control socket path is too long for macOS: \(path). Use a shorter state directory."
        case .inUse(let path):
            "Another process already serves the control socket at \(path). Stop it, or use another state directory."
        case .notASocket(let path):
            "A file that is not a socket is at \(path). Conduit does not remove it. Move it, then start again."
        case .system(let step, let code):
            "The control socket could not be opened: \(step) failed (\(String(cString: strerror(code))))."
        }
    }
}

/// Exclusive ownership of the socket's path (#483), and its listening descriptor.
///
/// A lock file beside the socket decides who owns the path. The socket file cannot decide it: a crash leaves the file behind, and two
/// processes that both find it dead would remove each other's. The kernel drops the lock when its holder dies, so a crash never blocks
/// the next start. The lock file is never removed, because a removed one would let two holders lock two different files.
final class RuntimeSocketFile {
    let listener: Int32
    /// Whether a socket left by a process that no longer runs was removed.
    let replacedStale: Bool
    private let path: String
    private let identity: stat
    private let lock: Int32
    private var released = false

    init(path: String) throws {
        var address = sockaddr_un()
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw RuntimeSocketError.pathTooLong(path) }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }

        let lock = open(path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw RuntimeSocketError.system(step: "opening its lock", code: errno) }
        var listener: Int32 = -1
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw errno == EWOULDBLOCK ? RuntimeSocketError.inUse(path) : .system(step: "locking", code: errno)
            }
            replacedStale = try Self.removeStale(at: path)

            listener = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard listener >= 0 else { throw RuntimeSocketError.system(step: "socket", code: errno) }
            let flags = fcntl(listener, F_GETFL)
            guard flags >= 0, fcntl(listener, F_SETFL, flags | O_NONBLOCK) == 0, fcntl(listener, F_SETFD, FD_CLOEXEC) == 0 else {
                throw RuntimeSocketError.system(step: "fcntl", code: errno)
            }
            let bound = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard bound == 0 else { throw RuntimeSocketError.system(step: "bind", code: errno) }
            // Nobody can connect before `listen`, so the file is private before it is usable.
            var identity = stat()
            guard chmod(path, 0o600) == 0, lstat(path, &identity) == 0, listen(listener, Self.backlog) == 0 else {
                let code = errno
                unlink(path)
                throw RuntimeSocketError.system(step: "listen", code: code)
            }
            self.identity = identity
        } catch {
            if listener >= 0 { close(listener) }
            close(lock)
            throw error
        }
        self.path = path
        self.lock = lock
        self.listener = listener
    }

    /// Connections the kernel holds while the server is at its limit. The next one is refused, and its client reports that nothing was sent.
    private static let backlog: Int32 = 16

    /// Removes the socket file, only while it is still the one this value made. Returns the error when a file that is still ours stays
    /// behind; the next start then treats it as stale.
    func removeFile() -> Int32? {
        var current = stat()
        guard lstat(path, &current) == 0 else { return errno == ENOENT ? nil : errno }
        guard current.st_ino == identity.st_ino, current.st_dev == identity.st_dev else { return nil }
        return unlink(path) == 0 || errno == ENOENT ? nil : errno
    }

    /// Lets another process take the path. Call it after the listener has closed.
    func releaseLock() {
        guard !released else { return }
        released = true
        close(lock)
    }

    deinit { releaseLock() }

    /// The caller holds the lock, so a socket that nobody answers on was left by a process that is gone. One that answers belongs to a
    /// program that does not use the lock, and it is left alone.
    private static func removeStale(at path: String) throws -> Bool {
        var found = stat()
        guard lstat(path, &found) == 0 else {
            guard errno == ENOENT else { throw RuntimeSocketError.system(step: "lstat", code: errno) }
            return false
        }
        guard found.st_mode & S_IFMT == S_IFSOCK else { throw RuntimeSocketError.notASocket(path) }
        let probe = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard probe >= 0 else { throw RuntimeSocketError.system(step: "socket", code: errno) }
        defer { close(probe) }
        switch HelperLineIO.connect(fd: probe, path: path, deadline: HelperLineIO.deadline(afterMilliseconds: 1_000)) {
        case ECONNREFUSED?:
            guard unlink(path) == 0 else { throw RuntimeSocketError.system(step: "removing the old socket", code: errno) }
            return true
        case ENOENT?:
            return false
        case nil, ETIMEDOUT?:
            throw RuntimeSocketError.inUse(path)
        case let code?:
            throw RuntimeSocketError.system(step: "checking the old socket", code: code)
        }
    }
}
