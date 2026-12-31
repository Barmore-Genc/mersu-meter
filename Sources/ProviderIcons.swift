import AppKit

/// The menu bar mark for each built-in provider. The SVGs carry their own
/// colors, so each is redrawn in the menu bar's text color and scaled to sit
/// next to the percentage text.
enum ProviderIcons {
    static let height: CGFloat = 13

    private static let resources: [String: String] = [
        "claude": "claude",
        "opencode": "opencode",
        "openrouter": "openrouter",
        "synthetic": "synthetic",
    ]

    static func hasIcon(for kind: String) -> Bool { resourceURL(for: kind) != nil }

    static func image(for kind: String, height: CGFloat = height) -> NSImage? {
        guard let url = resourceURL(for: kind),
              let source = NSImage(contentsOf: url),
              source.size.height > 0 else { return nil }
        let scale = height / source.size.height
        let size = NSSize(width: source.size.width * scale, height: height)
        let tinted = NSImage(size: size, flipped: false) { rect in
            source.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSColor.labelColor.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.isTemplate = true
        return tinted
    }

    /// An attachment sized to the menu bar font, so a provider's mark reads as
    /// part of its percentage.
    static func attachment(for kind: String, baselineOffset: CGFloat = -2.5) -> NSAttributedString? {
        guard let image = image(for: kind) else { return nil }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: baselineOffset, width: image.size.width, height: image.size.height)
        return NSAttributedString(attachment: attachment)
    }

    /// The warning mark the menu bar shows ahead of its numbers while a window
    /// needs attention, colored the same as the warning text.
    static func alertAttachment(color: NSColor, pointSize: CGFloat) -> NSAttributedString? {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        guard let symbol = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: "Alert")?
            .withSymbolConfiguration(configuration) else { return nil }
        let size = symbol.size
        let tinted = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        tinted.isTemplate = false
        let attachment = NSTextAttachment()
        attachment.image = tinted
        attachment.bounds = CGRect(x: 0, y: -2.5, width: size.width, height: size.height)
        return NSAttributedString(attachment: attachment)
    }

    private static func resourceURL(for kind: String) -> URL? {
        guard let name = resources[kind] else { return nil }
        return Bundle.main.url(forResource: name, withExtension: "svg", subdirectory: "Providers")
    }
}
