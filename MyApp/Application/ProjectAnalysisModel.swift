import Foundation
import Observation

@MainActor
@Observable
final class ProjectAnalysisModel {
    private let analysis = MediaAnalysisRun()
    /// What each file of the analysis is at and how far the preparation after it is.
    var rows: [MediaAnalysisRun.Row] { analysis.rows }
    var completedCount: Int { analysis.completedCount }
    var preparedSourceCount: Int { analysis.preparedSourceCount }
    var preparationSourceTotal: Int { analysis.preparationSourceTotal }

    /// Generate refuses while there are any.
    private(set) var unanalyzed = MediaImport.Unanalyzed()
    /// Files that wait for their analysis, as registered.
    private(set) var pendingMedia: [ProjectStorage.PendingSource] = []
    /// Files the user took out (canonical paths): the project keeps them, the films do without them.
    private(set) var excludedPaths: Set<String> = []
    func exclude(_ paths: Set<String>, _ out: Bool = true) {
        let next = out ? excludedPaths.union(paths) : excludedPaths.subtracting(paths)
        guard next != excludedPaths else { return }
        excludedPaths = next
        try? storage?.saveExcluded(next)
    }
    @ObservationIgnored private var unanalyzedTask: Task<Void, Never>?

    @ObservationIgnored private let editingSession = GemmaEditingSession()

    // Window disappearance also ends the editing session, including during import.
    func endEditingSession() {
        task?.cancel()
        cancelMontage()
        editingSession.end()
    }

    private(set) var isRunning = false
    private(set) var projectURL: URL?
    var mediaCount: Int { storedMedia.count }
    var storedMedia: [ProjectStorage.MediaEntry] { storage?.index.media ?? [] }
    private(set) var missingMedia: [UUID] = []
    private(set) var errorMessage: String?
    private(set) var montageIntent = MontageControlState()
    private(set) var montagePrompt = ""
    /// Why there is no film.
    enum MontageProblem: Equatable, Sendable {
        /// Media without analysis, or an analysis behind the sources or this version: the analysis step is the way out.
        case analysis
        /// No music library.
        case noMusic
        /// Gemma's context does not hold the index of the library.
        case tooMuchMedia
        /// Only videos, and none has a segment for a film.
        case noMaterial
        /// Files that cannot be drawn, by name.
        case refused([String])
        case other(String)
    }
    private(set) var montageError: MontageProblem?
    /// Where the running Generate is; nil when none runs.
    enum MontageStep: Equatable, Sendable { case story, template(String), materials([UUID]), music, rendering }
    private(set) var montageStep: MontageStep?
    private(set) var savedMontage: ProjectStorage.SavedMontageRevision?
    private let log = MontageRunLog()
    var montageRunDiagnostic: MontageRunDiagnostic? { log.run }
    private(set) var isMontageRunning = false
    private(set) var musicSelection: MusicSelection?
    /// The user's own track, when one is chosen; without it the film's music is the library (Gemma picks the track).
    var ownTrack: MusicSelection? { musicSelection.flatMap { $0.origin == .user ? $0 : nil } }
    /// Files of one movie: their index takes about half of Gemma's context, about 750 photos fill it.
    nonisolated static let mediaLimit = 500
    private var montageGeneration = 0
    private var montageTask: Task<Void, Never>?
    /// Stopped work that has not let go of Gemma or the Renderer yet: the next Generate waits for it.
    private var stopping: Task<Void, Never>?
    var isMontageRendering: Bool { exportTask != nil }
    private var exportTask: Task<Void, Never>?
    private let rootAccess = ProjectRootAccess()
    private var storage: ProjectStorage?
    private var task: Task<Void, Never>?

    /// App start: analysis models load in the background (`MetadataAnalyzer.preload`).
    func preloadModels() { Task { await analysis.preload() } }

    func clearError() { errorMessage = nil }

