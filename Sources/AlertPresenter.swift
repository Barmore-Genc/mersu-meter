import AppKit
import SwiftUI
import UserNotifications

/// System notifications for an alert, sent only while the person has allowed
/// them for Meter.
enum AlertNotifications {
    static func status(_ completion: @escaping (UNAuthorizationStatus) -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            DispatchQueue.main.async { completion(status) }
        }
    }

    static func request(_ completion: @escaping (Bool) -> Void) {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { Log.error("notifications: \(error.localizedDescription)") }
            DispatchQueue.main.async { completion(granted) }
        }
    }

    static func send(_ hit: AlertHit) {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                let content = UNMutableNotificationContent()
                content.title = hit.notificationTitle
                content.body = hit.body
                content.sound = .default
                let stamp = Int(Date().timeIntervalSince1970)
                let request = UNNotificationRequest(
                    identifier: "dev.bgenc.mersu.meter.alert.\(hit.provider).\(hit.window).\(stamp)",
                    content: content,
                    trigger: nil
                )
                center.add(request) { error in
                    if let error { Log.error("notifications: \(error.localizedDescription)") }
                }
            default:
                Log.warn("notifications: not allowed for Mersu Meter, skipped the alert for \(hit.title)")
            }
        }
    }
}

/// A banner should show even while Meter is the active app, since the alert is
/// usually about something the person is working in right now.
final class AlertNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }
}

/// The popup an alert can raise: a small floating window in the middle of the
/// screen saying which window turned red and why.
@MainActor
final class AlertWindowController {
    private var window: NSWindow?
    private var hosting: NSHostingController<AlertPopupView>?

    func show(_ hits: [AlertHit], warningColor: NSColor) {
        let view = AlertPopupView(
            hits: hits,
            accent: Color(nsColor: warningColor),
            dismiss: { [weak self] in self?.close() }
        )

        if let hosting, let window {
            hosting.rootView = view
            window.orderFrontRegardless()
            return
        }

        let controller = NSHostingController(rootView: view)
        // The hosting controller only knows its size after a layout pass, so
        // laying it out first keeps the window from being placed by a size it
        // is about to grow out of.
        controller.view.layoutSubtreeIfNeeded()
        let fitting = controller.view.fittingSize
        let created = NSWindow(contentViewController: controller)
        created.title = "Mersu Meter Alert"
        created.styleMask = [.titled, .closable]
        created.isReleasedWhenClosed = false
        created.level = .floating
        created.hidesOnDeactivate = false
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        hosting = controller
        window = created
        if fitting.width > 1, fitting.height > 1 {
            created.setContentSize(fitting)
        }

        position(created)
        NSApp.activate(ignoringOtherApps: true)
        created.makeKeyAndOrderFront(nil)
        // SwiftUI can still settle its height after the window is on screen,
        // so the corner it sits in is settled once more with the real size.
        DispatchQueue.main.async { [weak self] in
            self?.position(created)
        }
        Log.info("alert popup: \(hits.count) alert\(hits.count == 1 ? "" : "s") in \(created.frame)")
    }

    func close() {
        window?.orderOut(nil)
    }

    private func position(_ window: NSWindow) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            window.center()
            return
        }
        let visible = screen.visibleFrame
        let size = window.frame.size
        window.setFrameOrigin(NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2
        ))
    }
}

struct AlertPopupView: View {
    let hits: [AlertHit]
    let accent: Color
    var dismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(accent)
                Text(hits.count == 1 ? "Usage alert" : "\(hits.count) usage alerts")
                    .font(.system(size: 13, weight: .semibold))
            }

            ForEach(hits) { hit in
                VStack(alignment: .leading, spacing: 2) {
                    Text(hit.title)
                        .font(.system(size: 12, weight: .medium))
                    Text(hit.body)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button("Dismiss", action: dismiss)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 380, alignment: .leading)
    }
}
