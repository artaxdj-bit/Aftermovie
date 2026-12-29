import AVFoundation
import Foundation
import ImageIO

/// Representative source evidence plus the complete native Trim clock.
nonisolated enum PreparedMediaAnalysis {
    // Source measurements and per-native-frame checkpoints remain compatible.
    // Sampling changes which checkpoints are in the manifest, not their identity.
    static let revision = "prepared-media-2-source-vision"
    enum Progress: Sendable {
        case events(UUID)
        case eventsComplete(UUID)
        case frames(UUID, completed: Int, total: Int)
        case complete(UUID)
    }
    struct SourceMeasurement: Codable, Sendable {
        let image: String
        let sha256: String
        let sourcePTS: MontageEvidence.VideoTrimEvidence.Frame?
        let sourceFingerprint: String
        let regions: [MontageEvidence.Region]
        let sourceRegions: [MontageEvidence.Region]?
        let horizonAngle: Double?
    }
    struct Frame: Codable, Sendable {
        let pts: MontageEvidence.VideoTrimEvidence.Frame?
        let measurement: SourceMeasurement
        let feature: Data?
        // Selective card detections can seed VIDEO geometry, but exact boundaries
        // require full-resolution detections. Old detailed checkpoints are complete.
        var requiresBoundaryDetections: Bool? = nil
    }
    struct Record: Codable, Sendable {
        let dependency: String
        let events: VideoEventAnalysis?
        let trim: MontageEvidence.VideoTrimEvidence?
        let frames: [Frame]
        let sourceDigest: String
    }
    static func rasterData(_ data: Data, name: String) throws -> Data {
        if name.hasSuffix(".lzfse") { return try (data as NSData).decompressed(using: .lzfse) as Data }
        return data
    }
    static func directory(_ library: DirectorLibrarySnapshot, _ id: UUID) -> URL { directory(root: library.root, id) }
    static func directory(root: URL, _ id: UUID) -> URL {
        root.appendingPathComponent("cache/prepared-media/" + id.uuidString.lowercased())
    }
    static func frameKey(_ pts: MontageEvidence.VideoTrimEvidence.Frame?) -> String {
        pts.map { "\($0.value)/\($0.timescale)" } ?? "photo"
    }
    static func dependency(_ library: DirectorLibrarySnapshot, _ media: DirectorMediaRepresentation.Media, legacy: Bool = false) throws -> String {
        let storage = try ProjectStorage(opening: library.root, recoverDerivedState: false)
        guard let entry = storage.index.media.first(where: { $0.mediaId == media.card.id }), let fingerprint = entry.fingerprint else {
            throw MontageEngineError.invalid("Missing prepared source identity")
        }
        var access = entry.sourceAccess
        let lease = try SourceAccess.acquire(&access, lastKnownPath: entry.sourcePath)
        defer { withExtendedLifetime(lease) {} }
        guard try ProjectStorage.fingerprint(for: lease.url) == fingerprint else {
            throw MontageEngineError.analysisNeeded("MEDIA_ANALYSIS_REQUIRED: source changed")
        }
        let fullDigest = try SimilarityService.fullDigest(lease.url)
        guard entry.analysisDigest == fullDigest else {
            throw MontageEngineError.analysisNeeded("MEDIA_ANALYSIS_REQUIRED: source content differs from base analysis")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        var bytes = Data([revision, fingerprint, fullDigest, VideoEventDetector.revision, VideoEventService.samplingRevision,
            FastVLMRuntime.revision, FastVLMRuntime.prompt, String(FastVLMContentPolicy.version), MontageVideoTrimPolicy.revision]
            .joined(separator: "|").utf8)
        if legacy { bytes += try encoder.encode(media.card) }
        else {
            bytes += try encoder.encode(media.card.id)
            bytes += try encoder.encode(media.card.kind)
            bytes += try encoder.encode(try VideoEventService.captionDependency(media.card))
            bytes += try encoder.encode(media.card.compositionAnalysis)
            bytes += try encoder.encode(media.card.inspector?.appearances.compactMap(\.actualTime))
        }
        if let temporal = media.temporal { bytes += try encoder.encode(temporal) }
        if legacy {
            if let segments = media.segments { bytes += try encoder.encode(segments) }
        } else { bytes += try encoder.encode(media.segments?.badSpans) }
        return VideoEventService.digest(bytes)
    }
    static func read(_ library: DirectorLibrarySnapshot, _ media: DirectorMediaRepresentation.Media) throws -> Record {
        let path = directory(library, media.card.id).appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: path), let record = try? JSONDecoder().decode(Record.self, from: data),
              !record.frames.isEmpty else {
            throw missing(media.card.fileName)
        }
        let current = try dependency(library, media)
        guard try record.dependency == current || record.dependency == dependency(library, media, legacy: true) else {
            throw missing(media.card.fileName)
        }
        let native = record.trim?.frames ?? []
        let positions = Dictionary(native.enumerated().map { (frameKey($0.element), $0.offset) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        var previous = -1
        for frame in record.frames {
            let key = frameKey(frame.pts)
            let index = media.card.kind == .image ? 0 : positions[key]
            guard let index, seen.insert(key).inserted, index > previous,
                  frame.measurement.sourceFingerprint == record.dependency,
                  frame.measurement.sourcePTS == frame.pts,
                  frame.measurement.image.hasPrefix("source-\(index)."),
                  !frame.measurement.image.contains("/"),
                  ["png", "tiff", "lzfse"].contains(URL(fileURLWithPath: frame.measurement.image).pathExtension) else {
                throw missing(media.card.fileName)
            }
            previous = index
        }
        if media.card.kind == .image {
            guard record.frames.count == 1, record.frames[0].pts == nil else { throw missing(media.card.fileName) }
        } else {
            guard record.events?.mediaID == media.card.id, !native.isEmpty,
                  native.allSatisfy({ $0.timescale > 0 && $0.pts.isFinite && $0.pts >= 0 && $0.pts < (media.card.duration ?? 0) }),
                  zip(native, native.dropFirst()).allSatisfy({ $0.pts < $1.pts }) else { throw missing(media.card.fileName) }
        }
        if record.dependency == current { return record }
        // Exact legacy dependency was validated above. Rebind the same immutable
        // raster/evidence to the narrower key without decode or model inference.
        let frames = record.frames.map { frame in
            let m = frame.measurement
            return Frame(pts: frame.pts, measurement: .init(image: m.image, sha256: m.sha256, sourcePTS: m.sourcePTS,
                sourceFingerprint: current, regions: m.regions, sourceRegions: m.sourceRegions, horizonAngle: m.horizonAngle),
                feature: frame.feature, requiresBoundaryDetections: frame.requiresBoundaryDetections)
        }
        return Record(dependency: current, events: record.events, trim: record.trim, frames: frames, sourceDigest: record.sourceDigest)
    }
    private static func missing(_ name: String) -> MontageEngineError {
        .analysisNeeded("MEDIA_ANALYSIS_REQUIRED: missing/stale prepared evidence for \(name). Run Media Analysis.")
    }

    /// All event edges/cut brackets, plus bounded representative/visual-change support.
    /// Only the detailed images are sparse: trim.frames always retains every native PTS.
    static func representativeIndices(_ media: DirectorMediaRepresentation.Media,
                                      trim: MontageEvidence.VideoTrimEvidence, events: VideoEventAnalysis) -> [Int] {
        let native = trim.frames
        guard !native.isEmpty else { return [] }
        var times = [native[0].pts, native[native.count - 1].pts]
        times += events.events.flatMap { [$0.supportStart, $0.supportEnd] }
        times += events.transitions.flatMap { [$0.lastPreviousPTS, $0.firstNextPTS] }
        times += (media.temporal?.boundaries ?? []).flatMap { [$0.precedingPts, $0.pts] }
        times += (media.segments?.badSpans ?? []).flatMap { [$0.startPts, $0.endPts] }
        let observed = (media.card.inspector?.appearances ?? []).compactMap(\.actualTime).sorted()
        if observed.isEmpty {
            for i in 0..<8 { times.append(native[0].pts + (native.last!.pts - native[0].pts) * Double(i) / 7) }
        } else {
            for i in 0..<min(8, observed.count) {
                let position = observed.count <= 8 ? i : Int((Double(i) * Double(observed.count - 1) / 7).rounded())
                times.append(observed[position])
            }
        }
        var changes: [Double] = []
        for change in (media.temporal?.observedChanges ?? []).filter({ $0.difference >= 0.08 }).sorted(by: { $0.difference > $1.difference }) {
            if changes.count == 4 { break }
            if !changes.contains(where: { abs($0 - change.pts) < 0.25 }) { changes.append(change.pts) }
        }
        times += changes
        return Array(Set(times.filter(\.isFinite).map { time in
            var low = 0, high = native.count
            while low < high {
                let mid = (low + high) / 2
                if native[mid].pts <= time + 1e-9 { low = mid + 1 } else { high = mid }
            }
            return max(0, low - 1)
        })).sorted()
    }
    /// Prepares every source. One that cannot be prepared does not stop the others: it is returned with its reason.
    @concurrent @discardableResult
    static func prepare(library: DirectorLibrarySnapshot, progress: (@Sendable (Progress) async -> Void)? = nil) async throws -> [UUID: String] {
        if SimilarityService.operation == nil {
            return try await SimilarityService.$operation.withValue(.init()) {
                try await prepare(library: library, progress: progress)
            }
        }
        let started = GeneratePerformance.start()
        defer { GeneratePerformance.end("Media Analysis preparation", started) }
        /// The reason of one source; what concerns all of them (cancellation, captions that cannot start, a full disk) stops the preparation.
        func reason(_ error: any Error) throws -> String {
            try Task.checkCancellation()
            if error is CancellationError || error is FastVLMRuntime.NotLoaded || (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw error }
            return error.localizedDescription
        }
        var failed: [UUID: String] = [:], events: [UUID: VideoEventAnalysis] = [:], projections: [String: VideoGMIProjection.Result] = [:]
        for item in library.representation.media where item.card.kind == .video {
            try Task.checkCancellation()
            await progress?(.events(item.card.id))
            if let cached = try? read(library, item) { events[item.card.id] = cached.events }
            else {
                do {
                    events[item.card.id] = try await VideoEventService.analyze(library: library, media: item, alias: item.card.fileName,
                        cacheDirectory: library.root.appendingPathComponent("cache/video-events"))
                } catch { failed[item.card.id] = try reason(error) }
            }
            await progress?(.eventsComplete(item.card.id))
        }
        let readable = library.excluding(Set(failed.keys)), aliases = DirectorPromptIndex(library: readable)
        for item in readable.representation.media where item.card.kind == .video {
            let alias = aliases.uuidToLocal[item.card.id.uuidString]!
            projections[alias] = VideoGMIProjection.project(card: item.card, analysis: events[item.card.id]!, id: alias)
        }
        GeneratePerformance.end("Media Analysis preparation: VIDEO Events", started)
        let sourcesStarted = GeneratePerformance.start()
        defer { GeneratePerformance.end("Media Analysis preparation: sources", sourcesStarted) }
        let evidence = try MontageEvidence.build(library: readable, events: events, projections: projections)
        let frozenEvents = events
        try await withThrowingTaskGroup(of: (UUID, (any Error)?).self) { group in
            var pending = readable.representation.media.makeIterator()
            func enqueue(_ item: DirectorMediaRepresentation.Media) {
                group.addTask {
                    do { try await prepareSource(item, library: library, evidence: evidence, events: frozenEvents, progress: progress) }
                    catch { return (item.card.id, error) }
                    return (item.card.id, nil)
                }
            }
            // Six sources at once: each frame's lossless raster (LZFSE) is single-threaded CPU work.
            for _ in 0..<6 { if let item = pending.next() { enqueue(item) } }
            while let (id, error) = try await group.next() {
                if let error { failed[id] = try reason(error) }
                await progress?(.complete(id))
                if let item = pending.next() { enqueue(item) }
            }
        }
        try library.validateCurrent(storage: ProjectStorage(opening: library.root, recoverDerivedState: false))
        return failed
    }
    private static func prepareSource(_ item: DirectorMediaRepresentation.Media, library: DirectorLibrarySnapshot,
                                      evidence: MontageEvidence, events: [UUID: VideoEventAnalysis],
                                      progress: (@Sendable (Progress) async -> Void)?) async throws {
        let measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("Media Analysis preparation: source", measured, detail: item.card.fileName) }
        let storage = try ProjectStorage(opening: library.root, recoverDerivedState: false)
        guard let entry = storage.index.media.first(where: { $0.mediaId == item.card.id }),
              let sourceEvidence = evidence.media.first(where: { $0.canonicalID == item.card.id }) else {
            throw MontageEngineError.invalid("Missing analysis source")
        }
        var access = entry.sourceAccess
        let lease = try SourceAccess.acquire(&access, lastKnownPath: entry.sourcePath)
        defer { withExtendedLifetime(lease) {} }
        let cached = try? read(library, item)
        let key = try cached?.dependency ?? dependency(library, item)
        let dir = directory(library, item.card.id)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let trim: MontageEvidence.VideoTrimEvidence?
        if let cached { trim = cached.trim }
        else if item.card.kind == .video {
            let trimURL = library.root.appendingPathComponent("cache/montage-engine/" + item.card.id.uuidString + "-trim.json")
            let prior = (try? Data(contentsOf: trimURL)).flatMap { try? JSONDecoder().decode(MontageEvidence.VideoTrimEvidence.self, from: $0) }
            trim = try await MontageVideoTrimAnalyzer.refine(media: sourceEvidence, source: lease.url, card: item.card,
                cached: prior, savedTemporal: item.temporal)
            try FileManager.default.createDirectory(at: trimURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(trim).write(to: trimURL, options: .atomic)
        } else { trim = nil }
        let indices: [Int]
        if let trim, let events = events[item.card.id] { indices = representativeIndices(item, trim: trim, events: events) }
        else { indices = [0] }
        let cachedFrames = Dictionary(uniqueKeysWithValues: (cached?.frames ?? []).map { (frameKey($0.pts), $0) })
        let generator = item.card.kind == .video ? SourceFrameGenerator(url: lease.url) : nil
        await progress?(.frames(item.card.id, completed: 0, total: indices.count))
        var frames: [Frame] = []
        for (number, index) in indices.enumerated() {
            try Task.checkCancellation()
            let pts = trim.map { $0.frames[index] }
            let loaded = try await MontageBoundaryAnalyzer.prepareSourceFrame(source: lease.url, pts: pts, nativeIndex: index,
                dependency: key, directory: dir, saved: cachedFrames[frameKey(pts)], generator: generator,
                representativeCard: item.card.kind == .video ? item.card : nil, boundaryRequired: false)
            frames.append(loaded.frame)
            await progress?(.frames(item.card.id, completed: number + 1, total: indices.count))
        }
        guard try ProjectStorage.fingerprint(for: lease.url) == entry.fingerprint,
              try dependency(library, item) == key else { throw MontageEngineError.invalid("Source changed during preparation") }
        let record = Record(dependency: key, events: events[item.card.id], trim: trim, frames: frames,
                            sourceDigest: entry.analysisDigest)
        let manifest = dir.appendingPathComponent("manifest.json")
        let data = try encoder.encode(record)
        // Do not rewrite a valid sparse manifest on repeated Media Analysis.
        if (try? Data(contentsOf: manifest)) != data { try data.write(to: manifest, options: .atomic) }
    }
}
