import AppKit
import Foundation

@MainActor
enum Uninstaller {
    nonisolated static var bundleID: String { Bundle.main.bundleIdentifier ?? "com.example.LANSpeed" }

    nonisolated static var library: URL {
        FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library")
    }

    nonisolated static var supportDirectory: URL {
        library.appending(path: "Application Support/\(bundleID)")
    }

    private static var leftovers: [URL] {
        ["Application Support/\(bundleID)",
         "Caches/\(bundleID)",
         "Saved Application State/\(bundleID).savedState",
         "HTTPStorages/\(bundleID)",
         "HTTPStorages/\(bundleID).binarycookies",
         "Logs/\(bundleID)",
         "Preferences/\(bundleID).plist"]
            .map { library.appending(path: $0) }
    }

    static func confirmAndRun(model: AppModel) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Uninstall LAN Speed?"
        alert.informativeText = """
        This deletes your test history and settings, moves the app to the Trash and quits.

        macOS keeps its own permission records (Local Network, Location). Apps cannot delete those.
        """
        alert.addButton(withTitle: "Cancel")                      // default button
        alert.addButton(withTitle: "Uninstall").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        let app = Bundle.main.bundleURL
        // Guard rails: never delete on a malformed identifier or a non-app path.
        guard bundleID.split(separator: ".").count >= 3, !bundleID.contains("/"),
              app.pathExtension == "app" else {
            return report("Uninstall stopped", "Unexpected app identifier or location. Nothing was deleted.")
        }
        guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil else {
            return report("Cannot uninstall", "This is a sandboxed build, which cannot remove itself. Drag it to the Trash.")
        }

        model.shutDown()

        // Trash the bundle first: if that fails (for example when run from the disk
        // image), the user's data is still intact.
        NSWorkspace.shared.recycle([app]) { @Sendable _, error in
            let message = error?.localizedDescription
            Task { @MainActor in
                if let message {
                    report("Could not move the app to the Trash",
                           "\(message)\n\nCopy the app to Applications and try again. No data was deleted. Please relaunch the app.")
                    NSApp.terminate(nil)
                } else {
                    removeDataAndExit()
                }
            }
        }
    }

    private static func removeDataAndExit() {
        UserDefaults.standard.removePersistentDomain(forName: bundleID)
        var failed: [String] = []
        for url in leftovers where FileManager.default.fileExists(atPath: url.path) {
            do { try FileManager.default.removeItem(at: url) }
            catch { failed.append(url.path) }
        }
        if !failed.isEmpty {
            report("Some files could not be removed", failed.joined(separator: "\n"))
        }
        scheduleFinalSweep()
        exit(0)      // skip normal termination so AppKit does not write state again
    }

    /// The preferences daemon and AppKit can rewrite files while we are still running,
    /// so a tiny shell waits for this process to end and sweeps once more.
    /// Paths are passed as arguments, never spliced into the script.
    private static func scheduleFinalSweep() {
        let script = """
        pid="$1"; domain="$2"; shift 2
        n=0
        while /bin/kill -0 "$pid" 2>/dev/null && [ "$n" -lt 100 ]; do /bin/sleep 0.1; n=$((n+1)); done
        /usr/bin/defaults delete "$domain" >/dev/null 2>&1
        for path in "$@"; do /bin/rm -rf -- "$path"; done
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script, "sweep", String(getpid()), bundleID] + leftovers.map(\.path)
        try? process.run()
    }

    private static func report(_ title: String, _ detail: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.runModal()
    }
}
