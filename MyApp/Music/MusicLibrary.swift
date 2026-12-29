import CryptoKit
import Foundation
import MusicUnderstanding
import Observation

/// Music library: a folder of tracks outside the project. Each top folder is a class (`MusicCharacter`). The catalog and
/// one `MusicAnalysis` per track live in the app's Application Support; nothing is written into the library folder.
/// Tracks never enter the project; only new or changed files are analysed, one after another.
nonisolated enum MusicLibrary {
    static let catalogSchemaVersion = 1
    static let audioExtensions: Set<String> = ["mp3", "m4a", "wav", "aif", "aiff", "flac"]

    struct Track: Codable, Sendable {
        /// Path below the library folder, `/`-separated.
        let relativePath: String
        /// Top folder below the library; nil for a track directly in the library folder.
        let folder: String?
        let character: MusicCharacter?
        let sourceRevision: MusicAnalysis.SourceRevision
        let duration: TimeInterval?
        let soundStart: TimeInterval?
        let beatsPerMinute: Double?
        let integratedLoudness: Double?
        let drumCoverage: Double?
        let beatCount: Int?
        let rhythmReliable: Bool?
        /// File name of the track's `MusicAnalysis` in the cache folder; nil when the track could not be analysed.
        let analysisFile: String?
        let failure: String?
        /// DRM or unreadable file: not retried until the file changes. Other failures are retried on the next update.
        let permanentFailure: Bool
    }

    struct Catalog: Codable, Sendable {
        let schemaVersion: Int
        let producerRevision: String
        let tracks: [Track]
    }

    struct Update: Sendable {
        let catalog: Catalog
        /// Tracks analysed in this update; the rest came from the cache.
        let analyzed: Int
        /// Folder of the catalog and of the analyses (`Track.analysisFile`).
        let cache: URL
    }

    /// `Application Support/Aftermovie/MusicCatalog/<sha256 of the library path>/` of the app.
    static func cacheDirectory(for library: URL) -> URL {
        let digest = SHA256.hash(data: Data(library.standardizedFileURL.path.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL.applicationSupportDirectory.appendingPathComponent("Aftermovie/MusicCatalog/\(digest)", isDirectory: true)
    }

    /// The tracks that come with the app, in the app's own data: a film keeps finding its track, with the same dates, after
    /// the app is moved or updated.
    static let builtIn = URL.applicationSupportDirectory.appendingPathComponent("Aftermovie/Music", isDirectory: true)

    /// Puts the tracks of the app bundle into `folder`; a track that is already there stays as it is.
    @concurrent static func installBuiltIn(from source: URL? = Bundle.main.url(forResource: "Music", withExtension: nil),
                                           to folder: URL = builtIn) async throws {
        guard let source else { return }
        let manager = FileManager.default
        func size(_ url: URL) -> Int? { (try? manager.attributesOfItem(atPath: url.path))?[.size] as? Int }
        for file in trackFiles(in: source) {
            let target = folder.appendingPathComponent(file.deletingLastPathComponent().lastPathComponent, isDirectory: true)
                .appendingPathComponent(file.lastPathComponent)
            if let present = size(target), present == size(file) { continue }
            try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            // Not whole: an earlier copy was cut short.
            try? manager.removeItem(at: target)
            try manager.copyItem(at: file, to: target)
        }
    }

    /// Walks the library recursively and analyses only new or changed tracks. `cache` overrides the cache folder.
    @concurrent static func update(library: URL, cache: URL? = nil,
                                   progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> Update {
        // A folder that cannot be read is an error, not an empty library: its analyses stay.
        _ = try FileManager.default.contentsOfDirectory(atPath: library.path)
        let cache = cache ?? cacheDirectory(for: library)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let catalogURL = cache.appendingPathComponent("catalog.json")
        let previous = storedCatalog(at: cache)
        let known = Dictionary((previous?.tracks ?? []).map { ($0.relativePath, $0) }, uniquingKeysWith: { a, _ in a })
        let files = trackFiles(in: library)
        var tracks: [Track] = []
        var analyzed = 0
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress?(index, files.count)
            let relative = String(file.standardizedFileURL.path.dropFirst(library.standardizedFileURL.path.count + 1))
            let components = relative.split(separator: "/")
            let folder = components.count > 1 ? String(components[0]) : nil
            let character = folder.flatMap { MusicCharacter(folder: $0) }
            // A file that cannot be read costs its track, not the folder.
            guard let revision = try? ProjectStorage.musicRevision(for: file) else { continue }
            if let old = known[relative], old.sourceRevision == revision,
               old.permanentFailure || old.analysisFile.map({
                   FileManager.default.fileExists(atPath: cache.appendingPathComponent($0).path) }) == true {
                tracks.append(old)
                continue
            }
            analyzed += 1
            do {
                let analysis = try await MusicTrackAnalyzer.analyze(file)
                let name = revision.fingerprint + ".json"
                try encoder().encode(analysis).write(to: cache.appendingPathComponent(name), options: .atomic)
                tracks.append(Track(relativePath: relative, folder: folder, character: character, sourceRevision: revision,
                                    duration: analysis.duration, soundStart: analysis.soundStart,
                                    beatsPerMinute: analysis.beatsPerMinute, integratedLoudness: analysis.integratedLoudness,
                                    drumCoverage: analysis.drumCoverage, beatCount: analysis.beats.count,
                                    rhythmReliable: analysis.rhythmReliable, analysisFile: name, failure: nil,
                                    permanentFailure: false))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                let permanent = (error as? MusicUnderstandingError).map {
                    $0 == .invalidAsset || $0 == .hasProtectedContent } ?? false
                tracks.append(Track(relativePath: relative, folder: folder, character: character, sourceRevision: revision,
                                    duration: nil, soundStart: nil, beatsPerMinute: nil, integratedLoudness: nil,
                                    drumCoverage: nil, beatCount: nil, rhythmReliable: nil, analysisFile: nil,
                                    failure: String(describing: error), permanentFailure: permanent))
            }
        }
        progress?(files.count, files.count)
        let catalog = Catalog(schemaVersion: catalogSchemaVersion,
                              producerRevision: MusicAnalysis.currentProducerRevision, tracks: tracks)
        try encoder().encode(catalog).write(to: catalogURL, options: .atomic)
        // Analyses of removed or changed tracks are dropped.
        let referenced = Set(tracks.compactMap(\.analysisFile))
        for url in (try? FileManager.default.contentsOfDirectory(at: cache, includingPropertiesForKeys: nil)) ?? []
            where url.pathExtension == "json" && url.lastPathComponent != "catalog.json" &&
                !referenced.contains(url.lastPathComponent) {
            try? FileManager.default.removeItem(at: url)
        }
        return Update(catalog: catalog, analyzed: analyzed, cache: cache)
    }

    /// The catalog stored by the last update of this library, without walking or analysing anything; nil when there is
    /// none or it is of another schema or producer revision.
    @concurrent static func stored(library: URL) async -> Update? {
        let cache = cacheDirectory(for: library)
        return storedCatalog(at: cache).map { Update(catalog: $0, analyzed: 0, cache: cache) }
    }

    private static func storedCatalog(at cache: URL) -> Catalog? {
        (try? decoder().decode(Catalog.self, from: Data(contentsOf: cache.appendingPathComponent("catalog.json"))))
            .flatMap { $0.schemaVersion == catalogSchemaVersion &&
                $0.producerRevision == MusicAnalysis.currentProducerRevision ? $0 : nil }
    }

    /// A track's stored analysis; another schema or producer revision is stale (nil).
    static func analysis(at url: URL) throws -> MusicAnalysis? {
        let data = try Data(contentsOf: url)
        let header = try decoder().decode(MusicAnalysis.Header.self, from: data)
        guard header.schemaVersion == MusicAnalysis.currentSchemaVersion,
              header.producerRevision == MusicAnalysis.currentProducerRevision else { return nil }
        return try decoder().decode(MusicAnalysis.self, from: data)
    }

    /// Audio files below the library, sorted by path; hidden files and folders are skipped.
    static func trackFiles(in library: URL) -> [URL] {
        let enumerator = FileManager.default.enumerator(at: library, includingPropertiesForKeys: [.isRegularFileKey],
                                                        options: [.skipsHiddenFiles, .skipsPackageDescendants])
        return (enumerator?.compactMap { $0 as? URL } ?? [])
            .filter { audioExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.standardizedFileURL.path < $1.standardizedFileURL.path }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    private static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// Library folder setting: the user's folder (a security-scoped bookmark), else the tracks that come with the app.
@MainActor enum MusicLibraryLocation {
    private static let bookmarkKey = "MusicLibraryBookmark"

    /// The user's folder, else the built-in tracks; nil when there are none.
    static func resolveQuietly() -> URL? {
        SourceAccess.folder(setting: bookmarkKey) ?? (FileManager.default.isReadableFile(atPath: MusicLibrary.builtIn.path) ? MusicLibrary.builtIn : nil)
    }

    /// Back to the built-in tracks.
    static func useBuiltIn() { UserDefaults.standard.removeObject(forKey: bookmarkKey) }

    /// Keeps `url` as the library setting.
    static func use(_ url: URL) throws {
        let access = SourceAccess.access(url)
        defer { withExtendedLifetime(access) {} }
        let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
    }
}

/// The music library as the app sees it: the configured folder, its analysed tracks (the catalog the last update stored)
/// and an update in progress. The app updates it at the start and when the
/// folder changes; projects only read this and never analyse the library.
@MainActor @Observable
final class MusicLibraryState {
    static let shared = MusicLibraryState()

    /// The configured folder; nil when none is set or readable.
    private(set) var folder: URL?
    /// Analysed tracks of `folder`; nil while its catalog has none.
    private(set) var tracks: [DirectorMusicContext.LibraryTrack]?
    private(set) var summary = ""
    private(set) var progress: (done: Int, total: Int)?
    private(set) var isUpdating = false
    private(set) var isLoading = false
    private(set) var error: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var epoch = 0

    /// Reads the catalog the last update of the configured folder stored; nothing is walked or analysed.
    func loadStored() async {
        guard !isUpdating else { return }
        epoch += 1
        let mine = epoch
        guard let library = MusicLibraryLocation.resolveQuietly() else {
            folder = nil; tracks = nil; summary = ""; error = nil
            return
        }
        isLoading = true
        let update = await MusicLibrary.stored(library: library)
        guard mine == epoch else { return }
        isLoading = false
        error = nil
        apply(update, library: library)
    }

    /// App start: the built-in tracks are in place, and the catalog follows the folder (only new and changed tracks are analysed).
    func prepare() async {
        do { try await MusicLibrary.installBuiltIn() } catch { print("Built-in music: \(error.localizedDescription)") }
        guard task == nil else { return }
        if let library = MusicLibraryLocation.resolveQuietly() { startUpdate(library) } else { await loadStored() }
    }

    /// Another library folder, analysed at once.
    func use(_ library: URL) throws {
        try MusicLibraryLocation.use(library)
        startUpdate(library)
    }

    /// The tracks that come with the app instead of the user's folder.
    func useBuiltIn() {
        MusicLibraryLocation.useBuiltIn()
        startUpdate(MusicLibrary.builtIn)
    }

    /// Returns when no update runs.
    func updated() async {
        var last: Task<Void, Never>?
        while let task, task != last { last = task; await task.value }
    }

    /// The last folder wins: an update that still runs stops first.
    func startUpdate(_ library: URL) {
        let before = task
        before?.cancel()
        task = Task {
            await before?.value
            if !Task.isCancelled { await update(library) }
        }
    }

    /// Brings the catalog of `library` up to date (new and changed tracks only), with progress.
    func update(_ library: URL) async {
        epoch += 1
        isUpdating = true
        error = nil
        folder = library
        tracks = nil
        progress = (0, 0)
        summary = "Analysing music library…"
        let lease = SourceAccess.access(library)
        defer { withExtendedLifetime(lease) {} }
        do {
            let update = try await MusicLibrary.update(library: lease.url, progress: { done, total in
                Task { @MainActor in if MusicLibraryState.shared.isUpdating { MusicLibraryState.shared.progress = (done, total) } }
            })
            apply(update, library: library)
        } catch is CancellationError {
            apply(await MusicLibrary.stored(library: library), library: library)
        } catch {
            summary = "Music library: analysis failed"
            self.error = error.localizedDescription
        }
        progress = nil
        isUpdating = false
    }

    private func apply(_ update: MusicLibrary.Update?, library: URL) {
        folder = library
        let analysed = update.map { update in
            update.catalog.tracks.compactMap { DirectorMusicContext.LibraryTrack.analysed($0, cache: update.cache) }
        } ?? []
        if let update, !analysed.isEmpty {
            tracks = analysed
            summary = Self.summary(update.catalog, library: library)
        } else {
            tracks = nil
            summary = update == nil ? "Music library \(library.lastPathComponent): not analysed"
                                    : "Music library \(library.lastPathComponent): no analysed tracks"
        }
    }

    private static func summary(_ catalog: MusicLibrary.Catalog, library: URL) -> String {
        let analysed = catalog.tracks.filter { $0.analysisFile != nil }
        let classes = [MusicCharacter.slow, .medium, .fast].map { character in
            "\(character.rawValue) \(analysed.filter { $0.character == character }.count)"
        }.joined(separator: " · ")
        let failed = catalog.tracks.count - analysed.count
        return "Library \(library.lastPathComponent): \(analysed.count) tracks — \(classes)" +
            (failed > 0 ? " · \(failed) not analysed" : "")
    }
}
