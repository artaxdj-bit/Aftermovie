import Foundation
import CoreGraphics

/// Consumers of schema 1. Missing observations never acquire numeric stand-ins.
nonisolated enum CinematicEvidencePolicy {
    static let revision = "cinematic-schema1-phrase-1"
    static func value<T>(_ m: CinematicMontageEvidence.Measurement<T>) -> T? {
        m.state == .measured ? m.value : nil
    }
    static func samples(_ m: MontageEvidence.Media, selection: MontageDirection.Selection) -> [CinematicMontageEvidence.Sample] {
        let id = selection.eventID.flatMap { m.eventBindings[$0] } ?? m.implicitEventID
        guard let data = m.cinematicData, data.schemaVersion == 1, data.sourceID == m.canonicalID else { return [] }
        return data.windows.first { $0.eventID == (m.kind == "VIDEO" ? id:nil) }?.samples ?? []
    }
    /// What the eye goes to in a PHOTO without a main subject, normalized: its people, else its saved attention.
    static func interest(_ media: MontageEvidence.Media) -> CGRect? {
        guard media.kind == "PHOTO" else { return nil }
        let all = samples(media, selection: .init(mediaID: media.alias, kind: media.kind))
        let people = all.flatMap(\.regions).filter { $0.role == "protectedPerson" }.map(\.box)
        let boxes = people.isEmpty ? all.compactMap { value($0.attention) }.flatMap { $0 } : people
        let hull = boxes.reduce(CGRect.null) { $0.union($1.rect) }
        return hull.isNull ? nil : hull
    }
    static func reading(_ samples: [CinematicMontageEvidence.Sample]) -> Double? {
        let values = samples.compactMap { value($0.reading)?.complexity }.filter { $0.isFinite && (0...1).contains($0) }
        return values.isEmpty ? nil:values.reduce(0,+)/Double(values.count)
    }
    static func motion(_ edge: CinematicMontageEvidence.EdgeMotion) -> CinematicFlowPolicy.VisualMotion? {
        guard let v = value(edge.velocity), let s = value(edge.stability), s.isFinite, s > 0.55,
              let confidence = edge.velocity.confidence, confidence >= 0.6,
              let residual = edge.residual, residual.isFinite, residual < 0.025,
              [v.x,v.y,v.radial].allSatisfy(\.isFinite) else { return nil }
        return v
    }
    static func outputMotion(_ edge: CinematicMontageEvidence.EdgeMotion, composition: MontagePlan.Composition,
                             camera: MontagePlan.Camera) -> CinematicFlowPolicy.VisualMotion? {
        guard let v = motion(edge), let w = composition.sourceWidth, let h = composition.sourceHeight,
              let t = camera.affineEndpoints.first, t.count == 6 else { return nil }
        // Source-normalized translation -> output-normalized translation. VIDEO has a fixed affine.
        return .init(x:(t[0]*v.x*Double(w)+t[2]*v.y*Double(h))/1280,
                     y:(t[1]*v.x*Double(w)+t[3]*v.y*Double(h))/720,radial:v.radial)
    }
    static func candidates(_ m: MontageEvidence.Media, trim: MontagePlan.Trim) -> [CinematicMontageEvidence.Candidate] {
        (m.cinematicData?.candidates ?? []).filter {
            $0.eventID == trim.eventID && abs($0.forTrimStart-trim.sourceStart) < 1e-8 && abs($0.forTrimEnd-trim.sourceEnd) < 1e-8
        }
    }
    static func edgeCost(_ edge: CinematicMontageEvidence.EdgeMotion) -> Double {
        let stabilityCost = value(edge.stability).flatMap { $0.isFinite && (0...1).contains($0) ? (1-$0)*0.8:nil }
        // Unknown carries uncertainty cost, never the cheap cost of a quiet edge.
        // Measured stability is independently useful even when velocity is rejected.
        return (motion(edge) == nil ? 0.9:0)+(stabilityCost ?? 0.4)
    }
    static func activity(_ m: MontageEvidence.Media, trim: MontagePlan.Trim) -> Double? {
        // Deliberately the fixed pre-activity Trim: no timing/measurement feedback loop.
        guard let c = candidates(m,trim:trim).first(where: { $0.selected }) else { return nil }
        let measured = [c.entry,c.exit].compactMap(motion)
        return measured.isEmpty ? nil:measured.map(\.speed).reduce(0,+)/Double(measured.count)
    }
    static func geometryMedia(_ media: MontageEvidence.Media, samples: [CinematicMontageEvidence.Sample]) -> MontageEvidence.Media {
        guard media.kind == "PHOTO", let g = media.geometry else { return media }
        let main = samples.flatMap(\.regions).filter { $0.role == "main" }
        let boxes = samples.flatMap(\.regions).filter { $0.role == "main" || $0.box.kind == "face" }.map { r in
            MontageEvidence.Region(kind:r.box.kind == "person" ? "subject":r.box.kind,
                x:r.box.x,y:r.box.y,width:r.box.width,height:r.box.height,confidence:r.box.confidence,
                sampleIndex:r.box.sampleIndex,sourceTime:nil,provenance:r.box.provenance)
        }
        var result = media
        // Faces are mandatory even when absent from the schema samples. Legacy main
        // subjects remain protected; attention/secondary detections are scored below.
        let legacy = g.regions.filter { $0.kind == "face" || (main.isEmpty && $0.kind == "subject") }
        result.geometry = .init(width:g.width,height:g.height,regions:uniqueRegions(legacy+boxes),sceneHints:g.sceneHints)
        return result
    }
    static func uniqueRegions(_ regions: [MontageEvidence.Region]) -> [MontageEvidence.Region] {
        regions.reduce(into:[]) { result, r in
            if !result.contains(where: { p in
                p.kind == r.kind && p.sourceTime == r.sourceTime &&
                abs(p.x-r.x) < 1e-6 && abs(p.y-r.y) < 1e-6 &&
                abs(p.width-r.width) < 1e-6 && abs(p.height-r.height) < 1e-6
            }) { result.append(r) }
        }
    }
    static func cameraCost(_ camera: MontagePlan.Camera, samples: [CinematicMontageEvidence.Sample],
                           composition: MontagePlan.Composition) -> Double {
        guard let w = composition.sourceWidth, let h = composition.sourceHeight,
              camera.affineEndpoints.count == 2 else { return 0 }
        let roi = samples.flatMap(\.regions).filter { $0.role == "main" || $0.role == "protectedFace" }
        let attention = samples.compactMap { value($0.attention) }.flatMap { $0 }
        let secondary = samples.flatMap(\.regions).filter { $0.role == "detectedObject" || $0.role == "protectedPerson" }.map(\.box)
        let soft = uniqueRegions(attention+secondary)
        let boxes = uniqueRegions(roi.map(\.box))
        guard !boxes.isEmpty || !soft.isEmpty else { return 0 }
        let hull = (boxes.isEmpty ? soft:boxes).reduce(CGRect.null) { $0.union($1.rect) }
        let sourcePoint = CGPoint(x:hull.midX*Double(w),y:hull.midY*Double(h))
        let centers = camera.affineEndpoints.map { a in
            sourcePoint.applying(.init(a:a[0],b:a[1],c:a[2],d:a[3],tx:a[4],ty:a[5]))
        }
        func fit(_ p: CGPoint) -> Double {
            // Subject at center or either third; output-space endpoint composition.
            [1.0/3,0.5,2.0/3].map { hypot(p.x/1280-$0,p.y/720-0.5) }.min()!
        }
        let viewport = CGRect(x:0,y:0,width:1280,height:720)
        let softCropCost = camera.affineEndpoints.map { a in
            let transform = CGAffineTransform(a:a[0],b:a[1],c:a[2],d:a[3],tx:a[4],ty:a[5])
            return soft.map { r -> Double in
                let box = CGRect(x:r.x*Double(w),y:r.y*Double(h),width:r.width*Double(w),height:r.height*Double(h)).applying(transform)
                let visible = box.intersection(viewport)
                return 1-(visible.isNull ? 0:visible.width*visible.height)/max(1e-9,box.width*box.height)
            }.reduce(0,+)/Double(max(1,soft.count))
        }.reduce(0,+)*0.25
        return softCropCost+fit(centers[0])*0.35+fit(centers[1])*1.1
    }
    static func trimCompositionCost(_ candidate: CinematicMontageEvidence.Candidate, media: MontageEvidence.Media) -> Double? {
        guard let window = media.cinematicData?.windows.first(where: { $0.eventID == candidate.eventID }) else { return nil }
        var costs: [Double] = []
        for edge in [candidate.entry,candidate.exit] {
            guard let first = edge.sampledPTS.first?.pts, let last = edge.sampledPTS.last?.pts else { continue }
            let samples = window.samples.filter { sample in
                sample.context.pts.map { $0 >= first && $0 <= last && $0 >= candidate.sourceStart && $0 < candidate.sourceEnd } == true
            }.sorted { $0.context.pts! < $1.context.pts! }
            for sample in samples {
                if let visibility = value(sample.visibility) {
                    costs.append(visibility == "severe" ? 0.8:visibility == "partial" ? 0.3:0)
                }
            }
            let hulls = samples.compactMap { sample -> CGRect? in
                let regions = sample.regions.filter { $0.role != "attention" }
                return regions.isEmpty ? nil:regions.reduce(CGRect.null) { $0.union($1.box.rect) }
            }
            // Sampled ROI occupancy change, never tracked-object velocity or continuous visibility.
            for (a,b) in zip(hulls,hulls.dropFirst()) {
                let displacement = hypot(a.midX-b.midX,a.midY-b.midY)
                let areaChange = abs(log(max(1e-8,a.width*a.height)/max(1e-8,b.width*b.height)))
                costs.append(min(1,displacement*2+areaChange*0.15))
            }
        }
        return costs.isEmpty ? nil:costs.reduce(0,+)/Double(costs.count)
    }
    static func trim(_ original: MontagePlan.Trim, candidate: CinematicMontageEvidence.Candidate,
                     media: MontageEvidence.Media) -> MontagePlan.Trim? {
        guard let audit = original.audit, candidate.eventID == original.eventID,
              abs((candidate.sourceEnd-candidate.sourceStart)-(original.sourceEnd-original.sourceStart)) < 1e-8,
              audit.candidates.contains(where: { $0.accepted && $0.sourceStart == candidate.sourceStart && $0.sourceEnd == candidate.sourceEnd }),
              let clock = media.videoTrimEvidence,
              let start = clock.frames.first(where: { $0.pts == candidate.sourceStart }),
              let end = clock.frames.first(where: { $0.pts == candidate.sourceEnd }) else { return nil }
        // Recompute semantic continuity statistics for this exact accepted window;
        // metrics from the original winner must not be copied onto another Trim.
        var constrained = media
        constrained.allowed = [.init(start:candidate.sourceStart,end:candidate.sourceEnd)]
        guard let verified = try? MontageVideoTrimPolicy.choose(
            .init(mediaID:media.alias,kind:"VIDEO",eventID:original.requestedEventID),
            media:constrained,seconds:audit.requestedSeconds),
            verified.sourceStart == candidate.sourceStart, verified.sourceEnd == candidate.sourceEnd,
            let semanticAudit = verified.audit else { return nil }
        let indices = audit.event.evidenceIndices.filter { let t = audit.originalObservations[$0].pts; return t >= candidate.sourceStart && t < candidate.sourceEnd }
        guard !indices.isEmpty else { return nil }
        let reason = "Schema 1 phrase route; entryStability=\(value(candidate.entry.stability).map(String.init(describing:)) ?? "unknown"), exitStability=\(value(candidate.exit.stability).map(String.init(describing:)) ?? "unknown"); only equal-duration accepted candidates in the selected Event."
        return .init(eventID:original.eventID,requestedEventID:original.requestedEventID,sourceStart:candidate.sourceStart,sourceEnd:candidate.sourceEnd,
            supportingPTS:indices.map { audit.originalObservations[$0].pts },evidenceIndices:indices,uncertainty:original.uncertainty,
            audit:.init(requestedSeconds:audit.requestedSeconds,policyRevision:audit.policyRevision,event:audit.event,
                originalObservations:audit.originalObservations,supplementalObservations:audit.supplementalObservations,transitions:audit.transitions,
                unassignedObservationIndices:audit.unassignedObservationIndices,candidates:audit.candidates.map { c in
                    .init(sourceStart:c.sourceStart,sourceEnd:c.sourceEnd,score:c.score,accepted:c.accepted,
                        selected:c.sourceStart == candidate.sourceStart && c.sourceEnd == candidate.sourceEnd,
                        reasons:c.reasons.filter { !$0.hasPrefix("Lower deterministic editorial score") })
                },continuity:semanticAudit.continuity,maximumSemanticGap:semanticAudit.maximumSemanticGap,rationale:semanticAudit.rationale+[reason],startFrame:start,endFrame:end))
    }
}
