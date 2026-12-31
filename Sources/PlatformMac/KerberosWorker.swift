// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Darwin
import Foundation
import ProxyKernel
import Security

/// Re-exec the signed host so macOS makes the same SSO decision. Nothing is
/// listening on a path or a TCP port. Both socket pairs are full duplex, one
/// for ticket requests and one for operations that only use an existing key.
package struct SystemKerberosWorker: KerberosWorkerLaunching {
    package init() {}

    package func launch() throws -> any KerberosWorkerChannel {
        // Swift tasks can run many rotations on a thread without a run-loop
        // drain. Release the temporary Foundation and signing objects now.
        try autoreleasepool { try launchProcess() }
    }

    private func launchProcess() throws -> any KerberosWorkerChannel {
        guard let executable = Bundle.main.executableURL else { throw KerberosWorkerFailure.launch }
        let (initial, childInput) = try WorkerSocket.pair()
        let (final, childOutput) = try WorkerSocket.pair()
        let child = Process()
        child.executableURL = executable
        child.arguments = [KerberosWorkerLane.argument]
        child.standardInput = childInput
        child.standardOutput = childOutput
        child.standardError = FileHandle.nullDevice
        // Token work runs on dispatch threads without a running RunLoop.
        // Observe exits here instead of queuing an NSTaskDidTerminate
        // notification on a run loop that never drains.
        child.terminationHandler = { _ in }
        do {
            try child.run()
            try childInput.close()
            try childOutput.close()
        } catch {
            initial.interrupt()
            final.interrupt()
            throw KerberosWorkerFailure.launch
        }
        let channel = Channel(child: child, initial: initial, final: final)
        // Do not send a challenge or even a target name until both endpoints
        // have verified their peer. An update may have replaced the file on disk.
        guard Self.sameExecutable([kSecGuestAttributePid: child.processIdentifier] as CFDictionary),
              try initial.read(deadline: WorkerSocket.deadline()) == Self.ready else {
            throw KerberosWorkerFailure.identity
        }
        return channel
    }

    private static let ready = SecretBytes([UInt8(1)])

    /// Entered before app/daemon startup. A command line and a pipe alone must
    /// never give a caller a way to ask the signed app for service tokens.
    package static func run(
        arguments: [String],
        handle: @escaping @Sendable (SecretBytes, KerberosWorkerLane) throws -> SecretBytes
    ) -> Int32? {
        guard arguments.contains(KerberosWorkerLane.argument) else { return nil }
        guard arguments == [KerberosWorkerLane.argument] else { return EX_USAGE }
        let input = FileHandle.standardInput
        let output = FileHandle.standardOutput
        guard case .success(let initiator) = SecCodeCallerIdentifier.peerAuditToken(fd: input.fileDescriptor),
              case .success(let finisher) = SecCodeCallerIdentifier.peerAuditToken(fd: output.fileDescriptor),
              initiator.val.1 == geteuid(), pid_t(bitPattern: initiator.val.5) == getppid(), getppid() > 1 else {
            return EX_NOPERM
        }
        let peer = withUnsafeBytes(of: initiator) { Data($0) }
        guard peer == withUnsafeBytes(of: finisher, { Data($0) }),
              sameExecutable([kSecGuestAttributeAudit: peer] as CFDictionary) else { return EX_NOPERM }
        let initial: WorkerSocket
        let final: WorkerSocket
        do {
            initial = try WorkerSocket(input)
            final = try WorkerSocket(output)
            try initial.write(ready, deadline: WorkerSocket.deadline())
        } catch { return EX_IOERR }

        // The proof lane sees EOF even during a stalled ticket request. A
        // watchdog per lane also covers both threads stuck in GSS at once.
        DispatchQueue.global(qos: .userInitiated).async {
            defer { final.interrupt() }
            do {
                try initial.serve(on: .initiate, handle: handle)
            } catch {
                // A broken frame is terminal. Interrupt the parent request so
                // the parent reports the failure and retires this generation.
                initial.interrupt()
            }
        }
        do {
            try final.serve(on: .finish, handle: handle)
            return EX_OK
        } catch { return EX_IOERR }
    }

    private static func sameExecutable(_ attributes: CFDictionary) -> Bool {
        var peer: SecCode?
        var me: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &peer) == errSecSuccess, let peer,
              SecCodeCheckValidity(peer, [], nil) == errSecSuccess,
              SecCodeCopySelf([], &me) == errSecSuccess, let me,
              let expected = hash(me), !expected.isEmpty else { return false }
        return hash(peer) == expected
    }

    private static func hash(_ code: SecCode) -> Data? {
        var file: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopySigningInformation(file, [], &info) == errSecSuccess,
              let values = info as? [String: Any] else { return nil }
        return values[kSecCodeInfoUnique as String] as? Data
    }

    private final class Channel: KerberosWorkerChannel {
        let child: Process
        let initial: WorkerSocket
        let final: WorkerSocket

        init(child: Process, initial: WorkerSocket, final: WorkerSocket) {
            self.child = child
            self.initial = initial
            self.final = final
        }

        func exchange(_ frame: SecretBytes, on lane: KerberosWorkerLane) throws -> SecretBytes {
            let socket = lane == .initiate ? initial : final
            let deadline = WorkerSocket.deadline()
            try socket.write(frame, deadline: deadline)
            return try socket.read(deadline: deadline)
        }

        func close() {
            initial.interrupt()
            final.interrupt()
        }

        deinit { close() }
    }
}

