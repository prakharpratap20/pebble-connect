import Foundation
import ServiceManagement

/// Registers the app to open automatically at login (System Settings → General → Login Items).
/// Only registers the installed copy in ~/Applications, so build copies never get registered.
enum LoginItem {
    static func ensureRegistered(log: (String) -> Void) {
        let installed = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Pebble Connect.app").path
        guard Bundle.main.bundlePath == installed else {
            log("Open at login: skipped (not running from ~/Applications)")
            return
        }
        let service = SMAppService.mainApp
        switch service.status {
        case .enabled:
            log("Open at login: on")
        case .requiresApproval:
            log("Open at login: needs approval in System Settings → General → Login Items")
        default:
            do {
                try service.register()
                log("Open at login: turned on")
            } catch {
                log("Open at login: could not register — \(error.localizedDescription)")
            }
        }
    }
}
