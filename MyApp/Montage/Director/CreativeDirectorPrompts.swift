import Foundation

/// Creative Director prompts (harness variant A10, split in two calls). The concept call decides how the film runs:
/// TEMPLATE (one line per montage template: id and `summary`; a template the user chose is stated instead),
/// TEMPO (film) with selection hints, TRACK (with listed library tracks: the МУЗЫКА block after the TEMPO values, one fact
/// line per track, and TRACK after TEMPO in the template; without them neither) and DURATION: the film length the
/// request names in any words, else NONE. The direction call decides what: N materials (Swift counts N, `FilmArcTiming.materialCount`: exactly
/// N with DURATION, else at most N), scenes of 2–4 materials with MOOD, CONCEPT / COLOR / IDEA, HERO and DROP lines;
/// the GMI follows unchanged. Scenes carry no DURATION and no RHYTHM (Swift assigns the time, FilmArcTiming);
/// parsing: MontageDirectionParser.
nonisolated enum CreativeDirectorPrompts {
    static func conceptPrompt(_ brief: String, tracks: [DirectorMusicContext.ListedTrack] = [], template: MontageTemplate? = nil) -> String {
        let templates = template.map { "Стиль монтажа уже выбран: \($0.id) — \($0.summary). TEMPO и остальное подбери под него." }
            ?? "TEMPLATE (стиль монтажа на весь ролик, выбери один по запросу):\n" + MontageTemplate.all.map { "\($0.id) — \($0.summary)" }.joined(separator: "\n")
        let templateLine = template == nil ? "TEMPLATE:\n" : ""
        let music = tracks.isEmpty ? "" : "\n\nМУЗЫКА (выбери один трек под запрос и TEMPO):\n" +
            tracks.map(trackLine).joined(separator: "\n") +
            "\nШаблон: TRACK: <ID трека> (если запрос просит без музыки — TRACK: NONE)"
        let trackTemplate = tracks.isEmpty ? "" : "\nTRACK:"
        return """
        Ты креативный директор коротких видеороликов.

        Запрос пользователя: \(brief)

        Сейчас реши только, как пойдёт ролик: заполни шаблон ответа по запросу. Материалы для этого не нужны, выбирать их будешь потом. Используй только значения из списков ниже.

        \(templates)

        TEMPO (на весь ролик): SLOW — длинные кадры; MODERATE — ровно; FAST — короткие кадры, динамика\(music)

        DURATION — длина ролика в секундах, если она названа в запросе любыми словами: «на минуту» — 60s, «полминуты» — 30s, «two minutes» — 120s. Не названа — NONE.

        Ритм следует запросу. Спокойный запрос — спокойный ролик.

        Ответь только этими строками, каждую заполни, без пояснений:

        \(templateLine)TEMPO:\(trackTemplate)
        DURATION: <N>s или NONE
        """
    }

    /// The direction call: the material count line (`exact`: «ровно N», else «не больше N»), the rules and template of the
    /// answer, the `directing` lines of the template, then the GMI `index` as it is.
    static func directionPrompt(count: Int, exact: Bool, index: String, directing: String? = nil) -> String {
        """
        Материалов в ролике: \(exact ? "ровно" : "не больше") \(count). Считаются ID в MEDIA всех сцен вместе, кроме тех, что в DROP; каждый ID (m30 или m33:e2) — один материал.

        Ниже список материалов (GMI). Выбери из него материалы, расставь по порядку и раздели на сцены, в каждой сцене 2–4 материала. Видео с несколькими событиями указывай как m33:e2, остальное как m30. Используй только ID из списка и только значения из списков ниже.

        CONCEPT (одно значение на весь ролик): JOURNEY, HIGHLIGHTS, EMOTIONAL_ARC, CONTRAST, ATMOSPHERE, MEMORIES, CELEBRATION, ADVENTURE
        MOOD (1–2 на сцену, не из списка CONCEPT): CALM, DREAMY, NOSTALGIC, JOYFUL, EXCITED, ENERGETIC, INTIMATE, MYSTERIOUS, EPIC, PLAYFUL, ROMANTIC, MELANCHOLIC

        Настроение следует запросу. Спокойный запрос — спокойные сцены.

        Ответ строго по шаблону, без пояснений:

        CONCEPT:
        COLOR: <2–3 цвета>
        IDEA: <одно предложение>

        SCENE 1: <название>
        MOOD:
        MEDIA: <ID через запятую>

        SCENE 2: ...

        HERO: <ID> OPEN | PEAK | CLOSE (главные кадры, по строке на кадр: OPEN — первый кадр ролика, PEAK — кульминация, до 4, CLOSE — последний кадр)
        DROP: <ID> (материал из сцен, который лучше выкинуть, по строке на ID; если нечего — не пиши)
        \(directing.map { "\n" + $0 + "\n" } ?? "")
        \(index)
        """
    }

    /// The one request for more materials when the film comes out too short (`FilmArcTiming.lacking`).
    static func additionPrompt(count: Int, remaining: [String]) -> String {
        """
        Материалов не хватило, ролик выходит короче заказанного. Выбери ещё ровно \(count) материалов, самых подходящих по смыслу к готовым сценам. Бери только ID из этого списка, каждый один раз:
        \(remaining.joined(separator: ", "))

        Ответ: \(count) строк без пояснений, в каждой новый ID и номер сцены, куда он идёт:

        <ID> <номер сцены>
        """
    }

    /// `t3 — 2:07, 110 уд/мин, ударные 72%, MODERATE`: usable length (from the first sound), BPM, share of time with
    /// drums, class of the library folder in TEMPO words. Facts only; an unknown BPM or class is left out.
    static func trackLine(_ listed: DirectorMusicContext.ListedTrack) -> String {
        let track = listed.track
        let seconds = Int(track.usableSeconds.rounded(.down))
        var facts = ["\(seconds / 60):" + String(format: "%02d", seconds % 60)]
        if let bpm = track.beatsPerMinute { facts.append("\(Int(bpm.rounded())) уд/мин") }
        facts.append("ударные \(Int((track.drumCoverage * 100).rounded()))%")
        if let character = track.character {
            let word = switch character { case .slow: "SLOW"; case .medium: "MODERATE"; case .fast: "FAST" }
            facts.append(word)
        }
        return listed.id + " — " + facts.joined(separator: ", ")
    }
}
