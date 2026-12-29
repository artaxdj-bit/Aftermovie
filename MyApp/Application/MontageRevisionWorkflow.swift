import Foundation
import CoreMedia

/// Off-UI work for immutable montage revisions: resolve inputs, direct, persist,
/// validate source ownership and render. ProjectStorage alone publishes disk state;
/// this workflow owns operation-scoped leases and has no mutable UI/session state.
nonisolated enum MontageRevisionWorkflow {
    @concurrent
    static func preparedGenerateIndex(storage: ProjectStorage) async throws -> String {
        let library = try DirectorLibrarySnapshot.build(storage: storage)
        return try await MontageGenerationInput.build(library: library).text
    }

    @concurrent
    static func directMontage(brief: String, library: DirectorLibrarySnapshot, hard: DirectorHardConstraints,
                               music: DirectorMusicContext, template: MontageTemplate?, look: LookControls, session: UUID,
                               progress: @escaping CreativeDirector.Progress,
                               recordTrace: @escaping CreativeDirector.RecordTrace) async throws -> DirectorRunResult {
        return try await MediaAnalysisExecution.$sourceAnalysisAllowed.withValue(false) {
            guard let modelDirectory = DownloadedModel.director.location else { throw DirectorRuntimeError.inaccessibleModel }
            return try await GemmaDirectorRuntime.shared.direct(brief: brief, library: library, hard: hard,
                music: music, modelDirectory: modelDirectory, session: session, template: template, look: look, progress: progress, recordTrace: recordTrace)
        }
    }

    /// Missing or corrupt cards must not silently erase saved evidence.
    static func validateRenderMediaCards(storage: ProjectStorage,
                                         sources: [SourceReference]) throws {
        var checked = Set<UUID>()
        for source in sources {
            try Task.checkCancellation()
            do {
                guard storage.index.media.contains(where: {
                    $0.mediaId == source.mediaID && $0.mediaType == source.kind
                }) else { throw RenderError.unsupportedPlan }
                guard checked.insert(source.mediaID).inserted else { continue }
                let card = try storage.resolvedMediaCard(for: source.mediaID)
                guard card.id == source.mediaID, card.kind == source.kind else { throw RenderError.unsupportedPlan }
            } catch {
                throw RenderError.writerFailed("MediaCard \(source.mediaID): " + error.localizedDescription)
            }
        }
    }

    /// Hold source/music scopes until rendering and atomic publication have finished.
    @concurrent
    static func exportRevision(storage snapshot: ProjectStorage, revisionID: UUID,
                                           to output: URL) async throws -> ExportResult {
        try Task.checkCancellation()
        var storage = try ProjectStorage(opening: snapshot.root, recoverDerivedState: false)
        guard storage.manifest.projectId == snapshot.manifest.projectId,
              output.resolvingSymlinksInPath().standardizedFileURL == (try storage.payloadURL("montage/exports/\(revisionID.uuidString.lowercased()).mp4")) else {
            throw ProjectStorage.ProjectError.invalidPayloadPath
        }
        guard let revision = try storage.currentMontageRevision() else { throw RenderError.noSavedPlan }
        guard revision.manifest.revisionID == revisionID,
              try storage.isMusicCurrent(for: revision.manifest) else { throw RenderError.unsupportedPlan }
        let preparationStage = GenerateWorkflow.current?.begin("Renderer preparation")
        let renderStarted = ProcessInfo.processInfo.systemUptime
        var render = RenderRunDiagnostic(revisionID: revisionID, startedAt: Date(), status: "resolving",
            look: revision.intent.effectiveLook, outputPath: output.path)
        let diagnosticID = (try? storage.runDiagnostic(for: revisionID))?.runID
        func recordRender() {
            guard let diagnosticID else { return }
            _ = try? storage.updateRunDiagnostic(id: diagnosticID) { run in
                run.render = render
                if run.status != "cancelled" { run.status = render.status }
                run.error = render.error
            }
        }
        recordRender()
        do {
            let plan = revision.plan
            var leases: [UUID: SourceAccess.Lease] = [:]
            try validateRenderMediaCards(storage: storage, sources: plan.renderSources)
            for id in Set(plan.renderSources.map(\.mediaID)) {
                guard let source = plan.renderSources.first(where: { $0.mediaID == id }) else {
                    throw RenderError.sourceUnavailable(id)
                }
                leases[source.mediaID] = try storage.acquireMedia(source.mediaID)
            }
            guard revision.manifest.sourceDependencies.allSatisfy({ dependency in
                guard let lease = leases[dependency.mediaID] else { return false }
                return (try? ProjectStorage.fingerprint(for:lease.url)) == dependency.fingerprint &&
                    (dependency.contentDigest.map { (try? SimilarityService.fullDigest(lease.url)) == $0 } ?? true)
            }) else { throw RenderError.unsupportedPlan }
            let musicAccess = try storage.acquireMusic(for: revision.manifest.musicDependency)
            defer { withExtendedLifetime((leases, musicAccess)) {} }
            let compiler = RenderPlanCompiler()
            let segments = try compiler.compile(plan, sources: leases.mapValues(\.url))
            let directorMusicEnabled = plan.request.intent.musicEnabled ?? true
            // A plan with `direction.music` places the track (sound start on frame 0) and its gain; earlier plans: as stored.
            let planMusic = plan.request.intent.montagePlan?.direction.music
            let selection = musicAccess.map { access in planMusic.map { $0.placing(access.0) } ?? access.0 }
            let music = try await compiler.compileMusic(directorMusicEnabled ? selection : nil,
                sourceURL: directorMusicEnabled ? musicAccess?.1.url : nil, durationFrames: plan.durationFrames,
                fadeOutFrames: plan.request.intent.montagePlan?.musicFadeOutFrames)
            render.segments = zip(plan.items, segments).enumerated().map { index, pair in
                let (item, segment) = pair
                let framing = segment.montageShot?.composition.mode ?? "layer source"
                let crop: [Double]? = nil
                return .init(itemID: item.id, sourceID: segment.sourceID, resolvedPath: segment.url.path,
                    kind: segment.kind, frames: segment.frames, sourceRange: segment.sourceRange,
                    transition: segment.transition, framing: framing, crop: crop, directorShotID: nil)
            }
            render.musicSourcePath = music?.url.path
            render.musicSourceStart = music?.sourceStart.seconds
            render.musicTimelineStart = music?.timelineStart.seconds
            render.musicDuration = music?.duration.seconds
            render.musicGain = music.map { Double($0.gain) }
            render.musicFadeSeconds = music?.fadeOut.seconds
            render.status = "compiled / exporting"
            recordRender()
            if let preparationStage { GenerateWorkflow.current?.end(preparationStage) }
            let result = try await GenerateWorkflow.asyncStage("Renderer rendering / MP4 export") {
                try await RenderAdapter().export(plan: plan, segments: segments, music: music, to: output,
                    publish: { staged in try snapshot.publishMontageExport(staged, revisionID: revisionID) })
            }
            render.status = "exported"
            render.elapsedSeconds = ProcessInfo.processInfo.systemUptime - renderStarted
            render.renderedSources = result.renderedSources
            render.frameCount = result.frameCount; render.width = result.width
            render.height = result.height; render.fps = result.framesPerSecond
            recordRender()
            return result
        } catch {
            if let preparationStage { GenerateWorkflow.current?.end(preparationStage, error: error.localizedDescription) }
            render.elapsedSeconds = ProcessInfo.processInfo.systemUptime - renderStarted
            render.status = error is CancellationError ? "cancelled" : "failed"
            render.error = error.localizedDescription
            recordRender()
            throw error
        }
    }

    @concurrent
    static func prepareGeneration(storage: ProjectStorage, excluding excluded: Set<UUID> = []) async throws
        -> (library: DirectorLibrarySnapshot, storage: ProjectStorage, music: MontageMusicDependency?) {
        let current = try ProjectStorage(opening: storage.root, recoverDerivedState: false)
        let library = try DirectorLibrarySnapshot.build(storage: current).excluding(excluded)
        // A library track of an earlier film is replaced, so it does not have to be readable.
        return (library, current, try current.musicSelection()?.origin == .library ? nil : current.musicDependency())
    }

    /// Library mode: the track of the plan (`direction.music`, tN) becomes the project's music, its selection and
    /// analysis written under one lock, so the revision depends on it and the render reads it; no track (NONE) removes
    /// an earlier library selection. Returns the storage and the music dependency to save the revision with.
    @concurrent
    static func attachLibraryMusic(_ plan: TimelinePlan, tracks: [DirectorMusicContext.LibraryTrack], library: URL,
                                   storage snapshot: ProjectStorage) async throws -> (storage: ProjectStorage, music: MontageMusicDependency?) {
        var storage = snapshot
        if let music = plan.request.intent.montagePlan?.direction.music, music.fromLibrary {
            guard let track = tracks.first(where: { $0.key == music.trackKey }) else {
                throw ProjectStorage.MontageError.invalidDependencies
            }
            let lease = SourceAccess.access(library)
            defer { withExtendedLifetime(lease) {} }
            let url = lease.url.appendingPathComponent(track.relativePath)
            guard let analysis = try MusicLibrary.analysis(at: track.analysis),
                  analysis.sourceRevision == (try ProjectStorage.musicRevision(for: url)) else {
                throw DirectorFailure.format("Music analysis of \(track.relativePath) is stale; update the music library")
            }
            try storage.saveMusic(MusicSelection(sourcePath: url.standardizedFileURL.path, offset: 0,
                                                 sourceAccess: try SourceAccess.reference(for: url), origin: .library),
                                  analysis: analysis)
        } else if try storage.musicSelection()?.origin == .library {
            try storage.removeMusic()
        }
        return (storage, try storage.musicDependency())
    }

    /// The film of a saved revision without its shot at `index` (`MontageShotRemoval`): planned, saved as a new revision and
    /// rendered, without Gemma. The project's music becomes that of the film for the time of the work.
    @concurrent
    static func removeShot(_ index: Int, from revisionID: UUID, storage snapshot: ProjectStorage) async throws
        -> (storage: ProjectStorage, revision: ProjectStorage.SavedMontageRevision) {
        try await MediaAnalysisExecution.$sourceAnalysisAllowed.withValue(false) {
            var storage = try ProjectStorage(opening: snapshot.root, recoverDerivedState: false)
            let old = try storage.montageRevision(id: revisionID)
            guard let plan = old.intent.montagePlan else { throw RenderError.noSavedPlan }
            let library = try DirectorLibrarySnapshot.build(storage: storage)
            let input = try await MontageGenerationInput.build(library: library)
            let direction = try MontageShotRemoval.direction(plan, without: index, media: input.evidence.media)
            let montage = try await MontageGenerationInput.plan(direction: direction, evidence: input.evidence, library: library)
            let timeline = try MontageTimelineCompiler.compile(montage, brief: old.intent.prompt,
                musicEnabled: old.intent.musicEnabled ?? true, look: old.intent.effectiveLook ?? .init())
            try Task.checkCancellation()
            let selected = try storage.musicSelection(), analysis = try selected.flatMap { try storage.musicAnalysis(for: $0) }
            let replaced = !(try storage.isMusicCurrent(for: old.manifest))
            if replaced { try await putMusic(old.manifest.musicDependency?.selection, storage: &storage) }
            func restore() throws {
                guard replaced else { return }
                if let selected, let analysis { try storage.saveMusic(selected, analysis: analysis) }
                else if let selected { try storage.saveMusicSelection(selected) }
                else { try storage.removeMusic() }
            }
            do {
                let revision = try await savePlannedRevision(timeline, library: library, storage: storage, music: storage.musicDependency())
                let id = revision.manifest.revisionID
                _ = try await exportRevision(storage: storage, revisionID: id,
                    to: storage.payloadURL("montage/exports/\(id.uuidString.lowercased()).mp4"))
                try restore()
                return (storage, revision)
            } catch { try? restore(); throw error }
        }
    }

    private static func putMusic(_ selection: MusicSelection?, storage: inout ProjectStorage) async throws {
        guard let selection else { return try storage.removeMusic() }
        var reference = selection.sourceAccess
        let lease = try SourceAccess.acquire(&reference, lastKnownPath: selection.sourcePath)
        defer { withExtendedLifetime(lease) {} }
        let analysis = try await MusicTrackAnalyzer.analyze(lease.url)
        try storage.saveMusic(selection, analysis: analysis)
    }

    /// The rendered movie of any revision of the project, the current one or an earlier.
    static func movieURL(_ revisionID: UUID, storage: ProjectStorage) -> URL? {
        let url = try? storage.payloadURL("montage/exports/\(revisionID.uuidString.lowercased()).mp4")
        return url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    @concurrent
    static func copyMovie(_ movie: URL, to destination: URL) async throws {
        let scope = SourceAccess.access(destination)
        defer { withExtendedLifetime(scope) {} }
        let directory = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("movie.mp4")
        try FileManager.default.copyItem(at: movie, to: copy)
        if FileManager.default.fileExists(atPath: destination.path) { _ = try FileManager.default.replaceItemAt(destination, withItemAt: copy) }
        else { try FileManager.default.moveItem(at: copy, to: destination) }
    }

    @concurrent
    static func savePlannedRevision(_ plan: TimelinePlan, library: DirectorLibrarySnapshot,
                                             storage: ProjectStorage, music: MontageMusicDependency?) async throws -> ProjectStorage.SavedMontageRevision {
        let dependencies = try await sourceDependencies(plan, library: library, storage: storage)
        try Task.checkCancellation()
        try library.validateCurrent(storage: storage)
        let manifest = try storage.saveMontageRevision(intent: plan.request.intent, plan: plan,
            sourceDependencies: dependencies,
            configDependencies: [.init(name: "SwiftMontageEngine", version: MontageEngine.version, digest: library.revision)],
            musicDependency: music)
        return try storage.montageRevision(id: manifest.revisionID)
    }

    @concurrent
    private static func sourceDependencies(_ plan: TimelinePlan, library: DirectorLibrarySnapshot,
                                           storage: ProjectStorage) async throws -> [MontageSourceDependency] {
        try SimilarityService.$operation.withValue(.init()) {
            try Set(plan.renderSources.map(\.mediaID)).sorted { $0.uuidString < $1.uuidString }.map { id in
                guard let fingerprint = storage.index.media.first(where: { $0.mediaId == id })?.fingerprint,
                      let item = library.representation.media.first(where: { $0.card.id == id }) else {
                    throw ProjectStorage.MontageError.invalidDependencies
                }
                return MontageSourceDependency(mediaID: id, fingerprint: fingerprint,
                    contentDigest: try PreparedMediaAnalysis.read(library, item).sourceDigest)
            }
        }
    }

    @concurrent
    static func saveDiagnostic(_ run: MontageRunDiagnostic, storage: ProjectStorage) async throws {
        try storage.saveRunDiagnostic(run)
    }

    @concurrent
    static func revisionDiagnostic(storage: ProjectStorage, revisionID: UUID) async -> MontageRunDiagnostic? {
        try? storage.runDiagnostic(for: revisionID)
    }

    @concurrent
    static func recordLateTrace(_ trace: DirectorRunTrace, runID: UUID, storage: ProjectStorage,
                                started: Double) async throws -> MontageRunDiagnostic? {
        try storage.updateRunDiagnostic(id: runID) { run in
            run.directorRun = trace
            run.workflow = GenerateWorkflow.current?.snapshot() ?? run.workflow
            if trace.calls.last?.telemetryState != "running" {
                run.finishedAt = Date()
                run.elapsedSeconds = ProcessInfo.processInfo.systemUptime - started
            }
        }
    }

    enum SaveCopyError: LocalizedError {
        case staleOutput
        var errorDescription: String? {
            switch self {
            case .staleOutput: "This movie is no longer current. Generate and render the current revision before exporting."
            }
        }
    }
}
