import SwiftUI

struct HotKeySettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                hotKeyRow(title: "区域截图", selection: $viewModel.regionHotKey)
                    .background(SpotlightAnchor { viewModel.regionPicker = $0 })
                hotKeyRow(title: "全屏截图", selection: $viewModel.displayHotKey)
                hotKeyRow(title: "窗口截图", selection: $viewModel.windowHotKey)
                hotKeyRow(title: "手动长截图", selection: $viewModel.longCaptureHotKey)
            } header: {
                Text("全局截图快捷键")
            } footer: {
                Text("保存后立即生效，重启应用后仍会保留。每个功能需使用不同的组合键。")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            SettingsGlassActionBar(status: viewModel.hotKeyStatus) {
                Button("恢复默认") {
                    viewModel.resetHotKeysToDefaults()
                }
                .modifier(SettingsGlassButtonModifier(prominent: false))

                Button("保存快捷键") {
                    viewModel.saveHotKeys()
                }
                .modifier(SettingsGlassButtonModifier(prominent: true))
            }
        }
    }

    private func hotKeyRow(title: String, selection: Binding<HotKeyOption>) -> some View {
        Picker(title, selection: selection) {
            ForEach(HotKeyOption.allCases, id: \.self) { option in
                Text(option.displayName).tag(option)
            }
        }
    }
}
