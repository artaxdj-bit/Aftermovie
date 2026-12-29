import Foundation

/// Exact seconds. A denominator of zero is invalid; validation rejects it.
nonisolated struct RationalTime: Codable, Equatable, Sendable {
    let numerator: Int64
    let denominator: Int64
}

/// Frame rate is numerator / denominator frames per second (e.g. 30000 / 1001).
nonisolated struct Timebase: Codable, Equatable, Sendable {
    let framesPerSecondNumerator: Int64
    let framesPerSecondDenominator: Int64

    func frames(exactly time: RationalTime) -> Int64? {
        guard framesPerSecondNumerator > 0, framesPerSecondDenominator > 0,
              time.denominator > 0, time.numerator >= 0 else { return nil }
        let (top, topOverflow) = time.numerator.multipliedReportingOverflow(by: framesPerSecondNumerator)
        let (bottom, bottomOverflow) = time.denominator.multipliedReportingOverflow(by: framesPerSecondDenominator)
        guard !topOverflow, !bottomOverflow, bottom > 0, top % bottom == 0 else { return nil }
        return top / bottom
    }
}

/// All ranges are half-open: start is included, end is excluded.
nonisolated struct FrameRange: Codable, Equatable, Sendable {
    let start: Int64
    let end: Int64
    var length: Int64? {
        let (value, overflow) = end.subtractingReportingOverflow(start)
        return overflow ? nil : value
    }
}

nonisolated struct SourceRange: Codable, Equatable, Sendable {
    let start: RationalTime
    let end: RationalTime
}

/// Resolve the UUID through ProjectStorage.MediaEntry at render time. Paths are not plan data.
nonisolated struct SourceReference: Codable, Equatable, Sendable {
    let mediaID: UUID
    let kind: MediaKind
}

/// Another PHOTO inside the shot: a panel next to the shot's own.
nonisolated struct MontageLayer: Codable, Equatable, Sendable {
    var operationIndex: Int
    var source: SourceReference
    var sourceRange: SourceRange?
}

nonisolated struct EditIntent: Codable, Equatable, Sendable {
    let prompt: String
    let targetDuration: RationalTime
    var montagePlan: MontagePlan? = nil
    var directorPlanText: String? = nil
    var musicEnabled: Bool? = nil
    var effectiveLook: LookControls? = nil
    var constraints: UserConstraint? = nil
}

/// Source seconds in [trimStart, trimEnd) map to timeline seconds at offset.
nonisolated struct MusicTimelineMapping: Codable, Sendable {
    let sourceStart: Double
    let sourceEnd: Double
    let timelineStart: Double
    let duration: Double

    init?(selection: MusicSelection, sourceDuration: Double, timelineDuration: Double) {
        guard sourceDuration.isFinite, timelineDuration.isFinite, sourceDuration >= 0,
              timelineDuration >= 0, selection.offset.isFinite, selection.offset >= 0,
              selection.trimStart.isFinite, selection.trimStart >= 0,
              selection.trimEnd.map({ $0.isFinite && $0 > selection.trimStart }) ?? true,
              selection.gain.isFinite, (0...1).contains(selection.gain) else { return nil }
        sourceStart = selection.trimStart
        sourceEnd = min(selection.trimEnd ?? sourceDuration, sourceDuration)
        timelineStart = selection.offset
        duration = min(sourceEnd - sourceStart, timelineDuration - timelineStart)
    }


}

/// Explicit user restrictions travel with each immutable plan revision.
nonisolated struct LockedRange: Codable, Equatable, Sendable {
    let itemID: UUID
    let itemIndex: Int
    let sourceID: UUID
    let timelineRange: FrameRange
    let sourceRange: SourceRange?
}

nonisolated struct UserConstraint: Codable, Equatable, Sendable {
    var pinnedSourceIDs: [UUID] = []
    var excludedSourceIDs: [UUID] = []
    var lockedRanges: [LockedRange] = []
}

nonisolated struct MontageRequest: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    let schemaVersion: Int
    let intent: EditIntent
    let timebase: Timebase
}

/// Incoming transitions occupy the current shot without changing scene duration.
nonisolated enum TransitionDecision: Codable, Equatable, Sendable {
    case cut
    case inShot(frames: Int64, effect: TransitionEffect)
}

/// The backend implements linear dissolve across still/video buffers.
nonisolated enum TransitionEffect: String, Codable, Equatable, Sendable {
    case dissolve, wipe, zoom, slide
}

