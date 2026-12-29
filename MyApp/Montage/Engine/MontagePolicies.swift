import Foundation

nonisolated enum MontageEngineError: Error, LocalizedError {
    case invalid(String)
    /// The saved analysis is missing, behind the sources or of another version: Media Analysis has to run first.
    case analysisNeeded(String)
    var errorDescription: String? { switch self { case .invalid(let detail), .analysisNeeded(let detail): detail } }
}

/// Boundary assessment shared by film joints (`assess`, `geometrySafe`: MontageBoundaryPolicy.swift).
nonisolated enum MontageCompatibilityPolicy {}

/// Content-led shot cues of the scene director; no material selection.
nonisolated enum MontagePresetPolicy {
    struct Cue: Equatable {
        var reading = 1.0
        var settle = false
        var phase = "development"
        var role = "supporting"
        var groupID = 0
        var continuous = false
        var rationale = ""
    }
    /// Cues of every scene from the complete immutable direction; the same cues are replayed by validation.
    static func cues(direction: MontageDirection, library: [String: MontageEvidence.Media]) -> [[Cue]] {
        direction.scenes.indices.map { index in
            let scene = direction.scenes[index]
            return CinematicSceneDirector.treatment(scene, media: scene.selections.compactMap { library[$0.mediaID] },
                ending: index == direction.scenes.count-1)
        }
    }
}

nonisolated enum MontageTimingPolicy {
    struct Resolution { let frames: [Int]; let result: TimingSolver.Result }
    /// Shortest confirmed VIDEO Event window that stays in a film (FilmArcTiming.usable; no one-frame flash or freeze).
    static let minimumVideoEventSeconds = 0.5

    /// 30 Hz frames a VIDEO Trim window can take on screen: floor, plus one frame when the
    /// source/screen calibration stays within one frame and 2%.
    static func videoScreenFrames(_ trim: MontagePlan.Trim) -> ClosedRange<Int> {
        let native = trim.sourceEnd-trim.sourceStart
        let low = max(1, Int(floor(native*30 + 1e-8)))
        let screen = Double(low+1)/30
        return low...(abs(native-screen) <= 1.0/30+1e-7 && abs(native/screen-1) <= 0.02 ? low+1 : low)
    }
}

/// `MontageTemplate.Framing.wideIsLong`: places of the PHOTO inside their chapters after the shot lengths are known. A length
/// does not depend on which PHOTO takes it, so the timing stays; heroes, VIDEO and chapters keep their places.
nonisolated enum MontageFramingPolicy {
    /// How wide a PHOTO shows its place: 1 for a measured wide or aerial view, 0.5 without people, less the taller its people are.
    static func width(_ media: MontageEvidence.Media) -> Double {
        let samples = CinematicEvidencePolicy.samples(media, selection: .init(mediaID: media.alias, kind: media.kind))
        let facts = samples.flatMap(\.facts).filter { ["shotScale", "viewpoint"].contains($0.domain) }.compactMap { CinematicEvidencePolicy.value($0.observation) }
        let tallest = samples.flatMap(\.regions).filter { $0.role == "protectedPerson" }.map(\.box.height).max() ?? 0
        return tallest < 0.5 && facts.contains { ["wide", "aerial"].contains($0) } ? 1 : 0.5 * (1 - tallest)
    }
    static func wideIsLong(_ direction: MontageDirection, library: [String: MontageEvidence.Media]) throws -> MontageDirection {
        let timings = try FilmArcTiming.scenes(direction, library: library)
        var result = direction
        for (s, scene) in direction.scenes.enumerated() {
            var list = scene.selections
            let frames = timings[s].timing.frames
            var free = list.indices.filter { list[$0].kind == "PHOTO" && FilmArcTiming.role(list[$0], heroes: direction.heroes) == nil && library[list[$0].mediaID] != nil }
                .sorted { frames[$0] == frames[$1] ? $0 < $1 : frames[$0] > frames[$1] }
            // Places a frame or two apart are equal and keep their order: the music analysis does not repeat to the frame.
            var rank = 0, ranks: [Int: Int] = [:]
            for (k, place) in free.enumerated() { if k > 0, frames[free[k - 1]] - frames[place] > 2 { rank += 1 }; ranks[place] = rank }
            free.sort { (ranks[$0]!, $0) < (ranks[$1]!, $1) }
            for (k, place) in free.enumerated() {
                // Only a clearly wider PHOTO from a clearly shorter place.
                let wider = free[(k + 1)...].filter { frames[$0] <= frames[place] - 12 && width(library[list[$0].mediaID]!) > width(library[list[place].mediaID]!) + 0.15 }
                if let other = wider.max(by: { width(library[list[$0].mediaID]!) < width(library[list[$1].mediaID]!) }) { list.swapAt(place, other) }
            }
            result.scenes[s] = scene.with(list)
        }
        return result
    }
}

