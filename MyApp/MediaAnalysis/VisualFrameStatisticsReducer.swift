import Foundation

nonisolated struct QualityRect: Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    init(_ value: MediaPeopleAnalysis.BoundingBox) {
        self.init(x: value.x, y: value.y, width: value.width, height: value.height)
    }

    init(_ value: CompositionMeasurements.BoundingBox) {
        self.init(x: value.x, y: value.y, width: value.width, height: value.height)
    }

    var area: Double { max(0, width) * max(0, height) }
    var edgeDistance: Double { min(x, y, 1 - x - width, 1 - y - height) }

    func pixelBounds(width pixelWidth: Int, height pixelHeight: Int) -> (
        minX: Int,
        maxX: Int,
        minY: Int,
        maxY: Int
    ) {
        let minX = max(0, min(pixelWidth - 1, Int(x * Double(pixelWidth))))
        let maxX = max(minX + 1, min(pixelWidth, Int((x + width) * Double(pixelWidth))))
        // Vision boxes use a bottom-left origin; CGContext rows are top-left.
        let minY = max(0, min(pixelHeight - 1, Int((1 - y - height) * Double(pixelHeight))))
        let maxY = max(minY + 1, min(pixelHeight, Int((1 - y) * Double(pixelHeight))))
        return (minX, maxX, minY, maxY)
    }
}

nonisolated struct QualityGeometry: Sendable {
    let subject: QualityRect?
    let importantRects: [QualityRect]

    init(
        people: MediaPeopleAnalysis.Sample?,
        composition: CompositionMeasurements.Sample?
    ) {
        let subject = Self.subjectRect(people: people, composition: composition)
        self.subject = subject
        importantRects =
            (people?.faces.map { QualityRect($0.boundingBox) } ?? [])
            + (people?.people.map { QualityRect($0.boundingBox) } ?? [])
            + (subject.map { [$0] } ?? [])
    }

    private static func subjectRect(
        people: MediaPeopleAnalysis.Sample?,
        composition: CompositionMeasurements.Sample?
    ) -> QualityRect? {
        if let person = people?.people.max(by: {
            QualityRect($0.boundingBox).area < QualityRect($1.boundingBox).area
        }) {
            return QualityRect(person.boundingBox)
        }
        if let region = composition?.personRegion {
            return region.boundingBox.map(QualityRect.init)
                ?? rect(center: region.center, spread: region.standardDeviation)
        }
        if let instance = composition?.foregroundInstances?.max(by: {
            $0.spatialDistribution.weightedCoverage < $1.spatialDistribution.weightedCoverage
        }) {
            return instance.spatialDistribution.boundingBox.map(QualityRect.init)
                ?? rect(
                    center: instance.spatialDistribution.center,
                    spread: instance.spatialDistribution.standardDeviation
                )
        }
        if let salient = composition?.attention?.salientRegions.max(by: {
            QualityRect($0).area < QualityRect($1).area
        }) {
            return QualityRect(salient)
        }
        if let attention = composition?.attention {
            return rect(center: attention.center, spread: attention.standardDeviation)
        }
        return nil
    }

    private static func rect(
        center: CompositionMeasurements.Point,
        spread: CompositionMeasurements.Point
    ) -> QualityRect {
        let width = min(1, max(0.08, spread.x * 4))
        let height = min(1, max(0.08, spread.y * 4))
        return QualityRect(
            x: max(0, min(1 - width, center.x - width / 2)),
            y: max(0, min(1 - height, center.y - height / 2)),
            width: width,
            height: height
        )
    }
}

