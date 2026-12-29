import Foundation

/// The projects on this Mac as folders: where the app keeps its own, which have a film, what may go.
nonisolated enum ProjectFolders {
    /// Where the app keeps the project of every movie the user starts.
    static let own = URL.applicationSupportDirectory.appendingPathComponent("Aftermovie/Projects", isDirectory: true)

    /// Files that came without a place of their own (dragged from Photos) wait here for their project and then live in it.
    static let handed = URL.applicationSupportDirectory.appendingPathComponent("Aftermovie/Handed over", isDirectory: true)

    static func create() throws -> ProjectStorage {
        let date = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)",
                                              timeZone: .current, calendar: .current))
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        return try ProjectStorage(creating: "Movie \(date)", in: own)
    }

    /// Projects on this Mac that have a film, the latest first: the app's own and those opened from elsewhere, not those in the Trash.
    @concurrent
    static func withFilms(and connected: [URL]) async -> [(folder: URL, name: String)] {
        let own = (try? FileManager.default.contentsOfDirectory(at: own, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return (own + connected).filter { !$0.pathComponents.contains(".Trash") }.compactMap { folder in
            let films = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("montage/exports").path)) ?? []
            // A hidden one is a render that was cut short.
            guard films.contains(where: { $0.hasSuffix(".mp4") && !$0.hasPrefix(".") }), let data = try? Data(contentsOf: folder.appendingPathComponent("project.json")),
                  let manifest = try? decoder.decode(ProjectStorage.Manifest.self, from: data) else { return nil }
            return (folder, manifest)
        }.sorted { (a: (URL, ProjectStorage.Manifest), b: (URL, ProjectStorage.Manifest)) in a.1.updatedAt > b.1.updatedAt }.map { ($0.0, $0.1.name) }
    }

    /// Prepared frames of the app's own earlier projects take gigabytes and are made again when needed: they go, and so do
    /// renders that were cut short. Cards, captions, plans and films stay.
    @concurrent
    static func dropPreparedFrames(except open: URL?) async {
        let keep = open.map { ProjectStorage.canonicalPath($0.path) }
        for project in (try? FileManager.default.contentsOfDirectory(at: own, includingPropertiesForKeys: nil)) ?? []
            where ProjectStorage.canonicalPath(project.path) != keep {
            for cache in ["cache/prepared-media", "cache/montage-engine"] {
                try? FileManager.default.removeItem(at: project.appendingPathComponent(cache))
            }
            let exports = project.appendingPathComponent("montage/exports")
            for name in (try? FileManager.default.contentsOfDirectory(atPath: exports.path)) ?? [] where name.hasPrefix(".") && ["mp4", "m4v"].contains((name as NSString).pathExtension) {
                try? FileManager.default.removeItem(at: exports.appendingPathComponent(name))
            }
        }
    }

    /// The app's own projects other than the open one, with or without a film: what the user may throw away.
    @concurrent
    static func earlier(except open: URL?) async -> [URL] {
        let keep = open.map { ProjectStorage.canonicalPath($0.path) }
        return ((try? FileManager.default.contentsOfDirectory(at: own, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? [])
            .filter { ProjectStorage.canonicalPath($0.path) != keep && FileManager.default.fileExists(atPath: $0.appendingPathComponent("project.json").path) }
    }
    /// Moves projects to the Trash; false: some of them stayed.
    @concurrent
    static func moveToTrash(_ projects: [URL]) async -> Bool {
        projects.reduce(true) { all, project in ((try? ProjectStorage.moveToTrash(at: project)) != nil) && all }
    }

    /// The folder is a project this version can open.
    @concurrent
    static func opens(_ url: URL) async -> Bool {
        let lease = SourceAccess.access(url)
        defer { withExtendedLifetime(lease) {} }
        return (try? ProjectStorage(opening: url, recoverDerivedState: false)) != nil
    }
}
