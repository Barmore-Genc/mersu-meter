import Foundation

/// One window's number at one moment, as it was read.
struct UsageSample: Sendable {
    let at: Date
    let provider: String
    let window: String
    let short: String
    /// Share of the allowance used, at the precision the provider reported.
    let used: Double
    /// Money spent, when the window is measured in money.
    let spent: Double?
    let currency: String?
    /// True when the window has no cap, so `used` says nothing and only the
    /// spend moves.
    let uncapped: Bool
}

/// The samples the CLI measures a rate from, in two plain text files that take
/// turns: `history.txt` fills for a week, then becomes `history-old.txt` and a
/// new week starts in `history.txt`, so a query always has a full week behind
/// it and the week before to look at. Cleanup is deleting the old file.
///
/// The app and the CLI both append here as they read, one line per window per
/// reading, in CSV with a header:
///
///     date,provider,window,short,usage,spent,currency
///     2026-12-27T08:38:33.123Z,claude,seven_day,wk,29
///     2026-12-27T08:38:33.123Z,openrouter,budget-0,weekly,3.5,0.42,USD
enum History {
    /// How long one file fills.
    static let week: TimeInterval = 7 * 86_400

    /// A reading that repeats the last one for the same window this soon after
    /// it is not stored twice, so a tool asking for its rate in a loop cannot
    /// fill the week's file with the same numbers.
    static let repeatGap: TimeInterval = 30

    private static let header = "date,provider,window,short,usage,spent,currency"
    private static let queue = DispatchQueue(label: "dev.bgenc.mersu.meter.history")

    /// Records every window of a reading. It runs where the app and the CLI both
    /// load providers, so either of them fills the log. Synchronous, so a read
    /// that just happened is in the history for whoever asks next.
    static func record(_ reading: ProviderReading, provider: String) {
        let when = reading.capturedAt ?? Date()
        let stamp = isoText(when)
        queue.sync {
            rotateIfNeeded(now: Date())
            let previous = lastLines()
            var lines: [String] = []
            for window in reading.windows {
                guard let row = fields(stamp, provider, window) else { continue }
                let key = "\(provider)\u{1F}\(window.id)"
                if let last = previous[key],
                   last.fields[4] == row.usage,
                   last.spent == row.spent,
                   when.timeIntervalSince(last.at) < repeatGap {
                    continue
                }
                lines.append(row.text)
            }
            guard !lines.isEmpty else { return }
            append(lines.joined(separator: "\n") + "\n")
        }
    }

    /// Every sample taken since `date`, oldest first, from both files.
    static func samples(since date: Date) -> [UsageSample] {
        queue.sync {
            var samples: [UsageSample] = []
            for url in [Paths.previousHistoryFile, Paths.historyFile] {
                guard let data = try? Data(contentsOf: url) else { continue }
                for line in data.split(separator: 0x0A) {
                    guard let sample = parse(String(decoding: line, as: UTF8.self)), sample.at >= date else { continue }
                    samples.append(sample)
                }
            }
            return samples.sorted { $0.at < $1.at }
        }
    }

    // MARK: - Lines

    private struct Fields {
        let date: String
        let provider: String
        let window: String
        let short: String
        /// Percent of the allowance, or empty for a window with no cap.
        let usage: String
        let spent: String
        let currency: String

        var text: String {
            var fields = [date, csvField(provider), csvField(window), csvField(short), usage, spent, currency]
            while let last = fields.last, last.isEmpty { fields.removeLast() }
            return fields.joined(separator: ",")
        }
    }

    private static func fields(_ date: String, _ provider: String, _ window: UsageWindow) -> Fields? {
        guard !window.isUncapped || window.spent != nil else { return nil }
        return Fields(
            date: date,
            provider: provider,
            window: window.id,
            short: window.short,
            usage: window.isUncapped ? "" : decimalText(window.used * 100),
            spent: window.spent.map { decimalText($0) } ?? "",
            currency: window.currency ?? ""
        )
    }

    private static func parse(_ line: String) -> UsageSample? {
        let fields = csvFields(line)
        guard fields.count >= 5, let at = isoDate(fields[0]) else { return nil }
        let usage = fields[4]
        return UsageSample(
            at: at,
            provider: fields[1],
            window: fields[2],
            short: fields[3].isEmpty ? fields[2] : fields[3],
            used: (Double(usage) ?? 0) / 100,
            spent: fields.count > 5 ? Double(fields[5]) : nil,
            currency: fields.count > 6 && !fields[6].isEmpty ? fields[6] : nil,
            uncapped: usage.isEmpty
        )
    }

    // MARK: - Files

    /// A single `write` on a descriptor opened for append is atomic, so the app
    /// and a CLI call running at the same moment cannot land inside each other.
    private static func append(_ text: String) {
        let url = Paths.historyFile
        var payload = text
        if !FileManager.default.fileExists(atPath: url.path) {
            payload = header + "\n" + text
        }
        guard let data = payload.data(using: .utf8) else { return }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard descriptor >= 0 else {
            Log.error("history: could not open \(url.path)")
            return
        }
        defer { close(descriptor) }
        _ = data.withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
    }

    /// Starts a new week file once the oldest sample in the current one is a
    /// week old, and drops the week before it.
    private static func rotateIfNeeded(now: Date) {
        guard let start = firstSampleDate(), now.timeIntervalSince(start) >= week else { return }
        let manager = FileManager.default
        try? manager.removeItem(at: Paths.previousHistoryFile)
        do {
            try manager.moveItem(at: Paths.historyFile, to: Paths.previousHistoryFile)
            Log.info("history: a week is full, starting a new file and keeping \(Paths.previousHistoryFile.lastPathComponent)")
        } catch {
            Log.error("history: could not start a new week file, \(error.localizedDescription)")
        }
    }

    private static func firstSampleDate() -> Date? {
        guard let handle = try? FileHandle(forReadingFrom: Paths.historyFile) else { return nil }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 512) else { return nil }
        let text = String(decoding: head, as: UTF8.self)
        for line in text.split(separator: "\n") {
            guard let first = csvFields(String(line)).first, let date = isoDate(first) else { continue }
            return date
        }
        return nil
    }

    /// The newest line the current file holds for each window, read from its
    /// tail, which is all a repeat can be hiding in.
    private static func lastLines() -> [String: (fields: [String], spent: String, at: Date)] {
        let url = Paths.historyFile
        guard let handle = try? FileHandle(forReadingFrom: url), let size = try? handle.seekToEnd(), size > 0 else {
            return [:]
        }
        defer { try? handle.close() }
        let span: UInt64 = 4096
        try? handle.seek(toOffset: size > span ? size - span : 0)
        guard let data = try? handle.readToEnd() else { return [:] }

        var lines: [String: (fields: [String], spent: String, at: Date)] = [:]
        for line in data.split(separator: 0x0A) {
            let fields = csvFields(String(decoding: line, as: UTF8.self))
            guard fields.count >= 5, let at = isoDate(fields[0]) else { continue }
            let key = "\(fields[1])\u{1F}\(fields[2])"
            lines[key] = (fields, fields.count > 5 ? fields[5] : "", at)
        }
        return lines
    }
}
