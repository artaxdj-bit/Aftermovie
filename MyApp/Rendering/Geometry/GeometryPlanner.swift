import Foundation
import CoreGraphics

nonisolated enum GeometryPlanner {
    static func plan(_ input: GeometryInput) -> GeometryPlanningResult {
        input.smartFill ? smartPlan(input) : strictPlan(input)
    }

    /// Smart Fill is a render policy above the exact affine core. Both alternatives are
    /// planned before rendering; a failed/uncertain source proof never becomes a certificate.
    private static func smartPlan(_ input: GeometryInput) -> GeometryPlanningResult {
        let artisticFit = input.constraints.contains {
            if case .placement(.fit) = $0.value { return $0.strength == .authored }; return false
        }
        if artisticFit { return strictPlan(input) }
        var base = input
        base.smartFill = false
        base.authoredCompositionResolved = true
        base.constraints.removeAll {
            switch $0.value { case .placement, .fullCoverage, .background, .protectedRegion: true; default: false }
        }
        base.constraints += [.init(value:.placement(.fill),strength:.technical),
                             .init(value:.fullCoverage(false),strength:.technical)]
        // Faces participate in the same static candidate search as the main subject.
        // Their original observations remain available for the independent protection proof.
        let faces = input.evidence.filter { $0.kind == .face && ($0.confidence ?? 0) >= 0.8 }
        base.evidence += faces.map { o in
            .init(kind:.subject,box:o.box,confidence:o.confidence,
                sampleIndex:o.sampleIndex,sourceTime:o.sourceTime,provenance:o.provenance)
        }
        // Existing saved observations choose one composition centre for the entire shot.
        let initial = strictPlan(base)
        guard let original = initial.plan else { return initial }
        var path = original.cameraPath
        let unmodified = CoverageSolver.certify(path:path,filterSupport:input.filterSupport)
        let reserve = unmodified.status == .certified ? 1 :
            CoverageSolver.overscanBound(path:path,filterSupport:input.filterSupport)
        if let reserve, reserve.isFinite, reserve >= 1 { path = path.compensated(by:reserve) }
        var proof = reserve == 1 ? unmodified : CoverageSolver.certify(path:path,filterSupport:input.filterSupport)
        let raster = CGRect(origin:.zero,size:input.source.size)
        var regions = input.constraints.compactMap { c -> CGRect? in
            if case .protectedRegion(let r) = c.value { return pixels(r,in:raster) }; return nil
        }
        for o in input.evidence where o.box.geometryUnitBox {
            if input.source.kind == .video {
                guard let t = o.sourceTime, t.isFinite else { continue }
            }
            guard o.kind != .face || (o.confidence ?? 0) >= 0.8 else { continue }
            var r = pixels(o.box,in:raster)
            if o.kind == .face { r = r.insetBy(dx:-r.width*0.05,dy:-r.height*0.05).intersection(raster) }
            regions.append(r)
        }
        let protection = regions.isEmpty ? nil : CoverageSolver.certify(path:path,requireCoverage:false,protectedRegions:regions)
        let baseScale = hypot(original.cameraPath.baseline.a,original.cameraPath.baseline.b)
        let retained = input.viewport.width*input.viewport.height /
            (baseScale*baseScale*pow(reserve ?? .infinity,2)*original.cameraPath.sourceRect.width*original.cameraPath.sourceRect.height)
        let useBlur = reserve == nil || proof.status != .certified || retained < 0.45 ||
            (reserve ?? .infinity) > 1.6 || (protection != nil && protection!.status != .certified)
        var diagnostics = original.diagnostics
        var background: BackgroundDecision = .none
        if useBlur {
            // Contain the complete authored path in a foreground over a static source plate.
            // This is a single constant framing change, never an extra camera animation.
            path = original.cameraPath
            path = path.compensated(by:CoverageSolver.foregroundContainmentScale(path:path))
            proof = CoverageSolver.certify(path:path,requireCoverage:false)
            background = .sameSourceBlur
            diagnostics.append(.init(code:.automaticFit,itemID:input.itemID,layerOperationIndex:input.operationIndex,
                operationIndex:nil,interval:path.interval,
                detail:"Same-source blur selected: excessive crop, semantic loss, or unproven source coverage; foreground coverage is not certified"))
        }
        return .planned(.init(itemID:input.itemID,background:background,
            diagnostics:diagnostics,cameraPath:path,coverage:proof))
    }

    private static func strictPlan(_ input: GeometryInput) -> GeometryPlanningResult {
        func diagnostic(_ code: GeometryDiagnostic.Code, _ detail: String, op: Int? = nil,
                        interval: ClosedRange<Double>? = nil, provenance: [String] = []) -> GeometryDiagnostic {
            .init(code: code,itemID: input.itemID,layerOperationIndex: input.operationIndex,
                  operationIndex: op,interval: interval,detail: detail,provenance: provenance)
        }
        let source = input.source, viewport = input.viewport
        let raster = CGRect(origin: .zero,size: source.size)
        let (length,overflow) = input.activeFrames.end.subtractingReportingOverflow(input.activeFrames.start)
        guard raster.geometryFinitePositive, viewport.geometryFinitePositive, source.validDomain.vertices.count <= 64, source.validDomain.isValid,
              source.validDomain.vertices.allSatisfy({ raster.insetBy(dx:-1e-9,dy:-1e-9).contains($0) }),
              input.activeFrames.start >= 0, !overflow, length > 0, length <= 108_000,
              input.activeFrames.end <= 108_000,
              input.filterSupport.isFinite, input.filterSupport >= 0 else {
            return .infeasible([diagnostic(.invalidInput,"Invalid oriented source/domain, viewport, frame range or filter support")])
        }
        // Resolve only identical properties. Local overrides broad; same-tier differences fail.
        func key(_ value: GeometryConstraint.Value) -> String {
            switch value {
            case .placement: "placement"; case .center: "center"; case .crop: "crop"
            case .scale: "scale"; case .angle: "angle"; case .protectedRegion: "protectedRegion"
            case .fullCoverage: "coverage"; case .background: "background"
            }
        }
        func payload(_ value: GeometryConstraint.Value) -> String {
            switch value {
            case .placement(let p): p.rawValue
            case .center(let p): "\(p.x),\(p.y)"
            case .crop(let r), .protectedRegion(let r): "\(r.minX),\(r.minY),\(r.width),\(r.height)"
            case .scale(let s), .angle(let s): String(s)
            case .fullCoverage(let b): String(b)
            case .background(let b): String(describing:b)
            }
        }
        var selected: [String:GeometryConstraint] = [:], protected: [CGRect] = []
        var evidence = input.evidence
        for c in input.constraints where c.strength == .evidenceSoft {
            guard valid(c.value), case .protectedRegion(let box) = c.value else {
                return .infeasible([diagnostic(.unsupportedOperation,"Soft constraints must be normalized protectedRegion hints; exact properties require authored/technical strength",provenance:[c.provenance])])
            }
            evidence.append(.init(kind:.attention,box:box,provenance:c.provenance))
        }
        for c in input.constraints where c.strength != .evidenceSoft {
            guard valid(c.value) else { return .infeasible([diagnostic(.invalidInput,"Invalid constraint \(key(c.value))",provenance:[c.provenance])]) }
            if case .protectedRegion(let r) = c.value { protected.append(pixels(r,in:raster)); continue }
            let k = key(c.value)
            if let old = selected[k] {
                let oldRank = old.strength == .authored ? 1 : 0, newRank = c.strength == .authored ? 1 : 0
                if oldRank > newRank || (oldRank == newRank && old.precedence > c.precedence) { continue }
                if oldRank == newRank && old.precedence == c.precedence && payload(old.value) != payload(c.value) {
                    return .infeasible([diagnostic(.conflictingConstraints,"Conflicting exact \(k) values",provenance:[old.provenance,c.provenance])])
                }
            }
            selected[k] = c
        }
        var normalizedCrop = CGRect(x:0,y:0,width:1,height:1)
        if case .crop(let r) = selected["crop"]?.value { normalizedCrop = r }
        let crop = pixels(normalizedCrop,in:raster)
        var diagnostics: [GeometryDiagnostic] = []
        let visible = evidence.filter { o in
            guard o.box.geometryUnitBox, o.confidence.map({ $0.isFinite && (0...1).contains($0) }) ?? true else { return false }
            if source.kind == .image { return o.sourceTime == nil }
            guard let t = o.sourceTime, t.isFinite, t >= 0 else { return false }
            return true
        }
        let authoredProtected = protected
        var faceRegions: [CGRect] = []
        // Sampled faces are protected conservatively at all path times, not interpolated identities.
        for o in visible where o.kind == .face && (o.confidence ?? 0) >= 0.8 {
            let b = pixels(o.box,in:raster)
            let margin = min(source.size.width,source.size.height)*0.01
            faceRegions.append(b.insetBy(dx: -b.width*0.04-margin,dy: -b.height*0.04-margin).intersection(raster))
        }
        let exactFraming = ["crop","center","scale","angle"].contains(where: { selected[$0] != nil })
        if !exactFraming { protected += faceRegions }
        if source.kind == .video && !visible.isEmpty {
            diagnostics.append(diagnostic(.sampledProtectionOnly,"Saved boxes constrain observed regions only; no continuous semantic tracking guarantee"))
        }
        var placement: GeometryPlacement = .fit
        let explicitPlacement = selected["placement"] != nil
        if case .placement(let p) = selected["placement"]?.value { placement = p }
        let automatic = !explicitPlacement && selected["crop"] == nil
        if automatic && input.authoredCompositionResolved && !visible.isEmpty {
            let b = max(viewport.width/crop.width,viewport.height/crop.height)
            let retained = (viewport.width/b)*(viewport.height/b)/(crop.width*crop.height)
            if retained >= 0.45 { placement = .fill }
        } else if automatic && !input.authoredCompositionResolved {
            diagnostics.append(diagnostic(.unresolvedAuthoredComposition,"Automatic crop/background disabled until caller resolves author composition; centred fit retained"))
        }
        if selected["crop"] != nil { placement = explicitPlacement ? placement : .fill }
        var baselineScale = 1.0, baselineAngle = 0.0
        if case .scale(let s) = selected["scale"]?.value { baselineScale = s }
        if case .angle(let a) = selected["angle"]?.value { baselineAngle = a*Double.pi/180 }
        var anchor = CGPoint(x:crop.midX,y:crop.midY)
        let explicitCenter = selected["center"] != nil
        if case .center(let p) = selected["center"]?.value { anchor = CGPoint(x:p.x*raster.width,y:p.y*raster.height) }

        func candidateAnchor(_ mode: GeometryPlacement) -> CGPoint? {
            if explicitCenter || mode == .fit { return anchor }
            let b = max(viewport.width/crop.width,viewport.height/crop.height)*baselineScale
            let hw = viewport.width/b/2, hh = viewport.height/b/2
            var lowX = crop.minX+hw, highX = crop.maxX-hw, lowY = crop.minY+hh, highY = crop.maxY-hh
            for r in protected {
                lowX = max(lowX,r.maxX-hw); highX = min(highX,r.minX+hw)
                lowY = max(lowY,r.maxY-hh); highY = min(highY,r.minY+hh)
            }
            guard lowX <= highX+1e-9, lowY <= highY+1e-9 else { return nil }
            func clamp(_ p: CGPoint) -> CGPoint { .init(x:min(highX,max(lowX,p.x)),y:min(highY,max(lowY,p.y))) }
            var candidates = [clamp(anchor)]
            let soft = visible.filter { $0.kind != .face }.sorted {
                let rank: [GeometryObservation.Kind:Int] = [.subject:0,.attention:1,.object:2,.face:3]
                let a = rank[$0.kind]!, b = rank[$1.kind]!
                if a != b { return a < b }
                if $0.box.minX != $1.box.minX { return $0.box.minX < $1.box.minX }
                return $0.box.minY < $1.box.minY
            }.prefix(32)
            candidates += soft.map { clamp(CGPoint(x:$0.box.midX*raster.width,y:$0.box.midY*raster.height)) }
            candidates += [CGPoint(x:lowX,y:lowY),CGPoint(x:lowX,y:highY),CGPoint(x:highX,y:lowY),CGPoint(x:highX,y:highY)]
            func score(_ p: CGPoint) -> [Double] {
                let view = CGRect(x:p.x-hw,y:p.y-hh,width:hw*2,height:hh*2)
                var scores = [0.0,0.0,0.0]
                for o in soft {
                    let box = pixels(o.box,in:raster), retained = box.intersection(view)
                    let ratio = retained.isNull ? 0 : retained.width*retained.height/(box.width*box.height)
                    let index = o.kind == .subject ? 0 : o.kind == .attention ? 1 : 2
                    // Subject is lexicographically prior to attention, then related objects.
                    // Accumulate below without changing any hard condition.
                    scores[index] += ratio
                }
                return scores
            }
            return candidates.sorted {
                let a = score($0), b = score($1)
                if a != b { return b.lexicographicallyPrecedes(a) }
                let da = hypot($0.x-anchor.x,$0.y-anchor.y), db = hypot($1.x-anchor.x,$1.y-anchor.y)
                if da != db { return da < db }
                return $0.x == $1.x ? $0.y < $1.y : $0.x < $1.x
            }.first
        }
        if let point = candidateAnchor(placement) { anchor = point }
        else if automatic {
            placement = .fit
            diagnostics.append(diagnostic(.automaticFit,"No automatic fill can preserve protected faces; fit selected"))
        } else {
            // Inferred protection cannot override explicit fill. Explicit protectedRegion still can conflict.
            protected = authoredProtected
            guard let point = candidateAnchor(placement) else {
                return .infeasible([diagnostic(.conflictingConstraints,"Exact fill cannot contain authored protected regions")])
            }
            anchor = point
        }

        let scale = (placement == .fit ? min(viewport.width/crop.width,viewport.height/crop.height) : max(viewport.width/crop.width,viewport.height/crop.height))*baselineScale
        let baseline = CGAffineTransform(translationX:-anchor.x,y:-anchor.y)
            .concatenating(.init(scaleX:scale,y:scale)).concatenating(.init(rotationAngle:baselineAngle))
            .concatenating(.init(translationX:viewport.midX,y:viewport.midY))
        if placement == .fit && !crop.geometryCorners.allSatisfy({ point in
            let p = point.applying(baseline)
            return p.geometryFinite && p.x >= viewport.minX-1e-9 && p.x <= viewport.maxX+1e-9 &&
                p.y >= viewport.minY-1e-9 && p.y <= viewport.maxY+1e-9
        }) {
            return .infeasible([diagnostic(.conflictingConstraints,"Exact baseline fit conflicts with authored anchor/scale/roll; source would be clipped")])
        }
        let domain = source.validDomain.clipped(to:crop)
        guard domain.isValid else { return .infeasible([diagnostic(.conflictingConstraints,"Explicit crop has no valid source domain")]) }
        let path = CameraPath(itemID:input.itemID,layerOperationIndex:input.operationIndex,source:source,viewport:viewport,activeFrames:input.activeFrames,
                              sourceRect:crop,baseline:baseline,steps:[],validDomain:domain)
        var requireCoverage = placement == .fill
        if case .fullCoverage(let b) = selected["coverage"]?.value { requireCoverage = b }
        let certificate = CoverageSolver.certify(path:path,filterSupport:input.filterSupport,
                                                requireCoverage:requireCoverage,protectedRegions:protected)
        if certificate.status == .rejected || certificate.status == .uncertain {
            let code: GeometryDiagnostic.Code = certificate.status == .rejected ?
                (certificate.detail.contains("Protected") ? .protectionFailure : .coverageFailure) : .coverageUncertified
            return .infeasible([diagnostic(code,certificate.detail,interval:certificate.witnessTime.map { $0...$0 } ?? certificate.interval,
                                          provenance:input.constraints.map(\.provenance))])
        }
        if !faceRegions.isEmpty && (exactFraming || protected.count == authoredProtected.count) {
            let faceProof = CoverageSolver.certify(path:path,requireCoverage:false,protectedRegions:faceRegions)
            if faceProof.status != .certified {
                diagnostics.append(diagnostic(.protectionFailure,"Authored framing retained; inferred face containment is not certified: "+faceProof.detail,
                                              interval:faceProof.interval))
            }
        }
        var background: BackgroundDecision = placement == .fit ? .black : .none
        if case .background(let b) = selected["background"]?.value { background = b }
        if background == .sameSourceBlur && !input.authoredCompositionResolved {
            return .infeasible([diagnostic(.unresolvedAuthoredComposition,"Blur requires resolved author constraints")])
        }
        if background == .sameSourceBlur && placement == .fill {
            return .infeasible([diagnostic(.conflictingConstraints,"Blur cannot replace a fill composition")])
        }
        return .planned(.init(itemID:input.itemID,background:background,diagnostics:diagnostics,
                              cameraPath:path,coverage:certificate))
    }

    /// Read-only producer projection; never uses compact GMI or invents tracking identities.
    static func observations(card: MediaCard) -> [GeometryObservation] {
        var result: [GeometryObservation] = []
        for s in card.peopleAnalysis?.samples ?? [] {
            for f in s.faces where f.confidence.isFinite && f.confidence >= 0.8 {
                result.append(.init(kind:.face,box:.init(x:f.boundingBox.x,y:f.boundingBox.y,width:f.boundingBox.width,height:f.boundingBox.height),
                                    confidence:f.confidence,sampleIndex:s.sampleIndex,sourceTime:s.timeOffset,provenance:"Vision face"))
            }
        }
        for s in card.subjectAnalysis?.samples ?? [] {
            if let b = s.mainSubject?.boundingBox {
                result.append(.init(kind:.subject,box:.init(x:b.x,y:b.y,width:b.width,height:b.height),sampleIndex:s.sampleIndex,sourceTime:s.timeOffset,provenance:"Persisted mainSubject"))
            }
        }
        for s in card.compositionAnalysis?.samples ?? [] {
            for b in s.attention?.salientRegions ?? [] {
                result.append(.init(kind:.attention,box:.init(x:b.x,y:b.y,width:b.width,height:b.height),sampleIndex:s.sampleIndex,sourceTime:s.timeOffset,provenance:"Vision attention"))
            }
        }
        for s in card.objectAnalysis?.samples ?? [] {
            let labels = Set((card.inspector?.facts ?? []).filter {
                $0.state == .accepted && $0.conflicts.isEmpty && $0.sampleIndices.contains(s.sampleIndex) && ["object","subject","focus"].contains($0.domain)
            }.map { $0.value.lowercased() })
            let localLabels = Set(card.subjectAnalysis?.samples.first(where: { $0.sampleIndex == s.sampleIndex && $0.timeOffset == s.timeOffset })?.mainSubject?.labels.map { $0.lowercased() } ?? [])
            for d in s.detections where d.confidence >= 0.9 && labels.union(localLabels).contains(d.classLabel.lowercased()) {
                let b = d.boundingBox
                result.append(.init(kind:.object,box:.init(x:b.x,y:b.y,width:b.width,height:b.height),confidence:d.confidence,
                                    sampleIndex:s.sampleIndex,sourceTime:s.timeOffset,provenance:"D-FINE + accepted Inspector/subject label"))
            }
        }
        return result.filter { $0.box.geometryUnitBox }
    }

    private static func pixels(_ r: CGRect, in source: CGRect) -> CGRect {
        .init(x:source.minX+r.minX*source.width,y:source.minY+r.minY*source.height,width:r.width*source.width,height:r.height*source.height)
    }
    private static func valid(_ value: GeometryConstraint.Value) -> Bool {
        switch value {
        case .center(let p): p.geometryFinite && (0...1).contains(p.x) && (0...1).contains(p.y)
        case .crop(let r), .protectedRegion(let r): r.geometryUnitBox
        case .scale(let s): s.isFinite && s > 0 && s <= 8
        case .angle(let a): a.isFinite && abs(a) <= 100
        default: true
        }
    }

}
