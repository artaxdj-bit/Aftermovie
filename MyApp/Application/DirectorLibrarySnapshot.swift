import CryptoKit
import Foundation

/// Immutable, read-only director input. The existing project files remain the source of truth.
nonisolated struct DirectorLibrarySnapshot: Sendable {
    static let schemaVersion = 1
    // Model context ceiling; the engine reserves output separately.
    static let contextTokenBudget = 32_768
    static func validateContextTokenCount(_ count: Int) throws {
        guard count <= contextTokenBudget else { throw Failure.contextLimit(count, contextTokenBudget) }
    }
    struct Address: Sendable {
        let mediaID: UUID
        let available: [MediaInspectorAnalysis.Range]
        let avoid: [MediaInspectorAnalysis.Range]

        /// One executable clock for transport, grammar and both validators. Observations
        /// keep their original seconds; only model-authored trims use integer 1/30s ticks.
        var availableTicks: [[Int]] {
            var spans = available
            for forbidden in avoid {
                spans = spans.flatMap { span -> [MediaInspectorAnalysis.Range] in
                    guard span.start < forbidden.end && span.end > forbidden.start else { return [span] }
                    var result: [MediaInspectorAnalysis.Range] = []
                    if span.start < forbidden.start { result.append(.init(start: span.start, end: forbidden.start)) }
                    if span.end > forbidden.end { result.append(.init(start: forbidden.end, end: span.end)) }
                    return result
                }
            }
            return spans.compactMap { span in
                let a = max(0, Int(ceil(span.start * 30))), b = min(108_000, Int(floor(span.end * 30)))
                return b > a ? [a, b] : nil
            }
        }

    }
    enum Failure: LocalizedError {
        case invalid(String), contextLimit(Int, Int)
        var errorDescription: String? {
            switch self {
            case .invalid(let reason): "Director library unavailable: \(reason). Refresh saved analysis or relink the source."
            case .contextLimit(let actual, let limit): "Director context requires \(actual) tokens; budget is \(limit). No media was omitted. The complete request must fit without truncation."
            }
        }
    }
    let projectID: UUID
    let root: URL
    let revision: String
    let representation: DirectorMediaRepresentation
    let addresses: [String: Address]

    static func build(storage: ProjectStorage) throws -> Self {
        // Reopen: callers may hold an older value of ProjectStorage.
        let current = try ProjectStorage(opening: storage.root, recoverDerivedState: false)
        guard current.manifest.projectId == storage.manifest.projectId else { throw Failure.invalid("project changed") }
        let before = try dependencyRevision(current)
        let representation = try DirectorMediaRepresentation.build(storage: current)
        var addresses: [String: Address] = [:]
        for item in representation.media {
            guard let entry = current.index.media.first(where: { $0.mediaId == item.card.id }),
                  item.card.kind == entry.mediaType, entry.fingerprint != nil else {
                throw Failure.invalid("card/source identity mismatch")
            }
            let id = MediaInspectorAnalysis.mediaID(entry.mediaId)
            guard addresses[id] == nil else { throw Failure.invalid("duplicate director ID \(id)") }
            // A declared but incompatible sidecar must not silently turn into absent evidence.
            guard entry.temporal == nil || item.temporal != nil,
                  entry.segments == nil || item.segments != nil else { throw Failure.invalid("stale sidecar for \(id)") }
            let available = item.segments?.usableRanges.map { MediaInspectorAnalysis.Range(start: $0.startPts, end: $0.endPts) } ?? []
            let avoid = item.segments?.badSpans.map { MediaInspectorAnalysis.Range(start: $0.startPts, end: $0.endPts) } ?? []
            try validateTiming(item, available: available, avoid: avoid)
            addresses[id] = .init(mediaID:entry.mediaId,available:available,avoid:avoid)
        }
        guard addresses.count == current.index.media.count else { throw Failure.invalid("incomplete library") }
        guard before == (try dependencyRevision(ProjectStorage(opening: current.root, recoverDerivedState: false))) else { throw Failure.invalid("saved data changed during snapshot") }
        return .init(projectID: current.manifest.projectId, root: current.root, revision: before,
                     representation: representation, addresses: addresses)
    }

    /// The library without these media.
    func excluding(_ ids: Set<UUID>) -> Self {
        ids.isEmpty ? self : .init(projectID: projectID, root: root, revision: revision,
            representation: .init(media: representation.media.filter { !ids.contains($0.card.id) }),
            addresses: addresses.filter { !ids.contains($0.value.mediaID) })
    }

    func validateCurrent(storage: ProjectStorage) throws {
        let current = try ProjectStorage(opening: storage.root, recoverDerivedState: false)
        guard root.standardizedFileURL == current.root.standardizedFileURL,
              projectID == current.manifest.projectId, projectID == storage.manifest.projectId,
              revision == (try Self.dependencyRevision(current)) else { throw Failure.invalid("library revision changed") }
    }

    static func validateTiming(_ item: DirectorMediaRepresentation.Media,
                               available: [MediaInspectorAnalysis.Range], avoid: [MediaInspectorAnalysis.Range]) throws {
        let duration = item.card.duration
        func point(_ value: Double) -> Bool { value.isFinite && value >= 0 && duration.map { value <= $0 + 0.001 } == true }
        func range(_ value: MediaInspectorAnalysis.Range) -> Bool { point(value.start) && point(value.end) && value.start <= value.end }
        if item.card.kind == .video {
            let temporalRanges = ((item.temporal?.covered ?? []) + (item.temporal?.uncertain ?? [])).map { MediaInspectorAnalysis.Range(start: $0.startPts, end: $0.endPts) }
            guard let duration, duration.isFinite, duration > 0,
                  temporalRanges.allSatisfy(range),
                  (item.temporal?.boundaries.flatMap { [$0.pts, $0.precedingPts] } ?? []).allSatisfy(point),
                  (available + avoid + item.analysis.facts.compactMap(\.range)).allSatisfy(range),
                  item.analysis.appearances.compactMap(\.actualTime).allSatisfy(point) else { throw Failure.invalid("invalid PTS/evidence reference") }
        }
    }

    /// Includes actual bytes, so edits with unchanged manifest timestamps invalidate the input.
    private static func dependencyRevision(_ storage: ProjectStorage) throws -> String {
        guard (1...2).contains(storage.manifest.formatVersion) else { throw Failure.invalid("unsupported project format") }
        var digest = SHA256()
        digest.update(data: Data("director:\(schemaVersion):inspector:\(MediaInspectorAnalysis.currentSchemaVersion):segments:\(SegmentEditingFeatures.schemaVersion):temporal:\(VideoTemporalAnalysis.schemaVersion)".utf8))
        var paths = ["project.json", storage.manifest.mediaIndex]
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase; decoder.dateDecodingStrategy = .iso8601
        for entry in storage.index.media.sorted(by: { $0.mediaId.uuidString < $1.mediaId.uuidString }) {
            try Task.checkCancellation()
            var reference = entry.sourceAccess
            let lease = try SourceAccess.acquire(&reference, lastKnownPath: entry.sourcePath)
            guard let fingerprint = entry.fingerprint, fingerprint == (try ProjectStorage.fingerprint(for: lease.url)) else { throw Failure.invalid("stale source \(entry.mediaId)") }
            let card = try decoder.decode(MediaCard.self, from: Data(contentsOf: storage.payloadURL(entry.card)))
            guard card.id == entry.mediaId, card.kind == entry.mediaType,
                  (card.inspector?.schemaVersion ?? 0) <= MediaInspectorAnalysis.currentSchemaVersion else { throw Failure.invalid("unsupported card identity/version") }
            paths += [entry.card] + [entry.temporal, entry.segments].compactMap { $0 }
        }
        for path in paths.sorted() {
            let url = try storage.payloadURL(path)
            digest.update(data: Data(path.utf8))
            if FileManager.default.fileExists(atPath: url.path) { digest.update(data: try Data(contentsOf: url)) }
            else { digest.update(data: Data("missing".utf8)) }
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
