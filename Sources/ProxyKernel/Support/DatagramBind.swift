// SPDX-License-Identifier: Apache-2.0
import NIOCore
import NIOPosix

extension DatagramBootstrap {
    /// Binds like `bind(host:port:)`, and closes the channel when the bind fails. The future-returning `bind` leaves a channel whose
    /// bind failed registered with its event loop, so its socket and its pipeline's handlers, and everything they hold, outlive the
    /// failure.
    package func bindClosingOnFailure(host: String, port: Int) async throws -> Channel {
        try await bind(host: host, port: port) { channel in channel.eventLoop.makeSucceededFuture(channel) }
    }
}
