import Foundation
import CoreGraphics

/// Lossless execution contract: engine decisions are persisted with the timeline.
nonisolated enum MontageTimelineCompiler {
    static func compile(_ montage: MontagePlan, brief: String, musicEnabled: Bool, look: LookControls = .init()) throws -> TimelinePlan {
        var intent = EditIntent(prompt: brief, targetDuration: .init(numerator: Int64(montage.durationFrames), denominator: 30))
        intent.montagePlan = montage
        intent.directorPlanText = montage.direction.originalText
        intent.musicEnabled = musicEnabled
        intent.effectiveLook = look
        let items = try montage.shots.map { shot -> TimelineItem in
            try MontageShotExecution.validate(shot)
            let range = shot.trim.map { trim -> SourceRange in
                // Retain native rational endpoints, without 30 Hz quantization.
                let a = trim.audit!.startFrame, b = trim.audit!.endFrame
                return .init(start: .init(numerator: a.value, denominator: Int64(a.timescale)),
                             end: .init(numerator: b.value, denominator: Int64(b.timescale)))
            }
            var item = TimelineItem(source: .init(mediaID: shot.canonicalID, kind: shot.selection.kind == "VIDEO" ? .video : .image),
                timelineRange: .init(start: Int64(shot.startFrame), end: Int64(shot.endFrame)), sourceRange: range,
                transition: transition(shot))
            item.montageShot = shot
            return item
        }
        let timeline = TimelinePlan(schemaVersion: 3, request: .init(schemaVersion: MontageRequest.currentSchemaVersion, intent: intent,
            timebase: .init(framesPerSecondNumerator: 30, framesPerSecondDenominator: 1)), durationFrames: Int64(montage.durationFrames), items: items)
        guard timeline.validate().isValid else { throw MontageEngineError.invalid("MontagePlan → TimelinePlan contract failed") }
        return timeline
    }

    static func transition(_ shot: MontagePlan.Shot) -> TransitionDecision {
        shot.transition.frames == 0 ? .cut : .inShot(frames:Int64(shot.transition.frames),effect:.dissolve)
    }

    static func matches(_ timeline: TimelinePlan) -> Bool {
        // Only plans of the current engine open: plans of earlier engines (scene budgets, templates, photo motion) are not read.
        guard let plan = timeline.request.intent.montagePlan, timeline.schemaVersion == 3,
              plan.engineVersion == MontageEngine.version,
              plan.schemaVersion == 2, plan.framesPerSecond == 30,
              plan.durationFrames == timeline.durationFrames, plan.shots.count == timeline.items.count,
              plan.shots.map(\.selection) == plan.direction.scenes.flatMap(\.selections) else { return false }
        guard plan.scenes.map(\.direction) == plan.direction.scenes,
              plan.shots.map(\.occurrence) == Array(1...max(1,plan.shots.count)) else { return false }
        guard plan.shots.dropLast().allSatisfy({ $0.fadeOutFrames == nil }) else { return false }
        var sceneClock = 0
        for scene in plan.scenes {
            let members = plan.shots.filter { $0.sceneID == scene.direction.id }
            guard scene.direction.seconds.isFinite, scene.direction.seconds > 0, scene.direction.seconds <= 3600, scene.startFrame == sceneClock, members.first?.startFrame == scene.startFrame,
                  members.last?.endFrame == scene.endFrame, members.map(\.selection) == scene.direction.selections,
                  scene.endFrame-scene.startFrame == Int((scene.direction.seconds*30).rounded()), scene.timing.feasible else { return false }
            sceneClock = scene.endFrame
        }
        guard sceneClock == plan.durationFrames else { return false }
        for (index,pair) in zip(plan.shots, timeline.items).enumerated() {
            let (shot,item) = pair
            guard (try? MontageShotExecution.validate(shot)) != nil, shot.transition.fromOccurrence == (index == 0 ? nil:index), item.montageShot == shot,
                  item.source.mediaID == shot.canonicalID, item.source.kind == (shot.selection.kind == "VIDEO" ? .video : .image),
                  item.timelineRange == FrameRange(start: Int64(shot.startFrame), end: Int64(shot.endFrame)),
                  item.transition == transition(shot) else { return false }
            if let trim = shot.trim, let audit = trim.audit {
                guard item.sourceRange == SourceRange(start: .init(numerator: audit.startFrame.value, denominator: Int64(audit.startFrame.timescale)),
                    end: .init(numerator: audit.endFrame.value, denominator: Int64(audit.endFrame.timescale))) else { return false }
            } else if item.sourceRange != nil { return false }
        }
        return true
    }
}

