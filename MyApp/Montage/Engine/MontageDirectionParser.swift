import Foundation

/// Reader for scene-level Gemma plans. Does not call or change Gemma prompts/GMI.
/// Structural errors (no concept or scenes, a scene without MEDIA, no known material at all, duplicate global DURATION) reject the answer.
/// The first COLOR wins, a missing COLOR or MOOD is a calm one; both are logged.
/// One wrong material never does (`material`): an Event number of a PHOTO is dropped and the PHOTO stays; an id
/// outside the frozen snapshot and a repeat of a PHOTO already taken are logged and skipped, a scene left empty by that goes too.
/// An Event a VIDEO does not have stays as named: `FilmArcTiming.choosingEvents` puts the longest one in its place.
/// Before the first scene: CONCEPT / IDEA and plain text form the concept, DURATION is the film length T; any other
/// Latin `KEY:` line (LOOK, TRANSITIONS included) is skipped and logged. A scene carries only its title, MOOD and
/// MEDIA (`seconds == 0`: FilmArcTiming assigns the time); any other scene line (DURATION, RHYTHM, SCENARIOS, TEMPLATE
/// included) is skipped and logged, bracketed title text (a `(10s)` budget included) is dropped from the title.
/// Film lines (anywhere in the answer): TEMPO SLOW / MODERATE / FAST (first value wins; absent → MODERATE without a note,
/// unknown → logged), HERO <id> OPEN|PEAK|CLOSE (several pairs per line separated by | or a comma; at most 1 OPEN, 1 CLOSE,
/// 4 PEAK, one role per id) and DROP <id>; an id outside the frozen snapshot or an unreadable line is logged and skipped.
/// TRACK tN | NONE (anywhere): read only when tracks were listed (`trackIDs`); the first listed id or NONE wins, an unknown
/// id, a repeat or a TRACK that was not asked is logged and skipped; the value goes to `direction.music.track`
/// (CreativeDirector resolves it). TRACK never makes a structural error.
/// Two-call answers (CreativeDirector): `parseFilm` reads TEMPO / TRACK / DURATION of the concept answer by the same
/// rules (DURATION anywhere in it, every other line logged and skipped); `parseReport(_:film:)` then takes them from
/// `film`, and the direction answer's own TEMPO / TRACK / DURATION lines are logged and skipped.
nonisolated enum MontageDirectionParser {
    /// What stands in for a COLOR or a MOOD the answer left out.
    static let calmColor = "natural", calmMood = "CALM"
    struct Report: Sendable {
        let direction: MontageDirection
        /// Readable log of skipped lines and values ("SCENE n: …").
        let notes: [String]
    }
    /// TEMPO / TRACK / DURATION of the film (the concept answer, or the lines of a whole answer).
    struct Film: Sendable, Equatable {
        var targetSeconds: Double? = nil
        var tempo: String? = nil
        var track: String? = nil
        /// Id of a known montage template (TEMPLATE of the concept answer); nil: absent or unknown.
        var template: String? = nil
    }
    /// Parses and writes the skip log to the current Generate workflow (stage "Gemma parse: skipped lines").
    static func parse(_ text: String, sourceTypes: [String: String] = [:], trackIDs: Set<String>? = nil, film: Film? = nil) throws -> Report {
        let report = try parseReport(text, sourceTypes: sourceTypes, trackIDs: trackIDs, film: film)
        if !report.notes.isEmpty, let id = GenerateWorkflow.current?.begin("Gemma parse: skipped lines") {
            GenerateWorkflow.current?.end(id, detail: report.notes.joined(separator: "\n"))
        }
        return report
    }

    static func captures(_ pattern: String, _ line: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1..<match.numberOfRanges).map { Range(match.range(at: $0), in: line).map { String(line[$0]) } ?? "" }
    }
    /// The material an id of an answer names. A PHOTO has no Events: a number after it means nothing. nil: no such material in
    /// the snapshot. The Event of a VIDEO is not checked here.
    static func material(_ id: String, sourceTypes: [String: String]) -> MontageDirection.Selection? {
        guard let id = captures(#"^(m\d+)(?::(e\d+))?$"#, id)?.map({ $0.lowercased() }), let kind = sourceTypes[id[0]], ["PHOTO", "VIDEO"].contains(kind) else { return nil }
        return .init(mediaID: id[0], kind: kind, eventID: kind == "PHOTO" || id[1].isEmpty ? nil : id[1])
    }
    /// Lines of an answer: the chat transport may flatten field lines into double-space-separated text. LOOK and
    /// TRANSITIONS are still split off here and then skipped as unknown keys.
    static func lines(_ text: String) -> [(raw: String, line: String)] {
        text.replacingOccurrences(of: #"^\s*Gemma\s*>\s*"#, with: "", options: [.regularExpression, .caseInsensitive])
            .replacingOccurrences(of: #"[ \t]+(?=(?:CONCEPT|TEMPLATE|DURATION|COLOR|IDEA|LOOK|TRANSITIONS|TEMPO|TRACK|HERO|DROP|SCENE\s+\d+|MOOD|MEDIA)\s*:)"#, with: "\n", options: [.regularExpression, .caseInsensitive])
            .components(separatedBy: .newlines).compactMap { raw in
                let line = raw.replacingOccurrences(of: #"[*`#]"#, with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
                return line.isEmpty || line == "---" ? nil : (raw, line)
            }
    }
    /// Reads one TEMPO / TRACK line (a DURATION line when `duration`; TEMPLATE and an empty DURATION when `concept`) into `film`; false: not such a line.
    static func read(_ line: String, into film: inout Film, seen tempoSeen: inout Bool, duration: Bool, concept: Bool = false,
                     trackIDs: Set<String>?, notes: inout [String]) throws -> Bool {
        if let field = captures(#"^TEMPO\s*:\s*(.*)$"#, line) {
            let value = field[0].trimmingCharacters(in: .whitespaces)
            if tempoSeen { notes.append("TEMPO: duplicate «\(value)» skipped") }
            else if let key = FilmArcTiming.tempoKey(value) { film.tempo = key }
            else { notes.append("unknown TEMPO «\(value)» → \(FilmArcTiming.defaultTempo)") }
            tempoSeen = true; return true
        }
        if let field = captures(#"^TRACK\s*:\s*(.*)$"#, line) {
            let value = field[0].trimmingCharacters(in: .whitespaces)
            let id = captures(#"^(t\d+|NONE)\b"#, value).map { $0[0].lowercased() == "none" ? "NONE" : $0[0].lowercased() }
            if trackIDs == nil { notes.append("TRACK «\(value)» skipped: no track list") }
            else if film.track != nil { notes.append("TRACK: duplicate «\(value)» skipped") }
            else if let id, id == "NONE" || trackIDs?.contains(id) == true { film.track = id }
            else { notes.append("TRACK: unknown «\(value)» skipped") }
            return true
        }
        if concept, let field = captures(#"^TEMPLATE\s*:\s*(.*)$"#, line) {
            let value = field[0].trimmingCharacters(in: .whitespaces)
            let known = MontageTemplate.named(captures(#"^([A-Za-z]+)"#, value)?[0])
            if film.template != nil { notes.append("TEMPLATE: duplicate «\(value)» skipped") }
            else if let known { film.template = known.id }
            else { notes.append("unknown TEMPLATE «\(value)» → \(MontageTemplate.cinema.id)") }
            return true
        }
        if concept, captures(#"^DURATION\s*:\s*(NONE|нет|-|—)?\s*$"#, line) != nil { return true }
        if duration, let seconds = captures(concept ? #"^DURATION\s*:\s*(\d+(?:\.\d+)?)\s*(?:s|с|sec|сек)?\.?$"# : #"^DURATION\s*:\s*(\d+(?:\.\d+)?)s$"#, line) {
            guard film.targetSeconds == nil else { throw MontageEngineError.invalid("Duplicate global DURATION") }
            film.targetSeconds = Double(seconds[0])
            return true
        }
        return false
    }

    /// TEMPLATE / TEMPO / TRACK / DURATION of the concept answer; every other line is logged and skipped.
    static func parseFilm(_ text: String, trackIDs: Set<String>? = nil) throws -> (film: Film, notes: [String]) {
        var film = Film(), seen = false, notes: [String] = []
        for (raw, line) in lines(text) {
            if try read(line, into: &film, seen: &seen, duration: true, concept: true, trackIDs: trackIDs, notes: &notes) { continue }
            notes.append("concept: skipped line «\(raw.trimmingCharacters(in: .whitespaces))»")
        }
        return (film, notes)
    }

    /// Adds the materials of the additional answer (`id n` a line; `SCENE n: ids` reads too) to the ends of their scenes: only ids of `remaining`, each
    /// once, at most `count`; an id without a known scene goes to the smallest one. A repeat or a wrong id is skipped, an Event number of a PHOTO dropped. Returns the added ids.
    static func add(_ text: String, to direction: inout MontageDirection, remaining: [String], count: Int, sourceTypes: [String: String]) -> [String] {
        var added: [String] = []
        for (_, line) in lines(text) {
            let number = (captures(#"(?:SCENE|СЦЕНА)\s*(\d+)"#, line) ?? captures(#"\s(\d+)\W*$"#, line))?[0]
            let named = line.matches(of: /(?i)\bm\d+(?::e\d+)?\b/).compactMap { material(String($0.output), sourceTypes: sourceTypes) }
            for selection in named {
                let id = FilmArcTiming.label(selection)
                guard added.count < count, remaining.contains(id), !added.contains(id) else { continue }
                let scene = direction.scenes.firstIndex { $0.id == number } ?? direction.scenes.indices.min { direction.scenes[$0].selections.count < direction.scenes[$1].selections.count }!
                direction.scenes[scene] = direction.scenes[scene].with(direction.scenes[scene].selections + [selection])
                added.append(id)
            }
        }
        return added
    }

    /// `film`: TEMPO / TRACK / DURATION decided by the concept answer; nil: read from this answer.
    static func parseReport(_ text: String, sourceTypes: [String: String] = [:], trackIDs: Set<String>? = nil, film decided: Film? = nil) throws -> Report {
        struct SceneBuilder {
            var id: String
            var title: String? = nil
            var mood = ""
            var selections: [MontageDirection.Selection] = []
            /// Its materials were named, but none of them stayed.
            var emptied = false
        }
        var concept: [String] = [], colorText = "", builders: [SceneBuilder] = [], notes: [String] = []
        var film = Film(), tempoSeen = false, heroes: [MontageDirection.Hero] = [], dropped: [String] = []
        func known(_ id: String) -> String? {
            material(id, sourceTypes: sourceTypes).map(FilmArcTiming.label)
        }
        /// Puts a named material into the last scene; what cannot stand there is logged and skipped.
        func take(_ id: String) {
            let scene = builders.count - 1, name = "SCENE \(builders[scene].id): "
            defer { builders[scene].emptied = builders[scene].selections.isEmpty }
            guard let selection = material(id, sourceTypes: sourceTypes) else {
                notes.append(name + "MEDIA skipped «\(id)»: no such material"); return
            }
            guard selection.kind == "VIDEO" || !builders.contains(where: { $0.selections.contains(selection) }) else {
                notes.append(name + "MEDIA skipped «\(id)»: PHOTO \(selection.mediaID) is already in the film"); return
            }
            if selection.eventID == nil, id.contains(":") { notes.append(name + "«\(id)» → \(selection.mediaID): a PHOTO has no Events") }
            builders[scene].selections.append(selection)
        }
        for (raw, line) in lines(text) {
            if let values = captures(#"^(?:SCENE|СЦЕНА)\s+(\d+)\b(.*)$"#, line) {
                var builder = SceneBuilder(id: values[0])
                let title = values[1].replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression).trimmingCharacters(in: CharacterSet(charactersIn: ": —–-"))
                builder.title = title.isEmpty ? nil : title
                builders.append(builder); continue
            }
            if let color = captures(#"^(?:COLOR|ЦВЕТ)\s*:\s*(.+)$"#, line) {
                if colorText.isEmpty { colorText = color[0] } else { notes.append("COLOR: duplicate «\(color[0])» skipped") }
                continue
            }
            if decided != nil {
                if let key = captures(#"^(TEMPO|TRACK|DURATION)\s*:"#, line)?[0].uppercased() {
                    notes.append("\(key) «\(raw.trimmingCharacters(in: .whitespaces))» skipped: decided by the concept answer")
                    continue
                }
            } else if try read(line, into: &film, seen: &tempoSeen, duration: builders.isEmpty, trackIDs: trackIDs, notes: &notes) { continue }
            if let field = captures(#"^HERO\s*:\s*(.*)$"#, line) {
                // One line may carry several «id ROLE» pairs separated by | or a comma.
                for pair in field[0].components(separatedBy: CharacterSet(charactersIn: "|,")).map({ $0.trimmingCharacters(in: .whitespaces) }) where !pair.isEmpty {
                    guard let hero = captures(#"^(m\d+(?::e\d+)?)[\s:—–-]+(OPEN|PEAK|CLOSE)\b"#, pair), let id = known(hero[0]) else {
                        notes.append("HERO skipped: «\(pair)»"); continue
                    }
                    let role = hero[1].uppercased()
                    guard !heroes.contains(where: { $0.id == id }), heroes.filter({ $0.role == role }).count < (role == "PEAK" ? 4 : 1) else {
                        notes.append("HERO \(id) \(role) skipped: id or role limit taken"); continue
                    }
                    heroes.append(.init(id: id, role: role))
                }
                continue
            }
            if let field = captures(#"^DROP\s*:\s*(.*)$"#, line) {
                for token in field[0].components(separatedBy: CharacterSet(charactersIn: ", ")).filter({ !$0.isEmpty }) {
                    if let id = known(token) { if !dropped.contains(id) { dropped.append(id) } } else { notes.append("DROP skipped: «\(token)»") }
                }
                continue
            }
            if builders.isEmpty {
                if let key = captures(#"^([A-Z][A-Z_]+)\s*:"#, line), !["CONCEPT", "IDEA"].contains(key[0].uppercased()) {
                    notes.append("skipped unknown line «\(raw.trimmingCharacters(in: .whitespaces))»")
                } else { concept.append(raw) }
                continue
            }
            let index = builders.count-1
            if let mood = captures(#"^MOOD\s*:\s*(.+)$"#, line) { builders[index].mood = mood[0]; continue }
            let sceneName = builders[index].id
            if let media = captures(#"^MEDIA\s*:\s*(.+)$"#, line) {
                media[0].components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.forEach(take)
                continue
            }
            if let selection = captures(#"^(?:[-•]\s*|\d+[.)]\s*)?(?:PHOTO|VIDEO)\s+(m\d+(?::e\d+)?)\s*$"#, line) { take(selection[0]); continue }
            notes.append("SCENE \(sceneName): skipped unknown line «\(raw.trimmingCharacters(in: .whitespaces))»")
        }
        guard !concept.isEmpty, !builders.isEmpty else { throw MontageEngineError.invalid("Missing concept or scenes") }
        if colorText.isEmpty { colorText = calmColor; notes.append("no COLOR → \(calmColor)") }
        for builder in builders where builder.emptied { notes.append("SCENE \(builder.id) skipped: none of its materials stayed") }
        builders.removeAll(where: \.emptied)
        for index in builders.indices where builders[index].mood.isEmpty {
            builders[index].mood = calmMood
            notes.append("SCENE \(builders[index].id): no MOOD → \(calmMood)")
        }
        guard !builders.isEmpty else { throw MontageEngineError.invalid("No MEDIA of the answer resolves through the frozen snapshot") }
        let lower = colorText.lowercased()
        // Conservative natural color interpretation; raw intent remains attached to every grade.
        let warm = ["warm", "golden", "теп", "золот"].contains { lower.contains($0) }
        let cool = ["cool", "cold", "холод"].contains { lower.contains($0) }
        let desaturate = ["desatur", "muted", "приглуш"].contains { lower.contains($0) }
        var color = MontageDirection.Color(instruction: colorText, warmth: warm == cool ? 0 : warm ? 0.35 : -0.35, saturation: desaturate ? 0.9 : 1, contrast: 1)
        if lower.contains("turquoise") || lower.contains("cyan") { color.shadowHueDegrees = lower.contains("turquoise") ? 185 : 190 }
        else if lower.contains("blue") { color.shadowHueDegrees = 215 }
        if lower.contains("gold") { color.highlightHueDegrees = 43 }
        else if lower.contains("orange") { color.highlightHueDegrees = 30 }
        if color.shadowHueDegrees != nil || color.highlightHueDegrees != nil {
            color.shadowHueDegrees = color.shadowHueDegrees ?? color.highlightHueDegrees
            color.highlightHueDegrees = color.highlightHueDegrees ?? color.shadowHueDegrees
        }
        let scenes = try builders.map { builder -> MontageDirection.Scene in
            guard !builder.selections.isEmpty else { throw MontageEngineError.invalid("Incomplete Gemma scene \(builder.id): materials required") }
            return .init(id: builder.id, title: builder.title, seconds: 0, mood: builder.mood, selections: builder.selections)
        }
        return .init(direction: .init(concept: concept.joined(separator: "\n"), color: color, scenes: scenes, originalText: text,
            targetSeconds: (decided ?? film).targetSeconds, tempo: (decided ?? film).tempo,
            heroes: heroes.isEmpty ? nil : heroes, dropped: dropped.isEmpty ? nil : dropped,
            music: (decided ?? film).track.map { .init(track: $0) }), notes: notes)
    }
}
