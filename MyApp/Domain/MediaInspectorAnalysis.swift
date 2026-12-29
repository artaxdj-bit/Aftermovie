import Foundation

/// Versioned saved evidence consumed by GMI and the Swift montage policies.
/// Confidence is absent for uncalibrated CLIP similarities and heuristic measurements.
nonisolated struct MediaInspectorAnalysis: Codable, Sendable {
    static let currentSchemaVersion = 7
    enum State: String, Codable, Sendable { case accepted, unknown }
    struct Range: Codable, Sendable {
        let start: Double
        let end: Double
    }
    struct Fact: Codable, Sendable {
        let domain: String
        let value: String
        let state: State
        let sources: [String]
        let sampleIndices: [Int]
        let range: Range?
        let conflicts: [String]
    }
    struct Appearance: Codable, Sendable {
        let sampleIndex: Int
        let actualTime: Double?
        let metrics: MediaVisualMetrics
    }
    let schemaVersion: Int
    let appearances: [Appearance]
    let facts: [Fact]
    static func mediaID(_ id: UUID) -> String { "m" + String(id.uuidString.lowercased().replacingOccurrences(of: "-", with: "").prefix(16)) }

    /// Only unanimous accepted observations may become an extent-wide fact.
    func value(_ domain: String) -> String? {
        let local = facts.filter { $0.domain == domain }
        guard !local.isEmpty, local.allSatisfy({ $0.state == .accepted }),
              Set(local.map(\.value)).count == 1,
              Set(local.flatMap(\.sampleIndices)) == Set(facts.flatMap(\.sampleIndices)) else { return nil }
        return local.first?.value
    }
}
