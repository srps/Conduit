// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOPosix
import XCTest
@testable import ProxyKernel
@testable import ProxyPAC

final class PACRoutingEngineTests: XCTestCase {
    func testShouldBypassWhenPACReturnsDirect() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let script = """
        function FindProxyForURL(url, host) {
            if (host === "login.microsoftonline.com") { return "DIRECT"; }
            return "PROXY corp.example.com:8080";
        }
        """

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: CFPACEvaluator(),
            refreshInterval: 300,
            pacLoader: { _ in script }
        )

        try await engine.refresh(force: true)

        XCTAssertTrue(
            engine.shouldBypass(
                url: "https://login.microsoftonline.com/common/oauth2/v2.0/authorize",
                host: "login.microsoftonline.com"
            )
        )
        XCTAssertFalse(
            engine.shouldBypass(
                url: "https://github.com/",
                host: "github.com"
            )
        )
    }

    func testRouteUsesFirstPACEntryInChain() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let script = """
        function FindProxyForURL(url, host) {
            return "PROXY first.proxy.example.com:8080; DIRECT";
        }
        """

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: CFPACEvaluator(),
            refreshInterval: 300,
            pacLoader: { _ in script }
        )

        try await engine.refresh(force: true)

        XCTAssertEqual(
            engine.route(for: "https://sourcecode.corp.example.test/", host: "sourcecode.corp.example.test"),
            .proxy(host: "first.proxy.example.com", port: 8080)
        )
        XCTAssertFalse(
            engine.shouldBypass(url: "https://sourcecode.corp.example.test/", host: "sourcecode.corp.example.test")
        )
    }

    func testEvaluatedProxyHostsAreRecordedForTheForwarder() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let script = """
        function FindProxyForURL(url, host) {
            return "PROXY First.Proxy.example.com:8080; PROXY second.proxy.example.com:3128; DIRECT";
        }
        """
        let hosts = PACProxyHosts()
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: CFPACEvaluator(), refreshInterval: 300, pacLoader: { _ in script }, proxyHosts: hosts
        )

        try await engine.refresh(force: true)
        XCTAssertEqual(hosts.current, [], "nothing is recorded before an answer")
        _ = engine.route(for: "https://www.example.org/", host: "www.example.org")

        XCTAssertEqual(hosts.current, ["second.proxy.example.com", "first.proxy.example.com"], "the first choice is recorded last")
    }

    func testAnEvaluationHeldAcrossDisableNeverMakesItsProxyATunnelName() async throws {
        var initial = ProxyConfig.testFixture()
        initial.pacURL = "http://example.com/proxy.pac"
        initial.pacRoutingEnabled = true
        initial.upstreams = [UpstreamProxy(name: "a", host: "configured.proxy.example.com", port: 3128, priority: 0)]
        let config = NIOLockedValueBox(initial)
        let gate = GatedPacScriptEvaluator()
        let hosts = PACProxyHosts()
        let engine = PACRoutingEngine(
            configProvider: { config.withLockedValue { $0 } },
            resolver: StaticPacEvaluator(scriptEvaluator: gate), refreshInterval: 300, proxyHosts: hosts
        )
        try await engine.refresh(force: true)
        func names() -> ProxyHostNames {
            let current = config.withLockedValue { $0 }
            return ProxyHostNames(config: current, pacHosts: hosts.current(for: current))
        }

        let held = engine.decisionFuture(for: "https://a.example.org/", host: "a.example.org", on: MultiThreadedEventLoopGroup.singleton.next())
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        config.withLockedValue { $0.pacRoutingEnabled = false }
        XCTAssertFalse(names().contains("old.proxy.example.com"))
        gate.release.signal()
        _ = try await held.get()

        XCTAssertEqual(hosts.current, [], "the answer finished after PAC was turned off and is not recorded")
        XCTAssertFalse(names().contains("old.proxy.example.com"), "the former PAC proxy resolves as a public name")
        XCTAssertTrue(names().contains("configured.proxy.example.com"), "a configured upstream stays a tunnel name")
    }

    /// The script loaded from the old URL is still there until the next lookup, but the configuration no longer names it (#452).
    func testAnEvaluationHeldAcrossAURLEditRoutesNoRequest() async throws {
        var initial = ProxyConfig.testFixture()
        initial.pacURL = "http://example.com/old.pac"
        initial.pacRoutingEnabled = true
        let config = NIOLockedValueBox(initial)
        let gate = GatedPacScriptEvaluator()
        let engine = PACRoutingEngine(
            configProvider: { config.withLockedValue { $0 } },
            resolver: StaticPacEvaluator(scriptEvaluator: gate), refreshInterval: 300
        )
        try await engine.refresh(force: true)

        let held = engine.decisionFuture(for: "https://a.example.org/", host: "a.example.org", on: MultiThreadedEventLoopGroup.singleton.next())
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        config.withLockedValue { $0.pacURL = "http://example.com/new.pac" }
        gate.release.signal()

        let decision = try await held.get()
        XCTAssertEqual(decision, .noUsableAnswer(.superseded, rejected: []))
    }

    func testAnAnswerStartedBeforeTheSetWasEmptiedIsNotRecorded() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let gate = GatedPacScriptEvaluator()
        let hosts = PACProxyHosts()
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: StaticPacEvaluator(scriptEvaluator: gate), refreshInterval: 300, proxyHosts: hosts
        )
        try await engine.refresh(force: true)
        let held = engine.decisionFuture(for: "https://a.example.org/", host: "a.example.org", on: MultiThreadedEventLoopGroup.singleton.next())
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        hosts.clear()
        gate.release.signal()
        let decision = try await held.get()
        XCTAssertEqual(decision.routes, [.proxy(host: "old.proxy.example.com", port: 8080)], "the request still gets its answer")
        XCTAssertEqual(hosts.current, [])
    }

    func testRecordedHostsBelongToThePACTheyCameFrom() async throws {
        var initial = ProxyConfig.testFixture()
        initial.pacURL = "http://example.com/proxy.pac"
        initial.pacRoutingEnabled = true
        let config = NIOLockedValueBox(initial)
        let script = NIOLockedValueBox(#"function FindProxyForURL(url, host) { return "PROXY old.proxy.example.com:8080"; }"#)
        let hosts = PACProxyHosts()
        let engine = PACRoutingEngine(
            configProvider: { config.withLockedValue { $0 } }, resolver: CFPACEvaluator(), refreshInterval: 300,
            pacLoader: { _ in script.withLockedValue { $0 } }, proxyHosts: hosts
        )
        try await engine.refresh(force: true)
        _ = engine.route(for: "https://a.example.org/", host: "a.example.org")
        XCTAssertEqual(hosts.current, ["old.proxy.example.com"])

        script.withLockedValue { $0 = #"function FindProxyForURL(url, host) { return "PROXY new.proxy.example.com:8080"; }"# }
        try await engine.refresh(force: true)
        XCTAssertEqual(hosts.current, [], "a replaced script empties the set")
        _ = engine.route(for: "https://a.example.org/", host: "a.example.org")
        XCTAssertEqual(hosts.current, ["new.proxy.example.com"])

        config.withLockedValue { $0.pacURL = "http://example.com/other.pac" }
        XCTAssertEqual(hosts.current(for: config.withLockedValue { $0 }), [], "a changed URL empties it before the engine notices")
    }

    func testADroppedScriptTakesItsProxyHostsWithItWhenTheRefetchFails() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let fails = NIOLockedValueBox(false)
        let hosts = PACProxyHosts()
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: CFPACEvaluator(), refreshInterval: 300,
            pacLoader: { _ in
                if fails.withLockedValue({ $0 }) { throw URLError(.notConnectedToInternet) }
                return #"function FindProxyForURL(url, host) { return "PROXY old.proxy.example.com:8080"; }"#
            },
            proxyHosts: hosts
        )
        try await engine.refresh(force: true)
        _ = engine.route(for: "https://a.example.org/", host: "a.example.org")
        XCTAssertEqual(hosts.current, ["old.proxy.example.com"])

        fails.withLockedValue { $0 = true }
        engine.invalidateRoutes(reason: .vpnConnected)
        XCTAssertEqual(hosts.current, [], "the script that named it is gone")
        do {
            try await engine.refresh(force: true)
            XCTFail("the refetch was meant to fail")
        } catch {}
        XCTAssertEqual(hosts.current(for: config), [], "a failed refetch leaves the dropped PAC's proxy a public name")
    }

    func testAnAnswerFromTheScriptInstalledDuringTheLookupIsRecorded() throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let script = NIOLockedValueBox(#"function FindProxyForURL(url, host) { return "PROXY old.proxy.example.com:8080"; }"#)
        let hosts = PACProxyHosts()
        let replaceOnNextRead = NIOLockedValueBox(false)
        let engineBox = NIOLockedValueBox<PACRoutingEngine?>(nil)
        @Sendable func refreshed(_ engine: PACRoutingEngine) {
            let done = DispatchSemaphore(value: 0)
            Task {
                try? await engine.refresh(force: true)
                done.signal()
            }
            done.wait()
        }
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: CFPACEvaluator(), refreshInterval: 300,
            pacLoader: { _ in script.withLockedValue { $0 } }, proxyHosts: hosts,
            now: {
                // The lookup's first clock read comes before it reads the cache: the new script lands right there.
                let replace = Thread.isMainThread && replaceOnNextRead.withLockedValue { flag in
                    defer { flag = false }
                    return flag
                }
                if replace, let engine = engineBox.withLockedValue({ $0 }) { refreshed(engine) }
                return Date()
            }
        )
        engineBox.withLockedValue { $0 = engine }
        refreshed(engine)
        _ = engine.route(for: "https://a.example.org/", host: "a.example.org")
        XCTAssertEqual(hosts.current, ["old.proxy.example.com"])

        script.withLockedValue { $0 = #"function FindProxyForURL(url, host) { return "PROXY new.proxy.example.com:8080"; }"# }
        replaceOnNextRead.withLockedValue { $0 = true }
        XCTAssertEqual(
            engine.route(for: "https://b.example.org/", host: "b.example.org"), .proxy(host: "new.proxy.example.com", port: 8080)
        )
        XCTAssertFalse(replaceOnNextRead.withLockedValue { $0 }, "the script was replaced during the lookup")
        XCTAssertEqual(hosts.current, ["new.proxy.example.com"], "the new script's proxy is a tunnel name at once")
        engineBox.withLockedValue { $0 = nil }
    }

    func testACachedAnswerRecordsItsProxyHostAgainAfterEviction() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let script = """
        function FindProxyForURL(url, host) {
            if (host == "kept.example.org") return "PROXY kept.proxy.example.com:8080";
            return "PROXY via-" + host + ":8080";
        }
        """
        let hosts = PACProxyHosts()
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: CFPACEvaluator(), refreshInterval: 300, pacLoader: { _ in script },
            eventSink: { event in events.withLockedValue { $0.append(event) } }, proxyHosts: hosts
        )
        try await engine.refresh(force: true)

        _ = engine.route(for: "https://kept.example.org/", host: "kept.example.org")
        for index in 0..<PACProxyHosts.limit {
            _ = engine.route(for: "https://h\(index).example.org/", host: "h\(index).example.org")
        }
        XCTAssertFalse(hosts.current.contains("kept.proxy.example.com"), "evicted by newer answers")

        _ = engine.route(for: "https://kept.example.org/", host: "kept.example.org")

        XCTAssertEqual(hosts.current.last, "kept.proxy.example.com", "the cached answer records its host again")
        XCTAssertEqual(hosts.current.count, PACProxyHosts.limit)
        let evictions = events.withLockedValue { $0 }.filter { $0.event == "pac.proxy_hosts_evicted" }
        XCTAssertEqual(evictions.map(\.detail), ["evicted=1 limit=32 suppressed=0"], "the second eviction falls inside the minute")
    }

    func testAChainLongerThanTheHostSetKeepsItsFirstChoices() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        config.pacUsableRouteLimit = 40
        let chain = (0..<40).map { "PROXY p\($0).example.com:8080" }.joined(separator: "; ")
        let script = "function FindProxyForURL(url, host) { return \"\(chain)\"; }"
        let hosts = PACProxyHosts()
        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: CFPACEvaluator(), refreshInterval: 300, pacLoader: { _ in script },
            eventSink: { event in events.withLockedValue { $0.append(event) } }, proxyHosts: hosts
        )
        try await engine.refresh(force: true)

        _ = engine.route(for: "https://a.example.org/", host: "a.example.org")
        _ = engine.route(for: "https://b.example.org/", host: "b.example.org")

        XCTAssertEqual(hosts.current, (0..<PACProxyHosts.limit).reversed().map { "p\($0).example.com" })
        XCTAssertFalse(events.withLockedValue { $0 }.contains { $0.event == "pac.proxy_hosts_evicted" }, "the chain fits; nothing is evicted")
    }

    func testRefreshIntervalControlsPACReloads() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let loader = ScriptLoader(script: """
        function FindProxyForURL(url, host) {
            return "DIRECT";
        }
        """)

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: CFPACEvaluator(),
            refreshInterval: 0.02,
            pacLoader: { url in
                try await loader.load(url)
            }
        )

        try await engine.refresh(force: true)
        try await engine.refresh()
        let initialCallCount = await loader.callCount()
        XCTAssertEqual(initialCallCount, 1)

        await loader.setScript("""
        function FindProxyForURL(url, host) {
            return "PROXY reloaded.proxy.example.com:8080";
        }
        """)

        try await Task.sleep(for: .milliseconds(40))
        try await engine.refresh()

        let refreshedCallCount = await loader.callCount()
        XCTAssertEqual(refreshedCallCount, 2)
        XCTAssertEqual(
            engine.route(for: "https://example.com/", host: "example.com"),
            .proxy(host: "reloaded.proxy.example.com", port: 8080)
        )
    }

    func testConcurrentPACEvaluationDoesNotCrash() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let script = """
        function FindProxyForURL(url, host) {
            if (dnsDomainIs(host, ".internal.corp")) { return "DIRECT"; }
            return "PROXY corp.example.com:8080";
        }
        """

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: CFPACEvaluator(),
            refreshInterval: 300,
            pacLoader: { _ in script }
        )

        try await engine.refresh(force: true)

        await withTaskGroup(of: PACRoute?.self) { group in
            for i in 0..<50 {
                group.addTask {
                    let host = i % 2 == 0 ? "app.internal.corp" : "github.com"
                    return engine.route(for: "https://\(host)/", host: host)
                }
            }
            var directCount = 0
            var proxyCount = 0
            for await route in group {
                switch route {
                case .direct: directCount += 1
                case .proxy: proxyCount += 1
                default: break
                }
            }
            XCTAssertEqual(directCount, 25, "Internal hosts should route DIRECT")
            XCTAssertEqual(proxyCount, 25, "External hosts should route via PROXY")
        }
    }

    func testRouteChainFutureDoesNotBlockCallerEventLoopDuringSlowEvaluation() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: StaticPacEvaluator(scriptEvaluator: SlowPacScriptEvaluator(delay: 0.25)),
            refreshInterval: 300,
            pacLoader: { _ in "function FindProxyForURL(url, host) { return \"DIRECT\"; }" }
        )
        try await engine.refresh(force: true)

        let eventLoop = MultiThreadedEventLoopGroup.singleton.next()
        let routesPromise = eventLoop.makePromise(of: PACDecision.self)
        let markerPromise = eventLoop.makePromise(of: TimeInterval.self)
        let start = Date()

        eventLoop.execute {
            engine.decisionFuture(for: "https://slow.example/resource", host: "slow.example", on: eventLoop)
                .cascade(to: routesPromise)
            eventLoop.execute {
                markerPromise.succeed(Date().timeIntervalSince(start))
            }
        }

        let markerDelay = try await markerPromise.futureResult.get()
        XCTAssertLessThan(markerDelay, 0.1, "Slow PAC evaluation must not block the request event loop")
        let routes = try await routesPromise.futureResult.get()
        XCTAssertEqual(routes, .routes(PACChain(routes: [.direct])))
    }

    func testTimedOutEvaluationsHoldTheirSlotsUntilDrainedButDoNotRun() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let gate = GatedPacScriptEvaluator()
        defer {
            gate.release.signal()
            gate.release.signal()
        }
        let engine = PACRoutingEngine(
            configProvider: { config }, resolver: StaticPacEvaluator(scriptEvaluator: gate),
            evalTimeoutSeconds: 0.25, queuedEvaluationLimit: 2
        )
        try await engine.refresh(force: true)

        let loop = MultiThreadedEventLoopGroup.singleton.next()
        func request(_ key: String) -> EventLoopFuture<PACDecision> {
            engine.decisionFuture(for: "https://blocked.example/\(key)", host: "blocked.example", on: loop)
        }
        let running = request("running")
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        let queued = request("queued")
        let joined = request("queued")
        let answers = try await EventLoopFuture.whenAllSucceed([running, queued, joined], on: loop).get()
        XCTAssertEqual(answers, Array(repeating: .noUsableAnswer(.timeout, rejected: []), count: 3),
                       "the running request, queued request and its waiter must all time out behind the gate (#438)")
        XCTAssertEqual(engine.pendingEvaluationCount(), 0)
        let full = try await request("extra").get()
        XCTAssertEqual(full, .noUsableAnswer(.refused, rejected: []), "timeout must not free a physical slot (#438)")

        // A refresh compiles on the same queue. Only the running call gets a permit.
        gate.release.signal()
        try await engine.refresh(force: true)
        XCTAssertNil(engine.backoffRemaining())
        XCTAssertEqual(gate.entered.wait(timeout: .now()), .timedOut, "the expired job must never reach the resolver (#438)")
        gate.answer.withLockedValue { $0 = "DIRECT" }
        let retry = request("running")
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success, "the retry must reach the resolver (#438)")
        let second = request("queued")
        let beyondLimit = try await request("extra").get()
        XCTAssertEqual(beyondLimit, .noUsableAnswer(.refused, rejected: []), "each drained slot returns once (#438)")
        gate.release.signal()
        gate.release.signal()
        let fresh = try await EventLoopFuture.whenAllSucceed([retry, second], on: loop).get()
        XCTAssertEqual(fresh.map(\.routes), [[.direct], [.direct]], "both slots must work and neither may serve a late answer (#438)")
    }

    func testARefreshThatExpiredInTheQueueDoesNotCompileAfterRecovery() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true
        let gate = GatedPacScriptEvaluator()
        defer { gate.release.signal() }
        let resolver = StaticPacEvaluator(scriptEvaluator: gate)
        let engine = PACRoutingEngine(configProvider: { config }, resolver: resolver, evalTimeoutSeconds: 0.25)
        try await engine.refresh(force: true)
        let held = engine.decisionFuture(for: "https://held.example/", host: "held.example",
                                         on: MultiThreadedEventLoopGroup.singleton.next())
        XCTAssertEqual(gate.entered.wait(timeout: .now() + 5), .success)
        do {
            try await engine.refresh(force: true)
            XCTFail("the refresh behind a held resolver must time out (#438)")
        } catch PACResolverError.evaluationFailed {
            XCTAssertNotNil(engine.backoffRemaining())
        }
        gate.release.signal()
        _ = try await held.get()
        try await engine.refresh(force: true)
        XCTAssertEqual(resolver.compilations.withLockedValue { $0 }, 2, "compile only the initial and recovery scripts (#438)")
        XCTAssertNil(engine.backoffRemaining())
    }

    func testConcurrentFuturesForOneKeyShareASingleEvaluation() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let scriptEvaluator = SlowCountingPacScriptEvaluator(delay: 0.2)
        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: StaticPacEvaluator(scriptEvaluator: scriptEvaluator),
            refreshInterval: 300
        )
        try await engine.refresh(force: true)

        let group = MultiThreadedEventLoopGroup.singleton
        let futures = (0..<6).map { _ in
            engine.decisionFuture(for: "https://burst.example.com/", host: "burst.example.com", on: group.next())
        }
        let results = try await EventLoopFuture.whenAllSucceed(futures, on: group.next()).get()

        XCTAssertEqual(scriptEvaluator.callCount(), 1, "one evaluation serves the whole burst")
        XCTAssertEqual(results.count, 6)
        for routes in results {
            XCTAssertEqual(routes.routes, [.proxy(host: "cached.proxy.example.com", port: 8080)])
        }

        // After the burst the entry is served from the route cache.
        _ = try await engine.decisionFuture(for: "https://burst.example.com/", host: "burst.example.com", on: group.next()).get()
        XCTAssertEqual(scriptEvaluator.callCount(), 1)
    }

    func testWaitersBeyondTheLimitAreAnsweredWithoutRoutes() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: StaticPacEvaluator(scriptEvaluator: SlowCountingPacScriptEvaluator(delay: 0.3)),
            refreshInterval: 300
        )
        try await engine.refresh(force: true)

        let group = MultiThreadedEventLoopGroup.singleton
        let loop = group.next()
        let extra = 5
        // Issue every request from one loop so admission order is the issue order.
        let futures = try await loop.submit {
            (0..<(1 + PACRoutingEngine.pendingWaiterLimit + extra)).map { _ in
                engine.decisionFuture(for: "https://flood.example.com/", host: "flood.example.com", on: loop)
            }
        }.get()
        let results = try await EventLoopFuture.whenAllSucceed(futures, on: loop).get()

        let served = results.prefix(1 + PACRoutingEngine.pendingWaiterLimit)
        XCTAssertTrue(served.allSatisfy { $0.routes == [.proxy(host: "cached.proxy.example.com", port: 8080)] })
        XCTAssertTrue(results.suffix(extra).allSatisfy { $0 == .noUsableAnswer(.refused, rejected: []) }, "requests past the limit get no routes at once")
    }

    func testQueuedEvaluationsAreBoundedAcrossKeysAndRefusalIsAnEvent() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let events = NIOLockedValueBox<[RuntimeEvent]>([])
        // The five requests are admitted in one event-loop turn, so the first
        // three are still evaluating when the last two arrive however short
        // the evaluation is.
        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: StaticPacEvaluator(scriptEvaluator: SlowCountingPacScriptEvaluator(delay: 0.05)),
            refreshInterval: 300,
            queuedEvaluationLimit: 3,
            eventSink: { event in events.withLockedValue { $0.append(event) } }
        )
        try await engine.refresh(force: true)

        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let futures = try await loop.submit {
            (0..<5).map { i in
                engine.decisionFuture(for: "https://h\(i).example.com/", host: "h\(i).example.com", on: loop)
            }
        }.get()
        let results = try await EventLoopFuture.whenAllSucceed(futures, on: loop).get()

        XCTAssertTrue(results.prefix(3).allSatisfy { !$0.routes.isEmpty })
        XCTAssertTrue(results.suffix(2).allSatisfy { $0 == .noUsableAnswer(.refused, rejected: []) }, "the 4th and 5th distinct keys are refused")
        let refused = events.withLockedValue { $0 }.filter { $0.event == "pac.evaluation_refused" }
        XCTAssertEqual(refused.count, 2)
        XCTAssertTrue(refused.allSatisfy { $0.detail?.contains("reason=queue_full") == true }, "\(refused)")

        // Once the queue drains, admission resumes.
        let later = try await engine.decisionFuture(for: "https://h9.example.com/", host: "h9.example.com", on: loop).get()
        XCTAssertFalse(later.routes.isEmpty)
    }

    func testRouteCacheSeparatesDifferentPathsOnSameHostAndPort() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let evaluator = CountingPacScriptEvaluator()

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: StaticPacEvaluator(scriptEvaluator: evaluator),
            refreshInterval: 300,
            pacLoader: { _ in "function FindProxyForURL(url, host) { return \"DIRECT\"; }" }
        )

        try await engine.refresh(force: true)

        let first = engine.route(for: "https://example.com/path-a", host: "example.com")
        let second = engine.route(for: "https://example.com/path-b", host: "example.com")

        XCTAssertEqual(first, .proxy(host: "cached.proxy.example.com", port: 8080))
        XCTAssertEqual(second, .proxy(host: "cached.proxy.example.com", port: 8080))
        XCTAssertEqual(evaluator.callCount(), 2, "Path-sensitive PAC decisions must not be reused across different URLs.")
    }

    func testRefreshTimesOutOnHangingPACScript() async {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: HangingPacEvaluator(),
            refreshInterval: 300,
            evalTimeoutSeconds: 0.1,
            pacLoader: { _ in "function FindProxyForURL(url, host) { return \"DIRECT\"; }" }
        )

        let start = Date()
        do {
            try await engine.refresh(force: true)
            XCTFail("Expected PAC refresh to time out")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            XCTAssertLessThan(elapsed, 3, "Timeout should fire within ~0.1s, not hang indefinitely")
            XCTAssertTrue(error.localizedDescription.contains("timed out"),
                          "Error should mention timeout, got: \(error.localizedDescription)")
        }
    }

    func testKeepsPreviousPACRulesWhenRefreshFails() async throws {
        var config = ProxyConfig.testFixture()
        config.pacURL = "http://example.com/proxy.pac"
        config.pacRoutingEnabled = true

        let loader = ScriptLoader(script: """
        function FindProxyForURL(url, host) {
            return "DIRECT";
        }
        """)

        let engine = PACRoutingEngine(
            configProvider: { config },
            resolver: CFPACEvaluator(),
            refreshInterval: 300,
            pacLoader: { url in
                try await loader.load(url)
            }
        )

        try await engine.refresh(force: true)
        XCTAssertTrue(engine.shouldBypass(url: "https://login.microsoftonline.com/", host: "login.microsoftonline.com"))

        await loader.setShouldThrow(true)

        do {
            try await engine.refresh(force: true)
            XCTFail("Expected PAC refresh to fail")
        } catch {
            XCTAssertTrue(engine.shouldBypass(url: "https://login.microsoftonline.com/", host: "login.microsoftonline.com"))
        }
    }
}