nonisolated enum MontageShotExecution {
    static func cameraPath(_ shot:MontagePlan.Shot) -> CameraPath {
        MontageAccentPolicy.path(camera:shot.camera,composition:shot.composition,sourceID:shot.canonicalID,frames:shot.endFrame-shot.startFrame,scale:shot.technique.accent?.scale,kind:shot.selection.kind == "VIDEO" ? .video : .image)
    }
    static func validate(_ shot: MontagePlan.Shot) throws {
        try MontagePanelPolicy.validate(shot)
        guard shot.endFrame > shot.startFrame, shot.startFrame >= 0,
              shot.camera.keys.count == 2, shot.camera.keys.first?.frame == 0,
              shot.camera.keys.last?.frame == shot.endFrame-shot.startFrame-1, ["smoothstep", "smoothstep-affine", "hermite-affine"].contains(shot.camera.curve),
              shot.camera.affineEndpoints.count == 2,
              shot.camera.affineEndpoints.allSatisfy({ $0.count == 6 && $0.allSatisfy(\.isFinite) && $0[0]*$0[3]-$0[1]*$0[2] > 0 }),
              shot.composition.outputWidth == 1280, shot.composition.outputHeight == 720,
              shot.composition.sourceWidth.map({ $0 > 0 }) == true, shot.composition.sourceHeight.map({ $0 > 0 }) == true,
              shot.playbackRate.isFinite, shot.playbackRate > 0 else { throw MontageEngineError.invalid("Unsupported CameraPath/composition at occurrence \(shot.occurrence)") }
        // Every shot: a static camera or one eased PHOTO move, no motion clock or window, uninterrupted observation, no
        // layers, cut or dissolve joint.
        let moving = shot.camera.movement != "locked"
        guard shot.camera.curve == "smoothstep-affine",
              moving ? shot.selection.kind == "PHOTO" && MontageMotionPolicy.movements.contains(shot.camera.movement)
                : shot.camera.affineEndpoints[0] == shot.camera.affineEndpoints[1],
              shot.camera.velocityTiming == nil, shot.camera.motionWindow == nil,
              shot.technique == MontageAccentPolicy.technique,
              shot.transition.outgoingFrames ?? shot.transition.frames == shot.transition.frames,
              ["cut", "crossDissolve"].contains(shot.transition.technique) else {
            throw MontageEngineError.invalid("CINEMATIC_FLOW execution contract violated")
        }
        if let fade = shot.fadeOutFrames {
            guard fade >= 8, fade <= 60, fade <= (shot.endFrame-shot.startFrame)/4 else {
                throw MontageEngineError.invalid("Invalid terminal cinematic fade")
            }
        }
        if let reveal = shot.reveal {
            guard shot.startFrame == 0, reveal.fadeFrames > 0, reveal.colourFrames >= reveal.fadeFrames, reveal.colourFrames <= shot.endFrame-shot.startFrame,
                  shot.panels == nil else { throw MontageEngineError.invalid("Invalid opening out of black") }
        }
        if let snap = shot.snap {
            let frames = shot.endFrame-shot.startFrame
            guard shot.panels == nil, snap.flashFrame >= 0, snap.flashFrame < frames, (0...2).contains(snap.light), (0.5...1).contains(snap.scale), (0...20).contains(snap.border),
                  shot.selection.kind == "VIDEO" ? snap.heldFrame.map({ $0 >= snap.flashFrame && $0 < frames }) == true : snap.heldFrame == nil && snap.flashFrame == 0 else {
                throw MontageEngineError.invalid("Invalid snap")
            }
        }
        if let flow = shot.flow {
            guard (0...2).contains(flow.groupID),
                  ["development","accent","pause","closing"].contains(flow.phase),
                  ["establishing","supporting","accent"].contains(flow.role),
                  ["sceneCut","accentCut","carryCut","pauseDissolve","articulationCut"].contains(flow.boundaryIntent),
                  [flow.entryVelocity,flow.exitVelocity].compactMap({ $0 }).allSatisfy({ [$0.x,$0.y,$0.radial].allSatisfy(\.isFinite) }) else {
                throw MontageEngineError.invalid("Invalid persisted scene direction")
            }
            if shot.selection.kind == "PHOTO" {
                let entry = CinematicSceneDirector.velocity(camera:shot.camera,composition:shot.composition,frames:shot.endFrame-shot.startFrame,entry:true)
                let exit = CinematicSceneDirector.velocity(camera:shot.camera,composition:shot.composition,frames:shot.endFrame-shot.startFrame,entry:false)
                guard flow.entryVelocity == entry, flow.exitVelocity == exit else { throw MontageEngineError.invalid("Persisted velocity differs from rendered camera") }
            }
        }
        guard ["subjectSafeFill","contain","subjectSafePanel"].contains(shot.composition.mode),
              shot.composition.background.map({ ["none","sameSourceBlur","sameSourceBlurDimmed","cinematicMatte"].contains($0) }) ?? true,
              shot.composition.background != "none" || shot.composition.mode == "subjectSafeFill" else {
            throw MontageEngineError.invalid("Invalid Smart Fill decision")
        }
        guard shot.composition.mode != "subjectSafePanel" ||
              (shot.selection.kind == "PHOTO" &&
               !shot.composition.protectedRegions.isEmpty && shot.composition.maximumCropFraction <= 0.25 &&
               ["sameSourceBlur", "cinematicMatte"].contains(shot.composition.background)) else {
            throw MontageEngineError.invalid("Portrait panel requires protected PHOTO composition")
        }
        let proof = CoverageSolver.certify(path:cameraPath(shot),requireCoverage:shot.composition.mode == "subjectSafeFill",
            protectedRegions:moving ? MontageMotionPolicy.protected(shot.composition) : MontageAccentPolicy.regions(shot.composition))
        guard proof.status == .certified || proof.status == .notRequired else {
            throw MontageEngineError.invalid("Smart Fill/camera protection failed: " + proof.detail)
        }
        guard shot.transition.frames >= 0, shot.transition.frames <= (shot.endFrame-shot.startFrame)/4,
              (shot.transition.technique == "cut") == (shot.transition.frames == 0),
              ["linear","smoothstep"].contains(shot.transition.curve) else { throw MontageEngineError.invalid("Invalid transition window at occurrence \(shot.occurrence)") }
        guard shot.color.workingSpace == "linear-sRGB",
              [shot.color.exposureEV,shot.color.warmth,shot.color.saturation,shot.color.contrast].allSatisfy(\.isFinite),
              abs(shot.color.exposureEV) <= 0.35, abs(shot.color.warmth) <= 0.6,
              (0.7...1.3).contains(shot.color.saturation), (0.8...1.3).contains(shot.color.contrast), shot.color.skinProtection == 0.9, shot.color.highlightRollOff == 0.2 else {
            throw MontageEngineError.invalid("Unsupported Color Policy at occurrence \(shot.occurrence)")
        }
        if let tone = shot.color.splitTone {
            guard tone.shadowHueDegrees.isFinite, tone.highlightHueDegrees.isFinite,
                  (0..<360).contains(tone.shadowHueDegrees), (0..<360).contains(tone.highlightHueDegrees),
                  tone.strength == 0.06, tone.luminancePivot == 0.5, tone.excludeSkin else { throw MontageEngineError.invalid("Unsupported split-tone contract") }
        }
        if let trim = shot.trim {
            guard let audit = trim.audit, audit.startFrame.timescale > 0, audit.endFrame.timescale > 0,
                  audit.startFrame.pts == trim.sourceStart, audit.endFrame.pts == trim.sourceEnd else {
                throw MontageEngineError.invalid("Missing native Trim audit at occurrence \(shot.occurrence)")
            }
        }
    }
}

nonisolated enum MontageTransitionExecution {
    /// Incoming in-shot window. The outgoing image is its held terminal frame, or, with
    /// `Transition.outgoingFrames` (soft joint), the outgoing VIDEO continuing after its Trim.
    static func progress(_ shot:MontagePlan.Shot,frame:Int64) -> Double? {
        let local = frame-Int64(shot.startFrame)
        guard shot.transition.technique == "crossDissolve", local >= 0, local < shot.transition.frames else { return nil }
        let u = Double(local+1)/Double(shot.transition.frames)
        return shot.transition.curve == "smoothstep" ? u*u*(3-2*u):u
    }
}
