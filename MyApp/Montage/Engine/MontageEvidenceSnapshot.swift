import Foundation
import CryptoKit

nonisolated extension MontageEvidence {
    /// Uses the frozen library and exactly the event projections supplied to Gemma.
    /// No inference, decoding of media, GMI mutation or new source alias numbering.
    static func build(library: DirectorLibrarySnapshot, events: [UUID: VideoEventAnalysis], projections: [String: VideoGMIProjection.Result]) throws -> Self {
        let aliases = DirectorPromptIndex(library: library)
        var media: [Media] = []
        for canonical in library.addresses.keys.sorted() {
            guard let address = library.addresses[canonical], let alias = aliases.mediaToLocal[canonical],
                  let item = library.representation.media.first(where: { $0.card.id == address.mediaID }) else {
                throw MontageEngineError.invalid("Incomplete frozen library")
            }
            let card = item.card
            let timing = TimingSolver.Media(card: card)
            let projection = projections[alias]
            let analysis = events[card.id]
            if card.kind == .video {
                guard let analysis, let projection, analysis.mediaID == card.id,
                      projection.eventBindings.count == analysis.events.count,
                      Set(projection.eventBindings.map(\.internalID)) == Set(analysis.events.map(\.id)),
                      Set(projection.eventBindings.map(\.localID)).count == projection.eventBindings.count else {
                    throw MontageEngineError.invalid("Missing/inconsistent saved Event binding for \(alias)")
                }
            }
            var samples: [Sample] = (card.inspector?.appearances ?? []).map { appearance in
                .init(pts: appearance.actualTime, brightness: appearance.metrics.brightness, warmth: appearance.metrics.warmth)
            }
            for subject in card.subjectAnalysis?.samples ?? [] {
                guard let box = subject.mainSubject?.boundingBox, subject.visibility.level == .clear else { continue }
                // Existing source geometry uses Vision bottom-left coordinates; normalize to top-left.
                let point = Point(x: box.x+box.width/2, y: 1-box.y-box.height/2)
                samples.append(.init(pts: subject.timeOffset, subject: point,
                                     subjectMargin: min(box.x, 1-box.x-box.width, box.y, 1-box.y-box.height)))
            }
            for quality in item.segments?.qualityObservations ?? [] {
                samples.append(.init(pts: quality.actualTime, quality: quality.technicalUsability))
            }
            media.append(.init(alias: alias, canonicalID: card.id, kind: timing.type, duration: timing.sourceDuration,
                               allowed: address.availableTicks.map { .init(start: Double($0[0])/30, end: Double($0[1])/30) },
                               events: analysis, eventBindings: Dictionary(uniqueKeysWithValues: (projection?.eventBindings ?? []).map { ($0.localID,$0.internalID) }),
                               implicitEventID: projection?.implicitEventID, content: timing.content, shotScale: timing.shotScale,
                               complexity: timing.complexity, samples: samples, geometry: .init(card: card)))
        }
        // Include frozen event evidence and projection bytes, not just the media revision.
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(media)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x",$0) }.joined()
        return .init(snapshotID: library.revision + ":" + hash, media: media)
    }
}
