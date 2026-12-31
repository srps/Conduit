// SPDX-License-Identifier: Apache-2.0
import Darwin
import Foundation
import ConduitShared

@main
enum PMCtl {
    static func main() async {
        signal(SIGPIPE, SIG_IGN)

        let options: Options
        do {
            options = try Options(CommandLine.arguments)
        } catch {
            FileHandle.standardError.write(Data("pmctl: \(error.localizedDescription)\n".utf8))
            printHelp()
            exit(2)
        }

        if options.help {
            printHelp()
            return
        }

        do {
            switch options.command {
            case .diag:
                let bundleURL = try await createDiagnosticsBundle(options)
                print("Wrote diagnostics bundle: \(bundleURL.path)")
            case .events:
                try printEvents(options)
            case .reload:
                print(try await options.session().reload()
                    ? "Reloaded Conduit's settings." : "Read the settings. Conduit is stopped, so they apply when it starts.")
            case .start:
                let started = try await options.session().start()
                print(started.isEmpty ? "The settings turn nothing on." : "Running: \(started.map(\.rawValue).joined(separator: ", ")).")
            case .status:
                let status = try await options.session().status()
                if options.json {
                    try printJSON(status)
                } else {
                    printHuman(status)
                }
            case .stop:
                print(try await options.session().stop()
                    ? "Stopped Conduit." : "Stopped Conduit. It could not save that, so it starts again after a restart. Run pmctl events for the reason.")
            case .test:
                let result = try await options.session().testUpstream(options.name)
                if options.json {
                    try printJSON(result)
                } else {
                    printUpstreamTest(result)
                }
            }
        } catch {
            FileHandle.standardError.write(Data("pmctl \(options.command.rawValue) failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func printHelp() {
        print("""
        pmctl - control a running Conduit

        USAGE:
          pmctl diag [--state-dir <path>] [--socket <path>] [--output <path>]
          pmctl events [--state-dir <path>] [--events-file <path>] [--json] [--follow]
          pmctl reload [--state-dir <path>] [--socket <path>]
          pmctl start [--state-dir <path>] [--socket <path>]
          pmctl status [--state-dir <path>] [--socket <path>] [--json]
          pmctl stop [--state-dir <path>] [--socket <path>]
          pmctl test <upstream> [--state-dir <path>] [--socket <path>] [--json]

        OPTIONS:
          --events-file <path> Explicit events.ndjson path; its previous generation, <path>.1, is read first
          --follow             Keep streaming new events
          --output <path>      Diagnostics bundle directory
          --state-dir <path>  Directory containing control.sock
          --socket <path>     Explicit control socket path
          --json              Print the answer as JSON
          --help, -h          Show this help

        stop turns everything off until the next start, also after the Mac restarts,
        and changes no setting.

        Specify each path option once. For a path starting with a dash, use ./-path.
        An explicit --socket takes precedence over --state-dir.

        ENVIRONMENT:
          PM_CONFIG_DIR       Default state directory when --state-dir is omitted
        """)
    }

    private static func createDiagnosticsBundle(_ options: Options) async throws -> URL {
        let stateDirectory = options.stateDirectory
        let bundleURL = diagnosticsBundleURL(output: options.paths["--output"])
        try FileManager.default.createDirectory(at: bundleURL, withIntermediateDirectories: true)

        var includedFiles: [String] = []
        do {
            let status = try await options.session().status()
            let destinationName = redactedDiagnosticFileName(for: "status.json")
            try writeSanitizedJSON(
                status,
                to: bundleURL.appendingPathComponent(destinationName),
                fileKind: .status
            )
            includedFiles.append(destinationName)
        } catch let error as ControlSessionError {
            // The message names the socket's path, which can name the user, so the bundle gets only the fact.
            FileHandle.standardError.write(Data("pmctl diag: the bundle has no live status. \(error.localizedDescription)\n".utf8))
            let message = "Status unavailable; nothing may be serving the control socket.\n"
            try Data(message.utf8).write(to: bundleURL.appendingPathComponent("status-error.txt"), options: .atomic)
            includedFiles.append("status-error.txt")
        }

        let diagnosticJSONFiles: [(fileName: String, kind: ControlDiagnosticFileKind)] = [
            ("snapshot.json", .snapshot),
            ("ready.json", .ready),
            ("config.json", .config),
            ("platform.json", .platform),
            ("preferences.json", .preferences),
        ]
        for (fileName, kind) in diagnosticJSONFiles {
            let source = stateDirectory.appendingPathComponent(fileName)
            guard FileManager.default.fileExists(atPath: source.path) else { continue }
            let destinationName = redactedDiagnosticFileName(for: fileName)
            try copySanitizedJSON(
                from: source,
                to: bundleURL.appendingPathComponent(destinationName),
                fileKind: kind
            )
            includedFiles.append(destinationName)
        }

        let events = try readEventGenerations(stateDirectory.appendingPathComponent(ControlEventLog.fileName))
        for (data, destinationName) in [
            (events.previous, "events.1.redacted.ndjson"),
            (events.current, redactedDiagnosticFileName(for: ControlEventLog.fileName)),
        ] {
            guard let data else { continue }
            try writeSanitizedNDJSON(data, to: bundleURL.appendingPathComponent(destinationName), fileKind: .events)
            includedFiles.append(destinationName)
        }

        // Recent crash reports, sanitized. Crash evidence otherwise sits
        // unnoticed in DiagnosticReports; a diag bundle that omits it cannot
        // answer "did the daemon crash last week?".
        for report in CrashReportCollector.recentReports(in: CrashReportCollector.defaultDirectory()) {
            guard let raw = try? String(contentsOf: report.url, encoding: .utf8) else { continue }
            let destinationName = redactedDiagnosticFileName(for: report.url.lastPathComponent)
            let sanitized = CrashReportCollector.sanitize(raw)
            try Data(sanitized.utf8).write(
                to: bundleURL.appendingPathComponent(destinationName),
                options: .atomic
            )
            includedFiles.append(destinationName)
        }

        try writeManifest(
            includedFiles: includedFiles.sorted(),
            to: bundleURL.appendingPathComponent("manifest.json")
        )
        return bundleURL
    }

    private static func redactedDiagnosticFileName(for fileName: String) -> String {
        if fileName.hasSuffix(".ndjson") {
            return "\(fileName.dropLast(".ndjson".count)).redacted.ndjson"
        }
        if fileName.hasSuffix(".json") {
            return "\(fileName.dropLast(".json".count)).redacted.json"
        }
        return "\(fileName).redacted"
    }

    private static func printEvents(_ options: Options) throws {
        let fileURL = options.paths["--events-file"].map { URL(fileURLWithPath: $0) }
            ?? options.stateDirectory.appendingPathComponent(ControlEventLog.fileName)
        var readState = EventReadState()
        try printAvailableEvents(from: fileURL, state: &readState, asJSON: options.json)

        guard options.follow else { return }
        while true {
            Thread.sleep(forTimeInterval: 0.5)
            try printAvailableEvents(from: fileURL, state: &readState, asJSON: options.json)
        }
    }

    private static func printJSON<T: Encodable>(_ value: T) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([0x0A]))
    }

    private static func writeSanitizedJSON<T: Encodable>(
        _ value: T,
        to destination: URL,
        fileKind: ControlDiagnosticFileKind
    ) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        let sanitized = try ControlDiagnostics.sanitizedJSONData(from: data, fileKind: fileKind)
        try sanitized.write(to: destination, options: .atomic)
    }

