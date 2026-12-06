import AppKit

enum Prefs {
    private static let warningColorKey = "warningColor"

    static func warningColor() -> NSColor {
        guard let data = UserDefaults.standard.data(forKey: warningColorKey),
              let color = try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: data) else {
            return .systemRed
        }
        return color
    }

    static func setWarningColor(_ color: NSColor) {
        guard let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: true) else { return }
        UserDefaults.standard.set(data, forKey: warningColorKey)
    }
}
