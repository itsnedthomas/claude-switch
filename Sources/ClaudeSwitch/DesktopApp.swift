import AppKit
import Foundation

/// The Claude desktop app keeps its own sign-in, apart from the Keychain slot Claude Code reads.
/// `desktop-switch.sh` (bundled) swaps it: quits the app, saves the current account's sign-in,
/// puts the chosen account's back and reopens the app. Sessions and settings are not touched.
enum DesktopApp {
    static let bundleID = "com.anthropic.claudefordesktop"

    static var dataDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude")
    }

    static var installed: Bool { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) != nil }

    static var script: URL? { Bundle.main.url(forResource: "desktop-switch", withExtension: "sh") }

    /// The account the desktop app last signed in as.
    static func signedInID() -> String? {
        guard let d = try? Data(contentsOf: dataDir.appendingPathComponent("config.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return j["lastKnownAccountUuid"] as? String
    }
}

extension AppState {
    func readDesktop() {
        guard !demo, DesktopApp.installed else { return }
        let id = DesktopApp.signedInID()
        if id != desktopID { desktopID = id }
    }

    /// Moves the Claude desktop app to this account. Separate from `switchTo`, so auto-switch
    /// never quits the app under you.
    func switchDesktop(to id: String) {
        guard desktopSwitching == nil, !demo, let script = DesktopApp.script else { return }
        let name = account(id)?.label ?? "that account"
        let alert = NSAlert()
        alert.messageText = "Switch the Claude app to \(name)?"
        alert.informativeText = "Claude quits and reopens signed in as \(name). Chats running in the app stop; "
            + "your sessions stay in its sidebar. The first time, you sign in to \(name) once in the app."
        alert.addButton(withTitle: "Switch")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        desktopSwitching = id
        log("desktop app: switching to \(name)")
        let path = script.path
        Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = [path, id]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            let (ok, text): (Bool, String) = {
                do {
                    try p.run()
                    let t = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    p.waitUntilExit()
                    return (p.terminationStatus == 0, t)
                } catch {
                    return (false, error.localizedDescription)
                }
            }()
            let last = text.split(separator: "\n").last.map(String.init) ?? ""
            await MainActor.run {
                self.desktopSwitching = nil
                self.readDesktop()
                if ok {
                    self.status = "Claude app: \(name)"
                    self.log("desktop app: now \(name)")
                    self.notify("Claude app switched", body: last.isEmpty ? "Signed in as \(name)." : last)
                } else {
                    self.status = "Claude app switch stopped"
                    self.log("desktop app: switch failed: \(last)")
                    self.notify("Claude app not switched", body: last.isEmpty ? "Nothing was changed." : last)
                }
            }
        }
    }
}