    private static func printHuman(_ status: ControlRuntimeSnapshot) {
        let metrics = status.metrics
        print("Conduit")
        print("  profile       : \(status.profileName)")
        print("  settings      : revision \(status.stamp.configRevision.rawValue)")
        print("  state         : \(status.proxyState.rawValue)")
        print("  health        : \(status.healthSummary)")
        print("  upstream      : \(status.activeUpstream ?? "-")")
        print("  direct mode   : \(status.isDirectMode ? "yes" : "no") (\(status.directModeCause.rawValue))")
        print("  proxy         : \(endpoint(status.bindings.proxy))")
        print("  socks         : \(endpoint(status.bindings.socks))")
        print("  dns           : \(status.dnsRunState.rawValue) \(endpoint(status.bindings.dns))")
        print("  tunnels       : \(status.tunnelsRunState.rawValue) active=\(status.tunnelActiveCount.rawValue) sessions=\(status.tunnelSessionCount.rawValue)")
        print("  connections   : open=\(metrics.openConnections.rawValue) inbound=\(metrics.inboundConnections.rawValue)")
        print("  requests      : handled=\(metrics.requestsHandled.rawValue) failed=\(metrics.failedRequests.rawValue)")
        for (name, error) in [("proxy", status.proxyError), ("dns", status.dnsError), ("tunnels", status.tunnelsError)] {
            if let error { print("  \(name) error".padding(toLength: 16, withPad: " ", startingAt: 0) + ": \(error)") }
        }
    }

