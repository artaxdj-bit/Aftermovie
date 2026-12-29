import Foundation

nonisolated struct MediaItem: Identifiable, Sendable {
    let id: UUID
    let url: URL
    let fileName: String

    init(id: UUID = UUID(), url: URL, fileName: String) {
        self.id = id
        self.url = url
        self.fileName = fileName
    }
}
