import Foundation

/// Whole-film shot lengths of every montage (scenes carry no DURATION): one CLASSIC energy arc E(t) over the
/// film gives every position its length, L(t) = Lmax − (Lmax − Lmin)·E(t), scaled by the film TEMPO, instead of
/// per-scene reading weights; Gemma's HERO / DROP lines place, lengthen and remove materials, joints are cut or dissolve.
/// Pure functions: the same input gives the same lengths.
nonisolated enum FilmArcTiming {
    static let revision = "film-arc-classic-v3"
    /// Number of positions N = T / meanShotSeconds without positions to measure.
    static let meanShotSeconds = 3.7
    /// Fixed-seed multiplicative noise ±10 %.
    static let noise = 0.10
    static let noiseSeed: UInt64 = 0xAF7E_2026
    /// CLASSIC: 0.2 at the start, 0.4 at 20 %, rise, 1.0 at 70–80 %, 0.25 at the end (piecewise linear).
    static let classic: [(t: Double, e: Double)] = [(0, 0.2), (0.2, 0.4), (0.7, 1), (0.8, 1), (1, 0.25)]

    /// TEMPO of an answer without a TEMPO line (or with an unknown value).
    static let defaultTempo = "MODERATE"
    /// TEMPO value of a label: the first SLOW / MODERATE / FAST token (separated by comma, space, tab or newline); nil: unknown.
    static func tempoKey(_ text: String) -> String? {
        text.uppercased().components(separatedBy: CharacterSet(charactersIn: ", \t\n")).first { ["SLOW", "MODERATE", "FAST"].contains($0) }
    }

    /// One film position; `videoWindow` is the full confirmed Event window of a VIDEO (nil: PHOTO).
    struct Slot: Equatable, Sendable {
        var videoWindow: Double? = nil
        /// HERO role of the material (OPEN / PEAK / CLOSE); nil: not a hero.
        var hero: String? = nil
        /// PHOTO of a panel group: factor of its length, and its own shortest length.
        var factor = 1.0
        var shortest: Double? = nil
        /// A VIDEO whose window is shorter than MontageTimingPolicy.minimumVideoEventSeconds drops out (a removed one has none).
        var dropsOut: Bool { videoWindow.map { $0 < MontageTimingPolicy.minimumVideoEventSeconds } ?? false }
    }

    static func energy(_ t: Double) -> Double {
        let t = min(1, max(0, t))
        for (a, b) in zip(classic, classic.dropFirst()) where t <= b.t {
            return a.e + (b.e - a.e) * (t - a.t) / (b.t - a.t)
        }
        return classic.last!.e
    }

    static func shotCount(filmSeconds: Double) -> Int {
        max(1, Int((filmSeconds / meanShotSeconds).rounded()))
    }

    /// N for these positions: T / mean length of their arc shape (TEMPO included).
    static func shotCount(filmSeconds: Double, slots: [Slot], tempo: String?, rules: MontageTemplate = .cinema) -> Int {
        guard !slots.isEmpty else { return shotCount(filmSeconds: filmSeconds) }
        let lengths = shape(slots, tempo: tempo, rules: rules)
        return max(1, Int((filmSeconds / (lengths.reduce(0, +) / Double(lengths.count))).rounded()))
    }

    /// A HERO / DROP id (m30 or m33:e2) names this material; an id without an Event names every Event of that media.
    static func names(_ id: String, _ selection: MontageDirection.Selection) -> Bool {
        let parts = id.split(separator: ":").map(String.init)
        return parts[0] == selection.mediaID && (parts.count == 1 || selection.eventID == nil || parts[1] == selection.eventID)
    }
    static func role(_ selection: MontageDirection.Selection, heroes: [MontageDirection.Hero]?) -> String? {
        heroes?.first { names($0.id, selection) }?.role
    }

    /// SplitMix64 of (seed, index) mapped to −1…1.
    static func noise(_ index: Int) -> Double {
        var z = noiseSeed &+ UInt64(index + 1) &* 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return Double(z >> 11) / Double(UInt64(1) << 53) * 2 - 1
    }

    /// Arc lengths of the positions before scaling: L(t) at the position centre × TEMPO × noise, floor, edges, then
    /// neighbour smoothing (the longer of a pair is shortened, an edge below `edgeSeconds` lengthens its neighbour instead).
    static func shape(_ slots: [Slot], tempo: String?, rules: MontageTemplate = .cinema) -> [Double] {
        let n = slots.count
        guard n > 0 else { return [] }
        let scale = rules.lengths.scale(tempo), longest = rules.lengths.longest, shortest = rules.lengths.shortest
        let neighbourRatio = rules.lengths.neighbourRatio
        var lengths = (0..<n).map { i in
            max(scale.floor, (longest - (longest - shortest) * energy((Double(i) + 0.5) / Double(n))) * scale.factor * (slots[i].videoWindow == nil ? 1 : rules.lengths.videoFactor) * (1 + noise * noise(i)))
        }
        lengths[0] = max(lengths[0], rules.lengths.opening)
        lengths[n-1] = max(lengths[n-1], rules.lengths.closing)
        func afterFastSeries(_ i: Int) -> Bool { rules.lengths.isAfterFastSeries(lengths, i) }
        for _ in 0..<100 {
            var changed = false
            for i in lengths.indices.dropFirst() {
                let a = lengths[i-1], b = lengths[i]
                if b > a * neighbourRatio + 1e-12, !afterFastSeries(i) {
                    if i == n-1 && a * neighbourRatio < rules.lengths.closing { lengths[i-1] = b / neighbourRatio } else { lengths[i] = a * neighbourRatio }
                    changed = true
                } else if a > b * neighbourRatio + 1e-12 {
                    if i-1 == 0 && b * neighbourRatio < rules.lengths.opening { lengths[i] = a / neighbourRatio } else { lengths[i-1] = b * neighbourRatio }
                    changed = true
                }
            }
            if !changed { break }
        }
        return lengths
    }

    /// T without DURATION: the arc length of `materials` positions at this TEMPO, at most `lengths.film`.
    static func arcFilmSeconds(materials: Int, tempo: String?, rules: MontageTemplate = .cinema) -> Double {
        min(rules.lengths.film, shape(Array(repeating: Slot(), count: materials), tempo: tempo, rules: rules).reduce(0, +))
    }

    /// The most seconds the materials can hold: VIDEO its window, PHOTO `photo`, a PEAK PHOTO `peak.seconds`.
    static func capacity(_ direction: MontageDirection, windows: [String: Double], photo: Double) -> Double {
        let rules = direction.rules
        return direction.scenes.flatMap(\.selections).reduce(0) { sum, selection in
            if selection.kind == "VIDEO" { return sum + (windows[windowKey(selection)] ?? 0) }
            return sum + (role(selection, heroes: direction.heroes) == "PEAK" ? max(photo, rules.peak.seconds.upperBound) : photo)
        }
    }

    /// Seconds of every position for a film of `filmSeconds`. Fewer positions than shotCount(filmSeconds, slots) shorten T
    /// (shots are never stretched). The arc is scaled to T inside the floor/edge limits; then each VIDEO is limited to
    /// its Event window, a VIDEO that drops out gets 0, and the freed time goes to the nearest remaining neighbours
    /// (each grows to at most neighbourRatio × its own length and × its other neighbour, a VIDEO up to its window);
    /// what they cannot take shortens T. Last, every PEAK hero (left to right) grows to ×peakFactor within peakSeconds
    /// (a VIDEO up to its window); T does not grow: the gain comes from the nearest non-hero positions, outward and
    /// split between both sides, down to their floors; what they cannot give is not added. The neighbour rule does not
    /// limit a hero.
    static func seconds(_ slots: [Slot], filmSeconds: Double, tempo: String?, rules: MontageTemplate = .cinema) -> [Double] {
        let n = slots.count, neighbourRatio = rules.lengths.neighbourRatio, peakSeconds = rules.peak.seconds
        guard n > 0, filmSeconds.isFinite, filmSeconds > 0 else { return Array(repeating: 0, count: n) }
        // Longest PHOTO: 1.6 of the template's longest step.
        let longest = slots.indices.map { i -> Double in
            guard slots[i].videoWindow == nil else { return .infinity }
            let edge = i == 0 ? rules.lengths.opening : i == n - 1 ? rules.lengths.closing : 0
            return max(edge, 1.6 * rules.rhythm.longest * max(1, slots[i].factor), slots[i].hero == "PEAK" ? peakSeconds.upperBound : 0)
        }
        let target = min(filmSeconds * min(1, Double(n) / Double(shotCount(filmSeconds: filmSeconds, slots: slots, tempo: tempo, rules: rules))),
                         longest.reduce(0, +))
        var weights = shape(slots, tempo: tempo, rules: rules)
        for i in slots.indices { weights[i] *= slots[i].factor }
        let floor = rules.lengths.scale(tempo).floor
        let lower = slots.indices.map { i in min(i == n-1 ? rules.lengths.closing : i == 0 ? rules.lengths.opening : slots[i].shortest ?? floor, target / Double(n)) }
        var lengths = Array(repeating: 0.0, count: n)
        TimingSolver.allocate(Array(slots.indices), budget: target, weights: weights, lower: lower,
                              upper: longest.map { min($0, target) }, durations: &lengths)
        let alive = slots.map { !$0.dropsOut }
        func nearest(_ i: Int, _ step: Int) -> Int? {
            var j = i + step
            while lengths.indices.contains(j) { if alive[j] { return j }; j += step }
            return nil
        }
        for i in slots.indices {
            guard let window = slots[i].videoWindow else { continue }
            let kept = alive[i] ? min(lengths[i], window) : 0
            var excess = lengths[i] - kept
            lengths[i] = kept
            guard excess > 1e-12 else { continue }
            let sides = [nearest(i, -1).map { ($0, -1) }, nearest(i, 1).map { ($0, 1) }].compactMap { $0 }
            func room(_ j: Int, away step: Int) -> Double {
                var limit = min(longest[j], lengths[j] * neighbourRatio)
                if let other = nearest(j, step) { limit = min(limit, lengths[other] * neighbourRatio) }
                if let window = slots[j].videoWindow { limit = min(limit, window) }
                return max(0, limit - lengths[j])
            }
            for (k, side) in sides.enumerated() {
                let share = k + 1 < sides.count ? excess / 2 : excess
                let given = min(share, room(side.0, away: side.1))
                lengths[side.0] += given
                excess -= given
            }
            // The first side may take what the second could not.
            if let first = sides.first, excess > 1e-12 {
                let given = min(excess, room(first.0, away: first.1))
                lengths[first.0] += given
            }
        }
        for i in slots.indices where slots[i].hero == "PEAK" && alive[i] {
            var goal = max(lengths[i], min(peakSeconds.upperBound, max(peakSeconds.lowerBound, lengths[i] * rules.peak.factor)))
            if let window = slots[i].videoWindow { goal = min(goal, window) }
            var gain = 0.0
            for distance in 1..<max(n, 2) where goal - lengths[i] - gain > 1e-12 {
                let donors = [i - distance, i + distance].filter { lengths.indices.contains($0) && alive[$0] && slots[$0].hero == nil }
                for (k, j) in donors.enumerated() {
                    let given = min((goal - lengths[i] - gain) / Double(donors.count - k), max(0, lengths[j] - lower[j]))
                    lengths[j] -= given
                    gain += given
                }
            }
            lengths[i] += gain
        }
        return lengths
    }

    /// The PEAK of the lengths (`rules.peak.passes`): from a VIDEO whose window is shorter than the PEAK's least seconds to the
    /// nearest PHOTO of its chapter (the later one on a tie), without a PHOTO to its longest other VIDEO; never to the film's
    /// first or last shot, a hero or a panel. Gemma's hero keeps its place and its protection in the selection.
    static func passingPeaks(_ slots: [Slot], chapters: [Int], rules: MontageTemplate) -> [Slot] {
        guard rules.peak.passes else { return slots }
        var result = slots, first = 0
        for count in chapters {
            let chapter = first..<(first + count)
            first += count
            for p in chapter where slots[p].hero == "PEAK" {
                guard let window = slots[p].videoWindow, window < rules.peak.seconds.lowerBound else { continue }
                let free = chapter.filter { $0 > 0 && $0 < slots.count - 1 && result[$0].hero == nil && slots[$0].shortest == nil && slots[$0].factor == 1 }
                let photo = free.filter { slots[$0].videoWindow == nil }.min { (abs($0 - p), -$0) < (abs($1 - p), -$1) }
                let video = free.filter { (slots[$0].videoWindow ?? 0) > window }.max { slots[$0].videoWindow! < slots[$1].videoWindow! }
                guard let heir = photo ?? video else { continue }
                result[p].hero = nil
                result[heir].hero = "PEAK"
            }
        }
        return result
    }

    /// 30 Hz frames of `seconds`: positions with `fixed` frames (VIDEO, from their Trim) keep them; the others share
    /// round(Σ seconds × 30) − Σ fixed by largest remainder, at least one frame each; 0 s stays 0 frames.
    static func frames(_ seconds: [Double], fixed: [Int?]) -> [Int] {
        let total = Int((seconds.reduce(0, +) * 30).rounded())
        var frames = seconds.indices.map { i in fixed[i] ?? (seconds[i] > 0 ? max(1, Int((seconds[i] * 30 + 1e-9).rounded(.down))) : 0) }
        let free = seconds.indices.filter { fixed[$0] == nil && seconds[$0] > 0 }
        guard !free.isEmpty else { return frames }
        var remainder = total - frames.reduce(0, +)
        let order = free.sorted {
            let a = seconds[$0] * 30 - Double(frames[$0]), b = seconds[$1] * 30 - Double(frames[$1])
            return a == b ? $0 < $1 : a > b
        }
        var moved = true
        while remainder != 0, moved {
            moved = false
            for i in (remainder > 0 ? order : order.reversed()) where remainder != 0 {
                if remainder > 0 { frames[i] += 1; remainder -= 1; moved = true }
                else if frames[i] > 1 { frames[i] -= 1; remainder += 1; moved = true }
            }
        }
        return frames
    }

    // MARK: MontageEngine (plan and validate)

    /// Positions of the film. Gemma's DROP ids and VIDEO too short for the film leave first (`usable`). T = global DURATION; without it
    /// T = the arc length (shape, TEMPO included) of all kept materials, so that all of them fit, at most `lengths.film`.
    /// N = shotCount(T, positions, TEMPO); it depends on the number of kept positions, so the selection is repeated (from
    /// N of all kept materials) until N no longer changes (at most 8 rounds). Materials beyond N go by `reducing`
    /// (chapters are kept; a HERO is never removed). Gemma order is kept, except: the OPEN / CLOSE hero becomes the film's first /
    /// last material (`placingHeroes`), a scene's PHOTO series longer than two take a VIDEO of the same
    /// scene (`breakingPhotoRuns`), and a VIDEO whose window is shorter than `edgeSeconds` does not stay first or last:
    /// the nearest PHOTO from that end takes its place (`placingEdges`). `filmTiming` records T. `windows` — full Event
    /// window of every VIDEO (`windows(of:library:)`). With `music`, T is at most the usable track (`usableSeconds`).
    static func selecting(_ direction: MontageDirection, windows: [String: Double]) -> (direction: MontageDirection, notes: [String]) {
        var (kept, notes) = usable(direction, windows: windows)
        var base = rebuilt(direction, selections: kept)
        let available = kept.reduce(0) { $0 + $1.count }
        // Track layout: the film is cut to the track (TrackLayout); when it does not apply, the arc cuts the whole film.
        if base.music?.layoutRevision != nil {
            let track = TrackLayout.selecting(base, available: available, windows: windows)
            notes += track.notes
            if let result = track.direction { return (result, notes) }
            base.music?.layoutRevision = nil
        }
        let rules = direction.rules
        var film = direction.targetSeconds ?? arcFilmSeconds(materials: available, tempo: direction.tempo, rules: rules)
        film = min(film, capacity(base, windows: windows, photo: rules.lengths.longest))
        if let usable = direction.music?.usableSeconds {
            let limit = musicLimit(usable)
            if film > limit {
                notes.append("Music shorter than T: T \(String(format: "%.2f", film)) с → \(String(format: "%.2f", limit)) с, трек \(direction.music?.track ?? "?") \(String(format: "%.2f", usable)) с от первого звука")
                film = limit
            }
            if let end = base.music?.ending(near: film, most: min(limit, capacity(base, windows: windows, photo: rules.lengths.longest)), named: direction.targetSeconds != nil) {
                film = end.seconds
                base.music?.ending?.style = end.style
            }
        }
        var target = min(available, shotCount(filmSeconds: film, slots: Array(repeating: Slot(), count: available), tempo: direction.tempo, rules: rules))
        var (selections, removed) = reducing(base, to: target, film: film, windows: windows)
        for _ in 0..<8 {
            let next = min(available, shotCount(filmSeconds: film, slots: Array(repeating: Slot(), count: selections.joined().count), tempo: direction.tempo, rules: rules))
            if next == target { break }
            target = next
            (selections, removed) = reducing(base, to: target, film: film, windows: windows)
        }
        notes += removed
        notes += placing(&selections, base, windows: windows)
        var result = rebuilt(base, selections: selections)
        result.filmTiming = .init(revision: revision, requestedSeconds: film)
        return (result, notes)
    }

    /// Materials the film can use: not those of a DROP line, nor a VIDEO whose full Event window is shorter than
    /// `lengths.videoWindow`, or that has none (no Event found in it, no Trim can be chosen). They stay only when nothing else is left.
    static func usable(_ direction: MontageDirection, windows: [String: Double]) -> (selections: [[MontageDirection.Selection]], notes: [String]) {
        var notes: [String] = []
        let kept = direction.scenes.map { scene in
            scene.selections.filter { selection in
                guard let id = direction.dropped?.first(where: { names($0, selection) }) else { return true }
                notes.append("Scene material removed: сцена \(scene.id), \(label(selection)), DROP \(id) от Gemma")
                return false
            }
        }
        let least = direction.rules.lengths.videoWindow
        func short(_ selection: MontageDirection.Selection) -> Bool { selection.kind == "VIDEO" && (windows[windowKey(selection)] ?? 0) < least }
        guard kept.joined().contains(where: { !short($0) }) else { return (kept, notes) }
        for (scene, selections) in zip(direction.scenes, kept) {
            for selection in selections where short(selection) {
                let window = windows[windowKey(selection)].map { "подтверждённое окно \(String(format: "%.2f", $0)) с < \(least) с" }
                notes.append("Scene material removed: сцена \(scene.id), \(label(selection)), \(window ?? "в VIDEO не найден Event, отрезок не выбрать")")
            }
        }
        return (kept.map { $0.filter { !short($0) } }, notes)
    }

    /// The moves of materials after the selection (heroes to the edges, PHOTO series, edges); none in capture order.
    static func placing(_ selections: inout [[MontageDirection.Selection]], _ base: MontageDirection, windows: [String: Double]) -> [String] {
        guard base.capturedOrder != true else { return [] }
        return placingHeroes(&selections, scenes: base.scenes, heroes: base.heroes, windows: windows, rules: base.rules)
            + breakingPhotoRuns(&selections, scenes: base.scenes, heroes: base.heroes)
            + placingEdges(&selections, scenes: base.scenes, windows: windows, heroes: base.heroes, rules: base.rules)
            + placingPeak(&selections, base)
    }

    /// Music: T ≤ the usable track, whole frames, one frame kept for the ±1 frame of VIDEO Trim calibration.
    static func musicLimit(_ usable: Double) -> Double { (Double(Int((usable * 30).rounded(.down))) - 1) / 30 }

    /// N — how many materials Gemma is asked for (CreativeDirector, between the concept and the direction call), by the
    /// rules `selecting` cuts with. `available`: materials of the snapshot (each PHOTO, each VIDEO Event, a VIDEO without
    /// Events one; every material is one film position). With a track layout that applies: T = `TrackLayout.filmSeconds`
    /// (DURATION → its section / phrase end; without it the walk of all `available` materials, at most the track and
    /// `lengths.film`) and N = the track's places for T (`Grid.shotCount(film:denser: 1)`, the count `TrackLayout.selecting`
    /// keeps). Otherwise the arc: T = DURATION, or the arc length of all `available` at this TEMPO (at most
    /// `lengths.film`), at most the usable track; N = shotCount(T, N positions, TEMPO) repeated until it holds
    /// (at most 8 rounds). N ≤ `available` and `lengths.materials`. `exact`: DURATION given — Gemma takes exactly N; else N is a ceiling.
    static func materialCount(duration: Double?, tempo: String?, music: MontageDirection.Music?, available: Int, rules: MontageTemplate = .cinema)
        -> (count: Int, exact: Bool, seconds: Double, note: String) {
        let exact = duration != nil, available = min(available, rules.lengths.materials)
        if let music, music.layoutRevision != nil, let first = TrackLayout.grid(music, tempo: tempo, rules: rules).grid {
            let length = TrackLayout.filmSeconds(first, duration: duration, materials: available, ending: music.ending) { TrackLayout.places(music, tempo: tempo, film: $0, rules: rules) }
            if let film = length.seconds, let grid = TrackLayout.grid(music, tempo: tempo, film: film, rules: rules).grid {
                let count = min(available, grid.shotCount(film: film, denser: rules.rhythm.denser))
                return (count, exact, film, "track places: \(length.note); N = \(count)")
            }
        }
        var film = duration ?? arcFilmSeconds(materials: available, tempo: tempo, rules: rules)
        if let usable = music?.usableSeconds {
            film = min(film, musicLimit(usable))
            film = music?.ending(near: film, most: musicLimit(usable), named: exact)?.seconds ?? film
        }
        var count = min(available, shotCount(filmSeconds: film, slots: Array(repeating: Slot(), count: available), tempo: tempo, rules: rules))
        for _ in 0..<8 {
            let next = min(available, shotCount(filmSeconds: film, slots: Array(repeating: Slot(), count: count), tempo: tempo, rules: rules))
            if next == count { break }
            count = next
        }
        return (count, exact, film, "arc: T = \(String(format: "%.2f", film)) s, TEMPO \(tempo ?? defaultTempo); N = \(count)")
    }

    /// Materials the film lacks when it comes out more than `shortfall` shorter than the ordered length; 0: leave it as it is.
    /// `asked`: N of the direction call; when the answer has as many and the film is still short, as many more as shots of
    /// its mean length fill the missing seconds. A film the track itself holds short lacks nothing.
    static let shortfall = 0.2
    static func lacking(_ direction: MontageDirection, asked: Int, library: [String: MontageEvidence.Media]) throws -> (count: Int, seconds: Double) {
        // The length the engine gives the film, not the one it aims at: limits of the shots may take seconds away.
        let scenes = try MontageEngine.film(direction, library: library).scenes, film = scenes.reduce(0) { $0 + $1.seconds }
        guard let ordered = direction.targetSeconds, film < ordered * (1 - shortfall) else { return (0, film) }
        let missing = asked - usable(direction, windows: windows(of: direction, library: library)).selections.joined().count
        let reach = min(ordered, direction.music?.usableSeconds.map(musicLimit) ?? ordered)
        guard missing <= 0, film > 0, film < reach * (1 - shortfall) else { return (max(0, missing), film) }
        return (Int(((reach - film) * Double(scenes.reduce(0) { $0 + $1.selections.count }) / film).rounded(.up)), film)
    }

    /// `direction` with these selections per scene (scenes left empty are removed); every other field is kept.
    static func rebuilt(_ direction: MontageDirection, selections: [[MontageDirection.Selection]]) -> MontageDirection {
        let scenes = zip(direction.scenes, selections).compactMap { scene, kept -> MontageDirection.Scene? in
            kept.isEmpty ? nil : .init(id: scene.id, title: scene.title, seconds: scene.seconds, mood: scene.mood, selections: kept)
        }
        var result = direction
        result.scenes = scenes
        return result
    }
    static func label(_ selection: MontageDirection.Selection) -> String { selection.mediaID + (selection.eventID.map { ":" + $0 } ?? "") }

    /// Full Event window of every VIDEO of the answer by `windowKey`; a VIDEO whose Trim cannot be chosen has none.
    static func windows(of direction: MontageDirection, library: [String: MontageEvidence.Media]) -> [String: Double] {
        var result: [String: Double] = [:]
        for selection in direction.scenes.flatMap(\.selections) where selection.kind == "VIDEO" {
            guard let media = library[selection.mediaID], let window = window(of: selection, media: media) else { continue }
            result[windowKey(selection)] = min(direction.rules.lengths.videoLongest, window)
        }
        return result
    }
    /// A VIDEO of several Events named without one, or with one too short for the film, takes its longest Event: not one the
    /// answer already shows or drops, the first among equals. A hero follows its material.
    /// An Event the VIDEO does not have means its longest one (not dropped); when the film already shows that one, the material leaves.
    static func choosingEvents(_ direction: MontageDirection, library: [String: MontageEvidence.Media]) -> (direction: MontageDirection, notes: [String]) {
        func seconds(_ selection: MontageDirection.Selection) -> Double { library[selection.mediaID].flatMap { window(of: selection, media: $0) } ?? 0 }
        let least = direction.rules.lengths.videoWindow
        func short(_ selection: MontageDirection.Selection) -> Bool { selection.kind == "VIDEO" && seconds(selection) < least }
        var result = direction, notes: [String] = []
        /// The label with its Event: a VIDEO of one Event named without it shows that one.
        func shown(_ selection: MontageDirection.Selection) -> String {
            guard selection.kind == "VIDEO", selection.eventID == nil, let events = library[selection.mediaID]?.eventBindings.keys, events.count == 1 else { return label(selection) }
            return selection.mediaID + ":" + events.first!
        }
        var taken = Set(direction.scenes.flatMap(\.selections).filter { !short($0) }.map(shown))
        for (s, scene) in direction.scenes.enumerated() where scene.selections.contains(where: short) {
            result.scenes[s] = scene.with(scene.selections.compactMap { selection in
                if let named = selection.eventID, let events = library[selection.mediaID]?.eventBindings, !events.isEmpty, events[named] == nil {
                    let own = events.keys.sorted().map { MontageDirection.Selection(mediaID: selection.mediaID, kind: "VIDEO", eventID: $0) }
                        .filter { event in direction.dropped?.contains { names($0, event) } != true }
                    guard direction.dropped?.contains(label(selection)) != true, let longest = own.map(seconds).max(), longest > 0,
                          let best = own.first(where: { seconds($0) == longest }) else {
                        notes.append("VIDEO segment: \(label(selection)) skipped, no such Event")
                        return nil
                    }
                    let repeated = !taken.insert(label(best)).inserted
                    notes.append("VIDEO segment: \(label(selection)) → \(label(best)), " + (repeated ? "already in the film, skipped" : "\(String(format: "%.2f", longest)) s, the longest of \(events.count) Events"))
                    // The hero is that segment now, unless it has a role of its own.
                    if result.heroes?.contains(where: { $0.id != label(selection) && names($0.id, best) }) == true { result.heroes?.removeAll { $0.id == label(selection) } }
                    result.heroes = result.heroes?.map { $0.id == label(selection) ? .init(id: label(best), role: $0.role) : $0 }
                    return repeated ? nil : best
                }
                guard short(selection), let events = library[selection.mediaID]?.eventBindings.keys.sorted() else { return selection }
                let free = events.map { MontageDirection.Selection(mediaID: selection.mediaID, kind: "VIDEO", eventID: $0) }
                    .filter { event in !taken.contains(label(event)) && direction.dropped?.contains { names($0, event) } != true }
                guard let longest = free.map(seconds).max(), longest > seconds(selection), let best = free.first(where: { seconds($0) == longest }) else { return selection }
                taken.insert(label(best))
                notes.append("VIDEO segment: \(label(selection)) → \(label(best)), \(String(format: "%.2f", longest)) s, the longest of \(events.count) Events")
                result.heroes = result.heroes?.map { hero in hero.id == label(selection) ? .init(id: label(best), role: hero.role) : hero }
                return best
            })
        }
        return (rebuilt(result, selections: result.scenes.map(\.selections)), notes)
    }
    static func window(of selection: MontageDirection.Selection, media: MontageEvidence.Media) -> Double? {
        guard media.kind == "VIDEO", let window = try? MontageVideoTrimPolicy.choose(selection, media: media, seconds: media.duration ?? 0) else { return nil }
        return window.sourceEnd - window.sourceStart
    }
    /// Units of the library a film with `rules` can use (`usable`): every PHOTO, every VIDEO Event (a VIDEO without Events once) long enough.
    static func units(_ media: [MontageEvidence.Media], rules: MontageTemplate) -> [String] {
        media.flatMap { media -> [String] in
            guard media.kind == "VIDEO" else { return media.kind == "PHOTO" ? [media.alias] : [] }
            let events: [String?] = media.eventBindings.isEmpty ? [nil] : media.eventBindings.keys.sorted()
            return events.map { MontageDirection.Selection(mediaID: media.alias, kind: "VIDEO", eventID: $0) }
                .filter { (window(of: $0, media: media) ?? 0) >= rules.lengths.videoWindow }.map(label)
        }
    }
    static func windowKey(_ selection: MontageDirection.Selection) -> String { selection.mediaID + "#" + (selection.eventID ?? "") }

    /// The removal rule of `selecting` down to `count` materials (scenes stay in place, possibly empty). Chapters are kept:
    /// a HERO is never removed and every scene keeps a material of its own — a PEAK hero, an OPEN / CLOSE hero already at
    /// its film edge, else one non-hero (an OPEN / CLOSE hero elsewhere moves to the edge, `placingHeroes`). When these
    /// minimums exceed `count`, scenes with heroes stay and whole scenes without heroes leave, spread evenly over the film.
    /// Then one material at a time leaves the scene with most materials; inside a scene first a VIDEO whose Event window is
    /// shorter than the shot length the arc needs at its position (the largest shortfall first), then a PHOTO nearest the
    /// scene centre (one that is neither first nor last before an edge one), then a VIDEO the same way; among scenes of
    /// equal size the one whose candidate comes first by that order, then the earlier scene.
    static func reducing(_ direction: MontageDirection, to count: Int, film: Double, windows: [String: Double]) -> ([[MontageDirection.Selection]], [String]) {
        var selections = direction.scenes.map(\.selections), notes: [String] = []
        let order = Array(selections.joined())
        func hero(_ selection: MontageDirection.Selection) -> Bool { role(selection, heroes: direction.heroes) != nil }
        // A hero that stays in its scene: PEAK, or OPEN / CLOSE already first / last of the film.
        func staying(_ selection: MontageDirection.Selection) -> Bool {
            switch role(selection, heroes: direction.heroes) {
            case "OPEN": selection == order.first
            case "CLOSE": selection == order.last
            case nil: false
            default: true
            }
        }
        func own(_ scene: [MontageDirection.Selection]) -> Int { scene.contains(where: staying) ? 0 : min(1, scene.filter { !hero($0) }.count) }
        let minimum = selections.reduce(0) { $0 + $1.filter(hero).count + own($1) }
        let plain = selections.indices.filter { !selections[$0].isEmpty && !selections[$0].contains(where: hero) }
        let leaving = min(plain.count, max(0, minimum - count))
        for j in 0..<leaving {
            let s = plain[Int((Double(j) + 0.5) * Double(plain.count) / Double(leaving))]
            for selection in selections[s] {
                notes.append("Scene material removed: сцена \(direction.scenes[s].id), \(label(selection)), сцена без героев не помещается: N = \(count) для T = \(String(format: "%g", film)) с")
            }
            selections[s] = []
            notes.append("Scene removed: сцена \(direction.scenes[s].id), сцен больше, чем кадров")
        }
        while selections.reduce(0, { $0 + $1.count }) > count {
            // Length the arc would give each remaining position once `count` positions fill T: arc shape × (T / count) / its mean.
            let arc = shape(Array(repeating: Slot(), count: selections.joined().count), tempo: direction.tempo, rules: direction.rules), scale = arc.isEmpty ? 1 : film / Double(count) / (arc.reduce(0, +) / Double(arc.count))
            var position = 0
            var best: (key: [Double], scene: Int, index: Int)?
            for (s, scene) in selections.enumerated() {
                for (k, selection) in scene.enumerated() {
                    defer { position += 1 }
                    if hero(selection) || scene.filter({ !hero($0) }).count <= own(scene) { continue }
                    let edge = k == 0 || k == scene.count-1
                    let rank: Double = (selection.kind == "VIDEO" ? 3 : 1) + (edge ? 1 : 0)
                    var key: [Double] = [-Double(scene.count), rank, abs(Double(k) - Double(scene.count-1) / 2), Double(s), Double(k)]
                    if selection.kind == "VIDEO", let window = windows[windowKey(selection)], window < arc[position] * scale - 1e-9 {
                        key = [-Double(scene.count), 0, window - arc[position] * scale, Double(s), Double(k)]
                    }
                    if best.map({ key.lexicographicallyPrecedes($0.key) }) ?? true { best = (key, s, k) }
                }
            }
            guard let best else { break }
            let removed = selections[best.scene].remove(at: best.index)
            notes.append("Scene material removed: сцена \(direction.scenes[best.scene].id), \(label(removed)), лишний материал: N = \(count) для T = \(String(format: "%g", film)) с")
        }
        return (selections, notes)
    }

    /// The film's first and last positions are not shorter than `edgeSeconds`: a VIDEO whose Event window is shorter
    /// does not stay there — the nearest PHOTO from that end (in film order, so the same scene first) and the VIDEO
    /// swap places. Without any PHOTO the VIDEO stays; an OPEN / CLOSE hero neither leaves nor takes an edge. Returns observe notes.
    static func placingEdges(_ selections: inout [[MontageDirection.Selection]], scenes: [MontageDirection.Scene], windows: [String: Double],
                             heroes: [MontageDirection.Hero]? = nil, rules: MontageTemplate = .cinema) -> [String] {
        var notes: [String] = []
        let order = selections.indices.flatMap { s in selections[s].indices.map { (scene: s, index: $0) } }
        guard order.count > 1 else { return [] }
        func fixed(_ selection: MontageDirection.Selection) -> Bool { ["OPEN", "CLOSE"].contains(role(selection, heroes: heroes)) }
        for edge in [0, order.count - 1] {
            let edgeSeconds = edge == 0 ? rules.lengths.opening : rules.lengths.closing
            let at = order[edge], video = selections[at.scene][at.index]
            guard video.kind == "VIDEO", !fixed(video), let window = windows[windowKey(video)], window < edgeSeconds - 1e-9 else { continue }
            let candidates = edge == 0 ? Array(order.dropFirst()) : Array(order.dropLast().reversed())
            guard let other = candidates.first(where: { selections[$0.scene][$0.index].kind == "PHOTO" && !fixed(selections[$0.scene][$0.index]) }) else { continue }
            let photo = selections[other.scene][other.index]
            selections[at.scene][at.index] = photo
            selections[other.scene][other.index] = video
            notes.append("Edge material swapped: \(edge == 0 ? "первый" : "последний") кадр фильма — PHOTO \(photo.mediaID) вместо VIDEO \(video.mediaID) (окно Event \(String(format: "%.2f", window)) с < \(String(format: "%g", edgeSeconds)) с), VIDEO сдвинут внутрь: сцена \(scenes[other.scene].id)")
        }
        return notes
    }

    /// The OPEN hero becomes the film's first material (first scene), the CLOSE hero its last (last scene); a VIDEO
    /// whose Event window is shorter than `edgeSeconds` stays where it is. A scene left empty is removed later.
    static func placingHeroes(_ selections: inout [[MontageDirection.Selection]], scenes: [MontageDirection.Scene],
                              heroes: [MontageDirection.Hero]?, windows: [String: Double], rules: MontageTemplate = .cinema) -> [String] {
        var notes: [String] = []
        for (role, opening) in [("OPEN", true), ("CLOSE", false)] {
            let edgeSeconds = opening ? rules.lengths.opening : rules.lengths.closing
            guard let hero = heroes?.first(where: { $0.role == role }),
                  let s = selections.indices.first(where: { selections[$0].contains { names(hero.id, $0) } }),
                  let k = selections[s].firstIndex(where: { names(hero.id, $0) }) else { continue }
            let selection = selections[s][k]
            let order = Array(selections.joined())
            guard (opening ? order.first : order.last) != selection else { continue }
            if selection.kind == "VIDEO", let window = windows[windowKey(selection)], window < edgeSeconds - 1e-9 {
                notes.append("Hero kept in place: \(role) \(label(selection)), окно Event \(String(format: "%.2f", window)) с < \(String(format: "%g", edgeSeconds)) с")
                continue
            }
            selections[s].remove(at: k)
            if opening, let first = selections.firstIndex(where: { !$0.isEmpty }) { selections[first].insert(selection, at: 0) }
            else if !opening, let last = selections.lastIndex(where: { !$0.isEmpty }) { selections[last].append(selection) }
            else { selections[s].insert(selection, at: k) }
            notes.append("Hero placed: \(role) \(label(selection)) — \(opening ? "первый" : "последний") кадр фильма (была сцена \(scenes[s].id))")
        }
        return notes
    }

    /// `rules.peak.at`: the PEAK hero goes to its place in the film, into the chapter that is there; the edges stay.
    static func placingPeak(_ selections: inout [[MontageDirection.Selection]], _ base: MontageDirection) -> [String] {
        let order = Array(selections.joined())
        guard let share = base.rules.peak.at, order.count > 3, let from = order.firstIndex(where: { role($0, heroes: base.heroes) == "PEAK" }) else { return [] }
        let place = min(order.count - 2, max(1, Int((share * Double(order.count)).rounded())))
        guard from != place, from != 0, from != order.count - 1 else { return [] }
        for s in selections.indices { selections[s].removeAll { $0 == order[from] } }
        var before = 0
        for s in selections.indices where !selections[s].isEmpty {
            // Between two chapters it closes the earlier one.
            if place <= before + selections[s].count {
                selections[s].insert(order[from], at: place - before)
                return ["Hero placed: PEAK \(label(order[from])) — кадр \(place + 1) из \(order.count) (был \(from + 1))"]
            }
            before += selections[s].count
        }
        return []
    }

    /// At most two PHOTO in a row inside a scene: while a scene has three or more PHOTO in a row and a VIDEO of the
    /// same scene can stand between them, the VIDEO nearest the third PHOTO of the first such series that can be fixed
    /// (earlier on a tie) moves right before that PHOTO, if this lowers the scene's PHOTO excess (Σ series length − 2).
    /// OPEN / CLOSE heroes keep their place; nothing moves between scenes.
    static func breakingPhotoRuns(_ selections: inout [[MontageDirection.Selection]], scenes: [MontageDirection.Scene],
                                  heroes: [MontageDirection.Hero]?) -> [String] {
        var notes: [String] = []
        func excess(_ list: [MontageDirection.Selection]) -> Int {
            var run = 0, total = 0
            for item in list { run = item.kind == "PHOTO" ? run + 1 : 0; if run > 2 { total += 1 } }
            return total
        }
        func thirds(_ list: [MontageDirection.Selection]) -> [Int] {
            var run = 0, result: [Int] = []
            for (k, item) in list.enumerated() { run = item.kind == "PHOTO" ? run + 1 : 0; if run == 3 { result.append(k) } }
            return result
        }
        for s in selections.indices {
            var list = selections[s]
            let fixed = list.indices.filter { ["OPEN", "CLOSE"].contains(role(list[$0], heroes: heroes)) }.map { ($0, list[$0]) }
            moving: while true {
                for third in thirds(list) {
                    let videos = list.indices.filter { index in list[index].kind == "VIDEO" && !fixed.contains { $0.0 == index } }
                    for v in videos.sorted(by: { abs($0 - third) == abs($1 - third) ? $0 < $1 : abs($0 - third) < abs($1 - third) }) {
                        var trial = list
                        let video = trial.remove(at: v)
                        trial.insert(video, at: v < third ? third - 1 : third)
                        guard fixed.allSatisfy({ trial[$0.0] == $0.1 }), excess(trial) < excess(list) else { continue }
                        notes.append("PHOTO series broken: сцена \(scenes[s].id), VIDEO \(label(video)) перед PHOTO \(label(list[third]))")
                        list = trial
                        continue moving
                    }
                }
                break
            }
            selections[s] = list
        }
        return notes
    }

    /// Exact timing of one scene: 30 Hz frames, VIDEO Trims chosen for their arc length, TimingSolver report.
    struct Scene {
        let trims: [MontagePlan.Trim?]
        let timing: MontageTimingPolicy.Resolution
    }

    /// Timing of every scene of a `filmTiming` direction, from its selections and the recorded T only (scene
    /// budgets are outputs). A VIDEO takes the Trim MontageVideoTrimPolicy chooses for its arc length and the 30 Hz
    /// frames of that window (MontageTimingPolicy.videoScreenFrames, nearest to the window); PHOTO share the rest.
    /// With `music.layoutRevision` the lengths come from the track (`TrackLayout.cutting`; the arc when it does not fit);
    /// with the `snapRevision` of earlier plans the arc joints move to the beat grid (`snapping`). Both before the Trim
    /// choice; each PHOTO then ends on the frame of its joint (`snappedFrames`). `notes` gets the track cut / beat snap log.
    static func scenes(_ direction: MontageDirection, library: [String: MontageEvidence.Media],
                       notes: ((String) -> Void)? = nil) throws -> [Scene] {
        guard let film = direction.filmTiming, film.revision == revision else { throw MontageEngineError.invalid("Unknown film timing revision") }
        let members = direction.scenes.flatMap { $0.selections }
        let heroes = members.map { role($0, heroes: direction.heroes) }
        let media = try members.map { selection in
            guard let source = library[selection.mediaID], source.kind == selection.kind else {
                throw MontageEngineError.invalid("Missing or wrong source kind: \(selection.mediaID)")
            }
            return source
        }
        let own = try members.indices.map { i -> Slot in
            guard media[i].kind == "VIDEO" else {
                guard let group = direction.panels?.first(where: { i >= $0.first && i < $0.first + $0.count }), let rule = direction.rules(of: group) else { return Slot(hero: heroes[i]) }
                return i - group.first < group.count - 1 ? Slot(factor: rule.joining, shortest: rule.shortest) : Slot(factor: rule.holding)
            }
            let window = try MontageVideoTrimPolicy.choose(members[i], media: media[i], seconds: media[i].duration ?? 0)
            return Slot(videoWindow: min(direction.rules.lengths.videoLongest, window.sourceEnd - window.sourceStart), hero: heroes[i])
        }
        let slots = passingPeaks(own, chapters: direction.scenes.map(\.selections.count), rules: direction.rules)
        // Earlier plans: positions that dropped out keep their place in the arc (window 0 drops out) and give their time to the neighbours.
        let removed = film.removed ?? []
        guard zip(removed, removed.dropFirst()).allSatisfy({ $0.position < $1.position }),
              removed.allSatisfy({ $0.position >= 0 && $0.position < members.count + removed.count }) else {
            throw MontageEngineError.invalid("Invalid removed film positions")
        }
        var all = slots
        for entry in removed { all.insert(Slot(videoWindow: 0), at: entry.position) }
        let placeholders = Set(removed.map(\.position))
        var seconds: [Double] = []
        var snapped = false, cut = false
        if let lengths = film.lengths {
            guard lengths.count == members.count, lengths.allSatisfy({ $0.isFinite && $0 > 0 }) else { throw MontageEngineError.invalid("Invalid lengths of an edited film") }
            seconds = lengths; cut = true
        } else if direction.music?.layoutRevision != nil {
            let result = TrackLayout.cutting(direction, slots: slots, film: film.requestedSeconds)
            result.notes.forEach { notes?($0) }
            if let lengths = result.lengths {
                seconds = lengths; cut = true
                // The last beat of the music rings out under the last shot.
                seconds[seconds.count - 1] += direction.music?.ending?.tail ?? 0
            }
        }
        if !cut {
            let arc = self.seconds(all, filmSeconds: film.requestedSeconds, tempo: direction.tempo, rules: direction.rules)
            seconds = all.indices.filter { !placeholders.contains($0) }.map { arc[$0] }
            if let music = direction.music, let snap = music.snapRevision {
                guard snap == snapRevision else { throw MontageEngineError.invalid("Unknown beat snap revision") }
                let result = snapping(seconds, slots: slots, tempo: direction.tempo, music: music)
                seconds = result.seconds
                snapped = result.reliable
                result.notes.forEach { notes?($0) }
            }
        }
        func screenFrames(_ trim: MontagePlan.Trim) -> Int {
            let range = MontageTimingPolicy.videoScreenFrames(trim)
            return min(range.upperBound, max(range.lowerBound, Int(((trim.sourceEnd - trim.sourceStart) * 30).rounded())))
        }
        // With `cutsOnBeats` a VIDEO aims at its own joint, not at its length: the frames a Trim falls short of (it ends on
        // a source frame) neither add up from VIDEO to VIDEO nor stay, when its window has a longer Trim nearer the joint.
        let aims = cut && direction.rules.rhythm.cutsOnBeats
        var screen = 0, planned = 0.0
        let trims = try members.indices.map { i -> MontagePlan.Trim? in
            planned += seconds[i]
            guard media[i].kind == "VIDEO" else { screen = max(screen + 1, Int((planned * 30).rounded())); return nil }
            guard aims else { return try MontageVideoTrimPolicy.choose(members[i], media: media[i], seconds: seconds[i]) }
            let wanted = max(seconds[i] * 0.8, planned - Double(screen) / 30), goal = Int((wanted * 30).rounded())
            var best = try MontageVideoTrimPolicy.choose(members[i], media: media[i], seconds: wanted), short = goal - screenFrames(best)
            if short > 0, let longer = try? MontageVideoTrimPolicy.choose(members[i], media: media[i], seconds: wanted + Double(short) / 30),
               abs(goal - screenFrames(longer)) < short { best = longer; short = goal - screenFrames(longer) }
            screen += goal - short
            return best
        }
        let fixed = trims.map { $0.map(screenFrames) }
        let frames = snapped || cut ? snappedFrames(seconds, fixed: fixed) : self.frames(seconds, fixed: fixed)
        var result: [Scene] = [], offset = 0
        for scene in direction.scenes {
            let range = offset..<(offset + scene.selections.count)
            offset = range.upperBound
            let total = Double(range.reduce(0) { $0 + frames[$1] }) / 30
            var clock = 0.0
            let shots = range.map { i -> TimingSolver.Shot in
                let k = i - range.lowerBound, duration = Double(frames[i]) / 30, t = (Double(i) + 0.5) / Double(members.count)
                defer { clock += duration }
                return .init(position: k+1, parserNumber: k+1, mediaID: "m\(k+1)", mediaType: members[i].kind,
                    trim: trims[i].map { .init(raw: "Swift selected Event Trim", start: $0.sourceStart, end: $0.sourceEnd) },
                    actIndex: 0, sceneIndex: nil, actTargetSeconds: total, weight: 1,
                    reasons: [.init(origin: "film", detail: cut ? "Track cut (\(TrackLayout.revision)): film position \(i+1)/\(members.count), length \(String(format: "%.3f", seconds[i]))s (TEMPO \(direction.tempo ?? defaultTempo)\(heroes[i].map { ", HERO " + $0 } ?? ""))\(slots[i].videoWindow.map { ", Event window \(String(format: "%.3f", $0))s" } ?? "")" : "CLASSIC arc: film position \(i+1)/\(members.count), E=\(String(format: "%.3f", energy(t))), arc length \(String(format: "%.3f", seconds[i]))s (TEMPO \(direction.tempo ?? defaultTempo) ×\(direction.rules.lengths.scale(direction.tempo).factor)\(heroes[i].map { ", HERO " + $0 } ?? ""))\(slots[i].videoWindow.map { ", Event window \(String(format: "%.3f", $0))s" } ?? "")", factor: 1)],
                    rhythmProfile: revision, speed: members[i].kind == "VIDEO" ? .realTime : nil, naturalDuration: seconds[i],
                    duration: duration, start: clock, end: clock + duration)
            }
            result.append(.init(trims: Array(trims[range]), timing: .init(frames: Array(frames[range]), result: .init(
                shots: shots, boundaries: [], acts: [.init(actIndex: 0, targetSeconds: total, actualSeconds: total, deviation: 0)],
                targetSeconds: total, totalSeconds: total, overlapSeconds: 0, deviation: 0, diagnostics: [], transitionClock: "inShot"))))
        }
        return result
    }

    /// Scene budgets of a `filmTiming` direction: Σ frames / 30 of its `scenes`; `notes` gets the beat snap log.
    static func assigning(_ direction: MontageDirection, library: [String: MontageEvidence.Media],
                          notes: ((String) -> Void)? = nil) throws -> MontageDirection {
        let (result, timings) = try endingOnPhrase(direction, library: library, notes: notes)
        return budgeted(result, timings)
    }
    /// A film cut by the arc may come out shorter than its T (few materials, short VIDEO Trims) and would then end inside a
    /// phrase of the music: T moves until the film ends at the last phrase end it reaches.
    private static func endingOnPhrase(_ direction: MontageDirection, library: [String: MontageEvidence.Media],
                                       notes: ((String) -> Void)?) throws -> (MontageDirection, [Scene]) {
        func length(_ timings: [Scene]) -> Double { Double(timings.reduce(0) { $0 + $1.timing.frames.reduce(0, +) }) / 30 }
        let first = try scenes(direction, library: library, notes: notes), total = length(first)
        guard let music = direction.music, let ending = music.ending, music.layoutRevision == nil, let film = direction.filmTiming, film.lengths == nil,
              ending.style != .native || total < ending.soundEnd - 0.05,
              let end = music.phrases?.last(where: { $0 <= total + 0.1 && $0 >= total / 2 }), abs(end - total) > 0.1 else { return (direction, first) }
        // A film is never longer than its T: the T sought lies between the phrase end and the first T.
        var best = (direction, first), low = end, high = max(end, film.requestedSeconds)
        for step in 0..<10 {
            let wanted = step == 0 ? low : (low + high) / 2
            var next = direction
            next.filmTiming = .init(revision: film.revision, requestedSeconds: wanted, removed: film.removed)
            next.music?.ending?.style = .fade
            let timings = try scenes(next, library: library)
            if abs(length(timings) - end) < abs(length(best.1) - end) { best = (next, timings) }
            if abs(length(timings) - end) <= 1.0 / 30 { break }
            if length(timings) < end { low = wanted } else { high = wanted }
        }
        notes?("Music: the film of \(String(format: "%.2f", total)) s ends at the phrase end \(String(format: "%.2f", end)) s")
        return best
    }
    private static func budgeted(_ direction: MontageDirection, _ timings: [Scene]) -> MontageDirection {
        var result = direction
        result.scenes = zip(direction.scenes, timings).map { scene, timing in
            .init(id: scene.id, title: scene.title, seconds: Double(timing.timing.frames.reduce(0, +)) / 30, mood: scene.mood,
                  selections: scene.selections)
        }
        return result
    }

    // MARK: Beat snap (music)

    static let snapRevision = "beat-snap-1"

    /// Grid nodes in film seconds for the joints: every q-th beat, q by TEMPO and beat period — FAST 1 (period ≥ 0.35 s)
    /// else 2, MODERATE 2 (2 periods ≥ 0.8 s) else 4, SLOW 4 (4 periods ≥ 1.6 s) else 8. Bar starts are the beats nearest
    /// the bars (within half a beat). q = 1: every beat; q = 2: beats at an even count from their bar start (before the
    /// first bar: from it backwards); q ≥ 4: every ⌈q / beats per bar⌉-th bar start (median beats per bar, 4 without
    /// two bars) from the first bar of the film. No bars: every q-th beat from the first. No BPM or beats: no grid.
    static func beatGrid(_ music: MontageDirection.Music, tempo: String?) -> (q: Int, nodes: [Double]) {
        guard let bpm = music.beatsPerMinute, bpm.isFinite, bpm > 0, !music.beats.isEmpty else { return (0, []) }
        let period = 60 / bpm, beats = music.beats
        let q = switch tempo.flatMap(tempoKey) ?? defaultTempo {
        case "FAST": period >= 0.35 ? 1 : 2
        case "SLOW": 4 * period >= 1.6 ? 4 : 8
        default: 2 * period >= 0.8 ? 2 : 4
        }
        if q == 1 { return (q, beats) }
        var barBeats: [Int] = []
        for bar in music.bars {
            guard let i = beats.indices.min(by: { abs(beats[$0] - bar) < abs(beats[$1] - bar) }), abs(beats[i] - bar) <= period / 2,
                  i > (barBeats.last ?? -1) else { continue }
            barBeats.append(i)
        }
        guard let first = barBeats.first else { return (q, stride(from: 0, to: beats.count, by: q).map { beats[$0] }) }
        if q == 2 {
            return (q, beats.indices.filter { i in
                let count = barBeats.last(where: { $0 <= i }).map { i - $0 } ?? first - i
                return count % 2 == 0
            }.map { beats[$0] })
        }
        let spans = zip(barBeats, barBeats.dropFirst()).map { $1 - $0 }.sorted()
        let perBar = spans.isEmpty ? 4 : spans[spans.count / 2]
        let step = max(1, Int((Double(q) / Double(max(1, perBar))).rounded(.up)))
        return (q, stride(from: 0, to: barBeats.count, by: step).map { beats[barBeats[$0]] })
    }

    /// Joints to the beat grid, left to right, before the Trim choice. Rhythm unreliable (no BPM, or fewer than
    /// max(8, 0.8 × T × BPM / 60) beats inside the film) → nothing moves. A joint moves to its nearest grid node; if that
    /// breaks a rule, to the next nearest (either side); if that breaks one too, it stays. After a move both shots of the
    /// joint keep every rule: length ≥ max(1 s, TEMPO floor), the film's first and last shot ≥ `edgeSeconds`, a VIDEO
    /// within its Event window, a PEAK hero not shorter than before and within `peakSeconds`, neighbours (pairs around the
    /// joint) within `neighbourRatio` except a rise right after a fast series and a pair with a PEAK hero. A rule a shot
    /// already broke before the move must not get worse. T does not change.
    static func snapping(_ seconds: [Double], slots: [Slot], tempo: String?, music: MontageDirection.Music)
        -> (seconds: [Double], reliable: Bool, notes: [String]) {
        let n = seconds.count, film = seconds.reduce(0, +)
        let grid = beatGrid(music, tempo: tempo)
        let inFilm = music.beats.filter { $0 <= film + 1e-9 }.count
        guard n > 1, let bpm = music.beatsPerMinute, Double(inFilm) >= max(8, 0.8 * film * bpm / 60), !grid.nodes.isEmpty else {
            return (seconds, false, ["Beat snap: rhythm unreliable (BPM \(music.beatsPerMinute.map { String(format: "%.1f", $0) } ?? "none"), \(inFilm) beats in \(String(format: "%.2f", film)) с), no joint moved"])
        }
        let lengthRules = MontageTemplate.cinema.lengths, neighbourRatio = lengthRules.neighbourRatio, edgeSeconds = lengthRules.opening
        let peakSeconds = MontageTemplate.cinema.peak.seconds, minimum = max(1, lengthRules.scale(tempo).floor), eps = 1e-9
        func format(_ value: Double) -> String { String(format: "%.2f", value) }
        func afterFastSeries(_ lengths: [Double], _ i: Int) -> Bool { lengthRules.isAfterFastSeries(lengths, i) }
        func ratio(_ lengths: [Double], _ a: Int) -> Double {
            let x = lengths[a], y = lengths[a+1]
            if slots[a].hero == "PEAK" || slots[a+1].hero == "PEAK" { return 1 }
            if y > x * neighbourRatio, afterFastSeries(lengths, a+1) { return 1 }
            return max(x, y) / max(min(x, y), eps)
        }
        /// First rule the move breaks; nil: allowed.
        func broken(_ next: [Double], _ now: [Double], joint j: Int) -> String? {
            for i in [j-1, j] {
                if next[i] < minimum - eps, next[i] < now[i] - eps { return "shot \(i+1) < \(format(minimum)) с" }
                if i == 0 || i == n-1, next[i] < edgeSeconds - eps, next[i] < now[i] - eps { return "edge shot \(i+1) < \(format(edgeSeconds)) с" }
                if let window = slots[i].videoWindow, next[i] > window + eps, next[i] > now[i] + eps { return "VIDEO \(i+1) beyond its Event window \(format(window)) с" }
                if slots[i].hero == "PEAK" {
                    if next[i] < now[i] - eps { return "PEAK hero \(i+1) shorter" }
                    if next[i] > peakSeconds.upperBound + eps, next[i] > now[i] + eps { return "PEAK hero \(i+1) > \(format(peakSeconds.upperBound)) с" }
                }
            }
            for a in [j-2, j-1, j] where a >= 0 && a+1 < n {
                let after = ratio(next, a), before = ratio(now, a)
                if after > neighbourRatio + eps, after > before + eps { return "shots \(a+1)|\(a+2) > \(neighbourRatio)×" }
            }
            return nil
        }
        var lengths = seconds, notes: [String] = [], moved = 0, onGrid = 0
        var boundary = 0.0
        for j in 1..<n {
            boundary += lengths[j-1]
            let order = grid.nodes.sorted { abs($0 - boundary) == abs($1 - boundary) ? $0 < $1 : abs($0 - boundary) < abs($1 - boundary) }
            if let nearest = order.first, abs(nearest - boundary) < 0.5 / 30 { onGrid += 1; continue }
            var reasons: [String] = []
            for node in order.prefix(2) {
                var next = lengths
                next[j-1] += node - boundary
                next[j] -= node - boundary
                if let reason = broken(next, lengths, joint: j) { reasons.append("\(format(node)) с: \(reason)"); continue }
                lengths = next
                boundary = node
                moved += 1
                onGrid += 1
                reasons = []
                break
            }
            if !reasons.isEmpty { notes.append("Beat snap: joint \(j) (shots \(j)|\(j+1)) kept at \(format(boundary)) с (\(reasons.joined(separator: "; ")))") }
        }
        notes.insert("Beat snap: q = \(grid.q) beats, \(onGrid) of \(n-1) joints on the grid, \(moved) moved", at: 0)
        return (lengths, true, notes)
    }

    /// 30 Hz frames after a beat snap: a VIDEO keeps the frames of its Trim; every other shot ends on the frame of its
    /// joint (round(Σ seconds × 30)), so the drift of a VIDEO goes to the next PHOTO; at least one frame, 0 s stays 0.
    static func snappedFrames(_ seconds: [Double], fixed: [Int?]) -> [Int] {
        var result: [Int] = [], clock = 0, sum = 0.0
        for i in seconds.indices {
            sum += seconds[i]
            let frames = fixed[i] ?? (seconds[i] > 0 ? max(1, Int((sum * 30).rounded()) - clock) : 0)
            result.append(frames)
            clock += frames
        }
        return result
    }

    /// Joints of a film-timing plan (plan and validate), frames per incoming shot, by `rules.joints`: a dissolve only
    /// between two shots of at least `minimumSeconds` (where a scene ends, with `betweenScenesOnly`), at most `maximum`
    /// and `share` of the joints, never out of a VIDEO without `fromVideo`, unless it `continues` under the dissolve — scene ends first, then those with the longest neighbours (sum of both, earlier on a tie); 0 = cut. The final
    /// fade-out is separate. A dissolve takes at most a quarter of either shot.
    static func joints(_ shots: [MontagePlan.Shot], rules: MontageTemplate = .cinema, continues: (MontagePlan.Shot) -> Bool = { _ in false }) -> [Int] {
        let rules = rules.joints
        func length(_ i: Int) -> Int { shots[i].endFrame - shots[i].startFrame }
        let minimum = Int((rules.minimumSeconds * 30).rounded())
        let limit = min(rules.maximum, Int(Double(max(0, shots.count - 1)) * rules.share))
        let candidates = shots.indices.dropFirst().filter {
            (!rules.betweenScenesOnly || shots[$0].sceneID != shots[$0-1].sceneID) && min(length($0-1), length($0)) >= minimum
                && (rules.fromVideo || shots[$0-1].selection.kind == "PHOTO" || rules.continuesVideo && continues(shots[$0-1])) && (shots[$0].panels?.count ?? 1) == 1
        }
        func sceneEnds(_ i: Int) -> Bool { shots[i].sceneID != shots[i-1].sceneID }
        let chosen = Set(candidates.sorted { a, b in
            if sceneEnds(a) != sceneEnds(b) { return sceneEnds(a) }
            let x = length(a-1) + length(a), y = length(b-1) + length(b)
            return x == y ? a < b : x > y
        }.prefix(limit))
        return shots.indices.map { chosen.contains($0) ? min(rules.dissolveFrames, length($0-1) / 4, length($0) / 4) : 0 }
    }
}

nonisolated extension MontageTemplate.Lengths {
    /// Position `i` follows a series of `fastSeriesCount` positions shorter than `fastSeriesSeconds`.
    func isAfterFastSeries(_ lengths: [Double], _ i: Int) -> Bool {
        i >= fastSeriesCount && lengths[(i-fastSeriesCount)..<i].allSatisfy { $0 < fastSeriesSeconds }
    }
}
