import AVFoundation
import Synchronization

/// Owns the non-Sendable AVFoundation generator. Configuration, request submission
/// and cancellation are serialized; decoded immutable images cross the boundary.
/// Frames announced with `expect` are decoded together: the first request of one of them asks the same generator, in
/// one request, for every expected frame after the same key frame, so the decoder passes that stretch once instead of
/// seeking from the key frame for each frame. Unannounced requests decode one frame each.
nonisolated final class SourceFrameGenerator: Sendable {
    private let generator: Mutex<AVAssetImageGenerator>
    private let asset: AVURLAsset
    private struct Expected {
        var pending: [CMTime] = []
        var remaining: [String: Int] = [:]
        var decoded: [String: (image: CGImage, actualTime: CMTime)] = [:]
        var failed: [String: any Error] = [:]
    }
    private let expected = Mutex(Expected())

    init(url: URL) {
        asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2048, height: 2048)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        self.generator = Mutex(generator)
    }

    private static func key(_ time: CMTime) -> String { "\(time.value)/\(time.timescale)" }

    /// The frames about to be requested, a time once per request.
    func expect(_ times: [CMTime]) {
        expected.withLock { state in
            for time in times {
                let key = Self.key(time)
                if state.remaining[key, default: 0] == 0, state.decoded[key] == nil, state.failed[key] == nil { state.pending.append(time) }
                state.remaining[key, default: 0] += 1
            }
        }
    }

    func image(at time: CMTime) async throws -> (image: CGImage, actualTime: CMTime) {
        let key = Self.key(time)
        if expected.withLock({ $0.remaining[key, default: 0] > 0 }) {
            if expected.withLock({ state in state.pending.contains { Self.key($0) == key } }) { try await decodeGroup(of: time) }
            let result = expected.withLock { state -> Result<(image: CGImage, actualTime: CMTime), any Error>? in
                state.remaining[key, default: 0] -= 1
                let last = state.remaining[key, default: 0] <= 0
                defer { if last { state.remaining[key] = nil; state.decoded[key] = nil; state.failed[key] = nil } }
                if let image = state.decoded[key] { return .success(image) }
                return state.failed[key].map { .failure($0) }
            }
            if let result { return try result.get() }
        }
        return try await single(time)
    }

    private func single(_ time: CMTime) async throws -> (image: CGImage, actualTime: CMTime) {
        do {
            let result: (image: CGImage, actualTime: CMTime) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    generator.withLock { generator in
                        // Covers cancellation before request submission as well.
                        guard !Task.isCancelled else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        generator.generateCGImageAsynchronously(for: time) { image, actualTime, error in
                            if let image { continuation.resume(returning: (image, actualTime)) }
                            else { continuation.resume(throwing: error ?? CancellationError()) }
                        }
                    }
                }
            } onCancel: {
                self.generator.withLock { $0.cancelAllCGImageGeneration() }
            }
            try Task.checkCancellation()
            return result
        } catch {
            try Task.checkCancellation()
            throw error
        }
    }

    /// Decodes, in one generator request, the pending expected frames that follow the same key frame as `time`.
    private func decodeGroup(of time: CMTime) async throws {
        let pending = expected.withLock { $0.pending }
        let keys = try await keyFrames(of: pending + [time])
        let group: [CMTime]
        if let keys, let own = keys[Self.key(time)] { group = pending.filter { keys[Self.key($0)] == own } }
        else { group = pending }
        let times = group.sorted { $0 < $1 }
        expected.withLock { state in state.pending.removeAll { pendingTime in times.contains { Self.key($0) == Self.key(pendingTime) } } }
        final class Collected: Sendable {
            struct Results { var images: [String: (image: CGImage, actualTime: CMTime)] = [:]; var errors: [String: any Error] = [:] }
            let results = Mutex(Results())
        }
        let collected = Collected()
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                    generator.withLock { generator in
                        guard !Task.isCancelled else {
                            continuation.resume(throwing: CancellationError())
                            return
                        }
                        generator.generateCGImagesAsynchronously(forTimes: times.map { NSValue(time: $0) }) { requested, image, actual, _, error in
                            // One callback per requested time, in order, on the generator's queue.
                            let key = Self.key(requested)
                            let done = collected.results.withLock { results in
                                if let image { results.images[key] = (image, actual) }
                                else { results.errors[key] = error ?? CancellationError() }
                                return results.images.count + results.errors.count == times.count
                            }
                            if done { continuation.resume() }
                        }
                    }
                }
            } onCancel: {
                self.generator.withLock { $0.cancelAllCGImageGeneration() }
            }
            try Task.checkCancellation()
        } catch {
            try Task.checkCancellation()
            throw error
        }
        let results = collected.results.withLock { $0 }
        expected.withLock { state in
            for (key, image) in results.images { state.decoded[key] = image }
            for (key, error) in results.errors { state.failed[key] = error }
        }
    }

    /// The presentation time of the key frame each time decodes from; nil when the track has no sample cursor.
    private func keyFrames(of times: [CMTime]) async throws -> [String: String]? {
        guard let track = try await asset.loadTracks(withMediaType: .video).first, try await track.load(.canProvideSampleCursors) else { return nil }
        var keys: [String: String] = [:]
        for time in times {
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: time) else { return nil }
            var steps = 0
            while !cursor.currentSampleSyncInfo.sampleIsFullSync.boolValue {
                guard cursor.stepInDecodeOrder(byCount: -1) == -1, steps < 100_000 else { break }
                steps += 1
            }
            keys[Self.key(time)] = Self.key(cursor.presentationTimeStamp)
        }
        return keys
    }
}
