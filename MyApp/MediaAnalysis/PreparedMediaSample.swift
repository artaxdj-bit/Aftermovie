import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

nonisolated struct PreparedPixelData: Sendable {
    let width: Int
    let height: Int
    let red: [Double]
    let green: [Double]
    let blue: [Double]
    let luminance: [Double]
    let gradient: [Double]
}

nonisolated final class PreparedMediaSample: @unchecked Sendable {
    enum PreparationError: LocalizedError {
        case imageDecodeFailed
        case invalidVideoDuration

        var errorDescription: String? {
            switch self {
            case .imageDecodeFailed:
                "The source image could not be decoded and oriented."
            case .invalidVideoDuration:
                "The video duration is unavailable for shared frame preparation."
            }
        }
    }

    let sourceImage: CGImage
    let sampleIndex: Int
    let timeOffset: TimeInterval?

    private let lock = NSLock()
    private var images: [Int: CGImage] = [:]

    init(
        sourceImage: CGImage,
        sampleIndex: Int,
        timeOffset: TimeInterval?
    ) {
        self.sourceImage = sourceImage
        self.sampleIndex = sampleIndex
        self.timeOffset = timeOffset
    }

    static func image(
        source: CGImageSource,
        width: Int,
        height: Int
    ) throws -> PreparedMediaSample {

        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR,
                ] as CFDictionary)
        else {
            throw PreparationError.imageDecodeFailed
        }
        return PreparedMediaSample(
            sourceImage: image,
            sampleIndex: 0,
            timeOffset: nil
        )
    }

    static func video(
        asset: AVURLAsset,
        duration: CMTime,
        temporal: VideoTemporalAnalysis? = nil
    ) async throws -> [PreparedMediaSample] {
        let seconds = duration.seconds
        guard seconds.isFinite, seconds > 0 else {
            throw PreparationError.invalidVideoDuration
        }
        // Container duration may include an audio-only tail. Do not request model
        // anchors there; temporal coverage still records that unsupported tail.
        var samplingDuration = seconds
        if let track = try await asset.loadTracks(withMediaType: .video).first {
            let range = try await track.load(.timeRange)
            let videoEnd = CMTimeRangeGetEnd(range).seconds
            if videoEnd.isFinite, videoEnd > 0 { samplingDuration = min(seconds, videoEnd) }
        }
        let generator = SourceFrameGenerator(url: asset.url)
        do {
            var samples: [PreparedMediaSample] = []
            let requestedTimes = samplingTimes(duration: samplingDuration, temporal: temporal)
            for (sampleIndex, requestedSeconds) in requestedTimes.enumerated() {
                try Task.checkCancellation()
                let requestedTime = CMTime(
                    seconds: requestedSeconds,
                    preferredTimescale: 600
                )

                if let frame = try? await generator.image(at: requestedTime) {
                    try Task.checkCancellation()
                    if samples.contains(where: { abs(($0.timeOffset ?? -1) - frame.actualTime.seconds) < 0.02 }) { continue }
                    samples.append(PreparedMediaSample(
                        sourceImage: frame.image,
                        sampleIndex: sampleIndex,
                        timeOffset: frame.actualTime.seconds
                        ))
                }
                try Task.checkCancellation()
            }
            return samples
        }
    }

    /// Bounded full-model tier: endpoints, cut-adjacent samples and uniform temporal
    /// support. Long clips explicitly retain gaps instead of pretending full coverage.
    static func samplingTimes(duration: Double, temporal: VideoTemporalAnalysis?) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [] }
        let end = max(0, duration - min(0.05, duration / 4))
        var priority = [min(0.05, duration / 4), end]
        for boundary in temporal?.boundaries ?? [] {
            priority += [max(0, boundary.precedingPts - 0.1), min(end, boundary.pts + 0.1)]
        }
        var informative: [Double] = []
        for change in (temporal?.observedChanges ?? []).filter({ $0.difference >= 0.08 }).sorted(by: { $0.difference > $1.difference }) {
            if informative.count >= 8 { break }
            if !informative.contains(where: { abs($0 - change.pts) < 0.5 }) { informative.append(min(end, change.pts)) }
        }
        var uniform: [Double] = []
        let step = max(2.0, duration / 20)
        var time = min(0.5, duration / 2)
        while time < end { uniform.append(time)
            time += step }
        var chosen: [Double] = []
        for time in priority + uniform + informative + [duration * 0.1, duration * 0.5, duration * 0.9] {
            if chosen.count >= 32 { break }
            if !chosen.contains(where: { abs($0 - time) < 0.15 }) { chosen.append(time) }
        }
        return chosen.sorted()
    }

    func image(maximumDimension: Int) -> CGImage? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = images[maximumDimension] { return cached }

        guard let image = resizedImage(maximumDimension: maximumDimension) else { return nil }
        images[maximumDimension] = image
        return image
    }

    func pixels(maximumDimension: Int, includeGradients: Bool = false) -> PreparedPixelData? {
        lock.lock()
        defer { lock.unlock() }

        let image: CGImage
        if let cached = images[maximumDimension] {
            image = cached
        } else {
            guard let resized = resizedImage(maximumDimension: maximumDimension) else { return nil }
            image = resized
            images[maximumDimension] = image
        }

        let width = image.width
        let height = image.height
        guard width > 4, height > 4 else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let address = raw.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: address,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard rendered else { return nil }

        let count = width * height
        var red = [Double](repeating: 0, count: count)
        var green = red
        var blue = red
        var luminance = red
        for index in 0..<count {
            let offset = index * 4
            red[index] = Double(bytes[offset]) / 255
            green[index] = Double(bytes[offset + 1]) / 255
            blue[index] = Double(bytes[offset + 2]) / 255
            luminance[index] = 0.2126 * red[index] + 0.7152 * green[index] + 0.0722 * blue[index]
        }
        var gradient = includeGradients ? [Double](repeating: 0, count: count) : []
        if includeGradients {
            for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let tl = luminance[i - width - 1]
                let t = luminance[i - width]
                let tr = luminance[i - width + 1]
                let l = luminance[i - 1]
                let r = luminance[i + 1]
                let bl = luminance[i + width - 1]
                let b = luminance[i + width]
                let br = luminance[i + width + 1]
                let gx = -tl - 2 * l - bl + tr + 2 * r + br
                let gy = -tl - 2 * t - tr + bl + 2 * b + br
                    gradient[i] = hypot(gx, gy)
                }
            }
        }
        let value = PreparedPixelData(
            width: width,
            height: height,
            red: red,
            green: green,
            blue: blue,
            luminance: luminance,
            gradient: gradient
        )
        return value
    }

    // Called with lock held by image(maximumDimension:) or pixels(maximumDimension:).
    private func resizedImage(maximumDimension: Int) -> CGImage? {
        let longestSide = max(sourceImage.width, sourceImage.height)
        if longestSide <= maximumDimension { return sourceImage }
        let scale = Double(maximumDimension) / Double(longestSide)
        let width = max(1, Int((Double(sourceImage.width) * scale).rounded()))
        let height = max(1, Int((Double(sourceImage.height) * scale).rounded()))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        return bytes.withUnsafeMutableBytes { raw in
            guard let address = raw.baseAddress,
                  let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(
                    data: address,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return nil }
            context.interpolationQuality = .high
            context.draw(sourceImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return context.makeImage()
        }
    }
}
