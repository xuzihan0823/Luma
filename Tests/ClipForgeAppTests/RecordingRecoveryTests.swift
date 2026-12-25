import AVFoundation
import ClipForgeCore
import Testing
@testable import ClipForgeApp

struct RecordingRecoveryTests {
    private func packet(amplitude: Float, rate: Int = 48_000) throws -> CMSampleBuffer {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let frames = rate / 10
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0..<frames { samples[i] = amplitude * sin(Float(i) * 2 * .pi * 400 / Float(rate)) }
        var sample: CMSampleBuffer?
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: Int32(rate)),
                                        presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        try #require(CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format.formatDescription,
            sampleCount: frames, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample) == noErr)
        let result = try #require(sample)
        try #require(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr)
        return result
    }

    private func begin(_ writer: RecordingWriter, at host: Double) throws {
        writer.begin(at: host)
        try writer.queue.sync {
            var image: CVPixelBuffer?
            try #require(CVPixelBufferCreate(nil, 320, 200, kCVPixelFormatType_32BGRA, nil, &image) == kCVReturnSuccess)
            let frame = try #require(image)
            CVPixelBufferLockBaseAddress(frame, [])
            memset(CVPixelBufferGetBaseAddress(frame), 0, CVPixelBufferGetDataSize(frame))
            CVPixelBufferUnlockBaseAddress(frame, [])
            try writer.appendVideo(frame, host: host)
        }
    }

    @Test func missingBothInputsAndReceivingSilentPackets() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try RecordingFile(directory: dir)
        let writer = try RecordingWriter(url: file.temporary, width: 320, height: 200,
                                         options: .init(sound: .mixed)) { Issue.record("\($0)") }
        try begin(writer, at: 100)
        for i in 1...52 {
            _ = await writer.tick(at: 100 + Double(i) / 10)
            try await Task.sleep(for: .milliseconds(2))
        }
        let silence = try packet(amplitude: 0)
        try writer.queue.sync {
            try writer.appendAudio(silence, host: 104, microphone: true) // too late to be encoded
        }
        #expect(await writer.tick(at: 105.2).audioWarning == "音频中断")
        try writer.queue.sync { try writer.appendAudio(silence, host: 105.2, microphone: true) }
        let micBack = await writer.tick(at: 105.3)
        #expect(micBack.microphoneLevel == 0 && micBack.audioWarning == "系统音频中断")
        try writer.queue.sync { try writer.appendAudio(silence, host: 105.3, microphone: false) }
        #expect(await writer.tick(at: 105.4).audioWarning == nil)
        _ = try await writer.pause(at: 105.4)
        try await writer.finish()
    }

    @Test(arguments: [RecordingSound.mic, .system, .mixed])
    func resumesAtCurrentTimeAfterAudioInterruption(sound: RecordingSound) async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = try RecordingFile(directory: dir)
        let writer = try RecordingWriter(url: file.temporary, width: 320, height: 200,
                                         options: RecordingOptions(sound: sound)) { Issue.record("\($0)") }
        try begin(writer, at: 100)
        let signal = try packet(amplitude: 0.5)
        let silence = try packet(amplitude: 0)
        let recovered = try packet(amplitude: 0.8, rate: 44_100)
        for i in 0..<60 {
            let host = 100 + Double(i) / 10
            try writer.queue.sync {
                if sound == .mixed {
                    // Continuous system audio, including valid silence, is independent of the mic.
                    try writer.appendAudio(i < 40 ? signal : silence, host: host, microphone: false)
                }
                if i == 0 || i >= 55 {
                    try writer.appendAudio(i == 0 ? signal : recovered, host: host, microphone: sound.micEnabled)
                } else if i == 52 {
                    // A corrupt timestamp must not clear the warning or stop the recording.
                    try writer.appendAudio(signal, host: host + 800, microphone: sound.micEnabled)
                }
            }
            let status = await writer.tick(at: host + 0.1)
            if (50...54).contains(i) {
                #expect(status.audioWarning == (sound.micEnabled ? "麦克风中断" : "系统音频中断"))
            } else {
                #expect(status.audioWarning == nil)
            }
            if sound.micEnabled && (i == 0 || i >= 55) {
                #expect(status.microphoneLevel > 0.8 && status.microphoneLevel <= 1)
            } else {
                #expect(status.microphoneLevel == 0)
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        _ = try await writer.pause(at: 106)
        try begin(writer, at: 200)
        let resumed = await writer.tick(at: 200.1)
        #expect(resumed.audioWarning == nil && resumed.microphoneLevel == 0)
        #expect(abs(resumed.seconds - 6.1) < 0.001)
        _ = try await writer.pause(at: 200.2)
        try await writer.finish()
        try file.publish()
        let asset = AVURLAsset(url: file.destination)
        #expect(try await asset.load(.isPlayable))
        let duration = try await asset.load(.duration).seconds
        #expect(abs(duration - 6.2) < 0.08)
        let audio = try AVAudioFile(forReading: file.destination)
        func peak(at second: Double) throws -> Float {
            audio.framePosition = AVAudioFramePosition(second * audio.processingFormat.sampleRate)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4_800))
            try audio.read(into: buffer)
            let data = try #require(buffer.floatChannelData?[0])
            return UnsafeBufferPointer(start: data, count: Int(buffer.frameLength)).map(abs).max() ?? 0
        }
        #expect((try peak(at: 2) > 0.1) == (sound == .mixed))
        #expect(try peak(at: 4.8) < 0.01)
        #expect(try peak(at: 5.7) > 0.1)
    }
}
