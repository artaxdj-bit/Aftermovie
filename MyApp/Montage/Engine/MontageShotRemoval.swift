import Foundation

/// «Remove shot»: the film of a finished plan without one of its shots. Gemma is not asked: the other materials, their
/// order and the template stay; a shot changes its length only to end on a beat again, the end of the music is found anew.
nonisolated enum MontageShotRemoval {
    static let minimumShots = 3
    enum Failure: LocalizedError {
        case tooFewShots, unknownShot, missingMedia
        var errorDescription: String? {
            switch self {
            case .tooFewShots: "A movie needs at least three shots"
            case .unknownShot: "The movie has no such shot."
            case .missingMedia: "A photo or video of this movie is no longer in the project."
            }
        }
    }

    /// The direction of `plan` without the shot at film position `index`, ready for `MontageEngine.plan` over `media`. Ids
    /// of the plan are request-local, so they are translated: the library may have grown since.
    static func direction(_ plan: MontagePlan, without index: Int, media: [MontageEvidence.Media]) throws -> MontageDirection {
        guard plan.shots.indices.contains(index) else { throw Failure.unknownShot }
        guard plan.shots.count > minimumShots else { throw Failure.tooFewShots }
        var names: [String: String] = [:]
        for shot in plan.shots {
            guard let source = media.first(where: { $0.canonicalID == shot.canonicalID }) else { throw Failure.missingMedia }
            names[shot.selection.mediaID] = source.alias
        }
        let library = Dictionary(uniqueKeysWithValues: media.map { ($0.alias, $0) })
        /// "m7" or "m7:e2"; nil: not in the film.
        func renamed(_ id: String) -> String? {
            let parts = id.split(separator: ":", maxSplits: 1).map(String.init)
            return names[parts[0]].map { ([$0] + parts.dropFirst()).joined(separator: ":") }
        }
        var result = plan.direction, position = 0
        result.scenes = plan.direction.scenes.compactMap { scene in
            var kept: [MontageDirection.Selection] = []
            for selection in scene.selections {
                if position != index { kept.append(.init(mediaID: names[selection.mediaID]!, kind: selection.kind, eventID: selection.eventID)) }
                position += 1
            }
            return kept.isEmpty ? nil : scene.with(kept)
        }
        let members = result.scenes.flatMap(\.selections)
        result.heroes = result.heroes?.compactMap { hero in renamed(hero.id).map { .init(id: $0, role: hero.role) } }
            .filter { hero in members.contains { FilmArcTiming.names(hero.id, $0) } }
        result.dropped = nil
        (result.panels, result.piles) = groups(plan.direction, without: index, members: members, library: library)
        let timing = lengths(plan, without: index, last: members[members.count - 1], library: library)
        if let ending = timing.ending { result.music?.ending?.style = ending }
        result.music?.snapRevision = nil
        result.filmTiming = .init(revision: FilmArcTiming.revision, requestedSeconds: timing.seconds.reduce(0, +), lengths: timing.seconds)
        return try FilmArcTiming.assigning(result, library: library)
    }

    /// Panels and piles as they were, moved to their new places. A group that loses a PHOTO goes on with the others, or as
    /// shots of their own when they no longer make one.
    private static func groups(_ old: MontageDirection, without index: Int, members: [MontageDirection.Selection], library: [String: MontageEvidence.Media])
        -> (panels: [MontageDirection.PanelGroup]?, piles: [[String]]?) {
        let panels = (old.panels ?? []).compactMap { group -> MontageDirection.PanelGroup? in
            let inside = index >= group.first && index < group.first + group.count
            let first = index < group.first ? group.first - 1 : group.first, count = inside ? group.count - 1 : group.count
            // The film's first shot may come out of black and never opens a group.
            guard count > 1, first > 0 else { return nil }
            guard inside, group.layout != MontagePanelPolicy.prints else { return .init(first: first, count: count, layout: group.layout) }
            let kept = old.rules.panels?.kept ?? 0
            return MontagePanelPolicy.layouts.first { layout in
                layout.cells.count == count && zip(first..<(first + count), layout.cells).allSatisfy { place, cell in
                    (library[members[place].mediaID].flatMap { MontagePanelPolicy.fit($0, cell: cell) }?.kept ?? 0) >= kept
                }
            }.map { .init(first: first, count: count, layout: $0.name) }
        }
        let piles = panels.filter { $0.layout == MontagePanelPolicy.prints }.map { group in members[group.first..<(group.first + group.count)].map(\.mediaID) }
        return (panels.isEmpty ? nil : panels, piles.isEmpty ? nil : piles)
    }

    /// Seconds of every remaining shot. The shots before the removed one keep theirs. After it a shot that ended on a beat ends
    /// on the beat nearest to its old length, the others keep their length. The film then ends with the track, on a strong
    /// beat or at a phrase end when one is less than a bar away; else where its last shot ends, the music fading under it.
    static func lengths(_ plan: MontagePlan, without index: Int, last: MontageDirection.Selection, library: [String: MontageEvidence.Media])
        -> (seconds: [Double], ending: MusicEnding.Style?) {
        let shots = plan.shots, music = plan.direction.music, beats = music?.beats ?? []
        let tail = music?.ending?.tail ?? 0
        func length(_ i: Int) -> Double { Double(shots[i].endFrame - shots[i].startFrame) / 30 - (i == shots.count - 1 ? tail : 0) }
        func beat(_ time: Double, within reach: Double) -> Double? {
            beats.min { abs($0 - time) < abs($1 - time) }.flatMap { abs($0 - time) <= reach ? $0 : nil }
        }
        var seconds = (0..<index).map(length), clock = Double(shots[index].startFrame) / 30
        for i in shots.indices.dropFirst(index + 1) {
            let old = Double(shots[i].endFrame) / 30 - (i == shots.count - 1 ? tail : 0)
            var end = clock + length(i)
            if beat(old, within: 0.05) != nil, let near = beat(end, within: length(i) / 2) { end = near }
            seconds.append(end - clock)
            clock = end
        }
        guard let music, let ending = music.ending else { return (seconds, nil) }
        let start = clock - seconds[seconds.count - 1]
        let limit = FilmArcTiming.musicLimit(music.usableSeconds ?? 0)
        // A VIDEO at the end goes on only as long as its Event does.
        let window = last.kind != "VIDEO" ? Double.infinity : library[last.mediaID].flatMap { FilmArcTiming.window(of: last, media: $0) } ?? 0
        let bar = TrackLayout.median(zip(music.bars, music.bars.dropFirst()).map { $1 - $0 }) ?? 0
        func reachable(_ end: Double, tail: Double = 0) -> Bool {
            abs(end - clock) < bar && end - start >= 1 && end + tail <= limit + 1e-9 && end + tail - start <= window
        }
        func nearest(_ ends: [Double]) -> Double? { ends.min { abs($0 - clock) < abs($1 - clock) } }
        let hitTail = Double(MusicEnding.tailFrames) / 30
        var style = MusicEnding.Style.fade
        if let end = ending.trackEnd(near: clock, track: limit), reachable(end) {
            (clock, style) = (end, .native)
        } else if ending.style == .hit || plan.direction.rules.ending.onHit, let end = nearest(ending.hits.map(\.time).filter { reachable($0, tail: hitTail) }) {
            (clock, style) = (end + hitTail, .hit)
        } else if let end = nearest((music.phrases ?? []).filter { reachable($0) }) {
            clock = end
        }
        seconds[seconds.count - 1] = clock - start
        return (seconds, style)
    }
}
