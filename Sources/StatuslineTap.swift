import Foundation

/// Runs inside the Claude Code status line: Claude Code pipes the session JSON on
/// stdin, and Meter keeps it for the app to read.
enum StatuslineTap {
    static func run() {
        let input = FileHandle.standardInput.readDataToEndOfFile()
        guard !input.isEmpty else {
            Log.warn("status line tap: called with nothing on stdin")
            Log.flush()
            return
        }
        do {
            try input.write(to: Paths.statuslineCache, options: .atomic)
        } catch {
            Log.error("status line tap: could not save the payload, \(error.localizedDescription)")
        }

        let segment = segment(from: input)
        Log.info("status line tap: \(input.count) bytes, \(segment ?? "no rate limits")")
        let previous = previousCommandOutput(stdin: input)

        switch (previous, segment) {
        case (nil, nil):
            break
        case (let previous?, let segment?):
            print("\(previous) · \(segment)")
        case (let previous?, nil):
            print(previous)
        case (nil, let segment?):
            print(segment)
        }
        Log.flush()
    }

    private static func previousCommandOutput(stdin: Data) -> String? {
        guard let command = try? String(contentsOf: Paths.previousStatuslineCommand, encoding: .utf8),
              !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let output = try? runShell(command, stdin: stdin),
              let text = String(data: output, encoding: .utf8)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        return text
    }

    private static func segment(from data: Data) -> String? {
        guard let root = jsonObject(data),
              let limits = root["rate_limits"] as? [String: Any] else { return nil }
        var parts: [String] = []
        for (key, short) in [("five_hour", "5h"), ("seven_day", "wk")] {
            guard let bucket = limits[key] as? [String: Any],
                  let used = number(bucket["used_percentage"]) else { continue }
            parts.append("\(short) \(Int(used.rounded()))%")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
