// SPDX-License-Identifier: Apache-2.0
import ConduitShared
import Foundation
import NIOCore
import ProxyKernel

/// Fetches a PAC file served over plain `http://`, for `CFPACEvaluator.init(insecureFetcher:)`. App Transport Security refuses such
/// a URL to URLSession, and `ProxyPAC` starts no process, so both hosts of the runtime pass this in: a PAC address that works in the
/// app works in the daemon.
package enum CurlPACFetcher {
    /// Ceiling on a fetched PAC document. A PAC is JavaScript evaluated on every routing decision, so an unbounded fetch hands an
    /// arbitrary-sized script to the hot path; exceeding the ceiling fails the fetch rather than truncating it.
    package static let maxOutputBytes = PACFetchLimits.maxScriptBytes

    private static let maximumRedirects = 10
    /// Before the redirect's URL, on the line after the document.
    private static let redirectMarker = "conduit-redirect:"
    /// Room for the marker and the redirect's URL beside a document of `maxOutputBytes`.
    private static let redirectBytes = 8 * 1024
    private static let timeLimit: Duration = .seconds(15)
    /// How long a found address waits for one of the other family, whose lookup can wait for DNS over HTTPS when the name has none.
    private static let otherFamilyGrace: TimeAmount = .milliseconds(250)

    /// Fetches through curl, never through Conduit's own proxy. While `proxyAddresses` is active, each plaintext host is reached at
    /// the address it gives, a redirect's included, and a host without one ends the fetch (decision 0085).
    @Sendable
    package static func fetch(_ url: URL, _ proxyAddresses: ProxyAddressLookup?) async throws -> String {
        guard url.user == nil, url.password == nil else {
            throw PACResolverError.fetchFailed("PAC URLs must not contain embedded credentials.")
        }
        guard let proxyAddresses, proxyAddresses.isActive else {
            return try await run(["--location", "--max-time", "15"], url, atMost: maxOutputBytes)
        }
        let deadline = ContinuousClock.now + timeLimit
        var next = url
        for _ in 0...maximumRedirects {
            var arguments = ["--write-out", "\n\(redirectMarker)%{redirect_url}"]
            if next.scheme?.lowercased() == "http" { arguments += try await pinned(next, proxyAddresses, within: deadline - .now) }
            let left = (deadline - .now).components.seconds
            guard left > 0 else { throw PACResolverError.fetchFailed("The PAC server took longer than 15 seconds.") }
            let output = try await run(arguments + ["--max-time", String(left)], next, atMost: maxOutputBytes + redirectBytes)
            guard let mark = output.range(of: redirectMarker, options: .backwards) else {
                throw PACResolverError.fetchFailed("curl did not report the response.")
            }
            guard output[..<mark.lowerBound].utf8.count <= maxOutputBytes + 1 else { // The line break before the marker.
                throw PACResolverError.fetchFailed("PAC script exceeds the \(maxOutputBytes)-byte limit.")
            }
            let redirect = output[mark.upperBound...]
            if redirect.isEmpty { return output[..<mark.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines) }
            guard let target = URL(string: String(redirect)), ["http", "https"].contains(target.scheme?.lowercased()),
                  target.user == nil, target.password == nil else {
                throw PACResolverError.fetchFailed("The PAC server redirects to an address Conduit does not follow.")
            }
            next = target
        }
        throw PACResolverError.fetchFailed("The PAC server redirects more than \(maximumRedirects) times.")
    }

    private static func pinned(_ url: URL, _ proxyAddresses: ProxyAddressLookup, within limit: Duration) async throws -> [String] {
        guard let host = url.host, !host.isEmpty else { throw PACResolverError.invalidURL }
        if IPAddressSyntax.isLiteral(host) { return [] }
        let budget = min(.nanoseconds(Int64(limit / .nanoseconds(1))), ProxyAddressLookup.budget)
        let lookups = [AF_INET, AF_INET6].map { family in
            Task { try await proxyAddresses.addresses(of: host, family: family, within: budget) }
        }
        let (answers, answer) = AsyncStream.makeStream(of: (index: Int, result: Result<[String], any Error>).self)
        for (index, lookup) in lookups.enumerated() {
            Task { answer.yield((index, await lookup.result)) }
        }
        var found: [[String]] = [[], []]
        var ended = 0
        for await (index, result) in answers {
            ended += 1
            found[index] = (try? result.get()) ?? []
            if !found[index].isEmpty, ended == 1 {
                let other = await ProxyAddressLookup.result(of: lookups[1 - index], by: .now() + otherFamilyGrace)
                found[1 - index] = (try? other?.get()) ?? []
            }
            if ended == 2 || !found[index].isEmpty { break }
        }
        let addresses = found[0] + found[1].map { "[\($0)]" }
        guard !addresses.isEmpty else {
            // Both have ended.
            let reason: String = if case .failure(let error) = await lookups[0].result { (error as? ProxyAddressLookup.Failure)?.rawValue ?? error.displayDescription } else { "no_address" }
            throw PACResolverError.fetchFailed("No trusted DNS server gave the PAC server's address (\(reason)).")
        }
        return ["--resolve", "\(host):\(url.port ?? 80):\(addresses.joined(separator: ","))"]
    }

    private static func run(_ options: [String], _ url: URL, atMost limit: Int) async throws -> String {
        try await Task.detached(priority: .utility) {
            let result: CommandResult
            do {
                result = try CommandRunner.run(
                    launchPath: "/usr/bin/curl",
                    arguments: [
                        "--silent", "--show-error", "--fail",
                        // The PAC decides how the proxy routes; fetching it through that proxy sends the request around the loop.
                        "--noproxy", "*",
                    ] + options + [url.absoluteString],
                    maxOutputBytes: limit
                )
            } catch let error as CommandRunnerError {
                // One error type for every failure on this path.
                throw PACResolverError.fetchFailed(error.localizedDescription)
            }
            guard result.exitCode == 0 else {
                let message = [result.standardError, result.standardOutput].filter { !$0.isEmpty }.joined(separator: " | ")
                throw PACResolverError.fetchFailed(message.isEmpty ? "curl exited with code \(result.exitCode)." : message)
            }
            return result.standardOutput
        }.value
    }
}
