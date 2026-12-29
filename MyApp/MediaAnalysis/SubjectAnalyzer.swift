import Foundation

nonisolated struct SubjectAnalyzer {
    private struct Candidate {
        let rect: MediaSubjectAnalysis.Rect
        let label: String?
        let score: Double
        let member: MediaSubjectAnalysis.Subject.Member
    }

    func analyze(
        samples: [PreparedMediaSample],
        objects: MediaObjectAnalysis?,
        composition: CompositionMeasurements?,
        people: MediaPeopleAnalysis?,
        depth: [DepthAnalyzerSampleResult]
    ) -> MediaSubjectAnalysis? {
        guard !samples.isEmpty else { return nil }
        let results = samples.map { prepared in

            let index = prepared.sampleIndex
            let objectSample = objects?.samples.first { $0.sampleIndex == index }
            let compositionSample = composition?.samples.first { $0.sampleIndex == index }
            let peopleSample = people?.samples.first { $0.sampleIndex == index }
            let depthSample = depth.first { $0.sampleIndex == index }
            let candidates = candidates(
                objects: objectSample,
                composition: compositionSample,
                people: peopleSample,
                depth: depthSample
            )
            let subject = select(candidates)
            let visibility = SubjectVisibilityAnalyzer.evaluate(
                subject: subject, people: peopleSample,
                composition: compositionSample, depth: depthSample
            )
            return MediaSubjectAnalysis.Sample(
                sampleIndex: index,
                timeOffset: prepared.timeOffset,
                mainSubject: subject,
                visibility: visibility
            )
        }
        return MediaSubjectAnalysis(samples: results)
    }

    private func candidates(
        objects: MediaObjectAnalysis.Sample?,
        composition: CompositionMeasurements.Sample?,
        people: MediaPeopleAnalysis.Sample?,
        depth: DepthAnalyzerSampleResult?
    ) -> [Candidate] {
        guard composition?.attention != nil else { return [] }
        let salient = composition?.attention?.salientRegions.map {
            MediaSubjectAnalysis.Rect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
        } ?? []
        let foreground = composition?.foregroundInstances?.compactMap {
            $0.spatialDistribution.boundingBox.map {
                MediaSubjectAnalysis.Rect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
            }
        } ?? []
        let faces = people?.faces.map {
            MediaSubjectAnalysis.Rect(
                x: $0.boundingBox.x, y: $0.boundingBox.y,
                width: $0.boundingBox.width, height: $0.boundingBox.height
            )
        } ?? []
        let humans = people?.people.map {
            MediaSubjectAnalysis.Rect(
                x: $0.boundingBox.x, y: $0.boundingBox.y,
                width: $0.boundingBox.width, height: $0.boundingBox.height
            )
        } ?? []
        var result: [Candidate] = []
        for (detectionIndex, object) in (objects?.detections ?? []).enumerated() {
            let box = object.boundingBox
            let rect = MediaSubjectAnalysis.Rect(
                x: box.x, y: box.y, width: box.width, height: box.height
            )
            let saliency = salient.map { overlap(rect, $0) }.max() ?? 0
            let foregroundSupport = foreground.map { overlap(rect, $0) }.max() ?? 0
            let faceSupport = faces.contains { overlap(rect, $0) > 0.35 }
            let peopleSupport = humans.contains { overlap(rect, $0) > 0.40 }
            let center = composition?.attention.map {
                1 - min(1, hypot(rect.centerX - $0.center.x, rect.centerY - $0.center.y) / 0.7)
            } ?? 0
            let area = min(1, rect.area / 0.35)
            let depthSupport = depth.map {
                min(0.08, $0.foregroundBackgroundSeparation * foregroundSupport * 0.08)
            } ?? 0
            let score = 0.25 * object.confidence + 0.28 * saliency
                + 0.18 * foregroundSupport + 0.14 * center + 0.10 * area
                + (faceSupport ? 0.12 : 0) + (peopleSupport ? 0.06 : 0) + depthSupport
            let personIndex = associatedPerson(rect, people: people?.people ?? [])
            result.append(Candidate(
                rect: rect, label: personIndex == nil ? nil : "person", score: score,
                member: .init(
                        detectionIndex: detectionIndex, personIndex: personIndex,
                    foregroundIndex: composition?.personInstances.first {
                        $0.personIndex == personIndex && personIndex != nil
                    }?.foregroundIndex
                )
            ))
        }
        for (personIndex, person) in (people?.people ?? []).enumerated() {
            let box = person.boundingBox
            let rect = MediaSubjectAnalysis.Rect(
                x: box.x, y: box.y, width: box.width, height: box.height
            )
            guard !result.contains(where: { $0.member.personIndex == personIndex }) else { continue }
            let saliency = salient.map { overlap(rect, $0) }.max() ?? 0
            let support = foreground.map { overlap(rect, $0) }.max() ?? 0
            let center = composition?.attention.map {
                1 - min(1, hypot(rect.centerX - $0.center.x, rect.centerY - $0.center.y) / 0.7)
            } ?? 0
            let score = 0.25 * person.confidence + 0.28 * saliency
                + 0.18 * support + 0.14 * center + 0.10 * min(1, rect.area / 0.35)
            result.append(Candidate(
                rect: rect, label: "person", score: score,
                member: .init(
                        detectionIndex: nil, personIndex: personIndex,
                              foregroundIndex: composition?.personInstances.first {
                                  $0.personIndex == personIndex
                              }?.foregroundIndex)
            ))
        }
        for rect in foreground
            where !result.contains(where: { overlap(rect, $0.rect) > 0.65 }) {
            let saliency = salient.map { overlap(rect, $0) }.max() ?? 0
            let center = composition?.attention.map {
                1 - min(1, hypot(rect.centerX - $0.center.x, rect.centerY - $0.center.y) / 0.7)
            } ?? 0
            let faceSupport = faces.contains { overlap(rect, $0) > 0.35 }
            let score = 0.28 * saliency + 0.14 * center
                + 0.10 * min(1, rect.area / 0.35) + (faceSupport ? 0.12 : 0)
            let foregroundIndex = composition?.foregroundInstances?.first {
                guard let box = $0.spatialDistribution.boundingBox else { return false }
                return box.x == rect.x && box.y == rect.y
                    && box.width == rect.width && box.height == rect.height
            }?.index
            let personIndex = composition?.personInstances.first {
                $0.foregroundIndex == foregroundIndex && foregroundIndex != nil
            }?.personIndex
            result.append(Candidate(
                rect: rect, label: personIndex == nil ? nil : "person", score: score,
                member: .init(
                        detectionIndex: nil, personIndex: personIndex,
                              foregroundIndex: foregroundIndex)
            ))
        }
        return result.sorted { $0.score > $1.score }
    }

    private func associatedPerson(
        _ rect: MediaSubjectAnalysis.Rect,
        people: [MediaPeopleAnalysis.Person]
    ) -> Int? {
        let scored = people.enumerated().map { index, person in
            let box = person.boundingBox
            let human = MediaSubjectAnalysis.Rect(
                x: box.x, y: box.y, width: box.width, height: box.height
            )
            return (index, intersection(rect, human) / max(human.area, 0.0001))
        }
        guard let best = scored.max(by: { $0.1 < $1.1 }), best.1 >= 0.45 else {
            return nil
        }
        return best.0
    }

    private func select(_ candidates: [Candidate]) -> MediaSubjectAnalysis.Subject? {
        guard let first = candidates.first, first.score >= 0.40 else { return nil }
        let rivals = candidates.dropFirst().filter {
            $0.score >= max(0.35, first.score * 0.80)
                && first.member.personIndex != nil
                && $0.member.personIndex != nil
                && $0.member.personIndex != first.member.personIndex
                && overlap(first.rect, $0.rect) < 0.70
        }
        if rivals.isEmpty {
            return MediaSubjectAnalysis.Subject(
                selection: .single, boundingBox: first.rect,
                labels: first.label.map { [$0] } ?? [],
                members: [first.member]
            )
        }
        var members = [first]
        for rival in rivals where !members.contains(where: {
            $0.member.personIndex == rival.member.personIndex
        }) {
            members.append(rival)
        }
        guard members.count <= 4 else { return nil }
        let minX = members.map(\.rect.x).min() ?? 0
        let minY = members.map(\.rect.y).min() ?? 0
        let maxX = members.map { $0.rect.x + $0.rect.width }.max() ?? 1
        let maxY = members.map { $0.rect.y + $0.rect.height }.max() ?? 1
        let union = MediaSubjectAnalysis.Rect(
            x: minX, y: minY, width: maxX - minX, height: maxY - minY
        )
        guard union.area < 0.80 else { return nil }
        return MediaSubjectAnalysis.Subject(
            selection: .group,
            boundingBox: union,
            labels: Array(Set(members.compactMap(\.label))).sorted(),
            members: members.map(\.member)
        )
    }

    private func intersection(_ a: MediaSubjectAnalysis.Rect, _ b: MediaSubjectAnalysis.Rect) -> Double {
        max(0, min(a.x + a.width, b.x + b.width) - max(a.x, b.x))
            * max(0, min(a.y + a.height, b.y + b.height) - max(a.y, b.y))
    }

    private func overlap(_ a: MediaSubjectAnalysis.Rect, _ b: MediaSubjectAnalysis.Rect) -> Double {
        let shared = intersection(a, b)
        let union = a.area + b.area - shared
        return union > 0 ? shared / union : 0
    }
}

extension MediaSubjectAnalysis.Rect {
    fileprivate nonisolated var area: Double { width * height }
    fileprivate nonisolated var centerX: Double { x + width / 2 }
    fileprivate nonisolated var centerY: Double { y + height / 2 }
}