nonisolated struct TimelineItem: Codable, Equatable, Sendable {
    let id: UUID
    let source: SourceReference
    let timelineRange: FrameRange
    /// Native rational source endpoints for VIDEO; nil for PHOTO.
    let sourceRange: SourceRange?
    /// Transition from the preceding item. The first item must use cut.
    let transition: TransitionDecision
    var montageShot: MontagePlan.Shot? = nil

    private enum CodingKeys: String, CodingKey {
        case id, source, timelineRange, sourceRange, transition, montageShot
    }

    init(source: SourceReference, timelineRange: FrameRange, sourceRange: SourceRange?,
         transition: TransitionDecision, id: UUID = UUID()) {
        self.id = id
        self.source = source
        self.timelineRange = timelineRange
        self.sourceRange = sourceRange
        self.transition = transition
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        source = try container.decode(SourceReference.self, forKey: .source)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? source.mediaID
        timelineRange = try container.decode(FrameRange.self, forKey: .timelineRange)
        sourceRange = try container.decodeIfPresent(SourceRange.self, forKey: .sourceRange)
        transition = try container.decode(TransitionDecision.self, forKey: .transition)
        montageShot = try container.decodeIfPresent(MontagePlan.Shot.self, forKey: .montageShot)
    }
}

nonisolated struct TimelinePlan: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 3
    static func supports(schemaVersion: Int) -> Bool { schemaVersion == 3 }
    let schemaVersion: Int
    let request: MontageRequest
    let durationFrames: Int64
    let items: [TimelineItem]
    func validate() -> ValidationResult {
        var errors: [ValidationResult.Issue] = []
        if schemaVersion == 3 && !MontageTimelineCompiler.matches(self) { errors.append(.directorPlanMismatch) }
        if let look = request.intent.effectiveLook,
           !look.isValid {
            errors.append(.invalidLook)
        }
        if !Self.supports(schemaVersion: schemaVersion) || request.schemaVersion != MontageRequest.currentSchemaVersion {
            errors.append(.unsupportedSchemaVersion)
        }
        guard let expected = request.timebase.frames(exactly: request.intent.targetDuration),
              expected > 0, expected == durationFrames else {
            errors.append(.invalidDuration)
            return .init(issues: errors)
        }
        if items.isEmpty { errors.append(.emptyPlan) }
        var previous: TimelineItem?
        for item in items {
            let range = item.timelineRange
            guard range.start >= 0, let length = range.length, length > 0 else {
                errors.append(.invalidTimelineRange)
                previous = item
                continue
            }
            if let sourceRange = item.sourceRange, schemaVersion == 3 {
                let start = Double(sourceRange.start.numerator)/Double(sourceRange.start.denominator)
                let end = Double(sourceRange.end.numerator)/Double(sourceRange.end.denominator)
                if sourceRange.start.denominator <= 0 || sourceRange.end.denominator <= 0 || !start.isFinite || !end.isFinite || start < 0 || end <= start || item.source.kind != .video { errors.append(.invalidSourceRange) }
            } else if item.source.kind == .video {
                errors.append(.invalidSourceRange)
            }
            if let previous {
                switch item.transition {
                case .inShot(let frames, _):
                    if range.start != previous.timelineRange.end || frames <= 0 || frames > length { errors.append(.invalidTransition) }
                case .cut:
                    if range.start != previous.timelineRange.end { errors.append(.invalidTransition) }
                }
            } else if range.start != 0 || item.transition != .cut {
                errors.append(.invalidTransition)
            }
            previous = item
        }
        if previous?.timelineRange.end != durationFrames { errors.append(.invalidDuration) }
        return .init(issues: errors)
    }
}

nonisolated struct ValidationResult: Codable, Equatable, Sendable {
    enum Issue: String, Codable, Equatable, Sendable {
        case unsupportedSchemaVersion
        case directorPlanMismatch
        case invalidDuration
        case emptyPlan
        case invalidTimelineRange
        case invalidSourceRange
        case invalidTransition
        case invalidLook
    }

    let issues: [Issue]
    var isValid: Bool { issues.isEmpty }
}

nonisolated extension TimelineItem {
    var executionLayers: [MontageLayer] {
        // Panels: the group's earlier PHOTO; the shot's own is the primary source.
        (montageShot?.panels ?? []).dropLast().enumerated().map { .init(operationIndex:$0.offset,source:.init(mediaID:$0.element.canonicalID,kind:.image),sourceRange:nil) }
    }
    var renderSources: [SourceReference] { [source]+executionLayers.map(\.source) }
}
nonisolated extension TimelinePlan {
    var renderSources: [SourceReference] { items.flatMap(\.renderSources) }
}