/// Source appearance and the existing VIDEO usability formula, without descriptive grammar.
nonisolated struct VisualFrameStatisticsReducer: Sendable {
    struct Result {
        let metrics: MediaVisualMetrics?
        let saturation: Double?
        let technicalUsability: Double?
    }
    func reduce(
        pixels: PreparedPixelData, geometry: QualityGeometry?, includeAppearance: Bool = true,
        includeSaturation: Bool = false
    ) -> Result? {
        let width = pixels.width
        let height = pixels.height
        let count = width * height
        guard width > 2, height > 2 else { return nil }
        var sum = 0.0
        var squared = 0.0
        var saturation = 0.0
        var warmth = 0.0
        var clipped = 0
        var sharpness = 0.0
        var sharpCount = 0
        var subjectGradient = 0.0
        var subjectCount = 0
        var noiseHistogram = geometry == nil ? [] : [Int](repeating: 0, count: 4096)
        var noiseCount = 0
        let bounds = geometry?.subject?.pixelBounds(width: width, height: height)
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let red = pixels.red[i]
                let green = pixels.green[i]
                let blue = pixels.blue[i]
                let luminance = pixels.luminance[i]
                if includeAppearance {
                    sum += luminance
                    squared += luminance * luminance
                    warmth += red - blue
                }
                guard geometry != nil || includeSaturation else { continue }
                let maximum = max(red, green, blue)
                let minimum = min(red, green, blue)
                if includeSaturation { saturation += maximum == 0 ? 0 : (maximum - minimum) / maximum }
                guard geometry != nil else { continue }
                clipped += (maximum >= 1 ? 1 : 0) + (minimum <= 0 ? 1 : 0)
                let gradient = pixels.gradient[i]
                if let b = bounds, x >= b.minX, x < b.maxX, y >= b.minY, y < b.maxY {
                    subjectGradient += gradient
                    subjectCount += 1
                }
                if x > 0, x < width - 1, y > 0, y < height - 1 {
                    sharpness += gradient
                    sharpCount += 1
                    if !x.isMultiple(of: 2), !y.isMultiple(of: 2), gradient < 0.12 {
                        let local =
                            (pixels.luminance[i - 1] + pixels.luminance[i + 1] + pixels.luminance[i - width]
                                + pixels.luminance[i + width]) / 4
                        let residual = abs(luminance - local)
                        noiseHistogram[min(Int(min(1, max(0, residual)) * 4096), 4095)] += 1
                        noiseCount += 1
                    }
                }
            }
        }
        let n = Double(count)
        let mean = sum / n
        let metrics =
            includeAppearance
            ? MediaVisualMetrics(
                brightness: mean, contrast: sqrt(max(0, squared / n - mean * mean)), warmth: warmth / n)
            : nil
        let measuredSaturation = includeSaturation ? saturation / n : nil
        guard let geometry else {
            return .init(metrics: metrics, saturation: measuredSaturation, technicalUsability: nil)
        }
        func clamp(_ value: Double) -> Double { min(1, max(0, value)) }
        let global = clamp((sharpCount > 0 ? sharpness / Double(sharpCount) : 0) / 0.30)
        let clipping = clamp(1 - 1.5 * Double(clipped) / n)
        var weighted = 0.45 * global + 0.20 * clipping
        var weight = 0.65
        if subjectCount > 0 {
            weighted =
                0.25 * global + 0.20 * clamp(subjectGradient / Double(subjectCount) / 0.30) + 0.20
                * clipping
        }
        if noiseCount > max(64, count / 200) {
            let lower = (noiseCount - 1) / 2
            let upper = noiseCount / 2
            var accumulated = 0
            var low: Double?
            var median = 0.0
            for (index, frequency) in noiseHistogram.enumerated() {
            accumulated += frequency
            let value = (Double(index) + 0.5) / 4096
                if low == nil, accumulated > lower { low = value }
                if accumulated > upper {
                    median = ((low ?? value) + value) / 2
                    break
                }
            }
            weighted += 0.20 * (median < 0.018 ? 1 : median > 0.045 ? 0.25 : 0.65)
            weight += 0.20
        }
        if let margin = geometry.importantRects.map(\.edgeDistance).min() {
            weighted += 0.15 * (margin <= 0.035 ? 0.25 : margin >= 0.12 ? 1 : 0.65)
            weight += 0.15
        }
        return .init(
            metrics: metrics, saturation: measuredSaturation, technicalUsability: clamp(weighted / weight)
        )
    }
}