    private static func printUpstreamTest(_ result: ControlUpstreamProbe) {
        let status = result.reachable ? "reachable" : "unreachable"
        print("\(result.name) (\(result.endpoint)): \(status), latency=\(result.latencyMilliseconds.rawValue)ms")
    }

    private static func printAvailableEvents(
        from fileURL: URL,
        state: inout EventReadState,
        asJSON: Bool
    ) throws {
        // The previous generation first: together they are the stream in order, and a rotation between two reads
        // moves the lines not yet printed into it.
        let generations = try readEventGenerations(fileURL)
        let data = (generations.previous ?? Data()) + (generations.current ?? Data())
        let chunk: Data
        if !state.lastData.isEmpty, data.starts(with: state.lastData) {
            chunk = Data(data.dropFirst(state.lastData.count))
        } else {
            let lines = String(decoding: data, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true)
            let startIndex: Int
            if let lastPrintedLine = state.lastPrintedLine,
               let matchIndex = lines.lastIndex(of: Substring(lastPrintedLine)) {
                startIndex = lines.index(after: matchIndex)
            } else {
                startIndex = lines.startIndex
            }
            let newLines = lines[startIndex...]
            chunk = Data((newLines.joined(separator: "\n") + (newLines.isEmpty ? "" : "\n")).utf8)
        }
        state.lastData = data
        guard !chunk.isEmpty else { return }

        let text = String(decoding: chunk, as: UTF8.self)
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines {
            let line = String(line)
            try printEventLine(line, asJSON: asJSON)
            state.lastPrintedLine = line
        }
    }

    private static func printEventLine(_ line: String, asJSON: Bool) throws {
        if asJSON {
            print(line)
            fflush(stdout)
            return
        }

        let event = try eventDecoder.decode(ControlRuntimeEvent.self, from: Data(line.utf8))
        print(event.humanDescription)
        fflush(stdout)
    }