    /// Finds the media whose files do not open now. Off the main thread: a disk that does not answer must not hold the window.
    func refreshSourceAvailability() async {
        guard let snapshot = storage else { return }
        let missing = await MediaImport.unavailable(snapshot.index.media)
        guard storage?.root == snapshot.root else { return }
        missingMedia = missing
    }
    /// What `dropMissing` changed: media by id with the paths of their files.
    struct SourceChanges {
        /// Their files are no more: they left the project.
        var gone: [UUID: String] = [:]
        /// Their disk is not connected: they left the library until it is back.
        var away: [UUID: String] = [:]
        /// Their disk is back.
        var back: [UUID: String] = [:]
    }
    /// Takes the media whose files do not open out of the library: with one of them it can neither be analysed nor filmed. When
    /// nothing else is left the library keeps them, in `missingMedia`.
    func dropMissing() async -> SourceChanges {
        var changes = SourceChanges()
        guard !isRunning, !isMontageRunning, !isMontageRendering, let snapshot = storage else { return changes }
        await refreshSourceAvailability()
        let missing = Set(missingMedia), away = snapshot.index.away ?? [], absent = Set(await MediaImport.unavailable(away))
        let returned = away.filter { !absent.contains($0.mediaId) }
        guard !missing.isEmpty || !returned.isEmpty, storage?.root == snapshot.root, !isRunning,
              missing.count < snapshot.index.media.count || !returned.isEmpty || !pendingMedia.isEmpty else { return changes }
        func paths(_ media: [ProjectStorage.MediaEntry]) -> [UUID: String] {
            Dictionary(media.map { ($0.mediaId, $0.sourcePath) }, uniquingKeysWith: { a, _ in a })
        }
        let left = snapshot.index.media.filter { missing.contains($0.mediaId) }
        changes = SourceChanges(gone: paths(left.filter { !SourceAccess.isOnAbsentDisk($0.sourcePath) }),
                                away: paths(left.filter { SourceAccess.isOnAbsentDisk($0.sourcePath) }), back: paths(returned))
        let edits = changes
        guard let project = try? await ProjectStorage.edited(snapshot, edit: {
            try $0.setAside(Set(edits.away.keys), bringingBack: Set(edits.back.keys))
            try $0.removeMedia(Set(edits.gone.keys))
        }), storage?.root == snapshot.root else { return SourceChanges() }
        storage = project
        missingMedia = []
        return changes
    }

    func closeProject() {
        guard !isRunning else { return }
        endEditingSession()
        musicSelection = nil
        storage = nil
        projectURL = nil

        missingMedia = []
        unanalyzedTask?.cancel()
        unanalyzed = MediaImport.Unanalyzed()
        pendingMedia = []
        excludedPaths = []

        analysis.clear()
        errorMessage = nil
        savedMontage = nil
        log.clear()
        montageIntent = MontageControlState()
        montagePrompt = ""
        montageError = nil
    }

    /// A project of its own for a new movie.
    func startOwnProject() {
        guard !isRunning else { return }
        do { open(try ProjectFolders.create()) } catch { errorMessage = error.localizedDescription }
    }

    /// See `ProjectFolders.withFilms`.
    func projectsWithFilms() async -> [(folder: URL, name: String)] {
        await ProjectFolders.withFilms(and: rootAccess.connectedProjects)
    }

    /// The app's own projects other than the open one, with or without a film: what the user may throw away.
    func earlierProjects() async -> [URL] { await ProjectFolders.earlier(except: projectURL) }
    func openProject(at url: URL) {
        guard !isRunning else { return }
        let scope = url.startAccessingSecurityScopedResource()
        defer { if scope { url.stopAccessingSecurityScopedResource() } }
        do {
            let opened = try ProjectStorage(opening: url)
            if url.resolvingSymlinksInPath().standardizedFileURL.deletingLastPathComponent() != ProjectFolders.own.resolvingSymlinksInPath().standardizedFileURL {
                try rootAccess.connectProject(url)
            }
            open(opened)
        }
        catch { errorMessage = error.localizedDescription }
    }

