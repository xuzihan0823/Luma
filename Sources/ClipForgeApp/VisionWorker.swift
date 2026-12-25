import ClipForgeCore
import Foundation
import ImageIO

// Vision caches its models for the lifetime of the process. Keep the first
// detector warm, reuse it for a burst of requests, then release the process.
actor VisionWorker {
    static let argument = "--local-vision-worker"
    static let ocr = VisionWorker()
    static let redaction = VisionWorker(idleDelay: .zero)

    enum Request: Codable {
        case prime
        case recognize(URL, startup: Bool)
        case detect(URL, cold: Bool)
    }

    enum Reply: Codable {
        case ready
        case lines([OCRLine])
        case targets(SmartRedactionDetectionResult)
        case failed
    }

    // Blocking pipe reads must not tie up Swift's cooperative executor.
    private let queue = DispatchSerialQueue(label: "com.clipforge.vision-worker", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let executable: URL?
    private let idleDelay: Duration
    private var connection: Connection?
    private var expiry: Task<Void, Never>?
    var running: Bool { connection?.process.isRunning == true }

    init(executable: URL? = Bundle.main.executableURL, idleDelay: Duration = .seconds(20)) {
        self.executable = executable
        self.idleDelay = idleDelay
    }

    func stop() {
        expiry?.cancel()
        expiry = nil
        connection?.close()
        connection = nil
    }

    // Once a burst has expired, prepare again while the user selects a region.
    // An unused speculative warm-up must expire too.
    func prepareForCapture() {
        if running {
            if expiry != nil { scheduleExpiry() }
            return
        }
        _ = try? exchange(.prime)
        if running { scheduleExpiry() }
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        expiry = Task { [weak self, idleDelay] in
            try? await Task.sleep(for: idleDelay)
            guard !Task.isCancelled else { return }
            await self?.expire()
        }
    }

    func exchange(_ request: Request) throws -> Reply {
        try Task.checkCancellation()
        // A real request can win the race with the startup primer.
        if case .prime = request, running { return .ready }
        expiry?.cancel()
        do {
            if !running {
                guard let executable else { throw CocoaError(.executableNotLoadable) }
                connection = try Connection(executable)
            }
            guard let connection else { throw CocoaError(.executableNotLoadable) }
            try VisionPipe.write(request, to: connection.input)
            let reply = try VisionPipe.read(Reply.self, from: connection.output, cancellable: true)
            try Task.checkCancellation()
            // Never evict the startup detector before the first user request.
            if case .prime = request {
                if case .failed = reply { stop() }
                return reply
            }
            if idleDelay == .zero {
                stop()
            } else {
                scheduleExpiry()
            }
            return reply
        } catch {
            stop()
            throw error
        }
    }

    private func expire() {
        if !Task.isCancelled { stop() }
    }

    private final class Connection {
        let process = Process()
        let input: FileHandle
        let output: FileHandle

        init(_ executable: URL) throws {
            let requests = Pipe(), replies = Pipe()
            input = requests.fileHandleForWriting
            output = replies.fileHandleForReading
            process.executableURL = executable
            process.arguments = [VisionWorker.argument]
            process.standardInput = requests
            process.standardOutput = replies
            process.standardError = FileHandle.nullDevice
            process.qualityOfService = .userInitiated
            guard fcntl(input.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else { throw CocoaError(.fileWriteUnknown) }
            try process.run()
        }

        func close() {
            try? input.close()
            if process.isRunning { process.terminate() }
            try? output.close()
        }
    }

    // No AppKit, preferences or network access in this entry point. File URLs and
    // recognition results travel only through inherited pipes, never argv or disk.
    static func serve() {
        let input = FileHandle.standardInput, output = FileHandle.standardOutput
        var hasRecognizedText = false
        do {
            while true {
                try autoreleasepool {
                    let request = try VisionPipe.read(Request.self, from: input)
                    let reply: Reply
                    do {
                        switch request {
                        case .prime:
                            try VisionOCRService.prepareModels(startup: true)
                            reply = .ready
                        case let .recognize(url, startup):
                            guard url.isFileURL else { throw OCRServiceError.missingFile }
                            // Each replacement process needs the same first-request
                            // protection as the original process after an install.
                            let lines = try VisionOCRService.readFile(url, startup: startup || !hasRecognizedText)
                            if !lines.isEmpty { hasRecognizedText = true }
                            reply = .lines(lines)
                        case let .detect(url, cold):
                            guard url.isFileURL,
                                  let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
                            else { throw OCRServiceError.unreadableImage }
                            reply = .targets(try SmartRedactionDetector().scan(image: image, cold: cold, check: {}))
                        }
                    } catch {
                        reply = .failed
                    }
                    try VisionPipe.write(reply, to: output)
                }
            }
        } catch {
            // EOF when the parent quits or closes the session.
            return
        }
    }
}

// A single response can exceed the kernel's pipe buffer for tall captures.
enum VisionPipe {
    static func write<T: Encodable>(_ value: T, to file: FileHandle) throws {
        let data = try PropertyListEncoder().encode(value)
        guard let size = UInt32(exactly: data.count) else { throw CocoaError(.fileWriteOutOfSpace) }
        try withUnsafeBytes(of: size.bigEndian) { try file.write(contentsOf: $0) }
        try file.write(contentsOf: data)
    }

    static func read<T: Decodable>(_ type: T.Type, from file: FileHandle, cancellable: Bool = false) throws -> T {
        func receive(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                if cancellable {
                    try Task.checkCancellation()
                    var fd = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&fd, 1, 100)
                    if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                    guard ready > 0 else { throw CocoaError(.fileReadUnknown) }
                }
                guard let chunk = try file.read(upToCount: min(count - data.count, 65536)), !chunk.isEmpty
                else { throw CocoaError(.fileReadCorruptFile) }
                data.append(chunk)
            }
            return data
        }
        let size = try receive(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard size > 0 && size <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        return try PropertyListDecoder().decode(type, from: receive(Int(size)))
    }
}