/// The one PEAK of a film (`MontageTemplate.Peak.at`) and its last shot.
nonisolated enum MontagePeakPolicy {
    /// People of a material: the most in one sample, the most faces, and the share of the picture the faces take.
    static func people(_ selection: MontageDirection.Selection, _ media: MontageEvidence.Media?) -> (count: Int, seen: Int, faces: Double) {
        let samples = media.map { CinematicEvidencePolicy.samples($0, selection: selection) } ?? []
        func boxes(_ role: String) -> [[MontageEvidence.Region]] { samples.map { $0.regions.filter { $0.role == role }.map(\.box) } }
        let faces = boxes("protectedFace")
        return ((faces + boxes("protectedPerson")).map(\.count).max() ?? 0, faces.map(\.count).max() ?? 0, faces.map { $0.reduce(0) { $0 + $1.width * $1.height } }.max() ?? 0)
    }
    /// PEAK: of Gemma's heroes one that can last `peak.seconds` (within a second), with people, the later one; without any the
    /// material with the largest faces that are clear in its picture (`clear`), else simply with the largest; never the film's first or last one. CLOSE: Gemma's with at least two faces, else the material with the most faces that can end the film.
    /// OPEN: not a picture of people when the first chapter has one of the place.
    static func heroes(_ direction: MontageDirection, library: [String: MontageEvidence.Media], windows: [String: Double],
                       clear: (MontageDirection.Selection) -> Bool) -> [MontageDirection.Hero] {
        let rules = direction.rules, used = FilmArcTiming.usable(direction, windows: windows).selections.flatMap { $0 }
        func holds(_ s: MontageDirection.Selection, _ seconds: Double) -> Bool { s.kind == "PHOTO" || windows[FilmArcTiming.windowKey(s)] ?? 0 >= seconds }
        func people(_ s: MontageDirection.Selection) -> (count: Int, seen: Int, faces: Double) { Self.people(s, library[s.mediaID]) }
        func role(_ s: MontageDirection.Selection) -> String? { FilmArcTiming.role(s, heroes: direction.heroes) }
        func best(_ list: [MontageDirection.Selection], _ value: (MontageDirection.Selection) -> Double) -> MontageDirection.Selection? {
            list.enumerated().max { (value($0.element), $0.offset) < (value($1.element), $1.offset) }?.element
        }
        let least = rules.peak.seconds.lowerBound
        // One material named for two roles is the PEAK.
        let own = used.filter { s in holds(s, least - 1) && direction.heroes?.contains { $0.role == "PEAK" && FilmArcTiming.names($0.id, s) } == true }
        // Not the film's edges: they stay where they are (`placingPeak`).
        let others = used.dropFirst().dropLast().filter { role($0) == nil && people($0).count > 0 }.map { ($0, holds($0, least) ? 1.0 : 0, people($0).faces) }
            .sorted { ($0.1, $0.2) > ($1.1, $1.2) }.map(\.0)
        let peak = best(own) { (holds($0, least) ? 2 : 0) + (people($0).count > 0 ? 1 : 0) }
            ?? others.first { holds($0, least) && people($0).faces > 0 && clear($0) } ?? others.first
        var close = used.first { role($0) == "CLOSE" && $0 != peak }
        if close.map({ people($0).seen < 2 }) ?? true {
            let group = best(used.filter { $0 != peak && role($0) != "OPEN" && people($0).seen > 1 && holds($0, rules.lengths.closing) }) { Double(people($0).seen) }
            close = group ?? close
        }
        let place = direction.scenes.first?.selections.contains { used.contains($0) && people($0).count == 0 } == true
        let open = direction.heroes?.filter { hero in
            hero.role == "OPEN" && used.contains { FilmArcTiming.names(hero.id, $0) && $0 != peak && !(place && people($0).count > 0) }
        } ?? []
        return open + [(peak, "PEAK"), (close, "CLOSE")].compactMap { selection, role in selection.map { .init(id: FilmArcTiming.label($0), role: role) } }
    }
}

