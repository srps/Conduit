// SPDX-License-Identifier: Apache-2.0
import Foundation
import NIOCore
import NIOHTTP1

package struct HTTPRequestTarget: Sendable, Equatable {
    package var host: String
    package var port: Int
    package var directURL: URL?
    /// The target's authority as the client wrote it: the Host a direct
    /// forward sends, so the origin serves the host that routing matched.
    package var authority: String

    package static func parse(_ head: HTTPRequestHead) -> HTTPRequestTarget? {
        guard isSafeHTTPRequestTarget(head.uri) else { return nil }
        if head.method == .CONNECT {
            guard let parsed = NoProxyMatcher.parseHostPort(from: head.uri),
                  let port = parsed.port,
                  isValidPort(port) else {
                return nil
            }
            return HTTPRequestTarget(
                host: parsed.host, port: port, directURL: URL(string: "https://\(head.uri)/"), authority: head.uri
            )
        }

        if let url = URL(string: head.uri), url.scheme != nil {
            guard let host = url.host, !host.isEmpty,
                  let authority = rawAuthority(ofAbsoluteTarget: head.uri),
                  isSafeHTTPHostHeader(authority) else { return nil }
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            guard components?.user == nil, components?.password == nil else { return nil }
            let port = url.port ?? defaultPort(for: url.scheme)
            guard isValidPort(port) else { return nil }
            return HTTPRequestTarget(host: host, port: port, directURL: url, authority: authority)
        }

        guard let hostHeader = singleHostHeader(from: head.headers),
              isSafeHTTPHostHeader(hostHeader),
              let parsed = NoProxyMatcher.parseHostPort(from: hostHeader) else {
            return nil
        }
        let port = parsed.port ?? 80
        guard isValidPort(port) else { return nil }
        let urlText = "http://\(hostHeader)\(head.uri)"
        guard let url = URL(string: urlText) else { return nil }
        return HTTPRequestTarget(host: parsed.host, port: port, directURL: url, authority: hostHeader)
    }

    /// RFC 9112 §3.2.2: a proxy replaces the Host of an absolute-form request
    /// with the target's authority. Otherwise `GET http://a/` with `Host: b`
    /// is routed by `a`'s rules and served as `b`.
    package func directRequestHead(from head: HTTPRequestHead) -> HTTPRequestHead? {
        guard let originForm else { return nil }
        var forwarded = head
        forwarded.uri = originForm
        forwarded.headers.replaceOrAdd(name: "Host", value: authority)
        return forwarded
    }

    /// The bytes between `scheme://` and the first `/`, `?` or `#`.
    private static func rawAuthority(ofAbsoluteTarget uri: String) -> String? {
        guard let schemeEnd = uri.range(of: "://") else { return nil }
        let rest = uri[schemeEnd.upperBound...]
        let end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        return String(rest[..<end])
    }

    package var pacURL: URL? {
        directURL
    }

    /// Whether a direct forward can send this request as the client asked
    /// for it. The direct path writes plaintext HTTP, so only `http` (and
    /// `ws`, its upgrade form) qualify. An absolute `https://` target sent
    /// there would put its Cookie and Authorization headers on the wire in
    /// the clear, to port 80. Clients reach HTTPS origins through CONNECT.
    package var isPlaintextDirectTarget: Bool {
        switch directURL?.scheme?.lowercased() {
        case "http", "ws": return true
        default: return false
        }
    }

    /// The HTTP wire target is encoded data, not a decoded filesystem path.
    /// Using URL.path here would turn escaped CRLF into request/header syntax.
    package var originForm: String? {
        guard let directURL,
              let components = URLComponents(url: directURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        return components.percentEncodedQuery.map { "\(path)?\($0)" } ?? path
    }

    private static func singleHostHeader(from headers: HTTPHeaders) -> String? {
        let values = headers["Host"]
        guard values.count == 1 else { return nil }
        return values[0]
    }

    private static func defaultPort(for scheme: String?) -> Int {
        switch scheme?.lowercased() {
        case "https": return 443
        default: return 80
        }
    }

    private static func isValidPort(_ port: Int) -> Bool {
        (1...65535).contains(port)
    }

    package static func isSafeHTTPRequestTarget(_ value: String) -> Bool {
        !value.isEmpty && !containsHTTPControl(value) && !value.utf8.contains(0x20)
    }

    package static func isSafeHTTPHostHeader(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 255, !containsHTTPControl(value) else {
            return false
        }
        let forbidden = CharacterSet(charactersIn: "/\\@?#").union(.whitespacesAndNewlines)
        return value.rangeOfCharacter(from: forbidden) == nil
    }

    package static func containsHTTPControl(_ value: String) -> Bool {
        value.unicodeScalars.contains { scalar in
            scalar.value < 0x20 || scalar.value == 0x7f
        }
    }
}

package enum HTTPHopByHopHeaders {
    private static let standardHopByHopHeaders = [
        "Connection",
        "Keep-Alive",
        "Proxy-Connection",
        "TE",
        "Trailer",
        "Transfer-Encoding",
        "Upgrade",
    ]

    package static func sanitizeForwardedRequestHeaders(_ headers: inout HTTPHeaders) {
        let connectionTokens = tokensNamedByConnection(headers)
        removeStandardHeaders(from: &headers)
        headers.remove(name: "Proxy-Authorization")
        for token in connectionTokens {
            headers.remove(name: token)
        }
    }

    package static func sanitizeForwardedResponseHeaders(_ headers: inout HTTPHeaders) {
        let connectionTokens = tokensNamedByConnection(headers)
        removeStandardHeaders(from: &headers)
        headers.remove(name: "Proxy-Authenticate")
        for token in connectionTokens {
            headers.remove(name: token)
        }
    }

    /// True when the request asks for an HTTP/1.1 protocol upgrade
    /// (RFC 9110 §7.8): a non-empty `Upgrade` header plus an `upgrade`
    /// token in `Connection`. WebSocket (`ws://` via an explicit proxy)
    /// is the practical case; the check is deliberately protocol-agnostic.
    package static func isUpgradeRequest(_ head: HTTPRequestHead) -> Bool {
        guard !head.headers["Upgrade"].isEmpty else { return false }
        return tokensNamedByConnection(head.headers).contains {
            $0.caseInsensitiveCompare("upgrade") == .orderedSame
        }
    }

    /// Hop-by-hop sanitization for a request we are *deliberately* relaying
    /// as a protocol upgrade: standard hop-by-hop fields are stripped, but
    /// `Upgrade` is preserved and `Connection: upgrade` is re-issued for the
    /// next hop. Without this carve-out the generic sanitizer strips the
    /// upgrade negotiation and the origin answers with a plain HTTP response.
    package static func sanitizeForwardedUpgradeRequestHeaders(_ headers: inout HTTPHeaders) {
        let upgradeValues = headers["Upgrade"]
        sanitizeForwardedRequestHeaders(&headers)
        for value in upgradeValues {
            headers.add(name: "Upgrade", value: value)
        }
        headers.replaceOrAdd(name: "Connection", value: "upgrade")
    }

    /// Response-side counterpart of
    /// `sanitizeForwardedUpgradeRequestHeaders(_:)` for a `101 Switching
    /// Protocols` head being relayed back to the client.
    package static func sanitizeForwardedUpgradeResponseHeaders(_ headers: inout HTTPHeaders) {
        let upgradeValues = headers["Upgrade"]
        sanitizeForwardedResponseHeaders(&headers)
        for value in upgradeValues {
            headers.add(name: "Upgrade", value: value)
        }
        headers.replaceOrAdd(name: "Connection", value: "upgrade")
    }

    private static func removeStandardHeaders(from headers: inout HTTPHeaders) {
        for name in standardHopByHopHeaders {
            headers.remove(name: name)
        }
    }

    private static func tokensNamedByConnection(_ headers: HTTPHeaders) -> [String] {
        headers["Connection"].flatMap { value in
            value.split(separator: ",").compactMap { raw -> String? in
                let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                return token.isEmpty ? nil : token
            }
        }
    }
}

/// One installation per response. The upstream loop owns its lifetime, even
/// when a pooled connection writes to a client on another loop (#433).
package final class HTTPResponseBackpressureController: Sendable {
    private let clientChannel: Channel
    private let upstreamChannel: Channel
    private let exchange: ProxyExchange?
    private let eventSink: (@Sendable (RuntimeEvent) -> Void)?
    private let observerName = "proxy.http.response.backpressure.\(UUID().uuidString)"
    private let installation: NIOLoopBoundBox<EventLoopFuture<Void>?>

    package init(
        clientChannel: Channel, upstreamChannel: Channel,
        eventSink: (@Sendable (RuntimeEvent) -> Void)?, exchange: ProxyExchange? = nil
    ) {
        self.exchange = exchange
        self.clientChannel = clientChannel
        self.upstreamChannel = upstreamChannel
        self.eventSink = eventSink
        installation = NIOLoopBoundBox(nil, eventLoop: upstreamChannel.eventLoop)
        let added = clientChannel.pipeline.addHandler(name: observerName, building: {
            HTTPResponseClientWritabilityObserver(controller: self)
        })
        installation.value = added
        added.whenFailure { self.report($0, operation: "install", on: self.clientChannel) }
    }

    @discardableResult
    package func write(_ part: HTTPServerResponsePart, flush: Bool) -> EventLoopFuture<Void> {
        let written = flush ? clientChannel.writeAndFlush(part) : clientChannel.write(part)
        if !clientChannel.isWritable, installation.value != nil { setAutoRead(false) }
        let payload = if case .body(let body) = part { body.readableBytes } else { 0 }
        written.whenComplete { result in
            if payload > 0, case .success = result { self.exchange?.received(payload) }
            self.clientWritabilityChanged()
        }
        return written
    }

    /// Follow the response's final write onto the upstream loop. An already completed response removes
    /// its observer before this turn, even when the pooled socket runs on a different loop (#433, #434).
    fileprivate func clientClosed() {
        guard let exchange else { return }
        upstreamChannel.eventLoop.execute {
            if self.installation.value != nil { exchange.responseClientClosed() }
        }
    }

    fileprivate func clientWritabilityChanged() {
        guard clientChannel.isWritable else { return }
        if upstreamChannel.eventLoop.inEventLoop {
            resumeIfNeeded()
        } else {
            upstreamChannel.eventLoop.execute { self.resumeIfNeeded() }
        }
    }

    private func resumeIfNeeded() {
        // A late write or writability notification must not resume a reused connection.
        if installation.value != nil, clientChannel.isWritable { setAutoRead(true) }
    }

    package func complete() {
        guard let added = installation.value else { return }
        installation.value = nil
        // The exchange can end before the client loop even runs the install.
        added.whenSuccess {
            self.clientChannel.pipeline.removeHandler(name: self.observerName).whenFailure {
                self.report($0, operation: "remove", on: self.clientChannel)
            }
        }
        setAutoRead(true)
    }

    private func setAutoRead(_ enabled: Bool) {
        upstreamChannel.setOption(ChannelOptions.autoRead, value: enabled).whenFailure {
            self.report($0, operation: enabled ? "resume" : "pause", on: self.upstreamChannel)
        }
    }

    private func report(_ error: Error, operation: String, on channel: Channel) {
        // Closing a channel tears down its handlers and rejects further options.
        if !channel.isActive, HTTPProxyHandler.isBenignTunnelSetupRace(error) { return }
        eventSink?(RuntimeEvent(
            kind: .connection, event: "streaming.backpressure_failed",
            detail: "operation=\(operation) error=\(error.displayDescription)"
        ))
    }
}

final class HTTPResponseClientWritabilityObserver: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = NIOAny

    private weak var controller: HTTPResponseBackpressureController?

    init(controller: HTTPResponseBackpressureController) {
        self.controller = controller
    }

    func channelInactive(context: ChannelHandlerContext) {
        controller?.clientClosed()
        context.fireChannelInactive()
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        controller?.clientWritabilityChanged()
        context.fireChannelWritabilityChanged()
    }
}
