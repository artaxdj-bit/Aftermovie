import Foundation

nonisolated struct VisualMetricsSampleResult: Sendable {
    let sampleIndex: Int
    let timeOffset: TimeInterval?
    let analysis: MediaVisualMetrics
    let technicalUsability: Double?
    let saturation: Double?
}

nonisolated struct VisualMetricsAnalyzer: Sendable {
    func analyzeSamples(
        samples: [PreparedMediaSample], people: MediaPeopleAnalysis?,
        composition: CompositionMeasurements?, includeQuality: Bool = false,
        includeSaturation: Bool = false
    ) async -> [VisualMetricsSampleResult] {
        var values: [VisualMetricsSampleResult] = []
        for sample in samples {
            if Task.isCancelled { break }
            guard let pixels = sample.pixels(maximumDimension: 512, includeGradients: includeQuality)
            else { continue }
            let geometry =
                includeQuality
                ? QualityGeometry(
                people: people?.samples.first { $0.sampleIndex == sample.sampleIndex },
                composition: composition?.samples.first { $0.sampleIndex == sample.sampleIndex }
            ) : nil
            if let result = VisualFrameStatisticsReducer().reduce(
                pixels: pixels, geometry: geometry, includeSaturation: includeSaturation),
                let metrics = result.metrics
            {
                values.append(
                    .init(
                        sampleIndex: sample.sampleIndex, timeOffset: sample.timeOffset,
                        analysis: metrics, technicalUsability: result.technicalUsability,
                        saturation: result.saturation))
            }
        }
        return values
    }
    func technicalUsability(_ sample: PreparedMediaSample) -> Double? {
        guard let pixels = sample.pixels(maximumDimension: 512, includeGradients: true) else {
            return nil
        }
        return VisualFrameStatisticsReducer().reduce(
            pixels: pixels, geometry: QualityGeometry(people: nil, composition: nil),
            includeAppearance: false)?.technicalUsability
    }

}
