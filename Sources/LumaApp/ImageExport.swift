import AppKit
import SwiftUI
import Darwin
import LumaCore

/// Serialize pasteboard commits and bound memory to a single file operation.
actor ImageExportWorker {
    static let shared = ImageExportWorker()

    enum Failure: LocalizedError {
        case missingFile, clipboardWriteFailed, sourceChanged, protectedDestination
        var errorDescription: String? {
            switch self {
            case .missingFile: L10n.text("截图文件不存在或无法读取。请重新截图。")
            case .clipboardWriteFailed: L10n.text("无法写入系统剪贴板。")
            case .protectedDestination: L10n.text("请另选保存位置，以免覆盖截图历史或原图。")
            case .sourceChanged: L10n.text("导出过程中截图文件已改变，请重新尝试。")
            }
        }
    }

    private func fileSize(_ url: URL) throws -> Int {
        guard url.isFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              info.isRegularFile == true, let size = info.fileSize, size > 0 else {
            throw Failure.missingFile
        }
        return size
    }

    private func checkCancellation(_ progress: Progress) throws {
        try Task.checkCancellation()
        if progress.isCancelled { throw CancellationError() }
    }

    func copy(_ source: URL, to name: String, changeCount: Int, progress: Progress) throws {
        try checkCancellation(progress)
        let size = try fileSize(source)
        // The pasteboard needs one PNG representation. Avoid decoding or retaining
        // a second full-sized bitmap, and publish before a redacted temp file expires.
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        guard data.count == size else { throw Failure.sourceChanged }
        let item = NSPasteboardItem()
        guard item.setData(data, forType: .png) else { throw Failure.clipboardWriteFailed }
        let board = NSPasteboard(name: NSPasteboard.Name(name))
        try checkCancellation(progress)
        guard board.changeCount == changeCount else { throw CancellationError() }
        // The pasteboard has no rollback after taking ownership.
        progress.isCancellable = false
        board.clearContents()
        guard board.writeObjects([item]) else { throw Failure.clipboardWriteFailed }
    }

    func validateDestination(_ destination: URL, protecting original: URL?) throws {
        let target = destination.standardizedFileURL.resolvingSymlinksInPath()
        guard destination.isFileURL, target.deletingLastPathComponent() != AssetStore.defaultRootURL.resolvingSymlinksInPath() else {
            throw Failure.protectedDestination
        }
        guard let original else { return }
        guard target != original.standardizedFileURL.resolvingSymlinksInPath() else {
            throw Failure.protectedDestination
        }
        // The requested alias could differ by case or be a hard link.
        var sourceInfo = stat(), targetInfo = stat()
        if stat(original.path, &sourceInfo) == 0, stat(destination.path, &targetInfo) == 0,
           sourceInfo.st_dev == targetInfo.st_dev, sourceInfo.st_ino == targetInfo.st_ino {
            throw Failure.protectedDestination
        }
    }

    func save(_ source: URL, to destination: URL, progress: Progress) throws {
        try checkCancellation(progress)
        let size = try fileSize(source)
        progress.totalUnitCount = Int64(size)
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let temporary = destination.deletingLastPathComponent()
            .appendingPathComponent(".luma-\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let output = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var published = false
        defer {
            if !published {
                try? output.close()
                try? FileManager.default.removeItem(at: temporary)
            }
        }
        while true {
            try checkCancellation(progress)
            let written = try autoreleasepool {
                guard let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty else { return 0 }
                try output.write(contentsOf: chunk)
                return chunk.count
            }
            guard written > 0 else { break }
            progress.completedUnitCount += Int64(written)
        }
        guard progress.completedUnitCount == size else { throw Failure.sourceChanged }
        try checkCancellation(progress)
        try output.synchronize()
        try output.close()
        try checkCancellation(progress)
        // Same-directory rename is atomic on the destination volume, even for
        // an existing file. Never remove the old destination on a failed save.
        progress.isCancellable = false
        guard rename(temporary.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        published = true
    }
}

@MainActor
final class ImageExportProgress {
    let progress = Progress(totalUnitCount: -1)
    private var presentation: Task<Void, Never>?
    private var window: GlassPanelWindow?

    // Forward both UI and owner cancellation to the renderer's existing
    // per-batch and per-tile checks without cancelling unrelated caller work.
    func perform(_ operation: @escaping @MainActor () async throws -> Void) async throws {
        let work = Task {
            try Task.checkCancellation()
            try await operation()
        }
        progress.cancellationHandler = { work.cancel() }
        defer { progress.cancellationHandler = nil }
        try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
    }

    func showIfNeeded(title: String) {
        presentation = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, !progress.isCancelled else { return }
            let window = GlassPanelWindow(title: title, initialSize: CGSize(width: 332, height: 104),
                rootView: ImageExportProgressView(title: title, progress: progress))
            window.styleMask.remove([.closable, .miniaturizable])
            window.level = .floating
            window.makeKeyAndOrderFront(nil)
            self.window = window
        }
    }

    func close() {
        presentation?.cancel()
        window?.close()
        window = nil
    }
}

private struct ImageExportProgressView: View {
    let title: String
    let progress: Progress
    @State private var cancellable = true
    @State private var hasTotal = false

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button {
                    guard progress.isCancellable else { return }
                    cancellable = false
                    progress.cancel()
                } label: {
                    Text(L10n.text("取消")).foregroundStyle(.primary)
                }
                .keyboardShortcut(.cancelAction)
                .modifier(SettingsGlassButtonModifier(prominent: false))
                .buttonBorderShape(.capsule)
                .disabled(!cancellable)
            }
            Group {
                if hasTotal {
                    ProgressView(progress).labelsHidden()
                } else {
                    ProgressView()
                }
            }
            .progressViewStyle(.linear)
            .accessibilityLabel(title)
        }
        .padding(.horizontal, 20)
        .onReceive(progress.publisher(for: \.isCancellable).receive(on: RunLoop.main)) { cancellable = $0 }
        .onReceive(progress.publisher(for: \.totalUnitCount).receive(on: RunLoop.main)) { hasTotal = $0 > 0 }
    }
}
