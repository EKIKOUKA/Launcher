import AppKit

@MainActor
enum LauncherDockPin {
    private static let domain = "com.apple.dock" as CFString
    private static let appsKey = "persistent-apps" as CFString
    private static let completedKey = "initialDockPinCompleted"

    static func configureOnFirstLaunch() {
        let bundle = Bundle.main
        let defaults = UserDefaults.standard
        guard bundle.bundleIdentifier == "com.makoto.launcher",
              !defaults.bool(forKey: completedKey) else { return }

        // Use the installed copy, so a build or a mounted disk image never leaves a Dock shortcut.
        let url = bundle.bundleURL.standardizedFileURL
        guard url.path.hasPrefix("/Applications/") ||
              url.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path + "/")
        else { return }

        guard CFPreferencesAppSynchronize(domain),
              let apps = CFPreferencesCopyAppValue(appsKey, domain) as? [[String: Any]] else {
            LauncherDiagnostics.record("could not read Dock application shortcuts")
            return
        }

        let updated = insertingLauncher(in: apps, url: url)
        if let updated {
            CFPreferencesSetAppValue(appsKey, updated as CFArray, domain)
            guard CFPreferencesAppSynchronize(domain) else {
                LauncherDiagnostics.record("could not save Launcher Dock shortcut")
                return
            }
            // Dock reloads persistent shortcuts when it restarts.
            if let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
               !dock.terminate() {
                LauncherDiagnostics.record("Launcher Dock shortcut saved; Dock reload deferred")
            }
        }
        defaults.set(true, forKey: completedKey)
    }

    static func insertingLauncher(in apps: [[String: Any]], url: URL) -> [[String: Any]]? {
        let duplicate = apps.contains { tile in
            guard let data = tile["tile-data"] as? [String: Any] else { return false }
            if data["bundle-identifier"] as? String == "com.makoto.launcher" { return true }
            guard let fileData = data["file-data"] as? [String: Any],
                  let location = fileData["_CFURLString"] as? String else { return false }
            let existingURL = location.hasPrefix("/") ? URL(fileURLWithPath: location) : URL(string: location)
            return existingURL?.standardizedFileURL.path == url.path
        }
        guard !duplicate else { return nil }

        let tile: [String: Any] = [
            "tile-type": "file-tile",
            "tile-data": [
                "bundle-identifier": "com.makoto.launcher",
                "file-label": "Launcher",
                "file-type": 41,
                "file-data": ["_CFURLString": url.absoluteString, "_CFURLStringType": 15]
            ]
        ]
        // Finder is fixed by the system, before the persistent app list.
        return [tile] + apps
    }
}