    private func open(_ project: ProjectStorage) {
        cancelMontage()
        editingSession.begin()
        musicSelection = try? project.musicSelection()
        storage = project
        projectURL = project.root

        missingMedia = []
        unanalyzed = MediaImport.Unanalyzed()
        pendingMedia = project.pendingSources()
        excludedPaths = project.excludedPaths()
        refreshUnanalyzed()
        analysis.clear()
        errorMessage = nil
        log.clear()
        montageIntent = MontageControlState()
        montagePrompt = ""
        montageError = nil
        // A revision this engine cannot read (an earlier engine's plan, an undecodable payload) counts as absent;
        // its files stay as they are.
        do { savedMontage = try project.latestFilm() ?? project.currentMontageRevision() }
        catch {
            savedMontage = nil
            print("Montage revision: current revision unreadable (\(error)); project opened without it"); fflush(stdout)
        }
        if let run = savedMontage.flatMap({ try? project.runDiagnostic(for: $0.manifest.revisionID) }) {
            montagePrompt = run.prompt
            montageIntent = run.controls
        }
        if let look = savedMontage?.intent.effectiveLook {
            montageIntent.resolved.look = look
        }
        // The library's catalog is read as the last update stored it; nothing is analysed on opening.
        Task { await MusicLibraryState.shared.loadStored() }
    }

    func editMontagePrompt(_ value: String) { cancelMontage(); montagePrompt = value }

    /// Montage template of the next Generate; nil: Auto.
    func chooseTemplate(_ id: String?) { cancelMontage(); montageIntent.resolved.template = MontageTemplate.named(id)?.id }

    func cancelMontage() {
        let wasActive = isMontageRunning || exportTask != nil
        if wasActive, log.run != nil {
            log.run?.status = "cancelled"
            log.finish(in: storage)
        }
        montageGeneration += 1
        let running = [montageTask, exportTask].compactMap { $0 }
        running.forEach { $0.cancel() }
        if !running.isEmpty {
            stopping = Task { [stopping] in
                await stopping?.value
                for task in running { await task.value }
            }
        }
        montageTask = nil
        exportTask = nil
        isMontageRunning = false
        montageStep = nil
    }

