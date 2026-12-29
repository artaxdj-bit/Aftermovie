import Foundation

nonisolated struct FastVLMRawSample: Sendable {
    let sampleIndex: Int
    let actualTime: Double?
    let raw: String
    let finishReason: String
}

nonisolated struct MediaCaptionAnalysis: Codable, Sendable, Equatable {
    struct Sample: Codable, Sendable, Equatable {
        let sampleIndex: Int
        let actualTime: Double?
        let text: String
    }
    let schemaVersion: Int
    let policyVersion: Int
    let modelRevision: String
    let samples: [Sample]
    var usable: Bool {
        schemaVersion == 2 && policyVersion == FastVLMContentPolicy.version
            && samples.contains { !$0.text.isEmpty }
    }
}
