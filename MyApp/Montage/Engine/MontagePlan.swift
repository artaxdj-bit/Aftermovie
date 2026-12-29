import Foundation

/// Independent planning contract. It is deliberately not a Renderer command or a revision migration.
nonisolated struct MontageDirection: Codable, Equatable, Sendable {
    struct Selection: Codable, Equatable, Sendable {
        let mediaID: String
        let kind: String // PHOTO or VIDEO
        var eventID: String? = nil // request-local eN, resolved only through the frozen bindings
    }
    struct Scene: Codable, Equatable, Sendable {
        let id: String
        var title: String? = nil
        /// Scene budget: 0 in a parsed answer; FilmArcTiming assigns it from the film arc before planning.
        let seconds: Double
        let mood: String
        let selections: [Selection]
        func with(_ selections: [Selection]) -> Self { .init(id: id, title: title, seconds: seconds, mood: mood, selections: selections) }
    }
    struct Color: Codable, Equatable, Sendable {
        let instruction: String
        var warmth: Double = 0 // normalized creative offset, -1...1
        var saturation: Double = 1
        var contrast: Double = 1
        var shadowHueDegrees: Double? = nil
        var highlightHueDegrees: Double? = nil
    }
    let concept: String
    let color: Color
    var scenes: [Scene]
    var originalText: String? = nil
    var targetSeconds: Double? = nil
    /// Montage template of the film (`rules`); nil: Cinema, as in every earlier plan.
    var template: MontageTemplate.Reference? = nil
    /// Materials stand in the order they were shot (`MontageCaptureOrder`); nil: Gemma's order.
    var capturedOrder: Bool? = nil
    /// Media IDs of every pile of prints (`MontagePanelPolicy.piles`), in film order; nil: none.
    var piles: [[String]]? = nil
    /// PHOTO shown together (`MontagePanelPolicy`), by film position; nil: none.
    var panels: [PanelGroup]? = nil
    struct PanelGroup: Codable, Equatable, Sendable {
        let first: Int
        let count: Int
        let layout: String
    }
    /// Whole-film shot lengths (FilmArcTiming); nil only in a parsed answer before MontageEngine plans it.
    var filmTiming: FilmTiming? = nil
    struct FilmTiming: Codable, Equatable, Sendable {
        let revision: String
        /// Film length T asked for (global DURATION, else the arc length of all kept materials up to `MontageTemplate.Lengths.film`), before window limits shortened it.
        let requestedSeconds: Double
        /// Earlier plans: VIDEO positions that dropped out after the selection (too short an Event window): position in
        /// the film before removal; their time went to the neighbours. nil: none; new plans never set it.
        var removed: [Removed]? = nil
        struct Removed: Codable, Equatable, Sendable { let position: Int }
        /// Seconds of every shot of a film the user took a shot out of (`MontageShotRemoval`); its panels stay as they were
        /// too. nil: the track or the arc gives the lengths.
        var lengths: [Double]? = nil
    }
    /// Film lines of the answer (executed only by FilmArcTiming): TEMPO SLOW / MODERATE / FAST (nil: absent or unknown,
    /// executed as MODERATE), HERO lines (id m30 or m33:e2, role OPEN / PEAK / CLOSE) and DROP ids. nil: none in the answer.
    var tempo: String? = nil
    var heroes: [Hero]? = nil
    var dropped: [String]? = nil
    struct Hero: Codable, Equatable, Sendable { let id: String; let role: String }
    /// Music of the film. In a parsed answer only `track` (TRACK tN or NONE of the answer); in a plan the track that
    /// plays, resolved by CreativeDirector (`attached`). nil: no music (earlier plans have no field). FilmArcTiming
    /// limits T to `usableSeconds`; with `layoutRevision` the film is cut to the track (`TrackLayout`), with the
    /// `snapRevision` of earlier plans the joints of the arc move to the beat grid.
    var music: Music? = nil
    struct Music: Codable, Equatable, Sendable {
        /// tN of the library list Gemma saw (TRACK or the TEMPO fallback), `user` (own track) or, parsed only, NONE.
        let track: String
        /// Fingerprint of the track file (MusicAnalysis.SourceRevision); nil only in a parsed answer.
        var trackKey: String? = nil
        /// Track second at film frame 0 (soundStart) and track seconds from there to its end.
        var sourceStart: Double = 0
        var usableSeconds: Double? = nil
        var beatsPerMinute: Double? = nil
        /// Beats and bar starts in film seconds (track time − sourceStart), within [0, usableSeconds].
        var beats: [Double] = []
        var bars: [Double] = []
        /// Beat snap of the joints of earlier plans (FilmArcTiming.snapRevision); new plans never set it.
        var snapRevision: String? = nil
        /// Constant render gain from the track's integrated loudness (`MusicTrackAnalyzer.gain`), 0…1.
        var gain: Double? = nil
        /// Track layout of the cut (TrackLayout.revision); nil: the arc. FilmArcTiming clears it when the layout does not apply.
        var layoutRevision: String? = nil
        /// Downbeat phase correction already applied to `beats`, `bars`, `zones`, `segments` and `phrases` (zero: no input yet).
        var downbeatShift: TrackLayout.DownbeatShift? = nil
        /// Sections with their energy zones; segment and phrase boundaries. Film seconds within [0, usableSeconds].
        var zones: [TrackLayout.Zone]? = nil
        var segments: [Double]? = nil
        var phrases: [Double]? = nil
        /// How the music of the film ends (`MusicEnding`); nil in earlier plans: with the final picture fade.
        var ending: MusicEnding? = nil

        /// Where a film cut by the arc ends: with the track, else at the phrase end nearest `film`. nil: no phrase end, or an earlier plan.
        /// `named`: `film` is a length the request names, the end is then at most `FilmArcTiming.shortfall` away, else `film` itself.
        func ending(near film: Double, most: Double, named: Bool) -> (seconds: Double, style: MusicEnding.Style)? {
            guard let ending else { return nil }
            func near(_ end: Double) -> Bool { !named || abs(end - film) <= film * FilmArcTiming.shortfall }
            if let end = ending.trackEnd(near: film, track: FilmArcTiming.musicLimit(usableSeconds ?? 0)), end <= most + 1e-9, near(end) { return (end, .native) }
            return phrases?.filter { $0 > 0 && $0 <= most + 1e-9 }.min { abs($0 - film) < abs($1 - film) }.map { (near($0) ? $0 : film, .fade) }
        }

        /// The track as a plan uses it: film frame 0 = soundStart, the film is cut to its layout (`TrackLayout.attach`).
        static func attached(track: String, analysis: MusicAnalysis, ending style: MusicEnding.Style? = nil, asked: Bool = false) -> Music {
            let start = analysis.soundStart, usable = analysis.duration - start
            // soundStart is a beat on a reliable rhythm, so that beat becomes 0.
            let layout = TrackLayout.attach(analysis, shift: .zero)
            return .init(track: track, trackKey: analysis.sourceRevision.fingerprint, sourceStart: start, usableSeconds: usable,
                         beatsPerMinute: analysis.beatsPerMinute, beats: layout.beats, bars: layout.bars,
                         gain: MusicTrackAnalyzer.gain(integratedLoudness: analysis.integratedLoudness),
                         layoutRevision: TrackLayout.revision, downbeatShift: .zero, zones: layout.zones,
                         segments: layout.segments, phrases: layout.phrases,
                         ending: style.map { .init(style: $0, asked: asked, analysis: analysis, phrases: layout.phrases) })
        }

        /// A library track (tN), not the user's own.
        var fromLibrary: Bool { track != "user" }

        /// The project's selection as this plan renders it: film frame 0 = sourceStart, the plan's gain, no repeat.
        func placing(_ selection: MusicSelection) -> MusicSelection {
            var placed = selection
            placed.offset = 0; placed.trimStart = sourceStart; placed.trimEnd = nil
            if let gain { placed.gain = gain }
            return placed
        }
    }
}

