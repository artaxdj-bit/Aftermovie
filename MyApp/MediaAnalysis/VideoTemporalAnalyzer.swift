import AVFoundation
import Foundation

/// Sequential, low resolution observation of the video track. Times are presentation times,
/// not frame numbers or requested generator times.
nonisolated struct VideoTemporalAnalysis: Codable, Sendable {
    static let schemaVersion = 2
    struct SourceRevision: Codable, Sendable {
        let byteCount: Int64
        let modificationDate: Date?
        let contentDigest: String
    }
    struct Span: Codable, Sendable {
        let startPts: TimeInterval
        let endPts: TimeInterval
    }
    struct BoundaryEvidence: Codable, Sendable {
        let pts: TimeInterval
        let precedingPts: TimeInterval
    }
    struct ChangeObservation: Codable, Sendable {
        let pts: Double
        let precedingPts: Double
        let difference: Double
    }
    struct PresentationTime: Codable, Sendable { let value: Int64
        let timescale: Int32 }
    enum State: String, Codable, Sendable { case complete, partial }

    let schemaVersion: Int
    let sourceRevision: SourceRevision
    let state: State
    let covered: [Span]
    let uncertain: [Span]
    let boundaries: [BoundaryEvidence]
    var observedChanges: [ChangeObservation]? = nil
    var nativePresentationTimes: [PresentationTime]? = nil

}

