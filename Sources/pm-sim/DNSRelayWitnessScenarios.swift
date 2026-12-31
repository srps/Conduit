// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import ProxyKernel

enum DNSRelayWitnessScenarios {
    private struct Failure: Error, CustomStringConvertible { let description: String }

    static func run() throws -> ScenarioResult {
        let started = Date()
        let relay = DNSFailoverRelay(listenPort: 0, maximumTCPSessions: 8)
        defer { relay.stop() }

        let closed = try boundSocket()
        let targetPort = try port(of: closed)
        close(closed)
        let failures = relay.start(targetPort: targetPort)
        guard failures.isEmpty else { throw Failure(description: failures.joined(separator: "; ")) }

        let refusedStarted = Date()
        let refused = try relay.status(boundMilliseconds: 30_000)
        let refusedSeconds = Date().timeIntervalSince(refusedStarted)

        let holder = try boundSocket(port: targetPort)
        defer { close(holder) }
        let silent = try relay.status()
        discardQueuedQueries(holder)
        try boundReceive(holder, seconds: 5)

        let replier = Thread {
            var buffer = [UInt8](repeating: 0, count: 512)
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(holder, &buffer, buffer.count, 0, $0, &length) }
            }
            guard received > 0 else { return }
            buffer[2] |= 0x80
            withUnsafePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = sendto(holder, buffer, received, 0, $0, length) }
            }
        }
        replier.start()
        let answered = try relay.status(boundMilliseconds: 30_000)

        relay.stop()
        let stopped = try relay.status()

        return ScenarioResult(
            name: "dns-relay-witness", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0,
            clientsClosedEarly: 0, totalBytes: 0, durationSeconds: Date().timeIntervalSince(started),
            aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0, earliestClose: nil, latestClose: nil,
            assertions: [
                .init("a target nobody listens on is refused", refused == .relaying(targetPort: targetPort, target: .refused)),
                .init("the refusal is the kernel's answer, not the end of a 30 s bound", refusedSeconds < 10),
                .init("a port held by something that never replies is silent",
                      silent == .relaying(targetPort: targetPort, target: .silent)),
                .init("a target that replies is answered", answered == .relaying(targetPort: targetPort, target: .answered)),
                .init("a stopped relay is not running", stopped == .notRunning),
            ],
            notes: ["target=\(targetPort) refused_after_ms=\(Int(refusedSeconds * 1000)) silent_bound_ms=\(DNSFailoverRelay.statusBoundMilliseconds)"]
        )
    }

    private static func boundSocket(port: Int = 0) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw Failure(description: "socket: \(String(cString: strerror(errno)))") }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw Failure(description: "bind 127.0.0.1:\(port): \(message)")
        }
        return fd
    }

    private static func discardQueuedQueries(_ fd: Int32) {
        var buffer = [UInt8](repeating: 0, count: 512)
        while recv(fd, &buffer, buffer.count, MSG_DONTWAIT) >= 0 {}
    }

    private static func boundReceive(_ fd: Int32, seconds: Int) throws {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size)) == 0 else {
            throw Failure(description: "SO_RCVTIMEO: \(String(cString: strerror(errno)))")
        }
    }

    private static func port(of fd: Int32) throws -> Int {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let rc = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard rc == 0 else { throw Failure(description: "getsockname: \(String(cString: strerror(errno)))") }
        return Int(UInt16(bigEndian: address.sin_port))
    }
}