/// A frozen read-only projection. Callers must use the same aliases/bindings Gemma saw.
nonisolated struct MontageEvidence: Codable, Equatable, Sendable {
    struct Interval: Codable, Equatable, Sendable { let start: Double; let end: Double }
    struct Point: Codable, Equatable, Sendable { let x: Double; let y: Double }
    struct Sample: Codable, Equatable, Sendable {
        var pts: Double? = nil // nil for PHOTO
        var quality: Double? = nil
        var brightness: Double? = nil
        var warmth: Double? = nil
        var subject: Point? = nil // legacy top-left anchor; policies use Geometry bottom-left boxes
        var subjectMargin: Double? = nil // distance of the entire protected subject box to source edges
    }
    /// Same bottom-left, display-oriented coordinate system as GeometryPlanner/Vision.
    struct Region: Codable, Equatable, Sendable {
        let kind: String
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        var confidence: Double? = nil
        var sampleIndex: Int = 0
        var sourceTime: Double? = nil
        let provenance: String
    }
    struct Geometry: Codable, Equatable, Sendable {
        let width: Int
        let height: Int
        let regions: [Region]
        var sceneHints: [String] = [] // descriptive evidence only; never authorizes crop
    }
    struct VideoTrimEvidence: Codable, Equatable, Sendable {
        struct Frame: Codable, Equatable, Sendable {
            let value: Int64
            let timescale: Int32
            var pts: Double { Double(value) / Double(timescale) }
        }
        struct Change: Codable, Equatable, Sendable {
            let precedingPTS: Double
            let pts: Double
            let difference: Double
        }
        let revision: String
        let sourceFingerprint: String
        let frames: [Frame] // decoded native presentation times, strictly increasing
        let covered: [Interval]
        let uncertain: [Interval]
        let cuts: [Interval] // brackets, never semantic action boundaries
        let changes: [Change]
        let observations: [VideoEventAnalysis.Observation] // supplemental; original events stay frozen
    }
    struct Media: Codable, Equatable, Sendable {
        let alias: String
        let canonicalID: UUID
        let kind: String
        var duration: Double? = nil
        var allowed: [Interval] = [] // technical usable ranges minus avoid; not event support
        var events: VideoEventAnalysis? = nil
        var eventBindings: [String: String] = [:]
        var implicitEventID: String? = nil
        var content: [String] = []
        var shotScale: String? = nil
        var complexity: Double? = nil
        var samples: [Sample] = []
        var geometry: Geometry? = nil
        var videoTrimEvidence: VideoTrimEvidence? = nil
        var cinematicData: CinematicMontageEvidence.Media? = nil
    }
    let snapshotID: String
    let media: [Media]
    var boundaries: [MontageBoundaryEvidence]? = nil
}

