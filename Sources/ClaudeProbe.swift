import Foundation

/// Reads the plan limits Claude Code reports about itself. Its `/usage` command is
/// local: Claude Code answers it from its own signed-in session and the text it
/// prints never went to a model, so a reading costs nothing. Only the CLI copies
/// that print no limits from `/usage` fall back to a print-mode request, which
/// does count as usage, and that fallback runs only when someone asks.
enum ClaudeProbe {
    enum Outcome {
        case reading(ProviderReading)
        /// The CLI works, but cannot be read right now, like a signed-out one.
        case failure(String)
        /// This CLI cannot answer at all, so another copy is worth trying.
        case unsupported(String)
    }

    /// The last good reading stays on disk, so a failed probe shows the numbers
    /// from before with their age instead of an empty panel.
    static var cacheFile: URL { Paths.support.appendingPathComponent("claude-probe.json") }

    private static let store = ProbeStore()

    /// How stale a reading may get before a background refresh runs `/usage` again.
    static let backgroundInterval: TimeInterval = 300

    static func backgroundProbeDue() -> Bool {
        guard let since = store.secondsSinceLastAttempt() else { return true }
        return since >= backgroundInterval
    }

    private static let choiceLock = NSLock()
    private static var chosenCLI: String?

    /// A copy that treats `/usage` as a prompt answers it with a model turn, which
    /// is the one thing this must never do from the background.
    private static let chargeLock = NSLock()
    private static var usageCharges = false

    private static var usageHasBeenCharged: Bool {
        chargeLock.lock()
        defer { chargeLock.unlock() }
        return usageCharges
    }

    private static func noteUsageCharge() {
        chargeLock.lock()
        usageCharges = true
        chargeLock.unlock()
    }

    static var workingCLI: String? {
        choiceLock.lock()
        defer { choiceLock.unlock() }
        return chosenCLI
    }

