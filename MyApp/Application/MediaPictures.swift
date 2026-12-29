import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// Small pictures of photos, videos and films for whoever shows them. Nothing is written.
nonisolated enum MediaPictures {
    struct Picture: Sendable {
        let image: CGImage
        /// The picture blurred to nothing but its colours.
        let soft: CGImage
        /// Length of a video; nil for a photo.
        let seconds: Double?
    }

    /// `maxHeight`: a grid of one line height needs no more of a tall picture.
    @concurrent
    static func picture(of url: URL, access: SourceAccess.Reference?, maxPixel: Int, maxHeight: Int? = nil) async -> Picture? {
        var access = access
        guard let lease = try? SourceAccess.acquire(&access, lastKnownPath: url.path) else { return nil }
        defer { withExtendedLifetime(lease) {} }
        if let image = photo(lease.url, maxPixel: maxPixel, maxHeight: maxHeight) { return soft(image).map { Picture(image: image, soft: $0, seconds: nil) } }
        let asset = AVURLAsset(url: lease.url)
        guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite,
              let image = await frames(of: lease.url, at: [min(1, seconds / 3)], maxPixel: maxPixel, maxHeight: maxHeight).first ?? nil else { return nil }
        return soft(image).map { Picture(image: image, soft: $0, seconds: seconds) }
    }

    /// Pictures of many files at once; nil for a file that cannot be read.
    @concurrent
    static func pictures(of files: [(url: URL, access: SourceAccess.Reference?)], maxPixel: Int, maxHeight: Int? = nil) async -> [Picture?] {
        await withTaskGroup(of: (Int, Picture?).self) { group in
            for (i, file) in files.enumerated() { group.addTask { (i, await picture(of: file.url, access: file.access, maxPixel: maxPixel, maxHeight: maxHeight)) } }
            var result = [Picture?](repeating: nil, count: files.count)
            for await (i, picture) in group { result[i] = picture }
            return result
        }
    }

    /// Frames of a film at these seconds; nil where there is none.
    @concurrent
    static func frames(of movie: URL, at seconds: [Double], maxPixel: Int, maxHeight: Int? = nil) async -> [CGImage?] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxHeight ?? maxPixel)
        generator.requestedTimeToleranceBefore = CMTime(value: 1, timescale: 10)
        generator.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 10)
        var result: [CGImage?] = []
        for second in seconds { result.append(try? await generator.image(at: CMTime(seconds: second, preferredTimescale: 600)).image) }
        return result
    }

    private static func photo(_ url: URL, maxPixel: Int, maxHeight: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        var maxPixel = maxPixel
        if let maxHeight, let facts = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
           let width = facts[kCGImagePropertyPixelWidth] as? Double, let height = facts[kCGImagePropertyPixelHeight] as? Double, width > 0, height > 0 {
            // From 5 on the camera was turned: the sides change places.
            let turned = (facts[kCGImagePropertyOrientation] as? Int ?? 1) > 4, aspect = turned ? height / width : width / height
            maxPixel = min(maxPixel, Int((Double(maxHeight) * max(1, aspect)).rounded(.up)))
        }
        return CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR,
        ] as CFDictionary)
    }

    private static let blur = CIContext(options: [.cacheIntermediates: false])

    /// The middle of the picture, 224 × 128, blurred.
    static func soft(_ image: CGImage) -> CGImage? {
        let size = CGSize(width: 224, height: 128)
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let scale = max(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        let filled = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: (size.width - filled.width) / 2, y: (size.height - filled.height) / 2, width: filled.width, height: filled.height))
        guard let small = context.makeImage().map({ CIImage(cgImage: $0) }) else { return nil }
        return blur.createCGImage(small.clampedToExtent().applyingGaussianBlur(sigma: 10), from: small.extent)
    }
}
