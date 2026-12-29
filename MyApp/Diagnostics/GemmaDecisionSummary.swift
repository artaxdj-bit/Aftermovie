import Foundation

/// What Gemma decided in one Generate run, as a read-only text. The decision is the answer parsed by
/// `MontageDirectionParser` (the same reader CreativeDirector feeds to MontageEngine) from the raw "Concept" (TEMPO,
/// TRACK, DURATION) and "Creative direction" responses the run stored; the track is the one in the plan
/// (`direction.music`). No stage names are read, nothing runs.
nonisolated enum GemmaDecisionSummary {
    struct Content: Sendable, Equatable {
        /// CHAPTERS, TEMPLATE (when the plan or the answer has it), TEMPO, TRACK, DURATION (when the answer has it), HERO, DROP.
        let summary: String
        /// The raw answers: "Concept" (when stored), then "Creative direction".
        let raw: String
        /// The text «Copy» puts on the pasteboard: the block and the raw answer.
        var copyText: String { summary + "\n\nGEMMA RESPONSE\n" + raw }
    }

    static func make(_ run: MontageRunDiagnostic) -> Content? {
        let calls = run.directorRun?.calls ?? []
        guard let raw = calls.last(where: { $0.phase == "Creative direction" })?.response else { return nil }
        let direction = run.timelinePlan?.request.intent.montagePlan?.direction
        return make(concept: calls.last(where: { $0.phase == "Concept" })?.response, raw: raw, planMusic: direction?.music,
                    template: direction?.template, chosen: run.controls.resolved.template != nil)
    }

    /// `concept`: the concept answer (TEMPO / TRACK / DURATION; nil: a one-answer run, `raw` carries them).
    /// `planMusic`: the track the plan plays (`tN`, or `user`); nil when the plan has no music.
    static func make(concept: String? = nil, raw: String, planMusic: MontageDirection.Music?,
                     template: MontageTemplate.Reference? = nil, chosen: Bool = false) -> Content {
        let shown = concept.map { $0 + "\n\n" + raw } ?? raw
        // The kinds are unknown here; as VIDEO every id of the answer is accepted as written, so the parser reads the whole answer.
        let ids = matches(#"\bm\d+\b"#, in: raw)
        let tracks = Set(matches(#"\bt\d+\b"#, in: shown))
        guard let direction = (try? MontageDirectionParser.parseReport(
            raw, sourceTypes: Dictionary(ids.map { ($0, "VIDEO") }, uniquingKeysWith: { a, _ in a }),
            trackIDs: tracks, film: concept.flatMap { try? MontageDirectionParser.parseFilm($0, trackIDs: tracks).film }))?.direction else {
            return .init(summary: "GEMMA DECISION\nThe answer was not parsed.", raw: shown)
        }
        var lines = ["GEMMA DECISION", "CHAPTERS: \(direction.scenes.count)"]
        for (index, scene) in direction.scenes.enumerated() {
            let title = scene.title.map { " \($0)" } ?? ""
            lines.append("  \(index + 1).\(title) — \(scene.selections.count) materials")
        }
        let film = concept.flatMap { try? MontageDirectionParser.parseFilm($0, trackIDs: tracks).film }
        if let template {
            lines.append("TEMPLATE: \(template.id) (\(chosen ? "user" : film?.template == template.id ? "Gemma" : "default"))")
        } else if let id = film?.template { lines.append("TEMPLATE: \(id)") }
        lines.append("TEMPO: \(direction.tempo ?? "none (executed as \(FilmArcTiming.defaultTempo))")")
        lines.append("TRACK: \(track(answered: direction.music?.track, plan: planMusic?.track))")
        if let seconds = direction.targetSeconds { lines.append("DURATION: \(Int(seconds.rounded())) s") }
        lines.append("HERO: " + (direction.heroes.map { $0.map { "\($0.id) \($0.role)" }.joined(separator: ", ") } ?? "none"))
        lines.append("DROP: " + (direction.dropped.map { $0.joined(separator: ", ") } ?? "none"))
        return .init(summary: lines.joined(separator: "\n"), raw: shown)
    }

    /// `answered`: TRACK of the answer (tN or NONE); `plan`: the track that plays.
    private static func track(answered: String?, plan: String?) -> String {
        switch plan {
        case "user": return "own track"
        case let id?: return id == answered ? "\(id) (Gemma)" : "\(id) (fallback by TEMPO)"
        case nil: return answered == "NONE" ? "NONE (Gemma), film without music" : "none"
        }
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        return regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            .compactMap { Range($0.range, in: text).map { String(text[$0]).lowercased() } }
    }
}
