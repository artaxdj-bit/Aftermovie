import Foundation

/// Production planner: frozen Gemma scene direction → exact montage decisions.
nonisolated enum MontageEngine {
    static let version = "3.0.0"
    /// The film of a parsed answer: its materials in their final order with the length of every shot.
    static func film(_ direction: MontageDirection, library: [String: MontageEvidence.Media], note: @escaping (String) -> Void = { _ in }) throws -> MontageDirection {
        let selected = FilmArcTiming.selecting(direction, windows: FilmArcTiming.windows(of: direction, library: library))
        selected.notes.forEach(note)
        var grouped = MontagePanelPolicy.gathering(selected.direction)
        let panels = MontagePanelPolicy.groups(grouped, library: library)
        if !panels.isEmpty { grouped.panels = panels }
        for group in panels {
            note("\(group.layout == MontagePanelPolicy.prints ? "Pile" : "Panels"): \(group.count) PHOTO from shot \(group.first + 1), \(group.layout)")
        }
        let timed = try FilmArcTiming.assigning(grouped, library: library) { note($0) }
        return timed.rules.framing.wideIsLong ? try MontageFramingPolicy.wideIsLong(timed, library: library) : timed
    }

    static func plan(direction: MontageDirection, evidence: MontageEvidence,
                     measure: ((String,Double) -> Void)? = nil,
                     observe: ((String, String, Double?, String?) -> Void)? = nil) throws -> MontagePlan {
        func timed<T>(_ stage:String, _ body:() throws -> T) rethrows -> T {
            let started = ProcessInfo.processInfo.systemUptime
            observe?(stage, "running", nil, nil)
            do {
                let result = try body()
                observe?(stage, "completed", ProcessInfo.processInfo.systemUptime-started, nil)
                measure?(stage,ProcessInfo.processInfo.systemUptime-started)
                return result
            } catch {
                observe?(stage, "failed", ProcessInfo.processInfo.systemUptime-started, error.localizedDescription)
                measure?(stage,ProcessInfo.processInfo.systemUptime-started)
                throw error
            }
        }
        var direction = direction
        let preLibrary = Dictionary(uniqueKeysWithValues: evidence.media.map { ($0.alias, $0) })
        // A parsed answer (no film timing yet) gets its whole-film shot lengths (FilmArcTiming): DROP and VIDEO with a too short
        // Event window leave, OPEN/CLOSE heroes take the edges, materials beyond N go (every scene keeps one; heroes stay; T
        // without DURATION fits all), PHOTO series take a VIDEO, a short-window VIDEO never stays at an edge. A direction that already carries film timing (a replanned or saved plan) is kept.
        if direction.filmTiming == nil, evidence.media.count == preLibrary.count {
            guard !direction.scenes.isEmpty, direction.scenes.allSatisfy({ $0.seconds == 0 }) else {
                throw MontageEngineError.invalid("A direction without film timing must leave every scene budget to FilmArcTiming")
            }
            var notes: [String] = []
            direction = try timed("Film shot lengths (CLASSIC arc)") { try film(direction, library: preLibrary) { notes.append($0) } }
            for stage in notes { observe?(stage, "running", nil, nil); observe?(stage, "completed", 0, nil) }
        }
        // The global DURATION is the requested T (FilmArcTiming may shorten it); the plan carries the actual scene sum.
        if let target = direction.targetSeconds, target.isFinite, target > 0 {
            let sceneSum = direction.scenes.reduce(0) { $0+$1.seconds }
            if sceneSum.isFinite, sceneSum > 0, abs(sceneSum-target) >= 1e-7 {
                direction.targetSeconds = sceneSum
                let stage = "Duration reconciliation: global DURATION \(target)s, scene budget sum \(sceneSum)s, using \(sceneSum)s"
                observe?(stage, "running", nil, nil); observe?(stage, "completed", 0, nil)
            }
        }
        try timed("Input validation") { try validateInput(direction, evidence) }
        let library = Dictionary(uniqueKeysWithValues: evidence.media.map { ($0.alias, $0) })
        let filmCues = MontagePresetPolicy.cues(direction:direction,library:library)
        let filmScenes = try FilmArcTiming.scenes(direction,library:library)
        var shots: [MontagePlan.Shot] = [], scenes: [MontagePlan.Scene] = []
        var cinematicInputs: [CinematicMontageEvidence.Selected] = []
        var clock = 0
        var previousRun: CinematicSceneDirector.MotionRun? = nil, previousMovement: String? = nil
        for (sceneIndex,scene) in direction.scenes.enumerated() {
            let sources = try scene.selections.map { selection in
                guard let source = library[selection.mediaID], source.kind == selection.kind else {
                    throw MontageEngineError.invalid("Missing or wrong source kind: \(selection.mediaID)")
                }
                if source.kind == "PHOTO", selection.eventID != nil { throw MontageEngineError.invalid("PHOTO cannot reference a VIDEO Event ID") }
                return source
            }
            let cues = filmCues[sceneIndex]
            let directed = try timed("Scene direction / joint rhythm and motion") {
                try CinematicSceneDirector.execution(scene:scene,media:sources,cues:cues,offset:clock,
                    occurrence:shots.count+1,boundaries:evidence.boundaries ?? [],ending:sceneIndex == direction.scenes.count-1,previousExit:shots.last?.flow?.exitVelocity,previousRun:previousRun,film:filmScenes[sceneIndex],
                    rules:direction.rules,previousMovement:previousMovement,panels:direction.panels)
            }
            previousRun = directed.exitRun; previousMovement = directed.exitMovement
            cinematicInputs += directed.inputs
            let trims = directed.trims, timing = directed.timing
            let sceneStart = clock
            for i in scene.selections.indices {
                let source = sources[i], trim = trims[i], frames = timing.frames[i]
                let samples = source.samples.filter { sample in
                    guard let trim else { return sample.pts == nil }
                    return sample.pts.map { $0 >= trim.sourceStart && $0 < trim.sourceEnd } == true
                }
                let camera = directed.cameras[i]
                let composition = MontageCompositionPolicy.finalComposition(directed.geometry[i].composition, camera: camera)
                let technique = MontageAccentPolicy.technique
                let color = timed("Color") { MontageColorPolicy.choose(global: direction.color, mood: scene.mood, samples: samples, previous: shots.last?.color, rules: direction.rules.color) }
                let transition = MontagePlan.Transition(technique:"cut",frames:0,curve:"linear",fromOccurrence:shots.last?.occurrence,rationale:"Awaiting boundary policy")
                var requirements = ["Evaluate authoritative affineEndpoints from oriented bottom-left source pixels to 1280x720 output pixels; interpolate all six affine components using common smoothstep. center keys are descriptors, scale is relative to full-source fit. Composition: \(composition.mode).",
                                    "Apply linear-sRGB grade with skin mask protection and highlight roll-off."]
                if let tone = color.splitTone {
                    requirements.append("Apply skin-excluded split toning: shadow hue \(tone.shadowHueDegrees)°, highlight hue \(tone.highlightHueDegrees)°, strength \(tone.strength), linear luminance pivot \(tone.luminancePivot); preserve source chroma at this bounded blend weight.")
                }
                if trim != nil { requirements.append("Sample original source PTS inside exact half-open Trim; honor explicit source/screen playback calibration without event substitution.") }
                shots.append(.init(occurrence: shots.count+1, sceneID: scene.id, selection: scene.selections[i], canonicalID: source.canonicalID,
                                   startFrame: clock, endFrame: clock+frames, trim: trim,
                                   playbackRate: trim.map { ($0.sourceEnd-$0.sourceStart)/(Double(frames)/30) } ?? 1,
                                   camera: camera, composition: composition, transition: transition, technique: technique, color: color,
                                   rendererRequirements: requirements,flow:directed.directions[i]))
                clock += frames
            }
            scenes.append(.init(direction: scene, startFrame: sceneStart, endFrame: clock, timing: timing.result, compatibilityDecisions: cues.map(\.rationale)))
        }
        if let reveal = direction.rules.reveal, let first = shots.first {
            let frames = first.endFrame - first.startFrame
            shots[0].reveal = .init(fadeFrames: min(reveal.fadeFrames, frames / 3), colourFrames: min(reveal.colourFrames, frames))
            shots[0].rendererRequirements.append("Bring the shot out of black in black and white over \(shots[0].reveal!.fadeFrames) frames and fill it with colour by frame \(shots[0].reveal!.colourFrames).")
        }
        if let last = shots.indices.last, shots[last].endFrame-shots[last].startFrame >= 45 {
            shots[last].fadeOutFrames = min(direction.music?.ending?.style == .hit ? MusicEnding.tailFrames : direction.rules.ending.fadeFrames,(shots[last].endFrame-shots[last].startFrame)/4)
            shots[last].rendererRequirements.append("Ease the complete output to black in the final \(shots[last].fadeOutFrames!) frames, without retiming or freezing source VIDEO.")
        }
        for i in shots.indices {
            shots[i].panels = try MontagePanelPolicy.panels(at: i, direction: direction, shots: shots, library: library)
            if let count = shots[i].panels?.count { shots[i].rendererRequirements.append("Show \(count) PHOTO panels over the blurred first PHOTO instead of the shot's composition.") }
        }
        let continues = MontageTransitionPolicy.continuing(library: library, rules: direction.rules)
        let filmJoints = FilmArcTiming.joints(shots, rules: direction.rules, continues: continues)
        for i in shots.indices {
            let scene = direction.scenes.first { $0.id == shots[i].sceneID }!
            shots[i].transition = timed("Transition") { MontageTransitionPolicy.choose(previous:i > 0 ? shots[i-1] : nil,current:shots[i],scene:scene,
                snapshot:evidence.snapshotID,evidence:evidence.boundaries ?? [],filmJoint:filmJoints[i],continues:i > 0 && direction.rules.joints.continuesVideo && continues(shots[i-1])) }
            let t = shots[i].transition
            if t.frames > 0 { shots[i].rendererRequirements.append("Execute \(t.technique) over [\(shots[i].startFrame),\(shots[i].startFrame+t.frames)) using \(t.outgoingFrames == nil ? "held outgoing terminal image" : "outgoing VIDEO that goes on playing") and incoming clock; no source displacement. Direction: \(String(describing:t.boundary?.direction)).") }
        }
        var result = MontagePlan(schemaVersion: 2, engineVersion: version, snapshotID: evidence.snapshotID, direction: direction,
                                 framesPerSecond: 30, durationFrames: clock, scenes: scenes, shots: shots,
                                 rendererRequirements: ["MontagePlan v2 executes through MontageTimelineCompiler and the authoritative Renderer CameraPath.",
                                    "Do not silently lower unsupported techniques. Report unsupported execution before export.",
                                    direction.music == nil ? "No audio planning or music analysis is requested."
                                        : "Music: the track from its sound start on frame 0, one constant gain, ended as the direction says; no source VIDEO audio."])
        if !cinematicInputs.isEmpty { result.cinematicInputs = cinematicInputs }
        try timed("MontagePlan Validator") { try validate(result, evidence: evidence) }
        return result
    }

    static func validateInput(_ direction: MontageDirection, _ evidence: MontageEvidence) throws {
        guard !direction.scenes.isEmpty, !evidence.snapshotID.isEmpty,
              Set(evidence.media.map(\.alias)).count == evidence.media.count,
              Set(direction.scenes.map(\.id)).count == direction.scenes.count,
              direction.color.warmth.isFinite, (-1...1).contains(direction.color.warmth),
              direction.color.saturation.isFinite, (0.85...1.12).contains(direction.color.saturation),
              direction.color.contrast.isFinite, (0.9...1.12).contains(direction.color.contrast) else {
            throw MontageEngineError.invalid("Invalid direction, duplicate aliases/scenes or out-of-range natural COLOR controls")
        }
        if let target = direction.targetSeconds {
            guard target.isFinite, target > 0, abs(direction.scenes.reduce(0, { $0+$1.seconds })-target) < 1e-7 else { throw MontageEngineError.invalid("Global DURATION disagrees with scene budgets") }
        }
        if let music = direction.music {
            func increasing(_ times: [Double], within limit: Double) -> Bool {
                times.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= limit } && zip(times, times.dropFirst()).allSatisfy { $0 < $1 }
            }
            guard music.trackKey != nil, let usable = music.usableSeconds, usable.isFinite, usable > 0,
                  music.sourceStart.isFinite, music.sourceStart >= 0, music.beatsPerMinute.map({ $0.isFinite && $0 > 0 }) ?? true,
                  increasing(music.beats, within: usable), increasing(music.bars, within: usable),
                  music.snapRevision.map({ $0 == FilmArcTiming.snapRevision }) ?? true,
                  music.layoutRevision.map({ $0 == TrackLayout.revision }) ?? true,
                  music.downbeatShift.map({ (0...3).contains($0.beats) }) ?? true,
                  (music.zones ?? []).allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end <= usable && $0.start < $0.end
                      && $0.loudness.isFinite && $0.drums.isFinite }),
                  increasing((music.zones ?? []).map(\.start), within: usable),
                  increasing(music.segments ?? [], within: usable), increasing(music.phrases ?? [], within: usable),
                  music.gain.map({ $0.isFinite && (0...1).contains($0) }) ?? true,
                  direction.scenes.reduce(0, { $0+$1.seconds }) <= usable else {
                throw MontageEngineError.invalid("Unresolved music track, invalid beat grid, track layout or gain, or film longer than the track")
            }
        }
        for hue in [direction.color.shadowHueDegrees, direction.color.highlightHueDegrees].compactMap({ $0 }) {
            guard hue.isFinite, (0..<360).contains(hue) else { throw MontageEngineError.invalid("Invalid COLOR palette hue") }
        }
        guard (direction.color.shadowHueDegrees == nil) == (direction.color.highlightHueDegrees == nil) else { throw MontageEngineError.invalid("Split-tone palette requires both shadow and highlight hues") }
        for scene in direction.scenes {
            guard !scene.id.isEmpty, scene.seconds.isFinite, scene.seconds > 0, scene.seconds <= 3600,
                  !scene.selections.isEmpty, scene.selections.count <= 128 else { throw MontageEngineError.invalid("Invalid scene budget/selections") }
        }
        guard direction.scenes.reduce(0, { $0+$1.seconds }) <= 3600 else { throw MontageEngineError.invalid("Montage exceeds 3600s") }
        for media in evidence.media {
            guard ["PHOTO", "VIDEO"].contains(media.kind), media.complexity.map({ $0.isFinite && (0...1).contains($0) }) ?? true else { throw MontageEngineError.invalid("Invalid media evidence") }
            for s in media.samples {
                guard [s.pts, s.quality, s.brightness, s.warmth, s.subjectMargin].compactMap({$0}).allSatisfy(\.isFinite),
                      s.subject.map({ $0.x.isFinite && $0.y.isFinite && (0...1).contains($0.x) && (0...1).contains($0.y) }) ?? true,
                      s.brightness.map({ (0...1).contains($0) }) ?? true,
                      s.quality.map({ (0...1).contains($0) }) ?? true else { throw MontageEngineError.invalid("Invalid saved measurement") }
            }
        }
    }

    /// Revalidate persisted source, clock and boundary contracts without executing Renderer.
    static func validate(_ plan: MontagePlan, evidence: MontageEvidence) throws {
        try validateInput(plan.direction, evidence)
        let expectedInputs = try plan.shots.compactMap { shot in
                try evidence.media.first { $0.canonicalID == shot.canonicalID }.flatMap {
                    try CinematicMontageEvidence.selected(media:$0,selection:shot.selection,occurrence:shot.occurrence,trim:shot.trim)
                }
            }
        if !expectedInputs.isEmpty || plan.cinematicInputs != nil {
            guard plan.cinematicInputs == expectedInputs else { throw MontageEngineError.invalid("CINEMATIC input data lost or rebound to another Event") }
        }
        guard plan.schemaVersion == 2, plan.engineVersion == version, plan.framesPerSecond == 30,
              plan.snapshotID == evidence.snapshotID,
              plan.shots.map(\.selection) == plan.direction.scenes.flatMap(\.selections),
              plan.scenes.map(\.direction) == plan.direction.scenes else { throw MontageEngineError.invalid("Plan changed director selection/order or snapshot contract") }
        let library = Dictionary(uniqueKeysWithValues: evidence.media.map { ($0.alias, $0) })
        guard (plan.direction.panels ?? []) == MontagePanelPolicy.groups(plan.direction, library: library) else {
            throw MontageEngineError.invalid("Panel groups differ from the panel policy")
        }
        let filmCues = MontagePresetPolicy.cues(direction:plan.direction,library:library)
        let filmScenes = try FilmArcTiming.scenes(plan.direction,library:library)
        var directedScenes: [String:CinematicSceneDirector.Execution] = [:]
        for (i,scene) in plan.scenes.enumerated() {
            let sources = scene.direction.selections.map { library[$0.mediaID]! }
            let occurrence = plan.shots.first { $0.sceneID == scene.direction.id }!.occurrence
            directedScenes[scene.direction.id] = try CinematicSceneDirector.execution(scene:scene.direction,media:sources,
                cues:filmCues[i],offset:scene.startFrame,
                occurrence:occurrence,boundaries:evidence.boundaries ?? [],ending:i == plan.scenes.count-1,
                previousExit:i > 0 ? directedScenes[plan.scenes[i-1].direction.id]?.directions.last?.exitVelocity:nil,
                previousRun:i > 0 ? directedScenes[plan.scenes[i-1].direction.id]?.exitRun:nil,film:filmScenes[i],
                rules:plan.direction.rules,previousMovement:i > 0 ? directedScenes[plan.scenes[i-1].direction.id]?.exitMovement:nil,panels:plan.direction.panels)
        }
        let continues = MontageTransitionPolicy.continuing(library: library, rules: plan.direction.rules)
        let filmJoints = FilmArcTiming.joints(plan.shots, rules: plan.direction.rules, continues: continues)
        var clock = 0
        for (index, shot) in plan.shots.enumerated() {
            guard shot.occurrence == index+1, shot.startFrame == clock, shot.endFrame > clock,
                  let media = library[shot.selection.mediaID], media.canonicalID == shot.canonicalID,
                  media.kind == shot.selection.kind, shot.playbackRate.isFinite, shot.playbackRate > 0,
                  shot.camera.keys.count == 2,
                  shot.camera.keys.first?.frame == 0, shot.camera.keys.last?.frame == shot.endFrame-shot.startFrame-1,
                  shot.camera.keys.allSatisfy({ $0.scale.isFinite && (0.1...8).contains($0.scale) && $0.center.x.isFinite && $0.center.y.isFinite && (0...1).contains($0.center.x) && (0...1).contains($0.center.y) }),
                  ["contain","subjectSafeFill","subjectSafePanel"].contains(shot.composition.mode),
                  shot.composition.maximumCropFraction.isFinite && (0...1).contains(shot.composition.maximumCropFraction),
                  shot.color.exposureEV.isFinite && abs(shot.color.exposureEV) <= 0.35,
                  shot.color.warmth.isFinite && abs(shot.color.warmth) <= plan.direction.rules.color.warmthLimit,
                  shot.color.saturation.isFinite && plan.direction.rules.color.saturationRange.contains(shot.color.saturation),
                  shot.color.contrast.isFinite && plan.direction.rules.color.contrastRange.contains(shot.color.contrast),
                  shot.color.skinProtection == 0.9, shot.color.highlightRollOff == 0.2, shot.color.workingSpace == "linear-sRGB",
                  shot.technique.intensity.isFinite && (0...1).contains(shot.technique.intensity),
                  shot.technique == MontageAccentPolicy.technique,
                  ["cut","crossDissolve"].contains(shot.transition.technique),
                  (shot.transition.technique == "cut") == (shot.transition.frames == 0),
                  shot.transition.frames >= 0, shot.transition.frames <= (shot.endFrame-shot.startFrame)/4,
                  shot.transition.fromOccurrence == (index == 0 ? nil : index),
                  !shot.rendererRequirements.isEmpty else { throw MontageEngineError.invalid("Invalid occurrence clock/decisions") }
            guard let scene = plan.direction.scenes.first(where: { $0.id == shot.sceneID }) else { throw MontageEngineError.invalid("Missing geometry scene") }
            guard shot.panels == (try MontagePanelPolicy.panels(at: index, direction: plan.direction, shots: plan.shots, library: library)) else {
                throw MontageEngineError.invalid("Persisted panels differ from the panel policy")
            }
            let expectedTransition = MontageTransitionPolicy.choose(previous:index > 0 ? plan.shots[index-1] : nil,current:shot,scene:scene,
                snapshot:evidence.snapshotID,evidence:evidence.boundaries ?? [],filmJoint:filmJoints[index],continues:index > 0 && plan.direction.rules.joints.continuesVideo && continues(plan.shots[index-1]))
            if let pair = shot.transition.boundary?.evidence, index > 0 {
                for (member, frames) in [(plan.shots[index-1],pair.outgoing),(shot,pair.incoming)] {
                    guard let source = library[member.selection.mediaID] else { throw MontageEngineError.invalid("Missing boundary source") }
                    for frame in frames {
                        if let trim = member.trim {
                            let target = trim.sourceStart + Double(frame.screenFrame)/Double(member.endFrame-member.startFrame)*(trim.sourceEnd-trim.sourceStart)
                            let expected = source.videoTrimEvidence?.frames.last { $0.pts >= trim.sourceStart && $0.pts < trim.sourceEnd && $0.pts <= target+1e-9 }
                            guard frame.sourcePTS == expected, expected != nil else { throw MontageEngineError.invalid("Boundary evidence does not use exact native PTS for occurrence clock") }
                        }
                    }
                }
            }
            guard shot.transition == expectedTransition else { throw MontageEngineError.invalid("Persisted boundary decision differs from measured evidence policy") }
            let localIndex = plan.shots.filter { $0.sceneID == scene.id }.firstIndex(where: { $0.occurrence == shot.occurrence })!
            let directed = directedScenes[scene.id]!
            guard shot.flow == directed.directions[localIndex], shot.trim == directed.trims[localIndex],
                  shot.endFrame-shot.startFrame == directed.timing.frames[localIndex] else {
                throw MontageEngineError.invalid("Persisted shot differs from whole-scene treatment")
            }
            let camera = directed.cameras[localIndex]
            guard shot.composition == MontageCompositionPolicy.finalComposition(directed.geometry[localIndex].composition,camera:camera), shot.camera == camera else { throw MontageEngineError.invalid("Persisted geometry differs from continuously certified policy") }
            if media.kind == "VIDEO" {
                guard let t = shot.trim, let a = media.events,
                      a.mediaID == media.canonicalID, a.schemaVersion == VideoEventAnalysis.version,
                      t.requestedEventID == shot.selection.eventID,
                      t.eventID == (shot.selection.eventID.map { media.eventBindings[$0] } ?? media.implicitEventID),
                      let event = a.events.first(where: { $0.id == t.eventID }),
                      t.sourceStart.isFinite, t.sourceEnd.isFinite, t.sourceStart >= 0, t.sourceEnd > t.sourceStart,
                      let audit = t.audit, audit.policyRevision == MontageVideoTrimPolicy.revision,
                      media.videoTrimEvidence?.frames.contains(audit.startFrame) == true,
                      media.videoTrimEvidence?.frames.contains(audit.endFrame) == true,
                      audit.startFrame.pts == t.sourceStart, audit.endFrame.pts == t.sourceEnd,
                      media.allowed.contains(where: { t.sourceStart >= $0.start && t.sourceEnd <= $0.end }),
                      !t.supportingPTS.isEmpty, t.supportingPTS.allSatisfy({ $0 >= t.sourceStart && $0 < t.sourceEnd && event.observedPTS.contains($0) }),
                      t.evidenceIndices.allSatisfy({ a.observations.indices.contains($0) && event.evidenceIndices.contains($0) }),
                      t.evidenceIndices.map({ a.observations[$0].pts }) == t.supportingPTS,
                      !a.events.filter({ $0.id != t.eventID }).flatMap(\.observedPTS).contains(where: { $0 >= t.sourceStart && $0 < t.sourceEnd }),
                      abs(shot.playbackRate * Double(shot.endFrame-shot.startFrame)/30 - (t.sourceEnd-t.sourceStart)) < 1e-7 else {
                    throw MontageEngineError.invalid("Trim violates selected event, technical bounds or source/screen mapping")
                }
                let semanticReplay = try MontageVideoTrimPolicy.choose(shot.selection, media: media, seconds: audit.requestedSeconds)
                // CINEMATIC_FLOW may choose only an already accepted equal-duration
                // candidate. Rebuild its full audit from the semantic policy, not the saved plan.
                let candidate = CinematicEvidencePolicy.candidates(media,trim:semanticReplay).first {
                    $0.sourceStart == t.sourceStart && $0.sourceEnd == t.sourceEnd
                }
                let replay = candidate.flatMap { CinematicEvidencePolicy.trim(semanticReplay,candidate:$0,media:media) } ?? semanticReplay
                guard replay == t, abs(shot.playbackRate-1) <= 0.02,
                      abs((t.sourceEnd-t.sourceStart)-Double(shot.endFrame-shot.startFrame)/30) <= 1.0/30 + 1e-7 else {
                    throw MontageEngineError.invalid("Persisted Trim differs from semantic policy or exceeds one-frame playback calibration: \(shot.selection.mediaID), rate=\(shot.playbackRate), screen=\(Double(shot.endFrame-shot.startFrame)/30), source=\(t.sourceEnd-t.sourceStart), replay=\(replay == t)")
                }
            } else if shot.trim != nil { throw MontageEngineError.invalid("PHOTO has a source Trim") }
            if let tone = shot.color.splitTone {
                guard tone.shadowHueDegrees == plan.direction.color.shadowHueDegrees,
                      tone.highlightHueDegrees == plan.direction.color.highlightHueDegrees,
                      tone.strength == 0.06, tone.luminancePivot == 0.5, tone.excludeSkin else { throw MontageEngineError.invalid("Invalid COLOR palette execution") }
            } else if plan.direction.color.shadowHueDegrees != nil { throw MontageEngineError.invalid("Missing COLOR palette execution") }
            if index > 0 {
                let previous = plan.shots[index-1]
                guard shot.transition.frames <= (previous.endFrame-previous.startFrame)/4,
                      abs(shot.color.warmth-previous.color.warmth) <= 0.035001,
                      abs(shot.color.exposureEV-previous.color.exposureEV) <= 0.150001 else { throw MontageEngineError.invalid("Invalid neighboring transition/color continuity") }
            } else if shot.transition.technique != "cut" { throw MontageEngineError.invalid("First shot must cut") }
            clock = shot.endFrame
        }
        guard plan.shots.dropLast().allSatisfy({ $0.fadeOutFrames == nil }), plan.shots.dropFirst().allSatisfy({ $0.reveal == nil }),
              (plan.shots.first?.reveal == nil) == (plan.direction.rules.reveal == nil) else {
            throw MontageEngineError.invalid("Only the final occurrence may fade out, only the first may come out of black")
        }
        var sceneClock = 0
        for scene in plan.scenes {
            let members = plan.shots.filter { $0.sceneID == scene.direction.id }
            guard scene.startFrame == sceneClock, members.first?.startFrame == scene.startFrame, members.last?.endFrame == scene.endFrame,
                  members.map(\.selection) == scene.direction.selections,
                  scene.endFrame-scene.startFrame == Int((scene.direction.seconds*30).rounded()), scene.timing.feasible else {
                throw MontageEngineError.invalid("Scene budget/order mismatch")
            }
            sceneClock = scene.endFrame
        }
        guard clock == plan.durationFrames, sceneClock == clock else { throw MontageEngineError.invalid("Plan duration mismatch") }
    }
}
