import LumaCore
import SwiftUI

struct RecordingSetup: View {
    static let size = CGSize(width: 484, height: 240)
    @ObservedObject var model: RecordingCoordinator

    var body: some View {
        VStack(spacing: 16) {
            Text(L10n.text("屏幕录制")).font(.headline)
            HStack(spacing: 8) {
                ForEach(RecordingMode.allCases, id: \.self) { mode in
                    Button { model.mode = mode } label: {
                        HStack(spacing: 6) {
                            Label(mode.title, systemImage: mode.icon)
                            if model.mode == mode { Image(systemName: "checkmark").font(.caption.bold()) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 25)
                    }
                    .modifier(SettingsGlassButtonModifier(prominent: model.mode == mode))
                    .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                }
            }
            .controlSize(.large)
            Group {
                if model.mode != .window {
                    choice(L10n.text("显示器"), $model.displayID, NSScreen.screens.map(\.recordingID)) { id in
                        NSScreen.screens.first { $0.recordingID == id }?.localizedName ?? L10n.text("已断开")
                    }
                } else {
                    Label(L10n.text("点击要录制的窗口，按 Esc 取消选择"), systemImage: "cursorarrow.click")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 412)
            .frame(minHeight: 34)
            Spacer(minLength: 0)
            HStack {
                Button { model.openSettings() } label: {
                    Label(L10n.text("录制设置…"), systemImage: "gearshape")
                }
                .modifier(SettingsGlassButtonModifier(prominent: false))
                .help(L10n.text("在设置中调整帧率、画质、声音、麦克风、倒计时、鼠标和保存位置"))
                Spacer()
                Button(L10n.text("取消")) { model.dismissSetup() }
                    .keyboardShortcut(.cancelAction)
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                Button { model.begin() } label: {
                    Label(startLabel, systemImage: "record.circle.fill")
                }
                .keyboardShortcut(.defaultAction)
                .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .controlSize(.large)
        }
        .buttonBorderShape(.capsule)
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 34)
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.controlActiveState, .key)
    }

    private var startLabel: String {
        switch model.mode {
        case .display: L10n.text("开始录制")
        case .region: L10n.text("框选并录制")
        case .window: L10n.text("选窗并录制")
        }
    }

    private func choice<T: Hashable>(_ title: String, _ selection: Binding<T>, _ values: [T],
                                     label: @escaping (T) -> String) -> some View {
        Menu {
            Picker(title, selection: selection) {
                ForEach(values, id: \.self) { value in Text(label(value)).tag(value) }
            }.pickerStyle(.inline)
        } label: {
            HStack(spacing: 5) {
                Text(title).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Text(label(selection.wrappedValue)).fontWeight(.medium).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.caption2)
            }.frame(maxWidth: .infinity, minHeight: 24)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .modifier(SettingsGlassButtonModifier(prominent: false))
        .accessibilityLabel(title)
        .accessibilityValue(label(selection.wrappedValue))
    }
}

struct RecordingControls: View {
    static func size(forMicrophone enabled: Bool) -> CGSize {
        CGSize(width: enabled ? 380 : 296, height: 60)
    }
    @ObservedObject var model: RecordingCoordinator

    var body: some View {
        let size = Self.size(forMicrophone: model.activeMicEnabled)
        HStack(spacing: 10) {
            Image(systemName: model.phase == .paused ? "pause.fill" : "record.circle.fill")
                .foregroundStyle(model.phase == .paused ? Color.orange : .red)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(status).font(.headline.monospacedDigit())
                if let warning = model.diskWarning {
                    Text(L10n.text("磁盘空间不足"))
                        .font(.caption.bold()).foregroundStyle(.orange)
                        .help(warning + L10n.text("，请尽快停止并保存录屏。"))
                        .accessibilityLabel(warning)
                }
                if let warning = model.audioWarning {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(warning)
                    }
                    .font(.caption.bold())
                    .accessibilityElement(children: .combine)
                    .help(L10n.text("录制继续进行，缺失的声音将以静音填补。请检查音频设备。"))
                }
            }
            .lineLimit(1)
            .fixedSize()
            Spacer(minLength: 0)
            if model.activeMicEnabled && model.phase == .recording {
                RecordingMicrophoneMeter(level: model.microphoneLevel)
            }
            if model.canToggle {
                let paused = model.phase == .paused
                action(paused ? L10n.text("继续") : L10n.text("暂停"), icon: paused ? "play.fill" : "pause.fill", model.togglePause)
            }
            if model.canStop {
                let cancel = model.phase == .countdown
                action(cancel ? L10n.text("取消") : L10n.text("停止并保存"), icon: cancel ? "xmark" : "stop.fill", model.stop)
            }
            if model.canToggle {
                action(L10n.text("隐藏控制条，可在菜单栏恢复"), icon: "minus", model.hideHUD)
            }
        }
        .buttonBorderShape(.circle)
        .padding(.horizontal, 16)
        .frame(width: size.width, height: size.height)
        .environment(\.controlActiveState, .key)
    }

    private func action(_ title: String, icon: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: icon).frame(width: 19, height: 22) }
            .modifier(SettingsGlassButtonModifier(prominent: false)).help(title).accessibilityLabel(title)
    }

    private var status: String {
        switch model.phase {
        case .countdown: L10n.text("\(model.seconds) 秒后开始")
        case .starting: L10n.text("正在启动…")
        case .pausing: L10n.text("正在暂停…")
        case .saving: L10n.text("正在保存…")
        default: String(format: "%02d:%02d:%02d", model.seconds / 3600, model.seconds / 60 % 60, model.seconds % 60)
        }
    }
}

struct RecordingMicrophoneMeter: View {
    let level: Float

    var body: some View {
        let fraction = level.isFinite ? min(1, max(0, level)) : 0
        HStack(spacing: 5) {
            Image(systemName: "mic.fill").foregroundStyle(.secondary)
            ProgressView(value: fraction)
                .progressViewStyle(.linear)
                .tint(fraction > 0.95 ? .orange : .green)
                .frame(width: 58)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("麦克风输入电平"))
        .accessibilityValue(Text(fraction, format: .percent.precision(.fractionLength(0))))
        .help(L10n.text("麦克风输入电平"))
    }
}

struct RecordingMicrophonePicker: View {
    @Binding var selection: String?
    @State private var devices: [RecordingMicrophone] = []

    var body: some View {
        let selected = devices.first { $0.id == selection }
        let missing = selection != nil && selected == nil
        let title = selected?.name ?? (missing ? L10n.text("已断开，请重新选择") : L10n.text("系统默认"))
        LabeledContent(L10n.text("麦克风")) {
            Menu {
                Picker(L10n.text("麦克风"), selection: $selection) {
                    Text(L10n.text("系统默认")).tag(String?.none)
                    ForEach(devices) { device in
                        Text(device.name).tag(Optional(device.id))
                    }
                    if missing {
                        Text(L10n.text("已断开")).tag(selection).disabled(true)
                    }
                }
                .pickerStyle(.inline)
            } label: {
                HStack(spacing: 5) {
                    if missing {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    Text(title).lineLimit(1).truncationMode(.middle)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .modifier(SettingsGlassButtonModifier(prominent: false))
            .buttonBorderShape(.capsule)
            .frame(maxWidth: 300, alignment: .trailing)
            .accessibilityLabel(L10n.text("麦克风"))
            .accessibilityValue(title)
            .help(title)
        }
        .onAppear { devices = RecordingMicrophone.devices() }
        .onReceive(RecordingMicrophone.changes) { devices = RecordingMicrophone.devices() }
    }
}
