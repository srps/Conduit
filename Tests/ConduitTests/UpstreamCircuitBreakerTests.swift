// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import ProxyKernel

/// Locks in the contract of the formalized `UpstreamCircuitBreaker` state
/// machine extracted from `ConnectionPool`.
///
/// The breaker is a pure value type: every transition is the deterministic
/// result of `(current state, recordSuccess|recordFailure|claimProbe|reset,
/// now, threshold, windowSeconds, baseOpenInterval, maxOpenInterval)`. No
/// hidden time, no global state, no IO. Tests pin the externally-observable
/// contract — the same contract the existing `ConnectionPool` upstream-state
/// table enforced before extraction, now formalized as named transitions
/// emitted on each state change.
final class UpstreamCircuitBreakerTests: XCTestCase {

    // MARK: - Initial state

    func testInitialStateIsClosedNoFailures() {
        let breaker = UpstreamCircuitBreaker()
        XCTAssertEqual(breaker.state, .closed)
        XCTAssertEqual(breaker.consecutiveFailures, 0)
        XCTAssertNil(breaker.openUntil)
    }

    // MARK: - Closed → Open transition

    func testClosedTripsToOpenAfterThresholdConsecutiveFailures() {
        var breaker = UpstreamCircuitBreaker()
        let now = Date()
        var transitions: [UpstreamCircuitBreaker.Transition] = []

        // Fail enough times AND beyond the window to satisfy both the
        // consecutive-failure threshold AND the time-window guard
        // (synchronized burst protection).
        for i in 0..<5 {
            let t = breaker.recordFailure(
                now: now.addingTimeInterval(Double(i) * 3),  // 0,3,6,9,12 s spread → past 10 s window
                threshold: 5,
                windowSeconds: 10,
                baseOpenInterval: 30,
                maxOpenInterval: 300
            )
            if let t { transitions.append(t) }
        }

        XCTAssertEqual(breaker.state, .open)
        XCTAssertEqual(transitions.count, 1, "Exactly one .opened transition emitted on the threshold-trip")
        if case let .opened(reason, consecutiveFailures, openInterval) = transitions[0] {
            XCTAssertEqual(reason, .thresholdReached)
            XCTAssertEqual(consecutiveFailures, 5)
            XCTAssertEqual(openInterval, 30)
        } else {
            XCTFail("Expected .opened transition, got \(transitions[0])")
        }
    }

    func testSynchronizedBurstWithinWindowDoesNotTripBreaker() {
        // Invariant: 5 in-flight requests all fail at the same instant
        // must NOT trip the breaker — that's a transient-path signal, not
        // upstream rot. Without the time-window guard, every VPN flap with
        // ≥ 5 in-flight would synthesize a circuit trip.
        var breaker = UpstreamCircuitBreaker()
        let now = Date()
        var transitions: [UpstreamCircuitBreaker.Transition] = []

        for _ in 0..<5 {
            let t = breaker.recordFailure(
                now: now,  // all at the same instant
                threshold: 5,
                windowSeconds: 10,
                baseOpenInterval: 30,
                maxOpenInterval: 300
            )
            if let t { transitions.append(t) }
        }

        XCTAssertEqual(breaker.state, .closed,
                       "Burst within window must not trip breaker (synchronized-burst protection)")
        XCTAssertTrue(transitions.isEmpty, "No transitions emitted while breaker stays closed")
    }

    func testWindowGuardDisabledByZeroSeconds() {
        // windowSeconds = 0 disables the guard, restoring legacy
        // burst-trip behaviour for setups that prefer it.
        var breaker = UpstreamCircuitBreaker()
        let now = Date()
        var transitions: [UpstreamCircuitBreaker.Transition] = []

        for _ in 0..<5 {
            let t = breaker.recordFailure(
                now: now,
                threshold: 5,
                windowSeconds: 0,
                baseOpenInterval: 30,
                maxOpenInterval: 300
            )
            if let t { transitions.append(t) }
        }

        XCTAssertEqual(breaker.state, .open, "windowSeconds=0 restores legacy behaviour")
        XCTAssertEqual(transitions.count, 1)
    }

    // MARK: - Success resets failure count

