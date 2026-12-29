import AVFoundation
import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
import ImageIO

nonisolated enum RenderError: LocalizedError {
    case noSavedPlan
    case unsupportedPlan
    case sourceUnavailable(UUID)
    case imageDecodeFailed(UUID)
    case videoDecodeFailed(UUID)
    case cannotCreateFrame
    case writerFailed(String)
    case operationUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .noSavedPlan: "No saved montage plan is available."
        case .unsupportedPlan: "The plan requires unsupported timing, sources, or transitions."
        case .sourceUnavailable(let id): "Source \(id) is unavailable."
        case .imageDecodeFailed(let id): "Photo source \(id) cannot be decoded as an SDR image."
        case .videoDecodeFailed(let id): "Video source \(id) cannot be decoded at its selected trim."
        case .cannotCreateFrame: "The output frame could not be created."
        case .operationUnavailable(let message): "Render operation unavailable: \(message)"
        case .writerFailed(let message): "Video export failed: \(message)"
        }
    }
}

nonisolated struct RenderSourceObservation: Codable, Sendable {
    let sourceID: UUID
    let frames: FrameRange
    let sourceRange: SourceRange?
    var renderedFrames: Int64 = 0
    var firstSelectedPTS: Double? = nil
    var lastSelectedPTS: Double? = nil
    var layers: [RenderSourceObservation]? = nil
}

nonisolated struct ExportResult: Sendable {
    let url: URL
    let frameCount: Int64
    let width: Int
    let height: Int
    let framesPerSecond: Int
    let renderedSources: [RenderSourceObservation]
}

/// Render policy: 1280x720 SDR Rec.709, 30 fps, safe photo fill or aspect fit.
nonisolated enum FramingDecision {
    case fit
    /// Normalized source-image crop, in ImageIO/Vision's oriented image coordinates.
    case fill(CGRect, sourceAspect: CGFloat)

    static func safeCrop(protected: CGRect, sourceAspect: CGFloat, aspect: CGFloat) -> Self {
        guard protected.isFiniteAndInsideUnit, sourceAspect > 0, aspect > 0 else { return .fit }
        let protected = protected.insetBy(dx: -0.04, dy: -0.04)
            .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        let cropWidth = min(1, aspect / sourceAspect)
        let cropHeight = min(1, sourceAspect / aspect)
        guard protected.width <= cropWidth, protected.height <= cropHeight else { return .fit }
        let x = min(max(protected.midX - cropWidth / 2, 0), 1 - cropWidth)
        let y = min(max(protected.midY - cropHeight / 2, 0), 1 - cropHeight)
        let crop = CGRect(x: x, y: y, width: cropWidth, height: cropHeight)
        return crop.contains(protected) ? .fill(crop, sourceAspect: sourceAspect) : .fit
    }
}

private extension CGRect {
    nonisolated var isFiniteAndInsideUnit: Bool {
        [minX, minY, maxX, maxY].allSatisfy(\.isFinite) &&
            width > 0 && height > 0 && minX >= 0 && minY >= 0 && maxX <= 1 && maxY <= 1
    }
}

nonisolated struct RenderPlanCompiler {
    /// AVFoundation representation of the domain MusicTimelineMapping.
    struct MusicMap: Sendable {
        let url: URL
        let sourceStart: CMTime
        let timelineStart: CMTime
        let duration: CMTime
        let gain: Float
        /// Length of the final picture fade (`MontagePlan.Shot.fadeOutFrames`); nil without one.
        var pictureFade: CMTime? = nil
        /// Export and its diagnostic trace use the same values.
        var fadeIn: CMTime {
            CMTimeMinimum(CMTimeMultiplyByFloat64(duration, multiplier: 0.5),
                          CMTime(seconds: 0.01, preferredTimescale: 48_000))
        }
        /// Ends with the music, together with the picture fade; without one, 0.25 s.
        var fadeOut: CMTime {
            let half = CMTimeMultiplyByFloat64(duration, multiplier: 0.5)
            return CMTimeMinimum(pictureFade ?? CMTime(seconds: 0.25, preferredTimescale: 48_000), half)
        }
    }

    struct Segment: Sendable {
        let sourceID: UUID
        let url: URL
        let kind: MediaKind
        var frames: FrameRange
        let sourceRange: SourceRange?
        let transition: TransitionDecision
        var montageShot: MontagePlan.Shot? = nil
        var layers: [Segment] = []
    }

    func compile(_ plan: TimelinePlan, sources: [UUID: URL], cards: [UUID: MediaCard] = [:]) throws -> [Segment] {
        guard plan.validate().isValid,
              plan.request.timebase == Timebase(framesPerSecondNumerator: 30, framesPerSecondDenominator: 1)
        else { throw RenderError.unsupportedPlan }
        return try plan.items.map { item in
            guard let sourceURL = sources[item.source.mediaID] else {
                throw RenderError.sourceUnavailable(item.source.mediaID)
            }
            var result = Segment(sourceID: item.source.mediaID, url: sourceURL,
                           kind: item.source.kind, frames: item.timelineRange,
                           sourceRange: item.sourceRange, transition: item.transition)
            result.montageShot = item.montageShot
            result.layers = try item.executionLayers.map { layer in
                guard let url = sources[layer.source.mediaID] else { throw RenderError.sourceUnavailable(layer.source.mediaID) }
                return Segment(sourceID:layer.source.mediaID,url:url,kind:layer.source.kind,frames:item.timelineRange,sourceRange:layer.sourceRange,transition:.cut)
            }
            return result
        }
    }

    /// Soft joint (`Transition.outgoingFrames` of the next shot): the outgoing VIDEO continues on its native
    /// frames after its Trim for the incoming window. The persisted source range and Trim are unchanged;
    /// MontageTimelineCompiler has proven these frames legal (accepted Trim candidate of the same Event).
    static func tail(of segment: Segment, next: Segment?) -> Segment? {
        guard let frames = next?.montageShot?.transition.outgoingFrames, frames > 0, segment.kind == .video,
              let shot = segment.montageShot, let range = segment.sourceRange,
              range.end.denominator > 0, shot.playbackRate.isFinite, shot.playbackRate > 0 else { return nil }
        let ticks = Int64((Double(frames)/30*shot.playbackRate*Double(range.end.denominator)).rounded(.down))
        guard ticks > 0 else { return nil }
        var tail = Segment(sourceID:segment.sourceID,url:segment.url,kind:.video,
            frames:FrameRange(start:segment.frames.end,end:segment.frames.end+Int64(frames)),
            sourceRange:SourceRange(start:range.end,end:RationalTime(numerator:range.end.numerator+ticks,denominator:range.end.denominator)),
            transition:.cut)
        tail.montageShot = shot
        return tail
    }

    /// `fadeOutFrames`: the final picture fade (`MontagePlan.Shot.fadeOutFrames`); the music fades out with it.
    func compileMusic(_ selection: MusicSelection?, sourceURL: URL?,
                      durationFrames: Int64, fadeOutFrames: Int? = nil) async throws -> MusicMap? {
        guard let selection else { return nil }
        guard !selection.sourcePath.isEmpty else { throw RenderError.unsupportedPlan }
        guard let url = sourceURL else { throw RenderError.unsupportedPlan }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw RenderError.writerFailed("Selected music is unavailable")
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw RenderError.writerFailed("Selected music has no audio track")
        }
        let sourceDuration = try await asset.load(.duration)
        let total = CMTime(value: durationFrames, timescale: Int32(RenderAdapter.fps))
        guard let mapping = MusicTimelineMapping(selection: selection,
            sourceDuration: sourceDuration.seconds, timelineDuration: total.seconds) else {
            throw RenderError.unsupportedPlan
        }
        let sourceStart = CMTime(seconds: mapping.sourceStart, preferredTimescale: 48_000)
        let timelineStart = CMTime(seconds: mapping.timelineStart, preferredTimescale: 48_000)
        let duration = CMTime(seconds: mapping.duration, preferredTimescale: 48_000)
        guard duration > .zero, selection.gain > 0 else { return nil }
        return MusicMap(url: url, sourceStart: sourceStart, timelineStart: timelineStart, duration: duration,
                        gain: Float(selection.gain),
                        pictureFade: fadeOutFrames.map { CMTime(value: Int64($0), timescale: Int32(RenderAdapter.fps)) })
    }
}

