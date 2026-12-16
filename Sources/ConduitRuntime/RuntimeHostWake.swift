// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import PlatformMac

/// The repairs a system wake asks for: the trusted-network hold (decision 0061), the system proxy reconcile (guarded by its switch
/// and a running proxy), the kernel's wake path (PAC refresh and connectivity probe), and the system DNS reconcile (guarded by its
/// switch and a running forwarder).
enum SystemWakeRepair {
    case networkTrust
    case systemProxy
    case kernel
    case systemDNS
}

/// One coalescer per repair, so a burst of wakes is bounded before any task is created: each repair has at most one tracked delivery
/// running and one pass pending, whatever arrives meanwhile. The three stay independent, so a DNS repair never waits behind a held PAC
/// fetch or probe on the kernel's path.
struct SystemWakeDeliveries: Sendable {
    let networkTrust = CoalescedObserverDelivery()
    /// A wake whose trusted-network hold is not placed yet. Its own pass places it at once, never behind a kernel pass still
    /// awaiting a PAC fetch; the kernel pass places it if it runs first, before its transports reset.
    let networkTrustOwed = NIOLockedValueBox(false)
    let systemProxy = CoalescedObserverDelivery()
    let kernel = CoalescedObserverDelivery()
    let systemDNS = CoalescedObserverDelivery()
}

/// System wake. The host observes wake from open until the quit: a module Stop, even one that leaves every module down, keeps
/// observing, and only the quit's fence stops it (`admitQuit`). The app names the workspace adapter; the daemon names the inert one. A
/// wake adds no event of its own beyond the observers' `vpn.reconcile_requested` and `dns.network_reading_requested`, and the
/// orchestrator's `dns.network_trust_withheld`, and schedules no retry; each repair it asks for keeps its own guard.
extension RuntimeHost {
    /// Called once, from `init`. The callback runs on the source's thread. It first asks the VPN monitor for a reading, which it
    /// ignores while stopped, then hands each repair to its coalescer, which hops onto the owner through `deliveries`, in order
    /// with the other observers. The trusted-network pass asks the pushed-resolver observer for its reading.
    func startWakeObserver() {
        systemWakeObserver.start(onWake: { [weak self, deliveries, wakeDeliveries, vpnStatusMonitor] in
            vpnStatusMonitor.requestReconcile(.systemWake)
            wakeDeliveries.networkTrustOwed.withLockedValue { $0 = true }
            wakeDeliveries.networkTrust.deliver(using: deliveries) { await self?.repairAfterWake(.networkTrust) }
            wakeDeliveries.systemProxy.deliver(using: deliveries) { await self?.repairAfterWake(.systemProxy) }
            wakeDeliveries.kernel.deliver(using: deliveries) { await self?.repairAfterWake(.kernel) }
            wakeDeliveries.systemDNS.deliver(using: deliveries) { await self?.repairAfterWake(.systemDNS) }
        })
    }

    /// Called once, in the quit's admission turn, so no wake is heard after the latch.
    func stopWakeObserver() {
        systemWakeObserver.stop()
    }

    /// One coalesced pass of `repair`. A pass that runs after the quit's admission, running or pending when it was admitted, does nothing.
    /// The host always holds an adopted configuration (it is never built from a failed load), so no unavailable-configuration guard is
    /// needed here.
    func repairAfterWake(_ repair: SystemWakeRepair) async {
        guard quit == nil, !workflow.isTerminal else { return }
        switch repair {
        case .systemProxy: await reconcileSystemProxyIfRunning()
        case .networkTrust:
            withholdNetworkTrustOwedByWake()
        case .kernel:
            withholdNetworkTrustOwedByWake()
            await orchestrator.handleSystemWake()
        case .systemDNS: await reconcileSystemDNSIfRunning()
        }
    }

    /// Places the hold a wake owes, once: in the turn before the kernel's transports reset opens decision 0058 item 12's
    /// window, or earlier.
    private func withholdNetworkTrustOwedByWake() {
        let owed = wakeDeliveries.networkTrustOwed.withLockedValue { owed -> Bool in
            defer { owed = false }
            return owed
        }
        if owed { withholdNetworkTrust(.systemWake) }
    }
}
