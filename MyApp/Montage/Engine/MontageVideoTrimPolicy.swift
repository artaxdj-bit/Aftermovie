import Foundation

/// Conservative semantic windows. A caption is a sample, never an onset/offset.
/// Low-level temporal continuity corroborates samples but cannot prove action continuity.
nonisolated enum MontageVideoTrimPolicy {
    static let revision = "semantic-native-trim-2"
    static let maximumSemanticGap = 1.15

    static func choose(_ selection: MontageDirection.Selection, media: MontageEvidence.Media, seconds: Double) throws -> MontagePlan.Trim {
        let id = selection.eventID.flatMap { media.eventBindings[$0] } ?? (selection.eventID == nil ? media.implicitEventID : nil)
        guard let id, let analysis = media.events, analysis.mediaID == media.canonicalID,
              analysis.schemaVersion == VideoEventAnalysis.version,
              let event = analysis.events.first(where: { $0.id == id }),
              let duration = media.duration, duration.isFinite, duration > 0,
              seconds.isFinite, seconds > 0 else {
            throw MontageEngineError.invalid("Unresolved saved Event ID or invalid duration: \(media.alias):\(selection.eventID ?? "implicit")")
        }
        guard !event.observedPTS.isEmpty, event.evidenceIndices.count == event.observedPTS.count,
              zip(event.evidenceIndices,event.observedPTS).allSatisfy({ i,t in
                  t.isFinite && t >= 0 && t < duration && analysis.observations.indices.contains(i) && analysis.observations[i].pts == t
              }), analysis.unassignedObservationIndices.allSatisfy(analysis.observations.indices.contains),
              media.allowed.allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end <= duration && $0.end > $0.start }) else {
            throw MontageEngineError.invalid("Invalid source PTS/evidence/technical intervals for \(media.alias):\(id)")
        }
        guard let evidence = media.videoTrimEvidence, evidence.revision == revision,
              evidence.frames.count >= 2, evidence.frames.allSatisfy({ $0.timescale > 0 && $0.pts.isFinite && $0.pts >= 0 && $0.pts < duration }),
              zip(evidence.frames,evidence.frames.dropFirst()).allSatisfy({ $0.pts < $1.pts }),
              !evidence.sourceFingerprint.isEmpty else {
            throw MontageEngineError.invalid("VIDEO_TRIM_ANALYSIS_REQUIRED \(media.alias):\(id): decode native frame PTS and run temporal/semantic refinement")
        }
        let frames = evidence.frames
        let times = frames.map(\.pts)
        func successor(_ t: Double) -> Double { times.first(where: { $0 > t + 1e-9 }) ?? t }
        // Preserve the detector's saved dominant-object focus (e.g. a sailboat
        // event supported by captions also mentioning people on its deck).
        let objectFocus = event.description.hasPrefix("Sailboat") ? "Sailboat" : event.description.hasPrefix("Boat") ? "Boat" : nil
        // The same captions are asked about many times below.
        var read: [String: VideoEventDetector.Meaning?] = [:]
        func meaning(_ text: String) -> VideoEventDetector.Meaning? {
            if let known = read[text] { return known }
            let found = understood(text)
            read[text] = .some(found)
            return found
        }
        func understood(_ text: String) -> VideoEventDetector.Meaning? {
            guard let m = VideoEventDetector.meaning(text) else { return nil }
            if let objectFocus, text.range(of: #"\b(sailboat|boat|yacht|vessel)\b"#, options: [.regularExpression,.caseInsensitive]) != nil {
                return .init(subject:objectFocus, action:m.action == "travelling on water" ? m.action : "", setting:m.action == "travelling on water" ? "" : "on water")
            }
            return m
        }
        let meanings = event.evidenceIndices.compactMap { meaning(analysis.observations[$0].text) }
        guard !meanings.isEmpty else { throw MontageEngineError.invalid("VIDEO_TRIM_SEMANTICS_UNRESOLVED \(media.alias):\(id)") }
        // The saved event description fixes the intended state; an inconsistent
        // supporting caption must never silently replace it with another action.
        let intended = meaning(event.description)
        if let intended, !meanings.contains(where: { VideoEventDetector.supports(intended,$0) }) {
            throw MontageEngineError.invalid("VIDEO_TRIM_SEMANTICS_UNRESOLVED \(media.alias):\(id): saved event description contradicts its evidence")
        }
        let reference = intended ?? meanings.sorted {
            let a = $0.action.count + $0.setting.count, b = $1.action.count + $1.setting.count
            return a == b ? $0.key < $1.key : a > b
        }.first!
        func relation(_ o: VideoEventAnalysis.Observation) -> Int {
            guard let m = meaning(o.text) else { return 0 }
            if VideoEventDetector.incompatible(reference,m) { return -1 }
            if ["walking", "running"].contains(reference.action) && m.action == "upright" { return -1 }
            // Standing does not prove walking; omitted pose does not prove reclining.
            if !reference.action.isEmpty && reference.action != m.action { return 0 }
            return VideoEventDetector.supports(reference,m) ? 1 : 0
        }
        let foreignIndices = Set(analysis.events.filter { $0.id != id }.flatMap(\.evidenceIndices))
        let all = analysis.observations + evidence.observations
        guard all.allSatisfy({ $0.pts.isFinite && $0.pts >= 0 && $0.pts < duration }) else {
            throw MontageEngineError.invalid("Invalid neighboring/supplemental PTS for \(media.alias)")
        }
        let foreign = foreignIndices.compactMap { analysis.observations.indices.contains($0) ? analysis.observations[$0].pts : nil }
        let conflicts = all.filter { relation($0) < 0 }.map(\.pts) + foreign
        let eligible = Set(event.evidenceIndices + analysis.unassignedObservationIndices)
        let positive = analysis.observations.enumerated().filter { eligible.contains($0.offset) }.map(\.element) + evidence.observations
        var support = Array(Set(positive.filter { relation($0) > 0 && !conflicts.contains($0.pts) }.map(\.pts))).sorted()
        // One general caption between two of the event («a cake on a table» amid the guests) leaves out the detail, it does not end the event.
        let plain = Set(all.filter { relation($0) == 0 && meaning($0.text)?.subject == VideoEventDetector.scene }.map(\.pts))
        let others = Set(all.map(\.pts)).subtracting(plain).subtracting(support)
        support = (support + zip(support, support.dropFirst()).compactMap { a, b in
            let between = plain.filter { $0 > a && $0 < b }
            return between.count == 1 && b - a <= 2 * maximumSemanticGap && !others.contains { $0 > a && $0 < b } ? between.first : nil
        }).sorted()
        // Brackets bound the search until supplemental positive observations narrow them.
        var lower = 0.0, upper = duration
        for t in analysis.transitions {
            guard t.lastPreviousPTS.isFinite, t.firstNextPTS.isFinite, t.lastPreviousPTS <= t.firstNextPTS else {
                throw MontageEngineError.invalid("Invalid event transition bracket")
            }
            if t.to == id { lower = max(lower,successor(t.lastPreviousPTS)) }
            if t.from == id { upper = min(upper,t.firstNextPTS) }
        }
        let selected = Set(event.observedPTS)
        // Unknown or conflicting observations interrupt positive semantic coverage. We do
        // not interpolate through them merely because the event has supports on both sides.
        func unresolved(_ observation: VideoEventAnalysis.Observation) -> Bool {
            let r = relation(observation)
            if r < 0 { return true }
            if r > 0 || support.contains(observation.pts) { return false }
            // An omitted detail can be corroborated by fresh positive samples on both
            // sides within 0.45s. An explicitly different action is never bridged.
            guard let before = support.last(where: { $0 < observation.pts }),
                  let after = support.first(where: { $0 > observation.pts }) else { return true }
            return observation.pts-before > 0.45 || after-observation.pts > 0.45
        }
        let barriers = all.filter(unresolved).map(\.pts) + foreign
        let usableSupport = support.filter { $0 >= lower && $0 < upper }
        // A VIDEO captioned at a longer step than the usual gap (over 72 s: 64 captions at most) spans its own step;
        // 10% covers the rounding to native frames.
        let pts = Set(analysis.observations.map(\.pts)).sorted()
        let steps = zip(pts,pts.dropFirst()).map { $1-$0 }.sorted()
        let step = steps.isEmpty ? 0 : steps[steps.count/2]
        let semanticGap = step > maximumSemanticGap ? step*1.1 : maximumSemanticGap
        // No caption sees the middle of such a long gap: a jump of the picture there, even below the detector's cut (0.24), breaks it.
        func joined(_ a: Double, _ b: Double) -> Bool {
            b-a <= maximumSemanticGap || (b-a <= semanticGap && !evidence.changes.contains { $0.pts > a && $0.precedingPTS < b && $0.difference >= 0.15 })
        }
        var runs: [[Double]] = []
        for t in usableSupport {
            if let last = runs.last?.last,
               joined(last,t),
               !barriers.contains(where: { $0 > last && $0 <= t }),
               !evidence.cuts.contains(where: { $0.start < t && $0.end > last }) {
                runs[runs.count-1].append(t)
            } else { runs.append([t]) }
        }
        var candidates: [MontagePlan.TrimCandidate] = []
        // Rejected spans expose the uncertainty rather than silently bridging sparse data.
        for pair in zip(usableSupport,usableSupport.dropFirst()) where !joined(pair.0,pair.1) || barriers.contains(where: { $0 > pair.0 && $0 < pair.1 }) {
            candidates.append(.init(sourceStart: pair.0, sourceEnd: pair.1, score: -1, accepted: false,
                reasons: ["Semantic gap or unresolved/contradictory observation: refine this source interval before spanning it."]))
        }
        for run in runs where run.contains(where: selected.contains) {
            let a = run.first!, b = min(upper,successor(run.last!))
            for allowed in media.allowed {
                let lo = max(a,allowed.start), hi = min(b,allowed.end)
                let native = times.filter { $0 >= lo && $0 <= hi }
                guard native.count >= 2 else { continue }
                // Search native starts with a native end under the requested scene capacity.
                // Include both event edges: completion can outrank an arbitrary middle crop.
                for start in native.dropLast() {
                    guard let maximumEnd = native.last(where: { $0 > start && $0-start <= seconds+1e-8 }) else { continue }
                    // A longest window may hit an unusable observation or incomplete
                    // coverage. Also evaluate its legal prefixes instead of rejecting a
                    // usable action start just because a longer candidate is blocked.
                    let stops = evidence.uncertain.map(\.start) + evidence.cuts.map(\.start) + media.samples.filter {
                        $0.quality.map { !$0.isFinite || $0 < 0.2 } == true
                    }.compactMap(\.pts)
                    let prefixEnds = stops.compactMap { stop in native.last(where: { $0 <= stop && $0 <= maximumEnd && $0 > start }) }
                    for end in Set([maximumEnd] + prefixEnds).sorted() {
                        var reasons: [String] = []
                        let selectedInside = event.observedPTS.contains { $0 >= start && $0 < end }
                        if !selectedInside { reasons.append("No original selected-event anchor inside half-open Trim.") }
                        if conflicts.contains(where: { $0 >= start && $0 < end }) { reasons.append("Foreign event or contradictory caption inside Trim.") }
                        if evidence.uncertain.contains(where: { $0.start < end && $0.end > start }) || !evidence.covered.contains(where: { $0.start <= start && $0.end >= end }) { reasons.append("Incomplete temporal decode coverage.") }
                        if evidence.cuts.contains(where: { $0.start < end && $0.end > start }) { reasons.append("Visual transition bracket requires refinement.") }
                        let q = media.samples.filter { $0.pts.map { $0 >= start && $0 < end } == true }.compactMap(\.quality)
                        if q.contains(where: { !$0.isFinite || $0 < 0.2 }) { reasons.append("Observed technical quality below usable floor.") }
                        let quality = q.isEmpty ? 0.5 : q.reduce(0,+)/Double(q.count)
                        // Slow, readable edges aid a natural splice; temporal difference is only
                        // a visual disturbance measure, not a physical motion/action classifier.
                        let edges = evidence.changes.filter { abs($0.pts-start) < 0.15 || abs($0.pts-end) < 0.15 }
                        let disturbance = edges.isEmpty ? 0 : edges.map(\.difference).reduce(0,+)/Double(edges.count)
                        let spatial = media.samples.filter { sample in
                            sample.subject != nil && sample.pts.map { $0 >= start && $0 < end } == true
                        }.sorted { ($0.pts ?? 0) < ($1.pts ?? 0) }
                        let margins = spatial.compactMap(\.subjectMargin).filter(\.isFinite)
                        let readability = margins.isEmpty ? 0 : margins.map { max(-0.5,min(0.2,$0)) }.reduce(0,+)/Double(margins.count)
                        var edgeTravel = 0.0
                        for (a,b) in zip(spatial,spatial.dropFirst()) {
                            let dt = b.pts!-a.pts!
                            guard dt > 0, dt <= maximumSemanticGap,
                                  a.pts!-start < 0.3 || end-b.pts! < 0.3 else { continue }
                            let dx = b.subject!.x-a.subject!.x, dy = b.subject!.y-a.subject!.y
                            if dx.isFinite && dy.isFinite { edgeTravel = max(edgeTravel,min(1,hypot(dx,dy)/dt)) }
                        }
                        let span = end-start
                        let complete = abs(start-a) < 1e-8 && abs(end-b) < 1e-8
                        let finishes = abs(end-b) < 1e-8
                        let score = span*4 + (complete ? 0.6 : 0) + (finishes ? 0.15 : 0) + quality*0.2 + readability*0.25 - disturbance*0.3 - edgeTravel*0.08
                        candidates.append(.init(sourceStart: start, sourceEnd: end, score: score, accepted: reasons.isEmpty,
                            reasons: reasons.isEmpty ? [complete ? "Preserves complete confirmed action/state window." : finishes ? "Preserves confirmed completion within scene budget." : "Readable fragment inside positive semantic coverage; scene budget limits action coverage.", "Native PTS, technical permission and temporal coverage verified."] : reasons))
                    }
                }
            }
        }
        let ranked = candidates.filter(\.accepted).sorted {
            if abs($0.score-$1.score) > 1e-10 { return $0.score > $1.score }
            if $0.sourceStart != $1.sourceStart { return $0.sourceStart < $1.sourceStart }
            return $0.sourceEnd < $1.sourceEnd
        }
        guard let best = ranked.first else {
            throw MontageEngineError.invalid("VIDEO_TRIM_NO_LEGAL_WINDOW \(media.alias):\(id), budget=\(seconds)s; refine sparse/conflicting observations inside selected event; no substitution permitted")
        }
        let indices = event.evidenceIndices.filter { let t = analysis.observations[$0].pts; return t >= best.sourceStart && t < best.sourceEnd }
        let inside = support.filter { $0 >= best.sourceStart && $0 < best.sourceEnd }
        let gap = zip(inside,inside.dropFirst()).map { $1-$0 }.max() ?? 0
        let uncertainty = event.uncertainty + ["Sampled semantic continuity corroborated by temporal decode; no proof of continuous physical action, exact onset or offset. Unresolved observations split support; omitted detail may be locally corroborated by positive samples within 0.45s on both sides. Last confirmed frame included only through its native successor."]
        return .init(eventID: id, requestedEventID: selection.eventID, sourceStart: best.sourceStart, sourceEnd: best.sourceEnd,
            supportingPTS: indices.map { analysis.observations[$0].pts }, evidenceIndices: indices, uncertainty: uncertainty,
            audit: .init(requestedSeconds: seconds, policyRevision: revision, event: event, originalObservations: analysis.observations,
                supplementalObservations: evidence.observations, transitions: analysis.transitions,
                unassignedObservationIndices: analysis.unassignedObservationIndices, candidates: candidates.map { c in
                    .init(sourceStart:c.sourceStart,sourceEnd:c.sourceEnd,score:c.score,accepted:c.accepted,
                        selected:c == best, reasons:c.reasons + (c.accepted && c != best ? ["Lower deterministic editorial score than selected candidate."] : []))
                },
                continuity: inside.count >= 2 ? "sampledCorroborated" : "singleFrameOnly", maximumSemanticGap: gap,
                rationale: best.reasons + ["Selected \(event.description); original Event ID preserved. Candidate score rewards action coverage, completion, technical quality, subject margins/position changes and quiet visual edges."],
                startFrame: frames[times.firstIndex(of: best.sourceStart)!], endFrame: frames[times.firstIndex(of: best.sourceEnd)!]))
    }
}