nonisolated struct RenderPreflight {
    /// PHOTO decode four at a time, VIDEO one after another; the error is that of the first segment that fails its group.
    func check(_ segments: [RenderPlanCompiler.Segment],
               viewport: CGRect = CGRect(x:0,y:0,width:1280,height:720)) async throws {
        // Panels show the PHOTO before them again: a layer is checked once.
        var seen = Set<String>()
        let all = segments.flatMap { $0.layers + [$0] }.filter { seen.insert("\($0.url.path)#\($0.montageShot?.occurrence ?? -1)#\($0.kind)").inserted || $0.kind != .image }
        let photos = all.filter { $0.kind == .image }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for (i, segment) in photos.enumerated() {
                if i >= 4 { try await group.next() }
                group.addTask { try await checkEach([segment],viewport:viewport) }
            }
            try await group.waitForAll()
        }
        try await checkEach(all.filter { $0.kind != .image },viewport:viewport)
    }

    private func checkEach(_ segments: [RenderPlanCompiler.Segment], viewport: CGRect) async throws {
        for segment in segments {
            try Task.checkCancellation()
            var geometrySource: CGImage?
            guard FileManager.default.isReadableFile(atPath: segment.url.path) else {
                throw RenderError.sourceUnavailable(segment.sourceID)
            }
            if segment.kind == .image {
                guard let source = CGImageSourceCreateWithURL(segment.url as CFURL, nil),
                      CGImageSourceGetCount(source) > 0,
                      let image = Self.orientedImage(source: source) else {
                    throw RenderError.imageDecodeFailed(segment.sourceID)
                }
                geometrySource = image
            } else {
                let asset = AVURLAsset(url: segment.url)
                guard try await !asset.loadTracks(withMediaType: .video).isEmpty,
                      let range = segment.sourceRange,
                      let end = SourceTimeMapper.time(range.end),
                      let duration = try? await asset.load(.duration),
                      end <= duration, end > .zero else {
                    throw RenderError.videoDecodeFailed(segment.sourceID)
                }
                // Decode endpoints with native seeks, without scanning the whole trim.
                // Interior decode failures still fail export explicitly, never replace a source.
                let firstDecoder = try await VideoSourceDecoder(segment: segment)
                let lastFrame = segment.frames.end-1
                guard let first = SourceTimeMapper.time(for: segment.frames.start, in: segment),
                      let last = SourceTimeMapper.time(for: lastFrame, in: segment) else {
                    throw RenderError.videoDecodeFailed(segment.sourceID)
                }
                geometrySource = try await firstDecoder.image(at: first,within: range)
                if let issue = firstDecoder.geometryIssue {
                    throw RenderError.operationUnavailable("geometry unsupportedOperation: "+issue)
                }
                let lastDecoder = try await VideoSourceDecoder(segment: segment,initialTime: last)
                _ = try await lastDecoder.image(at: last,within: range)
            }
            if let shot = segment.montageShot, let image = geometrySource {
                try MontageShotExecution.validate(shot)
                _ = try MontagePixelExecutor.canonicalSource(CIImage(cgImage:image),shot:shot)
                guard viewport.width == 1280, viewport.height == 720 else {
                    throw RenderError.operationUnavailable("MontagePlan source/delivery raster mismatch: \(segment.sourceID)")
                }
            }
        }
    }

    /// The ImageIO display transform matches PreparedMediaSample.image used by analysis. HDR PHOTO (HLG, PQ) are converted
    /// to SDR by ImageIO; every other PHOTO is decoded as it is (a gain map is not applied).
    static func orientedImage(source: CGImageSource, maximumPixels: Int = 4096) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixels,
            kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR
        ] as CFDictionary)
    }
}

