import Foundation

/// Print mode prints the plan limits Claude Code received with its own request
/// as `rate_limit_info` on the stream-json output, which is the only way to read
/// them outside an interactive session. Each probe spends one small request.
enum ClaudeProbe {
    enum Outcome {
        case reading(ProviderReading)
        case failure(String)
    }

    /// The last good event stays on disk, so a failed probe shows the numbers
    /// from before with their age instead of an empty panel.
    static var cacheFile: URL { Paths.support.appendingPathComponent("claude-probe.json") }

    private static let store = ProbeStore()

    static func read(cli: String, timeout: TimeInterval = 90) async -> Outcome {
        if let recent = store.recent(within: 30) { return .reading(recent) }

        let command = "'\(cli)' -p ok --output-format stream-json --verbose --no-session-persistence"
        let data = await Task.detached(priority: .utility) { try? runShell(command, timeout: timeout) }.value

        guard let data else {
            store.record(nil)
            return .failure("Claude Code did not answer.")
        }
        if let event = event(in: data), let reading = parse(event) {
            try? event.write(to: cacheFile, options: .atomic)
            store.record(reading)
            return .reading(reading)
        }
        store.record(nil)
        if isSignedOut(data) {
            return .failure("Claude Code is not signed in. Run claude auth login.")
        }
        return .failure("Claude Code did not report plan limits.")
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

    func record(_ reading: ProviderReading?) {
        lock.lock()
        defer { lock.unlock() }
        lastAttempt = Date()
        lastReading = reading
    }
}
