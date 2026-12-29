import Foundation

/// A montage template is data: one typed value with the rules the single engine executes. The engine, the timing and the
/// renderer read these rules and never the template's name. `MontageDirection.template` stores id and version in the
/// revision; a direction without it is Cinema.
nonisolated struct MontageTemplate: Equatable, Sendable {
    let id: String
    let version: Int
    /// Name in the interface.
    let title: String
    /// What the template is for: the line Gemma reads in the concept prompt.
    let summary: String
    /// Lines the direction prompt gets on top for this template; nil: the prompt as it is.
    var directing: String? = nil
    var lengths = Lengths()
    var peak = Peak()
    var rhythm = Rhythm()
    /// PHOTO camera; nil: every frame is static.
    var motion: Motion? = nil
    var framing = Framing()
    var order = Order.given
    /// Neighbouring PHOTO closer than this (Vision print distance) move apart inside their chapter; nil: they stay.
    var similar: Double? = nil
    /// Two VIDEO in a row count as look-alikes too (with `similar`): their camera stands still, a run of them slows the film.
    var spreadsVideo = false
    /// PHOTO shown two or three together; nil: every PHOTO alone.
    var panels: Panels? = nil
    /// Look-alike PHOTO of one scene dropped on a pile as paper prints; nil: never.
    var pile: Pile? = nil
    /// VIDEO that freeze into a snapshot on a strong beat («щёлк», `MontageSnapPolicy`); nil: never.
    var snap: Snap? = nil
    var joints = Joints()
    var color = Color()
    /// The film's first shot comes out of black in black and white and fills with colour; nil: it starts as it is.
    var reveal: Reveal? = nil
    var ending = Ending()

    /// Shot lengths of the film arc (no track, or a track without a usable rhythm).
    struct Lengths: Equatable, Sendable {
        /// Lmax / Lmin of L(t) before the lengths are scaled to T.
        var longest = 6.3
        var shortest = 2.2
        /// The film's first and last positions are not shorter.
        var opening = 3.0
        var closing = 3.0
        /// Neighbouring lengths differ by at most this factor, except a longer position right after a fast series.
        var neighbourRatio = 1.6
        /// Fast series: at least `fastSeriesCount` positions in a row shorter than `fastSeriesSeconds`.
        var fastSeriesSeconds = 2.5
        var fastSeriesCount = 3
        /// TEMPO of the answer: factor of every length and the shortest position.
        var slow = Scale(factor: 1.25, floor: 1.5)
        var moderate = Scale(factor: 1, floor: 1.5)
        var fast = Scale(factor: 0.55, floor: 1)
        /// Ceiling of the film length T without a DURATION.
        var film = 90.0
        /// Most materials the film asks Gemma for: beyond about 50 the model answers with fewer than for a shorter list.
        var materials = Int.max
        /// VIDEO against a PHOTO: factor of its length, and the limits it keeps inside its Event window.
        var videoFactor = 1.0
        var videoShortest = 0.0
        /// A VIDEO whose Event window is shorter leaves the film.
        var videoWindow = MontageTimingPolicy.minimumVideoEventSeconds
        var videoLongest = Double.infinity
        struct Scale: Equatable, Sendable { var factor: Double; var floor: Double }
        func scale(_ tempo: String?) -> Scale {
            switch tempo.flatMap(FilmArcTiming.tempoKey) {
            case "SLOW": slow
            case "FAST": fast
            default: moderate
            }
        }
    }

    /// A PEAK hero: × `factor` of its length within `seconds` on the arc; on a track the first of `bars` whose length is
    /// within `seconds`, else the last.
    struct Peak: Equatable, Sendable {
        var factor = 1.7
        var seconds = 2.5...6.3
        var bars = [2.0, 1.0]
        /// A PEAK VIDEO that cannot hold `seconds` hands the long PEAK to a neighbour in its chapter and stays a common shot.
        var passes = false
        /// The film has one PEAK, at this share of its positions, with people when there are any (`MontagePeakPolicy`); nil: Gemma's
        /// PEAK heroes in their places.
        var at: Double? = nil
    }

    /// Cuts on a track. A zone of the track takes a pair of neighbouring `levels` (bars): the short and the long step.
    struct Rhythm: Equatable, Sendable {
        var levels = [0.5, 1, 2, 4]
        var quiet = Step(level: 2, lowest: 1)
        var steady = Step(level: 1, lowest: 1)
        var dense = Step(level: 0, lowest: 0)
        /// TEMPO moves every pair by this many levels.
        var slow = 1
        var moderate = 0
        var fast = -1
        /// Step by the shot's index in its zone run, repeated: 0 the short one, 1 the long one, between them a share of the
        /// way (such steps may end on any beat).
        var pattern: [Double] = [1, 0, 0, 1, 0, 1, 1, 0]
        /// No shot on the track is shorter (nor than the TEMPO floor).
        var minimum = 1.0
        /// A step longer than this takes the next shorter level.
        var longest = Double.infinity
        /// Steps by seconds, whatever the track's tempo and zone: the shortest level of at least `minimum` and the longest of
        /// at most `longest`; false: the zone's pair.
        var stepsBySeconds = false
        /// Every zone boundary of the track is a cut; false: shots may cross one.
        var anchorsZones = true
        /// Chapter boundaries lie on sections, segments or phrases; false: the shots run through them.
        var anchorsChapters = true
        /// T with a DURATION ends on a section or phrase within ±2 bars of it, else on the nearest bar; false: else on the nearest phrase.
        var endsOnBar = false
        /// A shot without a grid point in reach ends on a beat; false: such a cut does not fit.
        var cutsOnBeats = false
        /// A VIDEO starts on a bar start, the strong beat, when one is in reach.
        var videoOnBars = false
        /// How many levels denser than its pair a film may be cut to take more materials.
        var denser = 1
        /// The last shot holds the whole last phrase of the track.
        var closingPhrase = true
        struct Step: Equatable, Sendable { var level: Int; var lowest: Int }
        func shift(_ tempo: String?) -> Int {
            switch tempo.flatMap(FilmArcTiming.tempoKey) {
            case "SLOW": slow
            case "FAST": fast
            default: moderate
            }
        }
    }

    /// PHOTO camera moves (`MontageMotionPolicy`). Zoom is growth of the scale, shift a share of the frame side; both grow
    /// with the shot's seconds inside their limits.
    struct Motion: Equatable, Sendable {
        /// push: in to the subject; pull: out from it; across / along: over the frame's width / height, ending at the subject.
        enum Move: Equatable, Sendable { case push, pull, across, along }
        var people: [Move]
        var scenery: [Move]
        var zoomPerSecond: Double
        var zoom: ClosedRange<Double>
        var shiftPerSecond: Double
        var shift: ClosedRange<Double>
        /// How far a zoom brings the subject to the centre, 0…1.
        var centring = 0.4
    }

    struct Framing: Equatable, Sendable {
        /// A landscape PHOTO fills the frame when at most this share of it is cut off (its faces stay whole); 0: only when
        /// every measured region stays whole, else the whole PHOTO over its blurred plate.
        var fillCrop = 0.0
        /// The longest PHOTO of a chapter are its widest views (`MontageFramingPolicy`): PHOTO change places inside the chapter.
        var wideIsLong = false
    }

    enum Order: Equatable, Sendable {
        /// Gemma's order of the materials.
        case given
        /// The order they were shot, when every one of them carries a capture time (`MontageCaptureOrder`).
        case captured
    }

    struct Panels: Equatable, Sendable {
        /// Most groups of a film, and shots of the film per group.
        var maximum = 4
        var every = 6
        /// Least share of a PHOTO its panel shows.
        var kept = 0.55
        /// Most difference in measured brightness (0…1) between the PHOTO of a group.
        var lightSpread = 0.3
        /// Every PHOTO but the last of a group: factor of its shot and its shortest length; the last one holds them all.
        var joining = 0.35
        var shortest = 0.8
        var holding = 1.35
        var enterFrames = 9
        /// White edge of a panel, pixels.
        var border = 4.0
        /// Slow push inside a panel, share of its crop.
        var zoom = 0.06
    }

    struct Pile: Equatable, Sendable {
        /// Most piles of a film.
        var maximum = 1
        /// The pile lies right before the film's last shot; false: where its PHOTO are, spread over the film.
        var beforeLast = false
        /// PHOTO of a pile are closer than this on average, none more than 0.1 beyond it (Vision print distance).
        var likeness = 0.8
        /// Timing and move of the prints, their white edge; `kept` as in a panel.
        var prints = Panels(maximum: 0, kept: 0.5, joining: 0.4, shortest: 1.2, holding: 1.15, enterFrames: 11, border: 13, zoom: 0.05)
        /// Picture height of a landscape and a portrait print, pixels; the wider lower edge.
        var landscape = 500.0
        var portrait = 590.0
        var foot = 26.0
        /// Tilt, degrees.
        var angle = 1.5...4.0
    }

    struct Snap: Equatable, Sendable {
        /// Snaps in a minute of film, and seconds between two of them.
        var perMinute = 2.0...4.0
        var apart = 8.0
        /// Seconds the VIDEO plays before the flash at least, and seconds the snapshot stands until the cut.
        var play = 1.0
        var hold = 0.55...1.65
        /// Frames from the flash on among which the held one is found, and the least sharpness of it (`MontageSnapPolicy.sharpness`).
        var search = 5
        var sharpness = 0.5
        /// Light added at the height of the flash, as a share of the picture's own; size of the snapshot and its white frame, pixels.
        var light = 1.0
        var scale = 0.92
        var border = 7.0
    }

    /// Dissolves between shots; every other joint is a cut.
    struct Joints: Equatable, Sendable {
        var dissolveFrames = 12
        /// Most dissolves of a film: a number and a share of its joints.
        var maximum = 2
        var share = 1.0
        /// Only where a scene ends.
        var betweenScenesOnly = true
        /// Both shots of a dissolve last at least this long.
        var minimumSeconds = 3.0
        /// A VIDEO may dissolve away (its last frame is held under the dissolve); false: only a PHOTO does.
        var fromVideo = true
        /// Without `fromVideo`: a VIDEO still dissolves away while it goes on playing, if its Event holds the frames after the Trim.
        var continuesVideo = false
    }

    struct Color: Equatable, Sendable {
        /// Factors and offset over the answer's COLOR, and the limits of the result.
        var contrast = 1.04
        var saturation = 1.0
        var warmth = 0.0
        var contrastRange = 0.9...1.12
        var saturationRange = 0.85...1.12
        var warmthLimit = 0.15
    }

    struct Reveal: Equatable, Sendable {
        /// Frames out of black, and frames until the colour is full (within the first shot).
        var fadeFrames = 30
        var colourFrames = 96
    }

    struct Ending: Equatable, Sendable {
        /// Fade of the last shot to black, at most a quarter of it.
        var fadeFrames = 24
        /// The music ends on a strong beat at any TEMPO (`MusicEnding`); false: only at TEMPO FAST, else it fades out.
        var onHit = false
    }

    /// Stored in the revision with the plan.
    struct Reference: Codable, Equatable, Sendable {
        let id: String
        let version: Int
    }
    var reference: Reference { .init(id: id, version: version) }
}

