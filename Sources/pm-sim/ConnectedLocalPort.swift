// SPDX-License-Identifier: Apache-2.0
import Darwin
import NIOCore

extension Channel {
    /// The local port of a connected socket, read from the system now. `localAddress` is what NIO cached when the
    /// connect began, and on macOS 27.3 that port is still 0.
    func connectedLocalPort() async throws -> Int {
        try await eventLoop.submit {
            var address = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let status = try self.pipeline.syncOperations.withUnsafeTransportIfAvailable(of: NIOBSDSocket.Handle.self) { socket in
                withUnsafeMutablePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(socket, $0, &length) }
                }
            }
            guard status == 0, address.sin_family == sa_family_t(AF_INET), address.sin_port != 0 else {
                throw IOError(errnoCode: errno, reason: "getsockname gave no IPv4 port")
            }
            return Int(UInt16(bigEndian: address.sin_port))
        }.get()
    }
}
