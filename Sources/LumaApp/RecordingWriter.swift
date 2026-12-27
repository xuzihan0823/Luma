import Accelerate
import AVFoundation
import LumaCore
import ScreenCaptureKit

enum RecordingSound: String, CaseIterable, Codable, Sendable {
    case silent = "静音", system = "系统声音", mic = "麦克风", mixed = "系统声音与麦克风"

    var title: String {
        switch self {
        case .silent: L10n.text("静音")
        case .system: L10n.text("系统声音")
        case .mic: L10n.text("麦克风")
        case .mixed: L10n.text("系统声音与麦克风")
        }
    }
    var systemEnabled: Bool { self == .system || self == .mixed }
    var micEnabled: Bool { self == .mic || self == .mixed }
}

enum RecordingQuality: String, CaseIterable, Codable, Sendable {
    case compact = "节省空间", balanced = "均衡", high = "高清"

    var title: String {
        switch self {
        case .compact: L10n.text("节省空间")
        case .balanced: L10n.text("均衡")
        case .high: L10n.text("高清")
        }
    }
    var bitsPerPixel: Double {
        switch self {
        case .compact: 0.055
        case .balanced: 0.105
        case .high: 0.19
        }
    }
}

struct RecordingOptions: Codable, Equatable, Sendable {
    var fps = 30
    var quality = RecordingQuality.balanced
    var sound = RecordingSound.silent
    var cursor = true
    var countdown = 3
    var microphoneID: String? = nil
}

private let rate = RecordingAudioMixer.rate

/// One converter per source so resampling state never crosses devices or pauses.
private struct AudioSource {
    private var converter: AVAudioConverter?
    private var next: Double?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                       sampleRate: Double(rate), channels: 2, interleaved: true)!

    mutating func read(_ sample: CMSampleBuffer, time: Double, into mixer: inout RecordingAudioMixer,
                       measurePeak: Bool) throws -> Float {
        let invalid = CaptureError.unavailable(L10n.text("无法转换录制音频。"))
        guard let description = sample.formatDescription, description.mediaType == .audio,
              description.mediaSubType == .linearPCM, sample.numSamples > 0 else { throw invalid }
        let source = AVAudioFormat(cmAudioFormatDescription: description)
        if converter?.inputFormat != source {
            converter = AVAudioConverter(from: source, to: format)
            converter?.primeMethod = .none
            next = nil
        }
        let frames = AVAudioFrameCount(sample.numSamples)
        guard source.sampleRate > 0, let converter,
              let input = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: frames),
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity:
                AVAudioFrameCount(ceil(Double(frames) * Double(rate) / source.sampleRate)) + 32)
        else { throw invalid }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames),
                                                            into: input.mutableAudioBufferList) == noErr else { throw invalid }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return input
        }
        guard status != .error, let data = output.floatChannelData?[0] else { throw error ?? invalid as NSError }
        guard output.frameLength > 0 else { throw invalid }
        let start = next.flatMap { abs($0 - time) < 0.001 ? $0 : nil } ?? time
        let count = Int(output.frameLength) * 2
        try mixer.append(UnsafeBufferPointer(start: data, count: count), at: start)
        next = start + Double(output.frameLength) / Double(rate)
        // Meter the converted microphone alone, before applying the mixer's gain.
        var peak: Float = 0
        if measurePeak { vDSP_maxmgv(data, 1, &peak, vDSP_Length(count)) }
        return peak
    }
}