    func testSuccessResetsConsecutiveFailures() {
        var breaker = UpstreamCircuitBreaker()
        let now = Date()
        for _ in 0..<3 {
            _ = breaker.recordFailure(now: now, threshold: 5, windowSeconds: 0, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        XCTAssertEqual(breaker.consecutiveFailures, 3)

        let transition = breaker.recordSuccess(latencyMS: 42)
        XCTAssertNil(transition, "Success in closed state emits no transition")
        XCTAssertEqual(breaker.consecutiveFailures, 0)
        XCTAssertEqual(breaker.state, .closed)
    }

    func testASuccessClearsTheWindowAnchorSoTheNextBurstIsGatedAfresh() {
        var breaker = UpstreamCircuitBreaker()
        let start = Date()
        for _ in 0..<4 {
            _ = breaker.recordFailure(now: start, threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        _ = breaker.recordSuccess(latencyMS: 100)
        XCTAssertNil(breaker.firstFailureAt)

        let later = start.addingTimeInterval(20)
        for _ in 0..<5 {
            _ = breaker.recordFailure(now: later, threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        XCTAssertEqual(breaker.state, .closed, "the burst after the success anchors its own window")
    }

    func testAResetClearsTheWindowAnchorSoTheNextBurstIsGatedAfresh() {
        var breaker = UpstreamCircuitBreaker()
        let start = Date()
        _ = breaker.recordFailure(now: start, threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        _ = breaker.reset(reason: .vpnFlapRecovered, baseOpenInterval: 30)
        XCTAssertNil(breaker.firstFailureAt)

        let later = start.addingTimeInterval(20)
        for _ in 0..<5 {
            _ = breaker.recordFailure(now: later, threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        XCTAssertEqual(breaker.state, .closed, "the burst after the reset anchors its own window")
    }

    // MARK: - Open → HalfOpen transition

    func testOpenStaysOpenBeforeBackoffElapses() {
        var breaker = UpstreamCircuitBreaker()
        let now = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(now: now.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        XCTAssertEqual(breaker.state, .open)

        // Try to half-open before backoff has elapsed.
        let beforeBackoff = now.addingTimeInterval(15 + 5)  // last failure was at 12 s, openUntil at 12+30 = 42 s
        XCTAssertNil(breaker.claimProbe(now: beforeBackoff))
        XCTAssertEqual(breaker.state, .open, "Must stay open until openUntil elapses")
    }

    func testOpenTransitionsToHalfOpenAfterBackoffElapses() {
        var breaker = UpstreamCircuitBreaker()
        let openedAt = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(now: openedAt.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        // openUntil = 12 + 30 = 42 s after openedAt
        let pastBackoff = openedAt.addingTimeInterval(43)
        let claim = breaker.claimProbe(now: pastBackoff)
        let transition = claim?.transition
        XCTAssertNotNil(transition)
        if case let .halfOpened(elapsedSeconds) = transition! {
            XCTAssertGreaterThanOrEqual(elapsedSeconds, 30)
        } else {
            XCTFail("Expected .halfOpened, got \(transition!)")
        }
        XCTAssertEqual(breaker.state, .halfOpen)
        XCTAssertNotNil(breaker.probe)
        XCTAssertEqual(breaker.probe, claim?.probe, "the claim hands out the probe that holds the slot")
    }

    func testHalfOpenProbeInFlightBlocksConcurrentHalfOpenAttempts() {
        var breaker = UpstreamCircuitBreaker()
        let openedAt = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(now: openedAt.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        let pastBackoff = openedAt.addingTimeInterval(43)
        _ = breaker.claimProbe(now: pastBackoff)  // arms the probe
        let secondAttempt = breaker.claimProbe(now: pastBackoff.addingTimeInterval(0.1))
        XCTAssertNil(secondAttempt, "Second claimProbe with probe in flight returns nil (no transition)")
    }

    // MARK: - The probe slot's holder (#279)

    private func openedBreaker(at openedAt: Date) -> UpstreamCircuitBreaker {
        var breaker = UpstreamCircuitBreaker()
        _ = breaker.recordFailure(now: openedAt, threshold: 1, windowSeconds: 0, baseOpenInterval: 30, maxOpenInterval: 300)
        return breaker
    }

    func testEndingTheProbeThatHoldsTheSlotFreesItForTheNextClaim() throws {
        let openedAt = Date()
        var breaker = openedBreaker(at: openedAt)
        let first = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(31)))

        XCTAssertTrue(breaker.endProbe(first.probe), "the attempt ended without a verdict")
        XCTAssertEqual(breaker.state, .halfOpen, "no verdict, so the breaker stays half-open")
        XCTAssertNil(breaker.probe)
        let second = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(32)), "the freed slot is claimable")
        XCTAssertNil(second.transition, "already half-open")
        XCTAssertNotEqual(second.probe, first.probe)
    }

    func testAProbeThatNoLongerHoldsTheSlotCannotFreeIt() throws {
        let openedAt = Date()
        var breaker = openedBreaker(at: openedAt)
        let first = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(31)))
        XCTAssertTrue(breaker.endProbe(first.probe))
        let second = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(32)))

        XCTAssertFalse(breaker.endProbe(first.probe), "an attempt that already handed its slot back cannot free another's")
        XCTAssertEqual(breaker.probe, second.probe)
        XCTAssertFalse(breaker.mayProbe(now: openedAt.addingTimeInterval(33)))
    }

    func testAVerdictClearsTheSlotSoTheAttemptsEndChangesNothing() throws {
        let openedAt = Date()
        var failed = openedBreaker(at: openedAt)
        let failedProbe = try XCTUnwrap(failed.claimProbe(now: openedAt.addingTimeInterval(31))).probe
        _ = failed.recordFailure(now: openedAt.addingTimeInterval(32), threshold: 1, windowSeconds: 0, baseOpenInterval: 30, maxOpenInterval: 300)
        let reopened = failed
        XCTAssertFalse(failed.endProbe(failedProbe))
        XCTAssertEqual(failed, reopened, "the failure reopened the breaker; the end leaves it so")

        var answered = openedBreaker(at: openedAt)
        let answeredProbe = try XCTUnwrap(answered.claimProbe(now: openedAt.addingTimeInterval(31))).probe
        _ = answered.recordSuccess(latencyMS: 10)
        XCTAssertFalse(answered.endProbe(answeredProbe))
        XCTAssertEqual(answered.state, .closed)

        var reset = openedBreaker(at: openedAt)
        let resetProbe = try XCTUnwrap(reset.claimProbe(now: openedAt.addingTimeInterval(31))).probe
        _ = reset.reset(reason: .vpnFlapRecovered, baseOpenInterval: 30)
        XCTAssertFalse(reset.endProbe(resetProbe))
        XCTAssertEqual(reset.state, .closed)
    }

    func testForcingHalfOpenHandsOutTheProbe() throws {
        let openedAt = Date()
        var breaker = openedBreaker(at: openedAt)
        let forced = try XCTUnwrap(breaker.forceHalfOpen(), "an open breaker may be forced before its interval passes")
        XCTAssertEqual(forced.transition, .halfOpened(elapsedSeconds: 0))
        XCTAssertEqual(breaker.probe, forced.probe)
        XCTAssertNil(breaker.forceHalfOpen(), "a half-open breaker's slot is already accounted for")

        XCTAssertTrue(breaker.endProbe(forced.probe))
        XCTAssertTrue(breaker.mayProbe(now: openedAt), "the forced probe's slot is free again at once")
    }

    func testAnAnswerToTheProbeThatHoldsTheSlotClosesWithoutALatencySample() throws {
        let openedAt = Date()
        var breaker = openedBreaker(at: openedAt)
        _ = breaker.recordSuccess(latencyMS: 40)
        _ = breaker.recordFailure(now: openedAt, threshold: 1, windowSeconds: 0, baseOpenInterval: 30, maxOpenInterval: 300)
        let held = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(31))).probe

        XCTAssertEqual(breaker.recordProbeAnswered(held), .closed(.probeSuccess))
        XCTAssertEqual(breaker.state, .closed)
        XCTAssertNil(breaker.probe)
        XCTAssertEqual(breaker.ewmaLatencyMS, 40, "the exchange records its own latency when it ends")
        XCTAssertFalse(breaker.endProbe(held), "the answer was the verdict, so the attempt's end changes nothing")
    }

    func testAnAnswerWithoutALatencyClearsFailuresAndClosesFromEveryState() throws {
        let start = Date()
        var breaker = UpstreamCircuitBreaker()
        _ = breaker.recordSuccess(latencyMS: 40)
        _ = breaker.recordFailure(now: start, threshold: 2, windowSeconds: 0, baseOpenInterval: 30, maxOpenInterval: 300)
        XCTAssertNil(breaker.recordAnswer(), "a closed breaker has no transition to report")
        XCTAssertEqual(breaker.consecutiveFailures, 0)
        XCTAssertEqual(breaker.ewmaLatencyMS, 40, "an error reply is no measure of a tunnel")

        for probes in [false, true] {
            var open = openedBreaker(at: start)
            if probes { _ = try XCTUnwrap(open.claimProbe(now: start.addingTimeInterval(31))) }
            XCTAssertEqual(open.recordAnswer(), .closed(.probeSuccess), "probing=\(probes)")
            XCTAssertEqual(open.state, .closed)
            XCTAssertNil(open.probe)
        }
    }

    func testAnAnswerToAProbeThatNoLongerHoldsTheSlotChangesNothing() throws {
        let openedAt = Date()
        var breaker = openedBreaker(at: openedAt)
        let first = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(31))).probe
        XCTAssertTrue(breaker.endProbe(first))
        _ = try XCTUnwrap(breaker.claimProbe(now: openedAt.addingTimeInterval(32)))
        let before = breaker

        XCTAssertNil(breaker.recordProbeAnswered(first))
        XCTAssertEqual(breaker, before, "only the holder's answer is the probe's verdict")
    }

