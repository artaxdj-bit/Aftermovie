import Foundation

nonisolated struct MusicSelection: Codable, Sendable {
    /// The user's own track, or a track the director picked from the music library.
    enum Origin: String, Codable, Sendable { case user, library }

    var sourcePath: String
    var sourceAccess: SourceAccess.Reference?
    /// Placement on the output timeline, in seconds.
    var offset: TimeInterval
    var trimStart: TimeInterval = 0
    var trimEnd: TimeInterval? = nil
    /// Linear volume, limited to unity by the editor and render compiler.
    var gain: Double = 1
    /// Absent in earlier selections, which are all the user's own track.
    var origin: Origin = .user

    private enum CodingKeys: String, CodingKey { case sourcePath, sourceAccess, offset, trimStart, trimEnd, gain, origin }

    init(sourcePath: String, offset: TimeInterval, trimStart: TimeInterval = 0,
         trimEnd: TimeInterval? = nil, gain: Double = 1,
         sourceAccess: SourceAccess.Reference? = nil, origin: Origin = .user) {
        self.sourcePath = sourcePath
        self.sourceAccess = sourceAccess
        self.offset = offset
        self.trimStart = trimStart
        self.trimEnd = trimEnd
        self.gain = gain
        self.origin = origin
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        sourcePath = try values.decode(String.self, forKey: .sourcePath)
        sourceAccess = try values.decodeIfPresent(SourceAccess.Reference.self, forKey: .sourceAccess)
        offset = try values.decode(TimeInterval.self, forKey: .offset)
        trimStart = try values.decodeIfPresent(TimeInterval.self, forKey: .trimStart) ?? 0
        trimEnd = try values.decodeIfPresent(TimeInterval.self, forKey: .trimEnd)
        gain = try values.decodeIfPresent(Double.self, forKey: .gain) ?? 1
        origin = try values.decodeIfPresent(Origin.self, forKey: .origin) ?? .user
    }
}

/// Character of a library track: the name of its top folder in the music library, never a measurement.
/// A user's own track has no character.
nonisolated enum MusicCharacter: String, Codable, Sendable {
    case slow, medium, fast

    static let folders: [String: MusicCharacter] = ["slow": .slow, "medium": .medium, "fast": .fast,
                                                    "chill": .slow, "indie pop summer": .medium, "tropical": .fast]

    init?(folder: String) {
        guard let value = Self.folders[folder.lowercased()] else { return nil }
        self = value
    }
}

/// Track analysis, schema 2: a projection of Apple MusicUnderstanding results (`MusicTrackAnalyzer`), not Apple's own
/// encoding. Times are seconds of the track file. Storage keys are snake_case, so no field name has two capitals in a row.
nonisolated struct MusicAnalysis: Codable, Sendable {
    struct SourceRevision: Codable, Sendable, Equatable {
        let byteCount: Int64
        let modificationTimeNanoseconds: Int64
        let fingerprint: String
    }
    struct Point: Codable, Sendable {
        let time: TimeInterval
        let value: Double
    }
    struct Range: Codable, Sendable {
        let start: TimeInterval
        let end: TimeInterval
    }
    /// Read first: a payload of another schema or producer revision is stale, never a decoding failure.
    struct Header: Decodable {
        let schemaVersion: Int
        let producerRevision: String?
    }

    let schemaVersion: Int
    let producer: String
    let producerRevision: String
    /// Diagnostics only; an OS update does not invalidate an analysis.
    let osBuild: String
    let sourceRevision: SourceRevision
    let duration: TimeInterval
    let beatsPerMinute: Double?
    let beats: [TimeInterval]
    let bars: [TimeInterval]
    /// Integrated loudness of the whole track, LUFS.
    let integratedLoudness: Double
    /// Peak level, dB.
    let peakLevel: Double
    /// Short-term loudness (3 s window), LUFS, thinned to 2 Hz.
    let shortTerm: [Point]
    /// First sound of the track; on a reliable rhythm the nearest beat within half a beat.
    let soundStart: TimeInterval
    /// Share of the track time inside the drum ranges.
    let drumCoverage: Double
    let sections: [Range]
    /// Structure segments (4 bars in the measured library), between sections and phrases.
    let segments: [Range]
    let phrases: [Range]
    /// Drum activity 0…1 of instrument activity, thinned to 10 Hz.
    let drumActivity: [Point]
    /// Rhythm reliability over the whole usable track [soundStart, duration].
    let rhythmReliable: Bool
    let analysisSeconds: TimeInterval
    let measuredAt: Date
    /// Last audible moment of the track; nil in an analysis of `mu-2`.
    var soundEnd: TimeInterval? = nil
    /// Phrase boundaries where a strong beat lands (`MusicTrackAnalyzer.hits`): a film can end on them. nil as above.
    var hits: [Point]? = nil

    static let currentSchemaVersion = 2
    static let producerName = "MusicUnderstanding"
    static let currentProducerRevision = "mu-3"
    /// The user's own track keeps an analysis without `soundEnd` and `hits`; the library is analysed again.
    static let readableProducerRevisions: Set<String> = ["mu-2", currentProducerRevision]
}
