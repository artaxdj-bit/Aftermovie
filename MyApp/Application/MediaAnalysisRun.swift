import Foundation

/// Looks at the files of a project: cards, captions and Events of new and changed files, then the prepared frames of the
/// whole library. It holds the progress; the project itself belongs to `ProjectAnalysisModel`.
@MainActor @Observable final class MediaAnalysisRun {
    struct Row: Identifiable, Sendable {
        let id: UUID
        let url: URL
        var status: Status
        var error: String?
        enum Status: Sendable { case waiting, analyzing, analyzed, complete, failed }
    }
    private(set) var rows: [Row] = []
    private(set) var completedCount = 0
    /// How far the preparation is; `rows` say what each file is at.
    private(set) var preparedSourceCount = 0
    private(set) var preparationSourceTotal = 0
    private var hasFailures: Bool { rows.contains { $0.status == .failed } }
    @ObservationIgnored private let analyzer = MetadataAnalyzer()

    func preload() async { await analyzer.preload() }
    func clear() { rows = []; completedCount = 0 }

    /// Analyses the changed sources again and prepares the library. `save` gets the project; the answer is what went wrong.
    func update(_ snapshot: ProjectStorage, save: (ProjectStorage) -> Void) async -> String? {
        completedCount = 0
        rows = snapshot.index.media.map { Row(id:$0.mediaId,url:URL(fileURLWithPath:$0.sourcePath),status: .waiting) }
        return await SimilarityService.$operation.withValue(.init()) {
            var project = snapshot
            var begun = false
            do {
                project = try await ProjectStorage.edited(project) { try $0.beginAnalysis() }; begun = true
                for entry in project.index.media {
                    try Task.checkCancellation()
                    var access = entry.sourceAccess
                    let lease = try SourceAccess.acquire(&access,lastKnownPath:entry.sourcePath)
                    defer { withExtendedLifetime(lease) {} }

                    let changed = try await Self.sourceChanged(entry, at: lease.url)
                    if let row = rows.firstIndex(where: { $0.id == entry.mediaId }) { rows[row].status = changed ? .analyzing : .analyzed }
                    if changed {
                        do {
                            let output = try await analyzer.analyze(MediaItem(id:entry.mediaId,url:lease.url,fileName:lease.url.lastPathComponent))
                            project = try await Self.saveAnalysis(output:output,source:lease.url,storage:project,replacingChangedSource:true)
                        } catch let error as FastVLMRuntime.NotLoaded {
                            throw error
                        } catch {
                            try Task.checkCancellation()
                            fail(entry.mediaId, error.localizedDescription)
                        }
                    }
                    completedCount += 1
                }
                try await prepareReadable(&project)
                let failures = hasFailures
                project = try await ProjectStorage.edited(project) { try $0.finish(cancelled:false,hadFailures:failures) }; begun = false
                save(project)
                for row in rows.indices where rows[row].status != .failed { rows[row].status = .complete }
            } catch {
                if begun { project = (try? await ProjectStorage.edited(project) { try $0.finish(cancelled:Task.isCancelled,hadFailures:true) }) ?? project }
                save(project)
                return Task.isCancelled ? nil : error.localizedDescription
            }
            return nil
        }
    }

    /// Files with the same bytes share their ID and fail together.
    private func fail(_ id: UUID, _ reason: String) {
        for row in rows.indices where rows[row].id == id { rows[row].status = .failed; rows[row].error = reason }
    }