    func runPhotoMontage() {
        guard !isMontageRunning, !isMontageRendering, !isRunning, let storage,
              !montagePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard unanalyzed.count == 0 else {
            montageError = .analysis
            return
        }
        // Without an own track the music is the library; without its analysed tracks the film would silently get a
        // stored track or no music.
        let library = MusicLibraryState.shared
        var libraryTracks: (library: URL, tracks: [DirectorMusicContext.LibraryTrack])?
        if ownTrack == nil {
            if library.isUpdating { montageError = .other("The music library is still being analysed."); return }
            guard let folder = library.folder, let tracks = library.tracks else { montageError = .noMusic; return }
            libraryTracks = (folder, tracks)
        }
        let generation = montageGeneration
        if editingSession.id == nil { editingSession.begin() }
        let session = editingSession.id
        let lifecycle = editingSession.pending
        // Each new film starts from neutral style, preserving explicit Look and manual restrictions.
        var base = MontageControlState()
        base.resolved.look = montageIntent.resolved.look
        base.resolved.template = montageIntent.resolved.template
        base.resolved.constraints = montageIntent.resolved.constraints
        let prompt = montagePrompt
        let excluded = Set(storedMedia.filter { excludedPaths.contains(ProjectStorage.canonicalPath($0.sourcePath)) }.map(\.mediaId))
        isMontageRunning = true
        montageError = nil
        montageStep = .story
        let (recorder, diagnosticRunID, diagnosticStart) = log.begin(prompt: prompt, controls: base, generation: generation, storage: storage)
        montageTask = Task {
          await GenerateWorkflow.$current.withValue(recorder) {
            recorder.begin("Generate total")
            let preparation = recorder.begin("Generate preparation")
            await stopping?.value
            guard !Task.isCancelled, generation == montageGeneration else { return }
            let started = ProcessInfo.processInfo.systemUptime
            do {
                try Task.checkCancellation()
                let prepared = try await MontageRevisionWorkflow.prepareGeneration(storage: storage, excluding: excluded)
                let directorLibrary = prepared.library
                var planningStorage = prepared.storage
                var musicDependency = prepared.music
                // Own track: it plays. Otherwise the library; a library track stored by an earlier Generate is replaced.
                let music: DirectorMusicContext
                if let libraryTracks { music = .library(libraryTracks.tracks) }
                else if let musicDependency { music = .user(try planningStorage.musicAnalysis(for: musicDependency.selection)) }
                else { music = .none }
                try Task.checkCancellation()
                guard generation == montageGeneration, projectURL == storage.root else { return }
                log.run?.directorInput = .init(schemaVersion: DirectorLibrarySnapshot.schemaVersion,
                    projectID: directorLibrary.projectID, revision: directorLibrary.revision,
                    mediaIDs: directorLibrary.addresses.keys.sorted(), delivery: "Global Media Index → Gemma Creative Director → Swift Montage Engine \(MontageEngine.version) → Validator → TimelinePlan → Swift Render")
                log.run?.preparationSeconds = ProcessInfo.processInfo.systemUptime - started
                await lifecycle?.value
                try Task.checkCancellation()
                guard let session, editingSession.id == session else { throw CancellationError() }
                recorder.end(preparation)
                let hard = DirectorHardConstraints(excludedMediaIDs: base.resolved.constraints.excludedSourceIDs.map(MediaInspectorAnalysis.mediaID),
                    pinnedMediaIDs: base.resolved.constraints.pinnedSourceIDs.map(MediaInspectorAnalysis.mediaID),
                    lockedRanges: base.resolved.constraints.lockedRanges)
                let directed = try await MontageRevisionWorkflow.directMontage(brief: prompt,
                    library: directorLibrary, hard: hard,
                    music: music, template: MontageTemplate.named(base.resolved.template), look: base.resolved.look, session: session,
                    progress: { phase in
                        await self.reportDirectorProgress(phase, generation: generation)
                    }, recordTrace: { trace in
                        await self.reportDirectorTrace(trace, generation: generation, runID: diagnosticRunID,
                            started: diagnosticStart, storage: storage)
                    })
                try Task.checkCancellation()
                guard generation == montageGeneration, projectURL == planningStorage.root else { return }
                let compileStarted = ProcessInfo.processInfo.systemUptime
                let plan = directed.timeline
                log.run?.interpretation = .init(mode: "local Gemma 4 Director",
                    response: [.init(field: "Swift Montage Engine", value: "\(plan.items.count) director-selected occurrences")])
                var finalTrace = directed.trace
                finalTrace.events = (finalTrace.events ?? []) + [.init(kind: "validation", phase: "TimelinePlan compilation",
                    elapsedSeconds: ProcessInfo.processInfo.systemUptime - compileStarted,
                    output: "MontagePlan compiled losslessly; Event IDs, native Trim, affine CameraPath and Color Policy preserved", issues: [])]
                log.run?.directorRun = finalTrace
                log.run?.directorInput = .init(schemaVersion: DirectorLibrarySnapshot.schemaVersion,
                    projectID: directorLibrary.projectID, revision: directorLibrary.revision,
                    mediaIDs: directorLibrary.addresses.keys.sorted(), delivery: directed.trace.mode + "; supplied evidence IDs=" + directed.trace.reviewedIDs.joined(separator: ","))
                log.run?.targetSeconds = Int((Double(plan.durationFrames) / 30).rounded())
                log.run?.timelinePlan = plan
                let persistence = recorder.begin("Save revision / source dependencies")
                montageStep = .music
                if case .library = music, let libraryTracks {
                    let attached = try await MontageRevisionWorkflow.attachLibraryMusic(plan, tracks: libraryTracks.tracks,
                        library: libraryTracks.library, storage: planningStorage)
                    try Task.checkCancellation()
                    guard generation == montageGeneration, projectURL == planningStorage.root else { return }
                    planningStorage = attached.storage
                    musicDependency = attached.music
                    self.storage = planningStorage
                    musicSelection = musicDependency?.selection
                }
                let saved = try await MontageRevisionWorkflow.savePlannedRevision(plan, library: directorLibrary,
                    storage: planningStorage, music: musicDependency)
                try Task.checkCancellation()
                guard generation == montageGeneration, projectURL == planningStorage.root else { return }
                let manifest = saved.manifest
                savedMontage = saved
                // readMontageRevision has already validated this exact immutable plan.
                log.run?.validation = .init(issues: [])
                // Requested UI state stays untouched; resolved input belongs to the run/revision.
                log.run?.revisionManifest = manifest
                log.run?.revisionID = manifest.revisionID
                log.run?.status = "planned"
                recorder.end(persistence)
                log.run?.workflow = recorder.snapshot()
                log.save(in: planningStorage)
                await log.saved()
                try Task.checkCancellation()
                guard generation == montageGeneration, projectURL == planningStorage.root else { return }
                startMontageExport()
                guard exportTask != nil else { throw RenderError.unsupportedPlan }
                await exportTask?.value
            } catch is CancellationError {
                if generation == montageGeneration { log.run?.status = "cancelled" }
            } catch {
                if generation == montageGeneration {
                    montageError = problem(of: error)
                    log.run?.status = "failed"; log.run?.error = error.localizedDescription
                }
            }
            if generation == montageGeneration {
                if log.run?.status == "planned", case .other(let error)? = montageError {
                    log.run?.status = "failed"; log.run?.error = error
                }
                recorder.finish(error: log.run?.error, cancelled: log.run?.status == "cancelled")
                log.run?.workflow = recorder.snapshot()
                GeneratePerformance.end("Generate total",diagnosticStart)
                log.finish(in: self.storage)
                if let run = log.run { GeneratePerformance.generateTimings(run) }
                await log.saved()
                if generation == montageGeneration { isMontageRunning = false; montageStep = nil; montageTask = nil }
            }
          }
        }
    }

