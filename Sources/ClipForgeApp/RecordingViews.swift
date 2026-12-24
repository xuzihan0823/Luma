import SwiftUI

struct RecordingSetup: View {
    static let size = CGSize(width: 484, height: 368)
    @ObservedObject var model: RecordingCoordinator

    var body: some View {
        VStack(spacing: 16) {
            Text("屏幕录制").font(.headline)
            HStack(spacing: 8) {
                ForEach(RecordingMode.allCases, id: \.self) { mode in
                    Button { model.mode = mode } label: {
                        HStack(spacing: 6) {
                            Label(mode.rawValue, systemImage: mode.icon)
                            if model.mode == mode { Image(systemName: "checkmark").font(.caption.bold()) }
                        }
                        .frame(maxWidth: .infinity, minHeight: 25)
                    }
                    .modifier(SettingsGlassButtonModifier(prominent: model.mode == mode))
                    .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                }
            }
            .controlSize(.large)
            Grid(horizontalSpacing: 16, verticalSpacing: 12) {
                GridRow {
                    if model.mode != .window {
                        choice("显示器", $model.displayID, NSScreen.screens.map(\.recordingID), wide: true) { id in
                            NSScreen.screens.first { $0.recordingID == id }?.localizedName ?? "已断开"
                        }.gridCellColumns(2)
                    } else {
                        Label("点击要录制的窗口，按 Esc 取消选择", systemImage: "cursorarrow.click")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 34)
                            .gridCellColumns(2)
                    }
                }
                GridRow {
                    choice("帧率", $model.options.fps, [30, 60]) { "\($0) fps" }
                    choice("画质", $model.options.quality, RecordingQuality.allCases) { $0.rawValue }
                }
                GridRow {
                    choice("声音", $model.options.sound, RecordingSound.allCases) { $0.rawValue }
                    choice("倒计时", $model.options.countdown, [0, 3, 5, 10]) { $0 == 0 ? "关闭" : "\($0) 秒" }
                }
            }
            HStack {
                Button { model.chooseFolder() } label: {
                    Label("保存到 " + model.folder.lastPathComponent, systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle).frame(width: 186, height: 24)
                }
                .modifier(SettingsGlassButtonModifier(prominent: false))
                .help("保存到 " + model.folder.path)
                .accessibilityLabel("更改保存位置，当前为 " + model.folder.path)
                Spacer()
                Toggle("显示鼠标", isOn: $model.options.cursor).toggleStyle(.switch)
            }
            Spacer(minLength: 0)
            HStack {
                Text("MP4 · 原生分辨率").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { model.dismissSetup() }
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
        case .display: "开始录制"
        case .region: "框选并录制"
        case .window: "选窗并录制"
        }
    }

    private func choice<T: Hashable>(_ title: String, _ selection: Binding<T>, _ values: [T], wide: Bool = false,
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
            }.frame(width: wide ? 412 : 186, height: 24)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .modifier(SettingsGlassButtonModifier(prominent: false))
        .accessibilityLabel(title)
        .accessibilityValue(label(selection.wrappedValue))
    }
}

struct RecordingControls: View {
    static let size = CGSize(width: 296, height: 60)
    @ObservedObject var model: RecordingCoordinator

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: model.phase == .paused ? "pause.fill" : "record.circle.fill")
                .foregroundStyle(model.phase == .paused ? Color.orange : .red)
                .accessibilityHidden(true)
            Text(status).font(.headline.monospacedDigit()).lineLimit(1)
            Spacer(minLength: 0)
            if model.canToggle {
                let paused = model.phase == .paused
                action(paused ? "继续" : "暂停", icon: paused ? "play.fill" : "pause.fill", model.togglePause)
            }
            if model.canStop {
                let cancel = model.phase == .countdown
                action(cancel ? "取消" : "停止并保存", icon: cancel ? "xmark" : "stop.fill", model.stop)
            }
            if model.canToggle {
                action("隐藏控制条，可在菜单栏恢复", icon: "minus", model.hideHUD)
            }
        }
        .buttonBorderShape(.circle)
        .padding(.horizontal, 16)
        .frame(width: Self.size.width, height: Self.size.height)
        .environment(\.controlActiveState, .key)
    }

    private func action(_ title: String, icon: String, _ perform: @escaping () -> Void) -> some View {
        Button(action: perform) { Image(systemName: icon).frame(width: 19, height: 22) }
            .modifier(SettingsGlassButtonModifier(prominent: false)).help(title).accessibilityLabel(title)
    }

    private var status: String {
        switch model.phase {
        case .countdown: "\(model.seconds) 秒后开始"
        case .starting: "正在启动…"
        case .pausing: "正在暂停…"
        case .saving: "正在保存…"
        default: String(format: "%02d:%02d:%02d", model.seconds / 3600, model.seconds / 60 % 60, model.seconds % 60)
        }
    }
}
