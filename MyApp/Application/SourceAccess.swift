import Foundation

/// The only owner of persisted source bookmarks and their temporary security scopes.
nonisolated enum SourceAccess {
    struct Reference: Codable, Sendable {
        var bookmark: Data
    }

    enum Failure: LocalizedError {
        case relinkRequired(String)
        var errorDescription: String? {
            switch self {
            case .relinkRequired(let path): "Source missing or inaccessible; relink required: \(path)"
            }
        }
    }

    final class Lease: Sendable {
        let url: URL
        private let scoped: Bool
        init(_ url: URL) {
            self.url = url
            scoped = url.startAccessingSecurityScopedResource()
        }
        deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
    }

    static func access(_ url: URL) -> Lease { Lease(url) }

    static func reference(for url: URL) throws -> Reference {
        let lease = Lease(url)
        guard FileManager.default.isReadableFile(atPath: lease.url.path) else {
            throw Failure.relinkRequired(url.path)
        }
        return Reference(bookmark: try url.bookmarkData(options: [.withSecurityScope],
            includingResourceValuesForKeys: nil, relativeTo: nil))
    }

    /// Legacy path-only records are migrated when accessible; otherwise they need relink.
    static func acquire(_ reference: inout Reference?, lastKnownPath: String) throws -> Lease {
        if let data = reference?.bookmark {
            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: data,
                options: [.withSecurityScope], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                throw Failure.relinkRequired(lastKnownPath)
            }
            let lease = Lease(resolved)
            guard FileManager.default.isReadableFile(atPath: lease.url.path) else {
                throw Failure.relinkRequired(lastKnownPath)
            }
            if stale { reference = try Self.reference(for: resolved) }
            return lease
        }
        let url = URL(fileURLWithPath: lastKnownPath)
        let lease = Lease(url)
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw Failure.relinkRequired(lastKnownPath)
        }
        reference = try Self.reference(for: url)
        return lease
    }

    /// The folder a setting points at. A bookmark of a folder that was renamed or moved still finds it: the setting gets a new one.
    static func folder(setting key: String) -> URL? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, bookmarkDataIsStale: &stale),
              !url.pathComponents.contains(".Trash") else { return nil }
        if stale, let fresh = try? reference(for: url) { UserDefaults.standard.set(fresh.bookmark, forKey: key) }
        return url
    }

    /// The file is on a disk that is not connected now, by its last known place.
    static func isOnAbsentDisk(_ path: String) -> Bool {
        let parts = URL(fileURLWithPath: path).pathComponents
        guard parts.count > 3, parts[1] == "Volumes" else { return false }
        let mounted = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: []) ?? []
        return !mounted.contains { $0.standardizedFileURL.path == "/Volumes/" + parts[2] }
    }

    static func isAvailable(_ reference: Reference?, lastKnownPath: String) -> Bool {
        var reference = reference
        return (try? acquire(&reference, lastKnownPath: lastKnownPath)) != nil
    }
}
