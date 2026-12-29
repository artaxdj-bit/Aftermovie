import Foundation

nonisolated enum FastVLMAnalyzer {
    /// A bounded subset of frames ALREADY selected by the existing analyzer, including its endpoints.
    static func representatives<T>(_ samples: [T]) -> [T] {
        guard samples.count > 4 else { return samples }
        return (0..<4).map { samples[Int((Double($0) * Double(samples.count - 1) / 3).rounded())] }
    }
    static func analyze(samples: [PreparedMediaSample], card: MediaCard
    ) async throws -> MediaCaptionAnalysis? {
        guard FastVLMRuntime.available else { throw FastVLMRuntime.NotLoaded(reason: "its files are not there") }
        var outputs: [MediaCaptionAnalysis.Sample] = []
        for sample in representatives(samples) {
            try Task.checkCancellation()
            do {
                let raw = try await FastVLMRuntime.shared.caption(sample)
                outputs.append(FastVLMContentPolicy.evaluate(raw, card: card))
            } catch is CancellationError { throw CancellationError() }
            // Without the model no file gets a caption: the analysis stops and says so.
            catch let error as FastVLMRuntime.NotLoaded { throw error }
            catch { continue }
        }
        return .init(
            schemaVersion: 2, policyVersion: FastVLMContentPolicy.version,
            modelRevision: FastVLMRuntime.revision,
            samples: outputs)
    }
}

/// Conservative finite rules, not a general semantic verifier. Nonconfirmation stays unconfirmed.
nonisolated enum FastVLMContentPolicy {
    static let version = 2
    static func evaluate(_ raw: FastVLMRawSample, card: MediaCard) -> MediaCaptionAnalysis.Sample {
        var text = raw.raw.trimmingCharacters(in: .whitespacesAndNewlines)
        func remove(_ pattern: String, replacement: String = "") {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return }
            text = regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: replacement)
        }
        let objectSample = card.objectAnalysis?.samples.first { $0.sampleIndex == raw.sampleIndex }
        let people = card.peopleAnalysis?.samples.first { $0.sampleIndex == raw.sampleIndex }
        let detections = objectSample?.detections.filter { $0.confidence >= 0.9 && $0.boundingBox.width * $0.boundingBox.height >= 0.02 } ?? []
        let visiblePeople = people?.people.filter { $0.confidence >= 0.8 }.count ?? 0
        if raw.finishReason != "eos" {
            text = ""
        }
        // Only positive measurements can contradict an explicit negative assertion.
        let lower = text.lowercased()
        if lower.contains("no people") || lower.contains("no person") || lower.contains("unoccupied") || lower.contains("empty beach"),
           visiblePeople > 0 || detections.contains(where: { $0.classLabel == "person" }) {
            text = ""
        }
        for detection in detections where detection.classLabel != "person" {
            if text.lowercased().contains("no " + detection.classLabel) {
                text = ""
            }
        }
        // A handstand requires a near-vertical torso. Reject the pose clause only with
        // positively measured horizontal torso joints; missing joints never disprove it.
        if text.lowercased().contains("handstand"), let poses = people?.poses {
            let horizontal = poses.contains { pose in
                func point(_ name: String) -> MediaPeopleAnalysis.Point? {
                    pose.joints.first { $0.name == name && ($0.point.confidence ?? 0) >= 0.6 }?.point
                }
                guard let shoulder = point("right_shoulder_1_joint"), let hip = point("right_upLeg_joint") else { return false }
                let dx = abs(shoulder.x-hip.x)
                let dy = abs(shoulder.y-hip.y)
                return dx > 0.1 && dx > dy * 3
            }
            if horizontal {
                text = ""
            }
        }
        // Remove entire abstract clauses first, so deleting adjectives does not leave
        // dangling "creating a ... atmosphere" or "inviting viewers to imagine" prose.
        remove(
            #",?\s*\b(?:creating|evoking|conveying|inviting viewers|inviting people|encouraging viewers)\b[^.]*"#
        )
        remove(#",?\s*\bshowcasing (?:the )?(?:beauty|complexity|tranquility|serenity)\b[^.]*"#)
        remove(#",?\s*adorned with [^,.]*\b(?:logo|text|word|brand|inscription)\b[^,.]*"#)
        remove(
            #"\b(serene|beautiful|beauty|peaceful|tranquil|idyllic|picturesque|stunning|breathtaking|pristine|joyful|happy|romantic|intimate|adventurous|majestic|relaxing|relaxed|energetic|vibrant|luxurious|inviting|bustling|strikingly|gorgeous|stunningly)\b"#
        )
        remove(#"\b(enjoying|admiring|celebrating|having fun|relaxing)\b[^,.]*"#)
        remove(#"\b(?:with )?(?:the )?(?:word|words|text|logo|brand|inscription)\b[^,.]*"#)
        remove(#"[\"“][^\"”]*[\"”]"#)
        remove(#"\b(?:possibly|probably|likely|appears to be|seems to be)\b[^,.]*"#)
        remove(#"\b(?:Maldives|Maldivian|Bali|Hawaii|Paris|London|Dubai)\b"#)
        text = text.replacingOccurrences(of: #"(?i)\b(?:the image depicts|the image shows|the image captures|this image shows|the scene depicts|a scene featuring|a scene of)\s*"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)\ba couple\b"#, with: "Two people", options: .regularExpression)
        // Family/romantic roles are not established by a still frame.
        remove(#"\bfamily\b"#, replacement: "group")
        for (role, visible) in [("father", "man"), ("mother", "woman"), ("daughter", "girl"), ("son", "boy"),
        ] {
            remove("\\b" + role + "\\b", replacement: visible)
        }
        text = text.replacingOccurrences(of: #"(?i)\b(a|an)\s+and\s+"#, with: "$1 ", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)\b(a|an)\s+(?:and\s+)+(scene|setting)\b"#, with: "a $2", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)\b(scene|setting)\s+(?:of|with)\b"#, with: "$1 with", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i),?\s*where people are\s*$"#, with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)\bis\s*,\s*with\b"#, with: "with", options: .regularExpression)
        for (single, plural) in [("sits", "sit"), ("stands", "stand"), ("walks", "walk"), ("looks", "look"), ("is", "are"),
        ] {
            text = text.replacingOccurrences(of: "Two people " + single + " ", with: "Two people " + plural + " ")
        }
        text = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+([,.])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #",\s*(?:,|\.)"#, with: ".", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",.")))
        return .init(sampleIndex: raw.sampleIndex, actualTime: raw.actualTime, text: text)
    }
}
