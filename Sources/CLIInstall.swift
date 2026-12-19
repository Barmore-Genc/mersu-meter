import Foundation

/// Installs the `mersu-meter` command in a directory on the user's PATH. The
/// command is a tiny shell wrapper that runs the app binary with `--cli`, so it
/// stays the same signed program and keeps access to the Keychain items the app
/// stored, and updates with the app instead of going stale.
enum CLIInstall {
    static let toolName = "mersu-meter"
    static let marker = "# Installed by Mersu Meter"

    struct Status: Equatable {
        var path: String?
        var managed = false
        var inPath = false
    }

    enum InstallError: LocalizedError {
        case noDirectory
        case foreignFile(String)
        case notOurs(String)

        var errorDescription: String? {
            switch self {
            case .noDirectory:
                return "No writable directory was found on your PATH. Add ~/.local/bin to your PATH and try again."
            case .foreignFile(let path):
                return "\(path) already exists and was not installed by Mersu Meter."
            case .notOurs(let path):
                return "\(path) was not installed by Mersu Meter. Remove it yourself if you no longer want it."
            }
        }
    }

    static func status() -> Status {
        guard let url = existingInstall() else { return Status() }
        return Status(
            path: url.path,
            managed: isManaged(url),
            inPath: loginShellPath().contains(url.deletingLastPathComponent().path)
        )
    }

    static func install() throws -> String {
        let manager = FileManager.default
        guard let directory = installDirectory() else { throw InstallError.noDirectory }
        let url = directory.appendingPathComponent(toolName)

        if exists(url) {
            guard isManaged(url) else { throw InstallError.foreignFile(url.path) }
            try manager.removeItem(at: url)
        }
        try script().write(to: url, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        Log.info("cli: installed \(url.path)")
        return url.path
    }

    static func uninstall() throws {
        guard let url = existingInstall() else { return }
        guard isManaged(url) else { throw InstallError.notOurs(url.path) }
        try FileManager.default.removeItem(at: url)
        Log.info("cli: removed \(url.path)")
    }

    private static func script() -> String {
        let executable = Paths.executable.path.replacingOccurrences(of: "'", with: "'\\''")
        return """
        #!/bin/sh
        \(marker). Remove it here or from Mersu Meter's settings.
        exec '\(executable)' --cli "$@"
        """
    }

    private static func candidateDirectories() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            URL(fileURLWithPath: "/opt/homebrew/bin"),
            URL(fileURLWithPath: "/usr/local/bin"),
            home.appendingPathComponent(".local/bin"),
            home.appendingPathComponent("bin"),
        ]
    }

    private static func existingInstall() -> URL? {
        for directory in candidateDirectories() {
            let url = directory.appendingPathComponent(toolName)
            if exists(url) { return url }
        }
        guard let output = try? runShell("'\(shell)' -lc 'command -v \(toolName)'", timeout: 10),
              let path = String(data: output, encoding: .utf8)?
                  .split(separator: "\n").last.map(String.init)?
                  .trimmingCharacters(in: .whitespaces),
              !path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: path)
        return exists(url) ? url : nil
    }

    /// Prefers a writable candidate that is already on the login shell's PATH,
    /// so the command works in a new terminal straight away. Falls back to
    /// creating ~/.local/bin when nothing else can be written.
    private static func installDirectory() -> URL? {
        let manager = FileManager.default
        let onPath = loginShellPath()
        let directories = candidateDirectories()
        let ordered = directories.filter { onPath.contains($0.path) } + directories.filter { !onPath.contains($0.path) }
        for directory in ordered {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            if manager.isWritableFile(atPath: directory.path) { return directory }
        }
        let local = manager.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        if (try? manager.createDirectory(at: local, withIntermediateDirectories: true)) != nil,
           manager.isWritableFile(atPath: local.path) {
            return local
        }
        return nil
    }

    private static func isManaged(_ url: URL) -> Bool {
        if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path),
           target.contains("Contents/Helpers/\(toolName)"),
           FileManager.default.fileExists(atPath: target) {
            return true
        }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return text.contains(marker) && text.contains("--cli")
    }

    private static func exists(_ url: URL) -> Bool {
        let manager = FileManager.default
        return manager.fileExists(atPath: url.path)
            || (try? manager.destinationOfSymbolicLink(atPath: url.path)) != nil
    }

    private static var shell: String {
        ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh"
    }

    private static func loginShellPath() -> [String] {
        guard let output = try? runShell("'\(shell)' -lc 'printf %s \"$PATH\"'", timeout: 10) else { return [] }
        return String(decoding: output, as: UTF8.self).split(separator: ":").map(String.init)
    }
}
