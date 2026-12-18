import AppKit

/// Which providers the menu bar shows and in what order, with the ones left
/// out underneath. The layout is persisted exactly as the settings list shows it.
struct MenuBarLayout: Equatable {
    var shown: [String] = []
    var hidden: [String] = []
}

enum Prefs {
    private static let warningColorKey = "warningColor"
    private static let claudeEnabledKey = "claudeEnabled"
    private static let menuBarShownKey = "menuBarProviders"
    private static let menuBarHiddenKey = "menuBarHiddenProviders"
    /// The single provider the menu bar showed before it could show several.
    private static let legacyMenuBarProviderKey = "menuBarProvider"

    /// Kept apart from the provider list, which treats an empty list as "start
    /// over with the default one" and would switch Claude back on.
    static var claudeEnabled: Bool {
        get { UserDefaults.standard.object(forKey: claudeEnabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: claudeEnabledKey) }
    }

    static var menuBarLayout: MenuBarLayout {
        get {
            let defaults = UserDefaults.standard
            if let shown = defaults.stringArray(forKey: menuBarShownKey) {
                return MenuBarLayout(shown: shown, hidden: defaults.stringArray(forKey: menuBarHiddenKey) ?? [])
            }
            if let single = defaults.string(forKey: legacyMenuBarProviderKey) {
                return MenuBarLayout(shown: [single])
            }
            return MenuBarLayout()
        }
        set {
            UserDefaults.standard.set(newValue.shown, forKey: menuBarShownKey)
            UserDefaults.standard.set(newValue.hidden, forKey: menuBarHiddenKey)
        }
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
