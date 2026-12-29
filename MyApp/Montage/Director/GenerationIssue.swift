import Foundation

nonisolated struct GenerationIssue: Codable, Sendable, Equatable, CustomStringConvertible {
        let path: String
        let code: String
        let detail: String
        /// The photo or video it is about.
        var mediaID: UUID? = nil
        var description: String { path + ": " + code + " — " + detail }
    }
