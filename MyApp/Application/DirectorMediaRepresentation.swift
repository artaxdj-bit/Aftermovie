import Foundation

/// Saved analysis frozen for production GMI and MontageEvidence.
nonisolated struct DirectorMediaRepresentation: Sendable {
    struct Media: Sendable {
        let card: MediaCard
        let analysis: MediaInspectorAnalysis
        let segments: SegmentEditingFeatures?
        var temporal: VideoTemporalAnalysis? = nil
    }
    let media: [Media]
    static func build(storage: ProjectStorage) throws -> Self {
        let media = try storage.index.media.map { entry -> Media in
            try Task.checkCancellation()
            let card = try storage.resolvedMediaCard(for:entry.mediaId)
            guard let inspector = card.inspector, inspector.schemaVersion == MediaInspectorAnalysis.currentSchemaVersion else {
                throw MontageEngineError.analysisNeeded("MEDIA_ANALYSIS_REQUIRED: missing current saved facts")
            }
            return .init(card:card,analysis:inspector,segments:try storage.savedSegmentEditingFeatures(for:entry.mediaId),
                         temporal:try storage.savedTemporalAnalysis(for:entry.mediaId))
        }
        let result = Self(media:media)
        try result.validate()
        return result
    }
    enum ValidationError: Error { case invalid(String) }
    func validate() throws {
        var ids = Set<String>()
        func add(_ id: String) throws { guard ids.insert(id).inserted else { throw ValidationError.invalid("duplicate ID: \(id)") } }
        for item in media {
            try add(MediaInspectorAnalysis.mediaID(item.card.id))
            var scoped: [String: String] = [:]
            for fact in item.analysis.facts {
                if fact.state == .accepted {
                    guard !fact.sources.isEmpty, !fact.sampleIndices.isEmpty, fact.value != "unknown" else {
                        throw ValidationError.invalid("accepted fact without evidence")
                    }
                    let key = fact.domain + ":" + fact.sampleIndices.map(String.init).joined(separator: ",")
                    if let existing = scoped[key], existing != fact.value { throw ValidationError.invalid("contradictory accepted fact") }
                    scoped[key] = fact.value
                }
                if let range = fact.range {
                    guard range.start.isFinite, range.end.isFinite, range.start >= 0, range.end >= range.start,
                          range.end <= (item.card.duration ?? 0) + 0.001 else { throw ValidationError.invalid("fact outside source timeline") }
                }
            }
        }
    }
}
