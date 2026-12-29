import CryptoKit
import Foundation

/// Finite semantic vocabulary + repeated temporal support. This is a conservative
/// hypothesis detector over frame descriptions, not a video action model.
nonisolated enum VideoEventDetector {
    static let revision = "video-events-2"
    /// Something is clearly seen, but not one of the subjects below: an animal, a street, a cake, fireworks.
    static let scene = "Scene"
    struct Meaning: Equatable {
        var subject: String
        var action: String
        var setting: String
        var description: String {
            let activity = action.isEmpty ? "" : " " + action
            let place = setting.isEmpty ? "" : " " + setting
            return subject + activity + place
        }
        var key: String { [subject, action, setting].joined(separator: "|") }
    }
    static func meaning(_ text: String) -> Meaning? {
        let t = text.lowercased()
        func has(_ pattern: String) -> Bool { t.range(of: pattern, options: .regularExpression) != nil }
        // «… does not provide any discernible objects, people, or actions» names nobody.
        guard !has(#"\bdiscernible\b|\bdoes not (show|provide|contain|depict)\b"#) else { return nil }
        // Do not resolve contradictory positive actions into a fabricated compound event.
        var subject = ""
        var action = ""
        var setting = ""
        if has(#"\b(airplane|aircraft|wingtip)\b"#) {
            subject = has(#"\b(wing|wingtip)\b"#) ? "View of an aircraft wing" : "Aircraft view"
            if has(#"\bclouds\b"#) { setting = "above clouds" } }
        else if has(#"\b(bicycle|bike|cyclist)\b"#) { subject = "Person"
            action = "riding a bicycle"
        } else if has(#"\b(swing)\b"#) {
            subject = "Swing"
            if has(#"\b(person|man|woman|sitting|sits)\b"#) {
                subject = "Person"
                action = "seated on a swing" } }
        else if has(#"\b(person|people|m[ae]n|wom[ae]n|girls?|boys?|child|children|kids?|baby|babies|toddlers?|friends?|family|crowd|bride|groom)\b|\bgroup\b(?! of )"#) {
            subject = has(#"\b(two people|group|women|men|people|man and a woman|girls|boys|children|kids|babies|toddlers|friends|family|crowd|bride and groom)\b"#) ? "People" : "Person"
            if has(#"\b(reclin\w*|lying|lies|lie down|laying)\b"#) { action = "reclining" }
            else if has(#"\b(bend\w*|leaning over)\b"#) { action = "bending over" }
            else if has(#"\b(walk\w*)\b"#) { action = "walking" }
            else if has(#"\b(runn?\w*)\b"#) { action = "running" }
            else if has(#"\b(sit\w*|seated)\b"#) { action = "seated" }
            else if has(#"\b(stand\w*)\b"#) { action = "upright" }
            if has(#"\b(bench)\b"#) { setting = has(#"\b(ocean|water|sea)\b"#) ? "on a bench by water" : "on a bench" }
            else if has(#"\b(chair|lounger)\b"#), ["bending over", "reclining", "seated", ""].contains(action) { setting = "at a chair" }
            else if has(#"\b(sailboat|boat)\b"#) { setting = "on a boat" }
            else if has(#"\b(forest|jungle|woods|trees)\b"#) { setting = "among trees" }
            else if has(#"\b(beach|sand|sandy|shore)\b"#) { setting = "on a beach" }
        }
        else if has(#"\b(sunset|sun setting|setting sun)\b"#) { subject = has(#"\b(water|ocean|sea)\b"#) ? "Sunset over water" : "Sunset" }
        else if has(#"\b(sailboat|boat|yacht|vessel)\b"#) {
            subject = has(#"\b(sailboat)\b"#) ? "Sailboat" : "Boat"
            if has(#"\b(speeding|cruising|sailing|moving|travel\w*)\b"#) { action = "travelling on water" }
            else { setting = "on water" }
        }
        else if has(#"\b(beach|shore|sand)\b"#) { subject = "Beach and water" }
        else if has(#"\b(forest|jungle|trees)\b"#) { subject = "Trees" }
        else if has(#"\b(ocean|sea|water)\b"#) { subject = "Water view" }
        if subject.isEmpty, !t.isEmpty, !has(unclear) { subject = scene }
        guard !subject.isEmpty else { return nil }
        // A still image does not establish flight motion, swing oscillation or emotion.
        return Meaning(subject: subject, action: action, setting: setting)
    }
    /// Captions of a blurred, dark or empty picture: such a scene is not worth a shot.
    private static let unclear = #"\b(blurry|blurred|dark) (and|image|photo\w*|picture|view|abstract)\b|\bimage (is|appears) (\w+ )?(blurry|blurred|dark|black)\b|\b(blank|abstract|indistinct|unrecognizable)\b|\btextured? (surface|pattern|background|canvas)\b|\b(black|white|gray|grey) (screen|canvas|background with)\b"#
    static func supports(_ a: Meaning, _ b: Meaning) -> Bool {
        // Whatever is clearly seen belongs to a general scene; a general scene says nothing about a particular state.
        if a.subject == scene { return true }
        let people = ["Person", "People"]
        let sameSubject = a.subject == b.subject || (people.contains(a.subject) && people.contains(b.subject))
        guard sameSubject, !incompatible(a,b) else { return false }
        if !a.action.isEmpty && a.action != b.action && !(a.action == "upright" && b.action == "walking") { return false }
        if !a.setting.isEmpty && a.setting != b.setting { return false }
        return true
    }
    static func incompatible(_ a: Meaning, _ b: Meaning) -> Bool {
        let personA = ["Person", "People"].contains(a.subject)
        let personB = ["Person", "People"].contains(b.subject)
        if personA && personB {
            let actions = Set([a.action,b.action])
            let neutralUpright = actions.isSubset(of: ["upright", "walking"])
            let uncertainDismount = actions == Set(["riding a bicycle", "walking"])
            if !a.action.isEmpty && !b.action.isEmpty && a.action != b.action && !neutralUpright && !uncertainDismount { return true }
            if !a.setting.isEmpty && !b.setting.isEmpty && a.setting != b.setting { return true }
            return false
        }
        if !personA && !personB && a.subject != b.subject {
            let generic = ["Beach and water", "Water view", "Swing", scene]
            return !generic.contains(a.subject) && !generic.contains(b.subject)
        }
        // Subject disappears from a frame/caption under camera motion: absence is not a new event.
        return false
    }
    static func description(_ m: Meaning, texts: [String]) -> String {
        var text = m.description.replacingOccurrences(of: "upright", with: "standing")
        func repeated(_ pattern: String) -> Bool {
            texts.filter { $0.range(of: pattern, options: [.regularExpression,.caseInsensitive]) != nil }.count >= 2
        }
        if m.action == "upright", repeated(#"\bwalk\w*\b"#) { text = text.replacingOccurrences(of: "standing", with: "walking") }
        if m.subject == "People", repeated(#"\b(two people|man and a woman)\b"#) { text = text.replacingOccurrences(of: "People", with: "Two people") }
        if ["Person", "People"].contains(m.subject), repeated(#"\bholding hands\b"#) { text += ", holding hands" }
        if !text.contains("Sunset"), repeated(#"\bsunset\b"#) { text += " at sunset" }
        return text
    }
    static func detect(mediaID: UUID, observations input: [VideoEventAnalysis.Observation], duration: Double, primaryObject: String? = nil) -> VideoEventAnalysis {
        let observations = input.filter { $0.pts.isFinite && $0.pts >= 0 && $0.pts <= duration && !$0.text.isEmpty }
            .sorted {
                if $0.pts != $1.pts { return $0.pts < $1.pts }
                if $0.text != $1.text { return $0.text < $1.text }
                if $0.source != $1.source { return $0.source < $1.source }
                if $0.sampleIndex != $1.sampleIndex { return $0.sampleIndex < $1.sampleIndex }
                return false
        }
        let conflicts = Set(Dictionary(grouping: observations, by: \.pts).filter { _, values in
            let labels = values.compactMap { meaning($0.text) }
            return labels.contains { a in labels.contains { b in incompatible(a,b) } }
        }.keys)
        let meanings = observations.map { observation -> Meaning? in
            guard !conflicts.contains(observation.pts), let m = meaning(observation.text), m.subject != scene else { return nil }
            // Positive dominant-object evidence may choose a safer focus without
            // treating missing person detections as proof that nobody is present.
            if primaryObject == "boat", m.setting == "on a boat" {
                return Meaning(subject: observation.text.lowercased().contains("sailboat") ? "Sailboat" : "Boat", action: "", setting: "on water")
            }
            return m
        }
        // Only repeated nearby positive descriptions establish a state. Isolated caption
        // changes and image cuts do not create semantic events.
        var groups: [(meaning: Meaning, indices: [Int])] = []
        var pending: [(Int, Meaning)] = []
        for i in observations.indices {
            guard let m = meanings[i] else { continue }
            if let current = groups.last, !incompatible(current.meaning, m) {
                if supports(current.meaning, m), current.indices.last.map({ observations[$0].pts != observations[i].pts }) == true {
                    groups[groups.count-1].indices.append(i)
                    pending = []
                }
                // Missing action/subject does not extend its temporal support or reset a possible change.
            } else {
                if let last = pending.last, observations[last.0].pts == observations[i].pts { continue }
                if let last = pending.last, !incompatible(last.1, m), !last.1.action.isEmpty, m.action.isEmpty { continue }
                if let last = pending.last,
                    !supports(last.1, m) || !supports(m, last.1) || observations[i].pts-observations[last.0].pts > 2.5
                { pending = [] }
                pending.append((i,m))
                if pending.count >= 2 {
                    let candidate = pending.max { lhs, rhs in
                        lhs.1.description.count < rhs.1.description.count
                    }!.1
                    groups.append((candidate, pending.map(\.0)))
                    pending = []
                }
            }
        }
        // No particular state repeats: what is clearly seen makes a general scene.
        if groups.isEmpty {
            let clear = observations.indices.filter { !conflicts.contains(observations[$0].pts) && meaning(observations[$0].text) != nil }
            if Set(clear.map { observations[$0].pts }).count >= 2 { groups = [(Meaning(subject: scene, action: "", setting: ""), clear)] }
        }
        // A single supported observation can still represent a sampled moment, with
        // explicit uncertainty, rather than inventing coverage of the entire scene.
        if groups.isEmpty, conflicts.isEmpty, let i = meanings.firstIndex(where: { $0 != nil }), let m = meanings[i],
           meanings.compactMap({ $0 }).allSatisfy({ !incompatible(m,$0) }) { groups = [(m,[i])] }
        let baseUncertainty = ["Frame descriptions are VLM observations, not verified action recognition.",
            "Support is discrete source PTS; no exact action onset, offset or continuous occupancy is inferred.",
            ] +
            (primaryObject == nil ? [] : ["Focus prioritizes independently detected dominant object; unconfirmed person details remain unresolved."])
        let resolvedGroups = groups.map { group -> (meaning: Meaning, indices: [Int]) in
            guard group.meaning.subject != scene, group.meaning.action.isEmpty || group.meaning.action == "upright" else { return group }
            let positive = group.indices.compactMap { meanings[$0] }.filter { !$0.action.isEmpty && $0.action != "upright" }
            let supportedActions = Dictionary(grouping: positive, by: \.action).filter { $0.value.count >= 2 }
            guard supportedActions.count == 1, let refined = supportedActions.values.first?.first else { return group }
            let indices = group.indices.filter { meanings[$0].map { supports(refined,$0) } ?? false }
            guard indices.count >= 2 else { return group }
            return (refined,indices)
        }
        let events: [VideoEventAnalysis.Event] = resolvedGroups.map { group in
            let pts = group.indices.map { observations[$0].pts }
            let seed = mediaID.uuidString.lowercased() + "|" + revision + "|" + group.meaning.key + "|" + String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), pts[0])
            let digest = SHA256.hash(data: Data(seed.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            return .init(id: "e" + digest, description: description(group.meaning, texts: group.indices.map { observations[$0].text }),
                         kind: group.meaning.action.isEmpty ? "scene" : "sampledActionOrState",
                         observedPTS: pts, evidenceIndices: group.indices, supportStart: pts.first!, supportEnd: pts.last!,
                         uncertainty: baseUncertainty + (pts.count == 1 ? ["Single observation only; unconfirmed moment."] : []))
        }
        let transitions = zip(events,events.dropFirst()).map { a,b in
            VideoEventAnalysis.Transition(from: a.id, to: b.id, lastPreviousPTS: a.supportEnd, firstNextPTS: b.supportStart, boundary: "unknown within observation bracket; not a trim boundary")
        }
        return .init(schemaVersion: VideoEventAnalysis.version, mediaID: mediaID, observations: observations,
                     events: events, transitions: transitions,
                     unassignedObservationIndices: observations.indices.filter { i in !events.contains { $0.evidenceIndices.contains(i) } },
                     uncertainty: baseUncertainty + (conflicts.isEmpty ? [] : ["Conflicting descriptions at the same PTS are retained but excluded from event support."]) + (events.isEmpty ? ["No supported semantic event; no artificial filler emitted."] : []) +
                        (pending.isEmpty ? [] : ["Isolated possible change retained in observations, not promoted to an event."]))
    }
}
