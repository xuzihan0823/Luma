import CoreGraphics
import Foundation

/// A front-to-back snapshot for one frozen display. Never retain window titles or query on mouse move.
struct RegionWindowTarget: Equatable, Sendable {
    let id: CGWindowID
    let owner: pid_t
    let frame: CGRect

    static func load(screen: CGRect, primaryMaxY: CGFloat) async -> [Self] {
        guard !Task.isCancelled,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                    kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { target(from: $0, screen: screen, primaryMaxY: primaryMaxY) }
    }

    static func target(from info: [String: Any], screen: CGRect, primaryMaxY: CGFloat) -> Self? {
        guard info[kCGWindowLayer as String] as? Int == 0,
              let owner = info[kCGWindowOwnerPID as String] as? pid_t,
              owner != ProcessInfo.processInfo.processIdentifier,
              let id = info[kCGWindowNumber as String] as? CGWindowID,
              (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return nil }
        let frame = CGRect(x: rect.minX - screen.minX, y: primaryMaxY - rect.maxY - screen.minY,
                           width: rect.width, height: rect.height)
        let visible = frame.intersection(CGRect(origin: .zero, size: screen.size))
        guard visible.width >= 2, visible.height >= 2 else { return nil }
        return Self(id: id, owner: owner, frame: visible)
    }
}
