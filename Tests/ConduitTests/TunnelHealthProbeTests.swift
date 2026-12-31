// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ProxyKernel

final class TunnelHealthProbeTests: XCTestCase {

    func testTunnelBindingInfoDefaultsToHealthy() {
        let binding = TunnelBindingInfo(
            label: "Test",
            localHost: "127.0.0.1",
            localPort: 5432,
            remoteHost: "db.example.com",
            remotePort: 5432,
            proxied: true
        )
        XCTAssertTrue(binding.healthy)
    }

    func testTunnelBindingInfoCodableRoundTripWithHealth() throws {
        var binding = TunnelBindingInfo(
            label: "Test",
            localHost: "127.0.0.1",
            localPort: 5432,
            remoteHost: "db.example.com",
            remotePort: 5432,
            proxied: true
        )
        binding.healthy = false

        let data = try JSONEncoder().encode(binding)
        let decoded = try JSONDecoder().decode(TunnelBindingInfo.self, from: data)
        XCTAssertFalse(decoded.healthy)
        XCTAssertEqual(decoded.label, "Test")
    }

    func testHealthProberStartStop() {
        let prober = TunnelHealthProber()
        let expectation = XCTestExpectation(description: "probe callback")
        expectation.isInverted = true

        // Every 20 ms, with a tunnel to probe: were `stop` to leave the timer
        // running, the callback would come within the wait below.
        prober.start(interval: 0.02, tunnels: { [(id: UUID(), host: "127.0.0.1", port: 1)] }, onResult: { _ in
            expectation.fulfill()
        })

        prober.stop()
        wait(for: [expectation], timeout: 0.1)
    }

    func testReplacingAProbeWhileItReadsTargetsCannotDeliverTheOldPortToEitherCallback() throws {
        let prober = TunnelHealthProber()
        let id = UUID()
        let listener = try HeldTCPListener()
        let port = listener.port
        let reading = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let delivered = expectation(description: "the new probe reached the replacement listener")
        defer {
            resume.signal()
            prober.stop()
            withExtendedLifetime(listener) {}
        }

        prober.start(interval: 0.01, tunnels: {
            reading.signal()
            if resume.wait(timeout: .now() + 5) != .success { XCTFail("the test did not release the first probe (#437)") }
            return [(id, "127.0.0.1", 0)]
        }, onResult: { _ in
            XCTFail("a cancelled health tick delivered to its old callback (#437)")
        })
        guard reading.wait(timeout: .now() + 5) == .success else {
            return XCTFail("the first probe never read its targets, so replacement was not exercised (#437)")
        }
        prober.start(interval: 0.01, tunnels: { [(id, "127.0.0.1", port)] }, onResult: { results in
            prober.stop()
            XCTAssertEqual(results, [id: true], "the old port's failure must not reach the new callback (#437)")
            delivered.fulfill()
        })
        resume.signal()
        wait(for: [delivered], timeout: 5)
    }

    func testHealthProberDetectsListeningPort() throws {
        let prober = TunnelHealthProber()
        let listener = try HeldTCPListener()
        let port = listener.port
        let id = UUID()
        let probed = expectation(description: "the listening port is healthy")
        // Stopped at the first result: nothing accepts, so later probes would fill the backlog and fail.
        prober.start(interval: 0.01, tunnels: { [(id, "127.0.0.1", port)] }, onResult: { results in
            prober.stop()
            XCTAssertEqual(results, [id: true])
            probed.fulfill()
        })
        wait(for: [probed], timeout: 5)
        withExtendedLifetime(listener) {}
    }

    /// A listener with a full backlog neither accepts nor refuses.
    func testAProbeThatGetsNoAnswerEndsWithinItsLimit() throws {
        let prober = TunnelHealthProber()
        let listener = try HeldTCPListener()
        let port = listener.port
        var waiting: [Int32] = []
        defer { waiting.forEach { close($0) } }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = UInt16(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        for _ in 0..<16 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { break }
            waiting.append(fd)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            _ = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
            }
        }
        let id = UUID()
        let began = ContinuousClock.now
        let probed = expectation(description: "the probe gave up")
        prober.start(interval: 0.01, tunnels: { [(id, "127.0.0.1", port)] }, onResult: { results in
            prober.stop()
            XCTAssertEqual(results, [id: false])
            XCTAssertLessThan(began.duration(to: .now), .seconds(5), "the limit is 2 s, and the system's own is more than 7 s")
            probed.fulfill()
        })
        wait(for: [probed], timeout: 20)
        withExtendedLifetime(listener) {}
    }

    func testHealthProberDetectsClosedPort() {
        let prober = TunnelHealthProber()
        let expectation = XCTestExpectation(description: "probe detects closed")
        let probeID = UUID()

        prober.start(interval: 0.1, tunnels: {
            [(id: probeID, host: "127.0.0.1", port: 19999)]
        }, onResult: { results in
            if let healthy = results[probeID] {
                XCTAssertFalse(healthy, "Non-listening port should be unhealthy")
                expectation.fulfill()
            }
        })

        wait(for: [expectation], timeout: 5)
        prober.stop()
    }

    /// Regression guard for the data race between the timer handler running on
    /// the prober's internal queue and `stop()` being called from the main
    /// thread. Run with `--sanitize=thread` to catch concurrent read/write on
    /// `onResult` / `timer`.
    func testHealthProberStopRaceStress() {
        for _ in 0..<50 {
            let prober = TunnelHealthProber()
            let probeID = UUID()
            prober.start(interval: 0.001, tunnels: {
                // Port 1 reliably ECONNREFUSES quickly on loopback, so the
                // handler actually reaches the `onResult?` read on most ticks.
                [(id: probeID, host: "127.0.0.1", port: 1)]
            }, onResult: { _ in })
            Thread.sleep(forTimeInterval: 0.005)
            prober.stop()
        }
    }
}
