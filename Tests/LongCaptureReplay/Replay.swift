import ClipForgeCore
import CoreGraphics
import Foundation

private func readBytes(_ count: Int) -> Data {
    var data = Data(count: count)
    let n = data.withUnsafeMutableBytes { fread($0.baseAddress!, 1, count, stdin) }
    precondition(n == count, "Incomplete synthetic fixture")
    return data
}

private func number() -> Int {
    readBytes(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
}

@main struct Replay {
    static func main() async throws {
        print("case,frames,expected,height,rejected,differentPixels,p50ms,p95ms")
        var failed = false
        for index in 0..<11 {
            precondition(number() == index)
            let width = number(), height = number(), count = number()
            let left = number(), columns = number(), end = number()
            let processor = LongCaptureProcessor()
            var canvas: LongCaptureProcessor.Canvas?
            var elapsed = [Double]()
            var rejected = 0
            for _ in 0..<count {
                let data = readBytes(width * height * 4)
                let image = CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: CGDataProvider(data: data as CFData)!, decode: nil,
                    shouldInterpolate: false, intent: .defaultIntent
                )!
                let start = DispatchTime.now().uptimeNanoseconds
                let update: LongCaptureProcessor.Update
                if let previous = canvas {
                    update = try await processor.sample(image, previous: previous)
                } else {
                    update = try await processor.begin(image: image, scale: 1)
                }
                if case .noMatch = update.motion { rejected += 1 }
                canvas = update.canvas
                elapsed.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6)
            }
            elapsed.sort()
            let image = try await processor.finish(canvas!)
            let reference = readBytes(columns * (end - height) * 4)
            var differences = 0
            if image.height >= end && image.width == width {
                let data = image.dataProvider!.data! as Data
                data.withUnsafeBytes { actual in
                    reference.withUnsafeBytes { wanted in
                        let dst = actual.bindMemory(to: UInt32.self)
                        let src = wanted.bindMemory(to: UInt32.self)
                        for y in height..<end {
                            for x in 0..<columns {
                                let pixel = src[(y - height) * columns + x]
                                if pixel != 0 && dst[y * image.bytesPerRow / 4 + left + x] != pixel {
                                    differences += 1
                                }
                            }
                        }
                    }
                }
            } else {
                differences = -1
            }
            let timing = String(format: "%.2f,%.2f", elapsed[count / 2], elapsed[count * 95 / 100])
            print("\(index + 1),\(count),\(end + height),\(image.height),\(rejected),\(differences),\(timing)")
            // Upstream allows 64 differing pixels in the fast translucent-overlay fixture.
            if image.height != end + height || rejected != 0 || differences < 0 || differences > (index == 3 ? 64 : 0) {
                failed = true
            }
        }
        if failed { exit(1) }
    }
}
