import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: LauncherCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        LauncherPreferences.applyIcon()
        LauncherPreferences.restoreFinderIcon()
        coordinator = LauncherCoordinator()
        coordinator?.start()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        coordinator?.reopen()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        coordinator?.invalidate()
    }
}

@main
@MainActor
enum LauncherApplication {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
