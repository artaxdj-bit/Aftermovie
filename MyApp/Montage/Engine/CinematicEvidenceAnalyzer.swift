import AVFoundation
import CoreGraphics
import Foundation
import ImageIO

/// Bounded numeric analysis of selected sources. No model, GMI or Trim mutation.
nonisolated enum CinematicEvidenceAnalyzer {
    static let revision = "cinematic-measurements-1-photo1024-gradient010-motion160x90-native-3candidates"
    struct Cache<T: Codable & Equatable & Sendable>: Codable {
        let revision: String
        let dependency: String
        let payloadDigest: String
        let value: T
    }
    static func cached<T: Codable & Equatable & Sendable>(_ type: T.Type, key: String, root: URL) throws -> T? {
        let url = root.appendingPathComponent(key+".json")
        guard let bytes = try? Data(contentsOf:url), let record = try? JSONDecoder().decode(Cache<T>.self,from:bytes),
              record.revision == revision, record.dependency == key,
              try CinematicMontageEvidence.digest(record.value) == record.payloadDigest else { return nil }
        return record.value
    }
    static func save<T: Codable & Equatable & Sendable>(_ value: T, key: String, root: URL) throws {
        let record = Cache(revision:revision,dependency:key,payloadDigest:try CinematicMontageEvidence.digest(value),value:value)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        try encoder.encode(record).write(to:root.appendingPathComponent(key+".json"),options:.atomic)
    }

    static func prepare(plan: MontagePlan, evidence: MontageEvidence, sources: [UUID:URL], cache: URL) async throws -> MontageEvidence {
        // Media are independent: up to four at once, each result written back at its own index (the same evidence as
        // one medium at a time).
        var enrichedMedia = evidence.media
        let work = enrichedMedia.indices.filter { i in
            let media = enrichedMedia[i]
            return plan.shots.contains { $0.canonicalID == media.canonicalID } && media.cinematicData != nil && sources[media.canonicalID] != nil
        }
        try await withThrowingTaskGroup(of: (Int, CinematicMontageEvidence.Media).self) { group in
            var pending = work.makeIterator()
            func enqueue(_ i: Int) {
                let media = enrichedMedia[i]
                group.addTask {
                    (i, try await measured(media:media,shots:plan.shots.filter { $0.canonicalID == media.canonicalID },
                        data:media.cinematicData!,url:sources[media.canonicalID]!,cache:cache))
                }
            }
            for _ in 0..<4 { if let next = pending.next() { enqueue(next) } }
            while let (i, data) = try await group.next() {
                enrichedMedia[i].cinematicData = data
                if let next = pending.next() { enqueue(next) }
            }
        }
        return .init(snapshotID:evidence.snapshotID,media:enrichedMedia,boundaries:evidence.boundaries)
    }

    /// PHOTO quality or VIDEO candidate edge motion of one selected medium.
    private static func measured(media: MontageEvidence.Media, shots: [MontagePlan.Shot], data input: CinematicMontageEvidence.Media,
                                 url: URL, cache: URL) async throws -> CinematicMontageEvidence.Media {
        try Task.checkCancellation()
        var data = input
        let fingerprint = try ProjectStorage.fingerprint(for:url)
        guard try SimilarityService.fullDigest(url) == data.sourceDigest else {
            throw MontageEngineError.invalid("Stale cinematic source digest: \(media.alias)")
        }
        if media.kind == "PHOTO" {
            let key = try CinematicMontageEvidence.digest([revision,data.dependency,fingerprint,"photo"])
            if let value = try cached(CinematicMontageEvidence.PhotoQuality.self,key:key,root:cache) {
                data.photoQuality = .measured(value,"Oriented PHOTO pixels; gradient heuristic at <=1024px, not calibrated optical sharpness")
            } else {
                do {
                    let quality = try photo(url:url,media:media,data:data)
                    data.photoQuality = .measured(quality,"Oriented PHOTO pixels; gradient heuristic at <=1024px, not calibrated optical sharpness")
                    try save(quality,key:key,root:cache)
                } catch {
                    try Task.checkCancellation()
                    data.photoQuality = .failed("PHOTO pixel analysis: \(error.localizedDescription)")
                }
            }
        } else {
            let generator = SourceFrameGenerator(url:url)
            var seen = Set<String>(), candidates = data.candidates
            // Keep the fixed pre-activity measurements as well as final-duration candidates.
            var work: [(trim: MontagePlan.Trim, candidate: MontagePlan.TrimCandidate, frames: [MontageEvidence.VideoTrimEvidence.Frame],
                        key: String, saved: CinematicMontageEvidence.Candidate?)] = []
            for shot in shots {
                guard let trim = shot.trim else { continue }
                // Preserve the existing policy ranking and exact selected Trim.
                let ranked = (trim.audit?.candidates ?? []).filter(\.accepted).sorted {
                    if $0.selected != $1.selected { return $0.selected }
                    if $0.score != $1.score { return $0.score > $1.score }
                    return $0.sourceStart == $1.sourceStart ? $0.sourceEnd < $1.sourceEnd : $0.sourceStart < $1.sourceStart
                }
                for candidate in ranked.prefix(3) {
                    let frames = media.videoTrimEvidence?.frames.filter { $0.pts >= candidate.sourceStart && $0.pts < candidate.sourceEnd } ?? []
                    let key = try CinematicMontageEvidence.digest([revision,data.dependency,fingerprint,trim.eventID,
                        String(trim.sourceStart),String(trim.sourceEnd),String(candidate.sourceStart),String(candidate.sourceEnd),try CinematicMontageEvidence.digest(frames)])
                    guard seen.insert(key).inserted else { continue }
                    work.append((trim, candidate, frames, key, try cached(CinematicMontageEvidence.Candidate.self,key:key,root:cache)))
                }
            }
            // The edge frames still to measure, announced at once: frames after one key frame are decoded together.
            generator.expect(work.filter { $0.saved == nil }.flatMap { item in
                [true,false].map { edgeFrames(item.frames,entry:$0) }.filter { $0.count == 3 }.joined().map { CMTime(value:$0.value,timescale:$0.timescale) }
            })
            for (trim, candidate, frames, key, saved) in work {
                var value: CinematicMontageEvidence.Candidate
                if let saved {
                    value = .init(eventID:saved.eventID,forTrimStart:trim.sourceStart,forTrimEnd:trim.sourceEnd,sourceStart:saved.sourceStart,sourceEnd:saved.sourceEnd,
                        selected:candidate.selected,entry:saved.entry,exit:saved.exit)
                } else {
                    let entry = try await edge(frames:frames,entry:true,data:data,generator:generator)
                    let exit = try await edge(frames:frames,entry:false,data:data,generator:generator)
                    value = .init(eventID:trim.eventID,forTrimStart:trim.sourceStart,forTrimEnd:trim.sourceEnd,sourceStart:candidate.sourceStart,sourceEnd:candidate.sourceEnd,
                        selected:candidate.selected,entry:entry,exit:exit)
                    // Decode failures are retryable. A valid but unregistrable edge is reusable unknown.
                    if entry.velocity.state != .failed && exit.velocity.state != .failed { try save(value,key:key,root:cache) }
                }
                candidates.removeAll { $0.eventID == value.eventID && $0.forTrimStart == value.forTrimStart && $0.forTrimEnd == value.forTrimEnd && $0.sourceStart == value.sourceStart && $0.sourceEnd == value.sourceEnd }
                candidates.append(value)
            }
            data.candidates = candidates
        }
        guard try ProjectStorage.fingerprint(for:url) == fingerprint else {
            throw MontageEngineError.invalid("Source changed during cinematic evidence analysis")
        }
        return data
    }

    static func photo(url: URL, media: MontageEvidence.Media, data: CinematicMontageEvidence.Media) throws -> CinematicMontageEvidence.PhotoQuality {
        guard let geometry = media.geometry,
              let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source,0,[
                kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceCreateThumbnailWithTransform:true,
                kCGImageSourceThumbnailMaxPixelSize:1024,
                kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR] as CFDictionary),
              let pixels = PreparedMediaSample(sourceImage:image,sampleIndex:0,timeOffset:nil).pixels(maximumDimension:1024,includeGradients:true)
        else { throw MontageEngineError.invalid("Cannot decode PHOTO quality pixels") }
        var regions = data.windows.first?.samples.flatMap(\.regions).filter { $0.role != "attention" } ?? []
        if regions.isEmpty { regions = data.windows.first?.samples.flatMap(\.regions) ?? [] }
        if regions.isEmpty {
            regions = [.init(id:"fullSource",role:"source",labels:[],box:.init(kind:"source",x:0,y:0,width:1,height:1,provenance:"No significant ROI; full source quality"))]
        }
        let sharp = regions.map { r -> CinematicMontageEvidence.SharpRegion in
            let b = r.box
            let bounds = QualityRect(x:b.x,y:b.y,width:b.width,height:b.height).pixelBounds(width:pixels.width,height:pixels.height)
            var sum = 0.0, n = 0
            let x0 = max(1,bounds.minX), x1 = min(pixels.width-1,bounds.maxX)
            let y0 = max(1,bounds.minY), y1 = min(pixels.height-1,bounds.maxY)
            if x0 < x1 && y0 < y1 {
                for y in y0..<y1 {
                    for x in x0..<x1 { sum += pixels.gradient[y*pixels.width+x]; n += 1 }
                }
            }
            return .init(regionID:r.id,box:r.box,meanGradient:n > 0
                ? .measured(sum/Double(n),"Mean local gradient on oriented analysis raster")
                : .unknown("ROI smaller than analysis raster interior"),sampledPixels:n)
        }
        let fit = min(1280/Double(geometry.width),720/Double(geometry.height))
        let weakest = sharp.map { $0.meanGradient.value ?? 0 }.min() ?? 0
        let sharpLimit = sqrt(min(1,max(0,weakest/0.10)))
        return .init(context:.init(sourceID:data.sourceID,sourceDigest:data.sourceDigest,pts:nil,nativePTS:nil,
                coordinateSpace:"oriented-source-normalized-bottom-left; scale output-pixels/source-pixel"),
            sourceWidth:geometry.width,sourceHeight:geometry.height,analysisWidth:pixels.width,analysisHeight:pixels.height,
            regions:sharp,pixelScaleLimit:1,sharpnessScaleLimit:sharpLimit,scaleRelativeToFit:sharpLimit/fit)
    }

    static func luma(_ image: CGImage) throws -> [Double] {
        var bytes = [UInt8](repeating:0,count:160*90*4)
        let success = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data:raw.baseAddress,width:160,height:90,bitsPerComponent:8,bytesPerRow:640,
                space:CGColorSpace(name:CGColorSpace.sRGB)!,bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image,in:CGRect(x:0,y:0,width:160,height:90)); return true
        }
        guard success else { throw MontageEngineError.invalid("Cannot create motion luma") }
        return (0..<14400).map { i in (0.2126*Double(bytes[i*4])+0.7152*Double(bytes[i*4+1])+0.0722*Double(bytes[i*4+2]))/255 }
    }

    /// Three distinct native frames, approximately 0.1s apart, entirely inside this candidate (fewer when it is too short).
    static func edgeFrames(_ frames: [MontageEvidence.VideoTrimEvidence.Frame], entry: Bool) -> [MontageEvidence.VideoTrimEvidence.Frame] {
        var chosen: [MontageEvidence.VideoTrimEvidence.Frame] = []
        if let anchor = entry ? frames.first : frames.last {
            chosen = [anchor]
            for offset in [0.1,0.2] {
                let t = anchor.pts+(entry ? offset : -offset)
                if let closest = frames.min(by: { abs($0.pts-t) < abs($1.pts-t) }), !chosen.contains(closest) { chosen.append(closest) }
            }
        }
        return chosen.sorted { $0.pts < $1.pts }
    }

    static func edge(frames: [MontageEvidence.VideoTrimEvidence.Frame], entry: Bool,
                     data: CinematicMontageEvidence.Media, generator: SourceFrameGenerator) async throws -> CinematicMontageEvidence.EdgeMotion {
        let chosen = edgeFrames(frames,entry:entry)
        let context = CinematicMontageEvidence.Context(sourceID:data.sourceID,sourceDigest:data.sourceDigest,
            pts:chosen.first?.pts,nativePTS:chosen.first,coordinateSpace:"oriented-source-normalized-bottom-left-per-second")
        var intervals: [CinematicMontageEvidence.MotionInterval] = []
        func unavailable(_ state: CinematicMontageEvidence.State, _ reason: String) -> CinematicMontageEvidence.EdgeMotion {
            .init(context:context,sampledPTS:chosen,intervals:intervals,
                velocity:state == .failed ? .failed(reason):.unknown(reason),stability:.unknown(reason),
                residual:intervals.map(\.residual).max(),support:intervals.map(\.support).min())
        }
        guard chosen.count == 3 else { return unavailable(.unknown,"Insufficient distinct native frames inside candidate") }
        var pixels: [[Double]] = []
        do {
            for pts in chosen {
                try Task.checkCancellation()
                let decoded = try await generator.image(at:CMTime(value:pts.value,timescale:pts.timescale))
                guard abs(decoded.actualTime.seconds-pts.pts) < 1e-8 else { return unavailable(.failed,"Native PTS decode mismatch") }
                pixels.append(try luma(decoded.image))
            }
        } catch {
            try Task.checkCancellation()
            return unavailable(.failed,"Native candidate decode: \(error.localizedDescription)")
        }
        for i in 0..<2 {
            if let fit = CinematicMotionRegistration.interval(pixels[i],pixels[i+1],seconds:chosen[i+1].pts-chosen[i].pts,
                foreground:CGRect(x:0,y:0,width:160,height:90)) {
                intervals.append(.init(startPTS:chosen[i],endPTS:chosen[i+1],velocity:.init(x:fit.x,y:fit.y,radial:fit.radial),
                    residual:fit.residual,support:fit.support))
            }
        }
        guard intervals.count == 2 else { return unavailable(.unknown,"Registration lacks unambiguous textured patch support") }
        let a = intervals[0], b = intervals[1]
        let agreement = CinematicFlowPolicy.motionAgreement(a.velocity,b.velocity)
        let stability = max(a.velocity.speed,b.velocity.speed) < 0.006 ? 1 : agreement.agreement
        let residual = max(a.residual,b.residual), support = min(a.support,b.support)
        let confidence = support*max(0,1-residual/0.05)
        let reliable = residual < 0.025 && confidence >= 0.6 && stability > 0.55
        let velocity = CinematicFlowPolicy.VisualMotion(x:(a.velocity.x+b.velocity.x)/2,y:(a.velocity.y+b.velocity.y)/2,
            radial:(a.velocity.radial+b.velocity.radial)/2)
        return .init(context:context,sampledPTS:chosen,intervals:intervals,
            velocity:reliable ? .measured(velocity,"Existing subpixel patch registration; source image flow only",confidence:confidence)
                : .init(state:.unknown,value:nil,confidence:confidence,provenance:"Registration failed residual/support/stability gate; interval fits retained"),
            stability:.measured(stability,"Agreement of two native-time registration intervals"),residual:residual,support:support)
    }
}
