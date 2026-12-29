import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers

actor MetadataAnalyzer {
    private let visualMetricsAnalyzer = VisualMetricsAnalyzer()
    private let peopleAnalyzer = PeopleAnalyzer()
    private let compositionAnalyzer = CompositionAnalyzer()
    private let depthAnalyzer = DepthAnythingAnalyzer()
    private let objectAnalyzer = DFINENAnalyzer()
    private let semanticAnalyzer = MobileCLIPS2Analyzer()
    private let subjectAnalyzer = SubjectAnalyzer()
    private var preloading: Task<Void, Never>?
    enum AnalysisError: LocalizedError {
        case unsupportedMediaType
        case unreadableImage
        case missingImageDimensions
        case missingVideoTrack
        case invalidVideoDimensions
        case noPreparedVideoSamples

        var errorDescription: String? {
            switch self {
            case .unsupportedMediaType:
                "The selected file is not a supported image or video."
            case .unreadableImage:
                "The image metadata could not be read."
            case .missingImageDimensions:
                "The image dimensions are unavailable."
            case .missingVideoTrack:
                "The file does not contain a video track."
            case .invalidVideoDimensions:
                "The video dimensions are unavailable."
            case .noPreparedVideoSamples:
                "No representative video frame could be decoded."
            }
        }
    }

    /// App start: loads the Core ML models (MobileCLIP image and text with its class prototypes, D-FINE, Depth Anything)
    /// in the background by running each once on a blank frame (the output is discarded; the models keep no state), and
    /// warms FastVLM the same way. Analysis waits for the Core ML part; FastVLM serializes its own requests.
    func preload() {
        guard preloading == nil else { return }
        let blank = Self.blankSample()
        Task.detached(priority: .utility) { await FastVLMRuntime.shared.preload(blank) }
        preloading = Task {
            let measured = GeneratePerformance.start()
            defer { GeneratePerformance.end("Model preload (Core ML)", measured) }
            async let semantic = semanticAnalyzer.analyze(samples: [blank])
            async let objects = objectAnalyzer.analyze(samples: [blank])
            async let depth = depthAnalyzer.analyzeSamples(samples: [blank])
            _ = await (semantic, objects, depth)
        }
    }

    private static func blankSample() -> PreparedMediaSample {
        let context = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        return PreparedMediaSample(sourceImage: context.makeImage()!, sampleIndex: 0, timeOffset: nil)
    }

    func analyze(_ item: MediaItem) async throws -> MediaAnalysisOutput {
        await preloading?.value
        if SimilarityService.operation == nil {
            return try await SimilarityService.$operation.withValue(SimilarityService.Operation()) { try await analyze(item) }
        }
        try MediaAnalysisExecution.requireSourceAnalysis("MetadataAnalyzer")
        #if DEBUG
        precondition(!Thread.isMainThread, "Heavy media work must stay off the UI executor")
        #endif
        try Task.checkCancellation()
        let fileStarted = GeneratePerformance.start()
        defer { GeneratePerformance.end("Analysis: file total", fileStarted, detail: item.fileName) }
        var laps = GeneratePerformance.Laps(item.fileName)
        let sourceDigest = try SimilarityService.fullDigest(item.url)
        laps.lap("source digest")
        let kind = try mediaKind(for: item.url)
        let analyzed: (card: MediaCard,
                       temporal: VideoTemporalAnalysis?, segments: SegmentEditingFeatures?)
        switch kind {
        case .image:
            let image = try await analyzeImage(item)
            analyzed = (image, nil, nil)
        case .video:
            analyzed = try await analyzeVideo(item)
        }
        try Task.checkCancellation()
        laps = GeneratePerformance.Laps(item.fileName)
        guard try SimilarityService.fullDigest(item.url) == sourceDigest else { throw ProjectStorage.ProjectError.concurrentModification }
        laps.lap("source digest (check)")
        return MediaAnalysisOutput(
            card: analyzed.card,
            videoTemporalAnalysis: analyzed.temporal,
            segmentEditingFeatures: analyzed.segments,sourceContentDigest:sourceDigest
        )
    }

    private func mediaKind(for url: URL) throws -> MediaKind {
        let resourceType = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        let type = resourceType ?? UTType(filenameExtension: url.pathExtension)

        if type?.conforms(to: .image) == true {
            return .image
        }
        if type?.conforms(to: .movie) == true {
            return .video
        }
        throw AnalysisError.unsupportedMediaType
    }

    private func analyzeImage(
        _ item: MediaItem
    ) async throws -> MediaCard {
        var laps = GeneratePerformance.Laps(item.fileName)
        guard let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil)
                as? [CFString: Any] else {
            throw AnalysisError.unreadableImage
        }
        guard let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
            throw AnalysisError.missingImageDimensions
        }
        let coordinates = imageCoordinates(from: properties)
        let preparedSamples = try [PreparedMediaSample.image(
            source: source,
            width: width,
            height: height
            )
        ]
        laps.lap("photo decode")
        let semanticOutput = await semanticAnalyzer.analyze(
            samples: preparedSamples
        )

        laps.lap("MobileCLIP")
        let peopleAnalysis = await peopleAnalyzer.analyze(
            samples: preparedSamples
        )
        laps.lap("people")
        let compositionAnalysis = await compositionAnalyzer.analyze(
            samples: preparedSamples,
            people: peopleAnalysis
        )
        laps.lap("composition")
        let visualMetricSamples = await visualMetricsAnalyzer.analyzeSamples(
            samples: preparedSamples,
            people: peopleAnalysis,
            composition: compositionAnalysis
        )
        laps.lap("visual metrics")
        let objectOutput = await objectAnalyzer.analyze(
            samples: preparedSamples
        )
        laps.lap("D-FINE")
        let depthSamplesOutput = await depthAnalyzer.analyzeSamples(
            samples: depthInputs(preparedSamples, objects: objectOutput, composition: compositionAnalysis)
        )
        laps.lap("Depth Anything")
        let subjectAnalysis = subjectAnalyzer.analyze(
            samples: preparedSamples,
            objects: objectOutput,
            composition: compositionAnalysis,
            people: peopleAnalysis,
            depth: depthSamplesOutput
        )
        let cardObjectAnalysis = Self.cardObjects(
            from: objectOutput, subjects: subjectAnalysis
        )
        laps.lap("subject")
        let normalizedPlace = imagePlace(from: properties)

        var card = MediaCard(
            id: item.id,
            kind: .image,
            fileName: item.fileName,
            latitude: coordinates.latitude,
            longitude: coordinates.longitude,
            normalizedPlace: normalizedPlace,
            width: preparedSamples[0].sourceImage.width,
            height: preparedSamples[0].sourceImage.height,
            duration: nil,
            peopleAnalysis: peopleAnalysis?.persisted,
            compositionAnalysis: compositionAnalysis?.persisted,
            objectAnalysis: cardObjectAnalysis,
            subjectAnalysis: subjectAnalysis
        )
        applyEvidence(
            to: &card, samples: preparedSamples, semantics: semanticOutput, metrics: visualMetricSamples)
        laps.lap("card")
        card.captionAnalysis = try await FastVLMAnalyzer.analyze(samples: preparedSamples, card: card)
        laps.lap("FastVLM captions")
        return card
    }

    private func analyzeVideo(
        _ item: MediaItem
    ) async throws -> (
        card: MediaCard,
        temporal: VideoTemporalAnalysis?, segments: SegmentEditingFeatures?
    ) {
        var laps = GeneratePerformance.Laps(item.fileName)
        let asset = AVURLAsset(url: item.url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw AnalysisError.missingVideoTrack
        }

        let loadedSize = try await track.load(.naturalSize)
        let loadedTransform = try await track.load(.preferredTransform)
        async let duration = asset.load(.duration)
        async let metadata = asset.load(.commonMetadata)

        let transformedSize = CGRect(origin: .zero, size: loadedSize)
            .applying(loadedTransform)
            .size
        let width = Int(abs(transformedSize.width).rounded())
        let height = Int(abs(transformedSize.height).rounded())
        guard width > 0, height > 0 else {
            throw AnalysisError.invalidVideoDimensions
        }

        let loadedDuration = try await duration
        let seconds = loadedDuration.seconds
        let loadedMetadata = try await videoMetadata(
            for: asset,
            commonMetadata: metadata
        )
        let coordinates = await videoCoordinates(from: loadedMetadata)
        // Low-resolution first tier drives the bounded model sampling tier.
        laps.lap("asset+metadata")
        let temporal: VideoTemporalAnalysis?
        do {
            temporal = try await VideoTemporalAnalyzer().analyze(
                asset: asset, track: track, source: item.url,
                duration: seconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A temporal decoder failure must not invalidate the existing card analysis.
            temporal = nil
        }
        laps.lap("temporal decode")
        let preparedSamples: [PreparedMediaSample]
        do {
            preparedSamples = try await PreparedMediaSample.video(
                asset: asset,
                duration: loadedDuration, temporal: temporal
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            preparedSamples = []
        }
        laps.lap("video samples")
        guard !preparedSamples.isEmpty else { throw AnalysisError.noPreparedVideoSamples }
        let geometrySamples = preparedSamples.enumerated().filter { index, sample in
            index == 0 || index == preparedSamples.count / 2 || index == preparedSamples.count - 1 ||
                temporal?.boundaries.contains(where: { abs(($0.pts) - (sample.timeOffset ?? -1)) < 0.2 }) == true
        }.map(\.element)
        let semanticOutput = await semanticAnalyzer.analyze(
            samples: preparedSamples
        )

        laps.lap("MobileCLIP")
        let peopleAnalysis = await peopleAnalyzer.analyze(
            samples: preparedSamples
        )
        laps.lap("people")
        let compositionAnalysis = await compositionAnalyzer.analyze(
            samples: preparedSamples,
            people: peopleAnalysis
        )
        laps.lap("composition")
        let visualMetricSamples = await visualMetricsAnalyzer.analyzeSamples(
            samples: preparedSamples,
            people: peopleAnalysis,
            composition: compositionAnalysis,
            includeQuality: true
        )
        laps.lap("visual metrics")
        let objectOutput = await objectAnalyzer.analyze(
            samples: preparedSamples
        )
        laps.lap("D-FINE")
        let depthSamplesOutput = await depthAnalyzer.analyzeSamples(
            samples: depthInputs(geometrySamples, objects: objectOutput, composition: compositionAnalysis)
        )
        laps.lap("Depth Anything")
        let subjectAnalysis = subjectAnalyzer.analyze(
            samples: preparedSamples,
            objects: objectOutput,
            composition: compositionAnalysis,
            people: peopleAnalysis,
            depth: depthSamplesOutput
        )
        laps.lap("subject")
        let cardObjectAnalysis = Self.cardObjects(
            from: objectOutput, subjects: subjectAnalysis
        )

        var card = MediaCard(
            id: item.id,
            kind: .video,
            fileName: item.fileName,
            latitude: coordinates.latitude,
            longitude: coordinates.longitude,
            normalizedPlace: nil,
            width: width,
            height: height,
            duration: seconds.isFinite ? seconds : nil,
            peopleAnalysis: peopleAnalysis?.persisted,
            compositionAnalysis: compositionAnalysis?.persisted,
            objectAnalysis: cardObjectAnalysis,
            subjectAnalysis: subjectAnalysis
        )
        laps.lap("card")
        var intervalObservations = preparedSamples.compactMap { sample -> SegmentEditingFeatures.QualityObservation? in
            guard let time = sample.timeOffset,
                  let score = visualMetricSamples.first(where: { $0.sampleIndex == sample.sampleIndex })?
                    .technicalUsability
            else { return nil }
            return .init(
                actualTime: time,
                         technicalUsability: score)
        }
        if let temporal {
            intervalObservations += try await additionalIntervalQuality(
                asset: asset, temporal: temporal, existing: intervalObservations

            )
        }
        let segments = temporal.map { temporal in
            SegmentEditingFeatures.make(
                temporal: temporal,
                observations: intervalObservations
            )
        }
        laps.lap("interval quality+segments")
        applyEvidence(
            to: &card, samples: preparedSamples, semantics: semanticOutput, metrics: visualMetricSamples)
        laps.lap("card evidence")
        card.captionAnalysis = try await FastVLMAnalyzer.analyze(samples: preparedSamples, card: card)
        laps.lap("FastVLM captions")
        return (card, temporal, segments)
    }

    // Retain only the measured VIDEO technical score at actual PTS.
    func additionalIntervalQuality(
        asset: AVURLAsset, temporal: VideoTemporalAnalysis,
        existing: [SegmentEditingFeatures.QualityObservation]
    ) async throws -> [SegmentEditingFeatures.QualityObservation] {
        let generator = SourceFrameGenerator(url: asset.url)
        do {
            var observations: [SegmentEditingFeatures.QualityObservation] = []
            for span in temporal.covered where span.endPts > span.startPts {
                var requested = span.startPts + min(0.5, (span.endPts - span.startPts) / 2)
                let endpoint = max(span.startPts, span.endPts - min(0.05, (span.endPts - span.startPts) / 4))
                var requests: [Double] = [span.startPts + min(0.05, (span.endPts - span.startPts) / 4), endpoint,
                ]
                while requested < span.endPts {
                    requests.append(requested)
                    requested += 1.0 }
                for requested in requests.sorted() {
                    try Task.checkCancellation()
                    guard !existing.contains(where: { abs($0.actualTime - requested) <= 0.1 }) else { continue }

                    let time = CMTime(seconds: requested, preferredTimescale: 600)
                    guard let frame = try? await generator.image(at: time) else {
                        try Task.checkCancellation()
                        continue
                    }
                    try Task.checkCancellation()
                    let actual = frame.actualTime.seconds
                    guard actual.isFinite,
                          !existing.contains(where: { abs($0.actualTime - actual) <= 0.1 }),
                          !observations.contains(where: { abs($0.actualTime - actual) <= 0.1 }) else { continue }
                    let sample = PreparedMediaSample(
                        sourceImage: frame.image, sampleIndex: 0,
                        timeOffset: actual)
                    try Task.checkCancellation()
                    if let score = visualMetricsAnalyzer.technicalUsability(sample) {
                        observations.append(
                            .init(
                                actualTime: actual,
                                technicalUsability: score))
                    }
                }
            }
            return observations
        }
    }

    nonisolated static func cardObjects(
        from raw: MediaObjectAnalysis?,
        subjects: MediaSubjectAnalysis?
    ) -> MediaObjectAnalysis? {
        guard let raw else { return nil }
        let samples = raw.samples.map { sample in
            let mainSubject = subjects?.samples.first {
                $0.sampleIndex == sample.sampleIndex
            }?.mainSubject
            let subjectIndices = Set(mainSubject?.members.compactMap(\.detectionIndex) ?? [])
            var retainedPerClass: [String: Int] = [:]
            for index in subjectIndices where sample.detections.indices.contains(index) {
                retainedPerClass[sample.detections[index].classLabel, default: 0] += 1
            }
            let detections = sample.detections.enumerated().compactMap { index, detection -> MediaObjectAnalysis.Detection? in
                if subjectIndices.contains(index) {

                    return detection
                }
                let box = detection.boundingBox
                let area = box.width * box.height
                let significant = (detection.confidence >= 0.65 && area >= 0.02)
                    || (detection.confidence >= 0.85 && area >= 0.005)
                guard significant, retainedPerClass[detection.classLabel, default: 0] < 2 else {
                    return nil
                }
                retainedPerClass[detection.classLabel, default: 0] += 1

                return detection
            }
            return MediaObjectAnalysis.Sample(
                sampleIndex: sample.sampleIndex,
                timeOffset: sample.timeOffset,
                detections: detections
            )
        }
        return MediaObjectAnalysis(samples: samples)
    }

    private func depthInputs(
        _ samples: [PreparedMediaSample], objects: MediaObjectAnalysis?,
        composition: CompositionMeasurements?
    ) -> [PreparedMediaSample] {
        samples.filter { sample in
            guard
                let measured = composition?.samples.first(where: { $0.sampleIndex == sample.sampleIndex }),
                measured.attention != nil
            else { return false }
            let objectsPresent =
                objects?.samples.first { $0.sampleIndex == sample.sampleIndex }?.detections.isEmpty == false
            return !measured.personInstances.isEmpty
                || (objectsPresent && measured.foregroundInstances?.isEmpty == false)
        }
    }

    private func applyEvidence(
        to card: inout MediaCard, samples: [PreparedMediaSample],
        semantics: MediaSemanticAnalysis?, metrics: [VisualMetricsSampleResult]
    ) {
        let result = MediaInspectorFusion.make(
            card: card, samples: samples, semantics: semantics, metrics: metrics)
        card.inspector = result.inspector
        card.sceneUnderstanding = result.scene
    }

    private func videoMetadata(
        for asset: AVAsset,
        commonMetadata: [AVMetadataItem]
    ) async throws -> [AVMetadataItem] {
        var metadata = commonMetadata
        for format in try await asset.load(.availableMetadataFormats) {
            metadata.append(contentsOf: try await asset.loadMetadata(for: format))
        }
        return metadata
    }

    private func imageCoordinates(
        from properties: [CFString: Any]
    ) -> (latitude: Double?, longitude: Double?) {
        guard let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any],
              let latitudeValue = (gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
              let longitudeValue = (gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue else {
            return (nil, nil)
        }

        let latitudeRef = (gps[kCGImagePropertyGPSLatitudeRef] as? String)?.uppercased()
        let longitudeRef = (gps[kCGImagePropertyGPSLongitudeRef] as? String)?.uppercased()
        guard let latitude = signedCoordinate(
            latitudeValue,
            reference: latitudeRef,
            positiveReference: "N",
            negativeReference: "S"
        ), let longitude = signedCoordinate(
            longitudeValue,
            reference: longitudeRef,
            positiveReference: "E",
            negativeReference: "W"
        ) else {
            return (nil, nil)
        }
        guard (-90...90).contains(latitude), (-180...180).contains(longitude) else {
            return (nil, nil)
        }
        return (latitude, longitude)
    }

    private func signedCoordinate(
        _ value: Double,
        reference: String?,
        positiveReference: String,
        negativeReference: String
    ) -> Double? {
        switch reference {
        case positiveReference:
            return abs(value)
        case negativeReference:
            return -abs(value)
        case nil:
            return value
        default:
            return nil
        }
    }

    private func videoCoordinates(
        from metadata: [AVMetadataItem]
    ) async -> (latitude: Double?, longitude: Double?) {
        let identifiers: [AVMetadataIdentifier] = [
            .quickTimeMetadataLocationISO6709,
            .quickTimeUserDataLocationISO6709,
            .commonIdentifierLocation,
        ]
        guard let value = await metadataString(for: identifiers, in: metadata) else {
            return (nil, nil)
        }
        return iso6709Coordinates(from: value)
    }

    private func iso6709Coordinates(
        from value: String
    ) -> (latitude: Double?, longitude: Double?) {
        let pattern = #"^([+-]\d+(?:\.\d+)?)([+-]\d+(?:\.\d+)?)"#
        guard let expression = try? NSRegularExpression(pattern: pattern),
              let match = expression.firstMatch(
                in: value,
                range: NSRange(value.startIndex..., in: value)
              ),
              let latitudeRange = Range(match.range(at: 1), in: value),
              let longitudeRange = Range(match.range(at: 2), in: value),
              let latitude = Double(value[latitudeRange]),
              let longitude = Double(value[longitudeRange]),
              (-90...90).contains(latitude),
              (-180...180).contains(longitude) else {
            return (nil, nil)
        }
        return (latitude, longitude)
    }

    private func imagePlace(from properties: [CFString: Any]) -> String? {
        let iptc = properties[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
        return nonEmptyString(iptc?[kCGImagePropertyIPTCContentLocationName])
    }

    private func metadataString(
        for identifiers: [AVMetadataIdentifier],
        in metadata: [AVMetadataItem]
    ) async -> String? {
        for identifier in identifiers {
            for item in metadata where item.identifier == identifier {
                if let value = try? await item.load(.stringValue),
                   let value = nonEmptyString(value) {
                    return value
                }
            }
        }
        return nil
    }

    private func nonEmptyString(_ value: Any?) -> String? {
        guard let value = value as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

}
