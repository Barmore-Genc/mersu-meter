import Foundation

/// Reads the plan limits Claude Code reports about itself, from its `/usage`
/// command. That command is local: Claude Code answers it from its own signed-in
/// session with no model turn, so a reading costs nothing and is fast enough to
/// take whenever the meter wants one. Nothing is kept on disk between readings;
/// a reading that cannot be taken is reported as an error, never stood in for by
/// an older one.
///
/// The one exception is a copy too old to print limits from `/usage`: it falls
/// back to a print-mode request, which does count as usage, and that runs only
/// when someone asks.
enum ClaudeProbe {
    enum Outcome {
        case reading(ProviderReading)
        /// The CLI answered, but has nothing to report, like a signed-out one.
        case failure(short: String, detail: String)
        /// This CLI cannot answer at all, so another copy is worth trying.
        case unsupported(short: String, detail: String)
    }

    private static let choiceLock = NSLock()
    private static var chosenCLI: String?

    static var workingCLI: String? {
        choiceLock.lock()
        defer { choiceLock.unlock() }
        return chosenCLI
    }

    /// A copy that treats `/usage` as a prompt answers it with a model turn, which
    /// is the one thing this must never do on a schedule.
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
            return .unsupported(
                short: "No Claude Code",
                detail: "Claude Code was not found on this Mac. Install it, or open Claude once so its copy of the CLI is available."
            )
        }

        for candidate in candidates {
            Log.info("probe: trying \(candidate)")
            let outcome = await read(cli: candidate, paying: paying)
            switch outcome {
            case .reading, .failure:
                choose(candidate)
                return outcome
            case .unsupported(let short, let detail):
                Log.warn("probe: \(candidate) cannot answer, next CLI. \(detail)")
                if candidates.last == candidate {
                    return .unsupported(
                        short: short,
                        detail: "No copy of Claude Code on this Mac could report usage. Update Claude Code, then press refresh."
                    )
                }
            }
        }
        return .unsupported(short: "No Claude Code", detail: "No copy of Claude Code on this Mac could report usage.")
    }

    private static func choose(_ path: String) {
        choiceLock.lock()
        chosenCLI = path
        choiceLock.unlock()
        Log.info("probe: staying with \(path)")
    }

    /// Drops what the probe remembers, so turning Claude Code off does not keep a
    /// stale picture of it around.
    static func forget() {
        choiceLock.lock()
        chosenCLI = nil
        choiceLock.unlock()
        chargeLock.lock()
        usageCharges = false
        chargeLock.unlock()
    }

    static func read(cli: String, paying: Bool = false, timeout: TimeInterval = 90) async -> Outcome {
        if usageHasBeenCharged {
            guard paying else {
                Log.warn("claude: not asking, this copy of Claude Code charges for /usage")
                return .failure(
                    short: "Press refresh",
                    detail: "This copy of Claude Code spends a message for every reading, so Meter asks only when you press refresh."
                )
            }
            return await readPrintMode(cli: cli, timeout: timeout)
        }

        let free = await readUsage(cli: cli, timeout: timeout)
        switch free {
        case .reading:
            return free
        case .failure(let short, let detail):
            // The CLI answered, it just has nothing to say about limits right now.
            // A print-mode request would spend a message for the same answer.
            Log.warn("probe: /usage reported no limits. \(detail)")
            return .failure(short: short, detail: detail)
        case .unsupported(let short, let detail):
            guard paying else {
                Log.warn("probe: /usage could not report limits, not spending a message. \(detail)")
                return .failure(short: short, detail: "\(detail) Press refresh to ask Claude Code directly.")
            }
            Log.info("probe: /usage could not report limits, asking with a print-mode request. \(detail)")
            return await readPrintMode(cli: cli, timeout: timeout)
        }
    }

    /// `/usage` prints the same lines the interactive panel shows:
    ///
    ///     Current session: 2% used · resets Oct 12 at 7:10pm (Australia/Sydney)
    ///     Current week (all models): 48% used · resets Oct 14 at 5pm (Australia/Sydney)
    ///
    /// The stream envelope around it says `num_turns: 0` and `total_cost_usd: 0`,
    /// which is what makes this free to run. Its assistant event also carries a
    /// structured `usage_report`, with exact reset times and the subscription's
    /// usage credits (the pay-as-you-go overage balance), which the text leaves
    /// out.
    private static func readUsage(cli: String, timeout: TimeInterval) async -> Outcome {
        let stream = "'\(cli)' -p \"/usage\" --no-session-persistence --output-format stream-json --verbose 2>&1"
        let json = "'\(cli)' -p \"/usage\" --no-session-persistence --output-format json 2>&1"
        let started = Date()
        var result = await run(stream + " --safe-mode", timeout: timeout)
        // `--safe-mode` arrived after `/usage` did, so an older copy needs a second
        // try without it before it is written off.
        if let output = result, output.status != 0, mentionsSafeMode(output.data) {
            Log.info("usage: \(cli) does not know --safe-mode, trying without it")
            result = await run(stream, timeout: timeout)
        }
        // A copy too old for stream-json can still answer the plain JSON form.
        if let output = result, resultEnvelope(in: output.data) == nil, output.status != 0,
           !isSignedOut(output.data), mentionsOutputFormat(output.data) {
            Log.info("usage: \(cli) refused stream-json, trying the JSON envelope")
            var fallback = await run(json + " --safe-mode", timeout: timeout)
            if let retry = fallback, retry.status != 0, mentionsSafeMode(retry.data) {
                fallback = await run(json, timeout: timeout)
            }
            result = fallback
        }

        guard let result else {
            Log.error("usage: could not start \(cli)")
            return .unsupported(short: "No Claude Code", detail: "Claude Code could not be started.")
        }
        Log.info("usage: exit \(result.status), \(result.data.count) bytes in \(seconds(since: started))")

        guard let envelope = resultEnvelope(in: result.data) else {
            if isSignedOut(result.data) {
                Log.warn("usage: Claude Code says it is not logged in")
                return .failure(short: "Logged out", detail: "Claude Code is not signed in. Run claude auth login.")
            }
            return .unsupported(
                short: "Claude Code error",
                detail: result.status == 0 ? "Claude Code printed no result." : "Claude Code exited \(result.status). \(stderrText(result.data))"
            )
        }

        let text = envelope["result"] as? String ?? ""
        let isError = envelope["is_error"] as? Bool ?? false
        let turns = number(envelope["num_turns"]) ?? 0
        let cost = number(envelope["total_cost_usd"]) ?? 0
        let local = envelope["local_command"] as? String
        Log.info("usage: \(isError ? "error" : "ok"), \(local.map { "handled as \($0)" } ?? "not a local command"), \(Int(turns)) turns, \(dollars(cost))")
        if turns > 0 {
            Log.warn("usage: this copy sent /usage through a model, so it will not be asked on a schedule")
            noteUsageCharge()
        }

        if !isError, let reading = parse(text: text, streamData: result.data, capturedAt: Date()) {
            return .reading(reading)
        }
        if isError {
            if isSignedOut(Data(text.utf8)) {
                return .failure(short: "Logged out", detail: "Claude Code is not signed in. Run claude auth login.")
            }
            return .failure(
                short: "Claude Code error",
                detail: text.isEmpty ? "Claude Code could not report plan limits." : String(text.prefix(300))
            )
        }
        Log.warn("usage: no plan limits in the output. \(String(text.prefix(200)))")
        return .unsupported(short: "No limits", detail: "/usage printed no plan limits on this copy.")
    }

    /// One small request, which counts as usage. Print mode prints the plan limits
    /// Claude Code received with its own request as `rate_limit_info`.
    private static func readPrintMode(cli: String, timeout: TimeInterval) async -> Outcome {
        let command = "'\(cli)' -p ok --output-format stream-json --verbose --no-session-persistence 2>&1"
        let started = Date()
        let result = await run(command, timeout: timeout)

        guard let result else {
            Log.error("probe: could not start \(cli)")
            return .unsupported(short: "No Claude Code", detail: "Claude Code could not be started.")
        }
        Log.info("probe: exit \(result.status), \(result.data.count) bytes in \(seconds(since: started))")

        if let event = event(in: result.data), let reading = parseEvent(event) {
            let summary = reading.windows.map { "\($0.short) \(Int(($0.used * 100).rounded()))%" }
            Log.info("probe: limits \(summary.joined(separator: ", "))")
            return .reading(reading)
        }

        if isSignedOut(result.data) {
            Log.warn("probe: no rate_limit_info, Claude Code says it is not logged in")
            return .failure(short: "Logged out", detail: "Claude Code is not signed in. Run claude auth login.")
        }
        if result.status != 0 {
            return .unsupported(short: "Claude Code error", detail: "Claude Code exited \(result.status). \(stderrText(result.data))")
        }
        Log.warn("probe: no rate_limit_info. \(stderrText(result.data))")
        return .failure(short: "No limits", detail: "Claude Code did not report plan limits.")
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

    // MARK: - Structured usage report and usage credits

    private static let creditID = "usage_credits"

    /// Reads `/usage`'s own result text, then layers on what the stream's
    /// `usage_report` carries that the text leaves out: exact reset times and
    /// the subscription's usage credits (the pay-as-you-go overage balance).
    static func parse(text: String, streamData: Data?, capturedAt: Date = Date()) -> ProviderReading? {
        let textWindows: [UsageWindow] = parseUsage(text, capturedAt: capturedAt)?.windows ?? []
        var windows: [UsageWindow] = []
        if let streamData, let report = usageReport(in: streamData) {
            windows = Self.windows(fromUsageReport: report, capturedAt: capturedAt)
        }
        let known = Set(windows.map { $0.id })
        for window in textWindows where !known.contains(window.id) {
            windows.append(window)
        }
        if !windows.contains(where: { $0.id == creditID }),
           let credits = parseCreditsText(text, capturedAt: capturedAt) {
            windows.append(credits)
        }
        guard !windows.isEmpty else { return nil }
        windows.sort { windowOrder($0.id) < windowOrder($1.id) }
        return ProviderReading(windows: windows, capturedAt: capturedAt, source: "Claude Code")
    }

    private static func windowOrder(_ id: String) -> Int {
        switch id {
        case "five_hour": return 0
        case "seven_day": return 1
        case creditID: return 9
        default: return 3
        }
    }

    /// The assistant event Claude Code prints for `/usage` carries the report
    /// the panel is drawn from. Older copies have only the result line, and no
    /// report, which leaves the text parser in charge.
    static func usageReport(in data: Data) -> [String: Any]? {
        for line in data.split(separator: UInt8(ascii: "\n")) {
            guard line.contains(UInt8(ascii: "{")), let root = jsonObject(Data(line)) else { continue }
            if let report = root["usage_report"] as? [String: Any] { return report }
            if let message = root["message"] as? [String: Any],
               let report = message["usage_report"] as? [String: Any] { return report }
        }
        return nil
    }

    /// `usage_report.rate_limits` holds the plan's rows (`limits`, each with the
    /// server's kind, percent and ISO reset) and `extra_usage`, the usage-credit
    /// spend and cap for the billing period. Amounts in `extra_usage` are in
    /// minor units (cents for USD), as Anthropic documents for SDKUsageReport.
    static func windows(fromUsageReport report: [String: Any], capturedAt: Date = Date()) -> [UsageWindow] {
        guard let rate = report["rate_limits"] as? [String: Any] else { return [] }
        var windows: [UsageWindow] = []
        var extraPercent: Double?
        var extraResets: Date?

        if let rows = rate["limits"] as? [[String: Any]] {
            for row in rows {
                guard let kind = row["kind"] as? String else { continue }
                let used = number(row["percent"]).map { clamp01($0 / 100) }
                let resets = timestamp(row["resets_at"])
                switch kind {
                case "session":
                    guard let used, let limit = limit(named: "session") else { continue }
                    windows.append(UsageWindow(id: limit.id, short: limit.short, label: limit.label, used: used, resetsAt: resets, period: limit.period))
                case "weekly_all":
                    guard let used, let limit = limit(named: "week (all models)") else { continue }
                    windows.append(UsageWindow(id: limit.id, short: limit.short, label: limit.label, used: used, resetsAt: resets, period: limit.period))
                case "weekly_scoped":
                    guard let used else { continue }
                    let scope = row["scope"] as? [String: Any]
                    if let model = (scope?["model"] as? [String: Any])?["display_name"] as? String,
                       let limit = limit(named: "week (\(model))") {
                        windows.append(UsageWindow(id: limit.id, short: limit.short, label: limit.label, used: used, resetsAt: resets, period: limit.period))
                    } else if let surface = (scope?["surface"] as? [String: Any])?["display_name"] as? String, !surface.isEmpty {
                        let key = surface.lowercased().replacingOccurrences(of: " ", with: "_")
                        windows.append(UsageWindow(id: "seven_day_\(key)", short: surface.lowercased(), label: "Week · \(surface)", used: used, resetsAt: resets, period: 7 * 86_400))
                    }
                case "extra", "overage":
                    if let used {
                        extraPercent = used
                        extraResets = resets
                    }
                default:
                    continue
                }
            }
        }

        if let credits = creditsWindow(
            extra: rate["extra_usage"] as? [String: Any],
            fallbackPercent: extraPercent,
            fallbackResets: extraResets
        ) {
            windows.append(credits)
        }
        var seen = Set<String>()
        return windows.filter { seen.insert($0.id).inserted }
    }

    private static func creditsWindow(extra: [String: Any]?, fallbackPercent: Double?, fallbackResets: Date?) -> UsageWindow? {
        guard let extra else { return percentCreditsWindow(fallbackPercent, resets: fallbackResets) }
        // Usage credits off is no row at all, matching Claude Code's own panel.
        guard extra["is_enabled"] as? Bool ?? false else { return nil }

        let rawCurrency = (extra["currency"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let currency = rawCurrency.isEmpty ? "USD" : rawCurrency.uppercased()
        let usedCents = number(extra["used_credits"])
        let limitCents = number(extra["monthly_limit"])
        let utilization = number(extra["utilization"])
        let resets = timestamp(extra["resets_at"]) ?? fallbackResets

        if let limit = limitCents, limit > 0 {
            let used: Double
            if let usedCents {
                used = clamp01(usedCents / limit)
            } else if let utilization {
                used = clamp01(utilization / 100)
            } else {
                return nil
            }
            let spent = (usedCents ?? used * limit) / 100
            let cap = limit / 100
            return UsageWindow(
                id: creditID,
                short: "credits",
                label: "Usage credits",
                used: used,
                resetsAt: resets,
                detail: "\(money(spent, currency: currency)) of \(money(cap, currency: currency)) spent",
                spent: spent,
                limit: cap,
                currency: currency
            )
        }

        if let usedCents {
            let spent = usedCents / 100
            return UsageWindow(
                id: creditID,
                short: "credits",
                label: "Usage credits",
                used: 0,
                resetsAt: resets,
                detail: "\(money(spent, currency: currency)) spent · no monthly limit",
                spent: spent,
                currency: currency,
                uncapped: true
            )
        }
        return UsageWindow(
            id: creditID,
            short: "credits",
            label: "Usage credits",
            used: 0,
            resetsAt: resets,
            detail: "On · no monthly limit",
            currency: currency,
            uncapped: true
        )
    }

    private static func percentCreditsWindow(_ percent: Double?, resets: Date?) -> UsageWindow? {
        guard let percent else { return nil }
        return UsageWindow(
            id: creditID,
            short: "credits",
            label: "Usage credits",
            used: clamp01(percent),
            resetsAt: resets,
            period: nil
        )
    }

    private static let dollarSpentLine = try? NSRegularExpression(
        pattern: #"\$\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*/\s*\$\s*([0-9][0-9,]*(?:\.[0-9]+)?)\s*spent\b"#,
        options: [.caseInsensitive]
    )
    private static let plainSpentLine = try? NSRegularExpression(
        pattern: #"(?:extra usage|usage credits)\s*[:\-]?\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s*/\s*\$?([0-9][0-9,]*(?:\.[0-9]+)?)\s*([A-Za-z]{3})?\s*spent\b"#,
        options: [.caseInsensitive]
    )
    private static let creditPercentLine = try? NSRegularExpression(
        pattern: #"([0-9]+(?:\.[0-9]+)?)%\s*used\b"#,
        options: [.caseInsensitive]
    )

    /// Reads the usage-credits row from `/usage` text on copies that print it
    /// there: the panel's `Usage credits` header over `$12.05 / $50.00 spent`,
    /// or a single line like `Extra usage: 12.05 / 50.00 USD spent`.
    static func parseCreditsText(_ text: String, capturedAt: Date = Date()) -> UsageWindow? {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        if let header = lines.lastIndex(where: isCreditsHeader) {
            var percent: Double?
            var resets: Date?
            for line in lines[header..<min(lines.endIndex, header + 7)] {
                if let credits = spentCredits(in: line) { return credits }
                if percent == nil, let groups = firstMatch(creditPercentLine, in: line), let value = Double(groups[1]) {
                    percent = value
                    resets = resetDate(in: line)
                }
            }
            if let percent {
                return UsageWindow(
                    id: creditID,
                    short: "credits",
                    label: "Usage credits",
                    used: clamp01(percent / 100),
                    resetsAt: resets,
                    period: nil
                )
            }
        }
        for line in lines {
            if let credits = spentCredits(in: line) { return credits }
            if line.lowercased().hasPrefix("usage credits"),
               let groups = firstMatch(creditPercentLine, in: line),
               let percent = Double(groups[1]) {
                return UsageWindow(
                    id: creditID,
                    short: "credits",
                    label: "Usage credits",
                    used: clamp01(percent / 100),
                    resetsAt: resetDate(in: line),
                    period: nil
                )
            }
        }
        return nil
    }

    private static func isCreditsHeader(_ line: String) -> Bool {
        let key = String(line.lowercased().unicodeScalars.filter(CharacterSet.alphanumerics.contains))
        return key.hasPrefix("usagecredits") && key.count <= 60
    }

    private static func spentCredits(in line: String) -> UsageWindow? {
        var groups: [String]?
        var currency = "USD"
        if let match = firstMatch(dollarSpentLine, in: line) {
            groups = match
        } else if let match = firstMatch(plainSpentLine, in: line) {
            groups = match
            if match[3].count == 3 { currency = match[3].uppercased() }
        }
        guard let groups,
              let spent = number(groups[1].replacingOccurrences(of: ",", with: "")),
              let limit = number(groups[2].replacingOccurrences(of: ",", with: "")),
              limit > 0 else { return nil }
        let used = clamp01(spent / limit)
        return UsageWindow(
            id: creditID,
            short: "credits",
            label: "Usage credits",
            used: used,
            resetsAt: resetDate(in: line),
            detail: "\(money(spent, currency: currency)) of \(money(limit, currency: currency)) spent",
            spent: spent,
            limit: limit,
            currency: currency
        )
    }

    private static func firstMatch(_ regex: NSRegularExpression?, in text: String) -> [String]? {
        guard let regex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        var groups: [String] = []
        for index in 0..<match.numberOfRanges {
            if let range = Range(match.range(at: index), in: text) {
                groups.append(String(text[range]))
            } else {
                groups.append("")
            }
        }
        return groups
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
        guard var text = tail(after: "resets ", in: line, options: .caseInsensitive) else { return nil }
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

    private static func tail(after marker: String, in line: String, options: String.CompareOptions = []) -> String? {
        guard let range = line.range(of: marker, options: options) else { return nil }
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

    private static func mentionsOutputFormat(_ data: Data) -> Bool {
        let text = String(decoding: data, as: UTF8.self).lowercased()
        return text.contains("stream-json") || text.contains("output-format") || text.contains("--verbose")
            || text.contains("unknown option") || text.contains("invalid values")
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

    private static let eventLimits: [(key: String, id: String, short: String, label: String, period: TimeInterval)] = [
        ("five_hour", "five_hour", "5h", "Session", 5 * 3600),
        ("seven_day", "seven_day", "wk", "Week", 7 * 86_400),
        ("seven_day_opus", "seven_day_opus", "opus", "Week · Opus", 7 * 86_400),
        ("seven_day_sonnet", "seven_day_sonnet", "sonnet", "Week · Sonnet", 7 * 86_400),
    ]

    private static func parseEvent(_ data: Data) -> ProviderReading? {
        guard let root = jsonObject(data),
              let info = root["rate_limit_info"] as? [String: Any],
              let windows = info["unifiedWindows"] as? [String: Any] else { return nil }

        var readings: [UsageWindow] = []
        for limit in eventLimits {
            guard let bucket = windows[limit.key] as? [String: Any],
                  let utilization = number(bucket["utilization"]) else { continue }
            readings.append(UsageWindow(
                id: limit.id,
                short: limit.short,
                label: limit.label,
                used: clamp01(utilization),
                resetsAt: timestamp(bucket["resetsAt"]),
                period: limit.period
            ))
        }
        guard !readings.isEmpty else { return nil }
        return ProviderReading(windows: readings, capturedAt: Date(), source: "Claude Code")
    }
}