nonisolated struct SourceTimeMapper {
    static func time(_ value: RationalTime) -> CMTime? {
        guard value.denominator > 0, value.denominator <= Int32.max else { return nil }
        return CMTime(value: value.numerator, timescale: Int32(value.denominator))
    }

    static func time(for frame: Int64, in segment: RenderPlanCompiler.Segment) -> CMTime? {
        guard let range = segment.sourceRange, let start = time(range.start) else { return nil }
        if segment.montageShot != nil, let end = time(range.end), let length = segment.frames.length, length > 0 {
            return start + CMTimeMultiplyByFloat64(end-start, multiplier: Double(frame-segment.frames.start)/Double(length))
        }
        return nil
    }

}

/// Local seam for sequential sample retrieval and its terminal status. `copyNext` yields nil on reader failure
/// as well as at the end; only the reader status tells them apart.
nonisolated struct VideoDecoderSampleReader {
    let status: () -> AVAssetReader.Status
    let copyNext: () async -> CMSampleBuffer?

    func check(sourceID: UUID) throws {
        try Task.checkCancellation()
        switch status() {
        case .reading, .completed: break
        case .cancelled: throw CancellationError()
        case .failed, .unknown: throw RenderError.videoDecodeFailed(sourceID)
        @unknown default: throw RenderError.videoDecodeFailed(sourceID)
        }
    }

    func next(sourceID: UUID) async throws -> CMSampleBuffer? {
        try check(sourceID: sourceID)
        let sample = await copyNext()
        try check(sourceID: sourceID)
        // nil is EOF only after confirmed normal completion. Never hold a frame on
        // failure, cancellation, or an unresolved reading/transition state.
        guard sample != nil || status() == .completed else {
            throw RenderError.videoDecodeFailed(sourceID)
        }
        return sample
    }
}

