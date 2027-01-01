// SPDX-License-Identifier: Apache-2.0
import Darwin
import ProxyKernel

/// Whether something on a loopback port answers DNS.
package enum DNSLiveness {
    /// The socket is connected, so a port nothing holds is refused at once
    /// instead of waited out.
    ///
    /// It asks the forwarder's own probe domain, so failing upstreams do not count.
    package static func ask(port: Int, timeoutMilliseconds: Int32 = 2_000) -> LoopbackLiveness {
        guard (1...65_535).contains(port) else { return .notLive }
        let query = DNSWireFormat.buildQuery(domain: DNSWireFormat.forwarderProbeDomain, txID: 0xFACE)
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return .inconclusive }
        defer { close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let connected = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return .inconclusive }
        let sent = query.withUnsafeBufferPointer { buf in Darwin.send(fd, buf.baseAddress, buf.count, 0) }
        guard sent == query.count else { return errno == ECONNREFUSED ? .notLive : .inconclusive }

        var pollFD = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&pollFD, 1, timeoutMilliseconds) > 0 else { return .inconclusive }

        var buf = [UInt8](repeating: 0, count: 512)
        let n = recv(fd, &buf, buf.count, 0)
        if n < 0 { return errno == ECONNREFUSED ? .notLive : .inconclusive }
        return n >= 12 ? .live : .notLive
    }
}
