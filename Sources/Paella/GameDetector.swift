import AppKit
import CoreGraphics
import PaellaCore

/// Game mode: is the frontmost app a game? Either its Info.plist says so (`LSApplicationCategoryType`)
/// or one of its windows covers a whole display. The second covers games without a bundle category:
/// Wine/CrossOver/Whisky, Minecraft's java, many Steam ports.
enum GameDetector {
    static func isGame(_ app: NSRunningApplication) -> Bool {
        if let url = app.bundleURL,
           GameDetection.isGameCategory(Bundle(url: url)?.object(forInfoDictionaryKey: "LSApplicationCategoryType") as? String) {
            return true
        }
        return hasFullScreenWindow(pid: app.processIdentifier)
    }

    /// Window bounds and owner PID are readable without the Screen Recording permission (titles aren't).
    /// Both CGWindowList and CGDisplayBounds use global coordinates with the origin at the top left.
    private static func hasFullScreenWindow(pid: pid_t) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] else { return false }
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(UInt32(ids.count), &ids, &count) == .success else { return false }
        let screens = ids.prefix(Int(count)).map(CGDisplayBounds)
        return windows.contains { w in
            guard (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (w[kCGWindowLayer as String] as? NSNumber)?.intValue == 0, // normal windows, not menus or overlays
                  let dict = w[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict as CFDictionary) else { return false }
            return GameDetection.coversScreen(bounds, screens: screens)
        }
    }
}
