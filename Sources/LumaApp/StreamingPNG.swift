import CoreGraphics
import CShotStitch
import Darwin
import Foundation
import zlib

/// The renderer supplies top-to-bottom RGBA strips. Keep one zlib stream across
/// IDAT chunks, and never publish a partial PNG on cancellation or I/O failure.
enum StreamingPNG {
    static func writeHorizontal(_ raster: LongCaptureRaster, to url: URL) throws {
        try write(to: url, width: raster.width, height: raster.height, space: raster.colorSpace) { strip, rows in
            guard let data = strip.data else { throw RedactionRendererError.unableToCreateOutput }
            try raster.copyRows(rows, into: .init(start: data, count: strip.bytesPerRow * rows.count))
        }
    }

    static func write(to url: URL, width: Int, height: Int, space: CGColorSpace,
                      draw: (CGContext, Range<Int>) throws -> Void) throws {
        let failure = RedactionRendererError.unableToCreateOutput
        guard width > 0, width <= 200_000, height > 0, height <= 200_000 else { throw failure }
        let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw failure }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var complete = false
        defer {
            if !complete {
                try? file.close()
                try? FileManager.default.removeItem(at: url)
            }
        }

        func bigEndian(_ number: UInt32) -> Data {
            withUnsafeBytes(of: number.bigEndian) { Data($0) }
        }
        func chunk(_ tag: String, _ payload: Data) throws {
            var data = Data(tag.utf8)
            data.append(payload)
            let checksum = data.withUnsafeBytes { bytes in
                crc32(0, bytes.bindMemory(to: Bytef.self).baseAddress, uInt(bytes.count))
            }
            try file.write(contentsOf: bigEndian(UInt32(payload.count)))
            try file.write(contentsOf: data)
            try file.write(contentsOf: bigEndian(UInt32(checksum)))
        }
        try file.write(contentsOf: Data([137, 80, 78, 71, 13, 10, 26, 10]))
        let dimensions = bigEndian(UInt32(width)) + bigEndian(UInt32(height))
        try chunk("IHDR", dimensions + Data([8, 6, 0, 0, 0]))
        if space.name as String? == CGColorSpace.sRGB as String {
            try chunk("sRGB", Data([0]))
        } else if let profile = space.copyICCData() as Data? {
            // Preserve display profiles (including P3). Device RGB with no
            // profile stays untagged instead of assigning a different gamut.
            var length = compressBound(uLong(profile.count))
            var compressed = [UInt8](repeating: 0, count: Int(length))
            let status = profile.withUnsafeBytes { source in
                compress2(&compressed, &length, source.bindMemory(to: Bytef.self).baseAddress,
                          uLong(source.count), Z_DEFAULT_COMPRESSION)
            }
            guard status == Z_OK else { throw failure }
            try chunk("iCCP", Data("Display\0\0".utf8) + Data(compressed.prefix(Int(length))))
        }

        // zlib retains the address of z_stream from initialization through end.
        var stream = z_stream()
        try withUnsafeMutablePointer(to: &stream) { state in
            guard deflateInit_(state, 1, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else { throw failure }
            defer { deflateEnd(state) }
            let stride = width * 4
            let stripHeight = min(1024, max(1, 6 * 1024 * 1024 / stride))
            var filtered = [UInt8](repeating: 0, count: (stride + 1) * stripHeight)
            var compressed = [UInt8](repeating: 0, count: 64 * 1024)
            for top in Swift.stride(from: 0, to: height, by: stripHeight) {
                try Task.checkCancellation()
                try autoreleasepool {
                    let end = min(top + stripHeight, height)
                    let count = end - top
                    guard let strip = CGContext(data: nil, width: width, height: count,
                                                bitsPerComponent: 8, bytesPerRow: stride, space: space,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                          let pixels = strip.data else { throw failure }
                    strip.setBlendMode(.copy)
                    try draw(strip, top..<end)
                    let size = (stride + 1) * count
                    guard luma_png_rows(pixels.assumingMemoryBound(to: UInt8.self), stride * count,
                                        &filtered, size, width) else { throw failure }
                    try filtered.withUnsafeMutableBufferPointer { input in
                        state.pointee.next_in = input.baseAddress
                        state.pointee.avail_in = uInt(size)
                        let last = end == height
                        while true {
                            try Task.checkCancellation()
                            let status = compressed.withUnsafeMutableBufferPointer { output in
                                state.pointee.next_out = output.baseAddress
                                state.pointee.avail_out = uInt(output.count)
                                return deflate(state, last ? Z_FINISH : Z_NO_FLUSH)
                            }
                            guard status == Z_OK || (last && status == Z_STREAM_END) else { throw failure }
                            let written = compressed.count - Int(state.pointee.avail_out)
                            if written > 0 { try chunk("IDAT", Data(compressed.prefix(written))) }
                            if last ? status == Z_STREAM_END : state.pointee.avail_in == 0 { break }
                        }
                    }
                }
            }
        }
        try Task.checkCancellation()
        try chunk("IEND", Data())
        try file.close()
        complete = true
    }
}
