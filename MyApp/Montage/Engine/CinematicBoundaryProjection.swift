import Foundation

nonisolated extension CinematicMontageEvidence {
    static func boundary(_ pair: MontageBoundaryEvidence, outgoing: MontagePlan.Shot, incoming: MontagePlan.Shot,
                         evidence: MontageEvidence) -> Boundary {
        let a = pair.outgoing.last, b = pair.incoming.first
        let assessment = MontageCompatibilityPolicy.assess(pair)
        let hasRegions = a?.regions.contains { $0.kind != "attention" } == true && b?.regions.contains { $0.kind != "attention" } == true
        let composition: Measurement<Double> = hasRegions
            ? .measured(assessment.alignment,"One-to-one same-kind output ROI position/area; no identity claim")
            : .unknown("No corresponding non-attention ROI on both boundaries")
        let motion: Measurement<Double>
        if let p = pair.outgoingMotion, let q = pair.incomingMotion,
           [p.confidence,q.confidence,p.residual,q.residual].allSatisfy(\.isFinite) {
            let residualGate = max(0,1-max(p.residual,q.residual)/0.12)
            motion = .measured(min(p.confidence,q.confidence)*residualGate,
                "Minimum registration confidence attenuated by residual/0.12; separate from direction agreement")
        } else { motion = .unknown("At least one boundary has no measured registration") }
        func conflict(_ x: Double?, _ y: Double?, threshold: Double, provenance: String) -> Measurement<Bool> {
            guard let x, let y, x.isFinite, y.isFinite else { return .unknown("Missing horizon measurement on at least one side; "+provenance) }
            return .measured(abs(x-y) > threshold,provenance)
        }
        return .init(schemaVersion:version,dependency:pair.dependency,outgoingSourceID:outgoing.canonicalID,
            incomingSourceID:incoming.canonicalID,
            outgoingSourceDigest:evidence.media.first { $0.canonicalID == outgoing.canonicalID }?.cinematicData?.sourceDigest,
            incomingSourceDigest:evidence.media.first { $0.canonicalID == incoming.canonicalID }?.cinematicData?.sourceDigest,
            outgoingPTS:a?.sourcePTS,incomingPTS:b?.sourcePTS,coordinateSpace:"output-normalized-bottom-left; horizon tilt radians",
            compositionAlignment:composition,motionReliability:motion,
            horizonTiltConflict:conflict(a?.horizonAngle,b?.horizonAngle,threshold:0.12,provenance:"Vision horizon tilt, radians"))
    }

    static func attachBoundaries(_ input: MontageEvidence, plan: MontagePlan) -> MontageEvidence {
        var result = input
        result.boundaries = input.boundaries?.map { pair in
            guard let a = plan.shots.first(where: { $0.occurrence == pair.fromOccurrence }),
                  let b = plan.shots.first(where: { $0.occurrence == pair.toOccurrence }) else { return pair }
            var enriched = pair
            enriched.cinematicData = boundary(pair,outgoing:a,incoming:b,evidence:input)
            return enriched
        }
        return result
    }
}
