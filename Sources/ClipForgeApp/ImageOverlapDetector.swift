import CoreGraphics
import Foundation

struct ImageOverlapDetector {
    func overlap(previous: CGImage, current: CGImage) -> Int {
        guard previous.width == current.width,
              previous.height > 20,
              current.height > 20,
              let previousBytes = previous.dataProvider?.data as Data?,
              let currentBytes = current.dataProvider?.data as Data? else {
            return fallback(previous: previous, current: current)
        }

        let previousStride = previous.bytesPerRow
        let currentStride = current.bytesPerRow
        let minimum = max(12, min(previous.height, current.height) / 20)
        let maximum = min(previous.height, current.height) * 9 / 10
        var bestOverlap = fallback(previous: previous, current: current)
        var bestError = Double.greatestFiniteMagnitude

        for candidate in stride(from: minimum, through: maximum, by: max(4, min(previous.height, current.height) / 80)) {
            let error = matchingError(
                previous: previousBytes,
                previousStride: previousStride,
                current: currentBytes,
                currentStride: currentStride,
                width: min(previous.width, current.width),
                previousHeight: previous.height,
                currentHeight: current.height,
                overlap: candidate
            )
            if error < bestError {
                bestError = error
                bestOverlap = candidate
            }
        }

        // Keep a conservative fallback for blank or animated content.
        return bestError.isFinite && bestError < 72 ? bestOverlap : fallback(previous: previous, current: current)
    }

    private func matchingError(
        previous: Data,
        previousStride: Int,
        current: Data,
        currentStride: Int,
        width: Int,
        previousHeight: Int,
        currentHeight: Int,
        overlap: Int
    ) -> Double {
        let columns = 12
        let rows = 16
        var total = 0.0
        var samples = 0

        for row in 0..<rows {
            let progress = Double(row) / Double(rows - 1)
            let previousY = previousHeight - overlap + Int(progress * Double(max(0, overlap - 1)))
            let currentY = Int(progress * Double(max(0, overlap - 1)))
            for column in 0..<columns {
                let x = Int(Double(max(0, width - 1)) * Double(column) / Double(columns - 1))
                let previousGray = gray(data: previous, stride: previousStride, x: x, y: previousY)
                let currentGray = gray(data: current, stride: currentStride, x: x, y: currentY)
                total += abs(previousGray - currentGray)
                samples += 1
            }
        }

        return samples == 0 ? .greatestFiniteMagnitude : total / Double(samples)
    }

    private func gray(data: Data, stride: Int, x: Int, y: Int) -> Double {
        let index = y * stride + x * 4
        guard index + 2 < data.count else { return 0 }
        let blue = Double(data[index])
        let green = Double(data[index + 1])
        let red = Double(data[index + 2])
        return red * 0.299 + green * 0.587 + blue * 0.114
    }

    private func fallback(previous: CGImage, current: CGImage) -> Int {
        min(120, max(0, min(previous.height, current.height) / 5))
    }
}
