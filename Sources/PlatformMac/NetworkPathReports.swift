// SPDX-License-Identifier: Apache-2.0
import ProxyKernel

/// One settled network-path report: the newest path once a burst of
/// `NetworkMonitor` updates has gone quiet (`RuntimeHost` waits it out).
/// Each update of the burst already ran the leading edge as it arrived
/// (`ProxyOrchestrator.invalidateNetworkPath`, #198); this is the refresh.
///
/// The fingerprint (`ProxyOrchestrator.admitNetworkPath`) gates only the
/// PAC refetch: it costs a fetch, and ran every ~75 s for hours with nothing
/// changed (#101). The DNS entry (decision 0082) is asked for again on every
/// settled report, material or not: a VPN client can take or give back the
/// Mac's DNS with no change to status, interfaces, gateways or IP-family
/// support. Asking for what the helper already does changes nothing.
@RuntimeActor
package enum NetworkPathReports {
    /// Proxy reconciliation is requested before a material change can suspend
    /// in `act`; the DNS entry is asked for after it. Both run for every report.
    /// Each host guards them with managed settings and readiness.
    ///
    /// `ProxyOrchestrator.settleNetworkPath` runs the leading edge again first.
    /// It does nothing for a path the updates already carried, and it keeps a
    /// caller that hands in a report with no updates before it, or one whose
    /// updates have not landed yet, from refreshing before it invalidates. Then
    /// it clears the DNS answers stored since a change, and admits the report
    /// with what the burst left owed: a burst that settles back on the path
    /// last acted on still refreshes (#198).
    package static func receive(
        _ path: NetworkPathState,
        orchestrator: ProxyOrchestrator,
        act: @RuntimeActor (NetworkPathChange) async -> Void,
        refreshDNSEntry: @RuntimeActor () async -> Void,
        reconcileSystemProxy: @RuntimeActor () async -> Void = {}
    ) async {
        // Repair a failed application or a VPN rewrite before a PAC refetch
        // can suspend the transition. Unchanged reports also retry drift.
        await reconcileSystemProxy()
        if let change = orchestrator.settleNetworkPath(path) {
            await act(change)
        }
        await refreshDNSEntry()
    }
}
