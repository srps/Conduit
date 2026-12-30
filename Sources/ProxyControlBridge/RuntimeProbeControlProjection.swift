// SPDX-License-Identifier: Apache-2.0
import ProxyKernel
import ConduitShared

/// Maps one upstream probe onto the `test-upstream` result (decision 0029), under the same display policy as the snapshot and the rows.
package enum RuntimeProbeControlProjection {
    package static func upstreamProbe(_ result: ProbeResult) throws -> ControlUpstreamProbe {
        var notices = ControlDisplayNoticeSink(owner: .upstreamProbe)
        let name = notices.text(result.proxy.name, .probeName)
        let endpoint = notices.text(result.proxy.endpoint, .probeEndpoint)
        return ControlUpstreamProbe(
            upstreamID: ControlUpstreamID(rawValue: result.proxy.id),
            name: name,
            endpoint: endpoint,
            reachable: result.reachable,
            latencyMilliseconds: try ControlCount(result.latencyMS),
            displayNotices: notices.canonicalNotices
        )
    }
}
