import CoreImage
@preconcurrency import CoreML
import CoreVideo
import Foundation

actor DFINENAnalyzer {
    private enum Configuration {
        static let inputSize = 640
        static let personConfidenceThreshold = 0.25
        static let objectConfidenceThreshold = 0.42
        static let duplicateIoU = 0.45
        static let conflictingLabelIoU = 0.82
        static let classLabels = [
            "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck",
            "boat", "traffic light", "fire hydrant", "stop sign", "parking meter", "bench",
            "bird", "cat", "dog", "horse", "sheep", "cow", "elephant", "bear", "zebra",
            "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
            "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove",
            "skateboard", "surfboard", "tennis racket", "bottle", "wine glass", "cup",
            "fork", "knife", "spoon", "bowl", "banana", "apple", "sandwich", "orange",
            "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
            "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse",
            "remote", "keyboard", "cell phone", "microwave", "oven", "toaster", "sink",
            "refrigerator", "book", "clock", "vase", "scissors", "teddy bear", "hair drier",
            "toothbrush",
        ]
    }

    private enum AnalyzerError: LocalizedError {
        case missingModel
        case inputBufferCreationFailed
        case missingOutput
        case unexpectedOutputShape

        var errorDescription: String? {
            switch self {
            case .missingModel: "Missing compiled dfine_n_coco.mlmodelc."
            case .inputBufferCreationFailed: "The image could not be prepared for D-FINE-N."
            case .missingOutput: "D-FINE-N did not return confidence and coordinates."
            case .unexpectedOutputShape: "D-FINE-N returned unexpected output dimensions."
            }
        }
    }

    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var cachedModel: MLModel?

    func analyze(
        samples: [PreparedMediaSample]
    ) async -> MediaObjectAnalysis? {
        guard !samples.isEmpty else {
            return nil
        }
        var results: [MediaObjectAnalysis.Sample] = []
        for sample in samples {
            if Task.isCancelled { break }

            do {
                let result = try await analyze(sample)
                results.append(result)
            } catch {
                if Task.isCancelled { break }
            }
        }
        return results.isEmpty ? nil : MediaObjectAnalysis(samples: results)
    }

    private func analyze(_ sample: PreparedMediaSample) async throws -> MediaObjectAnalysis.Sample {
        let input = try inputPixelBuffer(from: sample.sourceImage)
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: input)
        ])
        let prediction = try await model().prediction(from: provider)
        guard let confidence = prediction.featureValue(for: "confidence")?.multiArrayValue,
              let coordinates = prediction.featureValue(for: "coordinates")?.multiArrayValue else {
            throw AnalyzerError.missingOutput
        }
        guard confidence.shape.count == 2,
              coordinates.shape.count == 2,
              confidence.shape[0] == coordinates.shape[0],
              confidence.shape[1].intValue == Configuration.classLabels.count,
              coordinates.shape[1].intValue == 4 else {
            throw AnalyzerError.unexpectedOutputShape
        }

        var detections: [MediaObjectAnalysis.Detection] = []
        for row in 0..<confidence.shape[0].intValue {
            var bestClass = 0
            var bestScore = -Double.infinity
            for classIndex in Configuration.classLabels.indices {
                let score = confidence[[NSNumber(value: row), NSNumber(value: classIndex)]].doubleValue
                if score > bestScore {
                    bestScore = score
                    bestClass = classIndex
                }
            }
            let threshold = bestClass == 0
                ? Configuration.personConfidenceThreshold
                : Configuration.objectConfidenceThreshold
            guard bestScore.isFinite, bestScore >= threshold else {
                continue
            }
            let values = (0..<4).map {
                coordinates[[NSNumber(value: row), NSNumber(value: $0)]].doubleValue
            }
            guard values.allSatisfy(\.isFinite) else { continue }
            let x0 = max(0, min(1, values[0] - values[2] / 2))
            let y0 = max(0, min(1, values[1] - values[3] / 2))
            let x1 = max(0, min(1, values[0] + values[2] / 2))
            let y1 = max(0, min(1, values[1] + values[3] / 2))
            guard x1 > x0, y1 > y0 else { continue }
            detections.append(MediaObjectAnalysis.Detection(
                classLabel: Configuration.classLabels[bestClass],
                confidence: bestScore,
                boundingBox: MediaObjectAnalysis.BoundingBox(
                    x: x0, y: 1 - y1, width: x1 - x0, height: y1 - y0
                )
            ))
        }
        detections.sort { $0.confidence > $1.confidence }
        var kept: [MediaObjectAnalysis.Detection] = []
        for detection in detections {
            let duplicate = kept.contains { prior in
                let overlap = intersectionOverUnion(
                    detection.boundingBox,
                    prior.boundingBox
                )
                if detection.classLabel == prior.classLabel {
                    if detection.classLabel == "person" {
                        return PersonDetectionPostProcessor.isDuplicate(detection, of: prior)
                    }
                    if overlap >= Configuration.duplicateIoU { return true }
                    let smallerArea = min(
                        detection.boundingBox.width * detection.boundingBox.height,
                        prior.boundingBox.width * prior.boundingBox.height
                    )
                    return smallerArea > 0
                        && intersectionArea(detection.boundingBox, prior.boundingBox) / smallerArea > 0.88
                        && overlap > 0.25
                }
                return detection.classLabel != "person" && prior.classLabel != "person"
                    && overlap >= Configuration.conflictingLabelIoU
            }
            if !duplicate { kept.append(detection) }
        }
        return MediaObjectAnalysis.Sample(
            sampleIndex: sample.sampleIndex,
            timeOffset: sample.timeOffset,
            detections: PersonDetectionPostProcessor.removePeripheralPortraitFragments(from: kept)
        )
    }

    private func intersectionOverUnion(
        _ a: MediaObjectAnalysis.BoundingBox,
        _ b: MediaObjectAnalysis.BoundingBox
    ) -> Double {
        let intersection = intersectionArea(a, b)
        let union = a.width * a.height + b.width * b.height - intersection
        return union > 0 ? intersection / union : 0
    }

    private func intersectionArea(
        _ a: MediaObjectAnalysis.BoundingBox,
        _ b: MediaObjectAnalysis.BoundingBox
    ) -> Double {
        let width = max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
        let height = max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
        return width * height
    }

    private func model() async throws -> MLModel {
        if let cachedModel { return cachedModel }
        guard let url = Bundle.main.url(forResource: "dfine_n_coco", withExtension: "mlmodelc") else {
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
            Configuration.inputSize,
            Configuration.inputSize,
            kCVPixelFormatType_32ARGB,
            nil,
            &buffer
        )
        guard status == kCVReturnSuccess, let buffer else {
            throw AnalyzerError.inputBufferCreationFailed
        }
        let source = CIImage(cgImage: image)
        let resized = source.transformed(by: CGAffineTransform(
            scaleX: CGFloat(Configuration.inputSize) / source.extent.width,
            y: CGFloat(Configuration.inputSize) / source.extent.height
        ))
        ciContext.render(
            resized,
            to: buffer,
            bounds: CGRect(x: 0, y: 0, width: Configuration.inputSize, height: Configuration.inputSize),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return buffer
    }
}
