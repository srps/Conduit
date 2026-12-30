// SPDX-License-Identifier: Apache-2.0
import XCTest
@testable import ProxyKernel

final class UpstreamTestEventTests: XCTestCase {
    /// A user tests an upstream before turning it on, so the probe must not skip one that is off.
    @RuntimeActor
    func testAnUpstreamThatIsOffIsProbedAndReported() async throws {
        let orchestrator = ProxyOrchestrator(config: GenericDefaults.shared.makeConfig(), logger: DiscardingLogSink())
        let upstream = UpstreamProxy(name: "Spare", host: "127.0.0.1", port: 9, enabled: false, priority: 0)

        let answer = await orchestrator.testUpstream(upstream)
        let result = try XCTUnwrap(answer)

        XCTAssertEqual(result.proxy.id, upstream.id)
        XCTAssertFalse(result.reachable, "nothing listens on the discard port")
        XCTAssertTrue(orchestrator.eventLog.events.contains {
            $0.kind == .health && $0.event == "upstream.test" && $0.detail?.hasPrefix("name=Spare reachable=false") == true
        })
    }
}
