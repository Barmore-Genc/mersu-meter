import Foundation

/// Print mode prints the plan limits Claude Code received with its own request
/// as `rate_limit_info` on the stream-json output, which is the only way to read
/// them outside an interactive session. Each probe spends one small request.
enum ClaudeProbe {
    enum Outcome {
        case reading(ProviderReading)
        /// The CLI works, but cannot be read right now, like a signed-out one.
        case failure(String)
        /// This CLI cannot answer at all, so another copy is worth trying.
        case unsupported(String)
    }

    /// The last good event stays on disk, so a failed probe shows the numbers
    /// from before with their age instead of an empty panel.
    static var cacheFile: URL { Paths.support.appendingPathComponent("claude-probe.json") }

    private static let store = ProbeStore()

    /// How stale a reading may get before a background refresh spends a request
    /// on a new one. A handful of tiny requests an hour keeps the menu bar close
    /// enough behind a shared plan that it warns before Claude does.
    static let backgroundInterval: TimeInterval = 300

    static func backgroundProbeDue() -> Bool {
        guard let since = store.secondsSinceLastAttempt() else { return true }
        return since >= backgroundInterval
    }

    private static let choiceLock = NSLock()
    private static var chosenCLI: String?

    static var workingCLI: String? {
        choiceLock.lock()
        defer { choiceLock.unlock() }
        return chosenCLI
    }

    /// Picks a copy of the CLI once, at launch, and stays with it. When one cannot
    /// answer at all, the next candidate is tried in the same pass.
    static func usingBestCLI() async -> Outcome {
        if let chosen = workingCLI { return await read(cli: chosen) }

        let candidates = CLI.candidates()
        guard !candidates.isEmpty else {
            Log.warn("probe: no Claude Code CLI on this Mac")
            store.record(nil)
            return .unsupported("Claude Code was not found on this Mac. Install the Claude Code CLI, then press refresh.")
        }

        for candidate in candidates {
            Log.info("probe: trying \(candidate)")
            let outcome = await read(cli: candidate)
            switch outcome {
            case .reading, .failure:
                choose(candidate)
                return outcome
            case .unsupported(let reason):
                Log.warn("probe: \(candidate) cannot answer, next CLI. \(reason)")
            }
        }
        return .unsupported("No Claude Code CLI on this Mac could report usage. Update Claude Code, then press refresh.")
    }

    private static func choose(_ path: String) {
        choiceLock.lock()
        chosenCLI = path
        choiceLock.unlock()
        Log.info("probe: staying with \(path)")
    }

    static func read(cli: String, timeout: TimeInterval = 90) async -> Outcome {
        if let recent = store.recent(within: 30) {
            Log.info("probe: reusing the answer from a moment ago")
            return .reading(recent)
        }

        let command = "'\(cli)' -p ok --output-format stream-json --verbose --no-session-persistence 2>&1"
        let started = Date()
        let result = await Task.detached(priority: .utility) { try? runCommand(command, timeout: timeout) }.value

        guard let result else {
            store.record(nil)
            Log.error("probe: could not start \(cli)")
            return .unsupported("could not start")
        }
        Log.info("probe: exit \(result.status), \(result.data.count) bytes in \(seconds(since: started))")

        if let event = event(in: result.data), let reading = parse(event) {
            try? event.write(to: cacheFile, options: .atomic)
            store.record(reading)
            let summary = reading.windows.map { "\($0.short) \(Int(($0.used * 100).rounded()))%" }
            Log.info("probe: limits \(summary.joined(separator: ", "))")
            return .reading(reading)
        }

        store.record(nil)
        if isSignedOut(result.data) {
            Log.warn("probe: no rate_limit_info, Claude Code says it is not logged in")
            return .failure("Claude Code is not signed in. Run claude auth login.")
        }
        if result.status != 0 {
            return .unsupported("exit \(result.status), \(stderrText(result.data))")
        }
        Log.warn("probe: no rate_limit_info. \(stderrText(result.data))")
        return .failure("Claude Code did not report plan limits.")
    }

    /// stderr goes into the same stream, so a failed run explains itself.
    private static func stderrText(_ data: Data) -> String {
        let lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.hasPrefix("{") && $0.count > 8 }
        guard !lines.isEmpty else { return "Nothing on stderr." }
        return String(lines.prefix(3).joined(separator: " | ").prefix(300))
    }

    /// Drops everything the probe remembers, so turning Claude Code off does not
    /// leave numbers behind to show when it comes back on.
    static func forget() {
        choiceLock.lock()
        chosenCLI = nil
        choiceLock.unlock()
        store.record(nil)
        try? FileManager.default.removeItem(at: cacheFile)
    }

    static func lastReading() -> ProviderReading? {
        guard let data = try? Data(contentsOf: cacheFile) else { return nil }
        return parse(data, capturedAt: modificationDate(cacheFile))
    }

    private static func event(in data: Data) -> Data? {
        data.split(separator: UInt8(ascii: "\n")).first { line in
            String(decoding: line, as: UTF8.self).contains("\"rate_limit_info\"")
        }
    }

    private static func isSignedOut(_ data: Data) -> Bool {
        String(decoding: data, as: UTF8.self).contains("Not logged in")
    }

    private static func parse(_ data: Data, capturedAt: Date? = nil) -> ProviderReading? {
        guard let root = jsonObject(data),
              let info = root["rate_limit_info"] as? [String: Any],
              let windows = info["unifiedWindows"] as? [String: Any] else { return nil }

        var readings: [UsageWindow] = []
        for spec in ClaudeLimits.specs {
            guard let bucket = windows[spec.key] as? [String: Any],
                  let utilization = number(bucket["utilization"]) else { continue }
            readings.append(UsageWindow(
                id: spec.key,
                short: spec.short,
                label: spec.label,
                used: clamp01(utilization),
                resetsAt: timestamp(bucket["resetsAt"]),
                period: spec.period
            ))
        }
        guard !readings.isEmpty else { return nil }
        return ProviderReading(windows: readings, capturedAt: capturedAt ?? Date(), source: "Claude Code")
    }
}

/// Keeps a probe for a few seconds so opening the panel and then pressing
/// refresh does not spend a second request.
private final class ProbeStore: @unchecked Sendable {
    private let lock = NSLock()
    private var lastAttempt: Date?
    private var lastReading: ProviderReading?

    func recent(within seconds: TimeInterval) -> ProviderReading? {
        lock.lock()
        defer { lock.unlock() }
        guard let lastAttempt, Date().timeIntervalSince(lastAttempt) < seconds else { return nil }
        return lastReading
    }

    func secondsSinceLastAttempt() -> TimeInterval? {
        lock.lock()
        defer { lock.unlock() }
        guard let lastAttempt else { return nil }
        return Date().timeIntervalSince(lastAttempt)
    }

    func record(_ reading: ProviderReading?) {
        lock.lock()
        defer { lock.unlock() }
        lastAttempt = Date()
        lastReading = reading
    }
}
