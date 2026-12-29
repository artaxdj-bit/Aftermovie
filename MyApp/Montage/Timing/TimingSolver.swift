import Foundation

/// Timing report types of MontagePlan scenes and the bounded allocator FilmArcTiming shares. Source selections and native Trim remain authoritative.
nonisolated enum TimingSolver {
    struct Diagnostic: Codable, Equatable {
        let code: String
        let detail: String
        var position: Int? = nil // one-based occurrence, never Media ID
        var blocking: Bool = false
    }
    struct Evidence: Codable, Equatable {
        let origin: String // inspector, director, context, technicalProfile
        let detail: String
        let factor: Double
    }
    struct Media: Equatable {
        let type: String
        var sourceDuration: Double? = nil
        var content: [String] = []
        var shotScale: String? = nil
        /// Derived from accepted Inspector object count and measured image contrast.
        var complexity: Double? = nil // 0...1; absent means unknown, not zero
        var evidenceOrigin: String = "inspector"
    }
    struct Trim: Codable, Equatable { let raw: String; let start: Double?; let end: Double? }
    struct Speed: Codable, Equatable {
        let basis: String
        let curve: String
        struct Knot: Codable, Equatable { let fraction: Double; let rate: Double }
        let knots: [Knot]
        let provenance: String
        static let realTime = Self(basis:"sourceFraction",curve:"linear",knots:[.init(fraction:0,rate:1),.init(fraction:1,rate:1)],provenance:"technicalProfile: normal playback")
    }
    struct Boundary: Codable, Equatable {
        let afterPosition: Int
        let seconds: Double
        let provenance: String
    }
    struct Shot: Codable, Equatable {
        let position: Int
        let parserNumber: Int
        let mediaID: String
        let mediaType: String
        let trim: Trim?
        let actIndex: Int?
        let sceneIndex: Int?
        let actTargetSeconds: Double?
        let weight: Double
        let reasons: [Evidence]
        let rhythmProfile: String
        let speed: Speed?
        let naturalDuration: Double?
        var duration: Double?
        var start: Double?
        var end: Double?
        var diagnostics: [Diagnostic] = []
    }
    struct ActBudget: Codable, Equatable {
        let actIndex: Int
        let targetSeconds: Double?
        let actualSeconds: Double?
        let deviation: Double?
    }
    struct Result: Codable, Equatable {
        let shots: [Shot]
        let boundaries: [Boundary]
        let acts: [ActBudget]
        let targetSeconds: Double?
        let totalSeconds: Double?
        let overlapSeconds: Double
        let deviation: Double?
        let diagnostics: [Diagnostic]
        var transitionClock: String? = nil // absent in historical offline reports
        var feasible: Bool { !diagnostics.contains(where: \.blocking) && totalSeconds != nil }
    }
    /// Bounded proportional allocation. Saturated photos stop consuming budget; remaining
    /// time is redistributed by weights. No alternation, random jitter or duration grid.
    static func allocate(_ indices: [Int], budget: Double, weights: [Double], lower: [Double], upper: [Double], durations: inout [Double]) {
        guard !indices.isEmpty else { return }
        let target=min(indices.reduce(0){$0+upper[$1]},max(indices.reduce(0){$0+lower[$1]},budget))
        var lo=0.0, hi=indices.map { upper[$0]/weights[$0] }.max() ?? 1
        for _ in 0..<100 {
            let mid=(lo+hi)/2
            let sum=indices.reduce(0) { $0+min(upper[$1],max(lower[$1],weights[$1]*mid)) }
            if sum < target { lo=mid } else { hi=mid }
        }
        for i in indices { durations[i]=min(upper[i],max(lower[i],weights[i]*(lo+hi)/2)) }
    }
}
