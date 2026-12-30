// SPDX-License-Identifier: Apache-2.0
import Foundation
import XCTest
@testable import PlatformMac
@testable import ProxyKernel
@testable import ConduitShared

/// Issue #68: an intercept rule whose pattern derives to an unusable domain
/// used to be accepted into the config, and only `applyInterceptFiles` — which
/// validates the whole derived set before writing any of it — noticed. One bad
/// rule therefore silently disabled intercept files for **every** rule. The
/// fail-fast down there is correct; the defect was that the bad pattern got
/// that far.
final class InterceptRuleValidationTests: XCTestCase {

    private func makeConfig() -> ProxyConfig {
        var config = GenericDefaults.shared.makeConfig()
        config.dnsInterceptRules = []
        return config
    }

    private func interceptErrors(_ config: ProxyConfig) -> [ConfigValidationError] {
        config.validate().filter {
            switch $0 {
            case .invalidInterceptPattern, .invalidInterceptIP: return true
            default: return false
            }
        }
    }

    // MARK: - The derived domain, not the pattern

    func testValidRulesProduceNoErrors() {
        var config = makeConfig()
        config.dnsInterceptRules = [
            DNSInterceptRule(pattern: "*.cursor.sh"),
            DNSInterceptRule(pattern: "example.com"),
            DNSInterceptRule(pattern: "*.foo_bar.example"),
        ]
        XCTAssertTrue(interceptErrors(config).isEmpty)
    }

    /// The wildcard is notation; it never reaches the filesystem. Validating
    /// the raw pattern against a grammar with no wildcard in it would reject
    /// every working rule this product ships.
    func testWildcardIsStrippedBeforeValidating() {
        XCTAssertEqual(DNSInterceptRule(pattern: "*.cursor.sh").resolverDomain, "cursor.sh")
        XCTAssertEqual(DNSInterceptRule(pattern: "*cursor.sh").resolverDomain, "cursor.sh")
        XCTAssertEqual(DNSInterceptRule(pattern: "cursor.sh").resolverDomain, "cursor.sh")
    }

    func testInvalidPatternIsRejectedWithItsIndexAndReason() {
        var config = makeConfig()
        config.dnsInterceptRules = [
            DNSInterceptRule(pattern: "*.cursor.sh"),
            DNSInterceptRule(pattern: "*.foo bar.example"),
        ]
        let errors = interceptErrors(config)
        XCTAssertEqual(errors.count, 1)
        guard case .invalidInterceptPattern(let index, let pattern, let reason) = errors[0] else {
            return XCTFail("expected invalidInterceptPattern, got \(errors[0])")
        }
        XCTAssertEqual(index, 1, "the message has to point at a row the user can find")
        XCTAssertEqual(pattern, "*.foo bar.example")
        XCTAssertEqual(reason, .invalidCharacter(" ", label: "foo bar"))
    }