/// Sequential decoding within the selected trim preserves VFR presentation order.
nonisolated final class VideoSourceDecoder {
    private var samples: VideoDecoderSampleReader
    private var lastRequested: CMTime?
    private var cancelReading: (() -> Void)?
    private let transform: CGAffineTransform
    private let shown: (aperture: CGRect, size: CGSize)?
    let geometryIssue: String?
    private lazy var context = CIContext(options: [.cacheIntermediates: false])
    private var materializationPool: CVPixelBufferPool?
    private var materializationSize = CGSize.zero
    private let materializationColorSpace = CGColorSpaceCreateDeviceRGB()
    private var current: CMSampleBuffer?
    private var next: CMSampleBuffer?
    private let sourceID: UUID
    private(set) var selectedPTS: CMTime?

    init(segment: RenderPlanCompiler.Segment,initialTime: CMTime? = nil) async throws {
        sourceID = segment.sourceID
        let asset = AVURLAsset(url: segment.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RenderError.videoDecodeFailed(segment.sourceID)
        }
        transform = try await track.load(.preferredTransform)
        do {
            let characteristics = try await track.load(.mediaCharacteristics)
            let descriptions = try await track.load(.formatDescriptions)
            let components = [transform.a,transform.b,transform.c,transform.d]
            let orthogonal = components.allSatisfy { abs($0.rounded()-$0) < 1e-9 && abs($0) <= 1 } &&
                abs(abs(transform.a*transform.d-transform.b*transform.c)-1) < 1e-9 &&
                abs(transform.a*transform.a+transform.b*transform.b-1) < 1e-9 &&
                abs(transform.c*transform.c+transform.d*transform.d-1) < 1e-9 &&
                abs(transform.a*transform.c+transform.b*transform.d) < 1e-9 &&
                abs(transform.tx.rounded()-transform.tx) < 1e-9 && abs(transform.ty.rounded()-transform.ty) < 1e-9
            // Stored pixels → the size the track is shown at (as in the analysis): the clean aperture, and pixels that are not square.
            if let description = descriptions.first {
                let size = try await track.load(.naturalSize), stored = CMVideoFormatDescriptionGetDimensions(description)
                let aperture = CMVideoFormatDescriptionGetCleanAperture(description,originIsAtTopLeft:false)
                if aperture != CGRect(x:0,y:0,width:Int(stored.width),height:Int(stored.height)) || aperture.size != size { shown = (aperture,size) } else { shown = nil }
            } else { shown = nil }
            geometryIssue = characteristics.contains(.containsAlphaChannel) ? "alpha VIDEO needs a time-varying opaque domain" :
                (!orthogonal ? "non-orthogonal display transform requires an explicit decoder domain mapping" : nil)
        }
        guard let range = segment.sourceRange,
              let start = SourceTimeMapper.time(range.start),
              let end = SourceTimeMapper.time(range.end), start >= .zero, end > start else {
            throw RenderError.videoDecodeFailed(segment.sourceID)
        }
        // Sample cursors report media time; AVAssetReader emits track presentation
        // time after the edit list. H.264 B-frame reordering commonly introduces a
        // nonzero media start even when the first presented frame is at zero.
        let edits = try await track.load(.segments).filter { !$0.isEmpty }
        func edit(at time: CMTime) -> CMTimeMapping? {
            (edits.last { $0.timeMapping.target.start <= time } ?? edits.first)?.timeMapping
        }
        func mediaTime(_ time: CMTime, _ mapping: CMTimeMapping?) -> CMTime {
            guard let mapping else { return time }
            return CMTimeMapTimeFromRangeToRange(time, fromRange: mapping.target, toRange: mapping.source)
        }
        func trackTime(_ time: CMTime, _ mapping: CMTimeMapping?) -> CMTime {
            guard let mapping else { return time }
            return CMTimeMapTimeFromRangeToRange(time, fromRange: mapping.source, toRange: mapping.target)
        }
        let firstEdit = edit(at: start)
        guard let firstCursor = track.makeSampleCursor(presentationTimeStamp:mediaTime(start,firstEdit)) else {throw RenderError.videoDecodeFailed(sourceID)}
        while trackTime(firstCursor.presentationTimeStamp,firstEdit) < start {
            guard firstCursor.stepInPresentationOrder(byCount:1) > 0 else {throw RenderError.videoDecodeFailed(sourceID)}
        }
        let firstPTS = trackTime(firstCursor.presentationTimeStamp,firstEdit)
        guard firstPTS < end else {throw RenderError.videoDecodeFailed(sourceID)}
        let id = sourceID
        let settings = try await Self.readerSettings(for: track)
        let factory: (CMTime) throws -> (VideoDecoderSampleReader, () -> Void) = { target in
            let reader = try AVAssetReader(asset: asset)
            // Seek at an original sample boundary.
            let mapping = edit(at: target)
            let mediaTarget = mediaTime(target,mapping)
            guard let cursor = track.makeSampleCursor(presentationTimeStamp: mediaTarget),
                  cursor.presentationTimeStamp.isNumeric else { throw RenderError.videoDecodeFailed(id) }
            let tolerance = CMTime(value: 1,timescale: 1_000_000_000)
            if cursor.presentationTimeStamp > mediaTarget+tolerance { cursor.stepInPresentationOrder(byCount: -1) }
            // Always seek at a native boundary. Starting a nanosecond inside a
            // VFR sample lets AVFoundation replace its PTS with the seek time.
            // Reader seeks can omit the boundary sample on inter-frame codecs. Decode
            // native preroll, then select by original PTS; never synthesize a seek PTS.
            cursor.stepInPresentationOrder(byCount: -2)
            let readStart = CMTimeMaximum(.zero,trackTime(cursor.presentationTimeStamp,mapping))
            let readingRange = CMTimeRange(start: readStart, end: end)
            reader.timeRange = readingRange
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
            let provider = reader.outputProvider(for: output)
            let samples = VideoDecoderSampleReader(status: { reader.status },
                                                   copyNext: { try? await provider.next()?.withUnsafeSampleBuffer(\.self) })
            do { try reader.start() } catch {
                try samples.check(sourceID: id)
                throw RenderError.videoDecodeFailed(id)
            }
            return (samples, { reader.cancelReading() })
        }
        let firstTime = initialTime ?? SourceTimeMapper.time(for: segment.frames.start,in: segment) ?? start
        let initial = try factory(firstTime)
        samples = initial.0
        cancelReading = initial.1
        lastRequested = firstTime
        next = try await readNext()
    }


    deinit {
        cancelReading?()
    }

    /// 8-bit frames. HDR (HLG, Dolby Vision, HDR10) and other Rec.2020 VIDEO is converted to SDR Rec.709 by AVFoundation, as
    /// the system's own SDR export does; every other VIDEO keeps its colours untouched.
    static func readerSettings(for track: AVAssetTrack) async throws -> [String: any Sendable] {
        let (characteristics, descriptions) = try await track.load(.mediaCharacteristics, .formatDescriptions)
        var settings: [String: any Sendable] = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        if characteristics.contains(.containsHDRVideo) || descriptions.contains(where: {
            CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_ColorPrimaries) as? String == AVVideoColorPrimaries_ITU_R_2020
        }) {
            settings[AVVideoColorPropertiesKey] = [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        }
        return settings
    }

    private func readNext() async throws -> CMSampleBuffer? {
        let sample = try await samples.next(sourceID: sourceID)
        return sample
    }

    func image(at requested: CMTime,within range: SourceRange) async throws -> CGImage {
        let ci=try await ciImage(at:requested,within:range)
        return try autoreleasepool {
            guard let cg=context.createCGImage(ci,from:ci.extent) else{throw RenderError.videoDecodeFailed(sourceID)}
            return cg
        }
    }
    /// Preserve the established native 8-bit RGB quantization boundary on the GPU.
    /// Removing it outright changes the subsequent nonlinear grade. Reuse native
    /// pixel buffers rather than materializing a new CGImage for every video frame.
    func imageForRendering(at requested: CMTime, within range: SourceRange) async throws -> CIImage {
        let decoded = try await ciImage(at: requested, within: range)
        return try autoreleasepool { try materializedForRendering(decoded) }
    }

    private func materializedForRendering(_ decoded: CIImage) throws -> CIImage {
        let size = decoded.extent.size
        if materializationPool == nil || materializationSize != size {
            var pool: CVPixelBufferPool?
            let attributes: [String: Any] = [
                kCVPixelBufferWidthKey as String: Int(size.width),
                kCVPixelBufferHeightKey as String: Int(size.height),
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]]
            guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &pool) == kCVReturnSuccess else {
                throw RenderError.cannotCreateFrame
            }
            materializationPool = pool; materializationSize = size
        }
        var buffer: CVPixelBuffer?
        guard let pool = materializationPool,
              CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer) == kCVReturnSuccess,
              let buffer else { throw RenderError.cannotCreateFrame }
        context.render(decoded, to: buffer, bounds: decoded.extent, colorSpace: materializationColorSpace)
        return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: materializationColorSpace])
    }

    func ciImage(at requested: CMTime,within range: SourceRange) async throws -> CIImage {
        try samples.check(sourceID: sourceID)
        if let lastRequested, requested < lastRequested { throw RenderError.videoDecodeFailed(sourceID) }
        lastRequested = requested
        guard let start = SourceTimeMapper.time(range.start),
              let end = SourceTimeMapper.time(range.end) else {
            throw RenderError.videoDecodeFailed(sourceID)
        }
        let tolerance = CMTime(value: 1,timescale: 1_000_000_000)
        let boundary = requested+tolerance
        while let upcoming = next,
              CMSampleBufferGetPresentationTimeStamp(upcoming) <= boundary {
            current = upcoming
            next = try await readNext()
        }
        let selected: CMSampleBuffer?
        if let current, CMSampleBufferGetPresentationTimeStamp(current) >= start {
            selected = current
        } else {
            selected = next
        }
        guard let selected,
              CMSampleBufferGetPresentationTimeStamp(selected) >= start,
              CMSampleBufferGetPresentationTimeStamp(selected) < end,
              CMSampleBufferGetImageBuffer(selected) != nil else {
            throw RenderError.videoDecodeFailed(sourceID)
        }
        return try autoreleasepool { try materialize(selected) }
    }

    private func materialize(_ selected:CMSampleBuffer)throws->CIImage {
        guard let buffer=CMSampleBufferGetImageBuffer(selected) else{throw RenderError.videoDecodeFailed(sourceID)}
        selectedPTS = CMSampleBufferGetPresentationTimeStamp(selected)
        let decoded = CIImage(cvPixelBuffer:buffer)
        let picture = shown.map { shown in
            decoded.cropped(to: shown.aperture).clampedToExtent().transformed(by: CGAffineTransform(translationX: -shown.aperture.minX, y: -shown.aperture.minY)
                .concatenating(.init(scaleX: shown.size.width/shown.aperture.width, y: shown.size.height/shown.aperture.height))).cropped(to: CGRect(origin: .zero, size: shown.size))
        } ?? decoded
        let transformed = picture.transformed(by: transform)
        let extent = transformed.extent.integral
        let normalized = transformed.transformed(by: CGAffineTransform(
            translationX: -extent.minX, y: -extent.minY))
        return normalized.cropped(to:CGRect(origin:.zero,size:extent.size))
    }

}

