import Foundation

/// Film cut to the track (music-v3, `track-layout-2`). `attach` projects the track's `MusicAnalysis` once into the plan's
/// `MontageDirection.Music` (bars, sections with energy zones, segment and phrase boundaries, film seconds: 0 = sourceStart);
/// `selecting` and `cutting` read only the plan, so validate repeats the cut. Every joint is a bar start (a half bar
/// inside a dense zone whose short step is ½ bar); a VIDEO shorter than its step ends on a beat inside its Event window.
/// Every zone boundary is a cut on its bar start: no shot crosses one.
/// Pure functions.
nonisolated enum TrackLayout {
    static let revision = "track-layout-2"
    /// Zone of a section, relative to the track's p90 per bar: quiet L < −4 LU or D < 0.4; dense L ≥ −1.5 LU and D ≥ 0.75.
    static let quietLoudness = -4.0, quietDrums = 0.4, denseLoudness = -1.5, denseDrums = 0.75
    /// Short-term loudness (3 s window) is taken as ending at its time, so a span reads it 1.5 s later.
    static let shortTermLag = 1.5

    /// Phase correction of the downbeat: (beats + ½·half) × beat period, applied to bars and structure (beats move only
    /// by a half). Plans carry it; there is no input yet, so it is always zero.
    struct DownbeatShift: Codable, Equatable, Sendable {
        var beats = 0
        var half = false
        static let zero = DownbeatShift()
        func seconds(period: Double) -> Double { (Double(beats) + (half ? 0.5 : 0)) * period }
    }

    /// One section of the track (a section shorter than two bars joins its neighbour) and its energy zone.
    /// `loudness` = mean short-term − track p90, LU; `drums` = mean drum activity / track p90.
    struct Zone: Codable, Equatable, Sendable {
        enum Kind: String, Codable, Sendable { case quiet, steady, dense }
        let start: Double
        let end: Double
        let kind: Kind
        let loudness: Double
        let drums: Double
    }

    // MARK: Analysis → plan

    struct Attached {
        let beats: [Double]
        let bars: [Double]
        let zones: [Zone]
        let segments: [Double]
        let phrases: [Double]
    }

    /// The layout in film seconds within [0, usable]: beats, bars, zones by section, segment and phrase boundaries.
    static func attach(_ analysis: MusicAnalysis, shift: DownbeatShift) -> Attached {
        let start = analysis.soundStart, usable = analysis.duration - start
        let period = analysis.beatsPerMinute.map { 60 / $0 } ?? 0
        let delta = shift.seconds(period: period)
        func film(_ times: [Double]) -> [Double] { times.filter { $0 >= start - 1e-9 }.map { max(0, $0 - start) }.filter { $0 <= usable } }
        func boundaries(_ ranges: [MusicAnalysis.Range]) -> [Double] {
            var result: [Double] = []
            for time in ranges.flatMap({ [$0.start, $0.end] }).map({ $0 + delta - start }).sorted()
                where time >= -1e-9 && time <= usable + 1e-9 {
                let value = min(usable, max(0, time))
                if let last = result.last, value - last < 1e-6 { continue }
                result.append(value)
            }
            return result
        }
        let bars = analysis.bars.map { $0 + delta }
        return Attached(beats: film(analysis.beats.map { $0 + (shift.half ? period / 2 : 0) }), bars: film(bars),
                        zones: zones(analysis, bars: bars, delta: delta), segments: boundaries(analysis.segments),
                        phrases: boundaries(analysis.phrases))
    }

    /// Zones by section: means of short-term loudness and drum activity over the section (inside the film) against their
    /// p90 over the bars of the track from its sound start. No bars or measurements: none.
    static func zones(_ analysis: MusicAnalysis, bars: [Double], delta: Double) -> [Zone] {
        let start = analysis.soundStart, usable = analysis.duration - start
        guard let bar = median(zip(bars, bars.dropFirst()).map { $1 - $0 }), bar > 0 else { return [] }
        let edges = bars.filter { $0 >= start - 0.05 } + [analysis.duration]
        var rows: [(loudness: Double, drums: Double)] = []
        for (a, b) in zip(edges, edges.dropFirst()) where b - a >= 0.5 * bar {
            rows.append((mean(analysis.shortTerm, a + shortTermLag, b + shortTermLag), mean(analysis.drumActivity, a, b)))
        }
        let loudness = rows.map(\.loudness).filter(\.isFinite), drums = rows.map(\.drums).filter(\.isFinite)
        guard !loudness.isEmpty, !drums.isEmpty else { return [] }
        let loudnessReference = percentile(loudness, 0.9), drumReference = max(1e-6, percentile(drums, 0.9))
        // Every section measured on its own; a section shorter than two bars then joins the next (the previous if last)
        // and the joined section keeps the zone of its longer part.
        var sections: [Zone] = analysis.sections.compactMap { section in
            let from = section.start + delta, to = section.end + delta
            guard to > start + 0.5 else { return nil }
            let l = mean(analysis.shortTerm, max(from, start) + shortTermLag, to + shortTermLag) - loudnessReference
            let d = mean(analysis.drumActivity, max(from, start), to) / drumReference
            let kind: Zone.Kind = !(l.isFinite && d.isFinite) || l < quietLoudness || d < quietDrums ? .quiet
                : l >= denseLoudness && d >= denseDrums ? .dense : .steady
            return Zone(start: max(0, from - start), end: min(usable, to - start), kind: kind,
                        loudness: l.isFinite ? l : -99, drums: d.isFinite ? d : 0)
        }.filter { $0.end > $0.start }
        var i = 0
        while i < sections.count, sections.count > 1 {
            guard sections[i].end - sections[i].start < 2 * bar - 1e-6 else { i += 1; continue }
            let k = i + 1 < sections.count ? i + 1 : i - 1
            let longer = sections[k].end - sections[k].start >= sections[i].end - sections[i].start ? sections[k] : sections[i]
            sections[k] = Zone(start: min(sections[i].start, sections[k].start), end: max(sections[i].end, sections[k].end),
                               kind: longer.kind, loudness: longer.loudness, drums: longer.drums)
            sections.remove(at: i)
        }
        return sections
    }

    static func mean(_ points: [MusicAnalysis.Point], _ from: Double, _ to: Double) -> Double {
        let values = points.lazy.filter { $0.time >= from && $0.time < to }.map(\.value)
        let count = values.count
        return count == 0 ? .nan : values.reduce(0, +) / Double(count)
    }
    /// Linear interpolation between the nearest ranks.
    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted(), k = Double(sorted.count - 1) * p
        let low = Int(k), high = min(low + 1, sorted.count - 1)
        return sorted[low] + (sorted[high] - sorted[low]) * (k - Double(low))
    }
    static func median(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.sorted()[values.count / 2]
    }

    // MARK: Plan → grid

    /// The track as the cut reads it. `flat`: fewer than two sections in the film or all of one zone — every step is steady.
    struct Grid {
        let period: Double
        let bar: Double
        let beats: [Double]
        /// Bar starts in film seconds.
        let bars: [Double]
        /// Bar starts after 0, and the half bars of dense zones whose short step is ½ bar.
        let points: [Double]
        let zones: [Zone]
        let segments: [Double]
        let phrases: [Double]
        /// No shot is shorter: max(1 s, TEMPO floor).
        let minimum: Double
        /// Steps, pattern and closing of the cut; TEMPO moves a zone's pair by `shift` levels.
        var rules: MontageTemplate
        let shift: Int
        /// Longest film: the usable track in whole frames minus one (VIDEO Trim calibration), at most `lengths.film`.
        let limit: Double
        let flat: Bool

        /// The most whole beats a VIDEO window holds, in seconds; a window under two beats stays as it is.
        func wholeBeats(_ window: Double) -> Double { window >= 2 * period ? ((window + 0.02) / period).rounded(.down) * period : window }
        func isBar(_ time: Double) -> Bool { bars.contains { abs($0 - time) < 1e-9 } }
        func zone(at time: Double) -> Zone? { zones.last { $0.start <= time + 1e-9 } ?? zones.first }
        func kind(at time: Double) -> Zone.Kind { flat ? .steady : zone(at: time)?.kind ?? .steady }

        /// Short and long step of a zone, seconds. Pairs at MODERATE: quiet 2 | 4 bars, steady 1 | 2, dense ½ | 1; half bars
        /// only in dense zones; a step shorter than `minimum` takes the next longer grid step. `denser`: levels below the pair.
        func steps(_ kind: Zone.Kind, denser: Int = 0) -> (short: Double, long: Double) {
            if rules.rhythm.stepsBySeconds {
                let seconds = rules.rhythm.levels.map { $0 * bar }
                let short = seconds.first { $0 >= minimum - 1e-9 } ?? seconds.last ?? bar
                return (short, max(short, seconds.last { $0 <= rules.rhythm.longest + 1e-9 } ?? short))
            }
            let levels = rules.rhythm.levels, step = kind == .quiet ? rules.rhythm.quiet : kind == .steady ? rules.rhythm.steady : rules.rhythm.dense
            let lowest = step.lowest
            var low = step.level + shift - denser, high = low + 1
            if low < lowest { low = lowest; high = lowest + 1 }
            if high > levels.count - 1 { high = levels.count - 1; low = min(low, high - 1) }
            func seconds(_ level: Int) -> Double {
                var level = level
                while levels[level] * bar < minimum - 1e-9, level < levels.count - 1 { level += 1 }
                while levels[level] * bar > rules.rhythm.longest + 1e-9, level > 0, levels[level - 1] * bar >= minimum - 1e-9 { level -= 1 }
                return levels[level] * bar
            }
            return (seconds(low), seconds(high))
        }

        /// Shot ends of a walk from 0: each shot takes its zone's step (`pattern` by its index in the zone run) and ends
        /// on the nearest grid point at least `minimum` later (the first at least `lengths.opening`); `count` shots or up to `until`.
        func walk(count: Int? = nil, until: Double? = nil, denser: Int = 0) -> [Double] {
            var ends: [Double] = [], time = 0.0, run: (kind: Zone.Kind?, index: Int) = (nil, 0)
            let pattern = rules.rhythm.pattern
            while count.map({ ends.count < $0 }) ?? true {
                let kind = kind(at: time)
                if kind != run.kind { run = (kind, 0) }
                let steps = steps(kind, denser: denser), length = steps.short + (steps.long - steps.short) * pattern[run.index % pattern.count]
                run.index += 1
                let lower = time + (ends.isEmpty ? max(minimum, rules.lengths.opening) : minimum) - 1e-9
                guard let next = points.filter({ $0 >= lower }).min(by: { abs($0 - time - length) < abs($1 - time - length) }),
                      until.map({ next <= $0 + 1e-9 }) ?? true else { break }
                ends.append(next)
                time = next
            }
            return ends
        }

        /// The last shot lasts at least `lengths.closing` and, with `closingPhrase`, its whole last phrase.
        func lastMinimum(film: Double) -> Double {
            max(rules.lengths.closing, rules.rhythm.closingPhrase ? film - (phrases.last { $0 < film - 1e-6 } ?? 0) : 0)
        }

        /// Shots of a film of `film` seconds at the zone steps (`denser`: one grid step denser, how many materials fit).
        func shotCount(film: Double, denser: Int = 0) -> Int {
            walk(until: film, denser: denser).filter { $0 <= film - lastMinimum(film: film) + 1e-9 }.count + 1
        }
    }

    /// The grid of the plan's music, or why the cut does not follow the track (path 1: the arc). `film`: zones count
    /// only inside [0, film].
    static func grid(_ music: MontageDirection.Music, tempo: String?, film: Double? = nil, rules: MontageTemplate = .cinema) -> (grid: Grid?, reason: String) {
        guard music.layoutRevision == revision else { return (nil, "no track layout") }
        guard let bpm = music.beatsPerMinute, bpm.isFinite, bpm > 0, let usable = music.usableSeconds else { return (nil, "BPM unknown") }
        guard MusicTrackAnalyzer.rhythmReliable(beats: music.beats, beatsPerMinute: bpm, start: 0, seconds: usable) else {
            return (nil, "rhythm unreliable (\(music.beats.count) beats in \(String(format: "%.1f", usable)) s at \(String(format: "%.1f", bpm)) BPM)")
        }
        let bars = music.bars
        guard bars.count >= 2, let bar = median(zip(bars, bars.dropFirst()).map { $1 - $0 }) else { return (nil, "fewer than two bars") }
        let perBar = zip(bars, bars.dropFirst()).map { a, b in music.beats.filter { $0 >= a - 1e-6 && $0 < b - 1e-6 }.count }
        guard median(perBar.map(Double.init)) == 4 else { return (nil, "\(Int(median(perBar.map(Double.init)) ?? 0)) beats per bar, not 4") }
        let zones = music.zones ?? [], phrases = music.phrases ?? []
        let limit = min(rules.lengths.film, (Double(Int((usable * 30).rounded(.down))) - 1) / 30)
        guard !zones.isEmpty, phrases.filter({ $0 <= limit + 1e-9 }).count >= 2 else { return (nil, "no whole phrase in the track") }
        let window = zones.filter { $0.start < (film ?? usable) - 1e-9 }
        let flat = window.count < 2 || Set(window.map(\.kind)).count < 2
        let minimum = max(rules.rhythm.minimum, rules.lengths.scale(tempo).floor)
        let shift = rules.rhythm.shift(tempo)
        var grid = Grid(period: 60 / bpm, bar: bar, beats: music.beats, bars: bars, points: [], zones: zones, segments: music.segments ?? [],
                        phrases: phrases, minimum: minimum, rules: rules, shift: shift, limit: limit, flat: flat)
        var points = bars.filter { $0 > 1e-6 }
        for (a, b) in zip(bars, bars.dropFirst()) {
            // A zone whose steps are not whole bars also cuts inside them: on every half, with quarter or shared steps on every beat.
            let steps = grid.steps(grid.kind(at: (a + b) / 2)), parts = [steps.short, steps.long].map { $0 / bar }
            let shared = rules.rhythm.pattern.contains { $0 != 0 && $0 != 1 }
            guard shared || parts.contains(where: { abs($0 - $0.rounded()) > 1e-6 }) else { continue }
            let count = !shared && parts.allSatisfy { abs($0 * 2 - ($0 * 2).rounded()) < 1e-6 } ? 2 : 4
            for k in 1..<count {
                let inner = (a * Double(count - k) + b * Double(k)) / Double(count)
                let beat = music.beats.min { abs($0 - inner) < abs($1 - inner) }
                points.append(beat.map { abs($0 - inner) <= grid.period / 2 ? $0 : inner } ?? inner)
            }
        }
        grid = Grid(period: grid.period, bar: bar, beats: music.beats, bars: bars, points: points.sorted(), zones: zones, segments: grid.segments,
                    phrases: phrases, minimum: minimum, rules: rules, shift: shift, limit: limit, flat: flat)
        return (grid, flat ? "flat: every step steady" : "zones")
    }

    /// Shots a film of `film` seconds takes at its zone steps.
    static func places(_ music: MontageDirection.Music, tempo: String?, film: Double, rules: MontageTemplate) -> Int {
        grid(music, tempo: tempo, film: film, rules: rules).grid?.shotCount(film: film) ?? 0
    }

    // MARK: Film length and selection

    /// Film length T on the track: with DURATION D the end of a section within ±2 bars of D, else the nearest phrase end,
    /// both at most `FilmArcTiming.shortfall` of D away, else the nearest bar;
    /// without it the walk of `materials` shots, ended by the phrase that starts at or after the last shot. T ≤ `limit`
    /// (else the last phrase end inside it) and ≤ `capacity`, the most the materials can fill.
    /// With an `ending` the film then ends with the track itself or on a strong beat near that T, when there is one in reach.
    static func filmSeconds(_ grid: Grid, duration: Double?, materials: Int, capacity: Double = .infinity, ending: MusicEnding? = nil, places: (Double) -> Int)
        -> (seconds: Double?, note: String, style: MusicEnding.Style) {
        let phrase = phraseSeconds(grid, duration: duration, materials: materials, capacity: capacity, places: places)
        if let ending, let seconds = phrase.seconds, let found = ending.finding(goal: duration.map { min($0, phrase.most) } ?? seconds, most: phrase.most, track: grid.limit),
           duration.map({ abs(found.seconds - min($0, phrase.most)) <= $0 * FilmArcTiming.shortfall }) ?? true {
            return (found.seconds, "T = \(format(found.seconds)) s: \(found.style == .hit ? "strong beat at a phrase end" : "the track's own end")", found.style)
        }
        return (phrase.seconds, phrase.note, .fade)
    }
    /// `most`: the longest film the track and the materials allow.
    private static func phraseSeconds(_ grid: Grid, duration: Double?, materials: Int, capacity: Double, places: (Double) -> Int) -> (seconds: Double?, note: String, most: Double) {
        var limit = min(grid.limit, capacity)
        let ends = (grid.rules.rhythm.endsOnBar ? grid.bars : grid.phrases).filter { $0 > grid.rules.lengths.closing - 1e-9 && $0 <= limit + 1e-9 }
        guard let longest = ends.last else { return (nil, "no phrase end within \(format(grid.limit)) s", limit) }
        // Too few materials make a shorter film, never longer shots: they must fill T at the zone steps.
        let latest = ends.last { places($0) <= materials } ?? ends[0]
        if latest < longest { limit = latest }
        if let duration = duration.map({ min($0, limit) }) {
            let near = duration * FilmArcTiming.shortfall
            let sections = (grid.zones.map(\.end) + (grid.rules.rhythm.endsOnBar ? grid.phrases : [])).filter { $0 <= limit + 1e-9 && abs($0 - duration) <= min(2 * grid.bar, near) + 1e-9 }
            if let end = sections.min(by: { abs($0 - duration) < abs($1 - duration) }) {
                return (end, "T = \(format(end)) s: section end nearest DURATION \(format(duration)) s", limit)
            }
            let end = ends.filter { $0 <= limit + 1e-9 }.min { abs($0 - duration) < abs($1 - duration) }!
            if abs(end - duration) > near, let bar = grid.bars.filter({ $0 > grid.rules.lengths.closing - 1e-9 && $0 <= limit + 1e-9 }).min(by: { abs($0 - duration) < abs($1 - duration) }) {
                return (bar, "T = \(format(bar)) s: bar end nearest DURATION \(format(duration)) s, no phrase ends near it", limit)
            }
            return (end, "T = \(format(end)) s: \(grid.rules.rhythm.endsOnBar ? "bar" : "phrase") end nearest DURATION \(format(duration)) s", limit)
        }
        let walk = grid.walk(count: max(0, materials - 1))
        let lastStart = walk.last ?? 0
        guard let phrase = zip(grid.phrases, grid.phrases.dropFirst()).first(where: { $0.0 >= lastStart - 1e-9 && $0.1 >= grid.rules.lengths.closing }),
              phrase.1 <= grid.limit + 1e-9 else {
            return (latest, "T = \(format(latest)) s: the last phrase end within \(format(grid.limit)) s (\(materials) materials need more)", limit)
        }
        return (phrase.1, "T = \(format(phrase.1)) s: \(materials) materials at the zone steps, to the end of the next phrase", limit)
    }

    /// Selection on the track path (`FilmArcTiming.selecting` with a track layout): T from `filmSeconds`, N = shots of T
    /// at the zone steps one grid step denser (a chapter with more materials than steps cuts denser first); beyond N they leave by `reducing`, then heroes, PHOTO series and edges as on the arc path.
    /// When the cut does not fit, one material more leaves; nil when nothing fits (the caller takes the arc for the whole film).
    static func selecting(_ base: MontageDirection, available: Int, windows: [String: Double]) -> (direction: MontageDirection?, notes: [String]) {
        guard let music = base.music else { return (nil, []) }
        let rules = base.rules
        let initial = grid(music, tempo: base.tempo, rules: rules)
        guard let first = initial.grid else { return (nil, ["Track layout: off — \(initial.reason), the arc cuts the film"]) }
        let whole = rules.rhythm.cutsOnBeats ? windows.mapValues(first.wholeBeats) : windows
        let capacity = FilmArcTiming.capacity(base, windows: whole, photo: rules.rhythm.longest)
        let length = filmSeconds(first, duration: base.targetSeconds, materials: available, capacity: capacity, ending: music.ending) { places(music, tempo: base.tempo, film: $0, rules: rules) }
        guard let film = length.seconds, let grid = grid(music, tempo: base.tempo, film: film, rules: rules).grid else {
            return (nil, ["Track layout: off — \(length.note), the arc cuts the film"])
        }
        var notes = ["Track layout: \(length.note); \(String(format: "%.1f", 60 / grid.period)) BPM, bar \(format(grid.bar)) s, " +
                     (grid.flat ? "flat (every step steady)" : grid.zones.filter { $0.start < film - 1e-9 }.map { "\($0.kind.rawValue) \(format($0.start))–\(format(min($0.end, film)))" }.joined(separator: ", "))]
        // Every count is tried on bars first; a film that fits with none of them may cut on beats.
        for onBeats in rules.rhythm.cutsOnBeats ? [true] : [false, true] {
            var target = min(available, grid.shotCount(film: film, denser: rules.rhythm.denser))
            var previous = Int.max
            while target >= 1 {
                var (selections, removed) = FilmArcTiming.reducing(base, to: target, film: film, windows: windows)
                removed += FilmArcTiming.placing(&selections, base, windows: windows)
                var result = FilmArcTiming.rebuilt(base, selections: selections)
                result.filmTiming = .init(revision: FilmArcTiming.revision, requestedSeconds: film)
                result.music?.ending?.style = length.style
                let own = result.scenes.flatMap(\.selections).map { selection in
                    FilmArcTiming.Slot(videoWindow: selection.kind == "VIDEO" ? windows[FilmArcTiming.windowKey(selection)] : nil,
                                       hero: FilmArcTiming.role(selection, heroes: base.heroes))
                }
                let slots = FilmArcTiming.passingPeaks(own, chapters: result.scenes.map(\.selections.count), rules: rules)
                let cut = fitting(slots.leaving(result.music?.ending?.tail ?? 0), chapters: result.scenes.map(\.selections.count), grid: grid, film: film, onBeats: onBeats)
                if cut.lengths != nil { return (result, notes + removed) }
                let count = slots.count
                notes.append("Track cut: \(count) materials do not fit (\(cut.reason)), one less")
                guard count < previous || count == target else { break }
                previous = count
                target = count - 1
            }
        }
        if length.style != .fade {
            // The special ending leaves the shots no place: an ordinary phrase end comes before the arc.
            var plain = base
            plain.music?.ending?.style = .fade; plain.music?.ending?.asked = true
            var result = selecting(plain, available: available, windows: windows)
            result.direction?.music?.ending?.asked = music.ending?.asked ?? false
            return (result.direction, notes + result.notes)
        }
        notes.append("Track layout: off — no selection fits the track, the arc cuts the film")
        return (nil, notes)
    }

    // MARK: Cut

    /// Lengths of the plan's members (`FilmArcTiming.scenes`) on the track path; nil (with the reason) when the
    /// rules do not fit: the arc then cuts the whole film.
    static func cutting(_ direction: MontageDirection, slots: [FilmArcTiming.Slot], film: Double) -> (lengths: [Double]?, notes: [String]) {
        guard let music = direction.music else { return (nil, []) }
        let made = grid(music, tempo: direction.tempo, film: film, rules: direction.rules)
        guard let grid = made.grid else { return (nil, ["Track layout: off — \(made.reason), the arc cuts the film"]) }
        let chapters = direction.scenes.map(\.selections.count), slots = slots.leaving(music.ending?.tail ?? 0)
        var result = fitting(slots, chapters: chapters, grid: grid, film: film, onBeats: direction.rules.rhythm.cutsOnBeats)
        if result.lengths == nil, !direction.rules.rhythm.cutsOnBeats { result = fitting(slots, chapters: chapters, grid: grid, film: film, onBeats: true) }
        guard let lengths = result.lengths else { return (nil, ["Track layout: off — cut does not fit (\(result.reason)), the arc cuts the film"]) }
        return (lengths, result.notes)
    }

    /// `cut`; when the chapter and zone boundaries of the track leave a PHOTO a beat over `rhythm.longest`, the cut that lets
    /// them go is taken if its longest PHOTO is shorter.
    private static func measured(_ slots: [FilmArcTiming.Slot], chapters: [Int], grid: Grid, film: Double, anchorsPeaks: Bool = true)
        -> (lengths: [Double]?, reason: String, notes: [String]) {
        let made = cut(slots, chapters: chapters, grid: grid, film: film, anchorsPeaks: anchorsPeaks), rhythm = grid.rules.rhythm
        let photos = slots.indices.filter { slots[$0].videoWindow == nil && slots[$0].hero != "PEAK" }
        func longest(_ lengths: [Double]) -> Double { photos.map { lengths[$0] }.max() ?? 0 }
        guard let lengths = made.lengths, rhythm.anchorsChapters || rhythm.anchorsZones, longest(lengths) > rhythm.longest + grid.period else { return made }
        var free = grid
        free.rules.rhythm.anchorsChapters = false; free.rules.rhythm.anchorsZones = false
        for peaks in [true, false] {
            let other = cut(slots, chapters: chapters, grid: free, film: film, anchorsPeaks: peaks)
            if let shorter = other.lengths, longest(shorter) < longest(lengths) - grid.period { return other }
        }
        return made
    }

    /// `measured`; `onBeats`: shots may end on beats (a template with `cutsOnBeats`, or a film that fits the bars with no count). It
    /// then gives up the places of its PEAK heroes on the track before it gives up a material; its VIDEO windows count in
    /// whole beats first, so that VIDEO after VIDEO still ends on beats.
    static func fitting(_ slots: [FilmArcTiming.Slot], chapters: [Int], grid: Grid, film: Double, onBeats: Bool) -> (lengths: [Double]?, reason: String, notes: [String]) {
        guard onBeats else { return measured(slots, chapters: chapters, grid: grid, film: film) }
        var grid = grid
        grid.rules.rhythm.cutsOnBeats = true
        let beats = slots.map { slot in var slot = slot; slot.videoWindow = slot.videoWindow.map { min($0, grid.wholeBeats($0) + 0.03) }; return slot }
        var reason: String?
        for slots in [beats, slots] {
            for anchorsPeaks in [true, false] {
                let made = measured(slots, chapters: chapters, grid: grid, film: film, anchorsPeaks: anchorsPeaks)
                if made.lengths != nil { return made }
                reason = reason ?? made.reason
            }
        }
        return (nil, reason ?? "", [])
    }

    /// Shot lengths of the film cut to the track. Chapter (scene) boundaries: target = share of materials × T, the nearest
    /// section start within ±1 phrase (2 bars), else segment, else phrase, else bar start. The first PEAK hero starts on the
    /// first dense zone (later PEAK heroes on the following dense sections; no dense zone: the loudest section), at the
    /// nearest bar start of a dense zone inside its chapter, and lasts `rules.peak.bars` within `rules.peak.seconds` (Cinema: 2 bars, else 1; a VIDEO
    /// at most its window), which chapter boundaries and the selection leave room for. Every zone start inside the film,
    /// on its nearest bar start, is then a cut: the span around it splits by the share of the zone steps; a piece after a
    /// chapter cut shorter than a shot moves that cut to the boundary; a boundary that cannot be cut is noted. Between
    /// these anchors the shots take their zone's steps (pattern by index in the zone run), scaled to the span (the first shot
    /// after a boundary into another kind of zone keeps its step) and placed left to right on the nearest grid point. Every shot ≥ `minimum`, the first ≥ `lengths.opening`, the last ≥ its whole last
    /// phrase; a VIDEO ends inside its Event window: on a grid point, else the last beat inside it, else its end (the next
    /// shot is longer).
    static func cut(_ slots: [FilmArcTiming.Slot], chapters: [Int], grid: Grid, film: Double, anchorsPeaks: Bool = true)
        -> (lengths: [Double]?, reason: String, notes: [String]) {
        let n = slots.count, eps = 1e-9
        guard n > 0, chapters.reduce(0, +) == n, chapters.allSatisfy({ $0 > 0 }) else { return (nil, "no shots", []) }
        let lastMinimum = grid.lastMinimum(film: film)
        let rules = grid.rules, pattern = rules.rhythm.pattern
        // A film too short for the long PEAK (`cutsOnBeats`) takes a shorter one.
        var peakLength = grid.bar * (rules.peak.bars.first { rules.peak.seconds.contains($0 * grid.bar) } ?? rules.peak.bars.last ?? 1)
        if rules.rhythm.cutsOnBeats {
            let others = slots.indices.reduce(0.0) { sum, i in
                sum + (slots[i].hero == "PEAK" ? 0 : i == 0 ? rules.lengths.opening : i == n - 1 ? lastMinimum : slots[i].shortest ?? min(grid.minimum, slots[i].videoWindow ?? .infinity))
            } + grid.bar
            while peakLength + others > film, peakLength / 2 >= grid.minimum { peakLength /= 2 }
        }
        let minimum = slots.indices.map { i -> Double in
            var value = slots[i].videoWindow == nil ? grid.minimum : max(grid.minimum, rules.lengths.videoShortest)
            // The beats of a track lie up to some milliseconds off its period: a bar a hair short is still the PEAK's bar.
            if slots[i].hero == "PEAK" { value = max(value, peakLength - (rules.rhythm.cutsOnBeats ? 1.0 / 30 : 0)) }
            if i == 0 { value = max(value, rules.lengths.opening) }
            if i == n - 1 { value = max(value, lastMinimum) }
            if let shortest = slots[i].shortest { return shortest }
            guard let window = slots[i].videoWindow else { return value }
            // With beats as the last resort a VIDEO needs one beat of freedom inside its window.
            return min(value, rules.rhythm.cutsOnBeats && window > 2 * grid.period ? window - grid.period : window)
        }
        let reach = rules.rhythm.cutsOnBeats ? grid.beats : grid.points
        // Room on the grid: the earliest end of `range` started at `from`, the latest start of `range` ended at `to`.
        func earliest(_ from: Double, _ range: Range<Int>) -> Double {
            range.reduce(from) { time, i in reach.first { $0 >= time + minimum[i] - eps } ?? time + minimum[i] }
        }
        func latest(_ to: Double, _ range: Range<Int>) -> Double {
            range.reversed().reduce(to) { time, i in reach.last { $0 <= time - minimum[i] + eps } ?? time - minimum[i] }
        }
        // The first of equals: the music analysis repeats only to some 1e-5 s and must not decide between them.
        func nearest(_ values: [Double], to target: Double) -> Double? { values.min { abs($0 - target) < abs($1 - target) - 0.002 } }
        if n == 1 {
            if let window = slots[0].videoWindow, window < film - eps { return (nil, "single VIDEO shorter than T", []) }
            return ([film], "", ["Track cut: 1 shot, T \(format(film)) s"])
        }
        func capacity(_ range: Range<Int>) -> Double { range.reduce(0) { $0 + (slots[$1].videoWindow ?? .infinity) } }
        // Anchors: cut c ends shot c.
        var anchor = [Double?](repeating: nil, count: n - 1)
        var chapterEnds: [Int] = [], sum = 0
        if rules.rhythm.anchorsChapters { for count in chapters.dropLast() { sum += count; chapterEnds.append(sum - 1) } }
        let sections = grid.zones.map(\.start).filter { $0 > eps }, phraseWindow = 2 * grid.bar
        var previous = 0.0, previousCut = -1
        for (j, c) in chapterEnds.enumerated() {
            let target = film * Double(c + 1) / Double(n)
            var low = earliest(previous, (previousCut + 1)..<(c + 1)), high = latest(film, (c + 1)..<n)
            // VIDEO alone cannot fill more than their windows.
            let before = capacity((previousCut + 1)..<(c + 1)), after = capacity((c + 1)..<n)
            if film - after <= previous + before + eps { low = max(low, film - after); high = min(high, previous + before) }
            guard low <= high + eps else { return (nil, "chapter \(j + 1) has no room", []) }
            func inside(_ values: [Double]) -> [Double] { values.filter { $0 >= low - eps && $0 <= high + eps } }
            let close = [sections, grid.segments, grid.phrases].lazy.compactMap { level in
                nearest(inside(level).filter { abs($0 - target) <= phraseWindow + eps }, to: target)
            }.first
            guard let boundary = close ?? nearest(inside(grid.points), to: target) else { return (nil, "chapter \(j + 1) boundary off the grid", []) }
            anchor[c] = boundary
            previous = boundary
            previousCut = c
        }
        // PEAK heroes inside their chapters.
        var notes: [String] = [], peaks: [String] = []
        let window = grid.zones.filter { $0.start < film - eps }
        let dense = window.filter { $0.kind == .dense }.map(\.start)
        let targets = dense.isEmpty ? window.max { $0.loudness < $1.loudness }.map { [$0.start] } ?? [] : dense
        var number = 0
        for p in slots.indices where anchorsPeaks && slots[p].hero == "PEAK" {
            defer { number += 1 }
            let chapter = chapterEnds.firstIndex { $0 >= p } ?? chapterEnds.count
            let first = chapter == 0 ? 0 : chapterEnds[chapter - 1] + 1, last = chapter < chapterEnds.count ? chapterEnds[chapter] : n - 1
            // The span left for this hero: from the last anchor before it (chapter start or an earlier PEAK) to the chapter end.
            let prior = (0..<p).last { $0 >= first - 1 && $0 >= 0 ? anchor[$0] != nil : false }
            let a = prior.map { anchor[$0]! } ?? 0, from = prior.map { $0 + 1 } ?? 0
            let b = last == n - 1 ? film : anchor[last]!
            let length = peakLength
            let start: Double
            if p == from {
                start = a
            } else {
                var low = earliest(a, from..<p)
                var high = latest(b, (p + 1)..<(last + 1)) - (p == last ? minimum[p] : max(minimum[p], length))
                // Limited VIDEO shots before the hero and after it must fill their spans.
                if rules.lengths.videoLongest.isFinite {
                    high = min(high, a + capacity(from..<p))
                    low = max(low, b - (p < last ? length + capacity((p + 1)..<(last + 1)) : capacity(p..<(p + 1))))
                }
                // Without chapter anchors the hero keeps its share of the film, on the nearest dense bar.
                let goal = !rules.rhythm.anchorsChapters ? film * Double(p) / Double(n) : number < targets.count ? targets[number] : (a + b) / 2
                let bars = grid.points.filter { $0 >= low - eps && $0 <= high + eps && grid.isBar($0) }
                let denseBars = bars.filter { grid.zone(at: $0)?.kind == .dense }
                let phraseStarts = grid.phrases.filter { $0 >= low - eps && $0 <= high + eps && (rules.rhythm.anchorsChapters || abs($0 - goal) <= grid.bar + eps) }
                let close = rules.rhythm.anchorsChapters ? denseBars : denseBars.filter { abs($0 - goal) <= grid.bar + eps }
                guard let chosen = nearest(close, to: goal) ?? nearest(phraseStarts, to: goal) ?? nearest(bars, to: goal) else { continue }
                start = chosen
                anchor[p - 1] = start
            }
            if p < last {
                let high = latest(b, (p + 1)..<(last + 1))
                let ends = grid.points.filter { $0 >= start + minimum[p] - eps && $0 <= high + eps && grid.isBar($0) }
                if let end = nearest(ends, to: start + length) { anchor[p] = end }
            }
            peaks.append("PEAK \(p + 1) at \(format(start)) s")
        }
        // Zone boundaries: every zone start inside the film, on its bar start, is a cut; no shot crosses it. The shots of
        // the span around it split by the share of the zone steps; when the piece after a chapter cut is shorter than a
        // shot, that cut moves to the boundary (the shot before it reaches it). A boundary that cannot be cut is noted.
        let frame = 1.0 / 30
        let zoneStarts = grid.zones.map { zone in
            (time: grid.bars.min { abs($0 - zone.start) < abs($1 - zone.start) } ?? zone.start, kind: grid.flat ? Zone.Kind.steady : zone.kind)
        }
        func zoneKind(_ time: Double) -> Zone.Kind { (zoneStarts.last { $0.time <= time + frame } ?? zoneStarts.first)?.kind ?? .steady }
        var zoneCuts: [Double] = []
        for time in zoneStarts.dropFirst().map(\.time).sorted() where time > eps && time < film - frame {
            if let last = zoneCuts.last, time - last < eps { continue }
            zoneCuts.append(time)
        }
        let boundaries = rules.rhythm.anchorsZones ? zoneCuts : []
        func isBoundary(_ time: Double) -> Bool { boundaries.contains { abs($0 - time) <= frame + eps } }
        /// A boundary into a zone of another kind.
        func changesKind(_ time: Double) -> Bool {
            boundaries.first { abs($0 - time) <= frame + eps }.map { zoneKind($0 - 2 * frame) != zoneKind($0) } ?? false
        }
        func fixedAnchors() -> [(cut: Int, time: Double)] {
            [(-1, 0)] + anchor.indices.compactMap { c in anchor[c].map { (c, $0) } } + [(n - 1, film)]
        }
        // Shots a span wants at its zone steps.
        func wanted(_ a: Double, _ b: Double) -> Double {
            let cuts = [a] + boundaries.filter { $0 > a + eps && $0 < b - eps } + [b]
            return zip(cuts, cuts.dropFirst()).reduce(0) { sum, piece in
                let steps = grid.steps(zoneKind((piece.0 + piece.1) / 2))
                return sum + (piece.1 - piece.0) / ((steps.short + steps.long) / 2)
            }
        }
        var heroAnchors = Set<Int>()
        for c in anchor.indices where anchor[c] != nil && (slots[c].hero == "PEAK" || slots[c + 1].hero == "PEAK") { heroAnchors.insert(c) }
        var moved: [String] = []
        for boundary in boundaries {
            let fixed = fixedAnchors()
            guard !fixed.contains(where: { abs($0.time - boundary) <= frame + eps }),
                  let i = fixed.indices.dropLast().first(where: { fixed[$0].time < boundary && fixed[$0 + 1].time > boundary }) else { continue }
            let from = fixed[i], to = fixed[i + 1], count = to.cut - from.cut
            let goal = Double(count) * wanted(from.time, boundary) / wanted(from.time, to.time)
            let fitting = (1..<max(1, count)).filter { k in
                earliest(from.time, (from.cut + 1)..<(from.cut + k + 1)) <= boundary + eps
                    && latest(to.time, (from.cut + k + 1)..<(to.cut + 1)) >= boundary - eps
            }
            if let k = fitting.min(by: { abs(Double($0) - goal) < abs(Double($1) - goal) - 0.002 }) {
                anchor[from.cut + k] = boundary
            } else if from.cut >= 0, !heroAnchors.contains(from.cut), !isBoundary(from.time),
                      boundary - from.time < minimum[from.cut + 1] - eps, latest(to.time, (from.cut + 1)..<(to.cut + 1)) >= boundary - eps {
                anchor[from.cut] = boundary
                moved.append("shot \(from.cut + 1) to \(format(boundary)) s")
            }
        }
        // Targets between anchors: zone steps, scaled to each span; the first shot after a boundary into another kind of
        // zone takes its step as it is.
        let fixed = fixedAnchors()
        guard zip(fixed, fixed.dropFirst()).allSatisfy({ $1.time > $0.time + eps }) else { return (nil, "anchors out of order", []) }
        var target = [Double](repeating: 0, count: n - 1)
        var run: (kind: Zone.Kind?, index: Int) = (nil, 0)
        for (from, to) in zip(fixed, fixed.dropFirst()) {
            var time = from.time, desired: [Double] = []
            for _ in (from.cut + 1)...to.cut {
                let kind = zoneKind(min(time, to.time - eps))
                if kind != run.kind { run = (kind, 0) }
                let steps = grid.steps(kind)
                let index = from.cut + 1 + desired.count, factor = (slots[index].videoWindow == nil ? 1 : rules.lengths.videoFactor) * slots[index].factor
                let step = (steps.short + (steps.long - steps.short) * pattern[run.index % pattern.count]) * factor
                run.index += 1
                desired.append(step)
                time += step
            }
            let head = from.cut >= 0 && desired.count > 1 && changesKind(from.time) && desired[0] < to.time - from.time - eps ? desired[0] : 0
            var scale = (to.time - from.time - head) / (desired.reduce(0, +) - head)
            if rules.lengths.videoLongest.isFinite {
                // A limited VIDEO keeps its limit, the other shots of the span share the rest: a PHOTO up to its longest
                // step (a PEAK hero to its length), beyond that all of them alike.
                func limit(_ i: Int) -> Double {
                    slots[i].videoWindow ?? slots[i].shortest.map { $0 * 1.5 } ?? max(rules.rhythm.longest, slots[i].hero == "PEAK" ? peakLength : 0)
                }
                var rest = to.time - from.time - head, open = Array(desired.indices.dropFirst(head > 0 ? 1 : 0))
                while let k = open.first(where: { desired[$0] * scale > limit(from.cut + 1 + $0) + eps }) {
                    desired[k] = limit(from.cut + 1 + k)
                    rest -= desired[k]
                    open.removeAll { $0 == k }
                    scale = rest / open.reduce(0) { $0 + desired[$1] }
                }
                if open.isEmpty, rest > eps {
                    open = desired.indices.filter { slots[from.cut + 1 + $0].videoWindow == nil && slots[from.cut + 1 + $0].shortest == nil && !(head > 0 && $0 == 0) }
                    let sum = open.reduce(0) { $0 + desired[$1] }
                    if sum > 0 { scale = (rest + sum) / sum; rest = 0 }
                }
                guard rest > -eps, !open.isEmpty || abs(rest) < 0.5 * grid.bar else { return (nil, "VIDEO limits do not fill the span to \(format(to.time)) s", []) }
                for k in open { desired[k] *= scale }
                scale = 1
            }
            var clock = from.time
            for (k, c) in ((from.cut + 1)..<to.cut).enumerated() {
                clock += k == 0 && head > 0 ? head : desired[k] * scale
                target[c] = clock
            }
            if to.cut < n - 1 { target[to.cut] = to.time }
        }
        // Left to right on the grid.
        var ends: [Double] = [], start = 0.0
        for c in 0..<(n - 1) {
            let next = fixed.first { $0.cut >= c }!
            var low = start + minimum[c]
            if c + 1 == n - 1, let window = slots[n - 1].videoWindow { low = max(low, film - window) }
            if rules.lengths.videoLongest.isFinite, c < next.cut {
                // What only limited VIDEO shots follow ends no earlier than they can fill.
                let room = ((c + 1)...next.cut).reduce(0.0) { $0 + (slots[$1].videoWindow ?? .infinity) }
                low = max(low, next.time - room)
            }
            let high = c == next.cut ? next.time : latest(next.time, (c + 1)..<(next.cut + 1))
            var top = high
            if let window = slots[c].videoWindow { top = min(top, start + window) }
            // A VIDEO that ends on a zone boundary starts no earlier than its window allows.
            if c + 1 == next.cut, isBoundary(next.time), let window = slots[c + 1].videoWindow, next.time - window <= top + eps {
                low = max(low, next.time - window)
            }
            guard low <= top + eps else { return (nil, "shot \(c + 1) has no room", []) }
            var options = grid.points.filter { $0 >= low - eps && $0 <= top + eps }
            // A PHOTO that joins a panel group may do so on any beat.
            if slots[c].shortest != nil { options += grid.beats.filter { $0 >= low - eps && $0 <= top + eps } }
            if c == next.cut, next.time >= low - eps, next.time <= top + eps { options.append(next.time) }
            let goal = c == next.cut ? next.time : target[c]
            let end: Double
            if rules.rhythm.videoOnBars, c < next.cut, slots[c + 1].videoWindow != nil, let bar = nearest(options.filter(grid.isBar), to: goal) {
                end = bar
            } else if let chosen = nearest(options, to: goal) {
                end = chosen
            } else if top < high - eps {
                end = grid.beats.last { $0 >= low - eps && $0 <= top + eps } ?? top
            } else if rules.rhythm.cutsOnBeats, let beat = nearest(grid.beats.filter { $0 >= low - eps && $0 <= high + eps }, to: goal) {
                end = beat
            } else {
                return (nil, "shot \(c + 1) ends off the grid", [])
            }
            ends.append(end)
            start = end
        }
        let lengths = zip([0] + ends, ends + [film]).map { $1 - $0 }
        guard lengths[n - 1] >= minimum[n - 1] - eps, slots[n - 1].videoWindow.map({ lengths[n - 1] <= $0 + eps }) ?? true else {
            return (nil, "last shot breaks its rule", [])
        }
        let crossed = zoneCuts.filter { boundary in !ends.contains { abs($0 - boundary) <= frame + eps } }
        notes.append("Track cut: \(n) shots, T \(format(film)) s, bar \(format(grid.bar)) s; chapters at " +
                     (chapterEnds.isEmpty ? "—" : chapterEnds.map { format(ends[$0]) }.joined(separator: ", ")) +
                     (peaks.isEmpty ? "" : "; " + peaks.joined(separator: ", ")) +
                     "; zone boundaries cut \(zoneCuts.count - crossed.count) of \(zoneCuts.count)" +
                     (moved.isEmpty ? "" : " (" + moved.joined(separator: ", ") + ")") +
                     "; joints on bars \(ends.filter(grid.isBar).count) of \(n - 1)")
        for boundary in crossed {
            let k = ends.firstIndex { $0 > boundary } ?? n - 1
            let reason = slots[k].hero.map { "hero \($0)" } ?? (k == 0 ? "first shot ≥ \(format(rules.lengths.opening)) s"
                : k == n - 1 ? "last shot holds its last phrase"
                : slots[k - 1].videoWindow != nil ? "VIDEO \(k) ends inside its Event window" : "no shot to spare between anchors")
            notes.append("Track cut: zone boundary \(format(boundary)) s crossed by shot \(k + 1) (\(reason))")
        }
        return (lengths, "", notes)
    }

    static func format(_ value: Double) -> String { String(format: "%.2f", value) }
}

