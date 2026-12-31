// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation

/// A small file the helper trusts: it and its directory belong to root, and nobody else can write to either.
package enum RootOwnedFile {
    package enum Read: Equatable, Sendable {
        /// No directory, or a sound one with no file.
        case absent
        case contents(Data)
        case untrusted(reason: String)
    }

    package struct WriteFailure: LocalizedError, Equatable, Sendable {
        package let reason: String
        package var errorDescription: String? { reason }
    }

    /// Reads without following links. A directory someone else can write to is where the file could have been deleted
    /// from, so it is `untrusted` even with no file in it.
    package static func read(_ path: String, maximumBytes: Int, requiredOwner: uid_t = 0) -> Read {
        let directory = (path as NSString).deletingLastPathComponent
        switch inspectDirectory(directory, requiredOwner: requiredOwner) {
        case .success(true): break
        case .success(false): return .absent
        case .failure(let failure): return .untrusted(reason: failure.reason)
        }

        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 {
            let code = errno
            if code == ENOENT { return .absent }
            if code == ELOOP { return .untrusted(reason: "\(path) is a symbolic link") }
            return .untrusted(reason: "cannot open \(path): \(text(code))")
        }
        defer { close(fd) }
        // Checked on the descriptor, not the path: what was vetted is what is read.
        var fileStat = stat()
        guard fstat(fd, &fileStat) == 0 else {
            return .untrusted(reason: "cannot inspect \(path): \(text(errno))")
        }
        if let problem = ownershipProblem(fileStat, requiredOwner: requiredOwner, expectDirectory: false) {
            return .untrusted(reason: "\(path) \(problem)")
        }
        guard fileStat.st_size <= maximumBytes else {
            return .untrusted(reason: "\(path) is \(fileStat.st_size) bytes, over \(maximumBytes)")
        }
        var bytes = [UInt8](repeating: 0, count: maximumBytes + 1)
        var total = 0
        while total < bytes.count {
            let n = bytes.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + total, $0.count - total) }
            if n < 0 {
                if errno == EINTR { continue }
                return .untrusted(reason: "cannot read \(path): \(text(errno))")
            }
            if n == 0 { break }
            total += n
        }
        guard total <= maximumBytes else {
            return .untrusted(reason: "\(path) grew past \(maximumBytes) bytes while being read")
        }
        return .contents(Data(bytes[0..<total]))
    }

    /// Replaces the file in one step, readable by its owner only, and makes its directory when there is none. A crash
    /// or a power cut leaves the old file or the new one.
    package static func write(_ contents: Data, to path: String, requiredOwner: uid_t = 0) throws(WriteFailure) {
        let directory = (path as NSString).deletingLastPathComponent
        if try inspectDirectory(directory, requiredOwner: requiredOwner).get() == false {
            guard mkdir(directory, 0o755) == 0 else { throw WriteFailure(reason: "cannot make \(directory): \(text(errno))") }
        }
        let temporary = "\(directory)/.\((path as NSString).lastPathComponent).new"
        // Left by a crash between its creation and the rename. Only the owner can have put it here.
        if unlink(temporary) != 0, errno != ENOENT { throw WriteFailure(reason: "cannot replace \(temporary): \(text(errno))") }
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw WriteFailure(reason: "cannot create \(temporary): \(text(errno))") }
        var failure: WriteFailure?
        contents.withUnsafeBytes { bytes in
            var written = 0
            while written < bytes.count, failure == nil {
                let n = Darwin.write(fd, bytes.baseAddress! + written, bytes.count - written)
                if n > 0 { written += n } else if n == 0 || errno != EINTR {
                    failure = WriteFailure(reason: "cannot write \(temporary): \(text(errno))")
                }
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = WriteFailure(reason: "cannot sync \(temporary): \(text(errno))") }
        close(fd)
        if failure == nil, rename(temporary, path) != 0 { failure = WriteFailure(reason: "cannot rename to \(path): \(text(errno))") }
        if let failure {
            unlink(temporary)
            throw failure
        }
    }

    /// An absent file is removed already.
    package static func remove(_ path: String) throws(WriteFailure) {
        guard unlink(path) == 0 || errno == ENOENT else { throw WriteFailure(reason: "cannot remove \(path): \(text(errno))") }
    }

    /// Whether the directory is there; a failure when it is there and cannot be trusted.
    private static func inspectDirectory(_ directory: String, requiredOwner: uid_t) -> Result<Bool, WriteFailure> {
        var info = stat()
        if lstat(directory, &info) != 0 {
            let code = errno
            return code == ENOENT ? .success(false) : .failure(WriteFailure(reason: "cannot inspect \(directory): \(text(code))"))
        }
        if let problem = ownershipProblem(info, requiredOwner: requiredOwner, expectDirectory: true) {
            return .failure(WriteFailure(reason: "\(directory) \(problem)"))
        }
        return .success(true)
    }

    private static func ownershipProblem(_ info: stat, requiredOwner: uid_t, expectDirectory: Bool) -> String? {
        let type = info.st_mode & S_IFMT
        if expectDirectory, type != S_IFDIR { return "is not a directory" }
        if !expectDirectory, type != S_IFREG { return "is not a regular file" }
        if info.st_uid != requiredOwner { return "is owned by uid \(info.st_uid), not \(requiredOwner)" }
        if info.st_mode & (S_IWGRP | S_IWOTH) != 0 {
            return "is writable by group or others (mode \(String(info.st_mode & 0o7777, radix: 8)))"
        }
        return nil
    }

    private static func text(_ code: Int32) -> String { String(cString: strerror(code)) }
}
