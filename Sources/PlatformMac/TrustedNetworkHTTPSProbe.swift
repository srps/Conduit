// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import CryptoKit
import Foundation
import Network
import NIOConcurrencyHelpers
import ProxyKernel
import Security

/// The pinned HTTPS probe of decision 0058 item 9, as a direct TLS handshake.
///
/// The host is resolved through the network's own DNS servers (one A query each, first address wins), or used as
/// written when it is an IP literal. The handshake goes straight to that address, never through a proxy, and sends the
/// host as SNI. The verify block hashes the leaf certificate's DER bytes and accepts the handshake only when the hash is
/// a pin; chain trust is not consulted. No HTTP request is sent: a ready connection is cancelled at once.
package struct SystemTrustedNetworkProbe: TrustedNetworkProbing {
    package init() {}

    package func probe(_ request: TrustedNetworkProbeRequest) async -> TrustedNetworkProbeOutcome {
        let deadline = ContinuousClock.now.advanced(by: TrustedNetworkProbe.deadline)
        let probe = request.probe
        let address: String
        if IPAddressSyntax.isLiteral(probe.host) {
            address = probe.host
        } else if let resolved = await Self.resolve(probe.host, through: request.resolvers, until: deadline) {
            address = resolved
        } else {
            return ContinuousClock.now < deadline ? .unreachable : .timeout
        }
        return await Self.handshake(
            address: address, port: probe.port, serverName: IPAddressSyntax.isLiteral(probe.host) ? nil : probe.host,
            pins: Set(probe.certificateSHA256), until: deadline
        )
    }

    /// The lowercase hex SHA-256 of a certificate's DER bytes: what a pin names.
    package static func pin(ofCertificateDER der: Data) -> String {
        SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Resolution

    /// Asks every server at once for `host`'s A record; the first address any of them returns wins, and the others'
    /// exchanges end with it. `port` is 53 except in tests.
    static func resolve(
        _ host: String, through servers: [String], port: UInt16 = 53, until deadline: ContinuousClock.Instant
    ) async -> String? {
        let query = DNSWireFormat.buildQuery(domain: host, txID: UInt16.random(in: 1 ... .max))
        return await withTaskGroup(of: String?.self) { group in
            for server in servers where IPAddressSyntax.isLiteral(server) {
                group.addTask {
                    guard let reply = await exchange(query, with: server, port: port, until: deadline),
                          DNSWireFormat.isResponse(reply, to: query), DNSWireFormat.extractRCode(from: reply) == 0
                    else { return nil }
                    return DNSWireFormat.firstIPv4Answer(in: reply)?.ip
                }
            }
            for await address in group {
                if let address {
                    group.cancelAll()
                    return address
                }
            }
            return nil
        }
    }

    /// One UDP exchange with `server`, nil on any failure, at the deadline or on cancellation.
    private static func exchange(
        _ query: [UInt8], with server: String, port: UInt16, until deadline: ContinuousClock.Instant
    ) async -> [UInt8]? {
        let queue = DispatchQueue(label: "conduit.trust-probe.dns")
        let parameters = NWParameters.udp
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(server), port: NWEndpoint.Port(rawValue: port) ?? 53, using: parameters)
        let once = OnceResult<[UInt8]?>()
        // Another server's answer cancels this exchange; the task group waits for it, so it ends at once.
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard once.arm(continuation, teardown: { connection.cancel() }) else { return }
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        connection.send(content: Data(query), completion: .contentProcessed { error in
                            if error != nil { once.finish(nil) }
                        })
                        connection.receiveMessage { data, _, _, _ in once.finish(data.map { [UInt8]($0) }) }
                    case .failed, .waiting, .cancelled:
                        once.finish(nil)
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + Self.remaining(until: deadline)) { once.finish(nil) }
            }
        } onCancel: {
            once.finish(nil)
        }
    }

    // MARK: - Handshake

    private static func handshake(
        address: String, port: Int, serverName: String?, pins: Set<String>, until deadline: ContinuousClock.Instant
    ) async -> TrustedNetworkProbeOutcome {
        guard let endpointPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)), port > 0 else { return .unreachable }
        let queue = DispatchQueue(label: "conduit.trust-probe.tls")
        let leaf = NIOLockedValueBox<LeafCheck>(.notSeen)
        let tls = NWProtocolTLS.Options()
        if let serverName {
            sec_protocol_options_set_tls_server_name(tls.securityProtocolOptions, serverName)
        }
        sec_protocol_options_set_verify_block(
            tls.securityProtocolOptions,
            { _, trust, complete in
                let chain = SecTrustCopyCertificateChain(sec_trust_copy_ref(trust).takeRetainedValue()) as? [SecCertificate]
                let pinned = chain?.first.map { pins.contains(pin(ofCertificateDER: SecCertificateCopyData($0) as Data)) } ?? false
                leaf.withLockedValue { $0 = pinned ? .pinned : .notPinned }
                complete(pinned)
            },
            queue
        )
        let parameters = NWParameters(tls: tls)
        parameters.preferNoProxies = true
        let connection = NWConnection(host: NWEndpoint.Host(address), port: endpointPort, using: parameters)
        let once = OnceResult<TrustedNetworkProbeOutcome>()
        return await withCheckedContinuation { continuation in
            once.arm(continuation) { connection.cancel() }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    once.finish(leaf.withLockedValue { $0 } == .pinned ? .passed : .pinMismatch)
                case .failed, .waiting, .cancelled:
                    once.finish(leaf.withLockedValue { $0 } == .notPinned ? .pinMismatch : .unreachable)
                default:
                    break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + Self.remaining(until: deadline)) {
                once.finish(leaf.withLockedValue { $0 } == .notPinned ? .pinMismatch : .timeout)
            }
        }
    }

    private enum LeafCheck: Sendable {
        case notSeen, pinned, notPinned
    }

    private static func remaining(until deadline: ContinuousClock.Instant) -> DispatchTimeInterval {
        let left = ContinuousClock.now.duration(to: deadline)
        let milliseconds = max(0, Int(left.components.seconds * 1000 + left.components.attoseconds / 1_000_000_000_000_000))
        return .milliseconds(milliseconds)
    }
}

/// Resumes a continuation exactly once, with whichever of a connection's state, its receive and the deadline ends
/// first, and then runs the teardown. `@unchecked Sendable`: `continuation` and `teardown` are read and written only
/// under `lock`.
private final class OnceResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var teardown: (@Sendable () -> Void)?
    /// A value that came before `arm`, as a cancellation can.
    private var early: Value?

    /// Returns false when a value came first: the continuation is resumed with it, and nothing should be started.
    @discardableResult
    func arm(_ continuation: CheckedContinuation<Value, Never>, teardown: @escaping @Sendable () -> Void) -> Bool {
        lock.lock()
        guard let early else {
            self.continuation = continuation
            self.teardown = teardown
            lock.unlock()
            return true
        }
        lock.unlock()
        teardown()
        continuation.resume(returning: early)
        return false
    }

    func finish(_ value: Value) {
        lock.lock()
        guard continuation != nil || teardown != nil else {
            if early == nil { early = value }
            lock.unlock()
            return
        }
        let continuation = self.continuation
        let teardown = self.teardown
        self.continuation = nil
        self.teardown = nil
        lock.unlock()
        guard let continuation else { return }
        teardown?()
        continuation.resume(returning: value)
    }
}
