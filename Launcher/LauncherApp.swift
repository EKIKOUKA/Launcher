import AppKit
import Darwin
import Carbon

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let devBundleID = "com.makoto.launcher.dev"
    private var coordinator: LauncherCoordinator?
    private var handoffTimer: Timer?
    private var lockDescriptor: Int32 = -1
    private var hasStarted = false
    private var waitedForDev = false
    private var launchedAtLogin = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue
            == AEKeyword(keyAELaunchedAsLogInItem)
        NSApp.setActivationPolicy(.accessory)
        LauncherPreferences.applyIcon()
        LauncherPreferences.restoreFinderIcon()
        LauncherPreferences.configureLoginItem()
        LauncherDockPin.configureOnFirstLaunch()
        updateInputOwnership()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateInputOwnership() }
        }
        RunLoop.main.add(timer, forMode: .common)
        handoffTimer = timer
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        coordinator?.reopen()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        handoffTimer?.invalidate()
        releaseInputOwnership()
    }

    private func updateInputOwnership() {
        let isDev = Bundle.main.bundleIdentifier == Self.devBundleID
        if !isDev, NSRunningApplication.runningApplications(withBundleIdentifier: Self.devBundleID)
            .contains(where: { !$0.isTerminated }) {
            waitedForDev = true
            releaseInputOwnership()
            return
        }
        guard coordinator == nil else { return }

        // キー割り当ての復元が終わるまで、もう一方のプロセスは待機する。
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("com.makoto.launcher.input.lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { return }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            return
        }

        lockDescriptor = descriptor
        let coordinator = LauncherCoordinator()
        self.coordinator = coordinator
        coordinator.start(showWindow: !hasStarted && !waitedForDev && !launchedAtLogin)
        hasStarted = true
    }

    private func releaseInputOwnership() {
        coordinator?.invalidate()
        coordinator = nil
        if lockDescriptor >= 0 {
            close(lockDescriptor)
            lockDescriptor = -1
        }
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