private actor ScriptLoader {
    private var calls = 0
    private var script: String
    private var shouldThrow = false

    init(script: String) {
        self.script = script
    }

    func load(_ url: String) throws -> String {
        calls += 1
        if shouldThrow {
            throw LoaderError.simulatedFailure
        }
        return script
    }

    func setScript(_ script: String) {
        self.script = script
    }

    func setShouldThrow(_ shouldThrow: Bool) {
        self.shouldThrow = shouldThrow
    }

    func callCount() -> Int {
        calls
    }
}

private enum LoaderError: Error {
    case simulatedFailure
}

private final class StaticPacEvaluator: PacEvaluator, @unchecked Sendable {
    private let scriptEvaluator: any PacScriptEvaluating
    let compilations = NIOLockedValueBox(0)

    init(scriptEvaluator: any PacScriptEvaluating) {
        self.scriptEvaluator = scriptEvaluator
    }

    func fetchPAC(from _: String) async throws -> String {
        "function FindProxyForURL(url, host) { return \"DIRECT\"; }"
    }

    func makeEvaluator(pacScript _: String) throws -> any PacScriptEvaluating {
        compilations.withLockedValue { $0 += 1 }
        return scriptEvaluator
    }

    func routeChain(for entries: [String]) -> PACChain {
        CFPACEvaluator().routeChain(for: entries)
    }
}