actor RenderAdapter {
    static let width = 1280
    static let height = 720
    /// Delivery raster belongs to this export instance; default callers retain 720p.
    let width: Int
    let height: Int
    init(width: Int = 1280, height: Int = 720) { self.width=width; self.height=height }
    static let fps = 30
    private let montageContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!])
    private let colorContext = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false])

    private struct PreparedSegment {
        let segment: RenderPlanCompiler.Segment
        let decoder: VideoSourceDecoder?
        var image: CGImage? = nil
        var layers: [PreparedSegment] = []
    }

    private func adjusted(_ image: CGImage, look: LookControls) throws -> CGImage {
        guard !look.isNeutral else { return image }
        let controls = CIFilter(name: "CIColorControls")!
        controls.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
        controls.setValue(look.brightness * 0.12, forKey: kCIInputBrightnessKey)
        controls.setValue(1 + look.saturation * 0.25, forKey: kCIInputSaturationKey)
        controls.setValue(1 + look.contrast * 0.15, forKey: kCIInputContrastKey)
        guard var result = controls.outputImage else { throw RenderError.cannotCreateFrame }
        if look.warmth != 0 {
            let matrix = CIFilter(name: "CIColorMatrix")!
            matrix.setValue(result, forKey: kCIInputImageKey)
            // Channel multipliers preserve black while applying a bounded warm/cool shift.
            let red = CGFloat(1 + look.warmth * 0.04)
            let blue = CGFloat(1 - look.warmth * 0.04)
            matrix.setValue(CIVector(x: red, y: 0, z: 0, w: 0), forKey: "inputRVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: blue, w: 0), forKey: "inputBVector")
            result = matrix.outputImage ?? result
        }
        guard let output = colorContext.createCGImage(result, from: result.extent) else {
            throw RenderError.cannotCreateFrame
        }
        return output
    }

    /// Raster of a moving PHOTO: about 1.4 pixels per output pixel at its closest, so that every frame samples it without
    /// aliasing; a static PHOTO keeps the full decode.
    private static func movingRaster(_ shot: MontagePlan.Shot) -> Int? {
        guard shot.camera.movement != "locked", let width = shot.composition.sourceWidth, let height = shot.composition.sourceHeight,
              let peak = shot.camera.affineEndpoints.map({ hypot($0[0], $0[1]) }).max() else { return nil }
        return min(4096, Int((peak * 1.4 * Double(max(width, height))).rounded(.up)))
    }

    /// The same for a PHOTO in a panel.
    private static func panelRaster(_ panel: MontagePlan.Panel) -> Int? {
        panel.affineEndpoints.compactMap(\.first).max().map { min(4096, Int(($0 * 1.4 * Double(max(panel.sourceWidth, panel.sourceHeight))).rounded(.up))) }
    }

    private func preparePrimary(_ segment: RenderPlanCompiler.Segment,
                                look: LookControls, raster: Int? = nil) async throws -> PreparedSegment {
        if segment.kind == .image {
            guard let source = CGImageSourceCreateWithURL(segment.url as CFURL, nil),
                  let image = RenderPreflight.orientedImage(source: source, maximumPixels: raster ?? segment.montageShot.flatMap(Self.movingRaster) ?? 4096) else {
                throw RenderError.sourceUnavailable(segment.sourceID)
            }
            return PreparedSegment(segment:segment,decoder:nil,image:try adjusted(image,look:look))
        }
        return try await PreparedSegment(segment:segment,decoder:VideoSourceDecoder(segment:segment))
    }

    private func prepare(_ segment: RenderPlanCompiler.Segment, look: LookControls) async throws -> PreparedSegment {
        let panels = segment.montageShot?.panels ?? []
        var result = try await preparePrimary(segment,look:look,raster:panels.last.flatMap(Self.panelRaster))
        for (index,layer) in segment.layers.enumerated() {
            result.layers.append(try await preparePrimary(layer,look:look,raster:panels.indices.contains(index) ? Self.panelRaster(panels[index]) : nil))
        }
        return result
    }

    private func frame(_ number: Int64,from prepared: PreparedSegment,look: LookControls,pool: CVPixelBufferPool?) async throws -> CVPixelBuffer {
        do { return try await evaluatedFrame(number,from:prepared,look:look,pool:pool) }
        catch is CancellationError { throw CancellationError() }
        catch RenderError.operationUnavailable(let detail) {
            throw RenderError.operationUnavailable("source \(prepared.segment.sourceID), output frame \(number), source PTS \(prepared.decoder?.selectedPTS?.seconds.description ?? "still"): \(detail)")
        }
    }

    private func sourceImage(_ number: Int64, from prepared: PreparedSegment, look: LookControls) async throws -> CIImage {
        if let still = prepared.image { return CIImage(cgImage: still) }
        let segment = prepared.segment
        // A snap holds one source frame from its flash to the cut.
        let shown = segment.montageShot.flatMap { shot in shot.snap.map { Int64(shot.startFrame+$0.source(at:Int(number)-shot.startFrame)) } } ?? number
        guard let time = SourceTimeMapper.time(for:shown,in:segment),
              let range = segment.sourceRange,let decoder = prepared.decoder else { throw RenderError.videoDecodeFailed(segment.sourceID) }
        // Keep native decoder buffers in Core Image. The explicit non-neutral Look
        // retains its established sRGB materialization/quantization boundary.
        if look.isNeutral { return try await decoder.imageForRendering(at:time,within:range) }
        let decoded = try await decoder.image(at:time,within:range)
        return CIImage(cgImage: try autoreleasepool { try adjusted(decoded,look:look) })
    }

    private func renderGeometryCanvas(_ image: CIImage, pool: CVPixelBufferPool?) throws -> CVPixelBuffer {
        guard let pool,let colorSpace = CGColorSpace(name:CGColorSpace.sRGB) else { throw RenderError.cannotCreateFrame }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,pool,&output) == kCVReturnSuccess,let output else { throw RenderError.cannotCreateFrame }
        montageContext.render(image,to:output,bounds:CGRect(x:0,y:0,width:width,height:height),colorSpace:colorSpace)
        return output
    }

    /// Source decoding awaits; each synchronous pixel stage keeps its own autorelease pool, in the same order.
    private func evaluatedFrame(_ number: Int64,from prepared: PreparedSegment,look: LookControls,pool: CVPixelBufferPool?) async throws -> CVPixelBuffer {
        let segment = prepared.segment
        let image = try await sourceImage(number,from:prepared,look:look)
        if let shot = segment.montageShot {
            if shot.panels != nil {
                var images: [CIImage] = []
                for layer in prepared.layers { images.append(try await sourceImage(number,from:layer,look:look)) }
                images.append(image)
                return try autoreleasepool { try renderGeometryCanvas(MontagePixelExecutor.panels(images,shot:shot,frame:number),pool:pool) }
            }
            return try autoreleasepool { try renderGeometryCanvas(MontagePixelExecutor.image(image, shot:shot, frame:number),pool:pool) }
        }
        throw RenderError.unsupportedPlan
    }

    /// Decoding awaits; the synchronous transition stage keeps its own autorelease pool.
    private func compositedFrame(_ number: Int64, prepared: PreparedSegment, look: LookControls,
                                 pool: CVPixelBufferPool?, previous: CVPixelBuffer?) async throws -> CVPixelBuffer {
        let buffer = try await frame(number, from: prepared, look: look, pool: pool)
        guard let shot = prepared.segment.montageShot, MontageTransitionExecution.progress(shot, frame: number) != nil else {
            return buffer
        }
        guard let previous else { throw RenderError.unsupportedPlan }
        return try autoreleasepool {
            try RenderTransitions.montage(shot, frame: number, outgoing: previous,
                incoming: buffer, context: colorContext, pool: pool)
        }
    }

    /// Soft joint: the outgoing VIDEO's continuation frame, composed with its final camera pose and grade.
    private func tailFrame(_ number: Int64, from prepared: PreparedSegment, shot: MontagePlan.Shot, look: LookControls,
                           pool: CVPixelBufferPool?) async throws -> CVPixelBuffer {
        let image = try await sourceImage(number,from:prepared,look:look)
        return try autoreleasepool {
            try renderGeometryCanvas(try MontagePixelExecutor.image(image,shot:shot,frame:Int64(shot.endFrame-1)),pool:pool)
        }
    }

    /// Receives an immutable plan and source URLs held open by the application layer.
    func export(plan: TimelinePlan, segments: [RenderPlanCompiler.Segment],
                music: RenderPlanCompiler.MusicMap? = nil, to outputURL: URL,
                publish: (@Sendable (URL) throws -> Void)? = nil) async throws -> ExportResult {
        let measuredExport = GeneratePerformance.start()
        defer { GeneratePerformance.end("Renderer MP4 export",measuredExport) }
        guard width>=240, height>=240, width<=3840, height<=3840, width%2==0, height%2==0,
              plan.validate().isValid,
              plan.request.timebase == Timebase(framesPerSecondNumerator: 30,
                                                framesPerSecondDenominator: 1),
              segments.count == plan.items.count,
              zip(segments, plan.items).allSatisfy({ pair in
                  let (segment, item) = pair
                  return segment.sourceID == item.source.mediaID && segment.kind == item.source.kind &&
                      segment.frames == item.timelineRange && segment.sourceRange == item.sourceRange &&
                      segment.montageShot == item.montageShot && segment.transition == item.transition &&
                      segment.layers.count == item.executionLayers.count && zip(segment.layers,item.executionLayers).allSatisfy { layer, expected in
                          layer.sourceID == expected.source.mediaID && layer.kind == expected.source.kind && layer.frames == item.timelineRange && layer.sourceRange == expected.sourceRange && layer.layers.isEmpty
                      }
              }) else { throw RenderError.unsupportedPlan }
        let durationFrames = plan.durationFrames
        let music = music.flatMap { original -> RenderPlanCompiler.MusicMap? in
            let remaining = CMTime(value: durationFrames,timescale: Int32(Self.fps))-original.timelineStart
            guard remaining > .zero else { return nil }
            return .init(url: original.url,sourceStart: original.sourceStart,timelineStart: original.timelineStart,
                         duration: CMTimeMinimum(original.duration,remaining),gain: original.gain,
                         pictureFade: original.pictureFade)
        }
        try await RenderPreflight().check(segments,viewport:CGRect(x:0,y:0,width:width,height:height))
        let tails = segments.indices.map { RenderPlanCompiler.tail(of:segments[$0],next:$0+1 < segments.count ? segments[$0+1]:nil) }
        try await RenderPreflight().check(tails.compactMap { $0 },viewport:CGRect(x:0,y:0,width:width,height:height))
        let look = plan.request.intent.effectiveLook ?? LookControls()
        try Task.checkCancellation()

        let folder = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = try await makeAudioReader(music: music,
                                              durationFrames: durationFrames)
        let temporary = folder.appendingPathComponent(".\(UUID().uuidString).\(audio == nil ? "mp4" : "m4v")")
        let remuxed = folder.appendingPathComponent(".\(UUID().uuidString).mp4")
        // AVFoundation on macOS rejects AAC input for .mp4, but accepts it in the
        // MPEG-4 video variant. Both are ISO base media containers.
        // Covers setup failures as well as the running writer's error/cancel path.
        defer {
            audio?.reader.cancelReading()
            try? FileManager.default.removeItem(at: temporary)
            try? FileManager.default.removeItem(at: remuxed)
        }
        let writer = try AVAssetWriter(outputURL: temporary, fileType: audio == nil ? .mp4 : .m4v)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ])
        let frameAttributes: [String: any Sendable] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: any Sendable](),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        guard let receiverAttributes = CVPixelBufferCreationAttributes(CVPixelBufferAttributes(rawAttributes: frameAttributes)) else {
            throw RenderError.cannotCreateFrame
        }
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: receiverAttributes)
        // Output frames come from a pool with the receiver's source attributes.
        var createdFramePool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, frameAttributes as CFDictionary,
                                      &createdFramePool) == kCVReturnSuccess, let framePool = createdFramePool else {
            throw RenderError.cannotCreateFrame
        }
        var audioReceiver: AVAssetWriterInput.SampleBufferReceiver?
        if audio != nil {
            let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000
            ])
            guard writer.canAdd(candidate) else {
                throw RenderError.writerFailed("Cannot add AAC audio to output container")
            }
            audioReceiver = writer.inputReceiver(for: candidate)
        }
        var audioTask: Task<Void, Error>?
        do {
            do { try writer.start() } catch {
                throw RenderError.writerFailed("start: " + (writer.error.map { String(reflecting: $0) } ?? "Cannot start writer"))
            }
            writer.startSession(atSourceTime: .zero)
            if let audio, let audioReceiver {
                audioTask = Task {
                    try await writeAudio(audio, to: audioReceiver, writer: writer)
                }
            }
            var observations = segments.map { RenderSourceObservation(sourceID: $0.sourceID, frames: $0.frames, sourceRange: $0.sourceRange) }
            func record(_ index: Int, _ prepared: PreparedSegment, frame: Int64) {
                observations[index].renderedFrames += 1
                if !prepared.layers.isEmpty {
                    if observations[index].layers == nil {
                        observations[index].layers = prepared.layers.map { RenderSourceObservation(sourceID: $0.segment.sourceID,frames: $0.segment.frames,sourceRange: $0.segment.sourceRange) }
                    }
                    for layerIndex in prepared.layers.indices {
                        observations[index].layers![layerIndex].renderedFrames += 1
                        if let pts = prepared.layers[layerIndex].decoder?.selectedPTS?.seconds {
                            if observations[index].layers![layerIndex].firstSelectedPTS == nil { observations[index].layers![layerIndex].firstSelectedPTS = pts }
                            observations[index].layers![layerIndex].lastSelectedPTS = pts
                        }
                    }
                }
                if let pts = prepared.decoder?.selectedPTS?.seconds {
                    if observations[index].firstSelectedPTS == nil { observations[index].firstSelectedPTS = pts }
                    observations[index].lastSelectedPTS = pts
                }
            }
            var previousTerminal: CVPixelBuffer?
            var outgoingTail: [CVPixelBuffer] = []
            for index in segments.indices {
                try Task.checkCancellation()
                let segment = segments[index]
                let prepared = try await prepare(segment,look:look)
                var currentTerminal: CVPixelBuffer?
                let outputStart = index == 0 ? segment.frames.start : segments[index - 1].frames.end
                for frameNumber in outputStart..<segment.frames.end {
                    #if DEBUG
                    precondition(!Thread.isMainThread, "Heavy media work must stay off the UI executor")
                    #endif
                    try Task.checkCancellation()
                    let k = Int(frameNumber-segment.frames.start)
                    let buffer = try await compositedFrame(frameNumber, prepared: prepared, look: look,
                        pool: framePool, previous: outgoingTail.indices.contains(k) ? outgoingTail[k] : previousTerminal)
                    record(index, prepared, frame:frameNumber)
                    try Task.checkCancellation()
                    // After this point the frame is only read: by the encoder and as a later transition's outgoing frame.
                    nonisolated(unsafe) let encoded = buffer
                    do {
                        // Waits until the input is ready for more media data.
                        try await receiver.append(CVReadOnlyPixelBuffer(unsafeBuffer: encoded),
                                                  with: CMTime(value: frameNumber, timescale: Int32(Self.fps)))
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        throw RenderError.writerFailed("video frame \(frameNumber): " + (writer.error?.localizedDescription ?? "Cannot append frame"))
                    }
                    currentTerminal = buffer
                }
                previousTerminal = currentTerminal
                outgoingTail = []
                if let tail = tails[index], let shot = segment.montageShot {
                    let preparedTail = try await prepare(tail,look:look)
                    for number in tail.frames.start..<tail.frames.end {
                        try Task.checkCancellation()
                        outgoingTail.append(try await tailFrame(number,from:preparedTail,shot:shot,look:look,pool:framePool))
                    }
                }
            }
            try Task.checkCancellation()
            receiver.finish()
            try await audioTask?.value
            writer.endSession(atSourceTime: CMTime(value: durationFrames, timescale: Int32(Self.fps)))
            await writer.finishWriting()
            guard writer.status == .completed else {
                throw RenderError.writerFailed("finish: " + (writer.error?.localizedDescription ?? "Writer did not finish"))
            }
            try Task.checkCancellation()
            let completed: URL
            if audio != nil {
                guard let exporter = AVAssetExportSession(asset: AVURLAsset(url: temporary),
                                                          presetName: AVAssetExportPresetPassthrough) else {
                    throw RenderError.writerFailed("Cannot prepare MP4 container")
                }
                try await exporter.export(to: remuxed, as: .mp4)
                try FileManager.default.removeItem(at: temporary)
                completed = remuxed
            } else {
                completed = temporary
            }
            try Task.checkCancellation()
            if let publish {
                try publish(completed)
            } else if FileManager.default.fileExists(atPath: outputURL.path) {
                _ = try FileManager.default.replaceItemAt(outputURL, withItemAt: completed)
            } else {
                try FileManager.default.moveItem(at: completed, to: outputURL)
            }
            return ExportResult(url: outputURL, frameCount: durationFrames,
                                width: width, height: height, framesPerSecond: Self.fps, renderedSources: observations)
        } catch {
            // An audio append waiting for its turn after the video wakes only when the video input ends: cancellation
            // alone left the failed export waiting for ever.
            receiver.finish()
            audioTask?.cancel()
            // Join the producer before mutating AVFoundation's reader/writer.
            // cancelReading racing startReading can crash inside AVFCore.
            _ = await audioTask?.result
            audio?.reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
    }

    private struct AudioReader {
        let reader: AVAssetReader
        let samples: AVAssetReaderOutput.Provider<CMReadySampleBuffer<CMSampleBuffer.DynamicContent>>
    }

    private func writeAudio(_ audio: AudioReader, to receiver: AVAssetWriterInput.SampleBufferReceiver,
                            writer: AVAssetWriter) async throws {
        try Task.checkCancellation()
        do { try audio.reader.start() } catch {
            throw RenderError.writerFailed(audio.reader.error?.localizedDescription ?? "Cannot read source audio")
        }
        // A reader failure ends the loop like the end of data; the reader status below tells them apart.
        while let sample = try? await audio.samples.next() {
            try Task.checkCancellation()
            do {
                // Waits until the input is ready for more media data.
                try await receiver.append(sample)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw RenderError.writerFailed("audio append: " +
                    (writer.error?.localizedDescription ?? "Cannot append source audio"))
            }
        }
        try Task.checkCancellation()
        guard audio.reader.status == .completed else {
            throw RenderError.writerFailed(audio.reader.error?.localizedDescription ?? "Audio reader stopped")
        }
        receiver.finish()
    }

    private func makeAudioReader(music: RenderPlanCompiler.MusicMap?,
                                 durationFrames: Int64) async throws -> AudioReader? {
        let composition = AVMutableComposition()
        let mix = AVMutableAudioMix()
        var parameters: [AVAudioMixInputParameters] = []
        if let music {
            let asset = AVURLAsset(url: music.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(withMediaType: .audio,
                                                          preferredTrackID: kCMPersistentTrackID_Invalid) else {
                throw RenderError.writerFailed("Cannot create selected music lane")
            }
            try track.insertTimeRange(CMTimeRange(start: music.sourceStart, duration: music.duration),
                                      of: source, at: music.timelineStart)
            let parameter = AVMutableAudioMixInputParameters(track: track)
            let level = music.gain
            parameter.setVolumeRamp(fromStartVolume: 0, toEndVolume: level,
                                    timeRange: CMTimeRange(start: music.timelineStart, duration: music.fadeIn))
            parameter.setVolumeRamp(fromStartVolume: level, toEndVolume: 0,
                                    timeRange: CMTimeRange(start: music.timelineStart + music.duration - music.fadeOut,
                                                           duration: music.fadeOut))
            parameters.append(parameter)
        }
        guard !parameters.isEmpty else { return nil }
        mix.inputParameters = parameters
        let reader = try AVAssetReader(asset: composition)
        reader.timeRange = CMTimeRange(start: .zero,
                                       duration: CMTime(value: durationFrames, timescale: Int32(Self.fps)))
        let output = AVAssetReaderAudioMixOutput(audioTracks: try await composition.loadTracks(withMediaType: .audio),
            audioSettings: [AVFormatIDKey: kAudioFormatLinearPCM,
                            AVSampleRateKey: 48_000,
                            AVNumberOfChannelsKey: 2,
                            AVLinearPCMBitDepthKey: 16,
                            AVLinearPCMIsFloatKey: false,
                            AVLinearPCMIsNonInterleaved: false])
        output.audioMix = mix
        let samples = reader.outputProvider(for: output)
        return AudioReader(reader: reader, samples: samples)
    }

}
