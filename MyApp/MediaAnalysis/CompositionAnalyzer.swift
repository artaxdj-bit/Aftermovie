import CoreVideo
import Foundation
import Vision

nonisolated struct CompositionAnalyzer: Sendable {
    private let maximumDimension = 512

    func analyze(
        samples preparedSamples: [PreparedMediaSample],
        people: MediaPeopleAnalysis? = nil
    ) async -> CompositionMeasurements? {
        var samples: [CompositionMeasurements.Sample] = []
        for prepared in preparedSamples {
            if Task.isCancelled { break }
            guard let image = prepared.image(maximumDimension: maximumDimension) else { continue }
            samples.append(sample(
                from: image,
                timeOffset: prepared.timeOffset,
                sampleIndex: prepared.sampleIndex,
                people: people?.samples.first { $0.sampleIndex == prepared.sampleIndex }
                ))
        }
        return samples.isEmpty ? nil : CompositionMeasurements(samples: samples)
    }

    private func sample(
        from image: CGImage,
        timeOffset: TimeInterval?,
        sampleIndex: Int,
        people: MediaPeopleAnalysis.Sample?
    ) -> CompositionMeasurements.Sample {
        let handler = VNImageRequestHandler(cgImage: image)

        let attentionRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        attentionRequest.revision = VNGenerateAttentionBasedSaliencyImageRequestRevision2

        let attention = perform(attentionRequest, with: handler)
            ? attentionRequest.results?.first.flatMap(attention(from:))
            : nil

        let foregroundRequest = VNGenerateForegroundInstanceMaskRequest()
        foregroundRequest.revision = VNGenerateForegroundInstanceMaskRequestRevision1

        let foregroundInstances = perform(foregroundRequest, with: handler)
            ? foregroundRequest.results?.first.map(foregroundInstances(from:))
            : nil

        let personRequest = VNGeneratePersonSegmentationRequest()
        personRequest.revision = VNGeneratePersonSegmentationRequestRevision1
        personRequest.qualityLevel = .balanced
        personRequest.outputPixelFormat = kCVPixelFormatType_OneComponent32Float

        _ = perform(personRequest, with: handler)
        let personRegion = personRequest.results?.first.flatMap {
            spatialDistribution(from: $0.pixelBuffer, includesSupportBounds: false)
        }
        let personMask = personRequest.results?.first.flatMap { grid(from: $0.pixelBuffer) }
        let personInstances = personMask.map {
            personInstances(from: $0, people: people?.people ?? [], foreground: foregroundInstances ?? [])
        } ?? []

        return CompositionMeasurements.Sample(
            sampleIndex: sampleIndex,
            timeOffset: timeOffset,
            attention: attention,
            foregroundInstances: foregroundInstances,
            personInstances: personInstances,
            personRegion: personRegion
        )
    }

    private func perform(_ request: VNRequest, with handler: VNImageRequestHandler) -> Bool {
        (try? handler.perform([request])) != nil
    }

    private func attention(
        from observation: VNSaliencyImageObservation
    ) -> CompositionMeasurements.Attention? {
        guard let distribution = spatialDistribution(
            from: observation.pixelBuffer,
            includesSupportBounds: false
        ) else {
            return nil
        }
        return CompositionMeasurements.Attention(
            center: distribution.center,
            standardDeviation: distribution.standardDeviation,
            salientRegions: observation.salientObjects?.map {
                boundingBox(from: $0.boundingBox)
            } ?? []
        )
    }

    private func foregroundInstances(
        from observation: VNInstanceMaskObservation
    ) -> [CompositionMeasurements.ForegroundInstance] {
        observation.allInstances.compactMap { index in
            guard let mask = try? observation.generateMask(
                forInstances: IndexSet(integer: index)
            ), let grid = grid(from: mask), let distribution = spatialDistribution(
                from: mask,
                includesSupportBounds: true
            ) else {
                return nil
            }
            return CompositionMeasurements.ForegroundInstance(
                index: index,
                spatialDistribution: distribution,
                mask: grid
            )
        }
    }

    private func personInstances(
        from personMask: MediaSpatialGrid,
        people: [MediaPeopleAnalysis.Person],
        foreground: [CompositionMeasurements.ForegroundInstance]
    ) -> [CompositionMeasurements.PersonInstance] {
        people.enumerated().compactMap { index, person in
            let box = person.boundingBox
            let inside = (0..<(personMask.width * personMask.height)).filter { cell in
                let point = personMask.point(column: cell % personMask.width, row: cell / personMask.width)
                return point.x >= box.x && point.x <= box.x + box.width
                    && point.y >= box.y && point.y <= box.y + box.height
            }
            let mass = inside.reduce(0.0) { $0 + personMask.value(column: $1 % personMask.width, row: $1 / personMask.width) }
            guard mass > 0 else { return nil }
            let match = foreground.map { instance in
                let shared = inside.reduce(0.0) { sum, cell in
                    sum + min(personMask.value(column: cell % personMask.width, row: cell / personMask.width),
                              instance.mask.value(column: cell % personMask.width, row: cell / personMask.width))
                }
                return (instance, shared / mass)
            }.max { $0.1 < $1.1 }
            let matched = match.flatMap { $0.1 >= 0.30 ? $0.0 : nil }
            var samples = [UInt8](repeating: 0, count: personMask.width * personMask.height)
            for cell in inside {
                let column = cell % personMask.width
                let row = cell / personMask.width
                let personValue = personMask.value(column: column, row: row)
                let value = matched.map { min(personValue, $0.mask.value(column: column, row: row)) }
                    ?? personValue
                samples[cell] = UInt8((value * 255).rounded())
            }
            return CompositionMeasurements.PersonInstance(
                personIndex: index, foregroundIndex: matched?.index,
                mask: MediaSpatialGrid(width: personMask.width, height: personMask.height, samples: samples)
            )
        }
    }

    private func grid(from buffer: CVPixelBuffer) -> MediaSpatialGrid? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let side = MediaSpatialGrid.side
        var samples = [UInt8](repeating: 0, count: side * side)
        for row in 0..<side {
            let sourceRow = min(height - 1, row * height / side)
            let address = base.advanced(by: sourceRow * stride)
            for column in 0..<side {
                let sourceColumn = min(width - 1, column * width / side)
                let value: Double
                switch format {
                case kCVPixelFormatType_OneComponent32Float:
                    value = Double(address.assumingMemoryBound(to: Float.self)[sourceColumn])
                case kCVPixelFormatType_OneComponent16Half:
                    value = Double(address.assumingMemoryBound(to: Float16.self)[sourceColumn])
                case kCVPixelFormatType_OneComponent8:
                    value = Double(address.assumingMemoryBound(to: UInt8.self)[sourceColumn]) / 255
                default: return nil
                }
                samples[row * side + column] = UInt8(((value.isFinite ? min(1, max(0, value)) : 0) * 255).rounded())
            }
        }
        return MediaSpatialGrid(width: side, height: side, samples: samples)
    }

    private func spatialDistribution(
        from pixelBuffer: CVPixelBuffer,
        includesSupportBounds: Bool
    ) -> CompositionMeasurements.SpatialDistribution? {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let weightAt: (Int, Int) -> Double
        switch pixelFormat {
        case kCVPixelFormatType_OneComponent32Float:
            weightAt = { row, column in
                let rowAddress = baseAddress.advanced(by: row * bytesPerRow)
                    .assumingMemoryBound(to: Float.self)
                return Double(rowAddress[column])
            }
        case kCVPixelFormatType_OneComponent16Half:
            weightAt = { row, column in
                let rowAddress = baseAddress.advanced(by: row * bytesPerRow)
                    .assumingMemoryBound(to: Float16.self)
                return Double(rowAddress[column])
            }
        case kCVPixelFormatType_OneComponent8:
            weightAt = { row, column in
                let rowAddress = baseAddress.advanced(by: row * bytesPerRow)
                    .assumingMemoryBound(to: UInt8.self)
                return Double(rowAddress[column]) / Double(UInt8.max)
            }
        default:
            return nil
        }
        var weightSum = 0.0
        var xSum = 0.0
        var ySum = 0.0
        var xSquaredSum = 0.0
        var ySquaredSum = 0.0
        var minX = width
        var minY = height
        var maxX = -1
        var maxY = -1

        for row in 0..<height {
            for column in 0..<width {
                let weight = max(0, weightAt(row, column))
                guard weight.isFinite, weight > 0 else { continue }
                let x = (Double(column) + 0.5) / Double(width)
                let y = 1 - (Double(row) + 0.5) / Double(height)
                weightSum += weight
                xSum += x * weight
                ySum += y * weight
                xSquaredSum += x * x * weight
                ySquaredSum += y * y * weight
                if includesSupportBounds {
                    minX = min(minX, column)
                    minY = min(minY, row)
                    maxX = max(maxX, column)
                    maxY = max(maxY, row)
                }
            }
        }
        guard weightSum > 0 else { return nil }

        let centerX = xSum / weightSum
        let centerY = ySum / weightSum
        let bounds: CompositionMeasurements.BoundingBox? =
            maxX >= minX && maxY >= minY
            ? CompositionMeasurements.BoundingBox(
                x: Double(minX) / Double(width),
                y: 1 - Double(maxY + 1) / Double(height),
                width: Double(maxX - minX + 1) / Double(width),
                height: Double(maxY - minY + 1) / Double(height)
            )
            : nil
        return CompositionMeasurements.SpatialDistribution(
            center: .init(x: centerX, y: centerY),
            standardDeviation: .init(
                x: sqrt(max(0, xSquaredSum / weightSum - centerX * centerX)),
                y: sqrt(max(0, ySquaredSum / weightSum - centerY * centerY))
            ),
            weightedCoverage: weightSum / Double(width * height),
            boundingBox: bounds
        )
    }

    private func boundingBox(
        from rect: CGRect
    ) -> CompositionMeasurements.BoundingBox {
        CompositionMeasurements.BoundingBox(
            x: rect.origin.x,
            y: rect.origin.y,
            width: rect.width,
            height: rect.height
        )
    }
}