    private func problem(of error: any Error) -> MontageProblem {
        switch error {
        case MontageEngineError.analysisNeeded: return .analysis
        case DirectorFailure.context: return .tooMuchMedia
        case DirectorFailure.noMaterial: return .noMaterial
        case DirectorFailure.invalid(let issues):
            let refused = Set(issues.compactMap(\.mediaID))
            let names = storedMedia.filter { refused.contains($0.mediaId) }.map { ($0.sourcePath as NSString).lastPathComponent }
            return names.isEmpty ? .other(error.localizedDescription) : .refused(names)
        default: return .other(error.localizedDescription)
        }
    }

    private func reportDirectorTrace(_ trace: DirectorRunTrace, generation: Int, runID: UUID, started: Double, storage: ProjectStorage) async {
        if generation == montageGeneration && isMontageRunning && log.run?.runID == runID { log.run?.directorRun = trace }
        else { await log.addLate(trace, runID: runID, started: started, storage: storage) }
    }

    private func reportDirectorProgress(_ step: DirectorStep, generation: Int) {
        guard generation == montageGeneration, isMontageRunning else { return }
        switch step {
        case .call: break
        case .template(let id): montageStep = .template(id)
        case .materials(let media): montageStep = .materials(media)
        }
    }

    /// Returns when the running Generate has ended.
    func montageFinished() async { while let montageTask { await montageTask.value } }

