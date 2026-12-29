import Foundation

/// Request-only projection of saved photo evidence. No classification or persistence.
nonisolated enum DirectorPhotoIndexProjection {
    /// Gemma view of saved producer evidence.
    static func text(_ media: DirectorMediaRepresentation.Media, id: String) -> String {
        let card = media.card
        let accepted = media.analysis.facts.filter(SemanticMediaCardProjection.useful)
        func values(_ domains: [String]) -> [String] {
            unique(domains.flatMap { domain in
                accepted.filter { $0.domain == domain }.map { SemanticMediaCardProjection.words($0.value) }
            }).filter(definite)
        }
        // Cleaned producer text is a presentation source, not an accepted Inspector fact.
        let captions = savedCaptions(card)
        var content = captions
        func add(_ observations: [String]) {
            for observation in unique(observations.map(singleLine)) where definite(observation) {
                guard !covered(observation, by: content), !contradicts(observation, captions: captions) else { continue }
                let parts = observation.split(separator: " ")
                if parts.count == 2, let count = Int(parts[0]), ["person", "people"].contains(parts[1]) {
                    // Positive detections establish a lower bound, never an exact total.
                    content.append("At least " + observation + (count == 1 ? " is visible" : " are visible"))
                } else {
                    content.append(observation)
                }
            }
        }
        // With a concrete caption, do not append broad setting/focus/activity guesses
        // or a competing activity. Keep these accepted categories as legacy fallback.
        var observations = values(captions.isEmpty ?
            ["people", "importantObjects", "semanticFocus", "activity", "environment"] : ["people", "importantObjects"])
        if !values(["people"]).isEmpty {
            observations.removeAll { ["person", "people", "group"].contains($0) }
        }
        observations += SemanticMediaCardProjection.extraFacts(media)
            .filter(SemanticMediaCardProjection.useful).map { SemanticMediaCardProjection.words($0.value) }
        add(observations)

        var lines = ["PHOTO " + id]
        if !content.isEmpty {
            lines.append("Content: " + content.map {
                $0.trimmingCharacters(in: CharacterSet(charactersIn: ".; "))
            }.joined(separator: ". ") + ".")
        }
        let shot = values(["shotScale", "viewpoint"]).map {
            ["wide": "Wide shot", "medium": "Medium shot", "close": "Close-up", "detail": "Detail shot"][$0] ?? $0
        }
        if !shot.isEmpty { lines.append("Shot: " + shot.joined(separator: "; ")) }

        // normalizedPlace is populated from source metadata; visual categories and
        // caption place names are never geolocation. Valid GPS is a metadata fallback.
        if let place = card.normalizedPlace.map(singleLine), definite(place) {
            lines.append("Location: " + place)
        } else if let latitude = card.latitude, let longitude = card.longitude,
                  latitude.isFinite, longitude.isFinite, (-90...90).contains(latitude), (-180...180).contains(longitude) {
            lines.append("Location: " + GlobalMediaIndex.number(latitude, precision: 6) + ", " + GlobalMediaIndex.number(longitude, precision: 6))
        }
        return lines.map(singleLine).joined(separator: "\n")
    }

    static func singleLine(_ value: String) -> String {
        value.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Reject the whole uncertain claim, never strip a qualifier to assert its remainder.
    static func definite(_ value: String) -> Bool {
        !value.isEmpty && value.range(of: #"\b(unknown|uncertain|possibly|possible|maybe|perhaps|likely|unconfirmed|hypothesis|alternatives?|appears?|seems?|or)\b|\b(may|might|could)\s+be\b"#,
            options: [.regularExpression, .caseInsensitive]) == nil
    }

    static func savedCaptions(_ card: MediaCard) -> [String] {
        guard let analysis = card.captionAnalysis, analysis.usable else { return [] }
        return unique(analysis.samples.compactMap { sample in
            let text = singleLine(sample.text)
            guard definite(text) else { return nil }
            return text
        })
    }

    /// Conservative checks for explicit contradictions, not a new semantic analysis pass.
    static func contradicts(_ observation: String, captions: [String]) -> Bool {
        let words = observation.lowercased().split(separator: " ")
        let count = words.count == 2 && ["person", "people"].contains(words[1]) ? Int(words[0]) : nil
        let subject = count == nil ? observation : "(?:person|people|men|women|children)"
        let pattern = #"\b(?:no|without|not)\s+(?:(?:any|a|an|the)\s+)?"# +
            (count == nil ? NSRegularExpression.escapedPattern(for: subject) + "s?" : subject) + #"\b"#
        for caption in captions {
            if caption.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil { return true }
            if let count {
                let numbers = ["one": "1", "two": "2", "three": "3", "four": "4", "five": "5", "six": "6"]
                let tokens = caption.lowercased().split { !$0.isLetter && !$0.isNumber }.map { numbers[String($0)] ?? String($0) }
                for i in tokens.indices {
                    guard let described = Int(tokens[i]), described < count else { continue }
                    if i + 1 < tokens.count, ["person", "people", "man", "woman", "boy", "girl", "men", "women", "boys", "girls", "children"].contains(tokens[i + 1]) { return true }
                    if i >= 2, tokens[i - 2] == "group", tokens[i - 1] == "of" { return true }
                }
            }
            if observation == "raised hand", caption.range(of: #"\b(?:hands down|arms lowered)\b"#,
                options: [.regularExpression, .caseInsensitive]) != nil { return true }
        }
        return false
    }

    /// Presentation-only redundancy checks; never synthesize a claim or resolve a conflict.
    static func covered(_ observation: String, by descriptions: [String]) -> Bool {
        func normalized(_ value: String) -> String {
            let aliases = ["a": "1", "an": "1", "one": "1", "two": "2", "three": "3", "four": "4",
                           "man": "person", "woman": "person", "boy": "person", "girl": "person",
                           "men": "people", "women": "people", "boys": "people", "girls": "people", "children": "people",
                           "walks": "walking", "plane": "airplane"]
            return value.lowercased().split { !$0.isLetter && !$0.isNumber }
                .map { aliases[String($0)] ?? String($0) }.joined(separator: " ")
        }
        let needle = normalized(observation)
        let text = " " + descriptions.map(normalized).joined(separator: " ") + " "
        if text.contains(" " + needle + " ") || text.contains(" " + needle + "s ") { return true }
        let words = Set(text.split(separator: " ").map(String.init))
        let parts = needle.split(separator: " ")
        if parts.count == 2, let count = Int(parts[0]), ["person", "people"].contains(parts[1]) {
            let tokens = text.split(separator: " ")
            if count == 1, !words.isDisjoint(with: ["person", "people"]) { return true }
            for i in tokens.indices where Int(tokens[i]).map({ $0 >= count }) == true {
                if i + 1 < tokens.count, ["person", "people"].contains(tokens[i + 1]) { return true }
                if i >= 2, tokens[i - 2] == "group", tokens[i - 1] == "of" { return true }
            }
        }
        if ["person", "people", "group"].contains(needle), !words.isDisjoint(with: ["person", "people"]) { return true }
        if needle == "water activity", !words.isDisjoint(with: ["water", "swimming", "snorkeling", "kayak", "kayaks", "paddleboard"]) { return true }
        return false
    }

    static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}
