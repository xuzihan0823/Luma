import Foundation

public enum ScreenRecordingPermissionStatus: String, Codable, Equatable, Sendable {
    case unchecked
    case denied
    case authorized
    case needsRestart
    case checkFailed

    public var title: String {
        switch self {
        case .unchecked:
            return "尚未检查"
        case .denied:
            return "尚未授权"
        case .authorized:
            return "已授权"
        case .needsRestart:
            return "需要重新检查或重启"
        case .checkFailed:
            return "检查失败"
        }
    }

    public var message: String {
        switch self {
        case .unchecked:
            return "ClipForge 还没有检查屏幕录制权限。"
        case .denied:
            return "屏幕录制权限用于读取屏幕内容并生成截图，截图只保存在本机。"
        case .authorized:
            return "ClipForge 已经可以读取屏幕并生成截图。"
        case .needsRestart:
            return "如果你刚刚打开了权限，请返回 ClipForge 重新检查。部分 macOS 版本可能需要重新启动应用。"
        case .checkFailed:
            return "无法确认屏幕录制权限，请稍后重试。"
        }
    }

    public var isAuthorized: Bool {
        self == .authorized
    }
}
