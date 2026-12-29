import Foundation

/// Describes visible subject evidence. It does not judge photographic quality.
nonisolated enum SubjectVisibilityAnalyzer {
    static func evaluate(
        subject: MediaSubjectAnalysis.Subject?,
        people: MediaPeopleAnalysis.Sample?,
        composition: CompositionMeasurements.Sample?,
        depth: DepthAnalyzerSampleResult?
    ) -> MediaSubjectAnalysis.Visibility {
        let unknown = MediaSubjectAnalysis.Visibility(level: .unknown)
        guard let subject, subject.selection == .single,
              let personIndex = subject.members.first?.personIndex,
              let person = composition?.personInstances.first(where: {
                  $0.personIndex == personIndex
              }), let instances = composition?.foregroundInstances,
              let people, people.people.indices.contains(personIndex) else {
            return unknown
        }
        let reliableJoints = people.poses.first(where: { $0.personIndex == personIndex })?
            .joints.filter { ($0.point.confidence ?? 0) >= 0.35 } ?? []

        let mask = person.mask
        guard mask.width == MediaSpatialGrid.side, mask.height == MediaSpatialGrid.side else {
            return unknown
        }
        let side = mask.width
        let subjectCells = (0..<(side * side)).filter {
            mask.value(column: $0 % side, row: $0 / side) >= 0.35
        }
        guard subjectCells.count >= 12 else { return unknown }
        let rows = (0..<side).map { row -> ClosedRange<Int>? in
            let columns = (0..<side).filter { mask.value(column: $0, row: row) >= 0.35 }
            guard let first = columns.first, let last = columns.last, last - first >= 2 else { return nil }
            return (first + 1)...(last - 1)
        }
        let supportedRows = rows.indices.filter { rows[$0] != nil }
        let envelopes = rows.indices.map { row in
            rows[row] ?? supportedRows.min { abs($0 - row) < abs($1 - row) }.flatMap { rows[$0] }
        }
        let personBox = people.people[personIndex].boundingBox
        let subjectDepth: Double? = depth.flatMap { sample in
            median(subjectCells.map {
                sample.spatialDepth.value(column: $0 % side, row: $0 / side)
            })
        }

        var frontCells = Set<Int>()
        var ambiguous = false
        for instance in instances {
            guard instance.mask.width == side, instance.mask.height == side else { continue }
            let candidate = (0..<(side * side)).filter { cell in
                let column = cell % side
                let row = cell / side
                let point = mask.point(column: column, row: row)
                guard point.x >= personBox.x,
                      point.x <= personBox.x + personBox.width,
                      point.y >= personBox.y,
                      point.y <= personBox.y + personBox.height,
                      instance.mask.value(column: column, row: row) >= 0.5,
                      mask.value(column: column, row: row) < 0.25 else { return false }
                return envelopes[row]?.contains(column) ?? false
            }
            guard candidate.count >= 3,
                  Double(candidate.count) / Double(subjectCells.count + candidate.count) >= 0.05 else {
                continue
            }
            guard let subjectDepth, let depth else {
                ambiguous = true
                continue
            }
            let candidateDepth = median(candidate.map {
                depth.spatialDepth.value(column: $0 % side, row: $0 / side)
            }) ?? 1
            if candidateDepth + 0.06 < subjectDepth {
                frontCells.formUnion(candidate)
            } else if abs(candidateDepth - subjectDepth) <= 0.06 {
                ambiguous = true
            }
        }
        let fraction = Double(frontCells.count) / Double(subjectCells.count + frontCells.count)
        if fraction >= 0.42 {
            return MediaSubjectAnalysis.Visibility(level: .severe)
        }
        if fraction >= 0.08 {
            return MediaSubjectAnalysis.Visibility(level: .partial)
        }
        if ambiguous || !frontCells.isEmpty { return unknown }
        let jointY = reliableJoints.map(\.point.y)
        let poseSpan = (jointY.max() ?? 0) - (jointY.min() ?? 0)
        guard reliableJoints.count >= 6,
              poseSpan >= subject.boundingBox.height * 0.35 else { return unknown }
        return MediaSubjectAnalysis.Visibility(level: .clear)
    }

    private static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
