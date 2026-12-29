import AVFoundation
import CoreMedia
import Foundation
import MusicUnderstanding

/// Analysis of one complete local track with Apple MusicUnderstanding: rhythm, loudness, instrument activity and
/// structure, projected to `MusicAnalysis` schema 2 with sound start, rhythm reliability. A track's character
/// is its library folder (`MusicCharacter`), not a measurement.
/// One session per track; callers analyse tracks one after another.
nonisolated enum MusicTrackAnalyzer {
    static let analysisTypes: Set<AnalysisType> = [.rhythm, .loudness, .instrumentActivity, .structure]
    /// Output loudness target, LUFS. Gain only lowers: quieter tracks keep their level.
    static let targetLoudness = -16.0

    enum Failure: Error, CustomStringConvertible {
        case missingResult(String)
        case silent
        var description: String {
            switch self {
            case .missingResult(let name): "MusicUnderstanding returned no \(name) result"
            case .silent: "Track has no measurable sound"
            }
        }
    }

    @concurrent static func analyze(_ url: URL) async throws -> MusicAnalysis {
        let clock = ContinuousClock()
        let started = clock.now
        let revision = try ProjectStorage.musicRevision(for: url)
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration = try await asset.load(.duration).seconds
        let session = try await MusicUnderstandingSession(asset: asset)
        let result = try await withTaskCancellationHandler {
            try await session.analyze(for: analysisTypes)
        } onCancel: {
            Task { await session.cancel() }
        }
        var analysis = try project(result, duration: duration, revision: revision,
                                   analysisSeconds: (clock.now - started) / .seconds(1))
        let power = try await power(asset)
        (analysis.soundEnd, analysis.hits) = ending(power, analysis)
        return analysis
    }

    // MARK: Endings

    /// Mean power of the track in steps of 10 ms.
    static let powerStep = 0.01
    static func power(_ asset: AVURLAsset) async throws -> [Double] {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Failure.silent }
        let reader = try AVAssetReader(asset: asset), rate = 16_000
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false]) // AIFF is big-endian
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.silent }
        let step = Int(Double(rate) * powerStep)
        var result: [Double] = [], sum = 0.0, count = 0
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            var samples = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: samples.count * 4, destination: &samples)
            for sample in samples {
                sum += Double(sample * sample); count += 1
                if count == step { result.append(sum / Double(step)); sum = 0; count = 0 }
            }
        }
        guard reader.status == .completed else { throw reader.error ?? Failure.silent }
        return result
    }

    /// Where the sound of the track ends, and the phrase boundaries with a strong beat: its attack stands at least 3 dB above
    /// the track's mean and 2.5 dB above the tenth of a second before it. The value is its strength: the attack, half
    /// of the rise, half of the fall of the bar after it.
    static func ending(_ power: [Double], _ analysis: MusicAnalysis) -> (soundEnd: TimeInterval, hits: [MusicAnalysis.Point]) {
        func level(_ from: Double, _ to: Double) -> Double {
            let a = min(power.count, max(0, Int((from / powerStep).rounded()))), b = min(power.count, max(a, Int((to / powerStep).rounded())))
            return a < b ? 10 * log10(max(1e-10, power[a..<b].reduce(0, +) / Double(b - a))) : -100
        }
        let mean = level(analysis.soundStart, analysis.duration)
        let end = power.lastIndex { 10 * log10(max(1e-10, $0)) > mean - 30 }.map { Double($0 + 1) * powerStep } ?? analysis.duration
        let spans = zip(analysis.bars, analysis.bars.dropFirst()).map { $1 - $0 }.sorted()
        guard !spans.isEmpty else { return (end, []) }
        let bar = spans[spans.count / 2]
        var hits: [MusicAnalysis.Point] = []
        for time in Set(analysis.phrases.flatMap { [$0.start, $0.end] }).sorted() where time > analysis.soundStart && time + bar <= analysis.duration {
            if let last = hits.last, time - last.time < bar / 2 { continue }
            let attack = stride(from: -0.03, through: 0.06, by: powerStep).map { level(time + $0, time + $0 + 0.04) }.max()! - mean
            let rise = attack + mean - level(time - 0.14, time - 0.04)
            guard attack >= 3, rise >= 2.5 else { continue }
            let fall = level(time - bar, time - 0.04) - level(time + 0.4, time + bar)
            hits.append(.init(time: time, value: attack + min(12, rise) / 2 + min(10, max(0, fall)) / 2))
        }
        return (end, hits)
    }

    static func project(_ result: MusicUnderstandingSession.SessionResult, duration: TimeInterval,
                        revision: MusicAnalysis.SourceRevision, analysisSeconds: TimeInterval) throws -> MusicAnalysis {
        guard let rhythm = result.rhythm else { throw Failure.missingResult("rhythm") }
        guard let loudness = result.loudness else { throw Failure.missingResult("loudness") }
        guard let instruments = result.instrumentActivity else { throw Failure.missingResult("instrument activity") }
        guard let structure = result.structure else { throw Failure.missingResult("structure") }
        let integrated = Double(loudness.integrated.value)
        let peak = Double(loudness.peak.value)
        guard duration.isFinite, duration > 0, integrated.isFinite, peak.isFinite else { throw Failure.silent }

        let beats = increasing(rhythm.beats.map(\.seconds))
        let bars = increasing(rhythm.bars.map(\.seconds))
        let bpm = rhythm.beatsPerMinute.map(Double.init).flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        let threshold = max(-60, integrated - 25)
        guard let firstSound = loudness.momentary.first(where: { Double($0.value) >= threshold })?.time.seconds,
              firstSound.isFinite, firstSound < duration else { throw Failure.silent }
        var soundStart = max(0, firstSound)
        if let bpm, rhythmReliable(beats: beats, beatsPerMinute: bpm, start: soundStart, seconds: duration - soundStart),
           let nearest = beats.min(by: { abs($0 - firstSound) < abs($1 - firstSound) }),
           abs(nearest - firstSound) <= 30 / bpm {
            soundStart = max(0, nearest)
        }

        var shortTerm: [MusicAnalysis.Point] = []
        var nextTime = -Double.infinity
        for value in loudness.shortTerm {
            let time = value.time.seconds, level = Double(value.value)
            guard time.isFinite, level.isFinite, time >= nextTime else { continue }
            shortTerm.append(.init(time: time, value: level))
            nextTime = time + 0.5 - 1e-6
        }

        let drumCoverage = coverage(instruments, .drum, duration)
        var drumActivity: [MusicAnalysis.Point] = []
        nextTime = -Double.infinity
        for value in instruments.activity[.drum] ?? [] {
            let time = value.time.seconds, level = Double(value.value)
            guard time.isFinite, level.isFinite, time >= nextTime else { continue }
            drumActivity.append(.init(time: time, value: clamp(level)))
            nextTime = time + 0.1 - 1e-6
        }
        return MusicAnalysis(
            schemaVersion: MusicAnalysis.currentSchemaVersion, producer: MusicAnalysis.producerName,
            producerRevision: MusicAnalysis.currentProducerRevision,
            osBuild: ProcessInfo.processInfo.operatingSystemVersionString, sourceRevision: revision,
            duration: duration, beatsPerMinute: bpm, beats: beats, bars: bars,
            integratedLoudness: integrated, peakLevel: peak, shortTerm: shortTerm,
            soundStart: soundStart, drumCoverage: drumCoverage,
            sections: ranges(structure.sections), segments: ranges(structure.segments), phrases: ranges(structure.phrases),
            drumActivity: drumActivity,
            rhythmReliable: rhythmReliable(beats: beats, beatsPerMinute: bpm, start: soundStart,
                                           seconds: duration - soundStart),
            analysisSeconds: analysisSeconds, measuredAt: Date())
    }

    /// Reliable = BPM known and at least max(8, 0.8 × expected) beats inside [start, start + seconds].
    static func rhythmReliable(beats: [TimeInterval], beatsPerMinute: Double?, start: TimeInterval,
                               seconds: TimeInterval) -> Bool {
        guard let bpm = beatsPerMinute, seconds > 0 else { return false }
        let count = beats.lazy.filter { $0 >= start && $0 <= start + seconds }.count
        return Double(count) >= max(8, 0.8 * seconds * bpm / 60)
    }

    /// Linear render level (`RenderAdapter`: level = gain). Output loudness ≈ integrated + 20·log10(gain);
    /// gain = min(0 dB, target − integrated): loud tracks come down to the target, quieter ones keep their level.
    static func gain(integratedLoudness: Double) -> Double {
        min(1, pow(10, (targetLoudness - integratedLoudness) / 20))
    }

    private static func clamp(_ value: Double) -> Double { min(1, max(0, value)) }

    private static func increasing(_ times: [TimeInterval]) -> [TimeInterval] {
        var result: [TimeInterval] = []
        for time in times.filter(\.isFinite).sorted() where time > (result.last ?? -.infinity) { result.append(time) }
        return result
    }

    private static func ranges(_ values: [CMTimeRange]) -> [MusicAnalysis.Range] {
        values.map { MusicAnalysis.Range(start: $0.start.seconds, end: $0.end.seconds) }
            .filter { $0.start.isFinite && $0.end.isFinite && $0.end > $0.start }
            .sorted { $0.start < $1.start }
    }

    /// Share of [0, duration] covered by the union of the instrument's ranges.
    private static func coverage(_ result: InstrumentActivityResult, _ instrument: InstrumentActivityResult.Instrument,
                                 _ duration: TimeInterval) -> Double {
        let spans = (result.ranges[instrument] ?? [])
            .map { (max(0, $0.start.seconds), min(duration, $0.end.seconds)) }
            .filter { $0.0.isFinite && $0.1.isFinite && $0.1 > $0.0 }
            .sorted { $0.0 < $1.0 }
        var covered = 0.0, reach = 0.0
        for (start, end) in spans where end > reach {
            covered += end - max(start, reach)
            reach = end
        }
        return clamp(covered / duration)
    }
}
