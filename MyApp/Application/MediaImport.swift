import Foundation
import UniformTypeIdentifiers

/// Files on their way into a project: found among dropped files and folders, registered at once, analysed later.
nonisolated enum MediaImport {
    /// Media without analysis: files the user imported (registered only) and project media whose prepared analysis is
    /// missing or whose source changed.
    struct Unanalyzed: Sendable, Equatable {
        var pending = 0
        var indexed = 0
        var count: Int { pending + indexed }
    }

    /// An empty folder for files another program hands over: they wait there until `adopt`.
    static func folderForHanded() throws -> URL {
        let folder = ProjectFolders.handed.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// At the start: what a closed app left waiting.
    static func dropHanded() { try? FileManager.default.removeItem(at: ProjectFolders.handed) }

    /// Files that were handed over move into the project; they leave the Mac with it. The others stay where they are.
    @concurrent
    static func adopt(_ files: [URL], in project: URL) async -> [URL] {
        files.compactMap { file in
            guard file.path.hasPrefix(ProjectFolders.handed.path + "/") else { return file }
            let folder = project.appendingPathComponent(ProjectStorage.handedOver, isDirectory: true).appendingPathComponent(file.deletingLastPathComponent().lastPathComponent, isDirectory: true)
            let home = folder.appendingPathComponent(file.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: file, to: home)
                return home
            } catch { return nil }
        }
    }

    /// Photos and videos among dropped files and folders.
    @concurrent
    static func files(in sources: [URL]) async -> [URL] {
        let scopes = sources.map { SourceAccess.access($0) }
        defer { withExtendedLifetime(scopes) {} }
        return (try? expandedFiles(sources)) ?? []
    }

    @concurrent
    static func register(_ sources: [URL], storage: ProjectStorage) async throws
        -> (found: Int, added: Int, skipped: Int, unreadable: [String]) {
        let files = try expandedFiles(sources)
        var known = Set(storage.index.media.map { ProjectStorage.canonicalPath($0.sourcePath) })
        known.formUnion((storage.index.away ?? []).map { ProjectStorage.canonicalPath($0.sourcePath) })
        known.formUnion(storage.pendingSources().map { ProjectStorage.canonicalPath($0.path) })
        var fresh: [ProjectStorage.PendingSource] = []
        var skipped = 0, unreadable: [String] = []
        for url in files {
            try Task.checkCancellation()
            guard known.insert(ProjectStorage.canonicalPath(url.path)).inserted else { skipped += 1; continue }
            guard let reference = try? SourceAccess.reference(for: url) else { unreadable.append(url.lastPathComponent); continue }
            fresh.append(.init(path: url.standardizedFileURL.path, sourceAccess: reference))
        }
        if !fresh.isEmpty { try storage.addPending(fresh) }
        return (files.count, fresh.count, skipped, unreadable)
    }

    @concurrent
    static func forget(_ paths: Set<String>, storage: ProjectStorage) async throws {
        guard !paths.isEmpty else { return }
        try storage.removePending(canonicalPaths: paths)
    }

    /// Cheap, no hashing: registered files that are not in the index, project media without a prepared manifest, media
    /// whose sampled fingerprint differs from the analysed one. A source that cannot be opened is not counted:
    /// `ProjectAnalysisModel.dropMissing` takes care of it.
    @concurrent
    static func unanalyzed(in storage: ProjectStorage) async -> Unanalyzed {
        var found = Unanalyzed()
        let indexed = Set(storage.index.media.map { ProjectStorage.canonicalPath($0.sourcePath) })
        found.pending = storage.pendingSources().filter { !indexed.contains(ProjectStorage.canonicalPath($0.path)) }.count
        for entry in storage.index.media {
            if Task.isCancelled { break }
            var access = entry.sourceAccess
            guard let lease = try? SourceAccess.acquire(&access, lastKnownPath: entry.sourcePath) else { continue }
            let manifest = PreparedMediaAnalysis.directory(root: storage.root, entry.mediaId).appendingPathComponent("manifest.json")
            let changed = entry.fingerprint.map { (try? ProjectStorage.fingerprint(for: lease.url)) != $0 } ?? false
            if changed || !FileManager.default.fileExists(atPath: manifest.path) { found.indexed += 1 }
            withExtendedLifetime(lease) {}
        }
        return found
    }

    /// One row per file of an analysis; copies of the same bytes share their ID.
    @concurrent
    static func rows(_ sources: [URL], project: ProjectStorage) async throws -> [MediaAnalysisRun.Row] {
        let files = try expandedFiles(sources)
        var candidates: [UUID: URL] = [:], rows: [MediaAnalysisRun.Row] = []
        for url in files {
            try Task.checkCancellation()
            let path = url.resolvingSymlinksInPath().standardizedFileURL.path
            let existing = project.index.media.first { URL(fileURLWithPath:$0.sourcePath).resolvingSymlinksInPath().standardizedFileURL.path == path }
            do {
                let id = try existing?.mediaId ?? project.mediaId(for:url)
                if let previous = candidates[id] { try ProjectStorage.verifySameContent(previous, url) }
                else { candidates[id] = url }
                rows.append(.init(id: id, url: url, status: .waiting))
            } catch {
                try Task.checkCancellation()
                rows.append(.init(id: UUID(), url: url, status: .failed, error: error.localizedDescription))
            }
        }
        return rows
    }

    /// Media whose files do not open now.
    @concurrent
    static func unavailable(_ media: [ProjectStorage.MediaEntry]) async -> [UUID] {
        media.filter { !SourceAccess.isAvailable($0.sourceAccess, lastKnownPath: $0.sourcePath) }.map(\.mediaId)
    }

    private static func expandedFiles(_ sources: [URL]) throws -> [URL] {
        var files: [URL] = []
        for source in sources {
            try Task.checkCancellation()
            let values = try source.resourceValues(forKeys: [.isDirectoryKey])
            if values.isDirectory == true {
                let enumerator = FileManager.default.enumerator(
                    at: source, includingPropertiesForKeys: [.isRegularFileKey, .contentTypeKey],
                    options: [.skipsHiddenFiles]
                )
                while let file = enumerator?.nextObject() as? URL {
                    try Task.checkCancellation()
                    if isSupported(file) { files.append(file) }
                }
            } else if isSupported(source) {
                files.append(source)
            }
        }
        return Array(Set(files.map { $0.standardizedFileURL })).sorted { $0.path < $1.path }
    }

    private static func isSupported(_ url: URL) -> Bool {
        let type = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
            ?? UTType(filenameExtension: url.pathExtension)
        return type?.conforms(to: .image) == true || type?.conforms(to: .movie) == true
    }
}
