import AppKit
import AVKit
import LumaCore
import SwiftUI

@MainActor
final class RecordingRecoveryController: NSObject, NSWindowDelegate {
    private let settings: RecordingSettings
    private let idle: () -> Bool
    private var search: Task<Void, Never>?
    private var window: GlassPanelWindow?

    init(settings: RecordingSettings, idle: @escaping () -> Bool) {
        self.settings = settings
        self.idle = idle
    }

    func dismiss() {
        search?.cancel()
        window?.close()
    }

    func windowWillClose(_ notification: Notification) { window = nil }

    func scan(automatic: Bool) {
        guard idle() else { return }
        if let window {
            if !automatic { window.makeKeyAndOrderFront(nil) }
            return
        }
        search?.cancel()
        search = Task { [weak self] in
            if automatic { try? await Task.sleep(for: .seconds(2)) }
            guard let self, !Task.isCancelled, idle() else { return }
            let folders = [settings.folder, RecordingSettings.defaultFolder]
            let pending = settings.pendingRecordings
            // Earlier builds didn't lock their output while recording.
            let legacy = Bundle.main.bundleIdentifier.map {
                NSRunningApplication.runningApplications(withBundleIdentifier: $0).count <= 1
            } ?? false
            let scan = Task.detached(priority: .utility) {
                InterruptedRecording.find(in: folders, pending: pending, includeLegacy: legacy)
            }
            let items = await withTaskCancellationHandler { await scan.value } onCancel: { scan.cancel() }
            guard !Task.isCancelled, idle() else { return }
            if automatic {
                guard !items.isEmpty, NSApp.modalWindow == nil, NSApp.keyWindow == nil else { return }
                let alert = NSAlert()
                alert.messageText = L10n.text("找到 \(items.count) 份未完成的录屏")
                alert.informativeText = L10n.text("可以预览并恢复可播放的部分。稍后也能从菜单栏选择「恢复未完成的录屏…」。")
                alert.addButton(withTitle: L10n.text("查看录屏"))
                alert.addButton(withTitle: L10n.text("稍后"))
                guard alert.runModal() == .alertFirstButtonReturn, idle() else { return }
            } else if items.isEmpty {
                let alert = NSAlert()
                alert.messageText = L10n.text("没有找到未完成的录屏")
                alert.informativeText = L10n.text("已检查默认位置和当前保存位置。若录屏保存在外接磁盘，请连接后重试。")
                alert.runModal()
                return
            }
            let view = RecordingRecoveryView(items: items, settings: settings) { [weak self] in self?.dismiss() }
            let panel = GlassPanelWindow(title: L10n.text("恢复未完成的录屏"), initialSize: CGSize(width: 610, height: 470),
                                         rootView: view)
            panel.delegate = self
            window = panel
            NSApp.activate(ignoringOtherApps: true)
            panel.makeKeyAndOrderFront(nil)
        }
    }
}

extension InterruptedRecording {
    // Probe only the recording being previewed, never every file during launch.
    func playableAsset() async throws -> AVURLAsset {
        try validate()
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable), try await !asset.loadTracks(withMediaType: .video).isEmpty,
              try await asset.load(.duration).seconds > 0 else {
            throw CaptureError.unavailable(L10n.text("没有可播放的画面。"))
        }
        try validate()
        return asset
    }
}

private struct RecordingRecoveryView: View {
    @State var items: [InterruptedRecording]
    let settings: RecordingSettings
    let close: () -> Void
    @State private var index = 0
    @State private var player: AVPlayer?
    @State private var message: String?
    @State private var working = false
    @State private var visible = true
    @State private var confirmTrash = false

    var body: some View {
        let file = items[index]
        VStack(spacing: 12) {
            Text(L10n.text("恢复未完成的录屏")).font(.headline)
            HStack {
                if items.count > 1 {
                    Button(L10n.text("上一份"), systemImage: "chevron.left") { select(index - 1) }
                        .disabled(index == 0)
                    Text("\(index + 1) / \(items.count)").monospacedDigit()
                    Button(L10n.text("下一份"), systemImage: "chevron.right") { select(index + 1) }
                        .disabled(index + 1 == items.count)
                }
                Spacer()
                Text(file.modified.formatted(date: .numeric, time: .standard))
                Text(ByteCountFormatter.string(fromByteCount: file.bytes, countStyle: .file))
            }
            .labelStyle(.iconOnly)
            .modifier(SettingsGlassButtonModifier(prominent: false))
            ZStack {
                if let player {
                    VideoPlayer(player: player)
                } else if let message {
                    ContentUnavailableView(L10n.text("无法预览录屏"), systemImage: "video.slash", description: Text(message))
                } else {
                    ProgressView(L10n.text("正在检查录屏…"))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: file.url) {
                do {
                    let asset = try await file.playableAsset()
                    guard !Task.isCancelled else { return }
                    player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
                } catch {
                    guard !Task.isCancelled else { return }
                    message = L10n.text("文件可能未写入完整片段，已保留原文件。可在访达中查看。")
                }
            }
            Text(file.url.deletingLastPathComponent().path)
                .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            HStack {
                Button(L10n.text("在访达中显示")) { NSWorkspace.shared.activateFileViewerSelecting([file.url]) }
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                Button(L10n.text("移到废纸篓…")) { player?.pause(); confirmTrash = true }
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                    .alert(L10n.text("将这份临时录屏移到废纸篓？"), isPresented: $confirmTrash) {
                        Button(L10n.text("取消"), role: .cancel) {}
                        Button(L10n.text("移到废纸篓"), role: .destructive) { process(file, discard: true) }
                    } message: { Text(file.url.lastPathComponent) }
                Spacer()
                Button(L10n.text("稍后"), action: close)
                    .keyboardShortcut(.cancelAction)
                    .modifier(SettingsGlassButtonModifier(prominent: false))
                Button(L10n.text("恢复到原文件夹")) { process(file, discard: false) }
                    .disabled(player == nil)
                    .modifier(SettingsGlassButtonModifier(prominent: true))
            }
            .controlSize(.large)
        }
        .disabled(working)
        .buttonBorderShape(.capsule)
        .padding(22)
        .onDisappear { visible = false; player?.pause(); player = nil }
    }

    private func select(_ newIndex: Int) {
        player?.pause()
        player = nil
        message = nil
        index = newIndex
    }

    private func process(_ file: InterruptedRecording, discard: Bool) {
        guard !working, discard || player != nil else { return }
        working = true
        player?.pause()
        Task {
            defer { working = false }
            do {
                let output = try await Task.detached { () -> URL? in
                    if discard { try file.moveToTrash(); return nil }
                    return try file.recover()
                }.value
                settings.setPending(file.url, false)
                guard visible else { return }
                if let output { NSWorkspace.shared.activateFileViewerSelecting([output]) }
                if items.count == 1 { close(); return }
                select(min(index, items.count - 2))
                items.removeAll { $0.url == file.url }
            } catch {
                guard visible else { return }
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }
}
