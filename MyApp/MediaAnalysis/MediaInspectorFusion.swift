import Foundation

/// One projection of independent producer measurements into current GMI/Swift evidence.
nonisolated enum MediaInspectorFusion {
    static func make(
        card: MediaCard, samples: [PreparedMediaSample], semantics: MediaSemanticAnalysis?,
        metrics: [VisualMetricsSampleResult]
    ) -> (inspector: MediaInspectorAnalysis, scene: MediaSceneUnderstanding?) {
        typealias Analysis = MediaInspectorAnalysis
        var facts: [Analysis.Fact] = []
        var spatialValues: [String?] = []
        for prepared in samples {
            let index = prepared.sampleIndex
            let semantic = semantics?.samples.first {
                $0.sampleIndex == index && $0.actualTime == prepared.timeOffset
            }
            func supported(_ name: String) -> Bool { (semantic?.margins[name] ?? 0) >= 0.025 }
            func append(_ domain: String, _ value: String?, _ sources: [String]) {
                let value = value ?? "unknown"
                facts.append(
                    .init(
                        domain: domain, value: value,
                        state: value == "unknown" || sources.isEmpty ? .unknown : .accepted,
                        sources: sources, sampleIndices: [index],
                        range: prepared.timeOffset.map { .init(start: $0, end: $0) },
                conflicts: []))
            }
            let setting = supported("sceneContext") ? coarseSetting(semantic?.sceneContext) : nil
            append("environment", setting, setting == nil ? [] : ["mobileCLIP"])
            let count =
                card.peopleAnalysis?.samples.first { $0.sampleIndex == index }?.people.filter {
                    $0.confidence >= 0.5
                }.count ?? 0
            if count > 0 {
                append(
                    "people", count == 1 ? "1 person observed" : "\(count) people observed",
                    ["Vision:humanRectangles"])
            } else {
                append("people", nil, [])
            }
            let subject = card.subjectAnalysis?.samples.first { $0.sampleIndex == index }?.mainSubject
            let environmental =
                supported("candidateRole")
                && [.establishing, .context, .atmosphere].contains(semantic?.candidateRole)
            if environmental && supported("shotScale") && semantic?.shotScale == .wide {
                append("semanticFocus", "environment", ["mobileCLIP"])
            } else if subject?.selection == .group
                && subject?.members.allSatisfy({ $0.personIndex != nil }) == true
            {
                append("semanticFocus", "group", ["Vision:subjectGeometry"])
            } else if subject?.members.contains(where: { $0.personIndex != nil }) == true,
                let box = subject?.boundingBox, box.width * box.height >= 0.18
            {
                append("semanticFocus", "person", ["Vision:subjectGeometry"])
            } else {
                append("semanticFocus", nil, [])
            }
            let activity =
                supported("actionEvent") && semantic?.actionEvent != MediaSemanticAnalysis.ActionEvent.none
                    && semantic?.actionEvent != .otherActivity ? semantic?.actionEvent.rawValue : nil
            append("activity", activity, activity == nil ? [] : ["mobileCLIP"])
            let spatial: String? =
                supported("shotScale") && semantic?.shotScale == .detail
                ? "detail view"
                : supported("shotScale") && semantic?.shotScale == .wide ? "wide scene" : nil
            spatialValues.append(spatial)
            // Unknown observations remain explicit, preserving the unanimous shot-scale rule.
            if let semantic {
                append(
                    "shotScale", supported("shotScale") ? semantic.shotScale.rawValue : nil,
                    ["mobileCLIP:withinHeadMargin"])
                append(
                    "viewpoint", supported("viewpoint") ? semantic.viewpoint.rawValue : nil,
                    ["mobileCLIP:withinHeadMargin"])
            }
        }
        let knownSpatial = spatialValues.compactMap { $0 }
        let spatial =
            knownSpatial.count == spatialValues.count && Set(knownSpatial).count == 1
            ? knownSpatial.first : nil
        return (
            .init(
                schemaVersion: Analysis.currentSchemaVersion,
                appearances: metrics.map {
                    .init(sampleIndex: $0.sampleIndex, actualTime: $0.timeOffset, metrics: $0.analysis)
                }, facts: facts), spatial.map { .init(spatialContext: $0) }
        )
    }

    private static func coarseSetting(_ context: MediaSemanticAnalysis.SceneContext?) -> String? {
        switch context {
        case .urbanStreet: "urban street"
        case .architectureLandmark: "architecture"
        case .natureLandscape: "nature"
        case .waterCoast: "waterfront"
        case .interior: "interior"
        case .foodDining: "dining"
        case .transportTransit: "transit"
        case .marketShopping: "market or shop"
        case nil: nil
        }
    }

}
