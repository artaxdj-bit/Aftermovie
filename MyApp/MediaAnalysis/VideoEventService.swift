import AVFoundation
import CryptoKit
import Foundation

/// Source event analysis saved for the production VIDEO GMI.
nonisolated enum VideoEventService {
    static let samplingRevision = "actual-pts-uniform-1s-max64-v1"
    /// Contrast (deviation of luminance, 0…1) of a picture with nothing in it.
    static let evenContrast = 0.05
    struct Cache: Codable, Sendable {
        let key: String
        let observations: [VideoEventAnalysis.Observation]
    }
    static func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    static func captionDependency(_ card: MediaCard) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        // These are the only saved inputs used for captions/content rejection and
        // dominant-object focus. Location, inspector and camera facts are irrelevant.
        var bytes = try encoder.encode(card.captionAnalysis)
        bytes += try encoder.encode(card.peopleAnalysis)
        bytes += try encoder.encode(card.objectAnalysis)
        bytes += try encoder.encode(card.duration)
        return digest(bytes)
    }
    static func analyze(library: DirectorLibrarySnapshot, media: DirectorMediaRepresentation.Media, alias id: String, cacheDirectory: URL) async throws -> VideoEventAnalysis {
        try MediaAnalysisExecution.requireSourceAnalysis("VIDEO Event analysis")
        let measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("VIDEO Event analysis",measured,detail:id) }
        let storage = try ProjectStorage(opening: library.root, recoverDerivedState: false)
        let card = media.card
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
            guard let entry = storage.index.media.first(where: { $0.mediaId == card.id }),
                  let fingerprint = entry.fingerprint, let duration = card.duration, duration.isFinite, duration > 0 else {
                throw DirectorFailure.format("Missing video dependency")
            }
            var reference = entry.sourceAccess
            let lease = try SourceAccess.acquire(&reference, lastKnownPath: entry.sourcePath)
            defer { withExtendedLifetime(lease) {} }
            guard try ProjectStorage.fingerprint(for: lease.url) == fingerprint else { throw DirectorFailure.format("Stale source") }
            let cardBytes = try Data(contentsOf: storage.payloadURL(entry.card))
            let fullDigest = try SimilarityService.fullDigest(lease.url)
            let legacyKey = digest(Data([fingerprint, fullDigest, digest(cardBytes), samplingRevision, FastVLMRuntime.revision,
                                   FastVLMRuntime.prompt, String(FastVLMContentPolicy.version),
                ].joined(separator: "|").utf8))
            let key = digest(Data([fingerprint, fullDigest, try captionDependency(card), samplingRevision,
                FastVLMRuntime.revision, FastVLMRuntime.prompt, String(FastVLMContentPolicy.version)].joined(separator: "|").utf8))
            let cacheURL = cacheDirectory.appendingPathComponent("\(card.id.uuidString.lowercased()).json")
            let cached = (try? Data(contentsOf: cacheURL)).flatMap { try? decoder.decode(Cache.self, from: $0) }
            var observations: [VideoEventAnalysis.Observation] = []
            let reused = cached?.key == key || cached?.key == legacyKey
            if reused {
                observations = cached!.observations
                if cached?.key != key { try encoder.encode(Cache(key: key, observations: observations)).write(to: cacheURL, options: .atomic) }
            }
            else {
                observations = (card.captionAnalysis?.usable == true ? card.captionAnalysis?.samples ?? [] : []).compactMap { s in
                    guard let pts = s.actualTime, pts.isFinite, pts >= 0, pts <= duration, !s.text.isEmpty else { return nil }
                    return .init(pts: pts, sampleIndex: s.sampleIndex, text: s.text, source: "savedFastVLM:" + (card.captionAnalysis?.modelRevision ?? "unknown"))
                }
                guard FastVLMRuntime.available else { throw FastVLMRuntime.NotLoaded(reason: "its files are not there") }
                let generator = SourceFrameGenerator(url: lease.url)
                let count = Int(min(64, max(2, ceil(duration))))
                for i in 0..<count {
                    try Task.checkCancellation()
                    let requested = Double(i) * max(0, duration-0.1)/Double(count-1)
                    if observations.contains(where: { abs($0.pts-requested) < 0.20 }) { continue }
                    // The file may last longer than its picture (a tail of sound, a torn end): no frame, nothing to describe.
                    guard let frame = try? await generator.image(at: CMTime(seconds: requested, preferredTimescale: 600000)) else {
                        try Task.checkCancellation(); continue
                    }
                    let pts = frame.actualTime.seconds
                    guard pts.isFinite, pts >= 0, pts <= duration else { throw DirectorFailure.format("Invalid decoded source PTS") }
                    if observations.contains(where: { abs($0.pts-pts) < 0.02 }) { continue }
                    // Negative sample IDs cannot accidentally join persisted positive sample IDs.
                    let sample = PreparedMediaSample(sourceImage: frame.image, sampleIndex: -i-1, timeOffset: pts
                )
                    let raw = try await FastVLMRuntime.shared.caption(sample)
                    let evaluated = FastVLMContentPolicy.evaluate(raw, card: card)
                    observations.append(.init(pts: pts, sampleIndex: raw.sampleIndex, text: evaluated.text,
                        source: "supplementalFastVLM:" + FastVLMRuntime.revision))
                }
                guard try ProjectStorage.fingerprint(for: lease.url) == fingerprint else { throw DirectorFailure.format("Source changed during analysis") }
                try encoder.encode(Cache(key: key, observations: observations)).write(to: cacheURL, options: .atomic)
            }
            // A bounded second pass targets isolated incompatible positive states. It
            // never treats an RGB cut, a changed adjective or missing subject as an event.
            let refineKey = digest(Data((key + "|isolated-positive-state-refinement-v1").utf8))
            let refineURL = cacheDirectory.appendingPathComponent("\(card.id.uuidString.lowercased()).refinement.json")
            let refinement = (try? Data(contentsOf: refineURL)).flatMap { try? decoder.decode(Cache.self, from: $0) }
            if refinement?.key == refineKey || refinement?.key == digest(Data((legacyKey + "|isolated-positive-state-refinement-v1").utf8)) {
                observations += refinement!.observations
                if refinement?.key != refineKey { try encoder.encode(Cache(key: refineKey, observations: refinement!.observations)).write(to: refineURL, options: .atomic) }
            }
            else {
                let sorted = observations.sorted { $0.pts < $1.pts }
                var targets: [Double] = []
                for i in sorted.indices {
                    guard let m = VideoEventDetector.meaning(sorted[i].text), !m.action.isEmpty, m.action != "upright" else { continue }
                    let neighbours = sorted.indices.filter { $0 != i && abs(sorted[$0].pts-sorted[i].pts) <= 1.1 }
                    let repeated = neighbours.contains { j in
                        VideoEventDetector.meaning(sorted[j].text).map { VideoEventDetector.supports(m,$0) } ?? false
                    }
                    let contradiction = neighbours.contains { j in
                        VideoEventDetector.meaning(sorted[j].text).map { VideoEventDetector.incompatible(m,$0) } ?? false
                    }
                    if !repeated && contradiction {
                        for delta in [-0.5, -0.25, 0.25, 0.5] {
                            let t = sorted[i].pts+delta
                            if t >= 0 && t < duration-0.05 && !observations.contains(where: { abs($0.pts-t) < 0.12 }) && !targets.contains(where: { abs($0-t) < 0.12 }) { targets.append(t) }
                        }
                    }
                    if targets.count >= 16 { break }
                }
                var extra: [VideoEventAnalysis.Observation] = []
                let generator = SourceFrameGenerator(url: lease.url)
                for (i,t) in targets.prefix(16).sorted().enumerated() {
                    try Task.checkCancellation()
                    guard let frame = try? await generator.image(at: CMTime(seconds: t,preferredTimescale: 600000)) else {
                        try Task.checkCancellation(); continue
                    }
                    let pts = frame.actualTime.seconds
                    guard pts.isFinite, pts >= 0, pts <= duration else { throw DirectorFailure.format("Invalid refinement PTS") }
                    // Several requested offsets may decode to the same native frame.
                    if (observations + extra).contains(where: { abs($0.pts - pts) < 1e-8 }) { continue }
                    let raw = try await FastVLMRuntime.shared.caption(PreparedMediaSample(sourceImage: frame.image,sampleIndex: -1000-i,timeOffset: pts
                    ))
                    let evaluated = FastVLMContentPolicy.evaluate(raw,card: card)
                    extra.append(.init(pts: pts,sampleIndex: raw.sampleIndex,text: evaluated.text,
                        source: "refinementFastVLM:" + FastVLMRuntime.revision))
                }
                guard try ProjectStorage.fingerprint(for: lease.url) == fingerprint else { throw DirectorFailure.format("Source changed during refinement") }
                try encoder.encode(Cache(key: refineKey,observations: extra)).write(to: refineURL,options: .atomic)
                observations += extra
            }
            // An even picture (a pocket, a lens cap, a wall) shows nothing: its caption is made up.
            // The measured pictures before and after it tell.
            let pictures = (card.inspector?.appearances ?? []).compactMap { a in a.actualTime.map { (pts: $0, even: a.metrics.contrast < evenContrast) } }.sorted { $0.pts < $1.pts }
            observations.removeAll { o in
                let around = [pictures.last { $0.pts <= o.pts }, pictures.first { $0.pts >= o.pts }].compactMap { $0 }
                return !around.isEmpty && around.allSatisfy(\.even)
            }
            let dominantBoatFrames = (card.objectAnalysis?.samples ?? []).filter { sample in
                sample.detections.contains { $0.classLabel == "boat" && $0.confidence >= 0.85 && $0.boundingBox.width*$0.boundingBox.height >= 0.15 }
            }.count
            let positivePerson = (card.peopleAnalysis?.samples ?? []).contains { !$0.people.isEmpty } ||
                (card.objectAnalysis?.samples ?? []).contains { $0.detections.contains { $0.classLabel == "person" && $0.confidence >= 0.6 } }
            let focus: String? = dominantBoatFrames >= 2 && !positivePerson ? "boat" : nil
            let analysis = VideoEventDetector.detect(mediaID: card.id, observations: observations, duration: duration, primaryObject: focus)
        return analysis
    }
}
