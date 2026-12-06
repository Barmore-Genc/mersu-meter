import Foundation

/// Print mode prints the plan limits Claude Code received with its own request
/// as `rate_limit_info` on the stream-json output, which is the only way to read
/// them outside an interactive session. Each probe spends one small request.
enum ClaudeProbe {
    private static let store = ProbeStore()

    static func read(cli: String, timeout: TimeInterval = 90) async -> ProviderReading? {
        if let recent = store.recent(within: 30) { return recent }

        let command = "'\(cli)' -p ok --output-format stream-json --verbose --no-session-persistence"
        let data = await Task.detached(priority: .utility) { try? runShell(command, timeout: timeout) }.value
        let reading = data.flatMap(parse)
        store.record(reading)
        return reading
    }

    static func parse(_ data: Data) -> ProviderReading? {
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard let root = jsonObject(Data(line)),
                  let info = root["rate_limit_info"] as? [String: Any],
                  let windows = info["unifiedWindows"] as? [String: Any] else { continue }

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
            guard !readings.isEmpty else { continue }
            return ProviderReading(windows: readings, capturedAt: Date(), source: "Claude Code")
        }
        return nil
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