    /// Decoder for `events.ndjson` lines produced by `RuntimeEventFileWriter`.
    /// Pinned to `.secondsSince1970` to match the canonical encoder used on
    /// the daemon side (`ProxyKernel/Support/CanonicalJSON.swift`). Without
    /// this override, plain `JSONDecoder()` interprets the file's `timestamp`
    /// fields as Apple reference-date Doubles, shifting every event by ~31
    /// years in `pmctl events --follow` (Unix epoch is 978307200 s after
    /// Apple's reference). pmctl can't import `ProxyKernel` (cross-target),
    /// so the strategy is configured inline; a single-line wrinkle is
    /// cheaper than a new dependency.
    private static let eventDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }()

    private static func endpoint(_ bound: ControlEndpoint?) -> String {
        guard let host = bound?.host, let port = bound?.port else { return "-" }
        return "\(host):\(port.rawValue)"
    }

    private static func diagnosticsBundleURL(output: String?) -> URL {
        if let output {
            return URL(fileURLWithPath: output, isDirectory: true)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "\(ControlDiagnostics.defaultBundlePrefix)-\(formatter.string(from: Date()))"
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    private static func copySanitizedJSON(
        from source: URL,
        to destination: URL,
        fileKind: ControlDiagnosticFileKind
    ) throws {
        let data = try Data(contentsOf: source)
        do {
            let sanitized = try ControlDiagnostics.sanitizedJSONData(from: data, fileKind: fileKind)
            try sanitized.write(to: destination, options: .atomic)
        } catch {
            let sanitized = ControlDiagnostics.sanitizeString(String(decoding: data, as: UTF8.self))
            try Data(sanitized.utf8).write(to: destination, options: .atomic)
        }
    }

    /// How many times `readEventGenerations` reads the pair before it gives up on a writer that keeps rotating.
    private static let eventGenerationReadAttempts = 4

    /// `events.ndjson.1` and `events.ndjson` as one rotation left them, nil for a file that is not there. A rotation
    /// between the two reads would pair the generation before it with the one after it and lose the file it renamed,
    /// so the pair is read again until neither file was replaced during the read.
    private static func readEventGenerations(_ fileURL: URL) throws -> (previous: Data?, current: Data?) {
        let previousURL = ControlEventLog.previousGeneration(of: fileURL)
        for _ in 0..<eventGenerationReadAttempts {
            let before = (fileNumber(previousURL), fileNumber(fileURL))
            let previous = try read(previousURL), current = try read(fileURL)
            guard case .settled(let previousData) = previous, case .settled(let currentData) = current,
                  (fileNumber(previousURL), fileNumber(fileURL)) == before else { continue }
            return (previousData, currentData)
        }
        throw CocoaError(.fileReadUnknown, userInfo: [
            NSLocalizedDescriptionKey: "\(fileURL.lastPathComponent) rotated during each of \(eventGenerationReadAttempts) reads; run the command again",
        ])
    }

    private static func fileNumber(_ url: URL) -> UInt64? {
        var info = stat()
        return lstat(url.path, &info) == 0 ? UInt64(info.st_ino) : nil
    }

    private enum GenerationRead {
        /// The file's bytes, or nil when no file was there.
        case settled(Data?)
        /// The file was renamed away between the check and the read.
        case vanished
    }

    private static func read(_ url: URL) throws -> GenerationRead {
        guard FileManager.default.fileExists(atPath: url.path) else { return .settled(nil) }
        do {
            return .settled(try Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            return .vanished
        }
    }

    private static func writeSanitizedNDJSON(
        _ source: Data,
        to destination: URL,
        fileKind: ControlDiagnosticFileKind
    ) throws {
        let text = String(decoding: source, as: UTF8.self)
        let lines = try text.split(separator: "\n", omittingEmptySubsequences: true).map { line -> String in
            let data = Data(line.utf8)
            if let object = try? JSONSerialization.jsonObject(with: data) {
                let sanitized = ControlDiagnostics.sanitizedJSONObject(object, fileKind: fileKind)
                let sanitizedData = try JSONSerialization.data(withJSONObject: sanitized, options: [.sortedKeys])
                return String(decoding: sanitizedData, as: UTF8.self)
            }
            return ControlDiagnostics.sanitizeString(String(line))
        }
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: destination, options: .atomic)
    }

    private static func writeManifest(
        includedFiles: [String],
        to destination: URL
    ) throws {
        let manifest: [String: Any] = [
            "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "stateDirectory": "<redacted>",
            "stateDirectoryRedacted": true,
            "includedFiles": includedFiles,
            "tool": "pmctl diag",
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: destination, options: .atomic)
    }

}

private enum Command: String {
    case diag, events, reload, start, status, stop, test
}

private struct Options {
    let command: Command
    let name: String
    private(set) var paths: [String: String] = [:]
    private(set) var json = false
    private(set) var follow = false
    private(set) var help = false

    init(_ args: [String]) throws {
        var words = args.dropFirst().makeIterator()
        var positionals: [String] = []
        while let word = words.next() {
            switch word {
            case "--events-file", "--output", "--state-dir", "--socket":
                guard paths[word] == nil else { throw UsageError("Specify \(word) only once.") }
                guard let path = words.next(), !path.hasPrefix("-"),
                      !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw UsageError("\(word) requires a path. Use ./-path for a name starting with a dash.")
                }
                paths[word] = path
            case "--help", "-h": help = true
            case "--json": json = true
            case "--follow": follow = true
            default:
                guard !word.hasPrefix("--") else { throw UsageError("Unknown option: \(word)") }
                positionals.append(word)
            }
        }
        let verb = positionals.first ?? "status"
        guard let command = Command(rawValue: verb) else {
            throw UsageError("Unknown command: \(verb)")
        }
        self.command = command
        name = positionals.dropFirst().joined(separator: " ")
        guard !help else { return }
        if command == .test {
            guard !name.isEmpty else { throw UsageError("Missing upstream name.") }
        } else {
            guard positionals.count <= 1 else { throw UsageError("Unexpected argument after \(verb).") }
        }
    }

    func session() throws -> ControlSession {
        try ControlSession(socketPath: paths["--socket"] ?? ControlSocket.path(in: stateDirectory))
    }

    var stateDirectory: URL {
        if let value = paths["--state-dir"] ?? ProcessInfo.processInfo.environment["PM_CONFIG_DIR"],
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Conduit", isDirectory: true)
    }
}

private struct UsageError: LocalizedError {
    let errorDescription: String?

    init(_ message: String) {
        errorDescription = message
    }
}

private struct EventReadState {
    var lastData = Data()
    var lastPrintedLine: String?
}
