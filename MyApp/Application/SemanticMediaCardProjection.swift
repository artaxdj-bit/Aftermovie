import Foundation

/// Saved evidence helpers used by the current PHOTO/VIDEO GMI.
nonisolated enum SemanticMediaCardProjection {
    static func words(_ value: String) -> String {
        let vocabulary = [
            "eyeLevel": "eye level", "highAngle": "high angle", "lowAngle": "low angle", "topDown": "overhead",
            "ridingDriving": "riding or driving", "eatingDrinking": "eating or drinking",
            "talkingInteracting": "social interaction", "performingDancing": "performing or dancing",
            "swimmingWaterActivity": "water activity", "sportActivity": "sport", "otherActivity": "",
            "urbanStreet": "street", "architectureLandmark": "architecture", "natureLandscape": "landscape",
            "waterCoast": "coast", "foodDining": "dining", "transit": "transport", "transportTransit": "transport", "marketShopping": "market"]
        return vocabulary[value] ?? value.replacingOccurrences(of: " observed", with: "")
    }
    static func useful(_ fact: MediaInspectorAnalysis.Fact) -> Bool {
        GlobalMediaIndex.informative(fact) && fact.conflicts.isEmpty &&
            !["none", "mixed", "other", "otherActivity", "environment", "people within a wide scene", "people present"].contains(fact.value)
    }

    static func fact(_ domain: String, _ value: String, at time: Double?, end: Double? = nil, accepted: Bool = true) -> MediaInspectorAnalysis.Fact {
        .init(domain: domain, value: value, state: accepted ? .accepted : .unknown, sources: [], sampleIndices: [],
              range: time.map { .init(start: $0, end: end ?? $0) }, conflicts: [])
    }

    static func extraFacts(_ media: DirectorMediaRepresentation.Media) -> [MediaInspectorAnalysis.Fact] {
        var result: [MediaInspectorAnalysis.Fact] = []
        let samples = media.card.objectAnalysis?.samples ?? []
        // Small/weak detections are particularly prone to unrelated COCO labels.
        func significant(_ detection: MediaObjectAnalysis.Detection) -> Bool {
            let b = detection.boundingBox
            return detection.confidence >= 0.9 && detection.confidence.isFinite &&
                b.x.isFinite && b.y.isFinite && b.width.isFinite && b.height.isFinite &&
                b.width > 0 && b.height > 0 && b.width <= 1 && b.height <= 1 && b.width * b.height >= 0.02 && detection.classLabel != "person"
        }
        let labels = Set(samples.flatMap { $0.detections.filter(significant).map(\.classLabel) }).sorted()
        for sample in samples {
            for label in labels {
                if media.card.kind == .video && samples.filter({ $0.detections.contains { $0.classLabel == label && significant($0) } }).count < 3 { continue }
                result.append(fact("object:" + label, label, at: sample.timeOffset,
                                   accepted: sample.detections.contains { $0.classLabel == label && significant($0) }))
            }
        }
        for sample in media.card.peopleAnalysis?.samples ?? [] {
            var raised = false
            for pose in sample.poses {
                guard let person = pose.personIndex, sample.people.indices.contains(person), sample.people[person].confidence >= 0.8 else { continue }
                // An upright torso and a visible hand above its shoulder support
                // a raised hand, but do not establish waving, cheering or greeting.
                func point(_ name: String) -> MediaPeopleAnalysis.Point? {
                    guard let p = pose.joints.first(where: { $0.name == name })?.point,
                          let confidence = p.confidence, confidence.isFinite, confidence >= 0.8,
                          p.x.isFinite, p.y.isFinite, (0...1).contains(p.x), (0...1).contains(p.y) else { return nil }
                    return p
                }
                guard let root = point("root"), let neck = point("neck_1_joint"),
                      neck.y - root.y >= 0.1, abs(neck.x - root.x) < (neck.y - root.y) * 0.5 else { continue }
                for side in ["left", "right"] {
                    if let shoulder = point(side + "_shoulder_1_joint"), let hand = point(side + "_hand_joint"),
                       hand.y > shoulder.y + max(0.04, (neck.y - root.y) * 0.2) { raised = true }
                }
            }
            result.append(fact("pose", "raised hand", at: sample.timeOffset, accepted: raised))
        }
        return result
    }

}
