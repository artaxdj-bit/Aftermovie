import Foundation
import CoreGraphics
import CryptoKit

nonisolated extension CinematicMontageEvidence {
    static func digest<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return SHA256.hash(data: try encoder.encode(value)).map { String(format: "%02x", $0) }.joined()
    }

    static func project(card: MediaCard, prepared: PreparedMediaAnalysis.Record) throws -> Media {
        let dependency = try digest([revision, try digest(card), try digest(prepared), prepared.sourceDigest])
        var anchors: [Int: Double?] = [:]
        for s in card.inspector?.appearances ?? [] { anchors[s.sampleIndex] = .some(s.actualTime) }
        for s in card.subjectAnalysis?.samples ?? [] { anchors[s.sampleIndex] = .some(s.timeOffset) }
        for s in card.peopleAnalysis?.samples ?? [] { anchors[s.sampleIndex] = .some(s.timeOffset) }
        for s in card.objectAnalysis?.samples ?? [] { anchors[s.sampleIndex] = .some(s.timeOffset) }
        for s in card.compositionAnalysis?.samples ?? [] { anchors[s.sampleIndex] = .some(s.timeOffset) }
        for (i, frame) in prepared.frames.enumerated() {
            let time = frame.pts?.pts
            if !anchors.values.contains(where: { $0 == time }) { anchors[-100000-i] = .some(time) }
        }
        if card.kind == .image, anchors.isEmpty { anchors[0] = .some(nil) }
        let samples = anchors.keys.sorted().map { index -> Sample in
            let time = anchors[index]!
            func sameTime(_ other: Double?) -> Bool { other == time }
            let native = time.flatMap { t in prepared.trim?.frames.first { abs($0.pts-t) < 1e-8 } }
            let context = Context(sourceID: card.id, sourceDigest: prepared.sourceDigest, pts: time,
                nativePTS: native, coordinateSpace: "oriented-source-normalized-bottom-left")
            var regions: [ROI] = []
            func add(_ kind: String, _ role: String, _ labels: [String], _ box: CGRect,
                     _ confidence: Double?, _ provenance: String) {
                guard box.geometryUnitBox else { return }
                // Saved card and prepared checkpoint can describe the same ROI.
                // Preserve its semantic role/labels, but never append it twice.
                if let existing = regions.firstIndex(where: { r in
                    r.box.kind == kind && abs(r.box.x-box.minX) < 1e-6 && abs(r.box.y-box.minY) < 1e-6 &&
                        abs(r.box.width-box.width) < 1e-6 && abs(r.box.height-box.height) < 1e-6
                }) {
                    let prior = regions[existing]
                    regions[existing] = .init(id:prior.id,role:prior.role,
                        labels:Array(Set(prior.labels+labels)).sorted(),box:prior.box)
                    return
                }
                let id = "s\(index)-\(kind)-\(regions.count)"
                regions.append(.init(id: id, role: role, labels: labels,
                    box: .init(kind: kind, x: box.minX, y: box.minY, width: box.width, height: box.height,
                        confidence: confidence, sampleIndex: index, sourceTime: time, provenance: provenance)))
            }
            let subject = card.subjectAnalysis?.samples.first { $0.sampleIndex == index && sameTime($0.timeOffset) }
            if let s = subject?.mainSubject {
                let b = s.boundingBox
                add("subject", "main", s.labels, .init(x:b.x,y:b.y,width:b.width,height:b.height), nil,
                    "Persisted SubjectAnalyzer; member/selection identity unavailable after persistence")
            }
            if let people = card.peopleAnalysis?.samples.first(where: { $0.sampleIndex == index && sameTime($0.timeOffset) }) {
                for p in people.people {
                    let b = p.boundingBox
                    add("person", "protectedPerson", ["person"], .init(x:b.x,y:b.y,width:b.width,height:b.height), p.confidence, "Vision human rectangles")
                }
                for f in people.faces {
                    let b = f.boundingBox
                    add("face", "protectedFace", [], .init(x:b.x,y:b.y,width:b.width,height:b.height), f.confidence, "Vision face rectangles")
                }
            }
            for d in card.objectAnalysis?.samples.first(where: { $0.sampleIndex == index && sameTime($0.timeOffset) })?.detections ?? [] {
                let b = d.boundingBox
                add("object", "detectedObject", [d.classLabel], .init(x:b.x,y:b.y,width:b.width,height:b.height), d.confidence,
                    "Persisted D-FINE; label is retained, identity/main-subject membership is not inferred")
            }
            let attentionSample = card.compositionAnalysis?.samples.first { $0.sampleIndex == index && sameTime($0.timeOffset) }
            for b in attentionSample?.attention?.salientRegions ?? [] {
                add("attention", "attention", [], .init(x:b.x,y:b.y,width:b.width,height:b.height), nil, "Vision attention salient region")
            }
            for frame in prepared.frames where frame.pts?.pts == time {
                for r in frame.measurement.regions {
                    add(r.kind, r.kind == "attention" ? "attention" : "preparedProtection", [], r.rect,
                        r.confidence, r.provenance)
                }
            }
            let measuredAttention = regions.filter { $0.role == "attention" }.map(\.box)
            var facts = (card.inspector?.facts ?? []).filter { f in
                f.sampleIndices.contains(index) && ["shotScale", "activity", "viewpoint", "environment", "semanticFocus", "people"].contains(f.domain)
                    && (card.kind == .image ? f.range == nil : f.range.map { $0.start == time && $0.end == time } == true)
            }.map { f -> Fact in
                .init(domain: f.domain, observation: f.state == .accepted && f.conflicts.isEmpty
                    ? .measured(f.value, f.sources.joined(separator: "; "))
                    : .unknown("Inspector: \(f.value); \(f.conflicts.joined(separator: "; "))"))
            }
            for domain in ["shotScale","activity"] where !facts.contains(where: { $0.domain == domain }) {
                facts.append(.init(domain:domain,observation:.unknown("No saved \(domain) fact at this sample; file aggregate not used")))
            }
            let contrast = card.inspector?.appearances.first { $0.sampleIndex == index && sameTime($0.actualTime) }?.metrics.contrast
            return .init(context: context, sampleIndex: index, facts: facts, regions: regions,
                visibility: subject.map { $0.visibility.level == .unknown
                    ? .unknown("SubjectAnalyzer visibility unknown") : .measured($0.visibility.level.rawValue, "SubjectVisibilityAnalyzer") }
                    ?? .unknown("No saved subject visibility at this sample"),
                attention: attentionSample?.attention != nil || !measuredAttention.isEmpty ? .measured(measuredAttention, "Vision attention; masks/moments not persisted")
                    : .unknown("No saved attention at this sample"),
                reading: .measured(reading(regions: regions, contrast: contrast), "ROI distribution + local contrast; reading heuristic, not semantic confidence"))
        }
        let windows: [Window]
        if card.kind == .image {
            windows = [.init(eventID: nil, eventDescription:nil,eventKind:nil,observations:[],observedPTS: [], samples: samples, state: samples.isEmpty ? .unknown : .measured,
                provenance: "PHOTO source samples")]
        } else {
            windows = (prepared.events?.events ?? []).map { event in
                // No nearest-event extrapolation. Only the exclusive observed support hull
                // is usable; overlapping/foreign support and transition gaps stay unknown.
                let local = samples.filter { sample in
                    guard let t = sample.context.pts, t >= event.supportStart, t <= event.supportEnd else { return false }
                    let owners = prepared.events!.events.filter { t >= $0.supportStart && t <= $0.supportEnd }
                    let unassigned = prepared.events!.unassignedObservationIndices.contains { index in
                        prepared.events!.observations.indices.contains(index) && prepared.events!.observations[index].pts == t
                    }
                    return owners.count == 1 && owners[0].id == event.id && !unassigned
                }.sorted { $0.context.pts == $1.context.pts ? $0.sampleIndex < $1.sampleIndex : $0.context.pts! < $1.context.pts! }
                let observations = event.evidenceIndices.compactMap { i in
                    prepared.events!.observations.indices.contains(i) ? prepared.events!.observations[i] : nil
                }
                return .init(eventID: event.id,eventDescription:event.description,eventKind:event.kind,observations:observations,
                    observedPTS: event.observedPTS, samples: local,
                    state: local.isEmpty ? .unknown : .measured,
                    provenance: "Exclusive selected Event observed support; discrete samples, not continuous occupancy")
            }
        }
        return .init(schemaVersion: version, revision: revision, sourceID: card.id, sourceDigest: prepared.sourceDigest,
            dependency: dependency, windows: windows, photoQuality: .unknown(card.kind == .image
                ? "PHOTO pixels not measured yet" : "PHOTO zoom quality is not applicable to VIDEO"))
    }

    static func reading(regions: [ROI], contrast: Double?) -> Reading {
        // Count spatially distinct protected/attention regions; overlapping face/person/
        // subject boxes do not multiply the reading load of the same image location.
        var groups: [CGRect] = []
        for r in regions {
            let rect = r.box.rect
            let overlaps = groups.indices.filter { i in
                let shared = groups[i].intersection(rect)
                return !shared.isNull && shared.width*shared.height > min(groups[i].width*groups[i].height,rect.width*rect.height)*0.3
            }
            var merged = rect
            for i in overlaps.reversed() { merged = merged.union(groups.remove(at:i)) }
            groups.append(merged)
        }
        let attention = regions.filter { $0.role == "attention" }.map { $0.box.rect }
        let hull = attention.reduce(CGRect.null) { $0.union($1) }
        let coverage = min(1, attention.reduce(0) { $0+$1.width*$1.height })
        let spread = hull.isNull ? 0 : min(1, hypot(hull.width,hull.height)/sqrt(2))
        let complexity = min(1, max(0, (contrast ?? 0)*1.2+Double(min(groups.count,8))/16+spread*0.15))
        return .init(regionCount: groups.count, attentionCoverage: coverage, attentionSpread: spread,
            contrast: contrast, complexity: complexity)
    }

    static func selected(media: MontageEvidence.Media, selection: MontageDirection.Selection,
                         occurrence: Int, trim: MontagePlan.Trim?) throws -> Selected? {
        guard let data = media.cinematicData else { return nil } // old snapshots remain readable
        let id = selection.eventID == nil ? media.implicitEventID : selection.eventID.flatMap { media.eventBindings[$0] }
        guard data.schemaVersion == version, data.revision == revision, data.sourceID == media.canonicalID,
              let window = data.windows.first(where: { $0.eventID == (media.kind == "VIDEO" ? id : nil) }),
              media.kind != "VIDEO" || id != nil && (trim == nil || trim?.eventID == id) else {
            throw MontageEngineError.invalid("CINEMATIC evidence Event/source mismatch: \(media.alias)")
        }
        let local = window.samples.filter { sample in
            guard let trim else { return true }
            return sample.context.pts.map { $0 >= trim.sourceStart && $0 < trim.sourceEnd } == true
        }
        var candidates = data.candidates.filter { $0.eventID == window.eventID && $0.forTrimStart == trim?.sourceStart && $0.forTrimEnd == trim?.sourceEnd }
        if candidates.isEmpty, let anchor = data.candidates.first(where: { $0.eventID == window.eventID && $0.sourceStart == trim?.sourceStart && $0.sourceEnd == trim?.sourceEnd }) {
            candidates = data.candidates.filter { $0.eventID == anchor.eventID && $0.forTrimStart == anchor.forTrimStart && $0.forTrimEnd == anchor.forTrimEnd }
        }
        candidates = candidates.map { c in
            .init(eventID:c.eventID,forTrimStart:c.forTrimStart,forTrimEnd:c.forTrimEnd,sourceStart:c.sourceStart,sourceEnd:c.sourceEnd,
                selected:c.sourceStart == trim?.sourceStart && c.sourceEnd == trim?.sourceEnd,entry:c.entry,exit:c.exit)
        }
        return .init(schemaVersion: version, occurrence: occurrence, sourceID: data.sourceID, sourceDigest: data.sourceDigest,
            eventID: window.eventID, window: window, trimStart: trim?.sourceStart, trimEnd: trim?.sourceEnd,
            trimSamples: local, photoQuality: data.photoQuality, candidates: candidates)
    }
}