/// SCStream and the macOS 14 microphone deliver on the same serial queue.
/// After initialization all mutable state, including writer finalization, is queue-confined.
final class RecordingWriter: NSObject, SCStreamOutput, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "com.clipforge.recording", qos: .userInitiated)
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pixels: AVAssetWriterInputPixelBufferAdaptor
    private let audio: AVAssetWriterInput?
    private let audioReady: (AVAssetWriterInput) -> Bool
    private let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                    sampleRate: Double(rate), channels: 2, interleaved: true)!
    private let options: RecordingOptions
    private let onError: @Sendable (String) -> Void
    private var timeline = RecordingTimeline()
    private var mixer: RecordingAudioMixer
    private var system = AudioSource()
    private var mic = AudioSource()
    private var lastImage: CVPixelBuffer?
    private var lastTime = CMTime.invalid
    private var active = false
    private var failed = false
    private var firstHost: Double?
    private var lastSystem: Double?
    private var lastMic: Double?
    private var microphonePeak: Float = 0

    struct Status: Sendable {
        let seconds: Double
        let microphoneLevel: Float
        let audioWarning: String?
    }

    init(url: URL, width: Int, height: Int, options: RecordingOptions,
         audioReady: @escaping (AVAssetWriterInput) -> Bool = { $0.isReadyForMoreMediaData },
         onError: @escaping @Sendable (String) -> Void) throws {
        self.audioReady = audioReady
        self.options = options
        self.onError = onError
        mixer = RecordingAudioMixer(mixed: options.sound == .mixed)
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.movieFragmentInterval = CMTime(seconds: 5, preferredTimescale: 600)
        let bitrate = Double(width * height * options.fps) * options.quality.bitsPerPixel
        let codec: AVVideoCodecType = max(width, height) > 4096 ? .hevc : .h264
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(256_000, Int(bitrate)),
                AVVideoExpectedSourceFrameRateKey: options.fps,
                AVVideoMaxKeyFrameIntervalKey: options.fps * 2,
                AVVideoAllowFrameReorderingKey: false
            ]
        ])
        video.expectsMediaDataInRealTime = true
        pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(video) else { throw CaptureError.unavailable(L10n.text("无法编码这个尺寸的画面。")) }
        writer.add(video)
        if options.sound != .silent {
            let track = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000
            ])
            track.expectsMediaDataInRealTime = true
            guard writer.canAdd(track) else { throw CaptureError.unavailable(L10n.text("无法添加音轨。")) }
            writer.add(track)
            audio = track
        } else {
            audio = nil
        }
        super.init()
        guard writer.startWriting() else { throw failure }
        writer.startSession(atSourceTime: .zero)
    }

    static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    private var failure: Error { writer.error ?? CaptureError.unavailable(L10n.text("视频写入失败，请检查磁盘空间。")) }

    func begin(at host: Double = RecordingWriter.now) {
        queue.sync {
            active = true
            firstHost = host
            microphonePeak = 0
            lastMic = nil
            lastSystem = nil
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard active, !failed, sample.isValid, sample.dataReadiness == .ready else { return }
        let host = sample.presentationTimeStamp.seconds
        do {
            if type == .screen {
                guard let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]])?.first,
                      let raw = info[.status] as? Int, let status = SCFrameStatus(rawValue: raw),
                      status == .complete || status == .started,
                      let image = sample.imageBuffer else { return }
                try appendVideo(image, host: host)
            } else {
                try appendAudio(sample, host: host, microphone: type != .audio)
            }
        } catch { fail(error) }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard active, !failed else { return }
        do {
            try appendAudio(sample, host: sample.presentationTimeStamp.seconds, microphone: true)
        } catch { fail(error) }
    }

    private func fail(_ error: Error) {
        guard !failed else { return }
        failed = true
        onError(error.localizedDescription)
    }

    func appendVideo(_ image: CVPixelBuffer, host: Double) throws {
        guard writer.status == .writing else { throw failure }
        guard video.isReadyForMoreMediaData, let position = timeline.video(at: host) else { return }
        try write(image, seconds: position)
    }

    private func write(_ image: CVPixelBuffer, seconds: Double) throws {
        let pts = CMTime(seconds: seconds, preferredTimescale: 60_000)
        if lastTime.isValid && pts <= lastTime { return }
        guard pixels.append(image, withPresentationTime: pts) else { throw failure }
        lastImage = image
        lastTime = pts
    }

    func appendAudio(_ sample: CMSampleBuffer, host: Double, microphone: Bool) throws {
        guard microphone ? options.sound.micEnabled : options.sound.systemEnabled,
              let position = timeline.position(at: host) else { return }
        do {
            if microphone {
                let peak = try mic.read(sample, time: position, into: &mixer, measurePeak: true)
                microphonePeak = max(microphonePeak, peak)
                lastMic = host
            } else {
                _ = try system.read(sample, time: position, into: &mixer, measurePeak: false)
                lastSystem = host
            }
        } catch {
            // A bad packet or format change affects just this input. Retry on its next packet.
            if microphone { mic = AudioSource() } else { system = AudioSource() }
            return
        }
        // Encoder failures still go through the normal stop-and-save path.
        try drain(until: position, flush: false)
    }

    @discardableResult
    private func drain(until seconds: Double, flush: Bool) throws -> Bool {
        guard let audio else { return true }
        guard writer.status == .writing else { throw failure }
        let format = pcm.formatDescription
        let drained = try mixer.drain(until: seconds, flush: flush, ready: { audioReady(audio) }) { frame, samples in
            var block: CMBlockBuffer?
            let bytes = samples.count * MemoryLayout<Float>.stride
            let invalid = CaptureError.unavailable(L10n.text("无法写入录制音频。"))
            guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes,
                blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes,
                flags: 0, blockBufferOut: &block) == noErr, let block else { throw invalid }
            let copied = samples.withUnsafeBytes {
                CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block,
                                              offsetIntoDestination: 0, dataLength: bytes)
            }
            var buffer: CMSampleBuffer?
            let pts = CMTime(value: Int64(frame), timescale: Int32(rate))
            guard copied == noErr,
                  CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil,
                    dataBuffer: block, formatDescription: format, sampleCount: samples.count / 2,
                    presentationTimeStamp: pts, packetDescriptions: nil, sampleBufferOut: &buffer) == noErr,
                  let buffer, audio.append(buffer) else { throw invalid }
        }
        if !drained {
            guard writer.status == .writing else { throw failure }
            // Regular samples and ticks retry without blocking video capture.
            if !flush, seconds - mixer.writtenSeconds >= 2 {
                throw CaptureError.unavailable(L10n.text("音频编码持续积压，已停止录制。"))
            }
        }
        return drained
    }

    func tick(at host: Double? = nil) async -> Status {
        await withCheckedContinuation { reply in
            queue.async { [self] in
                let now = host ?? Self.now
                let value = timeline.position(at: now)
                var warning: String?
                if active, !failed, let start = firstHost {
                    if writer.status == .failed { fail(failure) }
                    else if let value {
                        do {
                            // Keep both tracks moving even on a static screen with no audio callbacks.
                            if let lastImage, value - lastTime.seconds >= 1, video.isReadyForMoreMediaData {
                                try write(lastImage, seconds: value)
                            }
                            try drain(until: value, flush: false)
                        } catch { fail(error) }
                        warning = audioWarning(at: now, since: start)
                    } else if now - start > 8 { fail(CaptureError.unavailable(L10n.text("未收到录屏画面。"))) }
                }
                // Map -54…0 dBFS to 0…1. Valid silent buffers still count as live input.
                let level = microphonePeak > 0 ? min(1, max(0, 1 + 20 * log10(microphonePeak) / 54)) : 0
                microphonePeak = 0
                reply.resume(returning: Status(seconds: value ?? timeline.completed,
                                               microphoneLevel: level, audioWarning: warning))
            }
        }
    }

    private func audioWarning(at now: Double, since start: Double) -> String? {
        let missingMic = options.sound.micEnabled && now - (lastMic ?? start) > 5
        let missingSystem = options.sound.systemEnabled && now - (lastSystem ?? start) > 5
        if missingMic, lastMic != nil { mic = AudioSource(); lastMic = nil }
        if missingSystem, lastSystem != nil { system = AudioSource(); lastSystem = nil }
        if missingMic && missingSystem { return L10n.text("音频中断") }
        if missingMic { return L10n.text("麦克风中断") }
        if missingSystem { return L10n.text("系统音频中断") }
        return nil
    }

    func pause(at host: Double) async throws -> Double {
        try await withCheckedThrowingContinuation { reply in
            queue.async { [self] in
                guard active else { reply.resume(returning: timeline.completed); return }
                active = false
                microphonePeak = 0
                timeline.pause(at: host)
                defer {
                    lastImage = nil
                    mic = AudioSource()
                    system = AudioSource()
                }
                do {
                    if let lastImage, video.isReadyForMoreMediaData {
                        try write(lastImage, seconds: timeline.completed)
                    }
                    flushAudio(deadline: .now() + .seconds(1), reply: reply)
                } catch { reply.resume(throwing: error) }
            }
        }
    }

    // Capture callbacks stop on pause. Retry on the writer queue until the last
    // partial block is accepted, or let the coordinator save the usable portion.
    private func flushAudio(deadline: DispatchTime, reply: CheckedContinuation<Double, Error>) {
        do {
            if try drain(until: timeline.completed, flush: true) {
                reply.resume(returning: timeline.completed)
            } else if .now() >= deadline {
                reply.resume(throwing: CaptureError.unavailable(L10n.text("等待音频编码超时，末尾音频可能不完整。")))
            } else {
                queue.asyncAfter(deadline: .now() + .milliseconds(10)) { [self] in
                    flushAudio(deadline: deadline, reply: reply)
                }
            }
        } catch { reply.resume(throwing: error) }
    }

    func finish(at host: Double = RecordingWriter.now) async throws {
        // Normally the session already paused. A direct stop must drain too.
        do { _ = try await pause(at: host) }
        catch { queue.async { [self] in fail(error) } }
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard lastTime.isValid else {
                    writer.cancelWriting()
                    reply.resume(throwing: CaptureError.unavailable(L10n.text("没有录到有效画面。")))
                    return
                }
                guard writer.status == .writing else { reply.resume(throwing: failure); return }
                let end = CMTime(seconds: max(timeline.completed, lastTime.seconds + 1 / Double(options.fps)),
                                 preferredTimescale: 60_000)
                writer.endSession(atSourceTime: end)
                video.markAsFinished()
                audio?.markAsFinished()
                writer.finishWriting { [self] in
                    if writer.status == .completed { reply.resume() }
                    else { reply.resume(throwing: failure) }
                }
            }
        }
    }
}
