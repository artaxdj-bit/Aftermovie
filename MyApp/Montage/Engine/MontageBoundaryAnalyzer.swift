import AVFoundation
import Accelerate
import CoreGraphics
import CoreImage
import CryptoKit
import Foundation
import ImageIO
import Vision

/// Bounded, opt-in source decoding. At most six frames per selected occurrence; no library inference.
nonisolated enum MontageBoundaryAnalyzer {
    /// The feature print is never mutated after Vision returns it; samples cross the per-source boundary tasks.
    struct Sample: @unchecked Sendable {
        var frame: MontageBoundaryEvidence.Frame
        let feature: VNFeaturePrintObservation?
        let pixels: [Double] // 160x90 luma, top-left raster rows
    }
    static func sha(_ data: Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
    static func affine(_ shot: MontagePlan.Shot, frame: Int) throws -> CGAffineTransform {
        try MontageShotExecution.cameraPath(shot).evaluate(at:Double(frame)/30).sourceToOutput
    }
    static func composed(_ image: CGImage, shot: MontagePlan.Shot, frame: Int, context: CIContext) throws -> CGImage {
        guard let w = shot.composition.sourceWidth, let h = shot.composition.sourceHeight,
              let ctx = CGContext(data:nil,width:640,height:360,bitsPerComponent:8,bytesPerRow:640*4,
                 space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { throw MontageEngineError.invalid("Boundary composition unavailable") }
        let source = CIImage(cgImage:image).transformed(by:.init(scaleX:Double(w)/Double(image.width),y:Double(h)/Double(image.height)))
        let plate = RenderGeometry.montageBackground(source,viewport:CGRect(x:0,y:0,width:1280,height:720),style:shot.composition.background)
        guard let background = context.createCGImage(plate,from:plate.extent) else { throw MontageEngineError.invalid("Boundary Smart Fill unavailable") }
        ctx.draw(background,in:CGRect(x:0,y:0,width:640,height:360))
        ctx.scaleBy(x:0.5,y:0.5); ctx.concatenate(try affine(shot,frame:frame))
        ctx.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
        return ctx.makeImage()!
    }
    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data,"public.png" as CFString,1,nil) else { throw MontageEngineError.invalid("PNG destination") }
        CGImageDestinationAddImage(destination,image,nil)
        guard CGImageDestinationFinalize(destination) else { throw MontageEngineError.invalid("PNG encoding failed") }
        return data as Data
    }
    static func measurements(_ image: CGImage, screenFrame: Int, pts: MontageEvidence.VideoTrimEvidence.Frame?, file: String, saved: PreparedMediaAnalysis.Frame, encoded: Data) async throws -> Sample {
        let prepared = PreparedMediaSample(sourceImage:image,sampleIndex:screenFrame,timeOffset:pts?.pts)
        guard let measurement = await VisualMetricsAnalyzer().analyzeSamples(samples:[prepared],people:nil,composition:nil,includeSaturation:true).first, let saturation = measurement.saturation else { throw MontageEngineError.invalid("Boundary VisualMetrics failed") }
        let metrics = measurement.analysis
        var bytes = [UInt8](repeating:0,count:160*90*4)
        bytes.withUnsafeMutableBytes { raw in
            let ctx = CGContext(data:raw.baseAddress,width:160,height:90,bitsPerComponent:8,bytesPerRow:160*4,space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image,in:CGRect(x:0,y:0,width:160,height:90))
        }
        var grid: [Double] = []
        for row in 0..<4 { for col in 0..<8 { for channel in 0..<3 {
            var sum = 0.0, count = 0.0
            for y in (row*90/4)..<((row+1)*90/4) { for x in (col*20)..<((col+1)*20) { sum += Double(bytes[(y*160+x)*4+channel])/255; count += 1 } }
            grid.append(sum/count)
        } } }
        let luma = (0..<(160*90)).map { i in (0.2126*Double(bytes[i*4])+0.7152*Double(bytes[i*4+1])+0.0722*Double(bytes[i*4+2]))/255 }
        return .init(frame:.init(screenFrame:screenFrame,sourcePTS:pts,image:file,sha256:sha(encoded),brightness:metrics.brightness,contrast:metrics.contrast,saturation:saturation,warmth:metrics.warmth,spatialRGB:grid,regions:[],horizonAngle:saved.measurement.horizonAngle),feature:try saved.feature.flatMap { try NSKeyedUnarchiver.unarchivedObject(ofClass:VNFeaturePrintObservation.self,from:$0) },pixels:luma)
    }
    struct SourceFrame {
        let frame: PreparedMediaAnalysis.Frame
        let raster: Data
    }
    /// Shared source measurement/cache path for sparse preparation and exact selected boundaries.
    static func prepareSourceFrame(source: URL, pts: MontageEvidence.VideoTrimEvidence.Frame?, nativeIndex: Int,
                                   dependency: String, directory: URL, saved: PreparedMediaAnalysis.Frame?,
                                   generator: SourceFrameGenerator?, representativeCard: MediaCard? = nil,
                                   boundaryRequired: Bool) async throws -> SourceFrame {
        let checkpoint = directory.appendingPathComponent("source-\(nativeIndex).json")
        let disk = (try? Data(contentsOf: checkpoint)).flatMap { try? JSONDecoder().decode(PreparedMediaAnalysis.Frame.self, from: $0) }
        var candidates: [SourceFrame] = []
        for candidate in [disk, saved].compactMap({ $0 }) {
            let name = candidate.measurement.image
            guard candidate.pts == pts, candidate.measurement.sourcePTS == pts,
                  candidate.measurement.sourceFingerprint == dependency,
                  name.hasPrefix("source-\(nativeIndex)."), !name.contains("/"),
                  let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
                  sha(data) == candidate.measurement.sha256 else { continue }
            candidates.append(.init(frame: candidate, raster: data))
        }
        let cached = candidates.first { $0.frame.requiresBoundaryDetections != true } ?? candidates.first
        if let cached, !boundaryRequired || (cached.frame.requiresBoundaryDetections != true && cached.frame.feature != nil) { return cached }
        if boundaryRequired { try MediaAnalysisExecution.requireBoundaryAnalysis("Selected native source frame") }
        else { try MediaAnalysisExecution.requireSourceAnalysis("Representative source frame") }
        try Task.checkCancellation()
        let image: CGImage
        if let cached {
            let data = try PreparedMediaAnalysis.rasterData(cached.raster, name: cached.frame.measurement.image)
            guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
                  let raster = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
                throw MontageEngineError.invalid("Cannot decode cached selected source frame")
            }
            image = raster
        } else if let pts, let generator {
            let decoded = try await generator.image(at: CMTime(value: pts.value, timescale: pts.timescale))
            guard abs(decoded.actualTime.seconds - pts.pts) < 1e-8 else {
                throw MontageEngineError.invalid("Selected boundary native PTS mismatch")
            }
            image = decoded.image
        } else {
            guard pts == nil, let imageSource = CGImageSourceCreateWithURL(source as CFURL, nil),
                  let raster = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2048,
                    kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR] as CFDictionary) else {
                throw MontageEngineError.invalid("Cannot decode selected source frame")
            }
            image = raster
        }
        try Task.checkCancellation()
        let name = cached?.frame.measurement.image ?? "source-\(nativeIndex).tiff.lzfse"
        // The lossless raster (uncompressed TIFF, LZFSE) is encoded while Vision measures the same image; the
        // measurement takes only its digest.
        let reused = cached?.raster
        let encoding = Task { () throws -> Data in
            if let reused { return reused }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, "public.tiff" as CFString, 1, nil) else {
                throw RenderError.cannotCreateFrame
            }
            CGImageDestinationAddImage(destination, image, [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFCompression: 1]] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else { throw RenderError.cannotCreateFrame }
            return try (data as NSData).compressed(using: .lzfse) as Data
        }
        defer { encoding.cancel() }
        let frame = try await measureSource(image, pts: pts, file: name, encoded: { try await encoding.value }, dependency: dependency,
            existing: cached?.frame, representativeCard: boundaryRequired ? nil : representativeCard,
            context: boundaryRequired ? "boundary" : "preparation")
        let encoded = try await encoding.value
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if cached == nil { try encoded.write(to: directory.appendingPathComponent(name), options: .atomic) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(frame).write(to: checkpoint, options: .atomic)
        return .init(frame: frame, raster: encoded)
    }
    private static func measureSource(_ image: CGImage, pts: MontageEvidence.VideoTrimEvidence.Frame?, file: String,
                                      encoded: () async throws -> Data, dependency: String, existing: PreparedMediaAnalysis.Frame?,
                                      representativeCard: MediaCard?, context: String) async throws -> PreparedMediaAnalysis.Frame {
        let faces = VNDetectFaceRectanglesRequest(), people = VNDetectHumanRectanglesRequest()
        let attention = VNGenerateAttentionBasedSaliencyImageRequest()
        let horizon = VNDetectHorizonRequest(), feature = VNGenerateImageFeaturePrintRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        var regions: [MontageEvidence.Region] = []
        var sourceRegions: [MontageEvidence.Region]?
        // Exact same-PTS selective detections seed representative VIDEO frames.
        // Their 512/1024px/upper-body settings are not claimed as full boundary detections.
        let knownPeople = representativeCard?.peopleAnalysis?.samples.first { sample in
            pts.map { p in sample.timeOffset.map { abs($0 - p.pts) < 1e-8 } ?? false } ?? false
        }
        let knownComposition = representativeCard?.compositionAnalysis?.samples.first { sample in
            pts.map { p in sample.timeOffset.map { abs($0 - p.pts) < 1e-8 } ?? false } ?? false
        }
        let sampled = knownPeople != nil && knownComposition?.attention != nil
        func add(_ kind: String, _ box: CGRect, _ confidence: Double?, _ provenance: String) {
            guard confidence.map({ $0 >= 0.6 }) ?? true, box.geometryUnitBox else { return }
            regions.append(.init(kind: kind, x: box.minX, y: box.minY, width: box.width, height: box.height,
                confidence: confidence, sourceTime: pts?.pts, provenance: provenance))
        }
        func perform(_ request: VNRequest) throws {
            try Task.checkCancellation()
            MediaAnalysisExecution.visionRequestObserved?(context)
            try? handler.perform([request])
        }
        if let existing, existing.requiresBoundaryDetections != true {
            regions = existing.measurement.regions
            sourceRegions = existing.measurement.sourceRegions
        } else if sampled, let knownPeople, let attention = knownComposition?.attention {
            for value in knownPeople.faces {
                let b = value.boundingBox
                add("face", CGRect(x: b.x, y: b.y, width: b.width, height: b.height), value.confidence, "Saved selective Vision face")
            }
            for value in knownPeople.people {
                let b = value.boundingBox
                add("person", CGRect(x: b.x, y: b.y, width: b.width, height: b.height), value.confidence, "Saved selective Vision upper body")
            }
            sourceRegions = regions
            for b in attention.salientRegions {
                add("attention", CGRect(x: b.x, y: b.y, width: b.width, height: b.height), nil, "Saved selective Vision attention")
            }
        } else {
            for request in [faces, people, attention] as [VNRequest] { try perform(request) }
            for value in faces.results ?? [] { add("face", value.boundingBox, Double(value.confidence), "Boundary source Vision") }
            for value in people.results ?? [] { add("person", value.boundingBox, Double(value.confidence), "Boundary source Vision") }
            sourceRegions = faces.results != nil && people.results != nil ? regions : nil
            for value in attention.results?.first?.salientObjects ?? [] {
                add("attention", value.boundingBox, Double(value.confidence), "Boundary source Vision")
            }
        }
        // Horizon and feature print are measured only for selected montage boundaries.
        if context == "boundary", existing?.feature == nil { try perform(horizon); try perform(feature) }
        let measurement = PreparedMediaAnalysis.SourceMeasurement(image: file, sha256: sha(try await encoded()), sourcePTS: pts,
            sourceFingerprint: dependency, regions: regions, sourceRegions: sourceRegions,
            horizonAngle: existing?.measurement.horizonAngle ?? horizon.results?.first.map { Double($0.angle) })
        let archived = try existing?.feature ?? feature.results?.first.map {
            try NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true)
        }
        return .init(pts: pts, measurement: measurement, feature: archived, requiresBoundaryDetections: sampled ? true : nil)
    }

    /// Conservative translation model: repeated displacement, low photometric residual and unique minimum.
    /// Nontranslational/deforming motion remains unknown; no physical pan or object identity claim.
    static func motion(_ samples: [Sample]) -> MontageBoundaryEvidence.Motion? {
        guard samples.count >= 3 else { return nil }
        var velocities: [(Double,Double,Double,Double)] = []
        for (a,b) in zip(samples,samples.dropFirst()) {
            let dt = Double(b.frame.screenFrame-a.frame.screenFrame)/30
            guard dt > 0 else { return nil }
            var scores: [(Int,Int,Double)] = []
            for dy in -8...8 { for dx in -8...8 {
                // The same 35×70 strided L1 photometric residual; Accelerate avoids
                // millions of Swift scalar array accesses during plan projection.
                var error = 0.0
                a.pixels.withUnsafeBufferPointer { p in b.pixels.withUnsafeBufferPointer { q in
                    var difference = [Double](repeating:0,count:70)
                    difference.withUnsafeMutableBufferPointer { d in
                        for y in stride(from:10,to:80,by:2) {
                            vDSP_vsubD(p.baseAddress!+y*160+10,2,q.baseAddress!+(y+dy)*160+10+dx,2,d.baseAddress!,1,70)
                            vDSP_vabsD(d.baseAddress!,1,d.baseAddress!,1,70)
                            var row = 0.0
                            vDSP_sveD(d.baseAddress!,1,&row,70); error += row
                        }
                    }
                } }
                scores.append((dx,dy,error/(35*70)))
            } }
            scores.sort { $0.2 < $1.2 }
            let best = scores[0]
            guard abs(best.0) < 8, abs(best.1) < 8 else { return nil } // search saturation
            let zero = scores.first { $0.0 == 0 && $0.1 == 0 }!.2
            let competitor = scores.first { abs($0.0-best.0)+abs($0.1-best.1) > 2 }!.2
            let confidence = min(1,max(0,(zero-best.2)/max(0.001,zero))*2)*min(1,max(0,(competitor-best.2)/max(0.001,competitor))*4)
            velocities.append((Double(best.0)/160/dt,-Double(best.1)/90/dt,confidence,best.2))
        }
        let p = velocities[0], q = velocities[1]
        let agreement = (p.0*q.0+p.1*q.1)/max(0.000001,hypot(p.0,p.1)*hypot(q.0,q.1))
        return .init(dx:(p.0+q.0)/2,dy:(p.1+q.1)/2,confidence:min(p.2,q.2)*max(0,agreement),kind:"repeated output-image translation, 160x90 photometric registration",residual:max(p.3,q.3))
    }
    /// Decoded, composed and measured boundary frames of one shot: up to three incoming and three outgoing.
    private static func shotSamples(plan: MontagePlan, shotIndex: Int, evidence: MontageEvidence, sources: [UUID: URL], output: URL,
                                    prepared: [UUID:PreparedMediaAnalysis.Record], preparedRoot: URL,
                                    compositionContext: CIContext) async throws -> (starts: [Sample], ends: [Sample]) {
        try Task.checkCancellation()
        let shot = plan.shots[shotIndex]
        guard let url = sources[shot.canonicalID], let media = evidence.media.first(where: { $0.canonicalID == shot.canonicalID }) else { throw MontageEngineError.invalid("Boundary source missing for \(shot.selection.mediaID)") }
        let fingerprint = try ProjectStorage.fingerprint(for:url)
        let n = shot.endFrame-shot.startFrame
        let leading = shotIndex > 0 ? [0,min(3,n-1),min(6,n-1)] : []
        let trailing = shotIndex+1 < plan.shots.count ? [max(0,n-7),max(0,n-4),n-1] : []
        let offsets = leading + trailing
        guard let sourceRecord = prepared[shot.canonicalID] else { throw MontageEngineError.analysisNeeded("MEDIA_ANALYSIS_REQUIRED: missing boundary source") }
        let generator: SourceFrameGenerator? = shot.trim == nil ? nil : SourceFrameGenerator(url:url)
        var samples: [Int:Sample] = [:]
        var measuredImages: [String:Sample] = [:]
        // The native frame shown at a shot frame: the last native PTS at or before its source time inside the Trim.
        func native(_ frame: Int) -> (pts: MontageEvidence.VideoTrimEvidence.Frame, index: Int)? {
            guard let trim = shot.trim else { return nil }
            let target = trim.sourceStart+Double(frame)/Double(n)*(trim.sourceEnd-trim.sourceStart)
            guard let native = sourceRecord.trim?.frames.last(where: {
                $0.pts >= trim.sourceStart && $0.pts < trim.sourceEnd && $0.pts <= target+1e-9
            }), let index = sourceRecord.trim?.frames.firstIndex(of: native) else { return nil }
            return (native, index)
        }
        // All boundary frames of the shot announced at once: frames after one key frame are decoded together.
        generator?.expect(Set(offsets).sorted().compactMap(native).map { CMTime(value:$0.pts.value,timescale:$0.pts.timescale) })
        for frame in Set(offsets).sorted() {
            let image: CGImage, pts: MontageEvidence.VideoTrimEvidence.Frame?
            let saved: PreparedMediaAnalysis.Frame
            do {
                let nativeIndex: Int
                if shot.trim != nil {
                    guard let found = native(frame) else { throw MontageEngineError.invalid("No legal native boundary PTS") }
                    pts = found.pts; nativeIndex = found.index
                } else { pts = nil; nativeIndex = 0 }
                let candidate = sourceRecord.frames.first { $0.pts == pts }
                let loaded = try await prepareSourceFrame(source:url,pts:pts,nativeIndex:nativeIndex,
                    dependency:sourceRecord.dependency,
                    directory:preparedRoot.appendingPathComponent(shot.canonicalID.uuidString.lowercased()),
                    saved:candidate,generator:generator,boundaryRequired:true)
                saved = loaded.frame
                let rasterData = try PreparedMediaAnalysis.rasterData(loaded.raster,name:loaded.frame.measurement.image)
                guard let imageSource = CGImageSourceCreateWithData(rasterData as CFData,nil),
                      let raster = CGImageSourceCreateImageAtIndex(imageSource,0,nil) else {
                    throw MontageEngineError.invalid("Cannot decode exact boundary proxy")
                }
                image = raster
            }
            let rendered = try composed(image,shot:shot,frame:frame,context:compositionContext)
            let name = String(format:"%02d-%@-f%03d.png",shot.occurrence,media.alias,frame)
            let encoded = try png(rendered)
            try encoded.write(to:output.appendingPathComponent(name),options:.atomic)
            let m = try affine(shot,frame:frame)
            let imageKey = String(describing:[m.a,m.b,m.c,m.d,m.tx,m.ty]) + ":" + String(pts?.pts ?? -1)
            var sample: Sample
            if var reused = measuredImages[imageKey] {
                let f = reused.frame
                reused.frame = .init(screenFrame:frame,sourcePTS:pts,image:name,sha256:f.sha256,brightness:f.brightness,
                    contrast:f.contrast,saturation:f.saturation,warmth:f.warmth,spatialRGB:f.spatialRGB,regions:f.regions,horizonAngle:f.horizonAngle)
                sample = reused
            } else {
                sample = try await measurements(rendered,screenFrame:frame,pts:pts,file:name,saved:saved,encoded:encoded)
                measuredImages[imageKey] = sample
            }
            sample.frame.sourceRegions = saved.measurement.sourceRegions
            if let w = shot.composition.sourceWidth, let h = shot.composition.sourceHeight {
                sample.frame.regions = saved.measurement.regions.compactMap { region in
                    let box = CGRect(x:region.x*Double(w),y:region.y*Double(h),width:region.width*Double(w),height:region.height*Double(h)).applying(m)
                    let normalized = CGRect(x:box.minX/1280,y:box.minY/720,width:box.width/1280,height:box.height/720)
                    guard normalized.geometryUnitBox else { return nil }
                    return .init(kind:region.kind,x:normalized.minX,y:normalized.minY,width:normalized.width,height:normalized.height,
                        confidence:region.confidence,sourceTime:pts?.pts,provenance:"Prepared source Vision projected through CameraPath")
                }
            }
            let savedRegions = (media.geometry?.regions ?? []).filter { region in
                guard (region.confidence ?? 0) >= 0.6 else { return false }
                if let pts { return region.sourceTime.map { abs($0-pts.pts) <= 0.1 } ?? false }
                return region.sourceTime == nil
            }
            // Reuse measured object/subject geometry only at relevant source times.
            // Sparse VIDEO boxes never stand in for newly decoded boundary observations.
            if let w = shot.composition.sourceWidth, let h = shot.composition.sourceHeight {
                let m = try affine(shot,frame:frame)
                for region in savedRegions where region.kind != "face" {
                    let sourceRect = CGRect(x:region.x*Double(w),y:region.y*Double(h),width:region.width*Double(w),height:region.height*Double(h))
                    let box = sourceRect.applying(m)
                    let normalized = CGRect(x:box.minX/1280,y:box.minY/720,width:box.width/1280,height:box.height/720)
                    if normalized.geometryUnitBox {
                        sample.frame.regions.append(.init(kind:region.kind,x:normalized.minX,y:normalized.minY,width:normalized.width,height:normalized.height,
                            confidence:region.confidence,sampleIndex:region.sampleIndex,sourceTime:region.sourceTime,provenance:"Saved geometry projected through boundary camera: "+region.provenance))
                    }
                }
            }
            sample.frame.sourceFingerprint = fingerprint
            samples[frame] = sample
        }
        guard fingerprint == (try ProjectStorage.fingerprint(for:url)) else { throw MontageEngineError.invalid("Source changed during boundary analysis") }
        print("Boundary images \(shot.occurrence)/\(plan.shots.count): \(media.alias)"); fflush(stdout)
        return (Set(leading).sorted().map { samples[$0]! }, Set(trailing).sorted().map { samples[$0]! })
    }
    static func analyze(plan: MontagePlan, evidence: MontageEvidence, sources: [UUID: URL], output: URL, prepared: [UUID:PreparedMediaAnalysis.Record], preparedRoot: URL) async throws -> MontageEvidence {
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:true)
        let analysisContext = sha(Data("boundary-raster-8-cinematic-subpixel:".utf8))
        let cacheURL = output.appendingPathComponent("boundary-evidence.json")
        if let data = try? Data(contentsOf:cacheURL), let cached = try? JSONDecoder().decode([MontageBoundaryEvidence].self,from:data), cached.count == max(0,plan.shots.count-1) {
            var reusable = true
            var fingerprints: [UUID:String] = [:]
            for shot in plan.shots {
                guard let url = sources[shot.canonicalID] else { reusable = false; break }
                fingerprints[shot.canonicalID] = try ProjectStorage.fingerprint(for:url)
            }
            for i in 1..<plan.shots.count where reusable {
                let pair = cached[i-1], a = plan.shots[i-1], b = plan.shots[i]
                reusable = pair.analysisContext == analysisContext && MontageBoundaryPolicy.valid(pair,a:a,b:b,snapshot:evidence.snapshotID)
                for (shot,frames) in [(a,pair.outgoing),(b,pair.incoming)] where reusable {
                    for f in frames {
                        guard f.sourceFingerprint == fingerprints[shot.canonicalID],
                              let png = try? Data(contentsOf:output.appendingPathComponent(f.image)), sha(png) == f.sha256 else { reusable = false; break }
                    }
                }
            }
            if reusable { var result = evidence; result.boundaries = cached; print("Reused verified boundary images/measurements; no decode or Vision"); return result }
        }
        // Sources are independent: up to four at once (shots of one source stay in order in one task), each shot's
        // samples kept at its index, so the evidence is the same as one shot at a time.
        var starts = [[Sample]](repeating:[],count:plan.shots.count), ends = [[Sample]](repeating:[],count:plan.shots.count)
        let groups = Dictionary(grouping:plan.shots.indices,by: { plan.shots[$0].canonicalID }).values.sorted { $0[0] < $1[0] }
        try await withThrowingTaskGroup(of: [(Int,[Sample],[Sample])].self) { group in
            var pending = groups.makeIterator()
            func enqueue(_ indices: [Int]) {
                group.addTask {
                    let context = CIContext(options: [.workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!])
                    var done: [(Int,[Sample],[Sample])] = []
                    for shotIndex in indices {
                        let measured = try await shotSamples(plan:plan,shotIndex:shotIndex,evidence:evidence,sources:sources,output:output,
                            prepared:prepared,preparedRoot:preparedRoot,compositionContext:context)
                        done.append((shotIndex,measured.starts,measured.ends))
                    }
                    return done
                }
            }
            for _ in 0..<4 { if let next = pending.next() { enqueue(next) } }
            while let done = try await group.next() {
                for (index,a,b) in done { starts[index] = a; ends[index] = b }
                if let next = pending.next() { enqueue(next) }
            }
        }
        func observedMotion(_ samples: [Sample], _ shot: MontagePlan.Shot) -> MontageBoundaryEvidence.Motion? {
            guard shot.selection.kind == "VIDEO",
                  let width = shot.composition.sourceWidth, let height = shot.composition.sourceHeight,
                  let transform = try? affine(shot,frame:0) else { return motion(samples) }
            let box = CGRect(x:0,y:0,width:width,height:height).applying(transform)
            let foreground = CGRect(x:box.minX/8,y:(720-box.maxY)/8,width:box.width/8,height:box.height/8)
            return CinematicMotionRegistration.measure(samples,foreground:foreground) ?? motion(samples)
        }
        var boundaries: [MontageBoundaryEvidence] = []
        for i in 1..<plan.shots.count {
            var distance: Double?
            if let a = ends[i-1].last?.feature, let b = starts[i].first?.feature {
                var value: Float = 0
                if (try? a.computeDistance(&value,to:b)) != nil { distance = Double(value) }
            }
            boundaries.append(.init(revision:MontageBoundaryPolicy.revision,dependency:MontageBoundaryPolicy.dependency(plan.shots[i-1],plan.shots[i],snapshot:evidence.snapshotID),fromOccurrence:i,toOccurrence:i+1,
                outgoing:ends[i-1].map(\.frame),incoming:starts[i].map(\.frame),outgoingMotion:observedMotion(ends[i-1],plan.shots[i-1]),incomingMotion:observedMotion(starts[i],plan.shots[i]),featureDistance:distance,
                limitations:["Saved native source Vision projected through camera; full-source feature distance measures source compatibility, not composed-image equivalence", "PNG/VisualMetrics are composed source sRGB before creative grade; grade continuity checked separately, not a Renderer simulation", "Vision horizon tilt only", "Conservative translation model rejects deformation, ambiguity or absent repeated displacement"],analysisContext:analysisContext))
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        try encoder.encode(boundaries).write(to:cacheURL,options:.atomic)
        var result = evidence; result.boundaries = boundaries
        return result
    }
}

