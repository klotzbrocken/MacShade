import AppKit
import Foundation

enum GameStop {
    /// Ask this application to quit normally. Never send a Unix signal as fallback.
    static func quit(pid: pid_t) -> Bool {
        guard pid > 0, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return false }
        return app.terminate()
    }
}
