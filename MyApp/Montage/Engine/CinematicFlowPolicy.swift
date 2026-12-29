import Foundation
import CoreGraphics

/// Camera and joint execution of the scene director; never called by Gemma.
nonisolated enum CinematicFlowPolicy {
    /// Camera of every shot: a static frame (Majestic Hold) at the certified composition baseline; a PHOTO moves by the
    /// template's `motion` (`previous`: the movement of the PHOTO before it, `index`: the shot's place in the film).
    static func camera(media: MontageEvidence.Media, frames: Int, resolution: MontageCompositionPolicy.Resolution,
                       cue: MontagePresetPolicy.Cue, motion: MontageTemplate.Motion? = nil, previous: String? = nil, index: Int = 0) throws -> MontagePlan.Camera {
        guard let base = resolution.path else { throw MontageEngineError.invalid("CINEMATIC_FLOW needs source dimensions") }
        if let motion, media.kind == "PHOTO" {
            return try MontageMotionPolicy.camera(resolution: resolution, frames: frames, rule: motion, previous: previous, index: index, interest: CinematicEvidencePolicy.interest(media), rationale: cue.rationale)
        }
        return try MajesticHoldPolicy.camera(base:base,composition:resolution.composition,
            protected:resolution.protected,frames:frames,rationale:cue.rationale)
    }

    /// PHOTO's main ROI is certified with its CameraPath. Fresh faces remain hard
    /// protection; attention and secondary detections must not reintroduce crop vetoes.
    static func boundaryGeometrySafe(_ pair: MontageBoundaryEvidence, outgoing: MontagePlan.Shot, incoming: MontagePlan.Shot) -> Bool {
        func frames(_ values: [MontageBoundaryEvidence.Frame], photo: Bool) -> [MontageBoundaryEvidence.Frame] {
            guard photo else { return values }
            return values.map { f in var copy = f; copy.sourceRegions = f.sourceRegions?.filter { $0.kind == "face" }; return copy }
        }
        let filtered = MontageBoundaryEvidence(revision:pair.revision,dependency:pair.dependency,fromOccurrence:pair.fromOccurrence,toOccurrence:pair.toOccurrence,
            outgoing:frames(pair.outgoing,photo:outgoing.selection.kind == "PHOTO"),incoming:frames(pair.incoming,photo:incoming.selection.kind == "PHOTO"),
            outgoingMotion:pair.outgoingMotion,incomingMotion:pair.incomingMotion,featureDistance:pair.featureDistance,limitations:pair.limitations,
            analysisContext:pair.analysisContext,cinematicData:pair.cinematicData)
        return MontageCompatibilityPolicy.geometrySafe(filtered,a:outgoing,b:incoming)
    }

    static func transition(previous a: MontagePlan.Shot, current b: MontagePlan.Shot,
                           scene: MontageDirection.Scene, snapshot: String,
                           evidence: [MontageBoundaryEvidence], filmJoint: Int) -> MontagePlan.Transition {
        let pair = evidence.first { MontageBoundaryPolicy.valid($0,a:a,b:b,snapshot:snapshot) }
        let assessment = MontageCompatibilityPolicy.assess(pair,outgoingColor:a.color,incomingColor:b.color)
        let safe = pair.map { boundaryGeometrySafe($0,outgoing:a,incoming:b) } == true
        let outgoing = a.selection.kind == "VIDEO" ? a.flow?.exitVelocity : visualMotion(a,measured:nil,entry:false)
        let incoming = b.selection.kind == "VIDEO" ? b.flow?.entryVelocity : visualMotion(b,measured:nil,entry:true)
        let data = pair?.cinematicData.flatMap { $0.schemaVersion == 1 && $0.dependency == pair?.dependency ? $0:nil }
        let alignment = data.flatMap { CinematicEvidencePolicy.value($0.compositionAlignment) }
        let reliability = data.flatMap { CinematicEvidencePolicy.value($0.motionReliability) }
        let tilt = data.flatMap { CinematicEvidencePolicy.value($0.horizonTiltConflict) }
        let horizonConflict = tilt == true
        func reliable(_ shot: MontagePlan.Shot, _ measured: MontageBoundaryEvidence.Motion?, _ velocity: VisualMotion?) -> Bool {
            guard let velocity, [velocity.x,velocity.y,velocity.radial].allSatisfy(\.isFinite) else { return false }
            if shot.selection.kind == "PHOTO" { return true }
            guard let measured, measured.confidence.isFinite, measured.residual.isFinite,
                  measured.confidence >= 0.6, measured.residual >= 0, measured.residual < 0.12 else { return false }
            return measured.confidence*max(0,1-measured.residual/0.12) >= 0.55
        }
        let registrationSafe = reliable(a,pair?.outgoingMotion,outgoing) && reliable(b,pair?.incomingMotion,incoming)
        let agreement = motionAgreement(outgoing,incoming)
        let speed = max(outgoing?.speed ?? 0,incoming?.speed ?? 0)
        let samePhrase = a.sceneID == b.sceneID
        let faceA = pair?.outgoing.last?.regions.filter { $0.kind == "face" } ?? []
        let faceB = pair?.incoming.first?.regions.filter { $0.kind == "face" } ?? []
        let faceSafe = faceA.isEmpty && faceB.isEmpty || !faceA.isEmpty && !faceB.isEmpty && (alignment ?? 0) > 0.85
        // Duration is a response to speed: quiet compositions receive a longer bridge;
        // larger displacement gets a shorter one. A held terminal outgoing image is still
        // the Renderer contract; this does not claim continuous source motion across a cut.
        let window = min(speed > 0.035 ? 10:18,(a.endFrame-a.startFrame)/4,(b.endFrame-b.startFrame)/4)
        func activity(_ frames: [MontageBoundaryEvidence.Frame]) -> Double {
            guard frames.count >= 2 else { return .infinity }
            return zip(frames,frames.dropFirst()).map { a,b in
                zip(a.spatialRGB,b.spatialRGB).map { abs($0-$1) }.reduce(0,+)/96
            }.max() ?? .infinity
        }
        let quietAppearance = pair.map { activity($0.outgoing) < 0.015 && activity($0.incoming) < 0.015 } ?? false
        // A held outgoing PHOTO is safe only when both actual boundary motions
        // and the measured appearances are quiet. Unknown motion cannot dissolve.
        let held = b.flow?.boundaryIntent == "pauseDissolve" && a.selection.kind == "PHOTO" &&
            a.transition.frames == 0 && samePhrase && safe && window >= 9 && faceSafe && !horizonConflict && registrationSafe &&
            agreement.known && !agreement.reversal && speed < 0.006 && quietAppearance && assessment.continuity > 0.65
        let dissolve = held
        let motionMatch = registrationSafe && agreement.known && agreement.agreement > 0.75 &&
            min(outgoing?.speed ?? 0,incoming?.speed ?? 0) > 0.006
        let compositionMatch = alignment.map { $0 > 0.85 } == true && assessment.continuity > 0.7 && agreement.known && speed < 0.006
        let matched = safe && !horizonConflict && registrationSafe && (motionMatch || compositionMatch)
        let candidates: [MontageBoundaryDecision.Candidate] = [
            .init(family:.hardCut,allowed:true,score:0.68+assessment.contrast*0.3+agreement.agreement*0.25+(agreement.reversal ? 0.25:0),
                reasons:["Articulation for contrast, reversed/unknown motion, faces, short shots or a new phrase"]),
            .init(family:.dissolve,allowed:dissolve,score:dissolve ? 0.94+assessment.continuity*0.12+agreement.agreement*0.06:0,
                reasons:["Known authored PHOTO / registered VIDEO speed=\(speed), agreement=\(agreement.agreement), reversal=\(agreement.reversal)","Schema1 alignment=\(String(describing:alignment)), registrationReliability=\(String(describing:reliability)), tiltConflict=\(String(describing:tilt)); Continuity=\(assessment.continuity), contrast=\(assessment.contrast), faceSafe=\(faceSafe), horizonConflict=\(horizonConflict), quietAppearance=\(quietAppearance)"]),
            .init(family:.match,allowed:matched,score:matched ? 1.18+agreement.agreement*0.1:0,
                reasons:["Schema1 alignment=\(String(describing:alignment)), reliability=\(String(describing:reliability)), horizonConflict=\(horizonConflict); confirmed motion/speed or quiet composition alignment"])]
        // Whole-film timing (FilmArcTiming.joints): the joint is a cut (0) or a dissolve of that many frames over the held
        // outgoing image; the measured candidates stay in the decision.
        let winner = candidates.first { $0.family == (filmJoint > 0 ? .dissolve : .hardCut) }!
        let frames = winner.family == .dissolve ? filmJoint : 0
        let decision = MontageBoundaryDecision(revision:MontageBoundaryPolicy.revision,evidence:pair,
            continuity:assessment.continuity,expressiveContrast:assessment.contrast,compositionAlignment:assessment.alignment,
            motionAgreement:agreement.agreement,candidates:candidates,selected:winner.family,direction:nil,
            windowStartFrame:b.startFrame,windowEndFrame:b.startFrame+frames,geometrySafe:safe,timingSafe:true,
            checks:["CINEMATIC_FLOW measured/composed appearance and direction/speed gate",
                "No source handles, Trim change or displacement; outgoing terminal image held during incoming bridge"],
            kernel:winner.family != .dissolve ? "instant cut" : "out=(1-smoothstep(t))*heldOutgoing+smoothstep(t)*incoming",
            parameters:["schema1":1,"registrationKnown":reliability == nil ? 0:1,"durationFrames":Double(frames),"outgoingHoldFrame":Double(a.endFrame-a.startFrame-1),"incomingStartFrame":0])
        return MontagePlan.Transition(technique:winner.family == .dissolve ? "crossDissolve":"cut",
            frames:frames,curve:frames == 0 ? "linear":"smoothstep",fromOccurrence:a.occurrence,
            rationale:candidates.map { "\($0.family.rawValue): allowed=\($0.allowed), \($0.reasons.joined(separator:"; "))" }.joined(separator:" | "),boundary:decision)
    }

    struct VisualMotion: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
        let radial: Double
        var speed: Double { sqrt(x*x+y*y+radial*radial) }
    }
    /// PHOTO uses the actual entry/exit affine velocity, including easing and rest.
    /// VIDEO uses only reliable measured boundary registration, never captions or guessed motion.
    static func visualMotion(_ shot: MontagePlan.Shot, measured: MontageBoundaryEvidence.Motion?, entry: Bool = false) -> VisualMotion? {
        if shot.selection.kind == "VIDEO" {
            guard let measured, measured.confidence >= 0.6, measured.residual < 0.12, measured.radial.map(\.isFinite) ?? true,
                  [measured.dx,measured.dy,measured.confidence,measured.residual].allSatisfy(\.isFinite) else { return nil }
            return .init(x:measured.dx,y:measured.dy,radial:measured.radial ?? 0)
        }
        return CinematicSceneDirector.velocity(camera:shot.camera,composition:shot.composition,
            frames:shot.endFrame-shot.startFrame,entry:entry)
    }

    static func motionAgreement(_ a: VisualMotion?, _ b: VisualMotion?) -> (agreement: Double, reversal: Bool, known: Bool) {
        guard let a, let b else { return (0,false,false) }
        let u = a.speed, v = b.speed
        if max(u,v) < 0.006 { return (1,false,true) }
        if min(u,v) < 0.002 { return (0,false,true) }
        let cosine = (a.x*b.x+a.y*b.y+a.radial*b.radial)/(u*v)
        return (max(0,cosine)*min(u,v)/max(u,v),cosine < -0.35,true)
    }

}

