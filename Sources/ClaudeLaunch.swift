import AppKit
import Foundation

enum ClaudeLaunch {
    static var settingsFile: URL { Paths.support.appendingPathComponent("claude-statusline.json") }

    static var isActive: Bool { FileManager.default.fileExists(atPath: Paths.statuslineCache.path) }

    /// A settings file of Meter's own, so Claude Code picks the status line up only
    /// for the sessions that are launched with it. Nothing under ~/.claude changes.
    @discardableResult
    static func writeSettingsFile() throws -> URL {
        let settings: [String: Any] = [
            "statusLine": [
                "type": "command",
                "command": "'\(Paths.executable.path)' --statusline",
                "refreshInterval": 60,
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: settingsFile, options: .atomic)
        return settingsFile
    }

    static var command: String {
        "claude --settings \"$HOME/Library/Application Support/Mersu Meter/claude-statusline.json\""
    }

    static var alias: String {
        "alias claude='command claude --settings \"$HOME/Library/Application Support/Mersu Meter/claude-statusline.json\"'"
    }
}