nonisolated enum MontageColorPolicy {
    /// Mean saturation of a picture without colour; the palest colour pictures start above 0.1.
    static let colourlessSaturation = 0.05
    /// Marks the shots whose measured joint frames all have no colour; the panels of a plan carry the colour of their shots.
    static func sparingColourless(_ plan: MontagePlan, library: [String: MontageEvidence.Media]) throws -> MontagePlan {
        var result = plan
        for i in plan.shots.indices {
            let frames = (plan.shots[i].transition.boundary?.evidence?.incoming ?? []) + (plan.shots.indices.contains(i + 1) ? plan.shots[i + 1].transition.boundary?.evidence?.outgoing ?? [] : [])
            if !frames.isEmpty, frames.allSatisfy({ $0.saturation <= colourlessSaturation }) { result.shots[i].color.colourless = true }
        }
        guard result.shots.contains(where: { $0.color.colourless == true }) else { return plan }
        for i in result.shots.indices where result.shots[i].panels != nil {
            result.shots[i].panels = try MontagePanelPolicy.panels(at: i, direction: result.direction, shots: result.shots, library: library)
        }
        return result
    }
    static func choose(global: MontageDirection.Color, mood: String, samples: [MontageEvidence.Sample], previous: MontagePlan.Color?,
                       rules: MontageTemplate.Color = .init()) -> MontagePlan.Color {
        let brightness = samples.compactMap(\.brightness)
        let warmth = samples.compactMap(\.warmth)
        let b = brightness.isEmpty ? nil : brightness.reduce(0,+) / Double(brightness.count)
        let w = warmth.isEmpty ? nil : warmth.reduce(0,+) / Double(warmth.count)
        let text = mood.lowercased()
        let warmMood = ["warm", "joy", "nostalg", "теп", "радост"].contains { text.contains($0) }
        let coolMood = ["cool", "somber", "холод", "тревож"].contains { text.contains($0) }
        let moodOffset = warmMood == coolMood ? 0.0 : warmMood ? 0.025 : -0.025
        let desiredWarmth = min(rules.warmthLimit, max(-rules.warmthLimit, global.warmth * 0.12 + moodOffset - (w ?? 0)*0.15 + rules.warmth))
        let desiredEV = b.map { min(0.35,max(-0.35,log2(0.48/max(0.05,$0)))) } ?? 0
        func continuous(_ value: Double, _ old: Double?, limit: Double) -> Double {
            guard let old else { return value }; return max(old-limit,min(old+limit,value))
        }
        return .init(exposureEV: continuous(desiredEV, previous?.exposureEV, limit: 0.15),
                     warmth: continuous(desiredWarmth, previous?.warmth, limit: 0.035),
                     saturation: min(rules.saturationRange.upperBound,max(rules.saturationRange.lowerBound,global.saturation*rules.saturation)),
                     contrast: min(rules.contrastRange.upperBound,max(rules.contrastRange.lowerBound,global.contrast*rules.contrast)),
                     skinProtection: 0.9, highlightRollOff: 0.2, workingSpace: "linear-sRGB",
                     instruction: global.instruction + "; MOOD: " + mood,
                     evidence: b == nil && w == nil ? "No measured appearance: creative offsets only, no claimed white-balance correction." : "Saved appearance within selected source range; bounded adjacent grade deltas.",
                     splitTone: global.shadowHueDegrees.flatMap { shadow in global.highlightHueDegrees.map { highlight in
                         .init(shadowHueDegrees: shadow, highlightHueDegrees: highlight, strength: 0.06, luminancePivot: 0.5, excludeSkin: true)
                     } })
    }
}
