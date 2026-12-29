import Foundation
import CoreGraphics

nonisolated extension MontageEvidence.Region {
    var rect: CGRect { .init(x: x, y: y, width: width, height: height) }
    init(_ observation: GeometryObservation) {
        kind = observation.kind.rawValue
        x = observation.box.minX; y = observation.box.minY
        width = observation.box.width; height = observation.box.height
        confidence = observation.confidence; sampleIndex = observation.sampleIndex
        sourceTime = observation.sourceTime; provenance = observation.provenance
    }
}

nonisolated extension MontageEvidence.Geometry {
    init(card: MediaCard) {
        var observations = GeometryPlanner.observations(card: card)
        // Protect secondary people too, even when Inspector selected a different main subject.
        for sample in card.peopleAnalysis?.samples ?? [] {
            for person in sample.people where person.confidence >= 0.6 {
                let b = person.boundingBox
                let r = CGRect(x: b.x, y: b.y, width: b.width, height: b.height)
                if r.geometryUnitBox {
                    observations.append(.init(kind: .object, box: r, confidence: person.confidence,
                        sampleIndex: sample.sampleIndex, sourceTime: sample.timeOffset, provenance: "Vision secondary person"))
                }
            }
        }
        let hints = [card.sceneUnderstanding?.spatialContext].compactMap { $0 } + (card.captionAnalysis?.samples.map(\.text) ?? [])
        self.init(width: card.width, height: card.height, regions: observations.map(MontageEvidence.Region.init), sceneHints:hints)
    }
}

