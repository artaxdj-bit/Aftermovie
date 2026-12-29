import Foundation

/// Projects opened from outside the app's own folder: their bookmarks, and their access while the app runs.
@MainActor
final class ProjectRootAccess {
    private static let connectedKey = "AftermovieConnectedProjectBookmarks"
    private(set) var connectedProjects: [URL] = []
    private var connectedScopes: [URL] = []

    init() {
        for data in UserDefaults.standard.array(forKey: Self.connectedKey) as? [Data] ?? [] {
            var isStale = false
            guard let project = try? URL(
                resolvingBookmarkData: data, options: [.withSecurityScope],
                relativeTo: nil, bookmarkDataIsStale: &isStale
            ) else { continue }
            if project.startAccessingSecurityScopedResource() { connectedScopes.append(project) }
            connectedProjects.append(project)
        }
    }

    private static func normalizedPath(_ folder: URL) -> String {
        if FileManager.default.fileExists(atPath: folder.path) {
            return folder.resolvingSymlinksInPath().standardizedFileURL.path
        }
        // After Trash the leaf is absent; resolve its still-existing parent instead.
        return folder.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(folder.lastPathComponent).standardizedFileURL.path
    }

    func connectProject(_ folder: URL) throws {
        let normalized = Self.normalizedPath(folder)
        guard !connectedProjects.contains(where: { Self.normalizedPath($0) == normalized }) else { return }
        let started = folder.startAccessingSecurityScopedResource()
        do {
            let data = try folder.bookmarkData(
                options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil
            )
            var bookmarks = UserDefaults.standard.array(forKey: Self.connectedKey) as? [Data] ?? []
            bookmarks.append(data)
            UserDefaults.standard.set(bookmarks, forKey: Self.connectedKey)
        } catch {
            if started { folder.stopAccessingSecurityScopedResource() }
            throw error
        }
        if started { connectedScopes.append(folder) }
        connectedProjects.append(folder)
    }

    deinit {
        for project in connectedScopes { project.stopAccessingSecurityScopedResource() }
    }
}
