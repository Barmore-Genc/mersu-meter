import AppKit
import CoreGraphics

/// How long the Mac has gone without a keystroke or a click. Nobody is reading
/// the meter then, so it is read rarely instead of every few minutes.
enum Idle {
    /// Long enough to cover reading a page or watching something.
    static let threshold: TimeInterval = 10 * 60

    /// How long ago the last keystroke or click was, keyboard and mouse both. It
    /// says when, never what, so it needs no Input Monitoring or Accessibility
    /// permission the way an event tap or a global monitor would.
    static var seconds: TimeInterval {
        CGEventSource.secondsSinceLastEventType(
            .combinedSessionState,
            eventType: CGEventType(rawValue: ~0)!
        )
    }

    static var noOneThere: Bool { seconds >= threshold }
}

/// A locked or sleeping screen cannot show a number, so reading it would wake the
/// CPU for nothing.
enum Display {
    private static var locked = false
    private static var asleep = false

    static var isOff: Bool { locked || asleep || CGDisplayIsAsleep(CGMainDisplayID()) != 0 }

    /// Drops what the notifications claimed, so the state is rebuilt from the
    /// display itself.
    static func forget() {
        locked = false
        asleep = false
    }

    static var reason: String {
        if locked { return "locked" }
        if asleep || CGDisplayIsAsleep(CGMainDisplayID()) != 0 { return "asleep" }
        return "on"
    }

    private final class Handler {
        let run: () -> Void
        init(run: @escaping () -> Void) { self.run = run }
    }

    private static var handler: Handler?

    /// Calls `run` on the main queue whenever the screen goes dark or comes back,
    /// by sleeping, locking, or waking.
    static func observe(_ run: @escaping () -> Void) {
        let box = Handler(run: run)
        handler = box

        func watch(_ center: NotificationCenter, _ name: Notification.Name, _ change: @escaping () -> Void) {
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                change()
                box.run()
            }
        }

        let workspace = NSWorkspace.shared.notificationCenter
        watch(workspace, NSWorkspace.screensDidSleepNotification) { Display.asleep = true }
        watch(workspace, NSWorkspace.screensDidWakeNotification) { Display.asleep = false }
        watch(workspace, NSWorkspace.sessionDidResignActiveNotification) { Display.locked = true }
        watch(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { Display.locked = false }

        // The lock screen is the login window's business, not the workspace's.
        let loginWindow = DistributedNotificationCenter.default()
        watch(loginWindow, Notification.Name("com.apple.screenIsLocked")) { Display.locked = true }
        watch(loginWindow, Notification.Name("com.apple.screenIsUnlocked")) { Display.locked = false }
    }
}
