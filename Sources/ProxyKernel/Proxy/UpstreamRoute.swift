// SPDX-License-Identifier: Apache-2.0

/// Which upstreams one request has asked, so that no retry asks one again (#310). `ConnectionPool` records an upstream here as
/// it selects it. The retry loop owns the value and passes it on.
package struct UpstreamRoute: Sendable {
    /// A PAC route's proxies, in their order. `nil` when the pool chooses among the enabled upstreams.
    private let chain: [UpstreamProxy]?
    package private(set) var asked: [UpstreamProxy] = []
    /// Why the last upstream asked did not serve the request.
    package var failure: (any Error)?

    /// An empty chain leaves the choice to the pool.
    package init(chain: [UpstreamProxy] = []) { self.chain = chain.isEmpty ? nil : chain }

    package init(only upstream: UpstreamProxy?) { self.init(chain: upstream.map { [$0] } ?? []) }

    package var isFixed: Bool { chain != nil }

    package var nextInChain: UpstreamProxy? { chain?.first { !hasAsked($0) } }

    /// By address: a PAC script can name one proxy twice, under another identity each time.
    package func hasAsked(_ upstream: UpstreamProxy) -> Bool {
        asked.contains { $0.port == upstream.port && $0.host.lowercased() == upstream.host.lowercased() }
    }

    package mutating func ask(_ upstream: UpstreamProxy) { asked.append(upstream) }
}