    /// Prepares the library without the files that failed: they leave the project, the others go on. Nothing readable is an
    /// error, and then the project keeps what it had.
    private func prepareReadable(_ project: inout ProjectStorage) async throws {
        try await dropFailed(&project)
        for (id, reason) in try await prepareMedia(Self.buildLibrary(storage: project)) {
            if !rows.contains(where: { $0.id == id }), let entry = project.index.media.first(where: { $0.mediaId == id }) {
                rows.append(Row(id: id, url: URL(fileURLWithPath: entry.sourcePath), status: .failed))
            }
            fail(id, reason)
        }
        try await dropFailed(&project)
    }
    private func dropFailed(_ project: inout ProjectStorage) async throws {
        let rows = rows.filter { $0.status == .failed }, read = Set(self.rows.filter { $0.status != .failed }.map(\.id))
        let failed = Set(rows.map(\.id)).subtracting(read)
        guard project.index.media.contains(where: { !failed.contains($0.mediaId) }) else {
            throw UnreadableMedia(reasons: Dictionary(grouping: rows, by: { $0.error ?? "" }).mapValues { $0.map(\.url.lastPathComponent) })
        }
        project = try await ProjectStorage.edited(project) { try $0.removeMedia(failed) }
    }
    private struct UnreadableMedia: LocalizedError {
        /// Names of the files by reason.
        let reasons: [String: [String]]
        var errorDescription: String? {
            "None of the files could be read.\n" + reasons.sorted { $0.value[0] < $1.value[0] }.map { "\($0.value.joined(separator: ", ")): \($0.key)" }.joined(separator: "\n")
        }
    }

    private func prepareMedia(_ library: DirectorLibrarySnapshot) async throws -> [UUID: String] {
        preparedSourceCount = 0
        preparationSourceTotal = library.representation.media.count
        return try await PreparedMediaAnalysis.prepare(library: library, progress: { [weak self] event in
            if case .complete = event { await self?.countPrepared() }
        })
    }
    private func countPrepared() { preparedSourceCount += 1 }

    /// Analyses new files, then prepares the library. `save` gets the project after every file; the answer is what went wrong.
    func add(_ sources: [URL], to opened: ProjectStorage, save: (ProjectStorage) -> Void) async -> String? {
        if SimilarityService.operation == nil {
            return await SimilarityService.$operation.withValue(SimilarityService.Operation()) { await add(sources, to: opened, save: save) }
        }
        let scopes = sources.map { SourceAccess.access($0) }
        defer { withExtendedLifetime(scopes) {} }
        var project = opened
        var didBeginAnalysis = false
        do {
            rows = try await MediaImport.rows(sources, project: project)
            try Task.checkCancellation()
            completedCount = 0
            guard !rows.isEmpty else { return "No supported media found." }
            project = try await ProjectStorage.edited(project) { try $0.beginAnalysis() }
            didBeginAnalysis = true
            var seen = Set<UUID>()
            // Two files in flight: while FastVLM captions file N (it serializes its own requests), the other analyzers
            // already run on file N+1. Results are saved in row order. A VIDEO's Events start as soon as its card is
            // saved and run alongside; preparation then reads them from the Event cache.
            var ahead: (index: Int, task: Task<MediaAnalysisOutput, any Error>)?
            var events: [Task<Void, Never>] = []
            defer { ahead?.task.cancel(); events.forEach { $0.cancel() } }
            func analysis(_ index: Int) -> Task<MediaAnalysisOutput, any Error> {
                let item = MediaItem(id: rows[index].id, url: rows[index].url, fileName: rows[index].url.lastPathComponent)
                return Task { [analyzer] in try await analyzer.analyze(item) }
            }
            for index in rows.indices {
                if Task.isCancelled { break }
                if rows[index].status == .failed { completedCount += 1; continue }
                let id = rows[index].id
                let url = rows[index].url
                let existing = project.index.media.first { $0.mediaId == id }

                let changed: Bool
                if let existing { changed = try await Self.sourceChanged(existing, at: url) }
                else { changed = false }
                if (existing != nil && !changed) || !seen.insert(id).inserted {
                    rows[index].status = .analyzed
                    save(project)
                    completedCount += 1
                    continue
                }
                rows[index].status = .analyzing
                var output: MediaAnalysisOutput?
                let current: Task<MediaAnalysisOutput, any Error>
                if let prefetched = ahead, prefetched.index == index { current = prefetched.task }
                else { current = analysis(index) }
                ahead = nil
                // The next row starts now unless it is already analysed or repeats a row of this run (both decided at
                // its turn, as before).
                let next = index + 1
                if rows.indices.contains(next), rows[next].status != .failed, !seen.contains(rows[next].id),
                   !project.index.media.contains(where: { $0.mediaId == rows[next].id }) {
                    rows[next].status = .analyzing
                    ahead = (next, analysis(next))
                }
                do {
                    output = try await withTaskCancellationHandler { try await current.value } onCancel: { current.cancel() }
                    try Task.checkCancellation()
                } catch is CancellationError {
                    break
                } catch let error as FastVLMRuntime.NotLoaded {
                    // It is not about this file.
                    throw error
                } catch {
                    // A copy of the same bytes further down gets its own try.
                    rows[index].status = .failed; rows[index].error = error.localizedDescription
                    seen.remove(id)
                }
                if let output {
                    project = try await Self.saveAnalysis(output:output,source:url,storage:project,replacingChangedSource:changed)
                    rows[index].status = .analyzed
                    if output.card.kind == .video, let library = try? await Self.buildLibrary(storage: project) {
                        events.append(Task { await Self.prepareEvents(output.card.id, library: library) })
                    }
                }
                save(project)
                completedCount += 1
            }
            for task in events where !Task.isCancelled {
                await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            }
            if !Task.isCancelled { try await prepareReadable(&project) }
            let cancelled = Task.isCancelled, importHadFailures = hasFailures
            project = try await ProjectStorage.edited(project) { try $0.finish(cancelled: cancelled, hadFailures: importHadFailures) }
            save(project)
            if !cancelled { for row in rows.indices where rows[row].status != .failed { rows[row].status = .complete; rows[row].error = nil } }
        } catch {
            let operationError = error
            if operationError is CancellationError {
                if didBeginAnalysis {
                    do {
                        let failed = hasFailures
                        project = try await ProjectStorage.edited(project) { try $0.finish(cancelled: true, hadFailures: failed) }
                        save(project)
                    } catch {
                        project = (try? await ProjectStorage.edited(project) { $0.failAnalysis() }) ?? project
                        save(project)
                        return error.localizedDescription
                    }
                }
                return nil
            }
            if didBeginAnalysis {
                project = (try? await ProjectStorage.edited(project) { $0.failAnalysis() }) ?? project
            }
            save(project)
            return operationError.localizedDescription
        }
        return nil
    }

