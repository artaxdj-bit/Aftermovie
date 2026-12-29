import Foundation

nonisolated struct SegmentEditingFeatures: Codable, Sendable {
    struct QualityObservation: Codable, Sendable {
        let actualTime: TimeInterval
        let technicalUsability: Double
    }

    static let schemaVersion = 2
    let schemaVersion: Int
    let sourceRevision: VideoTemporalAnalysis.SourceRevision
    let qualityObservations: [QualityObservation]
    let badSpans: [VideoTemporalAnalysis.Span]
    let usableRanges: [VideoTemporalAnalysis.Span]

    /// A quality observation supports at most 0.6 seconds on either side. The
    /// interval between consecutive observations must also be fully supported.
    static let endpointTolerance: TimeInterval = 0.6
    static let maximumSampleGap: TimeInterval = 1.2
    static let minimumQuality = 0.45

    static func make(temporal: VideoTemporalAnalysis,
                     observations: [QualityObservation]
    ) -> Self {
        let quality = observations.filter {
            $0.actualTime.isFinite && $0.technicalUsability.isFinite &&
            (0...1).contains($0.technicalUsability)
        }.sorted { $0.actualTime < $1.actualTime }
        let barriers = temporal.boundaries.map(\.pts)
        var bad: [VideoTemporalAnalysis.Span] = []
        var usable: [VideoTemporalAnalysis.Span] = []
        for coverage in temporal.covered where coverage.endPts > coverage.startPts {
            let cuts = ([coverage.startPts, coverage.endPts] + barriers.filter {
                $0 > coverage.startPts && $0 < coverage.endPts
            }).sorted()
            for (start, end) in zip(cuts, cuts.dropFirst()) where end > start {
                let local = quality.filter { $0.actualTime >= start && $0.actualTime < end }
                let badLocal = local.enumerated().compactMap { index, sample -> VideoTemporalAnalysis.Span? in
                    guard sample.technicalUsability < minimumQuality else { return nil }
                    let left = index == 0 ? start : (local[index - 1].actualTime + sample.actualTime) / 2
                    let right = index == local.count - 1 ? end : (sample.actualTime + local[index + 1].actualTime) / 2
                    return .init(startPts: left, endPts: right)
                }
                bad += badLocal
                let safeCuts = ([start, end] + badLocal.flatMap { [$0.startPts, $0.endPts] }).sorted()
                for (a, b) in zip(safeCuts, safeCuts.dropFirst()) where b > a {
                    let isBad = badLocal.contains { a < $0.endPts && b > $0.startPts }
                    let good = local.filter {
                        $0.technicalUsability >= minimumQuality && $0.actualTime >= a && $0.actualTime <= b
                    }
                    let covered = !isBad && good.first.map { $0.actualTime - a <= endpointTolerance } == true
                        && good.last.map { b - $0.actualTime <= endpointTolerance } == true
                        && zip(good, good.dropFirst()).allSatisfy {
                            $0.1.actualTime - $0.0.actualTime <= maximumSampleGap
                        }
                    if covered {
                        usable.append(.init(startPts: a, endPts: b))
                    } else if !isBad {
                        // Retain maximal supported interior runs, even if one endpoint
                        // of a larger visual partition lacks quality coverage.
                        var run: [QualityObservation] = []
                        func publish() {
                            guard let first = run.first, let last = run.last else { return }
                            let left = max(a, first.actualTime - endpointTolerance)
                            let right = min(b, last.actualTime + endpointTolerance)
                            guard right > left else { return }
                            usable.append(.init(startPts: left, endPts: right))
                        }
                        for sample in good {
                            if let last = run.last, sample.actualTime - last.actualTime > maximumSampleGap {
                                publish()
                                run = []
                            }
                            run.append(sample)
                        }
                        publish()
                    }
                }
            }
        }
        return .init(schemaVersion: schemaVersion, sourceRevision: temporal.sourceRevision,
                     qualityObservations: quality,
            badSpans: bad, usableRanges: usable)
    }
}
