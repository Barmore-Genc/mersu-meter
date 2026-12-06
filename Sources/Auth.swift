import AppKit
import Foundation

enum CLI {
    private static let lock = NSLock()
    private static var cached: String?

    static func locate() -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        cached = search()
        return cached
    }

    /// Every place the CLI can be, best guess first. An old copy may not
    /// understand the flags Meter passes, so the probe tries them in turn.
    static func candidates() -> [String] {
        var seen = Set<String>()
        var paths: [String] = []

        func add(_ path: String?) {
            guard let path, !path.isEmpty, seen.insert(path).inserted else { return }
            paths.append(path)
        }

        add(fromLoginShell())
        for candidate in installLocations where FileManager.default.isExecutableFile(atPath: candidate) {
            add(candidate)
        }
        add(fromClaudeApp())
        return paths
    }

    private static func search() -> String? {
        if let path = fromLoginShell() {
            Log.info("cli: \(path) from the login shell")
            return path
        }
        for candidate in installLocations where FileManager.default.isExecutableFile(atPath: candidate) {
            Log.info("cli: \(candidate) at a known install path")
            return candidate
        }
        if let path = fromClaudeApp() {
            Log.info("cli: \(path) from Claude.app")
            return path
        }
        Log.warn("cli: not found in \(ProcessInfo.processInfo.environment["SHELL"] ?? "the login shell"), the usual install paths or Claude.app")
        return nil
    }

    /// A window-less app inherits launchd's PATH, which has none of the places
    /// people install the CLI into. The login shell knows where, so ask it.
    private static func fromLoginShell() -> String? {
        let shell = ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
        guard let output = try? runShell("'\(shell)' -lc 'command -v claude'", timeout: 20),
              let path = String(data: output, encoding: .utf8)?
                  .split(separator: "\n").last.map(String.init)?
                  .trimmingCharacters(in: .whitespaces),
              !path.isEmpty,
              FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    private static var installLocations: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "\(home)/.bun/bin/claude",
            "\(home)/.volta/bin/claude",
            "\(home)/.npm-global/bin/claude",
            "\(home)/.local/share/mise/shims/claude",
            "\(home)/.asdf/shims/claude",
        ]
    }

    /// Claude.app ships its own CLI, newest first, so an install is not required.
    private static func fromClaudeApp() -> String? {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Claude/claude-code")
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return nil }

        for version in versions.sorted(by: { $0.compare($1, options: .numeric) == .orderedAscending }).reversed() {
            let versionDir = base.appendingPathComponent(version)
            guard let hashes = try? FileManager.default.contentsOfDirectory(atPath: versionDir.path) else { continue }
            for hash in hashes {
                let binary = versionDir.appendingPathComponent(hash)
                    .appendingPathComponent("claude.app/Contents/MacOS/claude")
                if FileManager.default.isExecutableFile(atPath: binary.path) {
                    return binary.path
                }
            }
        }
        return nil
    }
}

enum ClaudeAuth {
    static func isSignedIn(cli: String) -> Bool? {
        guard let data = try? runShell("'\(cli)' auth status", timeout: 15),
              let root = jsonObject(data),
              let signedIn = root["loggedIn"] as? Bool else {
            Log.warn("auth status: no answer from \(cli)")
            return nil
        }
        Log.info("auth status: loggedIn \(signedIn)")
        return signedIn
    }
}

@MainActor
final class SignInController: ObservableObject {
    @Published private(set) var running = false
    @Published private(set) var lines: [String] = []
    @Published private(set) var openedBrowser = false

    private var process: Process?
    private var input: Pipe?
    private var pending = ""
    private var completion: ((Bool) -> Void)?

    func start(cli: String, completion: @escaping (Bool) -> Void) {
        guard !running else { return }
        running = true
        lines = []
        openedBrowser = false
        pending = ""
        self.completion = completion

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-lc", "'\(cli)' auth login"]

        let output = Pipe()
        let input = Pipe()
        process.standardOutput = output
        process.standardError = output
        process.standardInput = input
        self.process = process
        self.input = input

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in self?.consume(text) }
        }

        process.terminationHandler = { [weak self] finished in
            Task { @MainActor in self?.finish(success: finished.terminationStatus == 0) }
        }

        do {
            try process.run()
        } catch {
            finish(success: false)
            return
        }

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(300))
            guard let self, self.running else { return }
            self.finish(success: false)
        }
    }

    func cancel() {
        finish(success: false)
    }

    private func consume(_ text: String) {
        pending += text

        if !openedBrowser, let url = firstURL(in: pending) {
            openedBrowser = true
            NSWorkspace.shared.open(url)
        }

        while let newline = pending.firstIndex(of: "\n") {
            let line = String(pending[..<newline])
            pending = String(pending[pending.index(after: newline)...])
            append(line)
        }
    }

    private func append(_ raw: String) {
        let line = scrubbed(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        lines.append(line)
        if lines.count > 8 { lines.removeFirst() }
    }

    private func finish(success: Bool) {
        guard running else { return }
        running = false
        (process?.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        process?.terminationHandler = nil
        if process?.isRunning == true { process?.terminate() }
        process = nil
        input = nil

        let handler = completion
        completion = nil
        handler?(success)
    }
}

private func firstURL(in text: String) -> URL? {
    guard let match = text.range(of: "https://[^\\s\"'<>\u{1B}]+", options: .regularExpression) else { return nil }
    return URL(string: String(text[match]))
}

private func scrubbed(_ text: String) -> String {
    var cleaned = text.replacingOccurrences(
        of: "\u{1B}\\[[0-9;?]*[A-Za-z]",
        with: "",
        options: .regularExpression
    )
    cleaned = cleaned.replacingOccurrences(
        of: "\u{1B}\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\)",
        with: "",
        options: .regularExpression
    )
    cleaned = cleaned.replacingOccurrences(
        of: "sk-ant-[A-Za-z0-9_\\-]+",
        with: "sk-ant-…",
        options: .regularExpression
    )
    return cleaned
}
