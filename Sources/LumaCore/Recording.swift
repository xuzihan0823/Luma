import Foundation

/// A segment begins with its first complete picture. Both tracks use host seconds.
public struct RecordingTimeline: Sendable {
    private var start: Double?
    public private(set) var completed: Double = 0
    public init() {}

    public mutating func video(at host: Double) -> Double? {
        guard host.isFinite else { return nil }
        if start == nil { start = host }
        return position(at: host)
    }

    public func position(at host: Double) -> Double? {
        guard let start, host.isFinite else { return nil }
        return completed + (host - start)
    }

    public mutating func pause(at host: Double) {
        if let end = position(at: host) { completed = max(completed, end) }
        start = nil
    }
}

/// 48 kHz stereo. Missing packets leave silence at their original position.
/// A short delay lets the two independent sources arrive in either order.
public struct RecordingAudioMixer {
    public static let rate = 48_000
    private static let block = 480
    private static let silence = [Float](repeating: 0, count: block * 2)
    private var blocks: [Int: [Float]] = [:]
    private var cursor = 0
    private let gain: Float

    public init(mixed: Bool) { gain = mixed ? 0.5 : 1 }

    public var writtenSeconds: Double { Double(cursor) / Double(Self.rate) }

    public mutating func append(_ samples: UnsafeBufferPointer<Float>, at seconds: Double) throws {
        let offset = seconds * Double(Self.rate)
        // Bound the full packet, including its tail, to five seconds of stereo PCM.
        guard offset.isFinite, abs(offset - Double(cursor)) < Double(Self.rate * 5),
              offset + Double(samples.count / 2) <= Double(cursor + Self.rate * 5) else {
            throw CaptureError.unavailable(L10n.text("音频时间戳异常。"))
        }
        let start = Int(offset.rounded())
        let end = start + samples.count / 2
        // A completely stale packet cannot contribute audio or clear an interruption warning.
        guard end > cursor else { throw CaptureError.unavailable(L10n.text("音频样本已过期。")) }
        var frame = max(cursor, start)
        while frame < end {
            let key = frame / Self.block
            let limit = min(end, (key + 1) * Self.block)
            let index = (frame % Self.block) * 2
            let source = (frame - start) * 2
            blocks[key, default: Array(repeating: 0, count: Self.block * 2)].withUnsafeMutableBufferPointer { buffer in
                for i in 0..<(limit - frame) * 2 {
                    buffer[index + i] += samples[source + i] * gain
                }
            }
            frame = limit
        }
    }

    /// Returns false when the sink is busy. The next call retries the first unwritten frame.
    @discardableResult
    public mutating func drain(until seconds: Double, flush: Bool, ready: () -> Bool = { true },
                               write: (Int, [Float]) throws -> Void) rethrows -> Bool {
        let target = Int((seconds * Double(Self.rate)).rounded()) - (flush ? 0 : Self.rate / 8)
        while cursor < target {
            let key = cursor / Self.block
            let end = (key + 1) * Self.block
            if !flush && end > target { break }
            guard ready() else { return false }
            if let samples = blocks[key] {
                let first = (cursor % Self.block) * 2
                let last = first + (min(end, target) - cursor) * 2
                try write(cursor, samples[first..<last].map { max(-1, min(1, $0)) })
                blocks.removeValue(forKey: key)
            } else {
                // Keep AAC continuous even if all enabled inputs are temporarily missing.
                let count = (min(end, target) - cursor) * 2
                try write(cursor, count == Self.silence.count ? Self.silence : Array(Self.silence.prefix(count)))
            }
            cursor = min(end, target)
        }
        if flush { blocks.removeAll(keepingCapacity: true) }
        return true
    }
}

public struct RecordingFile: Sendable {
    public let temporary: URL
    public let destination: URL

    public init(directory: URL, now: Date = .now) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let id = UUID().uuidString
        let name = "Luma \(date.string(from: now)) \(id.prefix(6))"
        destination = directory.appendingPathComponent(name + ".mp4")
        temporary = directory.appendingPathComponent(".Luma-\(id).recording.mp4")
    }

    public func publish() throws {
        guard try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0 > 0 else {
            throw CaptureError.unavailable(L10n.text("录制文件为空。"))
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}