nonisolated extension MontageEngine {
    /// Complete opt-in boundary path. Caller retains leases. Existing prepared Trim evidence is reused.
    static func plan(direction: MontageDirection, evidence: MontageEvidence, boundarySources: [UUID: URL], boundaryOutput: URL, prepared: [UUID:PreparedMediaAnalysis.Record], preparedRoot: URL) async throws -> MontagePlan {
        var active: [String: UUID] = [:]
        func observe(_ name: String, _ status: String, _ seconds: Double?, _ error: String?) {
            if status == "running" { active[name] = GenerateWorkflow.current?.begin(name) }
            else if let id = active.removeValue(forKey: name) { GenerateWorkflow.current?.end(id, error: error) }
        }
        return try await GenerateWorkflow.asyncStage("MontagePlan formation") {
        var measured = GeneratePerformance.start()
        let scaffold = try plan(direction:direction,evidence:evidence,measure: { GeneratePerformance.duration($0,$1,detail:"scaffold") }, observe: observe)
        GeneratePerformance.end("Composition Camera scaffold",measured)
        measured = GeneratePerformance.start()
        var measuredInput = try await MediaAnalysisExecution.$boundaryAnalysisAllowed.withValue(true) {
            try await CinematicEvidenceAnalyzer.prepare(plan:scaffold,evidence:evidence,sources:boundarySources,
                cache:boundaryOutput.deletingLastPathComponent().appendingPathComponent("cinematic-evidence"))
        }
        GeneratePerformance.end("Cinematic evidence (scaffold)",measured)
        // Re-budget once from the fixed pre-activity edge measurements, then measure
        // only candidates for those final durations. The anchor stays in schema 1.
        measured = GeneratePerformance.start()
        let rhythmic = try plan(direction:direction,evidence:measuredInput)
        GeneratePerformance.end("Rhythmic plan",measured)
        measured = GeneratePerformance.start()
        measuredInput = try await MediaAnalysisExecution.$boundaryAnalysisAllowed.withValue(true) {
            try await CinematicEvidenceAnalyzer.prepare(plan:rhythmic,evidence:measuredInput,sources:boundarySources,
                cache:boundaryOutput.deletingLastPathComponent().appendingPathComponent("cinematic-evidence"))
        }
        GeneratePerformance.end("Cinematic evidence (rhythmic)",measured)
        measured = GeneratePerformance.start()
        let composed = try plan(direction:direction,evidence:measuredInput)
        GeneratePerformance.end("Composed plan",measured)
        measured = GeneratePerformance.start()
        let measuredBoundaries = try await GenerateWorkflow.asyncStage("Boundary Analysis") { try await MediaAnalysisExecution.$boundaryAnalysisAllowed.withValue(true) { try await MontageBoundaryAnalyzer.analyze(plan:composed,evidence:measuredInput,sources:boundarySources,output:boundaryOutput,prepared:prepared,preparedRoot:preparedRoot) } }
        let enriched = CinematicMontageEvidence.attachBoundaries(measuredBoundaries,plan:composed)
        GeneratePerformance.end("Boundary Analysis",measured)
        measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("Compatibility Composition Camera Transition final",measured) }
        let directed = try plan(direction:direction,evidence:enriched,measure: { GeneratePerformance.duration($0,$1,detail:"directed") }, observe: observe)
        if directed.shots.contains(where: { $0.selection.kind == "VIDEO" }) {
            // Refresh against the final scene route before publishing transitions.
            // Unchanged paths reuse verified pixels; changed paths never reuse stale composition.
            let refreshed = GeneratePerformance.start()
            let finalEvidence = try await MediaAnalysisExecution.$boundaryAnalysisAllowed.withValue(true) {
                try await MontageBoundaryAnalyzer.analyze(plan:directed,evidence:enriched,sources:boundarySources,output:boundaryOutput,
                    prepared:prepared,preparedRoot:preparedRoot)
            }
            GeneratePerformance.end("Boundary Analysis (final route)",refreshed)
            return try plan(direction:direction,evidence:CinematicMontageEvidence.attachBoundaries(finalEvidence,plan:directed),measure: { GeneratePerformance.duration($0,$1,detail:"final") }, observe:observe)
        }
        return directed
        }
    }
}