nonisolated extension [FilmArcTiming.Slot] {
    /// The last shot keeps `tail` seconds of a VIDEO window for the music that rings out.
    func leaving(_ tail: Double) -> Self {
        var slots = self
        if tail > 0, let window = last?.videoWindow { slots[count - 1].videoWindow = Swift.max(0, window - tail) }
        return slots
    }
}

/// How the music of a film ends: with the track itself when its end is in reach of the film length, on a strong beat at a
/// phrase end that rings out for a moment, or in a long fade under the last shot, to a phrase end. A film never ends
/// inside a phrase. The direction carries the wanted style, the selection replaces it by the one it found.
nonisolated struct MusicEnding: Codable, Equatable, Sendable {
    enum Style: String, Codable, Sendable { case native, fade, hit }
    struct Hit: Codable, Equatable, Sendable { let time: Double; let strength: Double }
    /// How far from the wanted length a film may end for its music, seconds; twice as far for a track end the request asks for.
    static let reach = 5.0
    /// The last beat rings out for `tailFrames`, faded over all but its attack; a long fade takes `fadeFrames`.
    static let tailFrames = 14, fadeFrames = 105

    var style: Style
    /// The request itself says how to end.
    var asked = false
    /// Last sound of the track and its strong phrase ends, film seconds.
    let soundEnd: Double
    let hits: [Hit]

    init(style: Style, asked: Bool = false, analysis: MusicAnalysis, phrases: [Double]) {
        let start = analysis.soundStart
        self.style = style
        self.asked = asked
        soundEnd = (analysis.soundEnd ?? analysis.duration) - start
        // The cut knows the phrase boundary, not its time in the analysis.
        hits = (analysis.hits ?? []).compactMap { hit in
            phrases.min { abs($0 - hit.time + start) < abs($1 - hit.time + start) }.flatMap { abs($0 - hit.time + start) < 0.05 ? Hit(time: $0, strength: hit.value) : nil }
        }
    }

    /// Seconds the film goes on after its last beat.
    var tail: Double { style == .hit ? Double(Self.tailFrames) / 30 : 0 }

    /// The track's own end, when it lies in reach of `goal` (a request for another ending does not take it). `track`: usable seconds.
    func trackEnd(near goal: Double, track: Double) -> Double? {
        guard style == .native || !asked, soundEnd <= track + 0.1 else { return nil }
        let end = min(track, soundEnd + 0.3)
        return abs(end - goal) <= Self.reach * (asked ? 2 : 1) ? end : nil
    }

    /// The end nearest the wanted style around `goal`; nil: a fade to a phrase end. `most`: the longest film possible.
    func finding(goal: Double, most: Double, track: Double) -> (seconds: Double, style: Style)? {
        if let end = trackEnd(near: goal, track: track), end <= most + 1e-9 { return (end, .native) }
        guard style == .hit else { return nil }
        func value(_ hit: Hit) -> Double { hit.strength - 0.5 * abs(hit.time - goal) }
        return hits.filter { abs($0.time - goal) <= Self.reach && $0.time <= min(most, track - tail) + 1e-9 }.max { value($0) < value($1) }.map { ($0.time, .hit) }
    }

    /// The ending the request names in plain words; nil: it says nothing about it.
    static func wished(_ brief: String) -> Style? {
        let text = brief.lowercased().replacing("ё", with: "е"), end = #"(?:финал|конец|конц|концовк|заверш|законч|заканчив|оканч|ending|the end|finish)"#
        func says(_ words: String) -> Bool {
            // The words next to the ending, in one clause, without «без» or «не» before them.
            [#"(?<!без )(?<!не )\b"# + words + #"[^.,;!?\n]{0,30}"# + end, end + #"[^.,;!?\n]{0,30}(?<!без )(?<!не )\b"# + words].contains {
                text.range(of: $0, options: .regularExpression) != nil
            }
        }
        if text.range(of: #"до (?:самого )?конца (?:трека|песни|музыки)|(?:трек|песн[яю]|музык[ау]) до (?:самого )?конца|весь трек|вся песня"#, options: .regularExpression) != nil
            || says(#"(?:родн|естествен)"#) { return .native }
        if says(#"(?:затух|плавн|мягк|тих|fade|soft)"#) || text.contains("fade out") { return .fade }
        if says(#"(?:резк|удар|бит[^вн]|обрыв|hard|sharp|hit)"#) { return .hit }
        return nil
    }
}
