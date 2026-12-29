import Foundation

/// Only attention regions are read after import. Masks and spatial moments stay transient.
nonisolated struct MediaCompositionAnalysis: Codable, Sendable {
    struct BoundingBox: Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct Attention: Codable, Sendable { let salientRegions: [BoundingBox] }

    struct Sample: Codable, Sendable {
        let sampleIndex: Int
        let timeOffset: TimeInterval?
        let attention: Attention?
    }
    let samples: [Sample]
}