    /// A bare `*` derives to the empty string, which would name the
    /// `/etc/resolver` directory itself.
    func testBareWildcardIsRejected() {
        var config = makeConfig()
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "*")]
        guard case .invalidInterceptPattern(_, _, let reason)? = interceptErrors(config).first else {
            return XCTFail("a bare wildcard must not be accepted")
        }
        XCTAssertEqual(reason, .empty)
    }

    /// `*.` is the same mistake with an extra keystroke, and must not fall
    /// through the empty-pattern skip below.
    func testWildcardWithTrailingDotIsRejected() {
        var config = makeConfig()
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.")]
        guard case .invalidInterceptPattern(_, _, let reason)? = interceptErrors(config).first else {
            return XCTFail("'*.' derives to nothing and must not be accepted")
        }
        XCTAssertEqual(reason, .empty)
    }

    /// An empty pattern is a row the user has added and not yet typed into.
    /// The Settings field declines to flag it and `getInterceptDomains` filters
    /// it out; calling it a config error made those three disagree, so a user
    /// who cleared a field saw a clean row and a broken save.
    func testAnEmptyPatternIsNotYetConfiguredRatherThanWrong() {
        var config = makeConfig()
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "")]
        XCTAssertTrue(interceptErrors(config).isEmpty)
    }

    /// And the skip is on the **pattern**, not on the derived domain — the two
    /// differ for exactly the shapes that are real mistakes.
    func testTheSkipIsOnTheEmptyPatternAndNotOnTheEmptyDomain() {
        var config = makeConfig()
        config.dnsInterceptRules = [
            DNSInterceptRule(pattern: ""),
            DNSInterceptRule(pattern: "*"),
        ]
        let errors = interceptErrors(config)
        XCTAssertEqual(errors.count, 1)
        guard case .invalidInterceptPattern(let index, _, _)? = errors.first else {
            return XCTFail("expected the bare wildcard to be the one rejected")
        }
        XCTAssertEqual(index, 1)
    }

    /// The empty pattern excuses the pattern, not the whole rule. An IP the
    /// resolver cannot parse is still an IP the resolver cannot parse, and the
    /// Settings field flags it whatever the pattern says.
    func testAnEmptyPatternDoesNotExcuseAnUnusableIP() {
        var config = makeConfig()
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "", interceptIP: "not-an-ip")]
        XCTAssertEqual(interceptErrors(config).count, 1)
    }

    // MARK: - Disabled rules

    /// The cleanup path derives its set from every rule including disabled ones
    /// (`forCleanup: true`), because by teardown time the enable flags have
    /// typically already flipped false. So an invalid *disabled* rule can still
    /// break a teardown, and skipping it here would leave exactly that hole.
    func testDisabledRulesAreValidatedToo() {
        var config = makeConfig()
        config.dnsInterceptRules = [
            DNSInterceptRule(pattern: "*.evil/path.example", enabled: false)
        ]
        XCTAssertEqual(interceptErrors(config).count, 1)
    }

    // MARK: - Intercept IP

    /// The only IP check this package had was `^[0-9a-fA-F:]+$`, which accepts
    /// all of these. `inet_pton` does not.
    func testMalformedInterceptIPIsRejected() {
        for bad in ["::::::", "ffff", ":", "999.1.1.1", "127.0.0", "not-an-ip", ""] {
            var config = makeConfig()
            config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.a.example", interceptIP: bad)]
            XCTAssertEqual(
                interceptErrors(config).count, 1,
                "'\(bad)' is not an IP address"
            )
        }
    }

    func testWellFormedInterceptIPsAreAccepted() {
        for good in ["127.44.3.0", "10.0.0.1", "192.0.2.7"] {
            var config = makeConfig()
            config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.a.example", interceptIP: good)]
            XCTAssertTrue(interceptErrors(config).isEmpty, "'\(good)' is an IPv4 address")
        }
    }

    /// An IPv6 target is well-formed and unusable, which is the harder case to
    /// argue and the one that was being certified as fine.
    /// `DNSWireFormat.synthesizeDirectResponse` answers AAAA with NODATA and
    /// builds A records out of four dot-separated octets, so an IPv6 address
    /// makes it return nil and `LocalDNSForwarder` reply SERVFAIL — the domain
    /// resolves in neither family. See
    /// `testSynthesizeDirectResponseIPv6TargetReturnsNil`.
    func testAnIPv6InterceptTargetIsRejected() {
        for v6 in ["::1", "fe80::1", "2001:db8::1"] {
            var config = makeConfig()
            config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.a.example", interceptIP: v6)]
            XCTAssertEqual(
                interceptErrors(config).count, 1,
                "'\(v6)' is an address, but not one an A record can carry"
            )
        }
    }

    /// And the message has to say which of the two it is. "'::1' is not an IP
    /// address" was false, and sends someone hunting a typo in a string that
    /// has none.
    func testTheIPMessageExplainsTheConstraintRatherThanCallingItMalformed() {
        var config = makeConfig()
        config.dnsInterceptRules = [DNSInterceptRule(pattern: "*.a.example", interceptIP: "::1")]
        guard let message = interceptErrors(config).first?.localizedDescription else {
            return XCTFail("'::1' has to be rejected before its message can be judged")
        }
        XCTAssertTrue(message.contains("IPv4"), "the message must name the constraint")
        XCTAssertTrue(message.contains("A record"), "and why it exists")
        XCTAssertFalse(
            message.contains("is not an IP address"),
            "'::1' is an IP address; saying otherwise is a lie the user cannot act on"
        )
    }

    // MARK: - The privileged path

    /// The end the issue is about: with one bad rule the whole set used to be
    /// refused at `applyInterceptFiles`, so *no* file was written. Now the
    /// config never carries one, and a valid config writes every rule.
    // MARK: - The address new rules are seeded from

    /// `dns.transparentProxyIP` is copied into every rule the user adds, so a
    /// bad value there used to be reported once per row — at the rows — and
    /// never at the field that produced them.
    func testAMalformedTransparentProxyIPIsReportedAtItsOwnField() {
        var config = makeConfig()
        config.transparentProxyEnabled = true
        config.transparentProxyIP = "::1"
        let errors = config.validate()
        XCTAssertTrue(errors.contains {
            if case .invalidTransparentProxyIP(let value) = $0 { return value == "::1" }
            return false
        }, "\(errors)")
        XCTAssertFalse(errors.contains(where: \.blocksProxyStart))
    }

    /// Off means unused: the value derives nothing at teardown — unlike the
    /// rules — and the Settings field is hidden, so an error here would name
    /// a field the user cannot see.
    func testTheTransparentProxyIPIsOnlyCheckedWhileTheFeatureIsOn() {
        var config = makeConfig()
        config.transparentProxyEnabled = false
        config.transparentProxyIP = "not an ip"
        XCTAssertFalse(config.validate().contains {
            if case .invalidTransparentProxyIP = $0 { return true }
            return false
        })
    }

    func testAValidConfigWritesEveryInterceptFile() throws {
        let recording = RecordingInterceptPrivilegeClient()
        let manager = DNSManager(privilegeClient: recording)
        var config = makeConfig()
        config.transparentProxyEnabled = true
        config.dnsInterceptRules = [
            DNSInterceptRule(pattern: "*.cursor.sh"),
            DNSInterceptRule(pattern: "*.foo_bar.example"),
            DNSInterceptRule(pattern: "plain.example"),
        ]
        XCTAssertTrue(interceptErrors(config).isEmpty)

        try manager.applyInterceptFiles(config: config, forwarderPort: 5053, logger: nil)

        XCTAssertEqual(
            recording.applied(),
            ["cursor.sh", "foo_bar.example", "plain.example"]
        )
    }

    /// And the shape that used to get through: a config carrying one unusable
    /// rule is refused by `validate()`, so it never reaches the privileged
    /// path at all.
    func testAnInvalidRuleIsCaughtBeforeThePrivilegedPath() {
        let recording = RecordingInterceptPrivilegeClient()
        let manager = DNSManager(privilegeClient: recording)
        var config = makeConfig()
        config.transparentProxyEnabled = true
        config.dnsInterceptRules = [
            DNSInterceptRule(pattern: "*.cursor.sh"),
            DNSInterceptRule(pattern: "*.foo bar.example"),
        ]

        XCTAssertFalse(
            interceptErrors(config).isEmpty,
            "the config boundary is what has to reject this"
        )

        // Demonstrating what the boundary is protecting against: run it anyway
        // and the good rule is lost along with the bad one.
        XCTAssertThrowsError(try manager.applyInterceptFiles(config: config, forwarderPort: 5053, logger: nil))
        XCTAssertEqual(
            recording.applied(), [],
            "one bad pattern still costs every other rule down here — which is why "
                + "it must not get here"
        )
    }
}

// MARK: - Test Double

private final class RecordingInterceptPrivilegeClient: PrivilegeClient, @unchecked Sendable {
    func dnsRelayStatus() throws -> DNSRelayStatus? { nil }

    private let lock = NSLock()
    private var executed: [(PrivilegedOperation, [String])] = []

    func execute(_ operation: PrivilegedOperation, values: [String]) throws {
        lock.withLock { executed.append((operation, values)) }
    }

    func applied() -> [String] {
        lock.withLock { executed }
            .filter { $0.0 == .applyDNS }
            .compactMap(\.1.first)
    }
}
