import Foundation

/// Everything worth having when the meter is wrong later goes to one append-only
/// file next to providers.json, which the Logs window shows and copies. Lines are
/// scrubbed before they are written, so a key never reaches the file.
enum Log {
    enum Level: String {
        case info = "INFO"
        case warn = "WARN"
        case error = "ERROR"
    }

    static var fileURL: URL { Paths.support.appendingPathComponent("meter.log") }
    static var previousURL: URL { Paths.support.appendingPathComponent("meter.log.1") }

    private static let queue = DispatchQueue(label: "dev.bgenc.mersu.meter.log")
    private static let rotatedAt: UInt64 = 1_000_000

    static func info(_ message: String) { write(message, .info) }
    static func warn(_ message: String) { write(message, .warn) }
    static func error(_ message: String) { write(message, .error) }

    static func write(_ message: String, _ level: Level = .info) {
        queue.async { append(message, level) }
    }

    /// Waits for queued lines, for a process that logs and then exits.
    static func flush() {
        queue.sync {}
    }

    private static func append(_ message: String, _ level: Level) {
        rotateIfNeeded()
        let line = "\(stamp.string(from: Date())) \(level.rawValue) \(scrubbed(message))\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func rotateIfNeeded() {
        let manager = FileManager.default
        guard let size = (try? manager.attributesOfItem(atPath: fileURL.path))?[.size] as? UInt64,
              size > rotatedAt else { return }
        try? manager.removeItem(at: previousURL)
        try? manager.moveItem(at: fileURL, to: previousURL)
    }

    static func recentText(maxLines: Int = 4000) -> String {
        let text = [previousURL, fileURL].reduce(into: "") { result, url in
            guard let data = try? Data(contentsOf: url), let piece = String(data: data, encoding: .utf8) else { return }
            result += piece
        }
        guard !text.isEmpty else { return "Nothing logged yet." }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        return lines.count > maxLines ? lines.suffix(maxLines).joined(separator: "\n") : text
    }

    static func launch() {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let pid = ProcessInfo.processInfo.processIdentifier
        write(
            "=== Mersu Meter \(version) (\(build)) pid \(pid) · \(ProcessInfo.processInfo.operatingSystemVersionString) · \(Bundle.main.bundlePath) ===",
            .info
        )
        write("support folder: \(Paths.support.path)", .info)
        // Reading the keys goes through the keychain, which can stop to ask the
        // person, so the menu bar must not wait for it.
        DispatchQueue.global(qos: .utility).async { refreshSecrets() }
    }

    // MARK: - Secrets

    private static let secretsLock = NSLock()
    private static var knownSecrets: [String] = []

    /// Keys this app stores, so a line that happens to carry one is not written.
    static func refreshSecrets() {
        var found: [String] = []
        for spec in APICatalog.all {
            if let token = TokenStore.token(for: spec.kind), token.count >= 8 {
                found.append(token)
            }
        }
        secretsLock.lock()
        knownSecrets = found
        secretsLock.unlock()
    }

    private static func scrubbed(_ message: String) -> String {
        var text = message

        secretsLock.lock()
        let secrets = knownSecrets
        secretsLock.unlock()
        for secret in secrets where !secret.isEmpty {
            text = text.replacingOccurrences(of: secret, with: "<redacted:api-key>")
        }

        for rule in rules {
            guard let expression = rule.expression else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = expression.stringByReplacingMatches(
                in: text,
                options: [],
                range: range,
                withTemplate: rule.replacement
            )
        }
        return text
    }

    private struct Rule {
        let expression: NSRegularExpression?
        let replacement: String

        init(_ pattern: String, _ replacement: String) {
            expression = try? NSRegularExpression(pattern: pattern)
            self.replacement = replacement
        }
    }

    private static let rules: [Rule] = [
        Rule(#"(?i)(authorization|bearer|x-api-key)\s*[:=]?\s*\S+"#, "$1 <redacted>"),
        Rule(#"sk-[A-Za-z0-9_\-]{6,}"#, "<redacted:sk-key>"),
        Rule(#"oc_sk_[A-Za-z0-9_\-]{6,}"#, "<redacted:sk-key>"),
        Rule(#"syn_[A-Za-z0-9_\-]{6,}"#, "<redacted:syn-key>"),
        Rule(#"gh[pousr]_[A-Za-z0-9]{16,}"#, "<redacted:github-token>"),
        Rule(#"github_pat_[A-Za-z0-9_]{16,}"#, "<redacted:github-token>"),
        Rule(#"AKIA[0-9A-Z]{16}"#, "<redacted:aws-key>"),
        Rule(#"xox[baprs]-[A-Za-z0-9\-]{8,}"#, "<redacted:slack-token>"),
        Rule(#"eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#, "<redacted:jwt>"),
        Rule(#"-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?-----END [A-Z ]*PRIVATE KEY-----"#, "<redacted:private-key>"),
    ]

    private static let stamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
}
