import Foundation

enum Paths {
    static let support: URL = {
        let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Mersu Meter", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    static var configFile: URL { support.appendingPathComponent("providers.json") }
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