    /// The film of `revisionID` without its shot at `index`, rendered; it becomes the current revision. Stops like a Generate.
    func removeShot(_ index: Int, from revisionID: UUID) async throws -> ProjectStorage.SavedMontageRevision {
        guard !isRunning, !isMontageRunning, !isMontageRendering, let snapshot = storage else { throw CancellationError() }
        isMontageRunning = true
        let generation = montageGeneration
        let work = Task { try await MontageRevisionWorkflow.removeShot(index, from: revisionID, storage: snapshot) }
        montageTask = Task { await withTaskCancellationHandler { _ = await work.result } onCancel: { work.cancel() } }
        let result = await work.result
        guard generation == montageGeneration else { throw CancellationError() }
        isMontageRunning = false; montageTask = nil
        let removed = try result.get()
        storage = removed.storage
        savedMontage = removed.revision
        return removed.revision
    }

    /// Undo of `removeShot`: the earlier revision is the current one again.
    func makeCurrent(_ revisionID: UUID) throws {
        guard let storage else { return }
        savedMontage = try storage.makeCurrent(revisionID)
    }

    /// The rendered movie of any revision, the current one or an earlier.
    func movieURL(_ revisionID: UUID) -> URL? { storage.flatMap { MontageRevisionWorkflow.movieURL(revisionID, storage: $0) } }

    /// Save: a copy of that movie where the user wants it.
    func saveMovie(_ revisionID: UUID, to destination: URL) async throws {
        guard let movie = movieURL(revisionID) else { throw MontageRevisionWorkflow.SaveCopyError.staleOutput }
        try await MontageRevisionWorkflow.copyMovie(movie, to: destination)
    }

    private func startMontageExport() {
        guard let storage, let revision = savedMontage, exportTask == nil else { return }
        let generation = montageGeneration
        montageError = nil
        montageStep = .rendering
        let revisionID = revision.manifest.revisionID
        let output = storage.root.appendingPathComponent(
            "montage/exports/\(revisionID.uuidString.lowercased()).mp4")
        let written = log.writing
        exportTask = Task {
            do {
                await written?.value
                _ = try await MontageRevisionWorkflow.exportRevision(storage: storage, revisionID: revisionID, to: output)
            } catch is CancellationError {
            } catch {
                if generation == montageGeneration { montageError = problem(of: error) }
            }
            if generation == montageGeneration {
                let run = await MontageRevisionWorkflow.revisionDiagnostic(storage: storage, revisionID: revisionID)
                guard generation == montageGeneration else { return }
                if let run, log.run?.revisionID == revisionID { log.run = run }
                exportTask = nil
            }
        }
    }

    /// The user's own track: analysed with MusicUnderstanding, then stored with its selection. No class. A failed
    /// analysis changes nothing.
    func chooseMusicTrack(_ url: URL) {
        guard !isRunning, !isMontageRunning, !isMontageRendering, let snapshot = storage else { return }
        isRunning = true
        errorMessage = nil
        let lease = SourceAccess.access(url)
        task = Task {
            defer { isRunning = false; task = nil; withExtendedLifetime(lease) {} }
            do {
                let analysis = try await MusicTrackAnalyzer.analyze(lease.url)
                let selection = MusicSelection(sourcePath: lease.url.standardizedFileURL.path, offset: 0,
                                               sourceAccess: try SourceAccess.reference(for: lease.url), origin: .user)
                let project = try await ProjectStorage.edited(snapshot) { try $0.saveMusic(selection, analysis: analysis) }
                storage = project
                musicSelection = selection
            } catch {
                if !(error is CancellationError) { errorMessage = "Music track: \(error.localizedDescription)" }
            }
        }
    }

