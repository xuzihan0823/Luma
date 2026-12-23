import AppKit
import CoreGraphics

@MainActor
enum SystemSettingsWindowTracker {
    private static let bundleIdentifier = "com.apple.systempreferences"

    static var isSystemSettingsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }

    /// Returns the frontmost main System Settings window frame in AppKit screen coordinates (bottom-left origin).
    /// Matches strictly by owner PID and window layer, never kCGWindowName, so it works before Screen Recording permission is granted.
    static func systemSettingsWindowFrame() -> CGRect? {
        let runningApps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        let pids = Set(runningApps.map(\.processIdentifier))
        guard !pids.isEmpty else { return nil }

        guard let infoList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }

        guard let primaryScreenHeight = primaryDisplayMaxY() else { return nil }

        var candidates: [CGRect] = []
        for info in infoList {
            guard let ownerPID = info[kCGWindowOwnerPID as String] as? pid_t,
                  pids.contains(ownerPID) else {
                continue
            }

            let layer = info[kCGWindowLayer as String] as? Int ?? -1
            guard layer == 0 else { continue }

            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let cgRect = CGRect(dictionaryRepresentation: boundsDict) else {
                continue
            }

            // Ignore tiny helper / sheet / popover windows; System Settings main window is >= 360x280.
            guard cgRect.width >= 360, cgRect.height >= 280 else { continue }

            let appKitY = primaryScreenHeight - cgRect.origin.y - cgRect.size.height
            let appKitRect = CGRect(
                x: cgRect.origin.x,
                y: appKitY,
                width: cgRect.size.width,
                height: cgRect.size.height
            )
            candidates.append(appKitRect)
        }

        // CGWindowListCopyWindowInfo returns front-to-back order; prefer the largest frontmost main window.
        return candidates.max(by: { ($0.width * $0.height) < ($1.width * $1.height) })
    }

    /// Computes the docked HUD frame anchored across the bottom of System Settings' right-hand content pane.
    static func anchoredHUDFrame(
        for settingsFrame: CGRect?,
        hudHeight: CGFloat
    ) -> CGRect {
        if let settingsFrame {
            let screen = screenContaining(rect: settingsFrame) ?? NSScreen.main ?? NSScreen.screens.first
            let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)

            let sidebarAllowance = min(215, settingsFrame.width * 0.30)
            let rightPaneWidth = settingsFrame.width - sidebarAllowance
            let hudWidth = min(max(472, rightPaneWidth - 16), min(548, visibleFrame.width - 32))

            var x = settingsFrame.maxX - hudWidth - 12
            var y = settingsFrame.minY + 10

            // Clamp within the visible screen area so the HUD never gets cut off.
            x = min(max(x, visibleFrame.minX + 12), visibleFrame.maxX - hudWidth - 12)
            y = min(max(y, visibleFrame.minY + 12), visibleFrame.maxY - hudHeight - 12)

            return CGRect(x: x.rounded(), y: y.rounded(), width: hudWidth.rounded(), height: hudHeight)
        }

        // Fallback while System Settings is still opening: sit cleanly near bottom-center of active screen.
        let mouseLocation = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouseLocation) })
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let hudWidth: CGFloat = min(476, visibleFrame.width - 40)
        let x = visibleFrame.midX - hudWidth / 2
        let y = visibleFrame.minY + 88
        return CGRect(x: x.rounded(), y: y.rounded(), width: hudWidth.rounded(), height: hudHeight)
    }

    private static func primaryDisplayMaxY() -> CGFloat? {
        if let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) {
            return primary.frame.maxY
        }
        return NSScreen.screens.first?.frame.maxY
    }

    private static func screenContaining(rect: CGRect) -> NSScreen? {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        if let direct = NSScreen.screens.first(where: { $0.frame.contains(center) }) {
            return direct
        }
        return NSScreen.screens.max(by: { lhs, rhs in
            let li = lhs.frame.intersection(rect)
            let ri = rhs.frame.intersection(rect)
            return (li.width * li.height) < (ri.width * ri.height)
        })
    }
}
