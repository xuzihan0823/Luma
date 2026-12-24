import SwiftUI

struct HotKeySettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                hotKeyRow("区域截图", .region)
                    .background(SpotlightAnchor { viewModel.regionPicker = $0 })
                hotKeyRow("全屏截图", .display)
                hotKeyRow("窗口截图", .window)
                hotKeyRow("手动长截图", .longCapture)
                hotKeyRow("屏幕录制", .screenRecording)
            } header: {
                Text("全局快捷键")
            } footer: {
                Text("点「录入」后，按住 ⌘、⌥ 或 ⌃ 再按其他键，可同时按住 ⇧。按 Esc 取消。\n也可从列表选择预设。每个功能需使用不同的组合键，保存后生效。")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            SettingsGlassActionBar(status: viewModel.recordingCommand == nil ? viewModel.hotKeyStatus : nil) {
                Button("恢复默认") {
                    viewModel.resetHotKeysToDefaults()
                }
                .modifier(SettingsGlassButtonModifier(prominent: false))

                Button("保存快捷键") {
                    viewModel.saveHotKeys()
                }
                .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(viewModel.recordingCommand != nil)
        }
    }

    private func hotKeyRow(_ title: String, _ command: GlobalHotKeyCommand) -> some View {
        let active = viewModel.recordingCommand == command
        let selection = Binding(
            get: { viewModel.currentHotKeys.option(for: command) },
            set: { viewModel.setHotKey($0, for: command) }
        )
        return HStack(spacing: 12) {
            Text(title)
            Spacer()
            if active {
                Text(viewModel.recordingHint)
                    .foregroundStyle(Color.accentColor)
                    .fontWeight(.medium)
            } else {
                Picker(title, selection: selection) {
                    if !HotKeyOption.presets.contains(selection.wrappedValue) {
                        Text(selection.wrappedValue.displayName).tag(selection.wrappedValue)
                        Divider()
                    }
                    ForEach(HotKeyOption.presets, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .menuStyle(.button)
                .modifier(SettingsGlassButtonModifier(prominent: false))
                .fixedSize()
                .disabled(viewModel.recordingCommand != nil)
            }
            Button(active ? "取消" : "录入") {
                if active {
                    viewModel.cancelHotKeyRecording()
                } else {
                    viewModel.beginHotKeyRecording(command)
                }
            }
            .modifier(SettingsGlassButtonModifier(prominent: false))
            .accessibilityLabel(active ? "取消录入" : "录入" + title + "快捷键")
        }
    }
}
