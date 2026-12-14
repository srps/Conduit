// SPDX-License-Identifier: Apache-2.0
import NIOCore

extension ChannelPipeline {
    /// Builds a handler on this pipeline's loop and adds it there. A handler added this way is never sent between
    /// loops, so it need not be `Sendable`, and the compiler then reports a `@Sendable` closure that captures it.
    package func addHandler(
        name: String? = nil,
        building makeHandler: @escaping @Sendable () -> ChannelHandler
    ) -> EventLoopFuture<Void> {
        if eventLoop.inEventLoop {
            return eventLoop.makeCompletedFuture { try self.syncOperations.addHandler(makeHandler(), name: name) }
        }
        return eventLoop.submit { try self.syncOperations.addHandler(makeHandler(), name: name) }
    }
}
