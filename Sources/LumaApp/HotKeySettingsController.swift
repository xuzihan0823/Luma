import LumaCore
import SwiftUI

struct HotKeySettingsTabView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                hotKeyRow(L10n.text("区域截图"), .region)
                    .background(SpotlightAnchor { viewModel.regionPicker = $0 })
                hotKeyRow(L10n.text("全屏截图"), .display)
                hotKeyRow(L10n.text("窗口截图"), .window)
                hotKeyRow(L10n.text("手动长截图"), .longCapture)
                hotKeyRow(L10n.text("屏幕录制"), .screenRecording)
                if viewModel.clipboardSettings.searchAvailable {
                    hotKeyRow(viewModel.clipboardSettings.searchTitle, .clipboard)
                }
            } header: {
                Toggle(L10n.text("全局快捷键"), isOn: Binding(
                    get: { viewModel.currentHotKeys.enabled },
                    set: viewModel.setHotKeysEnabled
                ))
                .toggleStyle(.switch)
                .disabled(viewModel.recordingCommand != nil)
            } footer: {
                Text(L10n.text("点「录入」后，按住 ⌘、⌥ 或 ⌃ 再按其他键，可同时按住 ⇧。按 Esc 取消。\n也可从列表选择预设。关闭开关会保留原组合键。点「保存快捷键」后生效。"))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .safeAreaInset(edge: .bottom) {
            SettingsGlassActionBar(status: viewModel.recordingCommand == nil ? viewModel.hotKeyStatus : nil) {
                Button(L10n.text("恢复默认")) {
                    viewModel.resetHotKeysToDefaults()
                }
                .modifier(SettingsGlassButtonModifier(prominent: false))

                Button(L10n.text("保存快捷键")) {
                    viewModel.saveHotKeys()
                }
                .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .disabled(viewModel.recordingCommand != nil)
        }
    }

    private func hotKeyRow(_ title: String, _ command: GlobalHotKeyCommand) -> some View {
        let active = viewModel.recordingCommand == command
        let enabled = viewModel.currentHotKeys.isEnabled(command)
        let selection = Binding(
            get: { viewModel.currentHotKeys.option(for: command) },
            set: { viewModel.setHotKey($0, for: command) }
        )
        return HStack(spacing: 12) {
            Toggle(title, isOn: Binding(
                get: { !viewModel.currentHotKeys.disabled.contains(command) },
                set: { viewModel.setHotKeyEnabled($0, for: command) }
            ))
            .toggleStyle(.checkbox)
            .disabled(!viewModel.currentHotKeys.enabled || viewModel.recordingCommand != nil)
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
                .disabled(!enabled || viewModel.recordingCommand != nil)
            }
            Button(active ? L10n.text("取消") : L10n.text("录入")) {
                if active {
                    viewModel.cancelHotKeyRecording()
                } else {
                    viewModel.beginHotKeyRecording(command)
                }
            }
            .modifier(SettingsGlassButtonModifier(prominent: false))
            .disabled(!enabled || (viewModel.recordingCommand != nil && !active))
            .accessibilityLabel(active ? L10n.text("取消录入") : L10n.text("录入\(title)快捷键"))
        }
    }
}
