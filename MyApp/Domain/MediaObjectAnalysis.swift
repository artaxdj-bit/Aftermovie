import Foundation

nonisolated struct MediaObjectAnalysis: Codable, Sendable {
    struct BoundingBox: Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct Detection: Codable, Sendable {
        let classLabel: String
        let confidence: Double
        let boundingBox: BoundingBox
    }

    struct Sample: Codable, Sendable {
        let sampleIndex: Int
        let timeOffset: TimeInterval?
        let detections: [Detection]
    }

    let samples: [Sample]
}
