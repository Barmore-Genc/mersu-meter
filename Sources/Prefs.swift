import AppKit

enum Prefs {
    private static let warningColorKey = "warningColor"
    private static let claudeEnabledKey = "claudeEnabled"

    /// Kept apart from the provider list, which treats an empty list as "start
    /// over with the default one" and would switch Claude back on.
    static var claudeEnabled: Bool {
        get { UserDefaults.standard.object(forKey: claudeEnabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: claudeEnabledKey) }
    }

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
