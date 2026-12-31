import Foundation

enum Paths {
    static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mersu Meter", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static var configFile: URL { support.appendingPathComponent("providers.json") }
    static var alertsFile: URL { support.appendingPathComponent("alerts.json") }
    static var historyFile: URL { support.appendingPathComponent("history.txt") }
    static var previousHistoryFile: URL { support.appendingPathComponent("history-old.txt") }
    static var previousStatuslineCommand: URL { support.appendingPathComponent("statusline-previous-command") }

    static var claudeSettings: URL {
        if let configured = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !configured.isEmpty {
            return URL(fileURLWithPath: configured).appendingPathComponent("settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json")
    }

    static var executable: URL {
        Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    }
}

func jsonObject(_ data: Data) -> [String: Any]? {
    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

func number(_ value: Any?) -> Double? {
    switch value {
    case let value as Double: return value
    case let value as Int: return Double(value)
    case let value as NSNumber: return value.doubleValue
    case let value as String: return Double(value)
    default: return nil
    }
}

private let isoFractional: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()

private let isoPlain: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

func timestamp(_ value: Any?) -> Date? {
    if let raw = number(value) {
        return Date(timeIntervalSince1970: raw > 1e11 ? raw / 1000 : raw)
    }
    if let text = value as? String, let date = isoFractional.date(from: text) ?? isoPlain.date(from: text) {
        return date
    }
    return nil
}

/// ISO 8601 in UTC with milliseconds: the stamp a sample is written with and
/// the date column of the CSV the CLI prints.
func isoText(_ date: Date) -> String {
    isoFractional.string(from: date)
}

func isoDate(_ text: String) -> Date? {
    isoFractional.date(from: text) ?? isoPlain.date(from: text)
}

/// A number written at the finest resolution any backend reports, without the
/// noise binary floating point adds on top of it: `63.59` rather than
/// `63.590000000000003`, and `29` for a percent that came in whole.
func decimalText(_ value: Double, places: Int = 12) -> String {
    guard value.isFinite else { return "0" }
    var text = String(format: "%.\(places)f", value)
    guard text.contains(".") else { return text == "-0" ? "0" : text }
    while text.hasSuffix("0") { text.removeLast() }
    if text.hasSuffix(".") { text.removeLast() }
    return text == "-0" ? "0" : text
}

/// Up to `places` decimals with the trailing zeros trimmed, for text a person
/// reads. Numbers meant for a tool go through `decimalText` untouched.
func shortText(_ value: Double, places: Int = 2) -> String {
    decimalText(value, places: places)
}

/// A rate for the text output, keeping a digit or two more when the number is
/// small enough that two would round it away.
func rateText(_ value: Double) -> String {
    let magnitude = abs(value)
    if magnitude >= 1 { return shortText(value, places: 2) }
    if magnitude >= 0.01 { return shortText(value, places: 3) }
    return shortText(value, places: 5)
}

/// A span of time said as shortly as it can be: `45s`, `58m`, `2h 7m`, `3d 4h`.
func spanText(_ interval: TimeInterval) -> String {
    let seconds = max(0, interval.rounded())
    if seconds < 90 { return "\(Int(seconds))s" }
    let minutes = Int((seconds / 60).rounded())
    if minutes < 60 { return "\(minutes)m" }
    let hours = minutes / 60
    let rest = minutes % 60
    if hours < 48 { return rest == 0 ? "\(hours)h" : "\(hours)h \(rest)m" }
    let days = hours / 24
    let shown = hours % 24
    return shown == 0 ? "\(days)d" : "\(days)d \(shown)h"
}

/// One field of a CSV line, quoted only when it has to be.
func csvField(_ text: String) -> String {
    guard text.contains(",") || text.contains("\"") || text.contains("\n") else { return text }
    return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
}

/// Splits one CSV line, undoing the quoting `csvField` adds.
func csvFields(_ line: String) -> [String] {
    var fields: [String] = []
    var field = ""
    var quoted = false
    var index = line.startIndex
    while index < line.endIndex {
        let character = line[index]
        index = line.index(after: index)
        if quoted {
            if character != "\"" {
                field.append(character)
            } else if index < line.endIndex, line[index] == "\"" {
                field.append("\"")
                index = line.index(after: index)
            } else {
                quoted = false
            }
        } else if character == "\"" && field.isEmpty {
            quoted = true
        } else if character == "," {
            fields.append(field)
            field = ""
        } else {
            field.append(character)
        }
    }
    fields.append(field)
    return fields
}

func value(at path: String, in root: Any) -> Any? {
    var current: Any? = root
    for part in path.split(separator: ".") {
        var key = String(part)
        var index: Int?
        if let open = key.firstIndex(of: "["), key.hasSuffix("]") {
            index = Int(key[key.index(after: open)..<key.index(before: key.endIndex)])
            key = String(key[..<open])
        }
        if !key.isEmpty {
            guard let object = current as? [String: Any] else { return nil }
            current = object[key]
        }
        if let index, let array = current as? [Any], array.indices.contains(index) {
            current = array[index]
        }
    }
    return current
}

func percentText(_ used: Double) -> String {
    "\(Int((used * 100).rounded()))%"
}

func ageText(_ date: Date) -> String {
    let seconds = Date().timeIntervalSince(date)
    if seconds < 90 { return "just now" }
    if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
    if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
    return "\(Int(seconds / 86_400))d ago"
}

func resetText(_ date: Date) -> String {
    let seconds = date.timeIntervalSinceNow
    if seconds <= 0 { return "reset due" }
    let stamp = timeUntilText(date)
    return seconds < 86_400 ? "resets in \(stamp)" : "resets \(stamp)"
}

func timeUntilText(_ date: Date) -> String {
    let seconds = date.timeIntervalSinceNow
    if seconds <= 0 { return "no time at all" }
    if seconds < 3600 { return "\(Int(seconds / 60))m" }
    if seconds < 86_400 {
        return "\(Int(seconds / 3600))h \(Int(seconds.truncatingRemainder(dividingBy: 3600) / 60))m"
    }
    let formatter = DateFormatter()
    formatter.dateFormat = "EEE d MMM HH:mm"
    return formatter.string(from: date)
}

/// A duration in whole hours and minutes, without switching to a date for
/// estimates that span several days.
func durationText(_ interval: TimeInterval) -> String {
    let totalMinutes = max(0, Int(ceil(interval / 60)))
    return "\(totalMinutes / 60)h \(totalMinutes % 60)m"
}

/// The dropping caption a regenerating window shares between the panel and CLI.
func dropText(for window: UsageWindow, now: Date = Date()) -> String? {
    guard let regen = window.regenAmount, let date = window.resetsAt else { return nil }
    let amount = percentText(regen)
    var text = date <= now
        ? "Drops \(amount) now"
        : "Drops \(amount) in \(durationText(date.timeIntervalSince(now)))"
    let target = SyntheticQuota.defaultTarget(used: window.used)
    if let eta = window.secondsToReach(targetPercent: target, now: now) {
        text += " · about \(durationText(eta)) to \(target)%"
    }
    return text
}

func modificationDate(_ url: URL) -> Date? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
}

func seconds(since date: Date) -> String {
    String(format: "%.1fs", Date().timeIntervalSince(date))
}

func runShell(_ command: String, stdin: Data? = nil, timeout: TimeInterval = 20) throws -> Data {
    try runCommand(command, stdin: stdin, timeout: timeout).data
}

@discardableResult
func runCommand(
    _ command: String,
    stdin: Data? = nil,
    timeout: TimeInterval = 20,
    environment: [String: String]? = nil
) throws -> (data: Data, status: Int32) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/bin/sh")
    process.arguments = ["-c", command]
    if let environment {
        process.environment = environment
    }
    let stdout = Pipe()
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice

    if let stdin {
        let input = Pipe()
        process.standardInput = input
        try process.run()
        input.fileHandleForWriting.write(stdin)
        try? input.fileHandleForWriting.close()
    } else {
        process.standardInput = FileHandle.nullDevice
        try process.run()
    }

    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning, Date() < deadline {
        usleep(20_000)
    }
    var timedOut = false
    if process.isRunning {
        timedOut = true
        process.terminate()
        usleep(100_000)
    }
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    return (data, timedOut ? -1 : process.terminationStatus)
}
