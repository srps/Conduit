// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation

/// Why the control socket could not be opened. The host shows the text to the user, so each case says what to do or what failed.
package enum RuntimeSocketError: Error, Equatable, LocalizedError {
    case pathTooLong(String)
    /// Another process holds the lock that guards this path.
    case inUse(String)
    /// Something this protocol's servers did not make is at the path. It is left alone.
    case occupied(String)
    case system(step: String, code: Int32)

    package var errorDescription: String? {
        switch self {
        case .pathTooLong(let path):
            "The control socket path is too long for macOS: \(path). Use a shorter state directory."
        case .inUse(let path):
            "Another process already serves the control socket at \(path). Stop it, or use another state directory."
        case .occupied(let path):
            "Conduit did not make the file at \(path), so it does not remove it. If nothing uses that file, remove it, then start again."
        case .system(let step, let code):
            "The control socket could not be opened: \(step) failed (\(String(cString: strerror(code))))."
        }
    }
}

/// Exclusive ownership of the socket's path (#483), and its listening descriptor.
///
/// A lock file beside the socket decides who owns the path. The kernel drops the lock when its holder dies, so a crash never blocks the
/// next start. The lock file is never removed, because a removed one would let two holders lock two different files.
///
/// The lock file also records which socket file its holder made. A socket at the path is removed only when it is that one. Whether it
/// answers proves nothing: a live server with a full queue refuses a connection exactly as a dead one does (#587).
final class RuntimeSocketFile {
    /// Which file a path names. An inode number is not used again on APFS, and the birth time tells two files apart where it is. The
    /// device number is left out, because it can change when the Mac restarts.
    private struct Identity: Equatable {
        let inode: UInt64
        let bornSeconds: Int
        let bornNanoseconds: Int

        init(_ status: stat) {
            inode = status.st_ino
            bornSeconds = status.st_birthtimespec.tv_sec
            bornNanoseconds = status.st_birthtimespec.tv_nsec
        }

        init?(record: String) {
            let fields = record.split(whereSeparator: \.isWhitespace)
            guard fields.count == 3, let inode = UInt64(fields[0]), let seconds = Int(fields[1]), let nanoseconds = Int(fields[2]) else { return nil }
            self.inode = inode
            bornSeconds = seconds
            bornNanoseconds = nanoseconds
        }

        var record: String { "\(inode) \(bornSeconds) \(bornNanoseconds)\n" }
    }

    let listener: Int32
    /// Whether a socket left by a server that died was removed.
    let replacedStale: Bool
    private let path: String
    private let identity: Identity
    private let lock: Int32
    private var released = false

    /// Connections the kernel holds while the server is at its limit or has no processor. The next one is refused, and its client tries
    /// again for a while. It is the most macOS allows by default (`kern.ipc.somaxconn`).
    private static let backlog: Int32 = 128

    /// Each step leaves a state the next start can clear, wherever a crash lands. The socket is made under a second name, recorded, and
    /// then moved to its path, so an unrecorded socket is never at the path.
    init(path: String) throws {
        let unfinished = path + ".new"
        var address = sockaddr_un()
        guard unfinished.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw RuntimeSocketError.pathTooLong(path) }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: unfinished.utf8) }

        let lock = open(path + ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw RuntimeSocketError.system(step: "opening its lock", code: errno) }
        var listener: Int32 = -1
        var made = false
        do {
            guard flock(lock, LOCK_EX | LOCK_NB) == 0 else {
                throw errno == EWOULDBLOCK ? RuntimeSocketError.inUse(path) : .system(step: "locking", code: errno)
            }
            if let leftover = try Self.status(of: unfinished) {
                guard leftover.st_mode & S_IFMT == S_IFSOCK else { throw RuntimeSocketError.occupied(unfinished) }
                try Self.remove(unfinished)
            }
            if let current = try Self.status(of: path) {
                guard current.st_mode & S_IFMT == S_IFSOCK, Self.recorded(in: lock) == Identity(current) else {
                    throw RuntimeSocketError.occupied(path)
                }
                try Self.remove(path)
                replacedStale = true
            } else {
                replacedStale = false
            }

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
            made = true
            // Nobody can connect before `listen`, so the file is private before it is usable.
            guard chmod(unfinished, 0o600) == 0, listen(listener, Self.backlog) == 0, let status = try Self.status(of: unfinished) else {
                throw RuntimeSocketError.system(step: "listen", code: errno)
            }
            identity = Identity(status)
            try Self.record(identity, in: lock)
            // Never replaces a file that another program put there meanwhile.
            guard renamex_np(unfinished, path, UInt32(RENAME_EXCL)) == 0 else {
                throw errno == EEXIST ? RuntimeSocketError.occupied(path) : .system(step: "rename", code: errno)
            }
        } catch {
            if made { unlink(unfinished) }
            if listener >= 0 { close(listener) }
            close(lock)
            throw error
        }
        self.path = path
        self.lock = lock
        self.listener = listener
    }

    /// Removes the socket file, only while it is still the one this value made. Returns the error when that file stays behind; the next
    /// start then replaces it.
    func removeFile() -> Int32? {
        var current = stat()
        guard lstat(path, &current) == 0 else { return errno == ENOENT ? nil : errno }
        guard Identity(current) == identity else { return nil }
        return unlink(path) == 0 || errno == ENOENT ? nil : errno
    }

    /// Lets another process take the path. Call it after the listener has closed.
    func releaseLock() {
        guard !released else { return }
        released = true
        close(lock)
    }

    deinit { releaseLock() }

    private static func status(of path: String) throws -> stat? {
        var status = stat()
        if lstat(path, &status) == 0 { return status }
        guard errno == ENOENT else { throw RuntimeSocketError.system(step: "lstat", code: errno) }
        return nil
    }

    private static func remove(_ path: String) throws {
        guard unlink(path) == 0 else { throw RuntimeSocketError.system(step: "removing the old socket", code: errno) }
    }

    private static func recorded(in lock: Int32) -> Identity? {
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = pread(lock, &bytes, bytes.count, 0)
        guard count > 0 else { return nil }
        return Identity(record: String(decoding: bytes[..<count], as: UTF8.self))
    }

    private static func record(_ identity: Identity, in lock: Int32) throws {
        let bytes = Array(identity.record.utf8)
        guard ftruncate(lock, 0) == 0, pwrite(lock, bytes, bytes.count, 0) == bytes.count, fsync(lock) == 0 else {
            throw RuntimeSocketError.system(step: "recording the socket", code: errno)
        }
    }
}