    /// The cross next to the track: the own track (selection and analysis) is removed, the music is the library
    /// again. The track file itself is not touched.
    func clearMusicTrack() {
        guard !isRunning, !isMontageRunning, !isMontageRendering, let snapshot = storage, ownTrack != nil else { return }
        isRunning = true
        errorMessage = nil
        task = Task {
            defer { isRunning = false; task = nil }
            do {
                storage = try await ProjectStorage.edited(snapshot) { try $0.removeMusic() }
                musicSelection = nil
            } catch is CancellationError {
            } catch { errorMessage = error.localizedDescription }
        }
    }

    /// Registers dropped files at any time, also while others are analysed; `analyzeNewMedia` takes them in its next run.
    func register(_ sources: [URL]) async throws -> (found: Int, added: Int, skipped: Int, unreadable: [String]) {
        guard let snapshot = storage else { return (0, 0, 0, []) }
        let scopes = sources.map { SourceAccess.access($0) }
        defer { withExtendedLifetime(scopes) {} }
        let result = try await MediaImport.register(sources, storage: snapshot)
        if storage?.root == snapshot.root { pendingMedia = snapshot.pendingSources() }
        return result
    }

    /// Returns when no import, analysis or music job runs.
    func jobsFinished() async { while let task { await task.value } }

    /// «Analyze» (banner, Generate): registered files are analysed and the whole library is prepared; with none
    /// registered, the saved analysis is brought up to date (changed sources, missing preparation).
    func analyzeNewMedia() {
        guard !isRunning, !isMontageRunning, !isMontageRendering, let snapshot = storage else { return }
        if montageError == .analysis { montageError = nil }
        let pending = snapshot.pendingSources()
        guard !pending.isEmpty else { return analyzeMediaLibrary() }
        isRunning = true
        errorMessage = nil
        task = Task {
            var leases: [SourceAccess.Lease] = [], urls: [URL] = [], gone: [String] = []
            for item in pending {
                var reference: SourceAccess.Reference? = item.sourceAccess
                if let lease = try? SourceAccess.acquire(&reference, lastKnownPath: item.path) { leases.append(lease); urls.append(lease.url) }
                else { gone.append(item.path) }
            }
            defer { withExtendedLifetime(leases) {} }
            if urls.isEmpty { isRunning = false; task = nil; errorMessage = "The new files are no longer available." }
            else { await process(urls) }
            // Analysed, skipped and failed files leave the list; cancelled and not reached ones stay.
            let attempted = Set(rows.filter { $0.status != .waiting && $0.status != .analyzing }
                .map { ProjectStorage.canonicalPath($0.url.path) })
            let done = Set(pending.map { ProjectStorage.canonicalPath($0.path) }).intersection(attempted).union(gone.map(ProjectStorage.canonicalPath))
            try? await MediaImport.forget(done, storage: snapshot)
            refreshUnanalyzed()
        }
    }

    func refreshUnanalyzed() {
        unanalyzedTask?.cancel()
        unanalyzedTask = Task { await updateUnanalyzed() }
    }

    func updateUnanalyzed() async {
        guard let snapshot = storage else { unanalyzed = MediaImport.Unanalyzed(); return }
        let found = await MediaImport.unanalyzed(in: snapshot)
        guard !Task.isCancelled, storage?.root == snapshot.root else { return }
        pendingMedia = snapshot.pendingSources()
        if found != unanalyzed { unanalyzed = found }
    }

    /// Brings the analysis of the whole library up to date: changed sources, missing preparation.
    func analyzeMediaLibrary() {
        guard !isRunning, !isMontageRunning, !isMontageRendering, let snapshot = storage else { return }
        isRunning = true
        errorMessage = nil
        task = Task {
            defer { isRunning = false; task = nil; refreshUnanalyzed() }
            errorMessage = await analysis.update(snapshot) { storage = $0 }
        }
    }

    private func process(_ sources: [URL]) async {
        defer { isRunning = false; task = nil; refreshUnanalyzed() }
        guard let project = storage else { return }
        errorMessage = await analysis.add(sources, to: project) { storage = $0 }
    }

    func cancel() { task?.cancel() }
}
