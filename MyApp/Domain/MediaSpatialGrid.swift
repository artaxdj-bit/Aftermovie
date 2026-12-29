import Foundation

/// A small top-row-first image grid. Coordinates passed to value are Vision-style
/// normalized coordinates with the origin at the lower left.
nonisolated struct MediaSpatialGrid: Sendable {
    static let side = 64

    let width: Int
    let height: Int
    let samples: Data

    init(width: Int, height: Int, samples: [UInt8]) {
        self.width = width
        self.height = height
        self.samples = Data(samples)
    }

    func value(column: Int, row: Int) -> Double {
        guard column >= 0, column < width, row >= 0, row < height,
              samples.count == width * height else { return 0 }
        return Double(samples[row * width + column]) / 255
    }

    func point(column: Int, row: Int) -> (x: Double, y: Double) {
        ((Double(column) + 0.5) / Double(width),
         1 - (Double(row) + 0.5) / Double(height))
    }
}
