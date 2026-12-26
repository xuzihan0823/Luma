import Foundation
import Testing
import ClipForgeCore

struct RecordingTests {
    @Test func timelineTrimsPausesAndStartsWithFirstImage() {
        var clock = RecordingTimeline()
        #expect(clock.position(at: 11) == nil)
        #expect(clock.video(at: 12) == 0)
        #expect(clock.position(at: 13) == 1)
        clock.pause(at: 15)
        clock.pause(at: 16)
        #expect(clock.completed == 3)
        #expect(clock.position(at: 25) == nil)
        #expect(clock.video(at: 32) == 3)
        #expect(clock.position(at: 35) == 6)
    }

    @Test func mixerAlignsClampsAndDropsSamplesAcrossPause() throws {
        var mix = RecordingAudioMixer(mixed: true)
        func feed(_ data: [Float], _ time: Double) throws {
            try data.withUnsafeBufferPointer { try mix.append($0, at: time) }
        }
        let step = 1 / Double(RecordingAudioMixer.rate)
        try feed([1, 1, 1, 1], -step)
        try feed([0.5, -1, 4, -4, 1, 1], 0)
        mix.drain(until: 0.01, flush: false) { _, _ in Issue.record("flushed before both inputs arrived") }
        var results = [Float]()
        mix.drain(until: 2 * step, flush: true) { offset, data in
            #expect(offset == 0)
            results += data
        }
        #expect(results == [0.75, 0, 1, -1])
        try feed([1, 1, -1, 0], step)
        mix.drain(until: 3 * step, flush: true) { offset, data in
            #expect(offset == 2)
            #expect(data == [-0.5, 0])
            results += data
        }
        #expect(results.count == 6)
        #expect(throws: CaptureError.self) { try feed([0, 0], 600) }
    }

    @Test func mixerRetriesTheUnwrittenBlockAfterBackpressureAndFailure() throws {
        var mix = RecordingAudioMixer(mixed: false)
        let samples = Array(repeating: Float(0.25), count: 960) + [-0.75, 0.5]
        try samples.withUnsafeBufferPointer { try mix.append($0, at: 0) }
        let end = 481 / Double(RecordingAudioMixer.rate)
        var output = [Float]()
        let drained = mix.drain(until: end, flush: true, ready: { output.isEmpty }) { offset, block in
            #expect(offset == 0)
            output += block
        }
        #expect(!drained)
        #expect(output.count == 960)
        #expect(throws: CaptureError.self) {
            try mix.drain(until: end, flush: true) { offset, block in
                #expect(offset == 480)
                #expect(block == [-0.75, 0.5])
                throw CaptureError.unavailable("模拟写入错误")
            }
        }
        #expect(mix.writtenSeconds == 0.01)
        mix.drain(until: end, flush: true) { offset, block in
            #expect(offset == 480)
            output += block
        }
        #expect(output == samples)
        #expect(mix.writtenSeconds == end)
        #expect(throws: CaptureError.self) {
            try samples.withUnsafeBufferPointer { try mix.append($0, at: end + 4.999) }
        }
    }

    @Test func neverOverwriteVideo() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let file = try RecordingFile(directory: dir)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data().write(to: file.temporary)
        #expect(throws: CaptureError.self) { try file.publish() }
        try Data([1]).write(to: file.temporary)
        try Data([2]).write(to: file.destination)
        #expect(throws: Error.self) { try file.publish() }
        #expect(try Data(contentsOf: file.temporary) == Data([1]))
        #expect(try Data(contentsOf: file.destination) == Data([2]))
    }
}
