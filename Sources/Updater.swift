import Sparkle

/// Sparkle checks the appcast once a day and offers what it finds. The check the
/// settings window runs goes through here too, so a person asking and the timer
/// asking take the same path.
@MainActor
final class Updater {
    static let shared = Updater()

    private let controller = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    /// Creating the controller is what starts the scheduled checks, so this is
    /// called once at launch. Updates arrive as a dialog the person accepts;
    /// nothing installs behind their back.
    func start() {}

    func checkForUpdates() {
        controller.updater.checkForUpdates()
    }
}
