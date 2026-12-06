import Foundation
import IOKit.ps

/// A laptop on battery wakes the app less often, since every refresh costs a
/// little power and the numbers barely move between them.
enum Power {
    static var onBattery: Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return false }
        let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] ?? []

        for source in sources {
            guard let info = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  let state = info[kIOPSPowerSourceStateKey] as? String else { continue }
            if state == kIOPSBatteryPowerValue { return true }
        }
        return false
    }

    private final class Handler {
        let run: () -> Void
        init(run: @escaping () -> Void) { self.run = run }
    }

    private static var handler: Handler?

    /// Calls `run` on the main run loop whenever the Mac switches between battery
    /// and power, so the refresh interval follows it without a relaunch.
    static func observe(_ run: @escaping () -> Void) {
        let box = Handler(run: run)
        handler = box

        let context = Unmanaged.passUnretained(box).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue().run()
        }, context)?.takeRetainedValue() else { return }

        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
    }
}
