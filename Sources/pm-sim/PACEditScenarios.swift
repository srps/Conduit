// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import ProxyKernel
import ProxyPAC

/// `pm-sim pac-late-answers` (#452): a PAC fetch or evaluation that ends late, after the URL was edited, its answer expired or
/// another request came in. Each case holds the work at a gate, makes the change, and lets it end. Time is a fake clock.
enum PACEditScenarios {
    private struct Unreachable: Error {}

    /// The script fetched from a URL is that URL. Its answer is `answers[url]`, read when the evaluation is let go.
    private final class GatedPAC: PacEvaluator, Sendable {
        struct State {
            var fetched: [String] = []
            var unreachable: Set<String> = []
            var holdsFetch = false
            var heldFetch: CheckedContinuation<Void, Never>?
            var answers: [String: [String]] = [:]
            var evaluations = 0
            var holdsEvaluation = false
            var evaluationFails = false
        }
        private struct Script: PacScriptEvaluating {
            let pac: GatedPAC
            let url: String
            func resolveProxyChain(for _: URL) throws -> [String] {
                let holds = pac.state.withLockedValue { state in
                    state.evaluations += 1
                    return state.holdsEvaluation
                }
                if holds, pac.release.wait(timeout: .now() + 4) != .success {
                    throw ScenarioExecutionError(message: "the PAC evaluation was never released")
                }
                return try pac.state.withLockedValue { state in
                    if state.evaluationFails { throw PACResolverError.evaluationFailed("dnsResolve failed") }
                    return state.answers[url] ?? []
                }
            }
        }

        let state = NIOLockedValueBox(State())
        let release = DispatchSemaphore(value: 0)

        func fetchPAC(from url: String) async throws -> String {
            let holds = state.withLockedValue { state in
                state.fetched.append(url)
                defer { state.holdsFetch = false }
                return state.holdsFetch
            }
            if holds { await withCheckedContinuation { gate in state.withLockedValue { $0.heldFetch = gate } } }
            if state.withLockedValue({ $0.unreachable.contains(url) }) { throw Unreachable() }
            return url
        }
        func releaseFetch() {
            state.withLockedValue { state in defer { state.heldFetch = nil }; return state.heldFetch }?.resume()
        }
        func makeEvaluator(pacScript: String) throws -> any PacScriptEvaluating { Script(pac: self, url: pacScript) }
        func routeChain(for entries: [String]) -> PACChain { CFPACEvaluator().routeChain(for: entries) }
    }

    /// One engine with everything a case needs to move.
    private final class Fixture: Sendable {
        static let old = "https://pac.example.test/old.pac", new = "https://pac.example.test/new.pac"
        private static let url = "https://site.example.test/", host = "site.example.test"

        let pac = GatedPAC()
        let hosts = PACProxyHosts()
        let events = RuntimeEventLog(capacity: 64)
        let config: NIOLockedValueBox<ProxyConfig>
        let engine: PACRoutingEngine
        private let clock: NIOLockedValueBox<Date>
        private let onClockRead: NIOLockedValueBox<(@Sendable () -> Void)?>

        init() {
            var initial = GenericDefaults.shared.makeConfig()
            initial.pacRoutingEnabled = true
            initial.pacURL = Self.old
            let config = NIOLockedValueBox(initial), events = self.events
            let clock = NIOLockedValueBox(Date(timeIntervalSinceReferenceDate: 800_000_000))
            let onClockRead = NIOLockedValueBox<(@Sendable () -> Void)?>(nil)
            self.config = config
            self.clock = clock
            self.onClockRead = onClockRead
            engine = PACRoutingEngine(
                configProvider: { config.withLockedValue { $0 } }, resolver: pac, refreshInterval: 3_600,
                eventSink: { events.append($0) }, proxyHosts: hosts,
                now: {
                    onClockRead.withLockedValue { $0 }?()
                    return clock.withLockedValue { $0 }
                }
            )
            pac.state.withLockedValue { $0.answers = [Self.old: ["PROXY old.example:8080"], Self.new: ["PROXY new.example:8080"]] }
        }

        func advance(_ seconds: TimeInterval) { clock.withLockedValue { $0 += seconds } }
        func edit() { config.withLockedValue { $0.pacURL = Self.new } }
        func count(_ event: String) -> Int { events.events.count { $0.event == event } }
        func request() -> EventLoopFuture<PACDecision> {
            engine.decisionFuture(for: Self.url, host: Self.host, on: MultiThreadedEventLoopGroup.singleton.next())
        }

        /// Asks for the same site during each of the next `count` clock reads, which is where another thread could come in.
        func requestDuringClockReads(_ count: Int) {
            let left = NIOLockedValueBox(count), asking = NIOLockedValueBox(false)
            onClockRead.withLockedValue { hook in
                hook = { [weak self] in
                    let asks = asking.withLockedValue { asking in
                        guard !asking, left.withLockedValue({ $0 > 0 }) else { return false }
                        asking = true
                        left.withLockedValue { $0 -= 1 }
                        return true
                    }
                    guard asks else { return }
                    _ = self?.request()
                    asking.withLockedValue { $0 = false }
                }
            }
        }

