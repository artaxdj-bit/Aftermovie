import Foundation

nonisolated struct MediaSubjectAnalysis: Codable, Sendable {
    enum Selection: String, Codable, Sendable { case single, group }

    struct Rect: Codable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct Subject: Codable, Sendable {
        struct Member: Sendable {
            let detectionIndex: Int?
            let personIndex: Int?
            let foregroundIndex: Int?
        }

        // Selection and member associations are consumed before persistence.
        var selection: Selection? = nil
        let boundingBox: Rect
        let labels: [String]
        var members: [Member] = []

        private enum CodingKeys: String, CodingKey { case boundingBox, labels }
    }

    struct Visibility: Codable, Sendable {
        enum Level: String, Codable, Sendable { case clear, partial, severe, unknown }

        let level: Level
    }

    struct Sample: Codable, Sendable {
        let sampleIndex: Int
        let timeOffset: TimeInterval?
        let mainSubject: Subject?
        let visibility: Visibility
    }

    let samples: [Sample]
}
