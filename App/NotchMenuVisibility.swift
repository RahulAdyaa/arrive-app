import AppKit

@MainActor
enum NotchMenuVisibility {
    /// Check once when considering a routine event. A full-screen Space in
    /// another process can leave both AppKit's presentation flags and the
    /// screen's visible top inset unchanged on a notched Mac.
    static func hiddenInFullScreen(on screen: NSScreen) -> Bool {
        guard screen.safeAreaInsets.top > 0,
              let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [[String: Any]] else { return false }
        // Use Quartz coordinates for both sides of the comparison, including
        // displays offset from the origin. No titles or images are needed.
        return hiddenInFullScreen(display: CGDisplayBounds(number.uint32Value),
                                  safeTop: screen.safeAreaInsets.top, frontPID: pid, windows: windows)
    }

    static func hiddenInFullScreen(display: CGRect, safeTop: CGFloat, frontPID: pid_t,
                                   windows: [[String: Any]]) -> Bool {
        let strip = CGRect(origin: display.origin, size: CGSize(width: display.width, height: safeTop))
        var fillsDisplay = false
        var menuPresent = false
        var menuCovered = false
        for info in windows {
            guard let layer = info[kCGWindowLayer as String] as? Int else { continue }
            let menu = layer == NSWindow.Level.mainMenu.rawValue
            let cover = layer == NSWindow.Level.mainMenu.rawValue + 1
            let foreground = layer == NSWindow.Level.normal.rawValue &&
                info[kCGWindowOwnerPID as String] as? pid_t == frontPID
            guard menu || cover || foreground, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { continue }

            // On a notched display a hidden full-screen menu can remain
            // on-screen beneath a strip one level higher. A status icon or
            // a strip on another display does not cover this menu.
            if menu || cover {
                let overlap = bounds.intersection(strip)
                guard overlap.width >= strip.width - 1, overlap.height >= safeTop / 2 else { continue }
                if menu { menuPresent = true }
                if cover && bounds.height <= safeTop + 2 { menuCovered = true }
                continue
            }
            // Full-screen windows may start at the display edge or just below
            // the camera. They extend through the normal Dock area.
            if abs(bounds.minX - display.minX) <= 1, abs(bounds.maxX - display.maxX) <= 1,
               abs(bounds.maxY - display.maxY) <= 1,
               bounds.minY >= display.minY - 1, bounds.minY <= strip.maxY + 2 {
                fillsDisplay = true
            }
        }
        return fillsDisplay && (!menuPresent || menuCovered)
    }
}
