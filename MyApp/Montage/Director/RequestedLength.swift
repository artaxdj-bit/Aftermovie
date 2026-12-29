import Foundation

/// The film length a request names, English or Russian, in digits or plain words. Read by Swift; it goes before the
/// DURATION of Gemma's concept answer. Numbers without a unit of time (photos, years, ages, decades) are no length.
nonisolated enum RequestedLength {
    /// Shorter and longer amounts are about something else («3 seconds each», «10 minutes from home»).
    static let range = 5.0...600.0

    /// Seconds of the first length in `request`; nil: it names none.
    static func seconds(in request: String) -> Double? {
        let text = canonical(request)
        for match in matches(#"(\d+(?:\.\d+)?)(?:-(\d+(?:\.\d+)?))? (sec|min)\b(?: (?:and |и )?(\d+)(?: sec\b|(?=$|[.,;!?])))?"#, text) {
            let part = { (i: Int) in Range(match.range(at: i), in: text).map { String(text[$0]) } }
            let whole = Range(match.range, in: text)!
            guard matches(#"(?:\b(?:first|last|every|each|per|after|not|instead of|rather than|wait|hold on|give me|перв\w+|последн\w+|кажд\w+|через|после|спустя|по|не|вместо|подожд\w+))\s*$"#, String(text[..<whole.lowerBound])).isEmpty,
                  matches(#"^\s*(?:(?:each|per|for (?:each|every)|an? (?:photo|picture|shot|clip)|ago|away|walk|drive|later|before|after|apart|from (?:the |my |our )?(?:home|house|hotel|beach|sea|city|center|station|airport)|на (?:фото|кадр|снимок)|назад|ходьбы|езды|спустя|от|молчания|внимания)\b|на кажд)"#, String(text[whole.upperBound...])).isEmpty,
                  let first = part(1).flatMap(Double.init) else { continue }
            // «15–20 seconds»: the middle.
            let amount = part(2).flatMap(Double.init).map { (first + $0) / 2 } ?? first
            let seconds = amount * (part(3) == "min" ? 60 : 1) + (part(4).flatMap(Double.init) ?? 0)
            if range.contains(seconds) { return seconds }
        }
        return nil
    }

    private static func matches(_ pattern: String, _ text: String) -> [NSTextCheckingResult] {
        try! NSRegularExpression(pattern: pattern).matches(in: text, range: NSRange(text.startIndex..., in: text))
    }

    /// Every way to write an amount of time becomes «N sec» or «N min»; the rest of the request stays.
    private static func canonical(_ request: String) -> String {
        var text = request.lowercased().replacing("ё", with: "е").replacing("\u{a0}", with: " ")
        func write(_ pattern: String, _ result: ([String]) -> String) {
            for match in matches(pattern, text).reversed() {
                let found = (0..<match.numberOfRanges).map { Range(match.range(at: $0), in: text).map { String(text[$0]) } ?? "" }
                text.replaceSubrange(Range(match.range, in: text)!, with: result(found))
            }
        }
        write("[–—]") { _ in "-" }
        write(#"(?<=\d),(?=\d)"#) { _ in "." }
        // «the 80s», «90s music», «1990s» are decades.
        write(#"\b(?:the|early|late|mid)[ -]'?(?:19|20)?\d0s\b|'\d0s\b|\b(?:19|20)\d0s\b|\b\d0s(?=[ -](?:style|music|vibes?|retro|hits|disco|party|look|pop|rock|songs?|theme)\b)|(?<!for |in |about |around |~)\b[789]0s\b"#) { _ in " " }
        write(#"\b(?:"# + tens.keys.joined(separator: "|") + #")(?:[ -](?:"# + units.keys.joined(separator: "|") + #")\b)?(?=\b|секундн|минутн)"#) { found in
            let parts = found[0].split(whereSeparator: { $0 == " " || $0 == "-" }).map(String.init)
            return String(tens[parts[0], default: 0] + (parts.count > 1 ? units[parts[1], default: 0] : 0))
        }
        write(#"\b(?:"# + units.keys.sorted { $0.count > $1.count }.joined(separator: "|") + #")(?:\b|(?=секундн|минутн))"#) { String(units[$0[0], default: 0]) }
        // Halves.
        write(#"\bhalf[ -](?:of )?(?:an? |1 )?min(?:ute)?\b|\bпол[ -]?минут\w*|\bполуминутн\w*"#) { _ in "30 sec" }
        write(#"\b(?:an? |1 )?min(?:ute)? and (?:a |1 )?half\b|\bполтор[аы]?(?:ра)?[ -]?минут\w*|\bполутора[ -]?минут\w*|\b(?:1 )?минут[ауы] с половиной"#) { _ in "90 sec" }
        write(#"(\d+) (?:and a half min(?:ute)?s?\b|с половиной минут\w*)"#) { $0[1] + ".5 min" }
        // One minute and a couple of them, by words.
        write(#"\b(?:a )?couple (?:of )?min(?:ute)?s\b|\bпар[ауы] минут(?!\w)"#) { _ in "2 min" }
        write(#"\ban?[ -]min(?:ute)?\b"#) { _ in "1 min" }
        write(#"\b(на|в|около|примерно|где-то|до|ровно|длиной|длительностью|ролик|видео|клип|фильм|больше|меньше|длиннее|короче) минут(?:у|ы|а|ку|ки|ка)(?!\w)"#) { $0[1] + " 1 min" }
        write(#"\bминут[ау](?= (?:и )?\d+ ?(?:сек|с\b|$|[.,;!?]))"#) { _ in "1 min" }
        write(#"(?<!\d)(?<!\d[ -])\bминутн(?:ый|ое|ая|ого|ую|ом)\b"#) { _ in "1 min" }
        // Digits with a unit, glued or not.
        write(#"(\d)(?:-?(?:ти|и|х))?[ -]*(?:minutes?|mins?|минут(?!ах)\w*|мин)\b\.?(?! ?(?:фото|photo))"#) { $0[1] + " min" }
        write(#"\b([1-9])m ?(\d{1,2})s\b"#) { $0[1] + " min " + $0[2] + " sec" }
        write(#"(\d)(?:-?(?:ти|и|х))?[ -]*(?:seconds?|secs?|секунд\w*|сек)\b"#) { $0[1] + " sec" }
        write(#"(\d)(?:[sс]\b| [sс](?=$|[.,;!?]))"#) { $0[1] + " sec" }
        write(#"\b([1-9])m(?=$|[.,;!?]| (?:long|video|film|movie|clip)\b)"#) { $0[1] + " min" }
        // «секунд на 15», «минут 5».
        write(#"(?<!\d )\b(секунд|сек|минутки|минуты|минут)(?: так)?(?: на)? (\d+)(?=$|[.,;!?]| (?!фото|photo|видео|кадр|снимк|человек|лет|год))"#) { $0[2] + ($0[1].hasPrefix("с") ? " sec" : " min") }
        // 1:30, not a time of day.
        write(#"(?<![\d:])(?<!\bat )(?<!\bby )(?<!\bfrom )(?<!\buntil )(?<!\btill )(?<!\bsince )(?<!\bв )(?<!\bс )(?<!\bдо )(?<!\bпосле )(\d):([0-5]\d)(?![\d:]| ?(?:am|pm|a\.m|p\.m|утра|дня|вечера|ночи))"#) {
            String(Int($0[1])! * 60 + Int($0[2])!) + " sec"
        }
        return text
    }

    private static let units = ["one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10, "twelve": 12, "fifteen": 15,
        "один": 1, "одну": 1, "одна": 1, "одной": 1, "два": 2, "две": 2, "двух": 2, "три": 3, "трех": 3, "четыре": 4, "пять": 5, "пяти": 5, "шесть": 6, "семь": 7, "восемь": 8, "девять": 9,
        "десять": 10, "десяти": 10, "двенадцать": 12, "пятнадцать": 15, "пятнадцати": 15]
    private static let tens = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "ninety": 90,
        "двадцать": 20, "двадцати": 20, "тридцать": 30, "тридцати": 30, "сорок": 40, "сорока": 40, "пятьдесят": 50, "пятидесяти": 50,
        "шестьдесят": 60, "шестидесяти": 60, "девяносто": 90]

    // MARK: What came out

    /// The finished film is not about as long as asked: what held it.
    struct Miss: Equatable, Sendable {
        enum Cause: Equatable { case limit(Double), track, materials, other }
        let asked: Double, made: Double
        /// No film is longer than `lengths.film`; the track is shorter than the length asked for; all the photos and videos together do not fill it; something else.
        let cause: Cause
    }

    /// nil: no length was named, or the film is within `FilmArcTiming.shortfall` of it.
    /// `materials`: how many photos and videos the film could be made of.
    static func miss(_ request: String, _ plan: MontagePlan?, materials: Int) -> Miss? {
        guard let plan else { return nil }
        let made = Double(plan.durationFrames) / 30
        guard let asked = seconds(in: request), abs(made - asked) > asked * FilmArcTiming.shortfall else { return nil }
        let least = asked * (1 - FilmArcTiming.shortfall)
        let needed = FilmArcTiming.shotCount(filmSeconds: least, slots: Array(repeating: .init(), count: materials), tempo: plan.direction.tempo, rules: plan.direction.rules)
        let longest = plan.direction.rules.lengths.film
        if made > longest * (1 - FilmArcTiming.shortfall), least > longest { return Miss(asked: asked, made: made, cause: .limit(longest)) }
        let track = plan.direction.music?.usableSeconds.map { $0 < least } ?? false
        return Miss(asked: asked, made: made, cause: track ? .track : materials < needed ? .materials : .other)
    }
}
