import CryptoKit
import Foundation
import Synchronization
import UniformTypeIdentifiers

/// Project-level disk contract. Source media stays outside the project.
nonisolated struct ProjectStorage: Sendable {
    struct Manifest: Codable, Sendable {
        let projectId: UUID
        let name: String
        var formatVersion: Int
        let createdAt: Date
        var updatedAt: Date
        var mediaCount: Int
        let mediaIndex: String
        var mediaAnalysisState: String?
        var projectProcessingState: String
    }

    struct MediaIndex: Codable, Sendable {
        var media: [MediaEntry]
        /// Media of a disk that is not connected, with everything saved about them; they come back with the disk.
        var away: [MediaEntry]? = nil
    }

    struct MediaEntry: Codable, Sendable {
        let mediaId: UUID
        var sourcePath: String
        var sourceAccess: SourceAccess.Reference? = nil
        let mediaType: MediaKind
        let card: String
        var fingerprint: String?
        let temporal: String?
        let segments: String?
        let analysisDigest: String
    }

    // All instances for a canonical root share one recursive I/O lock. Weak entries
    // avoid keeping closed projects alive. No lock file or persistence schema change.
    private struct WeakLock: Sendable { weak var value: NSRecursiveLock? }
    private static let locks = Mutex<[String: WeakLock]>([:])
    private static let activeImports = Mutex<[String: UUID]>([:])
    private static func lock(for root: URL) -> NSRecursiveLock {
        let key = root.resolvingSymlinksInPath().standardizedFileURL.path
        return locks.withLock { entries in
            if let existing = entries[key]?.value { return existing }
            entries = entries.filter { $0.value.value != nil }
            let lock = NSRecursiveLock()
            entries[key] = WeakLock(value: lock)
            return lock
        }
    }

    let root: URL
    private let ioLock: NSRecursiveLock
    private var persistenceStamp: [String]? = nil
    private var musicSelectionStamp: String? = nil
    private var analysisOwner: UUID? = nil

    /// Persisted payload paths belong to this project, including through symlinks.
    /// Source paths/bookmarks deliberately do not use this check: they are external.
    static func payloadURL(in root: URL, _ path: String) throws -> URL {
        guard !path.isEmpty, !path.hasPrefix("/"),
              !path.split(separator: "/").contains("..") else { throw ProjectError.invalidPayloadPath }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        // resolvingSymlinksInPath alone does not resolve a parent symlink when
        // the leaf has not been created yet. Resolve the nearest existing ancestor.
        var ancestor = base.appendingPathComponent(path).standardizedFileURL
        var suffix: [String] = []
        while !FileManager.default.fileExists(atPath: ancestor.path) {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: ancestor.path)) == nil else {
                throw ProjectError.invalidPayloadPath // dangling payload symlink
            }
            suffix.append(ancestor.lastPathComponent)
            let parent = ancestor.deletingLastPathComponent()
            guard parent != ancestor else { throw ProjectError.invalidPayloadPath }
            ancestor = parent
        }
        var url = ancestor.resolvingSymlinksInPath().standardizedFileURL
        for component in suffix.reversed() { url.appendPathComponent(component) }
        guard url.path.hasPrefix(base.path + "/") else { throw ProjectError.invalidPayloadPath }
        return url
    }

    func payloadURL(_ path: String) throws -> URL { try Self.payloadURL(in: root, path) }

    private func diskStamp() throws -> [String] {
        try ["project.json", manifest.mediaIndex].map {
            try Self.fileStamp(payloadURL($0)) ?? "missing"
        }
    }

    private static func fileStamp(_ url: URL) throws -> String? {
        do { return sha256(try Data(contentsOf: url)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    private func checkPersistenceStamp() throws {
        if let persistenceStamp, try diskStamp() != persistenceStamp {
            throw ProjectError.concurrentModification
        }
    }
    private(set) var manifest: Manifest
    private(set) var index = MediaIndex(media: [])
    private static let montageCurrentPath = "montage/current.json"
    private static let musicSelectionPath = "music/selection.json"
    private static let musicAnalysisPath = "music/analysis.json"
    func musicSelection() throws -> MusicSelection? {
        let url = try payloadURL(Self.musicSelectionPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Self.decoder().decode(MusicSelection.self, from: Data(contentsOf: url))
    }

    mutating func acquireMedia(_ id: UUID) throws -> SourceAccess.Lease {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        guard let position = index.media.firstIndex(where: { $0.mediaId == id }) else {
            throw ProjectError.mediaMissing
        }
        var reference = index.media[position].sourceAccess
        let lease = try SourceAccess.acquire(&reference, lastKnownPath: index.media[position].sourcePath)
        if reference?.bookmark != index.media[position].sourceAccess?.bookmark {
            var next = index
            next.media[position].sourceAccess = reference
            try persist(manifest: manifest, index: next)
        }
        return lease
    }

    mutating func acquireMusic() throws -> (MusicSelection, SourceAccess.Lease)? {
        guard var selection = try musicSelection() else { return nil }
        let before = selection.sourceAccess?.bookmark
        let lease = try SourceAccess.acquire(&selection.sourceAccess, lastKnownPath: selection.sourcePath)
        if before != selection.sourceAccess?.bookmark { try saveMusicSelection(selection) }
        return (selection, lease)
    }

    func musicDependency() throws -> MontageMusicDependency? {
        guard let selection = try musicSelection() else { return nil }
        var reference = selection.sourceAccess
        let lease = try SourceAccess.acquire(&reference, lastKnownPath: selection.sourcePath)
        let revision = try Self.musicRevision(for: lease.url)
        let analysis = try musicAnalysis(for: selection)
        return MontageMusicDependency(selection: selection, sourceRevision: revision,
            analysisSHA256: try analysis.map { Self.sha256(try Self.encode($0)) })
    }

    func isMusicCurrent(for manifest: MontageRevisionManifest) throws -> Bool {
        guard manifest.musicDependencyCaptured == true else { return false }
        let current = try musicDependency()
        if let frozen = manifest.musicDependency { return frozen.matches(current) }
        return current == nil
    }

    func areSourceDependenciesCurrent(for manifest: MontageRevisionManifest) -> Bool {
        manifest.sourceDependencies.allSatisfy { dependency in
            guard let entry = index.media.first(where: { $0.mediaId == dependency.mediaID }),
                  entry.fingerprint == dependency.fingerprint else { return false }
            var reference = entry.sourceAccess
            guard let lease = try? SourceAccess.acquire(&reference, lastKnownPath: entry.sourcePath) else {
                return false
            }
            defer { withExtendedLifetime(lease) {} }
            return (try? Self.fingerprint(for:lease.url)) == dependency.fingerprint &&
                (dependency.contentDigest.map { (try? SimilarityService.fullDigest(lease.url)) == $0 } ?? true)
        }
    }

    mutating func acquireMusic(for dependency: MontageMusicDependency?) throws -> (MusicSelection, SourceAccess.Lease)? {
        guard let dependency else { return nil }
        guard dependency.matches(try musicDependency()), let access = try acquireMusic(),
              try Self.musicRevision(for: access.1.url) == dependency.sourceRevision else {
            throw MontageError.invalidDependencies
        }
        return (dependency.selection, access.1)
    }

    func musicAnalysis(for selection: MusicSelection) throws -> MusicAnalysis? {
        let url = try payloadURL(Self.musicAnalysisPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        let header = try Self.decoder().decode(MusicAnalysis.Header.self, from: data)
        guard header.schemaVersion == MusicAnalysis.currentSchemaVersion,
              header.producerRevision.map(MusicAnalysis.readableProducerRevisions.contains) == true else { return nil }
        let value = try Self.decoder().decode(MusicAnalysis.self, from: data)
        var reference = selection.sourceAccess
        let lease = try? SourceAccess.acquire(&reference, lastKnownPath: selection.sourcePath)
        defer { withExtendedLifetime(lease) {} }
        guard value.sourceRevision == (try? lease.map { try Self.musicRevision(for: $0.url) })
        else { return nil }
        return value
    }

    mutating func saveMusicSelection(_ selection: MusicSelection) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        guard try Self.fileStamp(payloadURL(Self.musicSelectionPath)) == musicSelectionStamp else {
            throw ProjectError.concurrentModification
        }
        try FileManager.default.createDirectory(at: try payloadURL("music"),
                                                withIntermediateDirectories: true)
        let data = try Self.encode(selection)
        try write(data, to: Self.musicSelectionPath)
        musicSelectionStamp = Self.sha256(data)
    }

    /// A track: its analysis, then the selection that makes it current, under one lock.
    mutating func saveMusic(_ selection: MusicSelection, analysis: MusicAnalysis) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        guard try Self.fileStamp(payloadURL(Self.musicSelectionPath)) == musicSelectionStamp else {
            throw ProjectError.concurrentModification
        }
        try FileManager.default.createDirectory(at: try payloadURL("music"), withIntermediateDirectories: true)
        try write(try Self.encode(analysis), to: Self.musicAnalysisPath)
        let data = try Self.encode(selection)
        try write(data, to: Self.musicSelectionPath)
        musicSelectionStamp = Self.sha256(data)
    }

    /// No music: the selection and its analysis are removed; the track itself is never touched.
    mutating func removeMusic() throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        guard try Self.fileStamp(payloadURL(Self.musicSelectionPath)) == musicSelectionStamp else {
            throw ProjectError.concurrentModification
        }
        for path in [Self.musicSelectionPath, Self.musicAnalysisPath] { try removeFile(path) }
        musicSelectionStamp = nil
    }

    private func removeFile(_ path: String) throws {
        let url = try payloadURL(path)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }

    nonisolated static func musicRevision(for url: URL) throws -> MusicAnalysis.SourceRevision {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              let date = attributes[.modificationDate] as? Date else { throw ProjectError.mediaMissing }
        return .init(byteCount: size,
                     modificationTimeNanoseconds: Int64((date.timeIntervalSince1970 * 1_000_000_000).rounded()),
                     fingerprint: try fingerprint(for: url))
    }

    private struct MontagePointer: Codable {
        let schemaVersion: Int
        let revisionID: UUID
    }

    struct SavedMontageRevision: Sendable {
        let manifest: MontageRevisionManifest
        let intent: EditIntent
        let plan: TimelinePlan
    }

    init(creating name: String, in projectsRoot: URL) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":") else {
            throw ProjectError.invalidName
        }
        root = URL(fileURLWithPath: projectsRoot.resolvingSymlinksInPath().standardizedFileURL.appendingPathComponent(name).path, isDirectory: true)
        let lock = Self.lock(for: root)
        ioLock = lock
        lock.lock()
        defer { lock.unlock() }
        guard !FileManager.default.fileExists(atPath: root.path) else { throw ProjectError.alreadyExists }
        let now = Date()
        let projectId = UUID()
        manifest = Manifest(
            projectId: projectId, name: name, formatVersion: 2, createdAt: now, updatedAt: now,
            mediaCount: 0, mediaIndex: "media/index.json",
            mediaAnalysisState: "empty", projectProcessingState: "awaitingMediaAnalysis"
        )
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("media/cards"), withIntermediateDirectories: true)
        try persist()
    }

    init(opening url: URL, recoverDerivedState: Bool = true) throws {
        root = URL(fileURLWithPath: url.resolvingSymlinksInPath().standardizedFileURL.path, isDirectory: true)
        let lock = Self.lock(for: root)
        ioLock = lock
        lock.lock()
        defer { lock.unlock() }
        let decoder = Self.decoder()
        manifest = try decoder.decode(Manifest.self, from: Data(contentsOf: Self.payloadURL(in: root, "project.json")))
        index = try decoder.decode(MediaIndex.self, from: Data(contentsOf: Self.payloadURL(in: root, manifest.mediaIndex)))
        persistenceStamp = try diskStamp()
        musicSelectionStamp = try Self.fileStamp(payloadURL(Self.musicSelectionPath))
        // Director snapshots read persisted inputs without recovery or projection writes.
        guard recoverDerivedState else { return }
        if manifest.mediaAnalysisState == "running",
           !Self.activeImports.withLock({ $0[root.path] != nil }) {
            // No import task survives process termination.
            failAnalysis()
        } else if manifest.mediaCount != index.media.count {
            manifest.mediaCount = index.media.count
            try? persist()
        }
        // A torn pointer can be rebuilt from complete, hash-checked revisions.
        // A future schema is deliberately left untouched for a newer app.
        do { try recoverMontagePointerIfNeeded() }
        catch MontageError.unsupportedSchema { }
    }

    /// Moves the complete project folder to Trash. Source media is never part of project storage.
    @discardableResult
    static func moveToTrash(at url: URL) throws -> URL? {
        // Deletion needs source ownership, not a readable analysis schema.
        struct DeletionManifest: Decodable { let mediaIndex: String }
        struct Source: Decodable {
            let sourcePath: String
            let sourceAccess: SourceAccess.Reference?
        }
        struct Sources: Decodable { let media: [Source] }
        let folder = url.resolvingSymlinksInPath().standardizedFileURL
        let manifest = try decoder().decode(DeletionManifest.self, from: Data(contentsOf: payloadURL(in: folder, "project.json")))
        let index = try decoder().decode(Sources.self, from: Data(contentsOf: payloadURL(in: folder, manifest.mediaIndex)))
        let prefix = folder.path + "/"
        func isInsideProject(_ access: SourceAccess.Reference?, path: String) -> Bool {
            var reference = access
            let lease = try? SourceAccess.acquire(&reference, lastKnownPath: path)
            defer { withExtendedLifetime(lease) {} }
            let resolved = lease?.url ?? URL(fileURLWithPath: path)
            let source = resolved.resolvingSymlinksInPath().standardizedFileURL.path
            return source == folder.path || source.hasPrefix(prefix) && !source.hasPrefix(prefix + handedOver + "/")
        }
        guard !index.media.contains(where: {
            isInsideProject($0.sourceAccess, path: $0.sourcePath)
        }) else { throw ProjectError.sourceMediaInsideProject }
        // Generated MP4s are owned project artifacts, not user sources. Check actual
        // source references (including music), never the extension of storage files.
        let musicURL = try payloadURL(in: folder, "music/selection.json")
        if FileManager.default.fileExists(atPath: musicURL.path) {
            let music = try decoder().decode(Source.self, from: Data(contentsOf: musicURL))
            guard !isInsideProject(music.sourceAccess, path: music.sourcePath) else {
                throw ProjectError.sourceMediaInsideProject
            }
        }
        var destination: NSURL?
        try FileManager.default.trashItem(at: folder, resultingItemURL: &destination)
        return destination as URL?
    }

    func resolvedMediaCard(for id: UUID) throws -> MediaCard {
        guard let entry = index.media.first(where: { $0.mediaId == id }) else { throw ProjectError.mediaMissing }
        let card = try Self.decoder().decode(MediaCard.self, from: Data(contentsOf: payloadURL(entry.card)))
        return card
    }

    func savedTemporalAnalysis(for id: UUID) throws -> VideoTemporalAnalysis? {
        guard let entry = index.media.first(where: { $0.mediaId == id }) else {
            throw ProjectError.mediaMissing
        }
        guard let path = entry.temporal else { return nil }
        let value = try Self.decoder().decode(
            VideoTemporalAnalysis.self, from: Data(contentsOf: payloadURL(path))
        )
        return value.schemaVersion == VideoTemporalAnalysis.schemaVersion && sourceMatches(value.sourceRevision, entry: entry) ? value : nil
    }

    func savedSegmentEditingFeatures(for id: UUID) throws -> SegmentEditingFeatures? {
        guard let entry = index.media.first(where: { $0.mediaId == id }) else {
            throw ProjectError.mediaMissing
        }
        guard let path = entry.segments else { return nil }
        let value = try Self.decoder().decode(
            SegmentEditingFeatures.self, from: Data(contentsOf: payloadURL(path))
        )
        guard value.schemaVersion == SegmentEditingFeatures.schemaVersion,
              sourceMatches(value.sourceRevision, entry: entry) else { return nil }
        return value
    }

    private func sourceMatches(_ revision: VideoTemporalAnalysis.SourceRevision,
                               entry: MediaEntry) -> Bool {
        var reference = entry.sourceAccess
        guard let lease = try? SourceAccess.acquire(&reference, lastKnownPath: entry.sourcePath),
              let attributes = try? FileManager.default.attributesOfItem(atPath: lease.url.path),
              let size = (attributes[.size] as? NSNumber)?.int64Value,
              size == revision.byteCount,
              let savedDate = revision.modificationDate,
              let currentDate = attributes[.modificationDate] as? Date,
              abs(savedDate.timeIntervalSince(currentDate)) < 1,
              let fingerprint = entry.fingerprint,
              (try? Self.fingerprint(for: lease.url)) == fingerprint
        else { return false }
        defer { withExtendedLifetime(lease) {} }
        return (try? SimilarityService.fullDigest(lease.url)) == revision.contentDigest
    }

    /// Returns nil for a project that has never stored a montage revision.
    func currentMontageRevision() throws -> SavedMontageRevision? {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard let pointer = try readMontagePointer() else { return nil }
        return try readMontageRevision(id: pointer.revisionID)
    }

    /// A render that was cut short leaves the current revision without a film: the last one before it that has a film becomes current.
    func latestFilm() throws -> SavedMontageRevision? {
        var revision = try currentMontageRevision()
        while let id = revision?.manifest.revisionID, MontageRevisionWorkflow.movieURL(id, storage: self) == nil {
            guard let parent = revision?.manifest.parentRevisionID else { return nil }
            revision = try? montageRevision(id: parent)
        }
        return try (revision?.manifest.revisionID).map(makeCurrent)
    }

    /// Makes a saved revision the current one again.
    func makeCurrent(_ id: UUID) throws -> SavedMontageRevision {
        ioLock.lock()
        defer { ioLock.unlock() }
        let revision = try readMontageRevision(id: id)
        try write(MontagePointer(schemaVersion: 1, revisionID: id), to: Self.montageCurrentPath)
        return revision
    }

    func montageRevision(id: UUID) throws -> SavedMontageRevision {
        try readMontageRevision(id: id)
    }

    /// Commit a completed render only while its revision and source/music inputs
    /// are still current. Shares the project lock with revision publication.
    func publishMontageExport(_ staged: URL, revisionID: UUID) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try Task.checkCancellation()
        let current = try ProjectStorage(opening: root, recoverDerivedState: false)
        guard current.manifest.projectId == manifest.projectId,
              let revision = try current.currentMontageRevision(), revision.manifest.revisionID == revisionID,
              try current.isMusicCurrent(for: revision.manifest) else { throw MontageError.invalidDependencies }
        let validSources = current.areSourceDependenciesCurrent(for: revision.manifest)
        try Task.checkCancellation()
        guard validSources else { throw MontageError.invalidDependencies }
        let target = try current.payloadURL("montage/exports/\(revisionID.uuidString.lowercased()).mp4")
        guard staged.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == target.deletingLastPathComponent(),
              staged.resolvingSymlinksInPath().standardizedFileURL != target else { throw ProjectError.invalidPayloadPath }
        if FileManager.default.fileExists(atPath: target.path) {
            _ = try FileManager.default.replaceItemAt(target, withItemAt: staged)
        } else {
            try FileManager.default.moveItem(at: staged, to: target)
        }
    }

    /// Publishes complete immutable payloads before changing the current pointer.
    @discardableResult
    func saveMontageRevision(
        intent: EditIntent, plan: TimelinePlan,
        sourceDependencies: [MontageSourceDependency],
        configDependencies: [MontageConfigDependency],
        musicDependency: MontageMusicDependency? = nil
    ) throws -> MontageRevisionManifest {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        try Task.checkCancellation()
        var parentID = try readMontagePointer()?.revisionID
        if let id = parentID {
            // A parent this engine cannot read (an earlier engine's plan, an undecodable payload) counts as absent.
            do { _ = try readMontageRevision(id: id) } catch {
                parentID = nil
                print("Montage revision: parent \(id.uuidString.lowercased()) unreadable (\(error)); saved without parent"); fflush(stdout)
            }
        }
        guard TimelinePlan.supports(schemaVersion: plan.schemaVersion),
              plan.request.schemaVersion == MontageRequest.currentSchemaVersion,
              plan.request.intent == intent,
              plan.validate().isValid,
              Self.constraintsAreValid(intent.constraints, in: plan)
        else { throw MontageError.invalidPlan }
        let currentMusic = try self.musicDependency()
        guard (musicDependency == nil && currentMusic == nil) ||
              musicDependency?.matches(currentMusic) == true else { throw MontageError.invalidDependencies }
        let used = Set(plan.renderSources.map { $0.mediaID })
        let provided = Set(sourceDependencies.map { $0.mediaID })
        guard sourceDependencies.count == provided.count, used == provided,
              sourceDependencies.allSatisfy({ dependency in
                  index.media.contains { $0.mediaId == dependency.mediaID &&
                      $0.fingerprint == dependency.fingerprint }
              }), plan.renderSources.allSatisfy({ source in
                  index.media.contains { $0.mediaId == source.mediaID && $0.mediaType == source.kind }
              }) else { throw MontageError.invalidDependencies }
        let intentData = try Self.encode(intent)
        let planData = try Self.encode(plan)
        let revision = MontageRevisionManifest(
            schemaVersion: MontageRevisionManifest.currentSchemaVersion,
            revisionID: UUID(), parentRevisionID: parentID,
            createdAt: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970)),
            sourceDependencies: sourceDependencies, configDependencies: configDependencies,
            musicDependencyCaptured: true,
            musicDependency: musicDependency,
            intentSHA256: Self.sha256(intentData), planSHA256: Self.sha256(planData)
        )
        let manifestData = try Self.encode(revision)
        let directory = try montageRevisionDirectory(id: revision.revisionID)
        guard !FileManager.default.fileExists(atPath: directory.path) else {
            throw MontageError.corruptRevision
        }
        try FileManager.default.createDirectory(
            at: try payloadURL("montage/revisions"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: directory) } }
        try write(intentData, to: "montage/revisions/\(revision.revisionID.uuidString.lowercased())/intent.json")
        try Task.checkCancellation()
        try write(planData, to: "montage/revisions/\(revision.revisionID.uuidString.lowercased())/plan.json")
        try Task.checkCancellation()
        try write(manifestData, to: "montage/revisions/\(revision.revisionID.uuidString.lowercased())/manifest.json")
        try Task.checkCancellation()
        // Verify what is on disk before publishing the pointer.
        _ = try readMontageRevision(id: revision.revisionID)
        try write(MontagePointer(schemaVersion: 1, revisionID: revision.revisionID),
                  to: Self.montageCurrentPath)
        published = true
        return revision
    }

    // Disposable diagnostics live outside immutable revisions and never affect current pointer recovery.
    func saveRunDiagnostic(_ run: MontageRunDiagnostic) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        // Export may legitimately persist bookmarks after the planning snapshot was built.
        // Run sidecars do not mutate media/index state; require project identity, not its old stamp.
        let currentManifest = try Self.decoder().decode(Manifest.self,
            from: Data(contentsOf: Self.payloadURL(in: root, "project.json")))
        guard currentManifest.projectId == manifest.projectId else { throw ProjectError.concurrentModification }
        let id = run.revisionID
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let folder = try payloadURL("diagnostics/montage")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let history = try payloadURL("diagnostics/montage/runs")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let historyPath = try payloadURL("diagnostics/montage/runs/\(run.runID.uuidString.lowercased()).json")
        let path = try id.map { try payloadURL("diagnostics/montage/\($0.uuidString.lowercased()).json") } ?? historyPath
        let data = try encoder.encode(run)
        try data.write(to: historyPath, options: .atomic)
        if path != historyPath { try data.write(to: path, options: .atomic) }
    }

    /// Read-modify-write under the same root lock: late director telemetry and
    /// Renderer completion must preserve each other's fields in the run sidecar.
    @discardableResult
    func updateRunDiagnostic(id: UUID, _ edit: (inout MontageRunDiagnostic) -> Void) throws -> MontageRunDiagnostic? {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard var run = try diagnosticRun(id: id) else { return nil }
        edit(&run)
        try saveRunDiagnostic(run)
        return run
    }

    func diagnosticRun(id: UUID) throws -> MontageRunDiagnostic? {
        let url = try payloadURL("diagnostics/montage/runs/\(id.uuidString.lowercased()).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let run = try decoder.decode(MontageRunDiagnostic.self, from: Data(contentsOf: url))
        guard run.runID == id, run.schemaVersion == 1 else { throw MontageError.corruptRevision }
        return run
    }

    /// Developer displays the latest run. Older full plans stay on disk rather than
    /// accumulating in editor memory. Timestamps remain authoritative, not file mtimes.
    func latestRunDiagnostic() throws -> MontageRunDiagnostic? {
        struct Header: Decodable { let schemaVersion: Int; let runID: UUID; let startedAt: Date }
        let directory = try payloadURL("diagnostics/montage/runs")
        guard FileManager.default.fileExists(atPath: directory.path) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        var latest: (url: URL, header: Header)?
        for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            where url.pathExtension == "json" {
            try Task.checkCancellation()
            let owned = try payloadURL("diagnostics/montage/runs/" + url.lastPathComponent)
            let header = try decoder.decode(Header.self, from: Data(contentsOf: owned, options: .mappedIfSafe))
            guard header.schemaVersion == 1 else { throw MontageError.corruptRevision }
            if latest == nil || latest!.header.startedAt < header.startedAt ||
                (latest!.header.startedAt == header.startedAt && latest!.header.runID.uuidString < header.runID.uuidString) {
                latest = (owned, header)
            }
        }
        guard let latest else { return nil }
        return try decoder.decode(MontageRunDiagnostic.self, from: Data(contentsOf: latest.url))
    }

    func runDiagnostic(for id: UUID) throws -> MontageRunDiagnostic? {
        let url = try payloadURL("diagnostics/montage/\(id.uuidString.lowercased()).json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let run = try decoder.decode(MontageRunDiagnostic.self, from: Data(contentsOf: url))
        guard run.schemaVersion == 1, run.revisionID == id else { throw MontageError.corruptRevision }
        return run
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func constraintsAreValid(_ constraints: UserConstraint?, in plan: TimelinePlan) -> Bool {
        guard let constraints else { return true }
        let used = Set(plan.renderSources.map { $0.mediaID })
        guard Set(constraints.pinnedSourceIDs).isSubset(of: used),
              Set(constraints.excludedSourceIDs).isDisjoint(with: used),
              Set(constraints.pinnedSourceIDs).isDisjoint(with: Set(constraints.excludedSourceIDs)),
              Set(constraints.lockedRanges.map(\.itemIndex)).count == constraints.lockedRanges.count else { return false }
        return constraints.lockedRanges.allSatisfy { lock in
            plan.items.indices.contains(lock.itemIndex) &&
            plan.items[lock.itemIndex].id == lock.itemID &&
            plan.items[lock.itemIndex].source.mediaID == lock.sourceID &&
            plan.items[lock.itemIndex].timelineRange == lock.timelineRange &&
            plan.items[lock.itemIndex].sourceRange == lock.sourceRange
        }
    }

    private func montageRevisionDirectory(id: UUID) throws -> URL {
        try payloadURL("montage/revisions/\(id.uuidString.lowercased())")
    }

    private func readMontagePointer() throws -> MontagePointer? {
        let url = try payloadURL(Self.montageCurrentPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let version = object["schema_version"] as? Int, version > 1 {
            throw MontageError.unsupportedSchema
        }
        let pointer = try Self.montageDecoder().decode(MontagePointer.self, from: data)
        guard pointer.schemaVersion == 1 else { throw MontageError.unsupportedSchema }
        return pointer
    }

    private func readMontageRevision(id: UUID) throws -> SavedMontageRevision {
        let prefix = "montage/revisions/\(id.uuidString.lowercased())/"
        let manifestData = try Data(contentsOf: payloadURL(prefix + "manifest.json"))
        if let object = try? JSONSerialization.jsonObject(with: manifestData) as? [String: Any],
           let version = object["schema_version"] as? Int,
           version > MontageRevisionManifest.currentSchemaVersion {
            throw MontageError.unsupportedSchema
        }
        let revision = try Self.montageDecoder().decode(MontageRevisionManifest.self, from: manifestData)
        guard revision.schemaVersion == MontageRevisionManifest.currentSchemaVersion else {
            throw MontageError.unsupportedSchema
        }
        guard revision.revisionID == id else { throw MontageError.corruptRevision }
        let intentData = try Data(contentsOf: payloadURL(prefix + "intent.json"))
        let planData = try Data(contentsOf: payloadURL(prefix + "plan.json"))
        if let object = try? JSONSerialization.jsonObject(with: planData) as? [String: Any],
           let version = object["schema_version"] as? Int,
           version > TimelinePlan.currentSchemaVersion {
            throw MontageError.unsupportedSchema
        }
        guard Self.sha256(intentData) == revision.intentSHA256,
              Self.sha256(planData) == revision.planSHA256 else { throw MontageError.corruptRevision }
        let intent = try Self.montageDecoder().decode(EditIntent.self, from: intentData)
        let plan = try Self.montageDecoder().decode(TimelinePlan.self, from: planData)
        guard TimelinePlan.supports(schemaVersion: plan.schemaVersion),
              plan.request.schemaVersion == MontageRequest.currentSchemaVersion else {
            throw MontageError.unsupportedSchema
        }
        guard plan.request.intent == intent,
              Self.constraintsAreValid(intent.constraints, in: plan) else {
            throw MontageError.corruptRevision
        }
        // Every persisted revision must satisfy its current executable contract.
        guard plan.validate().isValid else { throw MontageError.corruptRevision }
        return SavedMontageRevision(manifest: revision, intent: intent, plan: plan)
    }

    private func recoverMontagePointerIfNeeded() throws {
        let pointerURL = try payloadURL(Self.montageCurrentPath)
        guard FileManager.default.fileExists(atPath: pointerURL.path) else { return }
        do {
            if let pointer = try readMontagePointer() {
                _ = try readMontageRevision(id: pointer.revisionID)
                return
            }
        } catch MontageError.unsupportedSchema {
            throw MontageError.unsupportedSchema
        } catch { /* A missing or damaged current revision needs recovery. */ }
        let directory = try payloadURL("montage/revisions")
        guard FileManager.default.fileExists(atPath: directory.path) else { return }
        let candidates = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)
        let complete = candidates.map(\.lastPathComponent)
            .compactMap(UUID.init(uuidString:))
            .compactMap { try? readMontageRevision(id: $0).manifest }
            .sorted { $0.createdAt == $1.createdAt
                ? $0.revisionID.uuidString > $1.revisionID.uuidString
                : $0.createdAt > $1.createdAt }
        if let newest = complete.first {
            try write(MontagePointer(schemaVersion: 1, revisionID: newest.revisionID),
                      to: Self.montageCurrentPath)
        }
    }

    enum MontageError: LocalizedError {
        case unsupportedSchema, invalidPlan, invalidDependencies, corruptRevision

        var errorDescription: String? {
            switch self {
            case .unsupportedSchema: "This montage was saved by a newer app version."
            case .invalidPlan: "The montage plan or resolved intent is invalid."
            case .invalidDependencies: "The montage source dependencies do not match the project."
            case .corruptRevision: "The montage revision is incomplete or damaged."
            }
        }
    }

    nonisolated private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    private struct MontageJSONKey: CodingKey {
        let stringValue: String
        var intValue: Int? { Int(stringValue) }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { stringValue = String(intValue) }
    }

    private static func montageDecoder() -> JSONDecoder {
        let decoder = Self.decoder()
        decoder.keyDecodingStrategy = .custom { path in
            let raw = path.last!.stringValue
            if raw == "group_id" { return MontageJSONKey(stringValue: "groupID")! }
            if raw == "snapshot_id" { return MontageJSONKey(stringValue: "snapshotID")! }
            if raw == "scene_id" { return MontageJSONKey(stringValue: "sceneID")! }
            if raw == "canonical_id" { return MontageJSONKey(stringValue: "canonicalID")! }
            if raw == "event_id" { return MontageJSONKey(stringValue: "eventID")! }
            if raw == "implicit_event_id" { return MontageJSONKey(stringValue: "implicitEventID")! }
            if raw == "requested_event_id" { return MontageJSONKey(stringValue: "requestedEventID")! }
            if raw == "supporting_pts" { return MontageJSONKey(stringValue: "supportingPTS")! }
            if raw == "observed_pts" { return MontageJSONKey(stringValue: "observedPTS")! }
            if raw == "preceding_pts" { return MontageJSONKey(stringValue: "precedingPTS")! }
            if raw == "last_previous_pts" { return MontageJSONKey(stringValue: "lastPreviousPTS")! }
            if raw == "first_next_pts" { return MontageJSONKey(stringValue: "firstNextPTS")! }
            if raw == "source_pts" { return MontageJSONKey(stringValue: "sourcePTS")! }
            if raw == "spatial_rgb" { return MontageJSONKey(stringValue: "spatialRGB")! }
            if raw == "exposure_ev" { return MontageJSONKey(stringValue: "exposureEV")! }
            if raw == "media_id" { return MontageJSONKey(stringValue: "mediaID")! }
            if raw == "revision_id" { return MontageJSONKey(stringValue: "revisionID")! }
            if raw == "parent_revision_id" { return MontageJSONKey(stringValue: "parentRevisionID")! }
            if raw == "item_id" { return MontageJSONKey(stringValue: "itemID")! }
            if raw == "source_id" { return MontageJSONKey(stringValue: "sourceID")! }
            // Montage-side cinematic evidence uses the same explicit acronym spelling.
            if raw == "region_id" { return MontageJSONKey(stringValue:"regionID")! }
            if raw == "native_pts" { return MontageJSONKey(stringValue:"nativePTS")! }
            if raw == "start_pts" { return MontageJSONKey(stringValue:"startPTS")! }
            if raw == "end_pts" { return MontageJSONKey(stringValue:"endPTS")! }
            if raw == "sampled_pts" { return MontageJSONKey(stringValue:"sampledPTS")! }
            if raw == "outgoing_pts" { return MontageJSONKey(stringValue:"outgoingPTS")! }
            if raw == "incoming_pts" { return MontageJSONKey(stringValue:"incomingPTS")! }
            if raw == "outgoing_source_id" { return MontageJSONKey(stringValue:"outgoingSourceID")! }
            if raw == "incoming_source_id" { return MontageJSONKey(stringValue:"incomingSourceID")! }
            if raw == "pinned_source_ids" { return MontageJSONKey(stringValue: "pinnedSourceIDs")! }
            if raw == "excluded_source_ids" { return MontageJSONKey(stringValue: "excludedSourceIDs")! }
            if raw == "intent_sha256" { return MontageJSONKey(stringValue: "intentSHA256")! }
            if raw == "plan_sha256" { return MontageJSONKey(stringValue: "planSHA256")! }
            if raw == "analysis_sha256" { return MontageJSONKey(stringValue: "analysisSHA256")! }
            let words = raw.split(separator: "_")
            let camel = (words.first.map(String.init) ?? raw) + words.dropFirst().map { $0.capitalized }.joined()
            return MontageJSONKey(stringValue: camel)!
        }
        return decoder
    }

    func hasMedia(_ id: UUID) -> Bool { index.media.contains { $0.mediaId == id } }

    /// A file the user imported that has not been analysed yet: its place and bookmark, nothing else (no card, not in
    /// the media index). Importing only registers; analysis starts when the user agrees.
    struct PendingSource: Codable, Sendable {
        let path: String
        var sourceAccess: SourceAccess.Reference
    }
    private struct PendingSources: Codable { var sources: [PendingSource] }
    private static let pendingPath = "media/pending.json"

    static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Registered files without analysis; an unreadable list counts as empty.
    func pendingSources() -> [PendingSource] {
        guard let url = try? payloadURL(Self.pendingPath), let data = try? Data(contentsOf: url) else { return [] }
        return (try? Self.decoder().decode(PendingSources.self, from: data))?.sources ?? []
    }

    /// Adds files by path (a file already registered keeps its entry).
    func addPending(_ added: [PendingSource]) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        var all = pendingSources()
        let known = Set(all.map { Self.canonicalPath($0.path) })
        all += added.filter { !known.contains(Self.canonicalPath($0.path)) }
        try writePending(all)
    }

    /// Drops the registered files with these canonical paths (analysed, failed or gone).
    func removePending(canonicalPaths: Set<String>) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        let all = pendingSources()
        let kept = all.filter { !canonicalPaths.contains(Self.canonicalPath($0.path)) }
        guard kept.count != all.count else { return }
        try writePending(kept)
    }

    private func writePending(_ sources: [PendingSource]) throws {
        try FileManager.default.createDirectory(at: try payloadURL("media"), withIntermediateDirectories: true)
        try write(try Self.encode(PendingSources(sources: sources)), to: Self.pendingPath)
    }

    mutating func beginAnalysis() throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        guard !Self.activeImports.withLock({ $0[root.path] != nil }) else {
            throw ProjectError.concurrentModification
        }
        var next = manifest
        next.mediaAnalysisState = "running"
        next.projectProcessingState = "awaitingMediaAnalysis"
        try persist(manifest: next, index: index)
        let owner = UUID()
        analysisOwner = owner
        Self.activeImports.withLock { $0[root.path] = owner }
    }

    nonisolated func mediaId(for url: URL) throws -> UUID {
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        let fingerprint = try Self.fingerprint(for: url)
        for entry in index.media {
            try Task.checkCancellation()
            let matches: Bool
            if let stored = entry.fingerprint { matches = stored == fingerprint }
            else if entry.sourcePath == path { matches = true }
            else { matches = (try? Self.fingerprint(for: URL(fileURLWithPath: entry.sourcePath))) == fingerprint }
            guard matches else { continue }
            // A sampled digest is only a candidate identity. Never silently skip
            // different bytes under the same persisted ID. Existing IDs stay intact.
            var reference = entry.sourceAccess
            guard let lease = try? SourceAccess.acquire(&reference, lastKnownPath: entry.sourcePath) else {
                throw ProjectError.sourceVerificationUnavailable
            }
            defer { withExtendedLifetime(lease) {} }
            try Self.verifySameContent(lease.url, url)
            return entry.mediaId
        }
        return Self.uuid(for: fingerprint)
    }

    nonisolated static func verifySameContent(_ a: URL, _ b: URL) throws {
        if a.resolvingSymlinksInPath().standardizedFileURL == b.resolvingSymlinksInPath().standardizedFileURL { return }
        guard try SimilarityService.fullDigest(a) == SimilarityService.fullDigest(b) else {
            throw ProjectError.fingerprintCollision
        }
    }

    nonisolated static func fingerprint(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let size = try handle.seekToEnd()
        var hash = SHA256()
        // Persisted fingerprint namespace; changing it invalidates media IDs and revision dependencies.
        // This historical prefix has no dependency on a language model runtime.
        hash.update(data: Data("afm-media-v1:\(size):".utf8))
        let sampleSize: UInt64 = 65_536
        for offset in [UInt64(0), size / 2, size > sampleSize ? size - sampleSize : 0] {
            try handle.seek(toOffset: offset)
            hash.update(data: try handle.read(upToCount: Int(min(sampleSize, size - offset))) ?? Data())
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated private static func uuid(for fingerprint: String) -> UUID {
        let bytes = Array(SHA256.hash(data: Data(fingerprint.utf8)).prefix(16))
        var uuid = bytes
        uuid[6] = (uuid[6] & 0x0f) | 0x50
        uuid[8] = (uuid[8] & 0x3f) | 0x80
        return UUID(uuid: (uuid[0], uuid[1], uuid[2], uuid[3], uuid[4], uuid[5], uuid[6], uuid[7], uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]))
    }

    mutating func save(output: MediaAnalysisOutput, source: URL, replacingChangedSource: Bool = false) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        let card = output.card
        guard !hasMedia(card.id) || replacingChangedSource else { throw ProjectError.alreadyAnalyzed }
        let id = card.id.uuidString.lowercased()
        let cardPath = "media/cards/\(id).json"
        let temporalPath = output.videoTemporalAnalysis.map { _ in "media/temporal/\(id).json" }
        let segmentsPath = output.segmentEditingFeatures.map { _ in "media/segments/\(id).json" }
        let fingerprint = try Self.fingerprint(for: source)
        let analysisDigest = try SimilarityService.fullDigest(source)
        guard output.sourceContentDigest == analysisDigest else { throw ProjectError.concurrentModification }
        let sourceAccess = try SourceAccess.reference(for: source)
        let cardData = try Self.encode(card)
        let temporalData: Data?
        if let temporal = output.videoTemporalAnalysis {
            temporalData = try Self.encode(temporal)
        } else {
            temporalData = nil
        }
        let segmentsData: Data?
        if let segments = output.segmentEditingFeatures {
            segmentsData = try Self.encode(segments)
        } else {
            segmentsData = nil
        }
        var nextIndex = index
        let savedEntry = MediaEntry(
            mediaId: card.id, sourcePath: source.standardizedFileURL.path,
            sourceAccess: sourceAccess,
            mediaType: card.kind, card: cardPath,
            fingerprint: fingerprint, temporal: temporalPath,
            segments: segmentsPath,analysisDigest:analysisDigest
        )
        if let existing = nextIndex.media.firstIndex(where: { $0.mediaId == card.id }) {
            nextIndex.media[existing] = savedEntry
        } else { nextIndex.media.append(savedEntry) }
        var nextManifest = manifest
        nextManifest.mediaCount = nextIndex.media.count
        // Publish payloads before the index that refers to them.
        try write(cardData, to: cardPath)
        if let temporalPath, let temporalData {
            try FileManager.default.createDirectory(
                at: try payloadURL("media/temporal"), withIntermediateDirectories: true
            )
            try write(temporalData, to: temporalPath)
        }
        if let segmentsPath, let segmentsData {
            try FileManager.default.createDirectory(
                at: try payloadURL("media/segments"), withIntermediateDirectories: true
            )
            try write(segmentsData, to: segmentsPath)
        }
        try persist(manifest: nextManifest, index: nextIndex)
    }

    /// Media whose disk is not connected leave the library but not the project; media whose disk is back return.
    mutating func setAside(_ leaving: Set<UUID>, bringingBack back: Set<UUID>) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        var nextIndex = index, nextManifest = manifest
        let away = index.away ?? []
        nextIndex.media = index.media.filter { !leaving.contains($0.mediaId) } + away.filter { back.contains($0.mediaId) && !hasMedia($0.mediaId) }
        let left = away.filter { !back.contains($0.mediaId) } + index.media.filter { leaving.contains($0.mediaId) }
        nextIndex.away = left.isEmpty ? nil : left
        nextManifest.mediaCount = nextIndex.media.count
        try persist(manifest: nextManifest, index: nextIndex)
    }

    private static let excludedPath = "media/excluded.json"
    /// Canonical paths of the files the user took out of the movie.
    func excludedPaths() -> Set<String> {
        guard let url = try? payloadURL(Self.excludedPath), let data = try? Data(contentsOf: url) else { return [] }
        return (try? Self.decoder().decode(Set<String>.self, from: data)) ?? []
    }
    func saveExcluded(_ paths: Set<String>) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try write(paths.sorted(), to: Self.excludedPath)
    }

    /// Takes media that cannot be read out of the project, with everything saved about them; the source files stay.
    mutating func removeMedia(_ ids: Set<UUID>) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        let removed = index.media.filter { ids.contains($0.mediaId) }
        guard !removed.isEmpty else { return }
        var nextIndex = index, nextManifest = manifest
        nextIndex.media.removeAll { ids.contains($0.mediaId) }
        nextManifest.mediaCount = nextIndex.media.count
        // The index first: it never refers to a payload that is gone.
        try persist(manifest: nextManifest, index: nextIndex)
        for entry in removed {
            let id = entry.mediaId.uuidString
            for path in [entry.card, entry.temporal, entry.segments, "cache/prepared-media/\(id.lowercased())", "cache/video-events/\(id.lowercased()).json",
                         "cache/video-events/\(id.lowercased()).refinement.json", "cache/montage-engine/\(id)-trim.json"].compactMap({ $0 }) {
                if let url = try? payloadURL(path) { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    mutating func finish(cancelled: Bool, hadFailures: Bool) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        defer { releaseAnalysisOwner() }
        var next = manifest
        next.mediaAnalysisState = cancelled ? "cancelled" :
            (hadFailures ? "completedWithErrors" : "complete")
        next.projectProcessingState = cancelled ? "awaitingMediaAnalysis" : "mediaAnalyzed"
        try persist(manifest: next, index: index)
    }

    private mutating func releaseAnalysisOwner() {
        if let owner = analysisOwner {
            Self.activeImports.withLock { owners in
                if owners[root.path] == owner { owners.removeValue(forKey: root.path) }
            }
            analysisOwner = nil
        }
    }

    mutating func failAnalysis() {
        ioLock.lock()
        defer { releaseAnalysisOwner(); ioLock.unlock() }
        // Never overwrite a newer writer while handling our own failure.
        guard (try? checkPersistenceStamp()) != nil else { return }
        var next = manifest
        next.mediaAnalysisState = "failed"
        next.projectProcessingState = "awaitingMediaAnalysis"
        next.mediaCount = index.media.count
        try? persist(manifest: next, index: index)
    }

    private mutating func persist() throws {
        try persist(manifest: manifest, index: index)
    }

    private mutating func persist(manifest proposed: Manifest, index nextIndex: MediaIndex) throws {
        ioLock.lock()
        defer { ioLock.unlock() }
        try checkPersistenceStamp()
        var nextManifest = proposed
        nextManifest.formatVersion = max(nextManifest.formatVersion, 2)
        nextManifest.updatedAt = Date()
        // Encode every document before mutating disk; each write uses a temporary file and atomic rename.
        let indexData = try Self.encode(nextIndex)
        let manifestData = try Self.encode(nextManifest)
        try write(indexData, to: nextManifest.mediaIndex)
        try write(manifestData, to: "project.json")
        manifest = nextManifest
        index = nextIndex
        // These are the exact bytes successfully published under ioLock; do not
        // reread and rehash both documents after our own atomic writes.
        persistenceStamp = [Self.sha256(manifestData), Self.sha256(indexData)]
    }

    private static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func write(_ data: Data, to path: String) throws {
        try data.write(to: payloadURL(path), options: .atomic)
    }

    private func write<T: Encodable>(_ value: T, to path: String) throws {
        try write(Self.encode(value), to: path)
    }

    /// Copies of files that came without a place of their own: the project's, they go to the Trash with it.
    static let handedOver = "media/handed over"

    enum ProjectError: LocalizedError {
        case invalidPayloadPath, invalidName, alreadyExists, alreadyAnalyzed, mediaMissing, sourceMediaInsideProject, concurrentModification, fingerprintCollision, sourceVerificationUnavailable

        var errorDescription: String? {
            switch self {
            case .fingerprintCollision: "These files share a sampled media identity but contain different bytes. Import stopped to preserve the existing analysis."
            case .sourceVerificationUnavailable: "Relink the existing source before importing a file with the same sampled identity."
            case .concurrentModification: "This project changed in another window. Reopen it before saving to preserve both windows’ work."
            case .invalidPayloadPath: "Project payload points outside its owned folder. The project was not modified."
            case .invalidName: "Enter a project name without slashes or colons."
            case .alreadyExists: "A project with this name already exists."
            case .alreadyAnalyzed: "This media is already analyzed in the project."
            case .mediaMissing: "This media is not in the project index."
            case .sourceMediaInsideProject: "This project contains source media. Move those files outside the project folder before deleting it."
            }
        }
    }
}
