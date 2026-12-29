import CoreImage
@preconcurrency import CoreML
import CoreVideo
import Foundation

nonisolated struct DepthAnalyzerSampleResult: Sendable {
    let sampleIndex: Int
    let spatialDepth: MediaSpatialGrid
    let foregroundBackgroundSeparation: Double
}

actor DepthAnythingAnalyzer {
    nonisolated private enum AnalyzerError: LocalizedError {
        case missingModel
        case inputBufferCreationFailed
        case missingOutput
        case unsupportedOutputPixelFormat(OSType)
        case invalidDepthOutput

        var errorDescription: String? {
            switch self {
            case .missingModel:
                "Missing compiled DepthAnythingV2SmallF16.mlmodelc."
            case .inputBufferCreationFailed:
                "The image could not be converted to the Depth Anything 518×392 input."
            case .missingOutput:
                "Depth Anything did not produce the expected depth image."
            case .unsupportedOutputPixelFormat(let format):
                "Depth Anything returned unsupported pixel format \(format)."
            case .invalidDepthOutput:
                "Depth Anything returned an invalid or constant depth map."
            }
        }
    }

    nonisolated private enum Configuration {
        static let inputWidth = 518
        static let inputHeight = 392
        static let lowerNormalizationPercentile = 0.02
        static let upperNormalizationPercentile = 0.98
        static let histogramBinCount = 64
    }

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var cachedModel: MLModel?

    func analyzeSamples(
        samples preparedSamples: [PreparedMediaSample]
    ) async -> [DepthAnalyzerSampleResult] {
        var samples: [DepthAnalyzerSampleResult] = []
        for prepared in preparedSamples {
            if Task.isCancelled { break }
            do {
                samples.append(try await analyze(
                    image: prepared.sourceImage,
                        sampleIndex: prepared.sampleIndex
                    ))
            } catch {
                if Task.isCancelled { break }
            }
        }
        return samples
    }

    private func analyze(
        image: CGImage,
        sampleIndex: Int
    ) async throws -> DepthAnalyzerSampleResult {

        let input = try inputPixelBuffer(from: image)
        let model = try await model()
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: input)
        ])
        let prediction = try await model.prediction(from: provider)
        guard let depth = prediction.featureValue(for: "depth")?.imageBufferValue else {
            throw AnalyzerError.missingOutput
        }
        let normalized = try normalizedDepthValues(from: depth)
        let spatialDepth = downsampleDepth(
            normalized,
            width: CVPixelBufferGetWidth(depth),
            height: CVPixelBufferGetHeight(depth)
        )
        let validDepth = normalized.filter(\.isFinite)
        let separation = otsuSeparation(validDepth)

        return .init(
            sampleIndex: sampleIndex, spatialDepth: spatialDepth,
            foregroundBackgroundSeparation: separation)
    }

    private func model() async throws -> MLModel {
        if let cachedModel {
            return cachedModel
        }
        guard let url = Bundle.main.url(
            forResource: "DepthAnythingV2SmallF16",
            withExtension: "mlmodelc"
        ) else {
            throw AnalyzerError.missingModel
        }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        let loaded = try await MLModel.load(contentsOf: url, configuration: configuration)
        cachedModel = loaded
        return loaded
    }

    private func inputPixelBuffer(from image: CGImage) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            Configuration.inputWidth,
            Configuration.inputHeight,
            kCVPixelFormatType_32ARGB,
            nil,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw AnalyzerError.inputBufferCreationFailed
        }

        // The official Core ML sample stretches the already-oriented image to
        // the model's fixed 518×392 canvas; it does not crop or preserve aspect ratio.
        let source = CIImage(cgImage: image)
        let scaleX = CGFloat(Configuration.inputWidth) / source.extent.width
        let scaleY = CGFloat(Configuration.inputHeight) / source.extent.height
        let resized = source.transformed(by: CGAffineTransform(scaleX: scaleX, y: scaleY))
        ciContext.render(
            resized,
            to: buffer,
            bounds: CGRect(
                x: 0,
                y: 0,
                width: Configuration.inputWidth,
                height: Configuration.inputHeight
            ),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return buffer
    }

    private func normalizedDepthValues(from buffer: CVPixelBuffer) throws -> [Double] {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(buffer) else {
            throw AnalyzerError.invalidDepthOutput
        }

        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        var raw: [Double] = []
        raw.reserveCapacity(width * height)
        for row in 0..<height {
            let rowAddress = baseAddress.advanced(by: row * bytesPerRow)
            switch format {
            case kCVPixelFormatType_OneComponent16Half:
                let values = rowAddress.assumingMemoryBound(to: Float16.self)
                for column in 0..<width {
                    let value = Double(values[column])
                    raw.append(value)
                }
            case kCVPixelFormatType_OneComponent32Float:
                let values = rowAddress.assumingMemoryBound(to: Float.self)
                for column in 0..<width {
                    let value = Double(values[column])
                    raw.append(value)
                }
            default:
                throw AnalyzerError.unsupportedOutputPixelFormat(format)
            }
        }

        let sorted = raw.filter(\.isFinite).sorted()
        guard sorted.count >= 2 else { throw AnalyzerError.invalidDepthOutput }
        let lower = percentile(sorted, at: Configuration.lowerNormalizationPercentile)
        let upper = percentile(sorted, at: Configuration.upperNormalizationPercentile)
        let range = upper - lower
        guard range.isFinite, range > Double.ulpOfOne else {
            throw AnalyzerError.invalidDepthOutput
        }

        // Depth Anything V2 emits relative disparity (larger = nearer).
        // The module exposes one internal convention only: 0 = near, 1 = far.
        return raw.map { $0.isFinite ? clampedUnit((upper - $0) / range) : .nan }
    }

    private func downsampleDepth(_ values: [Double], width: Int, height: Int) -> MediaSpatialGrid {
        let side = MediaSpatialGrid.side
        let samples = (0..<(side * side)).map { index -> UInt8 in
            let row = min(height - 1, (index / side) * height / side)
            let column = min(width - 1, (index % side) * width / side)
            let value = values[row * width + column]
            return UInt8(((value.isFinite ? value : 1) * 255).rounded())
        }
        return MediaSpatialGrid(width: side, height: side, samples: samples)
    }

    private func otsuSeparation(_ values: [Double]) -> Double {
        let count = Configuration.histogramBinCount
        var histogram = Array(repeating: 0.0, count: count)
        for value in values {
            let index = min(Int(clampedUnit(value) * Double(count)), count - 1)
            histogram[index] += 1
        }
        let sampleCount = Double(values.count)
        let centers = (0..<count).map { (Double($0) + 0.5) / Double(count) }
        let totalMean = zip(histogram, centers).reduce(0) { $0 + $1.0 * $1.1 }
            / sampleCount
        let totalVariance = zip(histogram, centers).reduce(0) {
            let delta = $1.1 - totalMean
            return $0 + $1.0 * delta * delta
        } / sampleCount
        guard totalVariance > Double.ulpOfOne else { return 0 }

        var backgroundWeight = 0.0
        var backgroundSum = 0.0
        var maximumBetweenVariance = 0.0
        for index in 0..<(count - 1) {
            backgroundWeight += histogram[index] / sampleCount
            backgroundSum += histogram[index] * centers[index] / sampleCount
            let foregroundWeight = 1 - backgroundWeight
            guard backgroundWeight > 0, foregroundWeight > 0 else { continue }
            let backgroundMean = backgroundSum / backgroundWeight
            let foregroundMean = (totalMean - backgroundSum) / foregroundWeight
            let delta = backgroundMean - foregroundMean
            maximumBetweenVariance = max(
                maximumBetweenVariance,
                backgroundWeight * foregroundWeight * delta * delta
            )
        }
        return clampedUnit(maximumBetweenVariance / totalVariance)
    }

    private func percentile(_ sorted: [Double], at fraction: Double) -> Double {
        guard sorted.count > 1 else { return sorted.first ?? 0 }
        let position = clampedUnit(fraction) * Double(sorted.count - 1)
        let lowerIndex = Int(position.rounded(.down))
        let upperIndex = Int(position.rounded(.up))
        let weight = position - Double(lowerIndex)
        return sorted[lowerIndex] * (1 - weight) + sorted[upperIndex] * weight
    }

    private func clampedUnit(_ value: Double) -> Double {
        min(max(value, 0), 1)
    }

}
