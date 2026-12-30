import Foundation

@MainActor
enum LauncherDiagnostics {
    static func record(_ message: String) {
        let directory = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Launcher", isDirectory: true)
        let log = directory.appendingPathComponent("Launcher.log")
        let previous = directory.appendingPathComponent("Launcher.previous.log")

        do {
            let files = FileManager.default
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
            let entry = Data("\(Date().ISO8601Format()) [Launcher] \(message)\n".utf8)

            if files.fileExists(atPath: log.path) {
                let size = try log.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                if size + entry.count > 512 * 1024 {
                    if files.fileExists(atPath: previous.path) { try files.removeItem(at: previous) }
                    try files.moveItem(at: log, to: previous)
                }
            }

            if files.fileExists(atPath: log.path) {
                let handle = try FileHandle(forWritingTo: log)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: entry)
            } else {
                try entry.write(to: log, options: .atomic)
            }
        } catch {
            NSLog("[Launcher] %@ (log write failed: %@)", message, error.localizedDescription)
        }
    }
}