/// Static camera primitive of every shot: the composition baseline at both endpoints.
nonisolated enum MajesticHoldPolicy {
    static func camera(base: CameraPath, composition: MontagePlan.Composition, protected: [CGRect],
                       frames: Int, rationale: String) throws -> MontagePlan.Camera {
        var path = base
        path.affineEndpoints = [MontageCompositionPolicy.affine(base.baseline), MontageCompositionPolicy.affine(base.baseline)]
        path.motionWindow = nil
        let proof = CoverageSolver.certify(path:path,requireCoverage:composition.mode == "subjectSafeFill",protectedRegions:protected)
        guard proof.status == .certified || proof.status == .notRequired else {
            throw MontageEngineError.invalid("Majestic Hold safety: " + proof.detail)
        }
        return try descriptor(path:path,frames:frames,movement:"locked",proof:proof,
            rationale:"Majestic Hold: stable composition, natural VIDEO motion. " + rationale)
    }

    static func descriptor(path: CameraPath, frames: Int, movement: String,
                           proof: CoverageCertificate, rationale: String) throws -> MontagePlan.Camera {
        let fit = min(1280/path.source.size.width,720/path.source.size.height)
        let transforms = try [path.interval.lowerBound,path.interval.upperBound].map { try path.evaluate(at:$0).sourceToOutput }
        let keys = transforms.enumerated().map { i, transform in
            let center = CGPoint(x:640,y:360).applying(transform.inverted())
            return MontagePlan.Camera.Key(frame:i == 0 ? 0:frames-1,
                center:.init(x:center.x/path.source.size.width,y:center.y/path.source.size.height),scale:hypot(transform.a,transform.b)/fit)
        }
        return .init(movement:movement,curve:path.velocityTiming == nil ? "smoothstep-affine":"hermite-affine",keys:keys,rationale:rationale,
            affineEndpoints:transforms.map(MontageCompositionPolicy.affine),
            safety:.init(status:proof.status.rawValue,checkedIntervals:proof.checkedIntervals,pathSignature:proof.pathSignature,detail:proof.detail),
            motionWindow:path.motionWindow,velocityTiming:path.velocityTiming)
    }
}
