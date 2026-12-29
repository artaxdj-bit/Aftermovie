import AVFoundation
import CryptoKit
import Foundation

/// Native Trim evidence preparation used by production Generate.
nonisolated enum MontageVideoTrimAnalyzer {
    /// The caller supplies the frozen card and source lease; no event detection or GMI writes.
    static func refine(media: MontageEvidence.Media, source: URL, card: MediaCard,
                       cached: MontageEvidence.VideoTrimEvidence? = nil, savedTemporal: VideoTemporalAnalysis? = nil) async throws -> MontageEvidence.VideoTrimEvidence {
        try MediaAnalysisExecution.requireSourceAnalysis("native Trim preparation")
        let measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("VIDEO Trim",measured,detail:media.alias) }
        guard card.id == media.canonicalID, let analysis = media.events, let duration = media.duration else {
            throw MontageEngineError.invalid("Trim analyzer source/card mismatch")
        }
        let fingerprint = try ProjectStorage.fingerprint(for: source)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let semanticHash = SHA256.hash(data: try encoder.encode(analysis)).map { String(format: "%02x",$0) }.joined()
        let fullDigest = try SimilarityService.fullDigest(source)
        // Event observations fix semantics. Native measurements depend on temporal
        // evidence, not unrelated display/GMI fields in the source card.
        let temporalHash = VideoEventService.digest(try encoder.encode(savedTemporal))
        let dependency = [fingerprint, fullDigest, semanticHash, temporalHash, MontageVideoTrimPolicy.revision].joined(separator: ":")
        let legacy = [fingerprint, fullDigest, VideoEventService.digest(try encoder.encode(card)), semanticHash,
                      FastVLMRuntime.revision, MontageVideoTrimPolicy.revision].joined(separator: ":")
        let matching = cached.map { $0.sourceFingerprint == dependency || $0.sourceFingerprint == legacy } ?? false
        if let cached, matching, cached.revision == MontageVideoTrimPolicy.revision,
           !cached.frames.isEmpty,
           cached.frames.allSatisfy({ $0.timescale > 0 && $0.pts.isFinite && $0.pts >= 0 && $0.pts < duration }),
           zip(cached.frames,cached.frames.dropFirst()).allSatisfy({ $0.pts < $1.pts }) {
            guard try ProjectStorage.fingerprint(for:source) == fingerprint else { throw MontageEngineError.invalid("VIDEO source changed during Trim cache read") }
            return .init(revision: cached.revision, sourceFingerprint: dependency, frames: cached.frames,
                         covered: cached.covered, uncertain: cached.uncertain, cuts: cached.cuts,
                         changes: cached.changes, observations: cached.observations)
        }
        let asset = AVURLAsset(url: source)
        var frames: [MontageEvidence.VideoTrimEvidence.Frame] = []
        let temporal: VideoTemporalAnalysis
        if let savedTemporal, savedTemporal.state == .complete,
           savedTemporal.sourceRevision.contentDigest == fullDigest,
           let times = savedTemporal.nativePresentationTimes, !times.isEmpty {
            temporal = savedTemporal
            frames = times.map { .init(value:$0.value,timescale:$0.timescale) }
        } else {
            guard let track = try await asset.loadTracks(withMediaType:.video).first else { throw MontageEngineError.invalid("No VIDEO track") }
            temporal = try await VideoTemporalAnalyzer().analyze(asset:asset,track:track,source:source,duration:duration,onPresentationTime: { pts in
                guard pts.isNumeric, pts.seconds < duration else { return }
                guard frames.last.map({ $0.pts < pts.seconds }) ?? true else { throw MontageEngineError.invalid("Nonmonotonic native VIDEO PTS") }
                frames.append(.init(value:pts.value,timescale:pts.timescale))
            })
        }
        // Native PTS and temporal measurements now share the same complete decode.
        guard temporal.state == .complete else { throw MontageEngineError.invalid("Incomplete native decode") }
        let observations: [VideoEventAnalysis.Observation] = []
        func result() -> MontageEvidence.VideoTrimEvidence {
            .init(revision: MontageVideoTrimPolicy.revision, sourceFingerprint: dependency, frames: frames,
                covered: temporal.covered.map { .init(start: $0.startPts,end: $0.endPts) },
                uncertain: temporal.uncertain.map { .init(start: $0.startPts,end: $0.endPts) },
                cuts: temporal.boundaries.map { .init(start: $0.precedingPts,end: $0.pts) },
                changes: (temporal.observedChanges ?? []).map { .init(precedingPTS: $0.precedingPts,pts: $0.pts,difference: $0.difference) },
                observations: observations.sorted { $0.pts == $1.pts ? $0.text < $1.text : $0.pts < $1.pts })
        }
        // Do not densify the library. The existing Trim policy admits only
        // confirmed semantic runs, splits unknown/conflicting evidence and fails
        // explicitly when a requested scene cannot fit. Generate's caption budget
        // is zero: it reuses saved evidence and never starts a mass caption pass.
        guard try ProjectStorage.fingerprint(for:source) == fingerprint else { throw MontageEngineError.invalid("VIDEO source changed during Trim analysis") }
        return result()
    }

}

nonisolated extension MontageVideoTrimAnalyzer {
    /// Captions describe native frames, independently of Event grouping or Trim budgets.
    /// Reuse only the identical source bytes, full PTS clock, temporal coverage and model.
    /// Event IDs/ranges are never imported; current semantic policy evaluates each caption.
    static func reusingConfirmedObservations(current: MontageEvidence.VideoTrimEvidence,
                                            prior: MontageEvidence.VideoTrimEvidence) throws -> MontageEvidence.VideoTrimEvidence {
        let a = current.sourceFingerprint.split(separator:":"), b = prior.sourceFingerprint.split(separator:":")
        guard a.count >= 2, b.count >= 2, a.prefix(2) == b.prefix(2),
              current.frames == prior.frames, current.covered == prior.covered,
              current.uncertain == prior.uncertain, current.cuts == prior.cuts,
              current.changes == prior.changes,
              prior.observations.allSatisfy({ o in
                  o.source.hasSuffix(FastVLMRuntime.revision) && current.frames.contains { abs($0.pts-o.pts) < 1e-9 }
              }) else { throw MontageEngineError.invalid("Supplemental VIDEO evidence does not match source, native clock, temporal evidence or model") }
        let observations = (current.observations + prior.observations.filter { o in
            !current.observations.contains { abs($0.pts-o.pts) < 1e-9 }
        }).sorted { $0.pts < $1.pts }
        return .init(revision:current.revision,sourceFingerprint:current.sourceFingerprint,frames:current.frames,
            covered:current.covered,uncertain:current.uncertain,cuts:current.cuts,changes:current.changes,observations:observations)
    }
}
