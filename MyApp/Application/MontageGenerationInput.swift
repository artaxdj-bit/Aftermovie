import Foundation
import ImageIO

/// Freezes PHOTO GMI and VIDEO GMI V2 with the exact local Event ID bindings seen by Gemma.
nonisolated struct MontageGenerationInput: Sendable {
    let text: String
    let evidence: MontageEvidence
    static func build(library: DirectorLibrarySnapshot) async throws -> Self {
        if SimilarityService.operation == nil {
            return try await SimilarityService.$operation.withValue(.init()) { try await build(library: library) }
        }
        return try await GenerateWorkflow.asyncStage("Global Media Index / evidence preparation") {
        let measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("Global Media Index",measured) }
        let aliases = DirectorPromptIndex(library:library)
        var events: [UUID:VideoEventAnalysis] = [:], projections: [String:VideoGMIProjection.Result] = [:]
        var records: [String] = []
        var prepared: [UUID: PreparedMediaAnalysis.Record] = [:]
        for media in library.representation.media {
            try Task.checkCancellation()
            guard let alias = aliases.uuidToLocal[media.card.id.uuidString] else { throw MontageEngineError.invalid("Missing GMI alias") }
            let report = try PreparedMediaAnalysis.read(library,media)
            prepared[media.card.id] = report
            if media.card.kind == .image {
                records.append(DirectorPhotoIndexProjection.text(media,id:alias))
            } else {
                guard let analysis = report.events else { throw MontageEngineError.invalid("Missing prepared VIDEO events") }
                let projection = VideoGMIProjection.project(card:media.card,analysis:analysis,id:alias)
                events[media.card.id] = analysis
                projections[alias] = projection
                records.append(projection.text)
            }
        }
        let evidenceStart = GeneratePerformance.start()
        let base = try MontageEvidence.build(library:library,events:events,projections:projections)
        var media = base.media
        var dependencies = Data()
        let preparedEncoder = JSONEncoder(); preparedEncoder.outputFormatting = [.sortedKeys]
        for i in media.indices {
            let record = prepared[media[i].canonicalID]!
            dependencies += try preparedEncoder.encode(record)
            var trim = record.trim
            let priorURL = library.root.appendingPathComponent("cache/montage-engine/"+media[i].canonicalID.uuidString+"-trim.json")
            if let current = trim, let data = try? Data(contentsOf:priorURL),
               let prior = try? JSONDecoder().decode(MontageEvidence.VideoTrimEvidence.self,from:data), !prior.observations.isEmpty,
               let recovered = try? MontageVideoTrimAnalyzer.reusingConfirmedObservations(current:current,prior:prior) {
                trim = recovered
            }
            dependencies += try preparedEncoder.encode(trim)
            media[i].videoTrimEvidence = trim
            guard let item = library.representation.media.first(where: { $0.card.id == media[i].canonicalID }) else {
                throw MontageEngineError.invalid("Missing cinematic source card")
            }
            media[i].cinematicData = try CinematicMontageEvidence.project(card:item.card,prepared:record)
            if let geometry = media[i].geometry {
                let regions = geometry.regions + record.frames.flatMap { $0.measurement.regions }.map { r in
                    MontageEvidence.Region(kind:r.kind == "person" ? "object" : r.kind,x:r.x,y:r.y,width:r.width,height:r.height,
                        confidence:r.confidence,sampleIndex:r.sampleIndex,sourceTime:r.sourceTime,provenance:r.provenance)
                }
                media[i].geometry = .init(width:geometry.width,height:geometry.height,regions:regions,sceneHints:geometry.sceneHints)
            }
        }
        let evidence = MontageEvidence(snapshotID:base.snapshotID+":"+VideoEventService.digest(dependencies),media:media)
        GeneratePerformance.end("MontageEvidence",evidenceStart)
        try library.validateCurrent(storage:ProjectStorage(opening:library.root,recoverDerivedState:false))
        return Self(text:records.joined(separator:"\n\n"),evidence:evidence)
        }
    }

    static func plan(direction:MontageDirection, evidence:MontageEvidence, library:DirectorLibrarySnapshot) async throws -> MontagePlan {
        if SimilarityService.operation == nil {
            return try await SimilarityService.$operation.withValue(.init()) {
                try await plan(direction: direction, evidence: evidence, library: library)
            }
        }
        return try await GenerateWorkflow.asyncStage("Swift Montage Engine / evidence preparation") {
        let storage = try ProjectStorage(opening:library.root,recoverDerivedState:false)
        let media = evidence.media
        let (urls, leases) = try sources(direction, media: media, storage: storage)
        defer { withExtendedLifetime(leases) {} }
        let cache = library.root.appendingPathComponent("cache/montage-engine")
        try FileManager.default.createDirectory(at:cache,withIntermediateDirectories:true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let direction = try await arranged(direction, evidence: evidence, library: library, urls: urls)
        let refined = MontageEvidence(snapshotID:evidence.snapshotID+":"+VideoEventService.digest(try encoder.encode(media)),media:media)
        var prepared: [UUID:PreparedMediaAnalysis.Record] = [:]
        for item in library.representation.media where urls[item.card.id] != nil {
            prepared[item.card.id] = try PreparedMediaAnalysis.read(library,item)
        }
        let planned = try await MontageEngine.plan(direction:direction,evidence:refined,boundarySources:urls,
            boundaryOutput:cache.appendingPathComponent("boundaries"),
            prepared:prepared,preparedRoot:library.root.appendingPathComponent("cache/prepared-media"))
        let coloured = try MontageColorPolicy.sparingColourless(planned, library: Dictionary(uniqueKeysWithValues: refined.media.map { ($0.alias, $0) }))
        let result = try await MontageSnapPolicy.snapping(coloured,evidence:refined,sources:urls)
        try library.validateCurrent(storage:storage)
        return result
        }
    }

    /// The original files of the materials of `direction`, open while the leases live.
    private static func sources(_ direction: MontageDirection, media: [MontageEvidence.Media], storage: ProjectStorage) throws -> (urls: [UUID: URL], leases: [SourceAccess.Lease]) {
        let selected = Set(direction.scenes.flatMap(\.selections).map(\.mediaID))
        var urls: [UUID:URL] = [:], leases: [SourceAccess.Lease] = []
        for i in media.indices where selected.contains(media[i].alias) {
            let source = media[i]
            guard let entry = storage.index.media.first(where: { $0.mediaId == source.canonicalID }) else { throw MontageEngineError.invalid("Missing selected source") }
            var access = entry.sourceAccess
            let lease = try SourceAccess.acquire(&access,lastKnownPath:entry.sourcePath)
            leases.append(lease)
            guard try ProjectStorage.fingerprint(for:lease.url) == entry.fingerprint else { throw MontageEngineError.invalid("Stale selected source") }
            if let prepared = source.videoTrimEvidence {
                guard prepared.sourceFingerprint.hasPrefix(entry.fingerprint!+":"),prepared.revision == MontageVideoTrimPolicy.revision else { throw MontageEngineError.invalid("Stale prepared native Trim evidence") }
            }
            urls[source.canonicalID] = lease.url
            if source.kind == "VIDEO", source.videoTrimEvidence == nil {
                throw MontageEngineError.analysisNeeded("MEDIA_ANALYSIS_REQUIRED: native Trim evidence missing")
            }
        }
        return (urls, leases)
    }

    /// Materials the film lacks (`FilmArcTiming.lacking`) once the answer is arranged as `plan` will arrange it.
    static func lacking(_ direction: MontageDirection, asked: Int, evidence: MontageEvidence, library: DirectorLibrarySnapshot) async throws -> (count: Int, seconds: Double) {
        let (urls, leases) = try sources(direction, media: evidence.media, storage: ProjectStorage(opening: library.root, recoverDerivedState: false))
        defer { withExtendedLifetime(leases) {} }
        // The journal gets these steps from `plan`.
        let direction = try await GenerateWorkflow.$current.withValue(nil) { try await arranged(direction, evidence: evidence, library: library, urls: urls) }
        return try FilmArcTiming.lacking(direction, asked: asked, library: Dictionary(uniqueKeysWithValues: evidence.media.map { ($0.alias, $0) }))
    }

    /// A parsed answer made ready for the engine: Events of VIDEO named without one, capture order, heroes, look-alikes, piles.
    /// A shot that comes again next to itself or one or two shots later leaves, and the rest is arranged anew without it.
    private static func arranged(_ direction: MontageDirection, evidence: MontageEvidence, library snapshot: DirectorLibrarySnapshot, urls: [UUID: URL]) async throws -> MontageDirection {
        guard direction.filmTiming == nil else { return direction }
        let media = evidence.media.filter { urls[$0.canonicalID] != nil }
        let library = Dictionary(uniqueKeysWithValues: evidence.media.map { ($0.alias, $0) })
        func note(_ stage: String) { if let id = GenerateWorkflow.current?.begin(stage) { GenerateWorkflow.current?.end(id) } }
        var (answer, notes) = FilmArcTiming.choosingEvents(direction, library: library)
        notes.forEach(note)
        var times: [String: Date] = [:]
        if direction.rules.order == .captured {
            for source in media { times[source.alias] = await MontageCaptureOrder.time(of: urls[source.canonicalID]!, kind: source.kind) }
        }
        let pictures = try pictures(answer, media: media, library: snapshot, urls: urls), prints = await MontageSimilarity.prints(pictures)
        func clear(_ selection: MontageDirection.Selection) -> Bool {
            pictures[FilmArcTiming.label(selection)]?().flatMap { RenderPreflight.orientedImage(source: $0, maximumPixels: 960) }.flatMap(MontageSnapPolicy.face) != nil
        }
        while true {
            notes = []
            let ready = arranged(answer, media: media, library: library, times: times, prints: prints, clear: clear) { notes.append($0) }
            let film = try MontageEngine.film(ready, library: library)
            guard let found = MontageSimilarity.repeated(film, distance: { a, b in prints[FilmArcTiming.label(a)].flatMap { a in prints[FilmArcTiming.label(b)].flatMap(a.distance) } }),
                  let scene = answer.scenes.lastIndex(where: { $0.selections.contains(found.leaves) }) else {
                notes.forEach(note)
                return ready
            }
            note("Repeat removed: сцена \(answer.scenes[scene].id), \(FilmArcTiming.label(found.leaves)), тот же кадр, что \(FilmArcTiming.label(found.twin)) (\(String(format: "%.2f", found.distance)) < \(MontageSimilarity.same))")
            var selections = answer.scenes.map(\.selections)
            selections[scene].remove(at: selections[scene].lastIndex(of: found.leaves)!)
            answer = FilmArcTiming.rebuilt(answer, selections: selections)
            if found.leaves != found.twin { answer.heroes?.removeAll { $0.id == FilmArcTiming.label(found.leaves) } }
        }
    }

    /// The picture of every material for its print: a PHOTO itself, for a VIDEO the prepared frame nearest to the middle of its Event.
    private static func pictures(_ direction: MontageDirection, media: [MontageEvidence.Media], library: DirectorLibrarySnapshot, urls: [UUID: URL]) throws -> [String: @Sendable () -> CGImageSource?] {
        var result: [String: @Sendable () -> CGImageSource?] = [:]
        for selection in direction.scenes.flatMap(\.selections) {
            guard let source = media.first(where: { $0.alias == selection.mediaID }) else { continue }
            if source.kind == "PHOTO" {
                let url = urls[source.canonicalID]!
                result[FilmArcTiming.label(selection)] = { CGImageSourceCreateWithURL(url as CFURL, nil) }
            } else if let window = try? MontageVideoTrimPolicy.choose(selection, media: source, seconds: source.duration ?? 0),
                      let item = library.representation.media.first(where: { $0.card.id == source.canonicalID }) {
                let middle = (window.sourceStart + window.sourceEnd) / 2, folder = PreparedMediaAnalysis.directory(library, source.canonicalID)
                guard let frame = try PreparedMediaAnalysis.read(library, item).frames.min(by: { abs(($0.pts?.pts ?? 0) - middle) < abs(($1.pts?.pts ?? 0) - middle) }) else { continue }
                let name = frame.measurement.image
                result[FilmArcTiming.label(selection)] = {
                    guard let data = try? PreparedMediaAnalysis.rasterData(Data(contentsOf: folder.appendingPathComponent(name)), name: name) else { return nil }
                    return CGImageSourceCreateWithData(data as CFData, nil)
                }
            }
        }
        return result
    }

    private static func arranged(_ direction: MontageDirection, media: [MontageEvidence.Media], library: [String: MontageEvidence.Media], times: [String: Date],
                                 prints: [String: MontageSimilarity.Print], clear: (MontageDirection.Selection) -> Bool, note: (String) -> Void) -> MontageDirection {
        var direction = direction
        if direction.rules.order == .captured {
            let ordered = MontageCaptureOrder.ordering(direction, times: times)
            note("Capture order: \(ordered == nil ? "off, Gemma's order (" : "")\(times.count) of \(media.count) media carry a capture time\(ordered == nil ? ")" : "")")
            direction = ordered ?? direction
        }
        let windows = FilmArcTiming.windows(of: direction, library: library)
        if direction.rules.peak.at != nil {
            let heroes = MontagePeakPolicy.heroes(direction, library: library, windows: windows, clear: clear)
            note("Heroes: \(heroes.map { "\($0.id) \($0.role)" }.joined(separator: ", "))")
            direction.heroes = heroes
        }
        if let limit = direction.rules.similar, direction.capturedOrder != true || direction.rules.pile != nil {
            let spreadsVideo = direction.rules.spreadsVideo
            // By media id: only a PHOTO has a print under it.
            let distance = { (a: String, b: String) -> Double? in
                if spreadsVideo, library[a]?.kind == "VIDEO", library[b]?.kind == "VIDEO" { return limit - MontageSimilarity.videoRun }
                guard library[a]?.kind == "PHOTO", library[b]?.kind == "PHOTO" else { return nil }
                return prints[a].flatMap { a in prints[b].flatMap(a.distance) }
            }
            let spread = direction.capturedOrder == true ? nil
                : MontageSimilarity.arranging(direction, limit: limit, distance: distance, selecting: { FilmArcTiming.selecting($0, windows: windows).direction })
            note("Look-alike PHOTO: \(spread == nil ? "nothing to move" : "moved apart inside their chapters")")
            direction = spread ?? direction
            let piles = MontagePanelPolicy.piles(FilmArcTiming.selecting(direction, windows: windows).direction, library: library, distance: distance)
            if !piles.isEmpty { direction.piles = piles }
        }
        return direction
    }
}
