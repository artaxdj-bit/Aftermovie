import Foundation

/// A frozen reference to an analyzed source, without a filesystem path.
nonisolated struct MontageSourceDependency: Codable, Equatable, Sendable {
    let mediaID: UUID
    let fingerprint: String
    var contentDigest: String? = nil
}

/// Identifies the configuration that produced a plan. The digest is supplied by its producer.
nonisolated struct MontageConfigDependency: Codable, Equatable, Sendable {
    let name: String
    let version: String
    let digest: String
}

/// Frozen music choice and the exact analysis payload used for rhythmic planning.
nonisolated struct MontageMusicDependency: Codable, Equatable, Sendable {
    let selection: MusicSelection
    let sourceRevision: MusicAnalysis.SourceRevision
    let analysisSHA256: String?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.matches(rhs) }

    func matches(_ other: Self?) -> Bool {
        guard let other else { return false }
        return selection.sourcePath == other.selection.sourcePath &&
            selection.offset == other.selection.offset && selection.trimStart == other.selection.trimStart &&
            selection.trimEnd == other.selection.trimEnd && selection.gain == other.selection.gain &&
            sourceRevision == other.sourceRevision && analysisSHA256 == other.analysisSHA256
    }
}

nonisolated struct MontageRevisionManifest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    let schemaVersion: Int
    let revisionID: UUID
    var parentRevisionID: UUID? = nil
    let createdAt: Date
    let sourceDependencies: [MontageSourceDependency]
    let configDependencies: [MontageConfigDependency]
    var musicDependencyCaptured: Bool? = nil
    var musicDependency: MontageMusicDependency? = nil
    let intentSHA256: String
    let planSHA256: String
}
