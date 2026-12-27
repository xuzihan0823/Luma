import AppKit
import SwiftUI
import LumaCore

@MainActor
final class ClipboardSettings: ObservableObject {
    private let defaults: UserDefaults
    var onChange: (() -> Void)?

    @Published var recovery: Bool {
        didSet {
            defaults.set(recovery, forKey: "Luma.clipboard.recovery")
            onChange?()
        }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        recovery = defaults.bool(forKey: "Luma.clipboard.recovery")
    }
}

struct ClipboardSettingsSection: View {
    @ObservedObject var settings: ClipboardSettings

    var body: some View {
        Section {
            Toggle(L10n.text("一键恢复剪贴板接力"), isOn: $settings.recovery)
        } header: {
            Text(L10n.text("剪贴板"))
        } footer: {
            Text(L10n.text("仅在点击菜单栏中的恢复命令时重启本机接力服务，可能短暂中断其他接力任务。"))
        }
    }
}