nonisolated struct VideoTemporalAnalyzer {
    private let dimension = 48
    private let observationInterval = 0.10

    func analyze(asset: AVAsset, track: AVAssetTrack, source: URL,
                 duration: TimeInterval,
                 onPresentationTime: ((CMTime) throws -> Void)? = nil) async throws -> VideoTemporalAnalysis {
        try MediaAnalysisExecution.requireSourceAnalysis("temporal source decode")
        let measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("Source temporal decode",measured) }

        let attributes = try FileManager.default.attributesOfItem(atPath: source.path)
        let revision = VideoTemporalAnalysis.SourceRevision(
            byteCount: (attributes[.size] as? NSNumber)?.int64Value ?? -1,
            modificationDate: attributes[.modificationDate] as? Date,
            contentDigest:try SimilarityService.fullDigest(source)
        )
        let reader = try AVAssetReader(asset: asset)
        // The same colours the film gets: raw HDR values are flat and would hide changes.
        var settings = try await VideoSourceDecoder.readerSettings(for: track)
        settings[kCVPixelBufferWidthKey as String] = dimension
        settings[kCVPixelBufferHeightKey as String] = dimension
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        let samples = reader.outputProvider(for: output)
        do { try reader.start() } catch { throw reader.error ?? TemporalError.readerFailed }
        defer { reader.cancelReading() }

        var observations = ObservationAccumulator()
        var nativeTimes: [VideoTemporalAnalysis.PresentationTime] = []
        var lastObserved = -Double.infinity
        var decodedLast = -Double.infinity
        var nonmonotonic = false
        // A reader failure ends the loop like the end of data; the reader status below tells them apart.
        while let sample = try? await samples.next()?.withUnsafeSampleBuffer(\.self) {
            try Task.checkCancellation()
            let nativePTS = CMSampleBufferGetPresentationTimeStamp(sample)
            let pts = nativePTS.seconds
            guard pts.isFinite, pts >= 0 else { continue }
            try onPresentationTime?(nativePTS)
            if pts <= decodedLast { nonmonotonic = true
                continue }
            if nativePTS.isNumeric && pts < duration { nativeTimes.append(.init(value:nativePTS.value,timescale:nativePTS.timescale))
            }
            decodedLast = pts
            if pts - lastObserved < observationInterval { continue }
            guard let buffer = CMSampleBufferGetImageBuffer(sample),
                  let pixels = pixelSignature(buffer) else { continue }
            observations.append(pts: pts, pixels: pixels)
            lastObserved = pts
        }
        try Task.checkCancellation()
        let complete = reader.status == .completed && !nonmonotonic
        let boundaries = observations.boundaries
        let changes = observations.changes
        let times = observations.times
        var covered: [VideoTemporalAnalysis.Span] = []
        var uncertain: [VideoTemporalAnalysis.Span] = []
        if let first = times.first, let last = times.last {
            // A decoded final frame does not prove coverage through the asset's declared end.
            let end = min(duration, last + max(0.04, observationInterval))
            let hasGap = zip(times, times.dropFirst()).contains {
                $0.1 - $0.0 > observationInterval * 2.5
            }
            if first <= 0.05 && complete && !hasGap && end >= duration - 0.05 {
                covered = [.init(startPts: 0, endPts: duration)]
            } else {
                var start = first
                var previous = first
                for pts in times.dropFirst() {
                    if pts - previous > observationInterval * 2.5 {
                        if previous > start { covered.append(.init(startPts: start, endPts: previous)) }
                        uncertain.append(.init(startPts: previous, endPts: pts))
                        start = pts
                    }
                    previous = pts
                }
                if last > start { covered.append(.init(startPts: start, endPts: last)) }
                if first > 0 { uncertain.append(.init(startPts: 0, endPts: first)) }
                if last < duration { uncertain.append(.init(startPts: last, endPts: duration)) }
            }
        } else if duration > 0 {
            uncertain = [.init(startPts: 0, endPts: duration)]
        }
        return VideoTemporalAnalysis(
            schemaVersion: VideoTemporalAnalysis.schemaVersion, sourceRevision: revision,
                                     state: complete ? .complete : .partial,
                                     covered: covered, uncertain: uncertain,
                                     boundaries: boundaries, observedChanges: changes,nativePresentationTimes:complete ? nativeTimes : nil)
    }

    private func pixelSignature(_ buffer: CVPixelBuffer) -> [UInt8]? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var result = [UInt8](repeating: 0, count: width * height * 3)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * stride + x * 4
                let destination = (y * width + x) * 3
                result[destination] = bytes[i]
                result[destination + 1] = bytes[i + 1]
                result[destination + 2] = bytes[i + 2]
            }
        }
        return result
    }

    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        return zip(a, b).reduce(0.0) { $0 + Double(abs(Int($1.0) - Int($1.1))) }
            / Double(a.count * 255)
    }

    // Boundary i only uses i-2...i+1. Keep that exact window rather than
    // every decoded RGB signature; persisted observations/cadence are unchanged.
    private struct ObservationAccumulator {
        var times: [Double] = []
        var changes: [VideoTemporalAnalysis.ChangeObservation] = []
        var boundaries: [VideoTemporalAnalysis.BoundaryEvidence] = []
        var frames: [(pts: Double, pixels: [UInt8])] = []
        mutating func append(pts: Double, pixels: [UInt8]) {
            if let previous = frames.last {
                changes.append(.init(pts: pts, precedingPts: previous.pts,
                    difference: VideoTemporalAnalyzer.difference(previous.pixels, pixels)))
            }
            times.append(pts)
            frames.append((pts, pixels))
            if frames.count > 4 { frames.removeFirst() }
            guard frames.count >= 3 else { return }
            let i = frames.count - 2
            let change = changes[changes.count - 2].difference
            let persistence = VideoTemporalAnalyzer.difference(frames[i - 1].pixels, frames[i + 1].pixels)
            let returnsToEarlier = i >= 2
                && VideoTemporalAnalyzer.difference(frames[i - 2].pixels, frames[i].pixels) < 0.10
            if !returnsToEarlier && change >= 0.24 && persistence >= 0.18,
                changes.last!.difference < change * 0.75 {
                boundaries.append(.init(pts: frames[i].pts, precedingPts: frames[i - 1].pts))
            }
        }
    }

    private enum TemporalError: Error { case readerFailed }
}
