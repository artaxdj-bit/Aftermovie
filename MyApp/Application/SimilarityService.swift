import CryptoKit
import Foundation
import Darwin

/// Full source-content identity used by import, prepared evidence and saved export.
nonisolated enum SimilarityService {
    /// Scoped to one analysis/planning operation. A changed inode, size, mtime or
    /// ctime invalidates a memoized digest, including same-size restored-mtime edits.
    final class Operation: @unchecked Sendable {
        private let lock = NSLock()
        private var digests: [String: String] = [:]
        func read(_ key: String) -> String? { lock.lock(); defer { lock.unlock() }; return digests[key] }
        func save(_ key: String, _ value: String) { lock.lock(); defer { lock.unlock() }; digests[key] = value }
    }
    @TaskLocal static var operation: Operation?
    /// Outside an operation the digests are kept while the app runs: a saved film is checked against its sources many times.
    private static let kept = Operation()
    private static func identity(_ url: URL) throws -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return "\(url.resolvingSymlinksInPath().path):\(info.st_dev):\(info.st_ino):\(info.st_size):\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec)"
    }
    nonisolated static func fullDigest(_ url: URL) throws -> String {
        let stamp = try identity(url)
        let operation = operation ?? kept
        if let digest = operation.read(stamp) { return digest }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty {
            try Task.checkCancellation(); hash.update(data: data)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard try identity(url) == stamp else { throw ProjectStorage.ProjectError.concurrentModification }
        operation.save(stamp, digest)
        return digest
    }

}