/// Holds each evaluation until released.
private final class GatedPacScriptEvaluator: PacScriptEvaluating, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let answer = NIOLockedValueBox("PROXY old.proxy.example.com:8080")

    func resolveProxyChain(for _: URL) throws -> [String] {
        let result = answer.withLockedValue { $0 }
        entered.signal()
        guard release.wait(timeout: .now() + 5) == .success else {
            throw PACResolverError.evaluationFailed("the test did not release its gated PAC evaluation")
        }
        return [result]
    }
}

private final class CountingPacScriptEvaluator: PacScriptEvaluating, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    func resolveProxyChain(for _: URL) throws -> [String] {
        lock.withLock { calls += 1 }
        return ["PROXY cached.proxy.example.com:8080"]
    }

    func callCount() -> Int {
        lock.withLock { calls }
    }
}

private final class SlowCountingPacScriptEvaluator: PacScriptEvaluating, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private let delay: TimeInterval

    init(delay: TimeInterval) {
        self.delay = delay
    }

    func resolveProxyChain(for _: URL) throws -> [String] {
        lock.withLock { calls += 1 }
        Thread.sleep(forTimeInterval: delay)
        return ["PROXY cached.proxy.example.com:8080"]
    }

    func callCount() -> Int {
        lock.withLock { calls }
    }
}

private final class SlowPacScriptEvaluator: PacScriptEvaluating, @unchecked Sendable {
    private let delay: TimeInterval

    init(delay: TimeInterval) {
        self.delay = delay
    }

    func resolveProxyChain(for _: URL) throws -> [String] {
        Thread.sleep(forTimeInterval: delay)
        return ["DIRECT"]
    }
}

private final class HangingPacEvaluator: PacEvaluator, @unchecked Sendable {
    func fetchPAC(from _: String) async throws -> String {
        "function FindProxyForURL(url, host) { return \"DIRECT\"; }"
    }

    func makeEvaluator(pacScript _: String) throws -> any PacScriptEvaluating {
        Thread.sleep(forTimeInterval: 2)
        return DirectPacScriptEvaluator()
    }

    func routeChain(for _: [String]) -> PACChain {
        PACChain(routes: [])
    }
}

private struct DirectPacScriptEvaluator: PacScriptEvaluating {
    func resolveProxyChain(for _: URL) throws -> [String] {
        ["DIRECT"]
    }
}
