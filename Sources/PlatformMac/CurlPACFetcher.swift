// SPDX-License-Identifier: Apache-2.0
import Foundation
import ProxyKernel

/// Fetches a PAC file served over plain `http://`, for `CFPACEvaluator.init(insecureFetcher:)`. App Transport Security refuses such
/// a URL to URLSession, and `ProxyPAC` starts no process, so both hosts of the runtime pass this in: a PAC address that works in the
/// app works in the daemon.
package enum CurlPACFetcher {
    /// Ceiling on a fetched PAC document. A PAC is JavaScript evaluated on every routing decision, so an unbounded fetch hands an
    /// arbitrary-sized script to the hot path; exceeding the ceiling fails the fetch rather than truncating it.
    package static let maxOutputBytes = PACFetchLimits.maxScriptBytes

    /// Fetches through curl, never through Conduit's own proxy.
    @Sendable
    package static func fetch(_ url: URL) async throws -> String {
        guard url.user == nil, url.password == nil else {
            throw PACResolverError.fetchFailed("PAC URLs must not contain embedded credentials.")
        }
        return try await Task.detached(priority: .utility) {
            let result: CommandResult
            do {
                result = try CommandRunner.run(
                    launchPath: "/usr/bin/curl",
                    arguments: [
                        "--silent", "--show-error", "--location", "--fail", "--max-time", "15",
                        // The PAC decides how the proxy routes; fetching it through that proxy sends the request around the loop.
                        "--noproxy", "*",
                        url.absoluteString,
                    ],
                    maxOutputBytes: maxOutputBytes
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
