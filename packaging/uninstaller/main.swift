// Uninstall ClipKeep — a tiny signed app (not a shell script) so macOS
// shows a normal app prompt instead of Terminal/Gatekeeper script friction.
// Behaviour is unchanged from the old .command: confirm first, quit
// ClipKeep, remove the app and its preferences, then separately ask
// whether to keep or delete the clips. Nothing is deleted silently.
import Cocoa

let appPath = "/Applications/ClipKeep.app"
let bundleID = "io.starterdev.clipkeep"
let home = FileManager.default.homeDirectoryForCurrentUser.path
let prefsPath = "\(home)/Library/Preferences/\(bundleID).plist"
let dataPath = "\(home)/Library/Application Support/ClipKeep"
let cachesPath = "\(home)/Library/Caches/\(bundleID)"

func alert(_ title: String, _ body: String, buttons: [String]) -> Int {
    let a = NSAlert()
    a.messageText = title
    a.informativeText = body
    a.alertStyle = .warning
    for b in buttons { a.addButton(withTitle: b) }
    NSApp.activate(ignoringOtherApps: true)
    return a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)

        let fm = FileManager.default
        let appExists = fm.fileExists(atPath: appPath)
        let prefsExist = fm.fileExists(atPath: prefsPath)

        if !appExists && !prefsExist && !fm.fileExists(atPath: dataPath) {
            _ = alert("ClipKeep is not installed",
                      "No ClipKeep app, preferences, or clips were found on this Mac. Nothing was removed.",
                      buttons: ["OK"])
            NSApp.terminate(nil)
            return
        }

        // 1. Confirm first — nothing happens without an explicit click.
        var removes: [String] = []
        if appExists { removes.append("• \(appPath)") }
        if prefsExist { removes.append("• \(prefsPath) (preferences)") }
        let choice = alert(
            "Uninstall ClipKeep?",
            "This will quit ClipKeep and remove:\n\n\(removes.joined(separator: "\n"))\n\nYour clips are not touched yet — you will be asked about them separately.",
            buttons: ["Uninstall", "Cancel"])
        guard choice == 0 else {
            _ = alert("Cancelled", "Nothing was removed.", buttons: ["OK"])
            NSApp.terminate(nil)
            return
        }

        // 2. Quit ClipKeep if it is running (graceful, then force).
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        for app in running { app.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline,
              !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
            Thread.sleep(forTimeInterval: 0.2)
        }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            app.forceTerminate()
        }

        // 3. Remove the app and its preferences; report any failure.
        var failures: [String] = []
        for path in [appPath, prefsPath] where fm.fileExists(atPath: path) {
            do { try fm.removeItem(atPath: path) }
            catch { failures.append("\(path) — \(error.localizedDescription)") }
        }
        // Clear the defaults domain too (cfprefsd may hold a cached copy).
        let defaults = Process()
        defaults.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        defaults.arguments = ["delete", bundleID]
        defaults.standardOutput = FileHandle.nullDevice
        defaults.standardError = FileHandle.nullDevice
        try? defaults.run()
        defaults.waitUntilExit()

        if !failures.isEmpty {
            _ = alert("Some items could not be removed",
                      failures.joined(separator: "\n") +
                      "\n\nYou may need to drag ClipKeep.app to the Trash yourself. Your clips were not touched.",
                      buttons: ["OK"])
            NSApp.terminate(nil)
            return
        }

        // 4. Separately ask about the clips — default is to keep them.
        var clipsNote = ""
        if fm.fileExists(atPath: dataPath) {
            let clipsChoice = alert(
                "Delete your clips too?",
                "Your clips are still on this Mac:\n\n\(dataPath)\n\nKeeping them means a future reinstall picks up right where you left off. Deleting them cannot be undone.",
                buttons: ["Keep My Clips", "Delete My Clips"])
            if clipsChoice == 1 {
                var clipFailures: [String] = []
                for path in [dataPath, cachesPath] where fm.fileExists(atPath: path) {
                    do { try fm.removeItem(atPath: path) }
                    catch { clipFailures.append("\(path) — \(error.localizedDescription)") }
                }
                clipsNote = clipFailures.isEmpty
                    ? "Your clips were deleted."
                    : "Some clip data could not be removed:\n\(clipFailures.joined(separator: "\n"))"
            } else {
                clipsNote = "Your clips were kept at \(dataPath)."
            }
        }

        _ = alert("ClipKeep uninstalled",
                  "The app and its preferences were removed." +
                  (clipsNote.isEmpty ? "" : "\n\n\(clipsNote)") +
                  "\n\nThanks for trying ClipKeep — StarterDev",
                  buttons: ["OK"])
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