nonisolated extension MontageTemplate {
    static let cinema = MontageTemplate(id: "CINEMA", version: 2, title: "Cinema",
        summary: "красивый атмосферный фильм о месте или отдыхе; бери его, когда запрос общий и другого стиля не просит",
        lengths: .init(opening: 4, videoLongest: 7.5),
        rhythm: .init(longest: 7.5),
        framing: .init(wideIsLong: true),
        joints: .init(maximum: 0),
        color: .init(contrast: 1.12, saturation: 0.97, warmth: -0.16, contrastRange: 0.9...1.2, warmthLimit: 0.3),
        reveal: .init(), ending: .init(fadeFrames: 45))

    static let drive = MontageTemplate(id: "DRIVE", version: 2, title: "Drive",
        summary: "быстрый энергичный клип: короткие кадры в бит, резкие склейки; когда просят динамику, драйв, активность",
        lengths: .init(longest: 2.4, shortest: 1.5, opening: 2, closing: 2, neighbourRatio: 2.2, fastSeriesSeconds: 1.5, fastSeriesCount: 3,
                       slow: .init(factor: 1.15, floor: 1), moderate: .init(factor: 1, floor: 1), fast: .init(factor: 0.95, floor: 1),
                       materials: 50, videoFactor: 1.25, videoShortest: 1.4, videoWindow: 1.2, videoLongest: 3.2),
        peak: .init(factor: 1.6, seconds: 2...3.4, bars: [1.5, 1]),
        rhythm: .init(levels: [0.25, 0.5, 0.75, 1, 1.25, 1.5], pattern: [0.6, 0.35, 0, 0.35, 1, 0.35, 0, 0.35, 0.6, 0, 0.35, 1], minimum: 1, longest: 3,
                      stepsBySeconds: true, anchorsZones: false, anchorsChapters: false, endsOnBar: true, cutsOnBeats: true, videoOnBars: true, denser: 0, closingPhrase: false),
        motion: .init(people: [.push, .pull], scenery: [.push, .across, .pull, .along],
                      zoomPerSecond: 0.012, zoom: 0.015...0.03, shiftPerSecond: 0.008, shift: 0.012...0.02, centring: 0.2),
        framing: .init(fillCrop: 0.26), similar: 0.75, spreadsVideo: true,
        joints: .init(maximum: 0),
        color: .init(contrast: 1.12, saturation: 1.1, contrastRange: 0.9...1.22, saturationRange: 0.85...1.22),
        ending: .init(fadeFrames: 14, onHit: true))

    static let romance = MontageTemplate(id: "ROMANCE", version: 2, title: "Romance",
        summary: "нежный ролик о любви: долгие кадры, наплывы, тёплый свет; только когда запрос о паре, любви, свадьбе, годовщине",
        lengths: .init(longest: 5.2, shortest: 3.2, opening: 4, closing: 5, neighbourRatio: 1.6, fastSeriesSeconds: 2.5, fastSeriesCount: 3,
                       slow: .init(factor: 1.1, floor: 2), moderate: .init(factor: 1, floor: 2), fast: .init(factor: 0.85, floor: 2),
                       materials: 40, videoLongest: 6),
        peak: .init(factor: 1.7, seconds: 5...8, bars: [4, 3, 2], passes: true),
        rhythm: .init(levels: [0.5, 1, 2], pattern: [1, 0, 1, 1, 0, 1, 0, 1], minimum: 2.1, longest: 5.5,
                      stepsBySeconds: true, anchorsZones: false, anchorsChapters: false, endsOnBar: true, cutsOnBeats: true, denser: 0, closingPhrase: false),
        motion: .init(people: [.push, .pull], scenery: [.push, .across, .pull, .along],
                      zoomPerSecond: 0.03, zoom: 0.08...0.16, shiftPerSecond: 0.022, shift: 0.05...0.11, centring: 0.55),
        framing: .init(fillCrop: 0.26), similar: 0.75, pile: .init(beforeLast: true),
        joints: .init(dissolveFrames: 24, maximum: .max, share: 1.0 / 3, betweenScenesOnly: false, minimumSeconds: 2.1, fromVideo: false, continuesVideo: true),
        color: .init(contrast: 0.97, saturation: 0.98, warmth: 0.22, contrastRange: 0.85...1.1, saturationRange: 0.85...1.1, warmthLimit: 0.4),
        ending: .init(fadeFrames: 45))

    static let story = MontageTemplate(id: "STORY", version: 2, title: "Story",
        summary: "дневник: события по порядку, несколько фото на экране; когда просят историю, дневник, день за днём, с начала до конца",
        lengths: .init(longest: 3.4, shortest: 2.1, opening: 2.6, closing: 3, neighbourRatio: 1.6, fastSeriesSeconds: 1.6, fastSeriesCount: 2,
                       slow: .init(factor: 1.12, floor: 1.7), moderate: .init(factor: 1, floor: 1.7), fast: .init(factor: 0.85, floor: 1.6),
                       materials: 44, videoLongest: 4),
        peak: .init(factor: 1.4, seconds: 3...4.6, bars: [2, 1.5, 1]),
        rhythm: .init(levels: [0.5, 0.75, 1, 1.5, 2], pattern: [1, 0, 0, 1, 0, 1, 0], minimum: 1.9, longest: 3.6,
                      stepsBySeconds: true, anchorsZones: false, anchorsChapters: false, endsOnBar: true, cutsOnBeats: true, denser: 0, closingPhrase: false),
        motion: .init(people: [.push, .pull, .along], scenery: [.across, .push, .along, .pull],
                      zoomPerSecond: 0.02, zoom: 0.04...0.07, shiftPerSecond: 0.016, shift: 0.03...0.055, centring: 0.3),
        framing: .init(fillCrop: 0.26), order: .captured, similar: 0.75, panels: .init(), pile: .init(maximum: 2),
        joints: .init(dissolveFrames: 14, maximum: .max, minimumSeconds: 1.9, fromVideo: false, continuesVideo: true),
        color: .init(contrast: 1.0, saturation: 1.03, warmth: 0.05, contrastRange: 0.88...1.12, saturationRange: 0.85...1.15),
        ending: .init(fadeFrames: 30))

    static let celebration = MontageTemplate(id: "CELEBRATION", version: 1, title: "Celebration",
        summary: "весёлый ролик о празднике: день рождения, юбилей, вечеринка с друзьями, выпускной, Новый год, корпоратив, семейный праздник",
        directing: """
            Это праздник, порядок такой: первая сцена — место и украшения, 1–2 кадра; со второй сцены люди и их лица; в середине веселье; ближе к концу один главный момент (торт, свечи, тост, сюрприз, объятия) — единственный HERO PEAK; в последней сцене спокойный конец, HERO CLOSE — общий кадр с людьми. Людей в ролике больше, чем еды и украшений. Почти одинаковые кадры не ставь рядом.
            """,
        lengths: .init(longest: 3, shortest: 2, opening: 2.4, closing: 3, neighbourRatio: 1.6, fastSeriesSeconds: 1.6, fastSeriesCount: 2,
                       slow: .init(factor: 1.1, floor: 1.9), moderate: .init(factor: 1, floor: 1.9), fast: .init(factor: 0.9, floor: 1.7),
                       materials: 44, videoFactor: 1.2, videoShortest: 2.9, videoWindow: 1.2, videoLongest: 5),
        peak: .init(factor: 1.6, seconds: 3.5...5, bars: [2, 1.5, 1.25, 2.5, 3, 1], at: 0.77),
        rhythm: .init(levels: [0.5, 0.75, 1, 1.25, 1.5, 2], pattern: [0.5, 0, 1, 0.5, 0, 0.5, 1, 0], minimum: 1.9, longest: 3.05,
                      stepsBySeconds: true, anchorsZones: false, anchorsChapters: false, endsOnBar: true, cutsOnBeats: true, videoOnBars: true, denser: 0, closingPhrase: false),
        motion: .init(people: [.push, .pull], scenery: [.across, .push, .pull, .along],
                      zoomPerSecond: 0.018, zoom: 0.03...0.06, shiftPerSecond: 0.014, shift: 0.02...0.045, centring: 0.35),
        framing: .init(fillCrop: 0.26), similar: 0.75, spreadsVideo: true, snap: .init(),
        joints: .init(maximum: 0),
        color: .init(contrast: 1.02, saturation: 1.1, warmth: 0.14, contrastRange: 0.9...1.16, saturationRange: 0.85...1.2, warmthLimit: 0.3),
        ending: .init(fadeFrames: 30))

    static let all = [cinema, drive, romance, story, celebration]

    /// The template with this id, in any case; nil: unknown.
    static func named(_ id: String?) -> MontageTemplate? {
        id.flatMap { id in all.first { $0.id == id.uppercased() } }
    }
}

nonisolated extension MontageDirection {
    /// Rules of the film: its template, Cinema without one (earlier revisions) or with an unknown one.
    var rules: MontageTemplate { MontageTemplate.named(template?.id) ?? .cinema }
    /// Rules of one group of PHOTO: its panels or its prints.
    func rules(of group: PanelGroup) -> MontageTemplate.Panels? { group.layout == MontagePanelPolicy.prints ? rules.pile?.prints : rules.panels }
}
