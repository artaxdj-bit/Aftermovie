import Foundation

nonisolated struct CompositionMeasurements: Sendable {
    struct Point: Sendable {
        let x: Double
        let y: Double
    }

    typealias BoundingBox = MediaCompositionAnalysis.BoundingBox

    struct SpatialDistribution: Sendable {
        let center: Point
        let standardDeviation: Point
        let weightedCoverage: Double
        let boundingBox: BoundingBox?
    }

    struct Attention: Sendable {
        let center: Point
        let standardDeviation: Point
        let salientRegions: [BoundingBox]
    }

    struct ForegroundInstance: Sendable {
        let index: Int
        let spatialDistribution: SpatialDistribution
        let mask: MediaSpatialGrid
    }

    struct PersonInstance: Sendable {
        let personIndex: Int
        let foregroundIndex: Int?
        let mask: MediaSpatialGrid
    }

    struct Sample: Sendable {
        let sampleIndex: Int
        let timeOffset: TimeInterval?
        let attention: Attention?
        let foregroundInstances: [ForegroundInstance]?
        let personInstances: [PersonInstance]
        let personRegion: SpatialDistribution?

    }

    let samples: [Sample]
    var persisted: MediaCompositionAnalysis {
        .init(
            samples: samples.map { sample in
                .init(
                    sampleIndex: sample.sampleIndex, timeOffset: sample.timeOffset,
                    attention: sample.attention.map { .init(salientRegions: $0.salientRegions) })
            })
    }

}
