import AppKit
import ServiceManagement

/// Turns on "launch at login" once, on the first run of a build that has this; the user can still
/// switch it off in Settings and it stays off.
enum LoginItem {
    static func enableOnce() {
        let key = "loginItemConfigured"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        guard SMAppService.mainApp.status != .enabled else { return }
        do { try SMAppService.mainApp.register() } catch { NSLog("Launch at login: \(error)") }
    }
}