        func wait(_ what: String, until holds: @Sendable () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !holds(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(1)) }
            guard holds() else { throw ScenarioExecutionError(message: "never happened: \(what)") }
        }
        func idle() async throws { try await wait("the evaluation ended") { engine.pendingEvaluationCount() == 0 } }
        func evaluationStarted(_ count: Int) async throws {
            try await wait("evaluation \(count) started") { pac.state.withLockedValue { $0.evaluations } == count }
        }
    }

    static func lateAnswers(verbose _: Bool) async throws -> ScenarioResult {
        let started = Date()
        var assertions: [ScenarioAssertion] = []
        func check(_ label: String, _ holds: Bool) { assertions.append(.init(label, holds)) }

        do {
            let it = Fixture()
            it.pac.state.withLockedValue { $0.holdsFetch = true; $0.unreachable = [Fixture.old] }
            let first = Task { try await it.engine.refresh(force: true) }
            try await it.wait("the old URL's fetch started") { it.pac.state.withLockedValue { $0.heldFetch != nil } }
            it.edit()
            let second = Task { try await it.engine.refresh(force: true) }
            try await it.wait("both callers wait") { it.engine.refreshWaiterCount() == 2 }
            it.pac.releaseFetch()
            let outcomes = [await first.result, await second.result]
            check("the old URL fails after an edit: the new URL is fetched", it.pac.state.withLockedValue { $0.fetched } == [Fixture.old, Fixture.new])
            check("and both callers get its outcome", outcomes.allSatisfy { if case .success = $0 { true } else { false } })
            let decision = try await it.request().get()
            check("and requests route by it", decision.routes == [.proxy(host: "new.example", port: 8080)])
            check("and it starts without the old URL's backoff", it.engine.backoffRemaining() == nil)
        }
        do {
            let it = Fixture()
            try await it.engine.refresh(force: true)
            it.pac.state.withLockedValue { $0.holdsEvaluation = true }
            let request = it.request()
            try await it.evaluationStarted(1)
            it.edit()
            it.pac.release.signal()
            let decision = try await request.get()
            check("an answer from the PAC before an edit routes no request", decision == .noUsableAnswer(.superseded, rejected: []))
        }
        do {
            let it = Fixture()
            try await it.engine.refresh(force: true)
            _ = try await it.request().get()
            it.advance(PACRoutingEngine.routeCacheTTL - 1)
            it.pac.state.withLockedValue { $0.holdsEvaluation = true; $0.answers[Fixture.old] = ["PROXY moved.example:8080"] }
            let stale = try await it.request().get()
            try await it.evaluationStarted(2)
            it.advance(2)
            let joined = it.request()
            it.pac.release.signal()
            let decision = try await joined.get()
            check("a stale answer is served while it is checked", stale.routes == [.proxy(host: "old.example", port: 8080)])
            check("a request that joins the check gets its answer", decision.routes == [.proxy(host: "moved.example", port: 8080)])
            check("and that proxy's name is known at once", it.hosts.current(for: it.config.withLockedValue { $0 }).contains("moved.example"))
        }
        do {
            let it = Fixture()
            try await it.engine.refresh(force: true)
            _ = try await it.request().get()
            it.advance(2 * PACRoutingEngine.routeRevalidationAge)
            it.pac.state.withLockedValue { $0.answers[Fixture.old] = [] }
            _ = try await it.request().get()
            try await it.idle()
            let decision = try await it.request().get()
            check("a check that names no route replaces the old answer", decision == .noUsableAnswer(.empty, rejected: []))
            check("and is not reported as a failed check", it.count("pac.revalidation_failed") == 0 && it.count("pac.no_usable_route") == 1)
        }
        do {
            let it = Fixture()
            try await it.engine.refresh(force: true)
            _ = try await it.request().get()
            it.advance(2 * PACRoutingEngine.routeRevalidationAge)
            it.pac.state.withLockedValue { $0.holdsEvaluation = true; $0.evaluationFails = true }
            _ = try await it.request().get()
            try await it.evaluationStarted(2)
            it.pac.state.withLockedValue { $0.holdsEvaluation = false }
            it.requestDuringClockReads(3)
            it.pac.release.signal()
            try await it.wait("the failed check is reported") { it.count("pac.revalidation_failed") == 1 }
            try await it.idle()
            let evaluations = it.pac.state.withLockedValue { $0.evaluations }
            check("a failed check is not repeated by a request that comes in as it ends (\(evaluations) evaluations)", evaluations == 2)
        }

        return ScenarioResult(
            name: "pac-late-answers", clientCount: 0, clientsOpened: 0, clientsWithFirstByte: 0, clientsClosedEarly: 0, totalBytes: 0,
            durationSeconds: Date().timeIntervalSince(started), aggregateMBps: 0, minBytes: 0, maxBytes: 0, medianBytes: 0,
            assertions: assertions, notes: []
        )
    }
}
