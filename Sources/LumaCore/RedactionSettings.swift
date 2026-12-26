import Foundation

public struct RedactionSettings: Codable, Equatable, Sendable {
    public var recentStyle: RedactionStyle
    public var intensity: Double
    public var brushWidth: Double
    public var solidFill: SolidRedactionFill

    public static let userDefaultsKey = "ClipForge.redactionSettings"
    public static let defaults = RedactionSettings()

    public init(recentStyle: RedactionStyle = .gaussianBlur, intensity: Double = 0.7, brushWidth: Double = 0.025, solidFill: SolidRedactionFill = .black) {
        self.recentStyle = recentStyle
        self.intensity = min(1, max(0, intensity))
        self.brushWidth = min(1, max(0.001, brushWidth))
        self.solidFill = solidFill
    }

    public static func load(from defaults: UserDefaults = .standard) -> RedactionSettings {
        guard let data = defaults.data(forKey: userDefaultsKey), let value = try? JSONDecoder().decode(Self.self, from: data) else { return .defaults }
        return value
    }

    @discardableResult public func save(to defaults: UserDefaults = .standard) -> Bool {
        guard let data = try? JSONEncoder().encode(self) else { return false }
        defaults.set(data, forKey: Self.userDefaultsKey)
        return true
    }
}