    // MARK: - HalfOpen behaviour

    func testHalfOpenSuccessClosesBreakerAndResetsBackoff() {
        var breaker = UpstreamCircuitBreaker()
        let openedAt = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(now: openedAt.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        _ = breaker.claimProbe(now: openedAt.addingTimeInterval(43))

        let transition = breaker.recordSuccess(latencyMS: 50)
        XCTAssertNotNil(transition)
        if case .closed = transition! {
            // ok
        } else {
            XCTFail("Expected .closed transition, got \(transition!)")
        }
        XCTAssertEqual(breaker.state, .closed)
        XCTAssertEqual(breaker.consecutiveFailures, 0)
        XCTAssertEqual(breaker.nextOpenInterval, 30, "Backoff resets to base on probe success")
    }

    func testHalfOpenFailureReopensBreakerWithExponentialBackoff() {
        var breaker = UpstreamCircuitBreaker()
        let openedAt = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(now: openedAt.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        _ = breaker.claimProbe(now: openedAt.addingTimeInterval(43))

        // A failure during half-open re-opens immediately, regardless of window.
        let probeFailureTime = openedAt.addingTimeInterval(44)
        let transition = breaker.recordFailure(now: probeFailureTime, threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        XCTAssertNotNil(transition)
        if case let .opened(reason, _, openInterval) = transition! {
            XCTAssertEqual(reason, .probeFailed,
                           "Half-open re-trip carries .probeFailed reason, not .thresholdReached")
            XCTAssertEqual(openInterval, 60, "Exponential backoff: base*2 = 60")
        } else {
            XCTFail("Expected .opened(.probeFailed, _, 60), got \(transition!)")
        }
        XCTAssertEqual(breaker.state, .open)
    }

    func testExponentialBackoffCapsAtMax() {
        var breaker = UpstreamCircuitBreaker()
        // Drive five trip-then-half-open-then-fail cycles to exhaust the backoff growth.
        var t = Date()
        let baseOpenInterval: TimeInterval = 30
        let maxOpenInterval: TimeInterval = 300
        for cycle in 0..<5 {
            // Trip
            for i in 0..<5 {
                _ = breaker.recordFailure(now: t.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: baseOpenInterval, maxOpenInterval: maxOpenInterval)
            }
            t = t.addingTimeInterval(15)
            // Wait past the backoff and half-open
            t = t.addingTimeInterval(maxOpenInterval + 1)
            _ = breaker.claimProbe(now: t)
            // Probe fails → re-open
            _ = breaker.recordFailure(now: t.addingTimeInterval(0.1), threshold: 5, windowSeconds: 10, baseOpenInterval: baseOpenInterval, maxOpenInterval: maxOpenInterval)
            XCTAssertEqual(breaker.state, .open, "After cycle \(cycle), breaker should be open")
            XCTAssertLessThanOrEqual(breaker.nextOpenInterval, maxOpenInterval,
                                      "Backoff caps at maxOpenInterval, got \(breaker.nextOpenInterval) on cycle \(cycle)")
            t = t.addingTimeInterval(1)
        }

        XCTAssertEqual(breaker.nextOpenInterval, maxOpenInterval, "Backoff converges to max")
    }

    // MARK: - .open is a real no-op

    func testRecordFailureWhileOpenDoesNotMutateConsecutiveFailures() {
        // The documented `.open` no-op was leaking
        // state — `consecutiveFailures` ticked up and `firstFailureAt` was
        // anchored before the state guard. Pin the contract so the
        // snapshot-exposed counter doesn't drift while the breaker is
        // saying "don't use this upstream".
        var breaker = UpstreamCircuitBreaker()
        let openedAt = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(
                now: openedAt.addingTimeInterval(Double(i) * 3),
                threshold: 5,
                windowSeconds: 10,
                baseOpenInterval: 30,
                maxOpenInterval: 300
            )
        }
        XCTAssertEqual(breaker.state, .open, "Setup: breaker must be open after 5 spaced failures")
        XCTAssertEqual(breaker.consecutiveFailures, 0, "Setup: trip resets the counter")
        XCTAssertNil(breaker.firstFailureAt, "Setup: trip clears the anchor")

        // Now hammer recordFailure while open. The breaker is documented as
        // a no-op for this case — the counter must not budge.
        for i in 0..<10 {
            let transition = breaker.recordFailure(
                now: openedAt.addingTimeInterval(15 + Double(i)),
                threshold: 5,
                windowSeconds: 10,
                baseOpenInterval: 30,
                maxOpenInterval: 300
            )
            XCTAssertNil(transition, "No transition emitted for recordFailure on open breaker")
        }

        XCTAssertEqual(breaker.state, .open, "State unchanged")
        XCTAssertEqual(breaker.consecutiveFailures, 0,
                       "consecutiveFailures must not tick up while breaker is open")
        XCTAssertNil(breaker.firstFailureAt,
                     "firstFailureAt must not be re-anchored while breaker is open")
    }

    // MARK: - reset()

    func testResetClosesBreakerAndClearsBackoff() {
        var breaker = UpstreamCircuitBreaker()
        let now = Date()
        for i in 0..<5 {
            _ = breaker.recordFailure(now: now.addingTimeInterval(Double(i) * 3), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        }
        // Re-trip via half-open to grow the backoff so we can verify reset clears it.
        _ = breaker.claimProbe(now: now.addingTimeInterval(43))
        _ = breaker.recordFailure(now: now.addingTimeInterval(44), threshold: 5, windowSeconds: 10, baseOpenInterval: 30, maxOpenInterval: 300)
        XCTAssertEqual(breaker.nextOpenInterval, 60)

        let transition = breaker.reset(reason: .vpnFlapRecovered, baseOpenInterval: 30)
        XCTAssertNotNil(transition)
        if case let .closed(reason) = transition! {
            XCTAssertEqual(reason, .reset(.vpnFlapRecovered))
        } else {
            XCTFail("Expected .closed(.reset(.vpnFlapRecovered)), got \(transition!)")
        }
        XCTAssertEqual(breaker.state, .closed)
        XCTAssertEqual(breaker.consecutiveFailures, 0)
        XCTAssertEqual(breaker.nextOpenInterval, 30, "Reset restores base backoff")
        XCTAssertNil(breaker.openUntil)
    }

    func testResetOnAlreadyClosedBreakerEmitsNoTransition() {
        var breaker = UpstreamCircuitBreaker()
        let transition = breaker.reset(reason: .vpnFlapRecovered, baseOpenInterval: 30)
        XCTAssertNil(transition, "No-op reset emits no transition")
    }

    // MARK: - EWMA latency

    func testRecordSuccessUpdatesEWMALatency() {
        var breaker = UpstreamCircuitBreaker()
        _ = breaker.recordSuccess(latencyMS: 100)
        XCTAssertEqual(breaker.ewmaLatencyMS, 100)

        // alpha=0.3: ewma = 0.3*200 + 0.7*100 = 60+70 = 130
        _ = breaker.recordSuccess(latencyMS: 200)
        XCTAssertEqual(breaker.ewmaLatencyMS!, 130, accuracy: 0.001)
    }
}
