import Foundation

nonisolated struct DirectorHardConstraints: Codable, Sendable {
    var excludedMediaIDs: [String] = []
    var pinnedMediaIDs: [String] = []
    var lockedRanges: [LockedRange] = []
}

/// Music of the film as the Director sees it: none, the user's own track with its analysis (no track list, TRACK is not
/// asked; nil: no current analysis), or the analysed tracks of the music library (Gemma picks one by TRACK,
/// `CreativeDirector`). The chosen track's analysis becomes `MontageDirection.music`.
nonisolated enum DirectorMusicContext: Sendable {
    /// One analysed library track; `usableSeconds` = duration − soundStart.
    struct LibraryTrack: Sendable, Equatable {
        let key: String
        let relativePath: String
        let character: MusicCharacter?
        let usableSeconds: Double
        let beatsPerMinute: Double?
        let drumCoverage: Double
        /// The track's `MusicAnalysis` file in the catalog cache.
        let analysis: URL

        /// A catalog track that was analysed (its analysis in `cache`); nil when its analysis failed.
        static func analysed(_ track: MusicLibrary.Track, cache: URL) -> Self? {
            guard let file = track.analysisFile, let duration = track.duration, let soundStart = track.soundStart,
                  let drums = track.drumCoverage else { return nil }
            return .init(key: track.sourceRevision.fingerprint, relativePath: track.relativePath, character: track.character,
                         usableSeconds: duration - soundStart, beatsPerMinute: track.beatsPerMinute,
                         drumCoverage: drums, analysis: cache.appendingPathComponent(file))
        }
    }
    /// A library track listed to Gemma under its prompt id `tN`.
    struct ListedTrack: Sendable, Equatable {
        let id: String
        let track: LibraryTrack
    }

    case none
    case user(MusicAnalysis?)
    case library([LibraryTrack])

    /// Library tracks with `usableSeconds ≥ minimumSeconds`, in catalog order, as t1, t2, … When no track is that long,
    /// every track is listed (the film is then cut to the chosen track, `FilmArcTiming`).
    static func listed(_ tracks: [LibraryTrack], minimumSeconds: Double) -> [ListedTrack] {
        let long = tracks.filter { $0.usableSeconds >= minimumSeconds }
        return (long.isEmpty ? tracks : long).enumerated().map { .init(id: "t\($0.offset + 1)", track: $0.element) }
    }

    /// Track when the answer names none (or no listed one): the class of TEMPO (SLOW → slow, FAST → fast, otherwise
    /// medium), then the other classes (medium first), then tracks without a class. Within a class: BPM closest to the
    /// median BPM of that class over the whole library (no BPM last), then longer, then key.
    static func fallback(tempo: String?, listed: [ListedTrack], library: [LibraryTrack]) -> ListedTrack? {
        let wanted: MusicCharacter = switch tempo.flatMap(FilmArcTiming.tempoKey) {
        case "SLOW": .slow
        case "FAST": .fast
        default: .medium
        }
        let order: [MusicCharacter?] = [wanted] + [MusicCharacter.medium, .slow, .fast].filter { $0 != wanted } + [nil]
        for character in order {
            let candidates = listed.filter { $0.track.character == character }
            guard !candidates.isEmpty else { continue }
            let bpms = library.filter { $0.character == character }.compactMap(\.beatsPerMinute).sorted()
            let median = bpms.isEmpty ? nil : bpms.count % 2 == 1 ? bpms[bpms.count / 2] : (bpms[bpms.count / 2 - 1] + bpms[bpms.count / 2]) / 2
            func distance(_ track: LibraryTrack) -> Double {
                guard let median, let bpm = track.beatsPerMinute else { return .infinity }
                return abs(bpm - median)
            }
            return candidates.min { a, b in
                let da = distance(a.track), db = distance(b.track)
                if da != db { return da < db }
                if a.track.usableSeconds != b.track.usableSeconds { return a.track.usableSeconds > b.track.usableSeconds }
                return a.track.key < b.track.key
            }
        }
        return nil
    }
}

nonisolated enum DirectorFailure: LocalizedError {
    case invalid([GenerationIssue])
    case format(String)
    case blocked(String)
    case outputLimit(String)
    case timeout(String)
    case context(String, Int)
    case memory(Int)
    /// Only videos, and none has a segment for a film.
    case noMaterial
    var errorDescription: String? {
        switch self {
        case .invalid(let issues): "Gemma Director returned an invalid plan: " + issues.map(\.description).joined(separator: "; ")

        case .blocked(let reason): "Director cannot fulfill this request: " + reason
        case .format(let detail): "Invalid Director response: \(detail)"
        case .outputLimit(let phase): "Director output limit reached in \(phase); no alternate montage was created."
        case .timeout(let phase): "Director time limit reached in \(phase); no alternate montage was created."
        case .context(let phase, let count): "Director \(phase) requires \(count) input tokens; input plus reserved output exceeds the 32768-token context. No brief, index or evidence was truncated."
        case .noMaterial: "No video has a segment for a film and there are no photos."
        case .memory(let bytes): "Director MLX active memory exceeded the 20 GiB guard (\(bytes) bytes)."
        }
    }
}
