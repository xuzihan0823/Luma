import LumaCore
import Foundation
import ImageIO

// Vision caches its models for the lifetime of the process. Keep the first
// detector warm, reuse it for a burst of requests, then release the process.
actor VisionWorker {
    static let argument = "--local-vision-worker"
    static let indexArgument = "--history-vision-worker"
    // Keep the initial launch primer, then allow only a short burst of reuse.
    // The timer is cancelled before every request, including multi-tile reads.
    static let ocr = VisionWorker(idleDelay: .seconds(2))
    static let redaction = VisionWorker(idleDelay: .zero)

    enum Request: Codable {
        case prime
        case recognize(URL, startup: Bool)
        case detect(URL, cold: Bool)
        case index(file: URL?, png: Data?)
        case classify(file: URL?, png: Data?)
    }

    enum Reply: Codable {
        case text(String)
        case tags([String])
        case ready
        case progress
        case provisional([OCRLine])
        case lines([OCRLine])
        case targets(SmartRedactionDetectionResult)
        case failed
    }

    // Blocking pipe reads must not tie up Swift's cooperative executor.
    private let queue: DispatchSerialQueue
    private let background: Bool
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let executable: URL?
    private let idleDelay: Duration
    private let primeDelay: Duration
    private let timeout: Duration
    private let recoveryTimeout: Duration
    private var connection: Connection?
    private var indexedImages = 0
    private var expiry: Task<Void, Never>?
    var running: Bool { connection?.process.isRunning == true }

    init(executable: URL? = Bundle.main.executableURL, idleDelay: Duration = .seconds(20),
         primeDelay: Duration = .seconds(60), timeout: Duration = .seconds(8), recoveryTimeout: Duration = .milliseconds(1200), background: Bool = false) {
        self.background = background
        queue = DispatchSerialQueue(label: "com.clipforge.vision-worker", qos: background ? .utility : .userInitiated)
        self.timeout = timeout
        self.recoveryTimeout = recoveryTimeout
        self.executable = executable
        self.idleDelay = idleDelay
        self.primeDelay = primeDelay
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
            scheduleExpiry()
            return
        }
        _ = try? exchange(.prime)
        if running { scheduleExpiry() }
    }

    private func scheduleExpiry(after delay: Duration? = nil) {
        expiry?.cancel()
        expiry = Task { [weak self, idleDelay = delay ?? idleDelay] in
            try? await Task.sleep(for: idleDelay)
            guard !Task.isCancelled else { return }
            await self?.expire()
        }
    }

    func exchange(_ request: Request) throws -> Reply {
        do {
            return try attempt(request)
        } catch {
            try Task.checkCancellation()
            guard case .recognize(let url, _) = request else { throw error }
            // Retry once in a fresh process using the fast startup revision.
            return try attempt(.recognize(url, startup: true))
        }
    }

    private func receive(_ request: Request, from output: FileHandle) throws -> Reply {
        let limit: Duration
        switch request {
        case .prime: limit = min(timeout, .seconds(4))
        case .recognize, .index, .classify: limit = timeout
        case .detect: limit = .seconds(120)
        }
        while true {
            let reply = try VisionPipe.read(Reply.self, from: output, cancellable: true, timeout: limit)
            switch reply {
            case .progress:
                // A long capture can take many seconds, but each tile must make progress.
                continue
            case .provisional(let primary):
                do {
                    let final = try VisionPipe.read(Reply.self, from: output, cancellable: true, timeout: recoveryTimeout)
                    if case .lines = final { return final }
                } catch {
                    try Task.checkCancellation()
                }
                stop()
                return .lines(primary)
            default: return reply
            }
        }
    }

    private func attempt(_ request: Request) throws -> Reply {
        try Task.checkCancellation()
        // A real request can win the race with the startup primer.
        if case .prime = request, running { return .ready }
        expiry?.cancel()
        do {
            if !running {
                guard let executable else { throw CocoaError(.executableNotLoadable) }
                indexedImages = 0
                connection = try Connection(executable, background: background)
            }
            guard let connection else { throw CocoaError(.executableNotLoadable) }
            try VisionPipe.write(request, to: connection.input)
            let reply = try receive(request, from: connection.output)
            try Task.checkCancellation()
            // Give the startup detector a longer, bounded first-use window.
            if case .prime = request {
                if case .failed = reply { stop() } else { scheduleExpiry(after: primeDelay) }
                return reply
            }
            // Vision retains model and image buffers. Recycle even during continuous backfill.
            if background { indexedImages += 1 }
            if idleDelay == .zero || !running || indexedImages >= 5 {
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

        init(_ executable: URL, background: Bool) throws {
            let requests = Pipe(), replies = Pipe()
            input = requests.fileHandleForWriting
            output = replies.fileHandleForReading
            process.executableURL = executable
            process.arguments = [background ? VisionWorker.indexArgument : VisionWorker.argument]
            process.standardInput = requests
            process.standardOutput = replies
            process.standardError = FileHandle.nullDevice
            process.qualityOfService = background ? .utility : .userInitiated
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
                            let lines = try VisionOCRService.readFile(url, startup: startup || !hasRecognizedText) {
                                try VisionPipe.write(Reply.progress, to: output)
                            } provisional: { primary in
                                try VisionPipe.write(Reply.provisional(primary), to: output)
                            }
                            if !lines.isEmpty { hasRecognizedText = true }
                            reply = .lines(lines)
                        case let .classify(file, png):
                            reply = .tags(try SmartImageClassifier.classify(file: file, png: png))
                        case let .index(file, png):
                            reply = .text(try VisionOCRService.indexText(file: file, png: png) {
                                try VisionPipe.write(Reply.progress, to: output)
                            })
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

    static func read<T: Decodable>(_ type: T.Type, from file: FileHandle, cancellable: Bool = false,
                                   timeout: Duration? = nil) throws -> T {
        // One deadline covers the header and all body fragments.
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        func receive(_ count: Int) throws -> Data {
            var data = Data()
            while data.count < count {
                if cancellable || deadline != nil {
                    if cancellable { try Task.checkCancellation() }
                    if let deadline, ContinuousClock.now >= deadline { throw OCRServiceError.timedOut }
                    var fd = pollfd(fd: file.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&fd, 1, 100)
                    if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                    guard ready > 0 else { throw CocoaError(.fileReadUnknown) }
                }
                // FileHandle.read(upToCount:) can block until the entire count
                // arrives on macOS. One POSIX read returns the available fragment,
                // then the next poll checks cancellation and the same deadline.
                var chunk = Data(count: min(count - data.count, 65536))
                let bytes = chunk.withUnsafeMutableBytes {
                    Darwin.read(file.fileDescriptor, $0.baseAddress, $0.count)
                }
                if bytes < 0 && errno == EINTR { continue }
                guard bytes > 0 else { throw CocoaError(.fileReadCorruptFile) }
                data.append(chunk.prefix(bytes))
            }
            return data
        }
        let size = try receive(4).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard size > 0 && size <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadCorruptFile) }
        return try PropertyListDecoder().decode(type, from: receive(Int(size)))
    }
}
