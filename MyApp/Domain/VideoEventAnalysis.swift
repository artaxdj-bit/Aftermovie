import Foundation

/// Experimental evidence only. Neither support hulls nor transition brackets authorize trims.
nonisolated struct VideoEventAnalysis: Codable, Sendable, Equatable {
    static let version = 1
    struct Observation: Codable, Sendable, Equatable {
        let pts: Double
        let sampleIndex: Int
        let text: String
        let source: String
    }
    struct Event: Codable, Sendable, Equatable {
        let id: String
        let description: String
        let kind: String
        let observedPTS: [Double]
        let evidenceIndices: [Int]
        /// Closed hull of discrete observations, NOT continuously verified occupancy.
        let supportStart: Double
        let supportEnd: Double
        let uncertainty: [String]
    }
    struct Transition: Codable, Sendable, Equatable {
        let from: String
        let to: String
        let lastPreviousPTS: Double
        let firstNextPTS: Double
        let boundary: String
    }
    let schemaVersion: Int
    let mediaID: UUID
    let observations: [Observation]
    let events: [Event]
    let transitions: [Transition]
    let unassignedObservationIndices: [Int]
    let uncertainty: [String]
}
