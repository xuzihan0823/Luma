import Foundation
import SwiftUI

/// Recording preferences shared by the recording setup window and the Settings panel.
@MainActor
final class RecordingSettings: ObservableObject {
    static let frameRates = [30, 60]
    static let countdownOptions = [0, 3, 5, 10]
    static let defaultFolder = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)
        .first!.appendingPathComponent("Luma", isDirectory: true)

    private static let optionsKey = "ClipForge.recordingOptions"
    private static let folderKey = "ClipForge.recordingFolder"

    private let defaults: UserDefaults

    @Published var options: RecordingOptions {
        didSet { persistOptions() }
    }

    @Published var folder: URL {
        didSet { defaults.set(folder.path, forKey: Self.folderKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        options = Self.loadOptions(from: defaults)
        if let path = defaults.string(forKey: Self.folderKey), !path.isEmpty {
            folder = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            folder = Self.defaultFolder
        }
    }

    var isDefaultFolder: Bool {
        folder.standardizedFileURL.path == Self.defaultFolder.standardizedFileURL.path
    }

    func resetFolder() {
        folder = Self.defaultFolder
    }

    private static func loadOptions(from defaults: UserDefaults) -> RecordingOptions {
        guard let data = defaults.data(forKey: optionsKey),
              var loaded = try? JSONDecoder().decode(RecordingOptions.self, from: data) else {
            return RecordingOptions()
        }
        if !frameRates.contains(loaded.fps) { loaded.fps = RecordingOptions().fps }
        if !countdownOptions.contains(loaded.countdown) { loaded.countdown = RecordingOptions().countdown }
        return loaded
    }

    private func persistOptions() {
        guard let data = try? JSONEncoder().encode(options) else { return }
        defaults.set(data, forKey: Self.optionsKey)
    }
}