nonisolated struct MontagePlan: Codable, Equatable, Sendable {
    var cinematicInputs: [CinematicMontageEvidence.Selected]? = nil
    struct TrimCandidate: Codable, Equatable, Sendable {
        let sourceStart: Double
        let sourceEnd: Double
        let score: Double
        let accepted: Bool
        var selected: Bool = false
        let reasons: [String]
    }
    struct TrimAudit: Codable, Equatable, Sendable {
        let requestedSeconds: Double
        let policyRevision: String
        let event: VideoEventAnalysis.Event
        let originalObservations: [VideoEventAnalysis.Observation]
        let supplementalObservations: [VideoEventAnalysis.Observation]
        let transitions: [VideoEventAnalysis.Transition]
        let unassignedObservationIndices: [Int]
        let candidates: [TrimCandidate]
        let continuity: String
        let maximumSemanticGap: Double
        let rationale: [String]
        let startFrame: MontageEvidence.VideoTrimEvidence.Frame
        let endFrame: MontageEvidence.VideoTrimEvidence.Frame
    }
    struct Trim: Codable, Equatable, Sendable {
        let eventID: String // persisted internal event ID
        let requestedEventID: String?
        let sourceStart: Double
        let sourceEnd: Double
        let supportingPTS: [Double] // original Double source PTS, never rounded text times
        let evidenceIndices: [Int]
        let uncertainty: [String]
        var audit: TrimAudit? = nil
    }
    struct Camera: Codable, Equatable, Sendable {
        struct Key: Codable, Equatable, Sendable {
            let frame: Int
            let center: MontageEvidence.Point
            let scale: Double
        }
        let movement: String
        let curve: String
        let keys: [Key]
        var rationale: String = ""
        /// Authoritative source-pixel -> output-pixel affine endpoints [a,b,c,d,tx,ty].
        /// Interpolate all six components with velocityTiming when present, otherwise smoothstep;
        /// center/scale keys are derived descriptors.
        var affineEndpoints: [[Double]] = []
        var safety: Safety? = nil
        var motionWindow: CameraPath.MotionWindow? = nil
        var velocityTiming: CameraPath.VelocityTiming? = nil
    }
    struct Safety: Codable, Equatable, Sendable {
        let status: String
        let checkedIntervals: Int
        let pathSignature: String
        let detail: String
    }
    struct Composition: Codable, Equatable, Sendable {
        let mode: String
        let anchor: MontageEvidence.Point
        let maximumCropFraction: Double
        let protectSkinAndFaces: Bool
        let rationale: String
        var sourceWidth: Int? = nil
        var sourceHeight: Int? = nil
        var outputWidth: Int = 1280
        var outputHeight: Int = 720
        var baselineAffine: [Double] = []
        var protectedRegions: [MontageEvidence.Region] = []
        var background: String? = nil // explicit Smart Fill choice; nil is legacy schema-3 behavior
    }
    struct Color: Codable, Equatable, Sendable {
        struct SplitTone: Codable, Equatable, Sendable {
            let shadowHueDegrees: Double
            let highlightHueDegrees: Double
            let strength: Double
            let luminancePivot: Double
            let excludeSkin: Bool
        }
        let exposureEV: Double
        let warmth: Double
        let saturation: Double
        let contrast: Double
        let skinProtection: Double
        let highlightRollOff: Double
        let workingSpace: String
        let instruction: String
        let evidence: String
        var splitTone: SplitTone? = nil
        /// The source has no colour of its own (`MontageColorPolicy.sparingColourless`): the renderer leaves it without warmth and split tone.
        var colourless: Bool? = nil
    }
    struct Transition: Codable, Equatable, Sendable {
        let technique: String
        /// Incoming in-shot window: no hidden handles or double-counted scene time.
        let frames: Int
        let curve: String
        let fromOccurrence: Int?
        let rationale: String
        var boundary: MontageBoundaryDecision? = nil
        /// Renderer field: the outgoing VIDEO keeps playing for these frames under the incoming window.
        /// Set by `Joints.continuesVideo`; nil: held terminal frame.
        var outgoingFrames: Int? = nil
    }
    struct Accent: Codable, Equatable, Sendable {
        let revision: String
        let startFrame: Int
        let peakFrame: Int
        let endFrame: Int
        let exposureEV: Double
        let saturation: Double
        let scale: CameraPath.ScaleAccent?
        let safety: Safety?
        func weight(at frame: Double) -> Double {
            guard frame > Double(startFrame), frame < Double(endFrame) else { return 0 }
            let u = frame <= Double(peakFrame) ? (frame-Double(startFrame))/Double(peakFrame-startFrame) : (Double(endFrame)-frame)/Double(endFrame-peakFrame)
            return u*u*(3-2*u)
        }
    }
    struct Technique: Codable, Equatable, Sendable {
        let name: String
        let intensity: Double
        let rationale: String
        var accent: Accent? = nil
    }
    struct Shot: Codable, Equatable, Sendable {
        let occurrence: Int
        let sceneID: String
        let selection: MontageDirection.Selection
        let canonicalID: UUID
        let startFrame: Int
        let endFrame: Int
        let trim: Trim?
        let playbackRate: Double
        let camera: Camera
        let composition: Composition
        var transition: Transition
        let technique: Technique
        var color: Color
        var rendererRequirements: [String]
        /// The first shot out of black (`MontageTemplate.Reveal`): black and white that fills with colour. Earlier plans decode nil.
        var reveal: Reveal? = nil
        struct Reveal: Codable, Equatable, Sendable {
            let fadeFrames: Int
            let colourFrames: Int
            private static func eased(_ frame: Int, _ frames: Int) -> Double { let u = min(1, max(0, Double(frame) / Double(max(1, frames)))); return u * u * (3 - 2 * u) }
            /// Light and share of the colour at a frame of the shot, 0…1.
            func light(at frame: Int) -> Double { Self.eased(frame, fadeFrames) }
            func colour(at frame: Int) -> Double { Self.eased(frame - fadeFrames / 2, colourFrames - fadeFrames / 2) }
        }
        /// The picture becomes a snapshot in a white frame after one soft flash (`MontageSnapPolicy`); nil: it does not.
        var snap: Snap? = nil
        struct Snap: Codable, Equatable, Sendable {
            /// Shot frame of the flash; the VIDEO frame held from there to the cut, nil for a PHOTO.
            let flashFrame: Int
            let heldFrame: Int?
            let light: Double
            let scale: Double
            let border: Double
            /// Shot frame whose source picture is shown at a frame of the shot.
            func source(at frame: Int) -> Int { frame >= flashFrame ? heldFrame ?? frame : frame }
            /// Light of the flash over the picture, 0…`light`: up within two frames, away within ten.
            func flash(at frame: Int) -> Double {
                let t = frame - flashFrame
                guard t >= 0, t <= 11 else { return 0 }
                let u = t < 2 ? [0.6, 1][t] : 1 - Double(t - 1) / 11
                return light * u * u
            }
            /// How far the picture has become the snapshot, 0…1.
            func settled(at frame: Int) -> Double { let u = min(1, max(0, Double(frame - flashFrame + 2) / 9)); return 1 - (1 - u) * (1 - u) * (1 - u) }
        }
        /// Optional terminal output fade; source clock/Trim remain untouched. Legacy plans decode nil.
        var fadeOutFrames: Int? = nil
        var flow: CinematicSceneDirector.ShotDirection? = nil
        /// The shot shows these PHOTO in panels instead of its composition: earlier ones of the group, then its own; the plate
        /// behind them is the blurred first PHOTO.
        var panels: [Panel]? = nil
    }
    struct Panel: Codable, Equatable, Sendable {
        let canonicalID: UUID
        let sourceWidth: Int
        let sourceHeight: Int
        /// x, y, width, height of the panel, output pixels, origin bottom left.
        let cell: [Double]
        /// Source pixels → output pixels at the start and the end of the panel's move (smoothstep over its frames).
        let affineEndpoints: [[Double]]
        /// Film frames of the panel: its entry and the end of the group.
        let startFrame: Int
        let endFrame: Int
        let enterFrames: Int
        /// White edge around the cell, output pixels.
        let border: Double
        let color: Color
        /// A paper print: tilt about the cell's centre, degrees counterclockwise, and the wider lower edge; nil: a grid panel.
        var angle: Double? = nil
        var foot: Double? = nil
    }
    struct Scene: Codable, Equatable, Sendable {
        let direction: MontageDirection.Scene
        let startFrame: Int
        let endFrame: Int
        let timing: TimingSolver.Result
        let compatibilityDecisions: [String]
    }
    let schemaVersion: Int
    let engineVersion: String
    let snapshotID: String
    let direction: MontageDirection
    let framesPerSecond: Int
    let durationFrames: Int
    let scenes: [Scene]
    var shots: [Shot]
    let rendererRequirements: [String]
    /// Fade of the music at the end of the film: a short tail after the last hit, none to speak of after the track's own
    /// end, else a long one under the last shot; earlier plans fade with the picture.
    var musicFadeOutFrames: Int? {
        guard let last = shots.last, let ending = direction.music?.ending else { return shots.last?.fadeOutFrames }
        switch ending.style {
        case .hit: return MusicEnding.tailFrames - 4
        case .native where Double(durationFrames) / 30 >= ending.soundEnd - 0.05: return 3
        default: return max(last.fadeOutFrames ?? 0, min(MusicEnding.fadeFrames, last.endFrame - last.startFrame))
        }
    }
}
