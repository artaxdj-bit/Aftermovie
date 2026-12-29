import Foundation

nonisolated extension TimingSolver.Media {
    /// Read-only projection of the existing persisted Inspector. No new analysis,
    /// source decoding, artistic decisions or persistence format.
    init(card: MediaCard) {
        type = card.kind == .video ? "VIDEO":"PHOTO"
        sourceDuration = card.duration
        evidenceOrigin = "inspector"
        let inspector=card.inspector
        let accepted=(inspector?.facts ?? []).filter { $0.state == .accepted && $0.conflicts.isEmpty }
        shotScale=inspector?.value("shotScale")
        content=accepted.filter { ["place","setting","environment","subject","focus","activity","object","people","scene","sceneType","semanticFocus","peoplePresence"].contains($0.domain) }.map(\.value)
        let counts=accepted.filter{$0.domain == "objectCount" || $0.domain == "peopleCount"}.compactMap{Double($0.value)}
        let contrasts=(inspector?.appearances ?? []).map(\.metrics.contrast).filter(\.isFinite)
        if !contrasts.isEmpty || !counts.isEmpty {
            let texture=contrasts.isEmpty ? 0:contrasts.reduce(0,+)/Double(contrasts.count)
            complexity=min(1,max(0,texture*1.5+(counts.max() ?? 0)/12))
        } else { complexity=nil }
    }
}
