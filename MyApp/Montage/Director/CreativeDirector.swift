import CryptoKit
import Foundation

/// How far a Generate has come, for whoever shows it.
nonisolated enum DirectorStep: Sendable {
    /// A Gemma call starts.
    case call(String)
    /// The template of the film is known.
    case template(String)
    /// Gemma has chosen; the engine builds the plan of these media, in the order of the film.
    case materials([UUID])
}

/// Gemma owns creative direction; Swift owns timing, trims and execution.
nonisolated enum CreativeDirector {
    struct Configuration: Sendable {
        var maxOutputTokens = 8192
        var deadlineSeconds = 1800
    }
    /// Concept, direction and one request for more materials; there is never another call.
    static let maximumCalls = 3
    /// Longest answer to the request for more materials: a line of ids per scene.
    static let additionOutputTokens = 384
    typealias Generate = @Sendable (DirectorModelCall) async throws -> DirectorModelOutput
    typealias CountTokens = @Sendable ([DirectorMessage]) async throws -> Int
    typealias CountIndexTokens = @Sendable (String) async throws -> Int
    typealias Progress = @Sendable (DirectorStep) async -> Void
    typealias RecordTrace = @Sendable (DirectorRunTrace) async -> Void
    typealias CheckExecution = @Sendable (TimelinePlan) async throws -> [GenerationIssue]

    static func run(brief:String, library:DirectorLibrarySnapshot, input:MontageGenerationInput,
                    hard:DirectorHardConstraints, music:DirectorMusicContext, template chosen:MontageTemplate? = nil, look:LookControls = .init(),
                    configuration:Configuration = .init(), generate:Generate, countTokens:CountTokens,
                    countIndexTokens:CountIndexTokens, checkExecution:CheckExecution,
                    progress:Progress = { _ in }, recordTrace:RecordTrace = { _ in }) async throws -> DirectorRunResult {
        try GemmaDirectorRuntime.validatePrompt(brief)
        var trace = DirectorRunTrace()
        trace.wireFormat = "montage-engine-2.2.0"
        trace.contextMode = "creativeDirectionSharedKV"
        var history: [DirectorMessage] = []
        let started = ProcessInfo.processInfo.systemUptime
        var workflowPhase = "Global Media Index"
        func call(_ phase: String, input: String, indexText: String = "", reset: Bool = false, outputTokens: Int? = nil) async throws -> String {
            workflowPhase = phase
            guard trace.calls.count < maximumCalls else { throw DirectorFailure.format("Gemma call limit (\(maximumCalls)) reached") }
            let maxOutputTokens = outputTokens ?? configuration.maxOutputTokens
            try Task.checkCancellation()
            guard ProcessInfo.processInfo.systemUptime - started < Double(configuration.deadlineSeconds) else { throw DirectorFailure.timeout(phase) }
            if reset {
                history = []
                trace.events = (trace.events ?? []) + [.init(kind: "session_reset", phase: phase, output: "Message history cleared; runtime KV/checkpoint reset requested before inference")]
            }
            let messages = history + [DirectorMessage(role: "user", content: input)]
            let counting = ProcessInfo.processInfo.systemUptime
            let hash = SHA256.hash(data: Data(messages.map { $0.role + ":" + $0.content }.joined(separator: "\n").utf8)).map { String(format: "%02x", $0) }.joined()
            var count = 0
            let indexCount: Int
            do {
                count = try await countTokens(messages)
                indexCount = try await countIndexTokens(indexText)
                guard count + maxOutputTokens <= DirectorLibrarySnapshot.contextTokenBudget else { throw DirectorFailure.context(phase, count) }
            } catch {
                trace.calls.append(.init(phase: phase, inputTokens: count, outputTokens: 0,
                    seconds: 0, activeBytes: 0, peakBytes: 0, inputSHA256: hash,
                    engineTokenCountSeconds: ProcessInfo.processInfo.systemUptime - counting,
                    messages: messages, telemetryState: "failed", failureReason: error.localizedDescription))
                await recordTrace(trace)
                throw error
            }
            let countingSeconds = ProcessInfo.processInfo.systemUptime - counting
            trace.tokenCountRequests = (trace.tokenCountRequests ?? 0) + 2
            trace.tokenCountingSeconds = (trace.tokenCountingSeconds ?? 0) + countingSeconds
            await progress(.call(phase))
            trace.calls.append(.init(phase: phase, inputTokens: count, outputTokens: 0, seconds: 0, activeBytes: 0, peakBytes: 0, inputSHA256: hash, engineTokenCountSeconds: countingSeconds, messages: messages, telemetryState: "running"))
            let indexSize = DirectorRunTrace.InputSize(bytes: indexText.utf8.count, tokens: indexCount)
            trace.calls[trace.calls.count - 1].inputSections = ["index": indexSize]
            if phase == "Creative direction" { trace.indexBlocks = [indexSize] }
            await recordTrace(trace)
            if phase == "Creative direction" { GenerateWorkflow.current?.index(indexText) }
            let callStarted = ProcessInfo.processInfo.systemUptime
            do {
                let output = try await GenerateWorkflow.asyncStage("Gemma: " + phase) { try await generate(.init(phase: phase, messages: messages, maxOutputTokens: maxOutputTokens, resetSession: reset)) }
                let i = trace.calls.count - 1
                trace.calls[i].outputTokens = output.outputTokens; trace.calls[i].seconds = output.seconds
                trace.calls[i].activeBytes = output.activeBytes; trace.calls[i].peakBytes = output.peakBytes
                trace.calls[i].response = output.text; trace.calls[i].performance = output.performance
                trace.calls[i].telemetryState = "complete"
                trace.calls[i].outputSHA256 = SHA256.hash(data: Data(output.text.utf8)).map { String(format: "%02x", $0) }.joined()
                let p = output.performance
                GeneratePerformance.duration("Gemma call: " + phase, output.seconds, detail: "input \(count) tokens (prefilled \(p?.prefilledTokens ?? -1), KV reused \(p?.reusedKVTokens ?? -1)), output \(output.outputTokens) tokens; prefill \(p?.mlxPrefillSeconds ?? -1) s, decode \(p?.decodeSeconds ?? -1) s")
                await recordTrace(trace)
                try Task.checkCancellation()
                let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.hasPrefix("BLOCK ") { throw DirectorFailure.blocked(String(text.dropFirst(6))) }
                history = messages + [.init(role: "assistant", content: output.text)]
                return output.text
            } catch {
                let i = trace.calls.count - 1
                let partial = (error as? DirectorInferenceFailure)?.partial
                trace.calls[i].telemetryState = trace.calls[i].telemetryState == "complete" ? "rejected" : "failed"
                trace.calls[i].seconds = ProcessInfo.processInfo.systemUptime - callStarted
                trace.calls[i].failureReason = String(describing: error)
                if let partial {
                    trace.calls[i].response = partial.text; trace.calls[i].performance = partial.performance
                    trace.calls[i].outputTokens = partial.outputTokens; trace.calls[i].activeBytes = partial.activeBytes; trace.calls[i].peakBytes = partial.peakBytes
                }
                await recordTrace(trace)
                throw (error as? DirectorInferenceFailure)?.cause ?? error
            }
        }

        do {
            // Materials of the snapshot: each PHOTO, each VIDEO Event, a VIDEO without Events one.
            let materials = input.evidence.media.reduce(0) { count, media in
                count + (media.kind == "VIDEO" ? max(1, media.eventBindings.count) : media.kind == "PHOTO" ? 1 : 0)
            }
            // Nothing to film: Gemma is not asked.
            let loosest = chosen ?? MontageTemplate.all.min { $0.lengths.videoWindow < $1.lengths.videoWindow } ?? .cinema
            guard input.evidence.media.contains(where: { $0.kind == "PHOTO" }) || !FilmArcTiming.units(input.evidence.media, rules: loosest).isEmpty else { throw DirectorFailure.noMaterial }
            // Music library: Gemma sees only tracks of at least T₀ usable seconds, the longest film the snapshot allows
            // without DURATION (every PHOTO and VIDEO Event, TEMPO SLOW, at most 90 s); no track that long → all tracks.
            // tN → track goes to the workflow.
            var listed: [DirectorMusicContext.ListedTrack] = []
            if case .library(let tracks) = music {
                let minimum = FilmArcTiming.arcFilmSeconds(materials: materials, tempo: "SLOW")
                listed = DirectorMusicContext.listed(tracks, minimumSeconds: minimum)
                let stage = listed.contains(where: { $0.track.usableSeconds >= minimum }) ? "Music library: tracks for Gemma"
                    : "Music library: no track ≥ T₀, all tracks for Gemma"
                if let id = GenerateWorkflow.current?.begin(stage) {
                    GenerateWorkflow.current?.end(id, detail: "T₀ = \(String(format: "%.1f", minimum)) s (\(materials) materials, SLOW); " +
                        "listed \(listed.count) of \(tracks.count)" +
                        listed.map { "\n\($0.id) = \($0.track.relativePath) (\($0.track.key))" }.joined())
                }
            }
            let trackIDs = listed.isEmpty ? nil : Set(listed.map(\.id))
            // Call 1 (concept): how the film runs — TEMPLATE, TEMPO, TRACK, DURATION. A template chosen by the user wins.
            let concept = try await call("Concept", input:CreativeDirectorPrompts.conceptPrompt(brief, tracks: listed, template: chosen),reset:true)
            workflowPhase = "Parse Gemma concept"
            let film = try GenerateWorkflow.sync("Parse Gemma concept") {
                let report = try MontageDirectionParser.parseFilm(concept, trackIDs: trackIDs)
                if !report.notes.isEmpty, let id = GenerateWorkflow.current?.begin("Gemma concept: skipped lines") {
                    GenerateWorkflow.current?.end(id, detail: report.notes.joined(separator: "\n"))
                }
                // A length named in the request is read by Swift; Gemma's DURATION stands only for a request without one.
                var film = report.film
                if let named = RequestedLength.seconds(in: brief) {
                    if let id = GenerateWorkflow.current?.begin("Length named in the request (Swift)") {
                        GenerateWorkflow.current?.end(id, detail: "\(named) s; Gemma: \(film.targetSeconds.map { "\($0) s" } ?? "NONE")")
                    }
                    film.targetSeconds = named
                }
                return film
            }
            let template = chosen ?? MontageTemplate.named(film.template) ?? .cinema
            await progress(.template(template.id))
            if let id = GenerateWorkflow.current?.begin("Template: \(template.id) (\(chosen != nil ? "user" : film.template != nil ? "Gemma" : "default"))") { GenerateWorkflow.current?.end(id) }
            // Music of the plan: the user's own track; for the library TRACK of the concept, NONE → no music, none
            // readable → the class of TEMPO (fallback). FilmArcTiming cuts T to the track and snaps the joints.
            var planMusic: MontageDirection.Music?
            // The end of the music: as the request says, else on a strong beat for a fast film and in a fade for a calm one.
            let wished = MusicEnding.wished(brief), ending = wished ?? (template.ending.onHit || film.tempo == "FAST" ? .hit : .fade)
            switch music {
            case .user(let analysis):
                planMusic = analysis.map { .attached(track: "user", analysis: $0, ending: ending, asked: wished != nil) }
            case .library(let tracks) where !listed.isEmpty:
                let chosen: DirectorMusicContext.ListedTrack?
                let stage: String
                if film.track == "NONE" {
                    chosen = nil; stage = "Track: NONE (Gemma), film without music"
                } else if let named = listed.first(where: { $0.id == film.track }) {
                    chosen = named; stage = "Track: \(named.id) (Gemma)"
                } else {
                    chosen = DirectorMusicContext.fallback(tempo: film.tempo, listed: listed, library: tracks)
                    stage = "Track fallback: \(chosen?.id ?? "none") by TEMPO \(film.tempo ?? FilmArcTiming.defaultTempo)"
                }
                if let id = GenerateWorkflow.current?.begin(stage) {
                    GenerateWorkflow.current?.end(id, detail: chosen.map { "\($0.track.relativePath) (\($0.track.key))" })
                }
                if let chosen {
                    let analysis = try GenerateWorkflow.sync("Music analysis of \(chosen.id)") {
                        guard let analysis = try MusicLibrary.analysis(at: chosen.track.analysis),
                              analysis.sourceRevision.fingerprint == chosen.track.key else {
                            throw DirectorFailure.format("Music analysis of \(chosen.id) is stale; update the music library")
                        }
                        return analysis
                    }
                    planMusic = .attached(track: chosen.id, analysis: analysis, ending: ending, asked: wished != nil)
                }
            default:
                break
            }
            // N by the rules the engine cuts with: exactly N with DURATION, else at most N. A VIDEO too short for the film is no material.
            let units = FilmArcTiming.units(input.evidence.media, rules: template)
            guard !units.isEmpty else { throw DirectorFailure.noMaterial }
            let count = FilmArcTiming.materialCount(duration: film.targetSeconds, tempo: film.tempo, music: planMusic, available: units.count, rules: template)
            let countDetail = "\(count.exact ? "exactly" : "at most") \(count.count) of \(units.count) materials; T = \(String(format: "%.2f", count.seconds)) s; \(count.note)"
                + input.evidence.media.filter { media in media.kind == "VIDEO" && !units.contains { $0 == media.alias || $0.hasPrefix(media.alias + ":") } }.map { media in
                    "\n\(media.alias) (\(library.representation.media.first { $0.card.id == media.canonicalID }?.card.fileName ?? "")) is no material: "
                        + (media.eventBindings.isEmpty ? "no Event found in it" : "no segment of \(template.lengths.videoWindow) s in its Events")
                }.joined()
            if let id = GenerateWorkflow.current?.begin("Material count (Swift)") { GenerateWorkflow.current?.end(id, detail: countDetail) }
            trace.events = (trace.events ?? []) + [.init(kind: "material_count", phase: "Material count (Swift)", output: countDetail)]
            // Call 2 (direction): what — chapters, order, materials, HERO, DROP.
            let response = try await call("Creative direction",input:CreativeDirectorPrompts.directionPrompt(count: count.count, exact: count.exact, index: input.text, directing: template.directing),indexText:input.text)
            workflowPhase = "Parse Gemma response"
            var measured = GeneratePerformance.start()
            let sourceTypes = Dictionary(uniqueKeysWithValues:input.evidence.media.map { ($0.alias,$0.kind) })
            let report = try GenerateWorkflow.sync("Parse Gemma response") { try MontageDirectionParser.parse(response,sourceTypes:sourceTypes,trackIDs:trackIDs,film:film) }
            var direction = report.direction
            direction.music = planMusic
            direction.template = template.reference
            direction.originalText = concept + "\n\n" + response
            // A film more than a fifth shorter than ordered: one request for the missing materials out of the files not used
            // yet. Whatever comes back is used; what does not come is not there.
            let lack = try await MontageGenerationInput.lacking(direction, asked: count.count, evidence: input.evidence, library: library)
            if lack.count > 0 {
                let used = Set(direction.scenes.flatMap(\.selections).map(\.mediaID) + (direction.dropped ?? []).map { String($0.prefix { $0 != ":" }) })
                let remaining = units.filter { !used.contains(String($0.prefix { $0 != ":" })) }
                let missing = min(lack.count, remaining.count)
                if missing > 0 {
                    var answer = "", outcome = ""
                    do {
                        answer = try await call("More materials", input: CreativeDirectorPrompts.additionPrompt(count: missing, remaining: remaining), outputTokens: additionOutputTokens)
                    } catch is CancellationError { throw CancellationError() } catch {
                        // The film is there without it: a cut answer gives what it has.
                        answer = trace.calls.last?.response ?? ""
                        outcome = "; \(error.localizedDescription)"
                    }
                    workflowPhase = "Parse Gemma response"
                    let added = MontageDirectionParser.add(answer, to: &direction, remaining: remaining, count: missing, sourceTypes: sourceTypes)
                    direction.originalText = concept + "\n\n" + response + "\n\n" + answer
                    let detail = "film \(String(format: "%.1f", lack.seconds)) s of \(String(format: "%.1f", film.targetSeconds ?? 0)) s; asked \(missing) of \(remaining.count), added \(added.count): \(added.joined(separator: ", "))\(outcome)"
                    if let id = GenerateWorkflow.current?.begin("More materials (Swift)") { GenerateWorkflow.current?.end(id, detail: detail) }
                    trace.events = (trace.events ?? []) + [.init(kind: "more_materials", phase: "More materials", output: detail)]
                }
            }
            let parsedEncoder = JSONEncoder(); parsedEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let parsed = try? parsedEncoder.encode(direction) {
                let id = GenerateWorkflow.current?.begin("Parsed Gemma direction")
                if let id { GenerateWorkflow.current?.end(id, detail: String(decoding: parsed, as: UTF8.self)) }
            }
            GeneratePerformance.end("Parse director plan",measured)
            let sources = Dictionary(uniqueKeysWithValues: input.evidence.media.map { ($0.alias, $0.canonicalID) })
            await progress(.materials(direction.scenes.flatMap(\.selections).compactMap { sources[$0.mediaID] }))
            workflowPhase = "Swift Montage Engine"
            let montage = try await MontageGenerationInput.plan(direction:direction,evidence:input.evidence,library:library)
            measured = GeneratePerformance.start()
            // Music plays when the plan has its track (own track, library TRACK or fallback). The user's own track always
            // plays, whatever the request says; without its analysis it plays as stored.
            let musicEnabled: Bool = if case .user = music { true } else { montage.direction.music != nil }
            workflowPhase = "MontagePlan → TimelinePlan / Validator"
            var timeline = try GenerateWorkflow.sync("MontagePlan → TimelinePlan / Validator") { try MontageTimelineCompiler.compile(montage,brief:brief,musicEnabled:musicEnabled,look:look) }
            let constraintStage = GenerateWorkflow.current?.begin("Manual constraints validation")
            let used = Set(timeline.items.map { MediaInspectorAnalysis.mediaID($0.source.mediaID) })
            guard used.isDisjoint(with:hard.excludedMediaIDs), Set(hard.pinnedMediaIDs).isSubset(of:used),
                  hard.lockedRanges.allSatisfy({ lock in
                      timeline.items.indices.contains(lock.itemIndex) && timeline.items[lock.itemIndex].source.mediaID == lock.sourceID &&
                      timeline.items[lock.itemIndex].timelineRange == lock.timelineRange && timeline.items[lock.itemIndex].sourceRange == lock.sourceRange
                  }) else { throw DirectorFailure.format("Creative direction conflicts with manual source constraints") }
            let lockedItems = timeline.items.enumerated().map { index, item in
                guard let lock = hard.lockedRanges.first(where: { $0.itemIndex == index }) else { return item }
                var locked = TimelineItem(source:item.source,timelineRange:item.timelineRange,sourceRange:item.sourceRange,
                    transition:item.transition,id:lock.itemID)
                locked.montageShot = item.montageShot
                return locked
            }
            var intent = timeline.request.intent
            intent.constraints = .init(pinnedSourceIDs:hard.pinnedMediaIDs.compactMap { library.addresses[$0]?.mediaID },excludedSourceIDs:hard.excludedMediaIDs.compactMap { library.addresses[$0]?.mediaID },lockedRanges:hard.lockedRanges)
            timeline = .init(schemaVersion:timeline.schemaVersion,request:.init(schemaVersion:timeline.request.schemaVersion,intent:intent,timebase:timeline.request.timebase),durationFrames:timeline.durationFrames,items:lockedItems)
            if let constraintStage { GenerateWorkflow.current?.end(constraintStage) }
            GeneratePerformance.end("TimelinePlan",measured)
            measured = GeneratePerformance.start()
            workflowPhase = "Renderer preflight / Validator"
            try await GenerateWorkflow.asyncStage("Renderer preflight / Validator") {
                let issues = try await checkExecution(timeline)
                guard issues.isEmpty else { throw DirectorFailure.invalid(issues) }
            }
            GeneratePerformance.end("Renderer preflight",measured)
            trace.reviewedIDs = library.addresses.keys.sorted()
            trace.selectedIDs = timeline.items.map { MediaInspectorAnalysis.mediaID($0.source.mediaID) }
            trace.events = (trace.events ?? []) + [.init(kind:"timeline_ready",phase:"MontagePlan → TimelinePlan",output:"Montage Engine \(MontageEngine.version); \(timeline.items.count) occurrences; render preflight PASS")]
            await recordTrace(trace)
            return .init(timeline:timeline,trace:trace)
        } catch {
            trace.events = (trace.events ?? []) + [.init(kind:"stopped",phase:workflowPhase,output:error.localizedDescription)]
            await recordTrace(trace)
            throw error
        }
    }
}