    @concurrent
    private static func buildLibrary(storage: ProjectStorage) async throws -> DirectorLibrarySnapshot {
        try DirectorLibrarySnapshot.build(storage: storage)
    }

    /// VIDEO Events of one analysed card, written to the Event cache that preparation reads. A failure is left to
    /// preparation, which runs the same analysis again and reports it.
    @concurrent
    private static func prepareEvents(_ id: UUID, library: DirectorLibrarySnapshot) async {
        guard let media = library.representation.media.first(where: { $0.card.id == id }) else { return }
        _ = try? await VideoEventService.analyze(library: library, media: media, alias: media.card.fileName,
            cacheDirectory: library.root.appendingPathComponent("cache/video-events"))
    }

    @concurrent
    private static func sourceChanged(_ entry: ProjectStorage.MediaEntry, at url: URL) async throws -> Bool {
        try ProjectStorage.fingerprint(for: url) != entry.fingerprint ||
            SimilarityService.fullDigest(url) != entry.analysisDigest
    }

    /// The caller owns the UI snapshot; only a local storage value is mutated here.
    @concurrent
    private static func saveAnalysis(output: MediaAnalysisOutput, source: URL,
                                     storage snapshot: ProjectStorage, replacingChangedSource: Bool = false) async throws -> ProjectStorage {
        #if DEBUG
        precondition(!Thread.isMainThread, "Analysis persistence must stay off the UI executor")
        #endif
        var storage = snapshot
        try storage.save(output: output, source: source, replacingChangedSource:replacingChangedSource)
        return storage
    }
}

nonisolated extension ProjectStorage {
    /// The project with a change made to it, off the main thread.
    @concurrent
    static func edited(_ snapshot: ProjectStorage,
                       edit: @Sendable (inout ProjectStorage) throws -> Void) async throws -> ProjectStorage {
        #if DEBUG
        precondition(!Thread.isMainThread, "Import persistence must stay off the UI executor")
        #endif
        var project = snapshot
        try edit(&project)
        return project
    }
}
