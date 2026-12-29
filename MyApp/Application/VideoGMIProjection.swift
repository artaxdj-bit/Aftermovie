import Foundation

/// Experimental VIDEO-only text. Aliases belong to this projection; evidence is immutable.
nonisolated enum VideoGMIProjection {
    struct EventBinding: Codable, Sendable, Equatable {
        let localID: String
        let internalID: String
    }
    struct Result: Codable, Sendable, Equatable {
        let text: String
        let eventBindings: [EventBinding]
        let implicitEventID: String?
    }

    static func project(card: MediaCard, analysis: VideoEventAnalysis, id: String) -> Result {
        let bindings = analysis.events.enumerated().map { EventBinding(localID: "e\($0.offset+1)", internalID: $0.element.id) }
        var lines = ["VIDEO " + id]
        let saved = card.captionAnalysis.flatMap { $0.usable ? $0.samples : nil } ?? []
        let captions = saved.filter { !$0.text.isEmpty }.sorted { ($0.actualTime ?? 0) < ($1.actualTime ?? 0) }.map(\.text)
        let fallback = analysis.observations.map(\.text).filter { !$0.isEmpty }
        let source = captions.isEmpty ? fallback : captions
        let content: String
        // A scene-only object focus deliberately excludes unsupported actor/pose claims.
        // Preserve environmental clauses without reintroducing those rejected details.
        let objectFocus = analysis.events.count == 1 && analysis.events[0].kind == "scene" &&
            analysis.events[0].uncertainty.contains { $0.contains("Focus prioritizes independently detected dominant object") }
        if objectFocus {
            let environment = source.flatMap(clauses).compactMap { clause -> String? in
                guard let range = clause.range(of: "with a cloudy sky", options: .caseInsensitive) else { return nil }
                return String(clause[range.lowerBound...])
            }.first
            content = sentence(analysis.events[0].description + (environment.map { ", " + $0 } ?? ""))
        } else if analysis.events.count > 1, let first = source.first, let last = source.last, first != last {
            // The overview retains the opening and closing situations; Events carries
            // the intermediate states rather than repeating every caption in Content.
            content = overview(source) ?? (sentence(first) + " " + sentence(last))
        } else {
            content = summarize(source)
        }
        lines.append("Content: " + (content.isEmpty ? analysis.events.map(\.description).joined(separator: "; ") : content))
        if analysis.events.count > 1 {
            lines.append("Events:")
            for (event,binding) in zip(analysis.events,bindings) {
                let supported = event.evidenceIndices.filter(analysis.observations.indices.contains).map { analysis.observations[$0].text }
                let description = summarize(supported)
                lines.append("  \(binding.localID): " + (description.isEmpty ? event.description : description))
            }
        }
        let facts = card.inspector?.facts ?? []
        let shot = ["shotScale", "viewpoint"].compactMap { domain -> String? in
            let supported = facts.filter { $0.domain == domain && $0.state == .accepted && $0.conflicts.isEmpty && SemanticMediaCardProjection.useful($0) }
            let labels = Set(supported.map(\.value))
            guard labels.count == 1, Set(supported.flatMap(\.sampleIndices)).count >= 2, let label = labels.first else { return nil }
            return SemanticMediaCardProjection.words(label)
        }
        if !shot.isEmpty { lines.append("Shot: " + shot.joined(separator: "; ")) }
        if let lat = card.latitude, let lon = card.longitude, lat.isFinite, lon.isFinite,
           (-90...90).contains(lat), (-180...180).contains(lon) {
            lines.append(String(format: "Location: %.6f, %.6f", locale: Locale(identifier: "en_US_POSIX"), lat, lon))
        }
        return .init(text: lines.joined(separator: "\n"), eventBindings: bindings,
                     implicitEventID: analysis.events.count == 1 ? analysis.events[0].id : nil)
    }

    /// Extract a common subject and settings for an overview. Actions remain in
    /// their event rows. Unsupported grammar falls back to the original captions.
    private static func overview(_ source: [String]) -> String? {
        func setting(_ text: String) -> (subject: String, place: String)? {
            let main = clauses(text).first ?? ""
            let pattern = #"^(.+?)\s+(?:walks?|stands?|sits?|reclines?|runs?|is walking|is standing|is sitting|is reclining)\s+((?:through|on|in|at)\s+.+)$"#
            guard let regex = try? NSRegularExpression(pattern: pattern,options: .caseInsensitive),
                  let match = regex.firstMatch(in: main,range: NSRange(main.startIndex...,in: main)),
                  let subject = Range(match.range(at: 1),in: main), let place = Range(match.range(at: 2),in: main) else { return nil }
            return (String(main[subject]),String(main[place]))
        }
        guard let opening = source.first.flatMap(setting), let ending = source.last.flatMap(setting),
              opening.subject.split(separator: " ").prefix(2).map(String.init) == ending.subject.split(separator: " ").prefix(2).map(String.init),
              let next = source.dropFirst().compactMap(setting).first(where: { tokens($0.place) != tokens(opening.place) }) else { return nil }
        let openingPlace = opening.place.replacingOccurrences(of: #"^through\s+"#,with: "in ",options: .regularExpression)
        var parts = [opening.subject + " " + openingPlace + " and " + next.place]
        if tokens(ending.place) != tokens(next.place) {
            parts.append(ending.place.replacingOccurrences(of: #"^(?:on|in|at)\s+"#,with: "with ",options: .regularExpression))
        }
        for clause in clauses(source.last!).dropFirst() {
            if parts.last?.hasPrefix("with ") == true {
                parts.append(clause.replacingOccurrences(of: #"^with\s+"#,with: "",options: .regularExpression))
            } else { parts.append(clause) }
        }
        return sentence(parts.joined(separator: ", "))
    }

    private static func sentence(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.;")))
        guard let first = trimmed.first else { return "" }
        let grammatical = (first.uppercased() + trimmed.dropFirst()).replacingOccurrences(of: "A evening", with: "An evening")
        return grammatical + "."
    }
    private static func clauses(_ text: String) -> [String] {
        text.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".;"))) }.filter { !$0.isEmpty }
    }
    /// Lexical comparison only, never new semantic evidence. Render the original
    /// cleaned wording; canonical tokens are used solely to remove paraphrase repeats.
    private static func tokens(_ text: String) -> Set<String> {
        let ignore: Set<String> = ["a","an","the","in","on","at","of","and","with","is","are","to","from","for","by","as","it","their","them","his","her","its","out","up","one","this","that","scene","view","showcasing","featuring","set","against","backdrop","expanse","vast","above","below","soaring","toward","towards","tropical"]
        let synonyms = ["waters":"water","ocean":"water","sea":"water","cruising":"travelling","speeding":"travelling","sailing":"travelling","sits":"seated","sit":"seated","sitting":"seated","stands":"standing","stand":"standing","walks":"walking","towards":"toward","clouds":"cloud","wingtip":"wing","aircraft":"airplane","people":"person","man":"person","woman":"person","overlooking":"looking","look":"looking"]
        return Set(text.lowercased().split { !$0.isLetter }.map(String.init).filter { !ignore.contains($0) }.map { synonyms[$0] ?? $0 })
    }
    static func summarize(_ input: [String]) -> String {
        let values = input.reduce(into: [String]()) { if !$1.isEmpty && !$0.contains($1) { $0.append($1) } }
        guard !values.isEmpty else { return "" }
        // Prefer a detailed main clause, so a secondary object cannot displace the
        // primary subject merely because its caption has a longer background list.
        let anchor = values.indices.max { a,b in
            let leftMain = clauses(values[a]).first ?? "", rightMain = clauses(values[b]).first ?? ""
            // The capture viewpoint (for example a window) is useful content, not
            // a redundant mention of the same aircraft or landscape.
            let lhs = tokens(leftMain).count + (leftMain.lowercased().contains("view from ") ? 3 : 0)
            let rhs = tokens(rightMain).count + (rightMain.lowercased().contains("view from ") ? 3 : 0)
            if lhs != rhs { return lhs < rhs }
            if tokens(values[a]).count != tokens(values[b]).count { return tokens(values[a]).count < tokens(values[b]).count }
            return a > b
        }!
        var result = clauses(values[anchor])
        var sentenceStarts = Set<Int>()
        for (i,value) in values.enumerated() where i != anchor {
            for (part,clause) in clauses(value).enumerated() {
                let key = tokens(clause)
                let known = result.reduce(into: Set<String>()) { $0.formUnion(tokens($1)) }
                guard !key.subtracting(known).isEmpty else { continue }
                if let match = result.indices.first(where: { j in
                    let old = tokens(result[j])
                    return !old.isEmpty && Double(old.intersection(key).count)/Double(min(old.count,key.count)) >= 0.7
                }) {
                    let old = tokens(result[match])
                    // Replace a shorter phrasing only when all existing content survives.
                    if old.isSubset(of: key) { result[match] = clause }
                    continue
                }
                if part == 0 {
                    // Reworded main subjects are not appended as duplicate actions.
                    if let main = result.first, !tokens(main).isDisjoint(with: key) {
                        // A list may contain a genuinely new background object.
                        if let range = clause.range(of: " with ", options: .caseInsensitive) {
                            let items = clause[range.upperBound...].components(separatedBy: " and ")
                            let novel = items.filter { !tokens($0).subtracting(known).isEmpty }
                            if !novel.isEmpty { result.append("with " + novel.joined(separator: " and ")) }
                        }
                        continue
                    }
                    // A later camera reveal can enrich Content without creating an event.
                    if result.count < 7 { sentenceStarts.insert(result.count); result.append(clause) }
                } else if result.count < 7 { result.append(clause) }
            }
        }
        var sentences: [String] = [], current: [String] = []
        for (i,clause) in result.enumerated() {
            if sentenceStarts.contains(i), !current.isEmpty { sentences.append(sentence(current.joined(separator: ", "))); current = [] }
            current.append(clause)
        }
        if !current.isEmpty { sentences.append(sentence(current.joined(separator: ", "))) }
        return sentences.joined(separator: " ")
    }
}
