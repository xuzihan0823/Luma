import AppKit
import CoreGraphics
import ClipForgeCore

@MainActor
final class ManualLongCaptureController: NSObject, NSWindowDelegate {
    private let maxFrames = 30
    private let maxOutputHeight = 200_000
    private var panel: NSPanel?
    private var frames: [CGImage] = []
    private var captureNext: (@MainActor () async throws -> (image: CGImage, scale: Double))?
    private var continuation: CheckedContinuation<CGImage, Error>?
    private var captureTask: Task<Void, Never>?
    private var frameGate = LongCaptureFrameGate()
    private weak var nextButton: NSButton?
    private weak var finishButton: NSButton?
    private let overlapDetector = ImageOverlapDetector()

    static func capture(
        first: @MainActor @escaping () async throws -> (image: CGImage, scale: Double),
        next: @MainActor @escaping () async throws -> (image: CGImage, scale: Double)
    ) async throws -> CGImage {
        let controller = ManualLongCaptureController()
        return try await controller.present(first: first, next: next)
    }

    private func present(
        first: @MainActor @escaping () async throws -> (image: CGImage, scale: Double),
        next: @MainActor @escaping () async throws -> (image: CGImage, scale: Double)
    ) async throws -> CGImage {
        let firstFrame = try await first()
        frames = [firstFrame.image]
        captureNext = next

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CGImage, Error>) in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                let panel = NSPanel(
                    contentRect: CGRect(x: 0, y: 0, width: 420, height: 170),
                    styleMask: [.titled, .closable],
                    backing: .buffered,
                    defer: false
                )
                panel.title = "ClipForge 长截图"
                panel.isReleasedWhenClosed = false
                panel.delegate = self

                let root = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 170))
                let label = NSTextField(wrappingLabelWithString: "选区已固定。请在目标窗口中上下滚动内容，每次滚动后点击“采集下一帧”。完成后点击“生成长图”。")
                label.frame = CGRect(x: 20, y: 92, width: 380, height: 54)
                let countLabel = NSTextField(labelWithString: "已采集 1 帧")
                countLabel.frame = CGRect(x: 20, y: 66, width: 180, height: 20)
                countLabel.tag = 2001
                let nextButton = NSButton(title: "采集下一帧", target: self, action: #selector(captureNextFrame))
                nextButton.frame = CGRect(x: 20, y: 20, width: 110, height: 30)
                let finishButton = NSButton(title: "生成长图", target: self, action: #selector(finishCapture))
                finishButton.frame = CGRect(x: 140, y: 20, width: 100, height: 30)
                let cancelButton = NSButton(title: "取消", target: self, action: #selector(cancelCapture))
                cancelButton.frame = CGRect(x: 250, y: 20, width: 80, height: 30)
                root.addSubview(label)
                root.addSubview(countLabel)
                root.addSubview(nextButton)
                root.addSubview(finishButton)
                root.addSubview(cancelButton)
                panel.contentView = root
                self.nextButton = nextButton
                self.finishButton = finishButton
                self.panel = panel
                panel.center()
                panel.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        } onCancel: { [weak self] in
            Task { @MainActor in
                self?.cancelCapture()
            }
        }
    }

    @objc private func captureNextFrame() {
        guard let captureNext else { return }
        switch frameGate.beginCapture() {
        case .busy:
            return
        case .limitReached:
            showError("长截图最多采集 \(maxFrames) 帧。")
            return
        case .started:
            break
        }

        nextButton?.isEnabled = false
        finishButton?.isEnabled = false
        captureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var appended = false
            defer {
                if !appended {
                    self.frameGate.finishCapture(succeeded: false)
                }
                self.captureTask = nil
                if self.continuation != nil {
                    self.nextButton?.isEnabled = self.frameGate.canCapture
                    self.finishButton?.isEnabled = true
                }
            }

            do {
                let frame = try await captureNext()
                guard self.continuation != nil, !Task.isCancelled else { return }
                frames.append(frame.image)
                frameGate.finishCapture(succeeded: true)
                appended = true
                if let label = panel?.contentView?.viewWithTag(2001) as? NSTextField {
                    label.stringValue = "已采集 \(frames.count) 帧"
                }
            } catch {
                guard self.continuation != nil, !(error is CancellationError) else { return }
                showError(error.localizedDescription)
            }
        }
    }

    @objc private func finishCapture() {
        guard !frameGate.isCapturing else { return }
        guard let continuation else { return }
        self.continuation = nil
        cleanupPanel()
        do {
            continuation.resume(returning: try stitch(frames: frames))
        } catch {
            continuation.resume(throwing: error)
        }
    }

    @objc private func cancelCapture() {
        captureTask?.cancel()
        captureTask = nil
        frameGate.cancelCapture()
        guard let continuation else {
            cleanupPanel()
            return
        }
        self.continuation = nil
        cleanupPanel()
        continuation.resume(throwing: CaptureError.cancelled)
    }

    func windowShouldClose(_ window: NSWindow) -> Bool {
        cancelCapture()
        return true
    }

    func windowWillClose(_ notification: Notification) {
        cancelCapture()
    }

    private func stitch(frames: [CGImage]) throws -> CGImage {
        guard let first = frames.first else {
            throw CaptureError.unavailable("没有采集到长截图帧。")
        }
        guard frames.dropFirst().allSatisfy({ $0.width == first.width && $0.height > 0 }) else {
            throw CaptureError.unavailable("长截图帧尺寸发生变化，请重新采集。")
        }
        let overlaps = frames.dropFirst().enumerated().map { index, frame in
            overlapDetector.overlap(previous: frames[index], current: frame)
        }
        let totalHeight = first.height + frames.dropFirst().enumerated().reduce(0) { total, item in
            let overlap = min(item.element.height - 1, max(0, overlaps[item.offset]))
            return total + max(1, item.element.height - overlap)
        }
        guard totalHeight <= maxOutputHeight else {
            throw CaptureError.unavailable("长截图高度超过安全上限 \(maxOutputHeight) 像素。")
        }
        guard let context = CGContext(
            data: nil,
            width: first.width,
            height: totalHeight,
            bitsPerComponent: 8,
            bytesPerRow: first.width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CaptureError.unavailable("无法创建长截图画布。")
        }

        var y = totalHeight - first.height
        context.draw(first, in: CGRect(x: 0, y: y, width: first.width, height: first.height))
        for (index, frame) in frames.dropFirst().enumerated() {
            let overlap = min(frame.height - 1, max(0, overlaps[index]))
            let visibleHeight = max(1, frame.height - overlap)
            y -= visibleHeight
            let sourceRect = CGRect(x: 0, y: 0, width: frame.width, height: visibleHeight)
            guard let cropped = frame.cropping(to: sourceRect) else { continue }
            context.draw(cropped, in: CGRect(x: 0, y: y, width: first.width, height: visibleHeight))
        }
        guard let result = context.makeImage() else {
            throw CaptureError.unavailable("无法生成长截图。")
        }
        return result
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "长截图采集失败"
        alert.informativeText = message
        alert.runModal()
    }

    private func cleanupPanel() {
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel = nil
        nextButton = nil
        finishButton = nil
        captureNext = nil
    }
}