/// Each direction has a four-byte network-order count followed by that many
/// bytes. Polling and nonblocking I/O share one monotonic deadline for the
/// complete request and reply, including short reads and interrupted syscalls.
final class WorkerSocket: Sendable {
    private let file: FileHandle
    private var fd: Int32 { file.fileDescriptor }

    init(_ file: FileHandle) throws {
        self.file = file
        // On Darwin a large send on a stream socket can still block after
        // poll reports space, even with MSG_DONTWAIT. Set O_NONBLOCK on
        // the descriptor itself before either endpoint exchanges bytes.
        let flags = fcntl(fd, F_GETFL)
        var one: Int32 = 1
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
        else { throw KerberosWorkerFailure.launch }
    }

    static func pair() throws -> (WorkerSocket, FileHandle) {
        var fds: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw KerberosWorkerFailure.launch }
        let parent = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let child = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        for fd in fds {
            guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw KerberosWorkerFailure.launch }
        }
        return (try WorkerSocket(parent), child)
    }

    static func deadline() -> DispatchTime { .now() + .seconds(15) }

    /// Shutdown wakes the other lane's I/O without closing a descriptor while
    /// another thread can still be using it. FileHandle owns the final close.
    func interrupt() { _ = shutdown(fd, SHUT_RDWR) }

    fileprivate func serve(on lane: KerberosWorkerLane, handle: (SecretBytes, KerberosWorkerLane) throws -> SecretBytes) throws {
        // Child only. Socket shutdown cannot interrupt a native call. If
        // both calls hang, give the parent its full I/O deadline to report
        // the timeout, then release the whole worker without running GSS
        // cleanup on another thread. Idle workers have no running timer.
        let watchdog = DispatchSource.makeTimerSource()
        watchdog.setEventHandler { _exit(EX_TEMPFAIL) }
        watchdog.activate()
        defer { watchdog.cancel() }
        while true {
            // The parent's open socket is the lifetime of an idle worker.
            let frame: SecretBytes
            do {
                try wait(for: Int16(POLLIN), until: nil)
                frame = try read(deadline: Self.deadline())
            } catch KerberosWorkerFailure.disconnected { return }
            watchdog.schedule(deadline: Self.deadline() + .seconds(2))
            let response = try autoreleasepool { try handle(frame, lane) }
            watchdog.schedule(deadline: .distantFuture)
            try write(response, deadline: Self.deadline())
        }
    }

    func read(deadline: DispatchTime) throws -> SecretBytes {
        var size: UInt32 = 0
        try withUnsafeMutableBytes(of: &size) { try receive($0, deadline: deadline) }
        let count = Int(UInt32(bigEndian: size))
        guard (1...KerberosWorkerLane.maximumFrameBytes).contains(count) else { throw KerberosWorkerFailure.framing }
        var body = Data(count: count)
        defer { body.resetBytes(in: 0..<count) }
        try body.withUnsafeMutableBytes { try receive($0, deadline: deadline) }
        return SecretBytes(body)
    }

    func write(_ body: SecretBytes, deadline: DispatchTime) throws {
        guard (1...KerberosWorkerLane.maximumFrameBytes).contains(body.count) else { throw KerberosWorkerFailure.framing }
        try withUnsafeBytes(of: UInt32(body.count).bigEndian) { try sendAll($0, deadline: deadline) }
        try body.withUnsafeBytes { try sendAll(UnsafeRawBufferPointer($0), deadline: deadline) }
    }

    private func receive(_ buffer: UnsafeMutableRawBufferPointer, deadline: DispatchTime) throws {
        var offset = 0
        while offset < buffer.count {
            try wait(for: Int16(POLLIN), until: deadline)
            let n = recv(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, MSG_DONTWAIT)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw KerberosWorkerFailure.disconnected }
            offset += n
        }
    }

    private func sendAll(_ buffer: UnsafeRawBufferPointer, deadline: DispatchTime) throws {
        var offset = 0
        while offset < buffer.count {
            try wait(for: Int16(POLLOUT), until: deadline)
            let n = send(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, MSG_DONTWAIT)
            if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard n > 0 else { throw KerberosWorkerFailure.disconnected }
            offset += n
        }
    }

    private func wait(for events: Int16, until deadline: DispatchTime?) throws {
        var item = pollfd(fd: fd, events: events, revents: 0)
        while true {
            var timeout: Int32 = -1
            if let deadline {
                let now = DispatchTime.now().uptimeNanoseconds
                guard deadline.uptimeNanoseconds > now else { throw KerberosWorkerFailure.timeout }
                timeout = Int32(clamping: (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
            }
            let count = poll(&item, 1, timeout)
            if count < 0 && errno == EINTR { continue }
            if count == 0 { throw KerberosWorkerFailure.timeout }
            guard count > 0, item.revents & events != 0 else { throw KerberosWorkerFailure.disconnected }
            return
        }
    }
}
