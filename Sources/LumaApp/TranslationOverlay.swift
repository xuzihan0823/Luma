import AppKit
import LumaCore
import ImageIO

struct TranslationImageSource: Sendable {
    let id: UUID
    let url: URL
    let bounds: [CGRect]

    struct Label: Equatable {
        let rect: CGRect
        let text: String
    }

    func labels(for pairs: [TranslationBatch.Pair]) -> [Label]? {
        var translations = Array(repeating: "", count: bounds.count)
        for pair in pairs {
            guard let row = pair.row, bounds.indices.contains(row) else { return nil }
            if !translations[row].isEmpty { translations[row] += " " }
            translations[row] += pair.translation
        }
        guard !bounds.isEmpty, !translations.contains("") else { return nil }
        return zip(bounds, translations).map { Label(rect: $0, text: $1) }
    }

    // Decode on demand, keeping a bounded preview even for long captures.
    nonisolated func preview() async -> (CGImage, [CGColor])? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Double,
              let height = info[kCGImagePropertyPixelHeight] as? Double, min(width, height) > 0 else { return nil }
        let scale = min(1, sqrt(16_000_000 / (width * height)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: min(32_768, Int(max(width, height) * scale))
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              !Task.isCancelled else { return nil }
        return (image, backgroundColors(image))
    }

    // Sample near the upper and lower edges of each OCR block. The median
    // avoids selecting an isolated foreground stroke as the background.
    func backgroundColors(_ image: CGImage) -> [CGColor] {
        let width = min(image.width, 512), height = min(image.height, 4096)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let bitmap = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: width * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = bitmap.data?.assumingMemoryBound(to: UInt8.self) else {
            return Array(repeating: CGColor(red: 1, green: 1, blue: 1, alpha: 1), count: bounds.count)
        }
        bitmap.setFillColor(CGColor.white)
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        bitmap.fill(frame)
        bitmap.draw(image, in: frame)
        return bounds.map { box in
            var offsets: [Int] = []
            for y in [box.minY, box.maxY] {
                for x in [box.minX, box.midX, box.maxX] {
                    let col = max(0, min(width - 1, Int(x * CGFloat(width))))
                    let row = max(0, min(height - 1, Int(y * CGFloat(height))))
                    offsets.append((row * width + col) * 4)
                }
            }
            let offset = offsets.sorted { pixels[$0 + 1] < pixels[$1 + 1] }[3]
            return CGColor(red: CGFloat(pixels[offset]) / 255, green: CGFloat(pixels[offset + 1]) / 255,
                           blue: CGFloat(pixels[offset + 2]) / 255, alpha: 1)
        }
    }
}

@MainActor
final class TranslationOverlay: NSScrollView {
    private let canvas = Canvas(frame: .zero)
    private(set) var loading: Task<Void, Never>?
    private(set) var pendingRelease: Task<Void, Never>?
    var onFailure: (() -> Void)?
    var hasImage: Bool { canvas.image != nil }

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        hasHorizontalScroller = true
        autohidesScrollers = true
        allowsMagnification = true
        minMagnification = 1
        maxMagnification = 8
        documentView = canvas
        setAccessibilityLabel(L10n.text("截图译文，双指缩放查看"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func releaseWhenHidden(after delay: Duration = .seconds(3)) {
        // Cancel unfinished work immediately. Keep zoom for quick mode switches.
        guard hasImage else { clear(); return }
        pendingRelease?.cancel()
        pendingRelease = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, isHidden else { return }
            clear()
        }
    }

    func clear() {
        pendingRelease?.cancel()
        pendingRelease = nil
        loading?.cancel()
        loading = nil
        canvas.labels = []
        canvas.colors = []
        canvas.image = nil
        canvas.needsDisplay = true
    }

    func show(_ source: TranslationImageSource, labels: [TranslationImageSource.Label]) {
        pendingRelease?.cancel()
        pendingRelease = nil
        guard !hasImage, loading == nil else { return }
        loading = Task { [weak self] in
            let preview = await source.preview()
            guard let self, !Task.isCancelled else { return }
            loading = nil
            guard let (image, colors) = preview else { onFailure?(); return }
            magnification = 1
            canvas.labels = labels
            canvas.colors = colors
            canvas.image = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
            needsLayout = true
            layoutSubtreeIfNeeded()
            canvas.scroll(.zero)
            canvas.needsDisplay = true
        }
    }

    override func layout() {
        super.layout()
        guard let size = canvas.image?.size, size.width > 0 else { return }
        let width = contentView.bounds.width * magnification
        let target = NSSize(width: width, height: width * size.height / size.width)
        if canvas.frame.size != target { canvas.setFrameSize(target) }
    }

    private final class Canvas: NSView {
        var colors: [CGColor] = []
        var image: NSImage?
        var labels: [TranslationImageSource.Label] = []
        override var isFlipped: Bool { true }

        override func draw(_ dirtyRect: NSRect) {
            guard let image else { return }
            image.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)
            for (label, color) in zip(labels, colors) {
                let box = label.rect.applying(CGAffineTransform(scaleX: bounds.width, y: bounds.height))
                    .insetBy(dx: -1, dy: -0.5).intersection(bounds)
                guard !box.isEmpty, box.intersects(dirtyRect) else { continue }
                let background = NSColor(cgColor: color)?.usingColorSpace(.sRGB) ?? .white
                let brightness = 0.299 * background.redComponent + 0.587 * background.greenComponent
                    + 0.114 * background.blueComponent
                background.setFill()
                NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2).fill()
                let rect = box.insetBy(dx: min(2, box.width * 0.05), dy: 0)
                let text = label.text as NSString
                let style = NSMutableParagraphStyle()
                style.lineBreakMode = .byWordWrapping
                let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
                var attributes: [NSAttributedString.Key: Any] = [
                    .foregroundColor: brightness > 0.5 ? NSColor.black : NSColor.white,
                    .paragraphStyle: style
                ]
                var fontSize = min(22, rect.height * 0.82)
                while true {
                    attributes[.font] = NSFont.systemFont(ofSize: fontSize, weight: .medium)
                    let measured = text.boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin], attributes: attributes)
                    if measured.height <= rect.height || fontSize <= 4 { break }
                    fontSize *= 0.9
                }
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: box).addClip()
                text.draw(with: rect, options: options, attributes: attributes)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }
}