nonisolated enum MontageCompositionPolicy {
    struct Resolution {
        let composition: MontagePlan.Composition
        let path: CameraPath?
        let protected: [CGRect]
    }
    static func affine(_ m: CGAffineTransform) -> [Double] { [m.a,m.b,m.c,m.d,m.tx,m.ty] }
    /// Maximum discarded source area on the final monotone-scale path, not just its baseline.
    static func finalComposition(_ baseline: MontagePlan.Composition, camera: MontagePlan.Camera) -> MontagePlan.Composition {
        guard ["subjectSafeFill", "subjectSafePanel"].contains(baseline.mode), let width = baseline.sourceWidth, let height = baseline.sourceHeight else { return baseline }
        let peakScale = camera.affineEndpoints.map { hypot($0[0],$0[1]) }.max() ?? 0
        guard peakScale > 0 else { return baseline }
        let fraction: Double
        if baseline.mode == "subjectSafePanel" {
            let viewport = CGRect(x:0,y:0,width:baseline.outputWidth,height:baseline.outputHeight)
            fraction = camera.affineEndpoints.map { v in
                let rect = CGRect(x:0,y:0,width:width,height:height).applying(.init(a:v[0],b:v[1],c:v[2],d:v[3],tx:v[4],ty:v[5]))
                let visible = rect.intersection(viewport)
                return max(0,1-visible.width*visible.height/(rect.width*rect.height))
            }.max() ?? 0
        } else {
            fraction = max(0,1-min(1,Double(baseline.outputWidth*baseline.outputHeight)/(peakScale*peakScale*Double(width)*Double(height))))
        }
        return .init(mode:baseline.mode,anchor:baseline.anchor,maximumCropFraction:fraction,
            protectSkinAndFaces:baseline.protectSkinAndFaces,rationale:baseline.rationale,
            sourceWidth:width,sourceHeight:height,outputWidth:baseline.outputWidth,outputHeight:baseline.outputHeight,
            baselineAffine:baseline.baselineAffine,protectedRegions:baseline.protectedRegions,background:baseline.background)
    }
    static func choose(media: MontageEvidence.Media, trim: MontagePlan.Trim?, frames: Int,
                       scene: MontageDirection.Scene, framing: MontageTemplate.Framing = .init()) throws -> Resolution {
        guard let geometry = media.geometry else {
            return .init(composition: .init(mode: "contain", anchor: .init(x: 0.5,y: 0.5), maximumCropFraction: 0,
                protectSkinAndFaces: true, rationale: "Missing source dimensions: locked full-source fit required; geometry cannot be certified."), path: nil, protected: [])
        }
        guard geometry.width > 0, geometry.height > 0,
              geometry.regions.allSatisfy({ $0.rect.geometryUnitBox && GeometryObservation.Kind(rawValue: $0.kind) != nil &&
                  ($0.sourceTime.map { $0.isFinite && $0 >= 0 } ?? true) && ($0.confidence.map { $0.isFinite && (0...1).contains($0) } ?? true) }) else {
            throw MontageEngineError.invalid("Invalid oriented geometry for \(media.alias)")
        }
        let size = CGSize(width: geometry.width,height: geometry.height)
        let raster = CGRect(origin: .zero,size: size)
        // Restore the old RenderGeometry/command source-window contract. Observations
        // from another event/trim must not choose the current composition centre.
        let regions = geometry.regions.filter { region in
            guard media.kind == "VIDEO" else { return region.sourceTime == nil }
            guard let time = region.sourceTime, let trim else { return false }
            return time >= trim.sourceStart && time < trim.sourceEnd
        }
        let protected = regions.map { region in
            let r = region.rect
            let pad = region.kind == "face" ? 0.05 : 0.015
            return r.insetBy(dx: -r.width*pad,dy: -r.height*pad).intersection(CGRect(x:0,y:0,width:1,height:1))
        }
        let constraints = protected.map { GeometryConstraint(value: .protectedRegion($0), strength: .technical, provenance: "Montage saved ROI") }
        let observations = regions.map { GeometryObservation(kind: GeometryObservation.Kind(rawValue:$0.kind)!, box:$0.rect,
            confidence:$0.confidence, sampleIndex:$0.sampleIndex, sourceTime:$0.sourceTime, provenance:$0.provenance) }
        var input = GeometryInput(itemID: media.canonicalID,
            source: .init(mediaID: media.canonicalID,kind: media.kind == "PHOTO" ? .image : .video,size:size),
            viewport: CGRect(x:0,y:0,width:1280,height:720), activeFrames: .init(start:0,end:Int64(frames)),
            constraints:constraints, evidence:observations, authoredCompositionResolved:true, smartFill:true)
        let text = (scene.mood + " " + media.content.joined(separator:" ") + " " + geometry.sceneHints.joined(separator:" ")).lowercased()
        let contextual = ["panoram", "landscape", "aerial", "drone", "wide scene", "пейзаж", "аэро"].contains { text.contains($0) }
        // Wide establishing scenes retain more context than intimate scenes; neither preference overrides hard protection.
        let safePortrait = media.kind == "PHOTO" && size.width < size.height && !protected.isEmpty
        let retainedFloor = safePortrait ? 0.28 : contextual ? 0.78 : 0.55
        var reason = "PHOTO automatic subject/attention placement with all saved ROIs protected."
        if regions.isEmpty {
            input.constraints.append(.init(value:.protectedRegion(CGRect(x:0,y:0,width:1,height:1)),strength:.technical,provenance:"No measured ROI: preserve every source pixel"))
            reason = "No measured protected regions: full-source foreground required; absence of detections does not authorize a crop."
        }
        if media.kind == "VIDEO" {
            input.constraints.append(.init(value:.protectedRegion(CGRect(x:0,y:0,width:1,height:1)),strength:.technical,provenance:"Preserve full source context"))
            reason = "VIDEO preserves natural motion and full source: sampled positions cannot bound motion between observations (\(regions.count) saved ROIs)."
        }
        var plan = GeometryPlanner.plan(input).plan
        // A template may fill the frame with a landscape PHOTO: at most `fillCrop` of it leaves, faces stay whole, else the
        // measured subject stays as central as the crop allows.
        var kept: [Int]? = nil
        let aspect = size.width/size.height, frameAspect = 1280.0/720
        if media.kind == "PHOTO", framing.fillCrop > 0, aspect > 1, 1-min(aspect,frameAspect)/max(aspect,frameAspect) <= framing.fillCrop {
            let faces = protected.indices.filter { regions[$0].kind == "face" }
            let hull = (faces.isEmpty ? Array(protected.indices) : faces).reduce(CGRect.null) { $0.union(protected[$1]) }
            let w = min(1,frameAspect/aspect), h = min(1,aspect/frameAspect)
            let crop = CGRect(x:min(max((hull.isNull ? 0.5:hull.midX)-w/2,0),1-w),y:min(max((hull.isNull ? 0.5:hull.midY)-h/2,0),1-h),width:w,height:h)
            let whole = protected.indices.filter { crop.insetBy(dx:-1e-9,dy:-1e-9).contains(protected[$0]) }
            var candidate = input; candidate.smartFill = false
            candidate.constraints = whole.map { .init(value:.protectedRegion(protected[$0]),strength:.technical,provenance:"Montage saved ROI") }
                + [.init(value:.crop(crop)),.init(value:.placement(.fill))]
            if faces.allSatisfy(whole.contains), let full = GeometryPlanner.plan(candidate).plan {
                plan = full; kept = whole
                reason = "PHOTO fills the frame by the template's framing rule (\(whole.count) of \(protected.count) saved ROIs whole, every face whole)."
            }
        }
        if kept == nil, media.kind == "PHOTO", !protected.isEmpty, plan?.background != BackgroundDecision.none {
            // The pre-Geometry renderer selected safeCrop before aspect fitting. Keep
            // its measured-ROI crop candidate, then certify it with the shared core.
            let hull = protected.reduce(CGRect.null) { $0.union($1) }
            if case .fill(let crop,_) = FramingDecision.safeCrop(protected:hull,sourceAspect:size.width/size.height,aspect:1280.0/720) {
                var candidate = input; candidate.smartFill = false
                candidate.constraints += [.init(value:.crop(crop)),.init(value:.placement(.fill))]
                if let safe = GeometryPlanner.plan(candidate).plan {
                    plan = safe
                    reason += " Legacy safeCrop → certified Geometry fill selected."
                }
            }
        }
        if kept == nil, let candidate = plan {
            let s = hypot(candidate.cameraPath.baseline.a,candidate.cameraPath.baseline.b)
            let retained = min(1,input.viewport.width*input.viewport.height/(s*s*raster.width*raster.height))
            if retained < retainedFloor { plan = nil; reason += " Fill loses context: retained \(retained) < \(retainedFloor)." }
        }
        if plan == nil || plan?.background == .sameSourceBlur {
            // A soft fill anchor is not an authored foreground position. The historical
            // fit branch centres the complete source at min(viewport/source), instead
            // of shrinking the off-centre fill path around the output midpoint.
            // Reuse strictPlan's exact fit, and retain the established Smart Fill plate.
            var fit = input; fit.smartFill = false
            fit.constraints.removeAll { constraint in
                switch constraint.value { case .placement,.background,.fullCoverage: return true; default:return false }
            }
            let covers = abs(size.width/size.height-1280.0/720) < 1e-10
            fit.constraints += [.init(value:.placement(.fit)),.init(value:.background(covers ? .none:.sameSourceBlur))]
            plan = GeometryPlanner.plan(fit).plan
            reason += " Legacy centred full-source fit selected; automatic fill anchor discarded, foreground uses maximum aspect-fit scale."
        }
        guard let plan else { throw MontageEngineError.invalid("No safe composition: \(media.alias)") }
        let path = plan.cameraPath
        // Cinematic full-source compositions retain maximum aspect-fit. Any canvas
        // motion uses the available lateral/vertical slack instead of adding insets.
        let s = hypot(path.baseline.a,path.baseline.b)
        let fillScale = max(1280/size.width,720/size.height)
        let fill = s >= fillScale-1e-10
        let p = CGPoint(x:640,y:360).applying(path.baseline.inverted())
        let shown = kept ?? Array(protected.indices)
        var pixels = shown.map { protected[$0] }.map { CGRect(x:$0.minX*size.width,y:$0.minY*size.height,width:$0.width*size.width,height:$0.height*size.height) }
        if !fill { pixels.append(raster) }
        let proof = CoverageSolver.certify(path:path, requireCoverage:fill, protectedRegions:pixels)
        guard proof.status == .certified || proof.status == .notRequired else { throw MontageEngineError.invalid("Composition proof failed: \(proof.detail)") }
        let savedRegions: [MontageEvidence.Region] = shown.map { (regions[$0],protected[$0]) }.map { original,r in
            .init(kind:original.kind,x:r.minX,y:r.minY,width:r.width,height:r.height,confidence:original.confidence,
                sampleIndex:original.sampleIndex,sourceTime:original.sourceTime,provenance:original.provenance + " + safety padding")
        }
        let cropFraction = max(0,1-min(1,1280*720/(s*s*size.width*size.height)))
        let composition = MontagePlan.Composition(mode:fill ? "subjectSafeFill" : "contain",anchor:.init(x:p.x/size.width,y:p.y/size.height),
            maximumCropFraction:cropFraction,protectSkinAndFaces:true,
            rationale:reason + " Smart Fill=\(plan.background); " + plan.diagnostics.map(\.detail).joined(separator:"; ") + " MOOD=\(scene.mood); context=\(contextual); \(proof.detail)",
            sourceWidth:geometry.width,sourceHeight:geometry.height,baselineAffine:affine(path.baseline),protectedRegions:savedRegions,background:plan.background == .sameSourceBlur ? "sameSourceBlur" : "none")
        return .init(composition:composition,path:path,protected:pixels)
    }
}
