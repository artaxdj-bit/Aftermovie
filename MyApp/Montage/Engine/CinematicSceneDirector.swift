import Foundation
import CoreGraphics

/// A complete scene is the optimization unit. Selection/order and scene clock are inputs.
/// Rhythm groups, camera candidates and boundary intentions are solved before shots exist.
nonisolated enum CinematicSceneDirector {
    typealias Velocity = CinematicFlowPolicy.VisualMotion
    struct ShotDirection: Codable, Equatable, Sendable {
        let groupID: Int
        let phase: String
        let role: String
        let boundaryIntent: String
        let entryVelocity: Velocity?
        let exitVelocity: Velocity?
        let naturalVideoMeasured: Bool
        var evidenceDecision: EvidenceDecision? = nil
    }
    struct EvidenceDecision: Codable, Equatable, Sendable {
        let revision: String
        let readingComplexity: Double?
        let localActivity: Double?
        let activityAnchor: CinematicMontageEvidence.Candidate?
        let readingWeight: Double
        let cameraCost: Double
        let trimEdgeCost: Double
        let trimCompositionCost: Double?
        let entryStability: Double?
        let exitStability: Double?
        let routeCost: Double
        let rationale: String
    }
    struct Execution {
        let trims: [MontagePlan.Trim?]
        let timing: MontageTimingPolicy.Resolution
        let geometry: [MontageCompositionPolicy.Resolution]
        let cameras: [MontagePlan.Camera]
        let directions: [ShotDirection]
        let inputs: [CinematicMontageEvidence.Selected]
        /// Series of one motion class still open at the scene's last shot (nil: static/unmeasured).
        let exitRun: MotionRun?
        /// Movement of the last moving PHOTO so far (nil: none, or a static PHOTO after it).
        let exitMovement: String?
    }
    static func treatment(_ scene: MontageDirection.Scene, media: [MontageEvidence.Media], ending: Bool) -> [MontagePresetPolicy.Cue] {
        func has(_ text: String, _ words: [String]) -> Bool { words.contains { text.contains($0) } }
        let text = media.indices.map { i -> String in
            let m = media[i], selected = scene.selections[i]
            let id = selected.eventID.flatMap { m.eventBindings[$0] } ?? m.implicitEventID
            if let data = m.cinematicData {
                let samples = CinematicEvidencePolicy.samples(m,selection:selected)
                let facts = samples.flatMap(\.facts).compactMap { CinematicEvidencePolicy.value($0.observation) }
                let labels = samples.flatMap(\.regions).flatMap(\.labels)
                let event = m.kind == "VIDEO" ? data.windows.first { $0.eventID == id }?.eventDescription:nil
                return ([event ?? ""]+facts+labels).joined(separator:" ").lowercased()
            }
            // Compatibility for snapshots predating schema 1; no measured motion is inferred.
            let description = m.kind == "VIDEO" ? (m.events?.events.first { $0.id == id }?.description ?? "") :
                m.content.joined(separator:" ")+" "+(m.geometry?.sceneHints.joined(separator:" ") ?? "")
            return (description+" "+(m.shotScale ?? "")).lowercased()
        }
        let wide = text.map { has($0,["wide","aerial","landscape","panoram","architecture","пейзаж"]) }
        let detail = text.map { has($0,["close","detail","macro","крупн","детал"]) }
        let action = text.map { has($0,["jump","running","surf","diving","dance","riding","playing","paddl","kayak","swimming","waving","прыж","бег","танц"]) }
        let travel = text.map { has($0,["travelling","walking","walk ","walks","пешком","идёт"]) }
        func hasFaces(_ i: Int) -> Bool {
            if media[i].cinematicData != nil {
                return CinematicEvidencePolicy.samples(media[i],selection:scene.selections[i]).flatMap(\.regions).contains { $0.box.kind == "face" }
            }
            return media[i].geometry?.regions.contains { $0.kind == "face" } ?? false
        }
        let scores = media.indices.map { i -> Double in
            func scale(_ index: Int) -> String? {
                guard media[index].cinematicData != nil else { return media[index].shotScale }
                return CinematicEvidencePolicy.samples(media[index],selection:scene.selections[index]).flatMap(\.facts)
                    .first { $0.domain == "shotScale" && CinematicEvidencePolicy.value($0.observation) != nil }
                    .flatMap { CinematicEvidencePolicy.value($0.observation) }
            }
            let scaleChange = i > 0 && scale(i) != nil && scale(i-1) != nil && scale(i) != scale(i-1) ? 0.4 : 0
            let visibleHumanAction = action[i] && hasFaces(i)
            return (action[i] ? 3:travel[i] ? 1.2:0)+(visibleHumanAction ? 1:0)+(detail[i] ? 2:0)+scaleChange
        }
        // A supported focal moment defines development → accent → release/pause.
        // A wholly atmospheric scene develops towards its closing image instead.
        let focal = scores.indices.filter { scores[$0] >= 1 }.max { scores[$0] == scores[$1] ? $0 > $1 : scores[$0] < scores[$1] }
        return media.indices.map { i in
            var cue = MontagePresetPolicy.Cue()
            let last = i == media.count-1
            let calm = has(scene.mood.lowercased(),["calm","dreamy","peace","спокой"])
            let stillPause = calm && i > 0 && media[i].kind == "PHOTO" &&
                media[i-1].kind == "VIDEO" && !action[i] && !travel[i] && !hasFaces(i)
            cue.role = detail[i] || action[i] ? "accent" : wide[i] ? "establishing" : "supporting"
            cue.phase = last && ending ? "closing" : focal == i ? "accent" :
                focal.map { i == $0+1 } == true || stillPause ? "pause" : last ? "closing":"development"
            cue.groupID = focal.map { i < $0 ? 0 : i == $0 ? 1:2 } ?? 0
            cue.reading = cue.phase == "accent" ? 0.66 : cue.phase == "pause" ? 1.25 : cue.phase == "closing" ? 1.38 : wide[i] ? 1.12:0.92
            // Establish, develop, resolve; the existing solver also applies RHYTHM
            // and native VIDEO capacity without adding or reordering material.
            if media.count > 1 {
                if i == 0 { cue.reading *= 1.4 }
                else if last { cue.reading *= 1.25 }
            }
            if ending && last { cue.reading *= 1.12 }
            cue.continuous = true
            cue.settle = last && ending
            let samples = CinematicEvidencePolicy.samples(media[i],selection:scene.selections[i])
            if media[i].kind == "PHOTO", let complexity = CinematicEvidencePolicy.reading(samples) {
                cue.reading *= 0.8+complexity*0.8
            }
            cue.reading = min(2,max(0.5,cue.reading))
            cue.rationale = "Schema 1 reading=\(CinematicEvidencePolicy.reading(samples).map(String.init(describing:)) ?? "unknown"); Scene direction: group=\(cue.groupID), phase=\(cue.phase), contentRole=\(cue.role), reading=\(cue.reading). Fixed Gemma order; accent=\(focal.map(String.init) ?? "none"); camera chosen jointly after exact timing."
            return cue
        }
    }
    static func velocity(camera: MontagePlan.Camera, composition: MontagePlan.Composition, frames: Int, entry: Bool) -> Velocity {
        guard frames > 1 else { return .init(x:0,y:0,radial:0) }
        let path = MontageAccentPolicy.path(camera:camera,composition:composition,sourceID:UUID(uuidString:"00000000-0000-0000-0000-000000000000")!,frames:frames)
        let n = Double(frames-1), a = entry ? 0:n-1, b = entry ? 1:n
        guard let p = try? path.evaluate(at:a/30).sourceToOutput, let q = try? path.evaluate(at:b/30).sourceToOutput else { return .init(x:0,y:0,radial:0) }
        let center = CGPoint(x:path.source.size.width/2,y:path.source.size.height/2)
        let x = center.applying(p), y = center.applying(q)
        return .init(x:(y.x-x.x)*30/1280,y:(y.y-x.y)*30/720,radial:log(hypot(q.a,q.b)/hypot(p.a,p.b))*30)
    }
    struct Candidate {
        let camera: MontagePlan.Camera
        let composition: MontagePlan.Composition
        let preference: Double
        var trim: MontagePlan.Trim? = nil
        var measured: CinematicMontageEvidence.Candidate? = nil
        var cameraCost: Double = 0
        var trimCost: Double = 0
        let entry: Velocity?
        let exit: Velocity?
        /// Whole-shot motion class (motionClass); nil when the motion is not measured.
        var motion: String? = nil
    }
    /// Consecutive shots of one moving class; static and unmeasured shots end a series.
    struct MotionRun: Equatable, Sendable { let motion: String; let length: Int }
    /// Below this whole-shot mean rate (frame fraction or ln-scale per second) a shot is static.
    static let motionRunStaticSpeed = 0.004
    static let staticMotion = "static"
    /// Longest admissible series of one motion class; longer is used only without any alternative.
    static let motionRunLimit = 3
    /// Series cost grows from the 2nd shot: repeatWeight × growth^(length−2).
    static let motionRunRepeatWeight = 0.05
    /// A 3-shot series leaves the next scene no continuation, so its cost rises steeply.
    static let motionRunRepeatGrowth = 30.0
    /// Cost of a series longer than motionRunLimit when no admissible route remains.
    static let motionRunOverflowWeight = 6.0
    /// Breaking a series with a static PHOTO maximizes the speed jump at the next joint.
    static let motionRunStaticBreakWeight = 1.2
    /// Moving break of a series: cost per unit of relative speed jump ||vB|−|vA|| / max(|vA|,|vB|).
    static let motionRunBreakSpeedWeight = 6.0
    /// Moving break of a series whose joint angle exceeds 90° (perpendicular or zoom is preferred).
    static let motionRunBreakAngleWeight = 1.0
    /// Mean rate between the first and last frame of the rendered camera path.
    static func meanVelocity(camera: MontagePlan.Camera, composition: MontagePlan.Composition, frames: Int) -> Velocity? {
        guard frames > 1 else { return nil }
        let path = MontageAccentPolicy.path(camera:camera,composition:composition,sourceID:UUID(uuidString:"00000000-0000-0000-0000-000000000000")!,frames:frames)
        let seconds = Double(frames-1)/30
        guard let p = try? path.evaluate(at:0).sourceToOutput, let q = try? path.evaluate(at:seconds).sourceToOutput else { return nil }
        let center = CGPoint(x:path.source.size.width/2,y:path.source.size.height/2)
        let a = center.applying(p), b = center.applying(q)
        return .init(x:(b.x-a.x)/1280/seconds,y:(b.y-a.y)/720/seconds,radial:log(hypot(q.a,q.b)/hypot(p.a,p.b))/seconds)
    }
    /// Dominant component of the image motion: pushIn/pullOut, left/right, up/down, or static.
    static func motionClass(_ v: Velocity?) -> String? {
        guard let v else { return nil }
        if v.speed < motionRunStaticSpeed { return staticMotion }
        let ax = abs(v.x), ay = abs(v.y), ar = abs(v.radial)
        if ar >= ax && ar >= ay { return v.radial > 0 ? "pushIn":"pullOut" }
        if ax >= ay { return v.x < 0 ? "left":"right" }
        return v.y > 0 ? "up":"down"
    }
    static func extend(_ run: MotionRun?, with motion: String?) -> MotionRun? {
        guard let motion, motion != staticMotion else { return nil }
        return .init(motion:motion,length:run?.motion == motion ? run!.length+1:1)
    }
    struct Route {
        let choices: [Int]
        let cost: Double
        var run: MotionRun? = nil
        /// Shot indices where the series exceeded motionRunLimit (no admissible alternative).
        var overflows: [Int] = []
    }
    static func discontinuity(_ a: Velocity?, _ b: Velocity?) -> Double {
        guard let a, let b else { return 0.25 }
        let agreement = CinematicFlowPolicy.motionAgreement(a,b)
        if max(a.speed,b.speed) < 0.004 { return 0.1 }
        return (1-agreement.agreement)*1.2+(agreement.reversal ? 1.8:0)
    }
    /// `film`: the scene's exact timing and arc-length VIDEO Trims (FilmArcTiming.scenes); previousExit / previousRun
    /// continue the previous scene's last exit velocity and open motion series.
    static func execution(scene: MontageDirection.Scene, media: [MontageEvidence.Media],
                          cues: [MontagePresetPolicy.Cue], offset: Int, occurrence: Int,
                          boundaries: [MontageBoundaryEvidence], ending: Bool, previousExit: Velocity? = nil, previousRun: MotionRun? = nil,
                          film: FilmArcTiming.Scene, rules: MontageTemplate = .cinema, previousMovement: String? = nil,
                          panels: [MontageDirection.PanelGroup]? = nil) throws -> Execution {
        let anchorTrims = film.trims
        var cues = cues
        let activities = media.indices.map { i in anchorTrims[i].flatMap { CinematicEvidencePolicy.activity(media[i],trim:$0) } }
        for i in media.indices {
            if let activity = activities[i] {
                // Image activity is a pacing cue, never a semantic action claim.
                cues[i].reading = min(2,max(0.5,cues[i].reading*max(0.82,min(1.15,1.15-activity*2))))
                cues[i].rationale += " Measured Event-local edge activity=\(activity); phrase readingWeight=\(cues[i].reading)."
            }
        }
        var trims = film.trims
        let timing = film.timing
        let localSamples = media.indices.map { CinematicEvidencePolicy.samples(media[$0],selection:scene.selections[$0]) }
        let geometry = try media.indices.map { i in
            try MontageCompositionPolicy.choose(media:CinematicEvidencePolicy.geometryMedia(media[i],samples:localSamples[i]),trim:trims[i],frames:timing.frames[i],scene:scene,framing:rules.framing)
        }
        // Cameras in film order: a PHOTO never repeats the movement of the PHOTO before it.
        var movement = previousMovement
        let authored = try media.indices.map { i in
            let camera = try CinematicFlowPolicy.camera(media:media[i],frames:timing.frames[i],resolution:geometry[i],cue:cues[i],
                motion:MontagePanelPolicy.place(occurrence+i-1,in:panels) == nil ? rules.motion : nil,previous:movement,index:occurrence+i-1)
            if media[i].kind == "PHOTO" { movement = camera.movement == "locked" ? nil : camera.movement }
            return camera
        }
        func candidateRows(_ cues: [MontagePresetPolicy.Cue]) throws -> [[Candidate]] {
            var candidates: [[Candidate]] = []
            for i in media.indices {
                let m = media[i], frames = timing.frames[i], g = geometry[i]
                // One camera per shot, scored by its measured composition.
                let camera = authored[i]
                let composition = MontageCompositionPolicy.finalComposition(g.composition,camera:camera)
                let measuredCost = CinematicEvidencePolicy.cameraCost(camera,samples:localSamples[i],composition:composition)
                var row = [Candidate(camera:camera,composition:composition,preference:measuredCost,cameraCost:measuredCost,
                    entry:m.kind == "VIDEO" ? nil:velocity(camera:camera,composition:composition,frames:frames,entry:true),
                    exit:m.kind == "VIDEO" ? nil:velocity(camera:camera,composition:composition,frames:frames,entry:false))]
                if let trim = trims[i] {
                    let measured = CinematicEvidencePolicy.candidates(m,trim:trim)
                    let base = row[0]
                    row = measured.compactMap { candidate -> Candidate? in
                        guard let selectedTrim = CinematicEvidencePolicy.trim(trim,candidate:candidate,media:m) else { return nil }
                        let edgeCost = CinematicEvidencePolicy.edgeCost(candidate.entry)+CinematicEvidencePolicy.edgeCost(candidate.exit) +
                            (CinematicEvidencePolicy.trimCompositionCost(candidate,media:m) ?? 0.2)
                        return .init(camera:base.camera,composition:base.composition,preference:base.preference+edgeCost,
                            trim:selectedTrim,measured:candidate,cameraCost:base.cameraCost,trimCost:edgeCost,
                            entry:CinematicEvidencePolicy.outputMotion(candidate.entry,composition:base.composition,camera:base.camera),
                            exit:CinematicEvidencePolicy.outputMotion(candidate.exit,composition:base.composition,camera:base.camera))
                    }
                    if row.isEmpty { row = [.init(camera:base.camera,composition:base.composition,preference:base.preference+2.6,
                        trim:trim,trimCost:2.6,entry:base.entry,exit:base.exit)] }
                }
                for k in row.indices {
                    if m.kind == "PHOTO" {
                        row[k].motion = motionClass(meanVelocity(camera:row[k].camera,composition:row[k].composition,frames:frames))
                    } else {
                        let measured = [row[k].entry,row[k].exit].compactMap { $0 }
                        let n = Double(measured.count)
                        row[k].motion = measured.isEmpty ? nil : motionClass(.init(x:measured.map(\.x).reduce(0,+)/n,
                            y:measured.map(\.y).reduce(0,+)/n,radial:measured.map(\.radial).reduce(0,+)/n))
                    }
                }
                candidates.append(row)
            }
            return candidates
        }
        func search(_ cues: [MontagePresetPolicy.Cue], _ candidates: [[Candidate]]) -> Route {
            // Bounded deterministic beam search considers entire ordered sequences, not
            // alternating presets or greedily committing a Trim on each Media ID.
            var routes = [Route(choices:[],cost:0,run:previousRun)]
            for i in media.indices {
                var next: [Route] = []
                for route in routes { for j in candidates[i].indices {
                    let current = candidates[i][j]
                    var cost = route.cost+current.preference
                    if i == 0, previousExit != nil { cost += discontinuity(previousExit,current.entry)*1.5 }
                    if i > 0 {
                        let previous = candidates[i-1][route.choices[i-1]]
                        let pause = cues[i].phase == "pause" || cues[i].phase == "accent"
                        cost += discontinuity(previous.exit,current.entry)*(pause ? 0.35:1.5)
                    }
                    // Series of one motion class: growing cost from the 2nd shot; longer than the
                    // limit only when no admissible route exists (routes rank by overflow count first).
                    let run = extend(route.run,with:current.motion)
                    var overflows = route.overflows
                    if let run, run.length > 1 { cost += motionRunRepeatWeight*pow(motionRunRepeatGrowth,Double(run.length-2)) }
                    if let run, run.length > motionRunLimit { cost += motionRunOverflowWeight; overflows.append(i) }
                    if media[i].kind == "PHOTO", current.motion == staticMotion, (route.run?.length ?? 0) > 1 { cost += motionRunStaticBreakWeight }
                    if let open = route.run, open.length > 1, let motion = current.motion, motion != staticMotion, motion != open.motion,
                       let a = i > 0 ? candidates[i-1][route.choices[i-1]].exit : previousExit, let b = current.entry, max(a.speed,b.speed) > 0 {
                        cost += motionRunBreakSpeedWeight*abs(b.speed-a.speed)/max(a.speed,b.speed)
                        if a.x*b.x+a.y*b.y+a.radial*b.radial < 0 { cost += motionRunBreakAngleWeight }
                    }
                    next.append(.init(choices:route.choices+[j],cost:cost,run:run,overflows:overflows))
                } }
                routes = Array(next.sorted {
                    $0.overflows.count != $1.overflows.count ? $0.overflows.count < $1.overflows.count :
                    $0.cost == $1.cost ? $0.choices.lexicographicallyPrecedes($1.choices):$0.cost < $1.cost
                }.prefix(32))
            }
            return routes[0]
        }
        let candidates = try candidateRows(cues)
        let best = search(cues,candidates)
        let selected = best.choices
        for i in media.indices where media[i].kind == "VIDEO" { trims[i] = candidates[i][selected[i]].trim }
        let inputs = try media.indices.compactMap { i in
            try CinematicMontageEvidence.selected(media:media[i],selection:scene.selections[i],occurrence:occurrence+i,trim:trims[i])
        }
        let cameras = media.indices.map { candidates[$0][selected[$0]].camera }
        var directions: [ShotDirection] = []
        for i in media.indices {
            let candidate = candidates[i][selected[i]]
            let entry = media[i].kind == "VIDEO" ? candidate.entry:velocity(camera:cameras[i],composition:candidate.composition,frames:timing.frames[i],entry:true)
            let exit = media[i].kind == "VIDEO" ? candidate.exit:velocity(camera:cameras[i],composition:candidate.composition,frames:timing.frames[i],entry:false)
            let previous = directions.last?.exitVelocity ?? (i == 0 ? previousExit:nil)
            let agreement = CinematicFlowPolicy.motionAgreement(previous,entry)
            let intent = cues[i].phase == "accent" ? "accentCut" :
                agreement.agreement > 0.65 && min(previous?.speed ?? 0,entry?.speed ?? 0) > 0.004 ? "carryCut" :
                i == 0 ? "sceneCut" : cues[i].phase == "pause" || cues[i].phase == "closing" ? "pauseDissolve":"articulationCut"
            directions.append(.init(groupID:cues[i].groupID,phase:cues[i].phase,role:cues[i].role,boundaryIntent:intent,
                entryVelocity:entry,exitVelocity:exit,naturalVideoMeasured:media[i].kind == "VIDEO" && (entry != nil || exit != nil),
                evidenceDecision:.init(revision:CinematicEvidencePolicy.revision,readingComplexity:media[i].kind == "PHOTO" ? CinematicEvidencePolicy.reading(localSamples[i]):nil,
                    localActivity:activities[i],activityAnchor:anchorTrims[i].flatMap { trim in CinematicEvidencePolicy.candidates(media[i],trim:trim).first { $0.selected } },readingWeight:cues[i].reading,cameraCost:candidate.cameraCost,trimEdgeCost:candidate.trimCost,trimCompositionCost:candidate.measured.flatMap { CinematicEvidencePolicy.trimCompositionCost($0,media:media[i]) },
                    entryStability:candidate.measured.flatMap { CinematicEvidencePolicy.value($0.entry.stability) },
                    exitStability:candidate.measured.flatMap { CinematicEvidencePolicy.value($0.exit.stability) },routeCost:best.cost,
                    rationale:cues[i].rationale+" Unknown measurements retain nil; camera endpoint ROI composition, zoom budget and stable legal Trim edges scored jointly with adjacent velocities."+(best.overflows.contains(i)
                        ? " Motion series of '\(candidate.motion ?? "?")' exceeds \(motionRunLimit) shots: no admissible candidate route; minimal-cost route kept." : ""))))
        }
        return .init(trims:trims,timing:timing,geometry:geometry,cameras:cameras,directions:directions,inputs:inputs,exitRun:best.run,exitMovement:movement)
    }
}