    /// Picks a copy of the CLI once, at launch, and stays with it. When one cannot
    /// answer at all, the next candidate is tried in the same pass.
    ///
    /// `paying` allows the print-mode request that spends a little of the plan,
    /// which is the only way to read a CLI too old for `/usage` to print limits.
    static func usingBestCLI(paying: Bool = false) async -> Outcome {
        if let chosen = workingCLI { return await read(cli: chosen, paying: paying) }

        let candidates = CLI.candidates()
        guard !candidates.isEmpty else {
            Log.warn("probe: no Claude Code CLI on this Mac")
            store.record(nil)
            return .unsupported("Claude Code was not found on this Mac. Install the Claude Code CLI, then press refresh.")
        }

        for candidate in candidates {
            Log.info("probe: trying \(candidate)")
            let outcome = await read(cli: candidate, paying: paying)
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

    static func read(cli: String, paying: Bool = false, timeout: TimeInterval = 90) async -> Outcome {
        if let recent = store.recent(within: 30) {
            Log.info("probe: reusing the answer from a moment ago")
            return .reading(recent)
        }

        if usageHasBeenCharged {
            guard paying else {
                store.record(nil)
                Log.warn("claude: not asking, this copy of Claude Code charges for /usage")
                return .failure("This copy of Claude Code spends a message for every reading, so Meter asks only when you press refresh.")
            }
            return await readPrintMode(cli: cli, timeout: timeout)
        }

        let free = await readUsage(cli: cli, timeout: timeout)
        switch free {
        case .reading:
            return free
        case .failure(let reason):
            // The CLI answered, it just has nothing to say about limits right now.
            // A print-mode request would spend a message for the same answer.
            store.record(nil)
            Log.warn("probe: /usage reported no limits. \(reason)")
            return .failure(reason)
        case .unsupported(let reason):
            guard paying else {
                store.record(nil)
                Log.warn("probe: /usage could not report limits, not spending a message. \(reason)")
                return .failure("Claude Code's /usage reported no plan limits. Press refresh to ask it directly.")
            }
            Log.info("probe: /usage could not report limits, asking with a print-mode request. \(reason)")
            return await readPrintMode(cli: cli, timeout: timeout)
        }
    }

    /// `/usage` prints the same lines the interactive panel shows:
    ///
    ///     Current session: 2% used · resets Oct 12 at 7:10pm (Australia/Sydney)
    ///     Current week (all models): 48% used · resets Oct 14 at 5pm (Australia/Sydney)
    ///
    /// The envelope around it says `num_turns: 0` and `total_cost_usd: 0`, which
    /// is what makes this free to run as often as the meter likes.
    private static func readUsage(cli: String, timeout: TimeInterval) async -> Outcome {
        let command = "'\(cli)' -p \"/usage\" --no-session-persistence --output-format json 2>&1"
        let started = Date()
        var result = await run(command + " --safe-mode", timeout: timeout)
        // `--safe-mode` arrived after `/usage` did, so an older copy needs a second
        // try without it before it is written off.
        if let output = result, output.status != 0, mentionsSafeMode(output.data) {
            Log.info("usage: \(cli) does not know --safe-mode, trying without it")
            result = await run(command, timeout: timeout)
        }

        guard let result else {
            Log.error("usage: could not start \(cli)")
            return .unsupported("could not start")
        }
        Log.info("usage: exit \(result.status), \(result.data.count) bytes in \(seconds(since: started))")

        guard let envelope = resultEnvelope(in: result.data) else {
            if isSignedOut(result.data) {
                Log.warn("usage: Claude Code says it is not logged in")
                return .failure("Claude Code is not signed in. Run claude auth login.")
            }
            return .unsupported(result.status == 0 ? "printed no result" : "exit \(result.status), \(stderrText(result.data))")
        }

        let text = envelope["result"] as? String ?? ""
        let isError = envelope["is_error"] as? Bool ?? false
        let turns = number(envelope["num_turns"]) ?? 0
        let cost = number(envelope["total_cost_usd"]) ?? 0
        let local = envelope["local_command"] as? String
        Log.info("usage: \(isError ? "error" : "ok"), \(local.map { "handled as \($0)" } ?? "not a local command"), \(Int(turns)) turns, \(dollars(cost))")
        if turns > 0 {
            Log.warn("usage: this copy sent /usage through a model, so it will not run in the background")
            noteUsageCharge()
        }

        if !isError, let reading = parseUsage(text) {
            remember(reading)
            return .reading(reading)
        }
        if isError {
            if isSignedOut(Data(text.utf8)) {
                return .failure("Claude Code is not signed in. Run claude auth login.")
            }
            return .failure(text.isEmpty ? "Claude Code could not report plan limits." : String(text.prefix(300)))
        }
        Log.warn("usage: no plan limits in the output. \(String(text.prefix(200)))")
        return .unsupported("/usage printed no plan limits on this copy")
    }

    /// One small request, which counts as usage. Print mode prints the plan limits
    /// Claude Code received with its own request as `rate_limit_info`.
    private static func readPrintMode(cli: String, timeout: TimeInterval) async -> Outcome {
        let command = "'\(cli)' -p ok --output-format stream-json --verbose --no-session-persistence 2>&1"
        let started = Date()
        let result = await run(command, timeout: timeout)

        guard let result else {
            store.record(nil)
            Log.error("probe: could not start \(cli)")
            return .unsupported("could not start")
        }
        Log.info("probe: exit \(result.status), \(result.data.count) bytes in \(seconds(since: started))")

        if let event = event(in: result.data), let reading = parseEvent(event) {
            remember(reading)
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

    private static func run(_ command: String, timeout: TimeInterval) async -> (data: Data, status: Int32)? {
        await Task.detached(priority: .utility) {
            try? runCommand(command, timeout: timeout, environment: probeEnvironment)
        }.value
    }

    /// A parent Claude Code session leaves markers in the environment that make a
    /// child believe it is one of them, and the status line colours its output
    /// when it is a terminal, which the JSON is not.
    private static var probeEnvironment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "CLAUDE_CODE_CHILD_SESSION")
        environment.removeValue(forKey: "CLAUDECODE")
        environment["NO_COLOR"] = "1"
        return environment
    }

    private static func remember(_ reading: ProviderReading) {
        store.record(reading)
        if let data = try? JSONEncoder().encode(reading) {
            try? data.write(to: cacheFile, options: .atomic)
        }
    }

    /// Drops everything the probe remembers, so turning Claude Code off does not
    /// leave numbers behind to show when it comes back on.
    static func forget() {
        choiceLock.lock()
        chosenCLI = nil
        choiceLock.unlock()
        chargeLock.lock()
        usageCharges = false
        chargeLock.unlock()
        store.record(nil)
        try? FileManager.default.removeItem(at: cacheFile)
    }

    static func lastReading() -> ProviderReading? {
        guard let data = try? Data(contentsOf: cacheFile) else { return nil }
        if let reading = try? JSONDecoder().decode(ProviderReading.self, from: data) {
            return reading
        }
        // A file written before `/usage`: the raw `rate_limit_info` event.
        return parseEvent(data, capturedAt: modificationDate(cacheFile))
    }

    // MARK: - Parsing

    static func parseUsage(_ text: String, capturedAt: Date = Date()) -> ProviderReading? {
        var windows: [UsageWindow] = []
        for line in text.split(separator: "\n") {
            guard let (name, used) = usageLine(String(line)), let limit = limit(named: name) else { continue }
            windows.append(UsageWindow(
                id: limit.id,
                short: limit.short,
                label: limit.label,
                used: used,
                resetsAt: resetDate(in: String(line)),
                period: limit.period
            ))
        }
        guard !windows.isEmpty else { return nil }
        return ProviderReading(windows: windows, capturedAt: capturedAt, source: "Claude Code")
    }

    private static func usageLine(_ line: String) -> (name: String, used: Double)? {
        guard line.hasPrefix("Current"), let colon = line.firstIndex(of: ":") else { return nil }
        let name = String(line[line.startIndex..<colon])
        let rest = line[line.index(after: colon)...]
        guard let percent = rest.firstIndex(of: "%") else { return nil }
        // Anything after the number, like `used`, belongs to the caption.
        guard rest[percent...].dropFirst().trimmingCharacters(in: .whitespaces).hasPrefix("used") else { return nil }
        let numberText = rest[rest.startIndex..<percent].trimmingCharacters(in: .whitespaces)
        guard let used = Double(numberText) else { return nil }
        return (name, clamp01(used / 100))
    }

    private static func limit(named name: String) -> (id: String, short: String, label: String, period: TimeInterval)? {
        if name.lowercased().contains("session") {
            return ("five_hour", "5h", "Session", 5 * 3600)
        }
        guard name.lowercased().contains("week") else { return nil }
        let week: TimeInterval = 7 * 86_400
        guard let open = name.firstIndex(of: "("), let close = name.lastIndex(of: ")"), open < close else {
            return ("seven_day", "wk", "Week", week)
        }
        let model = name[name.index(after: open)..<close].trimmingCharacters(in: .whitespaces)
        switch model.lowercased() {
        case "all models": return ("seven_day", "wk", "Week", week)
        case "opus": return ("seven_day_opus", "opus", "Week · Opus", week)
        case "sonnet": return ("seven_day_sonnet", "sonnet", "Week · Sonnet", week)
        default:
            let key = model.lowercased().replacingOccurrences(of: " ", with: "_")
            return ("seven_day_\(key)", model.lowercased(), "Week · \(model)", week)
        }
    }

    /// Reset times arrive as `resets Oct 13 at 12:09am (Australia/Sydney)`, and
    /// sometimes as a bare `resets 7pm` or `resets Oct 14 at 5pm`.
    static func resetDate(in line: String, now: Date = Date()) -> Date? {
        guard var text = tail(after: "resets ", in: line) else { return nil }
        if let dot = text.range(of: " · ") {
            text = String(text[..<dot.lowerBound])
        }

        var zone = TimeZone.current
        if text.hasSuffix(")"), let open = text.lastIndex(of: "(") {
            let name = text[text.index(after: open)..<text.index(before: text.endIndex)]
                .trimmingCharacters(in: .whitespaces)
            if let parsed = TimeZone(identifier: name) { zone = parsed }
            text = String(text[..<open]).trimmingCharacters(in: .whitespaces)
        }

        var dayText: String?
        var clockText = text
        if let at = text.range(of: " at ") {
            dayText = String(text[..<at.lowerBound]).trimmingCharacters(in: .whitespaces)
            clockText = String(text[at.upperBound...]).trimmingCharacters(in: .whitespaces)
        }
        guard let clock = clockParts(clockText) else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        var parts = calendar.dateComponents([.year, .month, .day], from: now)
        parts.hour = clock.hour
        parts.minute = clock.minute
        parts.second = 0

        guard let dayText else {
            guard var date = calendar.date(from: parts) else { return nil }
            if date.timeIntervalSince(now) < -60 {
                date = calendar.date(byAdding: .day, value: 1, to: date) ?? date
            }
            return date
        }
        // A day the parser cannot read is worth no reset at all, rather than one
        // guessed from the bare time.
        guard let day = dayParts(dayText) else { return nil }

        parts.month = day.month
        parts.day = day.day
        parts.year = day.year ?? parts.year
        guard var date = calendar.date(from: parts) else { return nil }
        // A monthly reset read in December belongs to next January.
        if day.year == nil, date.timeIntervalSince(now) < -2 * 86_400 {
            parts.year = (parts.year ?? 0) + 1
            date = calendar.date(from: parts) ?? date
        }
        return date
    }

    private static func clockParts(_ text: String) -> (hour: Int, minute: Int)? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        let normalized = text.uppercased().replacingOccurrences(of: " ", with: "")
        for format in ["h:mma", "ha"] {
            formatter.dateFormat = format
            guard let date = formatter.date(from: normalized) else { continue }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            let parts = calendar.dateComponents([.hour, .minute], from: date)
            return (parts.hour ?? 0, parts.minute ?? 0)
        }
        return nil
    }

    private static func dayParts(_ text: String) -> (month: Int, day: Int, year: Int?)? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        for format in ["MMM d yyyy", "MMM d"] {
            formatter.dateFormat = format
            guard let date = formatter.date(from: text) else { continue }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            let statedYear = format.contains("yyyy")
            return (parts.month ?? 1, parts.day ?? 1, statedYear ? parts.year : nil)
        }
        return nil
    }

    private static func tail(after marker: String, in line: String) -> String? {
        guard let range = line.range(of: marker) else { return nil }
        return String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
    }

    private static func resultEnvelope(in data: Data) -> [String: Any]? {
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard line.contains(UInt8(ascii: "{")), let root = jsonObject(Data(line)),
                  root["result"] != nil else { continue }
            return root
        }
        return nil
    }

    private static func mentionsSafeMode(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self).lowercased()
        return text.contains("safe-mode") || text.contains("unknown option") || text.contains("unknown argument")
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

    private static func event(in data: Data) -> Data? {
        data.split(separator: UInt8(ascii: "\n")).first { line in
            String(decoding: line, as: UTF8.self).contains("\"rate_limit_info\"")
        }
    }

    private static func isSignedOut(_ data: Data) -> Bool {
        String(decoding: data, as: UTF8.self).contains("Not logged in")
    }

    private static func parseEvent(_ data: Data, capturedAt: Date? = nil) -> ProviderReading? {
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
/// refresh does not run a second one.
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
