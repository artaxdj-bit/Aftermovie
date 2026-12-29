import Foundation
import AVFoundation
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

nonisolated struct GemmaCachedPrefix {
        var layers: [KVCache] = []
        // Exact tokens evaluated into every layer, including a returned stop token.
        var tokens: [Int] = []

        mutating func align(to input: [Int]) -> Bool {
            guard !layers.isEmpty, layers.allSatisfy({ $0.offset == tokens.count }) else { return false }
            let common = zip(tokens, input).prefix { $0 == $1 }.count
            let remove = tokens.count - common
            if remove > 0 {
                // A filled rotating cache has already discarded the keys needed for rollback.
                guard layers.allSatisfy({ $0.isTrimmable }) else { return false }
                for layer in layers {
                    guard layer.trim(remove) == remove else { return false }
                }
                tokens = Array(tokens.prefix(common))
            }
            return layers.allSatisfy { $0.offset == common }
        }

        mutating func prepare(input: [Int], closed: [Int], context: ModelContext, checkpoint: inout Self) -> Int {
            let stableCount = min(zip(input, closed).prefix { $0 == $1 }.count, input.count - 1)
            let stable = Array(input.prefix(stableCount))
            if !align(to: stable) {
                self = checkpoint
                if !align(to: stable) { self = Self(layers: context.model.newCache(parameters: nil)) }
            }
            let reused = tokens.count
            withPreparedCache(layers, lengths: Optional<[Int]>.none) {
                for lower in stride(from: reused, to: stableCount, by: 256) {
                    // The caller throws; `align` then rejects this half-filled cache.
                    if Task.isCancelled { break }
                    let upper = min(lower + 256, stableCount)
                    _ = context.model(MLXArray(Array(input[lower..<upper]))[.newAxis], cache: layers)
                    asyncEval(layers)
                }
                eval(layers)
            }
            tokens = stable
            checkpoint = copy()
            return reused
        }
        mutating func finish(input: [Int], evaluatedOutput: [Int]) {
            tokens = input + evaluatedOutput
            if !layers.allSatisfy({ $0.offset == tokens.count }) { self = Self() }
        }

        func copy() -> Self { Self(layers: layers.map { $0.copy() }, tokens: tokens) }
    }


/// One bounded run-local entry. Equality includes roles and complete message bytes.
/// Sizing probes cannot retain an unbounded collection of large token arrays.
nonisolated struct DirectorTokenInputCache {
  private var messages: [DirectorMessage]? = nil
  private var tokens: [Int] = []
  private(set) var tokenizations = 0
  private(set) var hits = 0
  mutating func prepare(_ input: [DirectorMessage], tokenize: () throws -> [Int]) rethrows -> [Int] {
    if messages == input { hits += 1; return tokens }
    let prepared = try tokenize()
    messages = input; tokens = prepared; tokenizations += 1
    return prepared
  }
}

/// One actor owns Director inference, model admission and session lifetime.
actor GemmaDirectorRuntime {
  static let shared = GemmaDirectorRuntime()
  private var context: ModelContext?
  private var loadedDirectory: URL?
  private var busy = false
  private var tokenInputCache = DirectorTokenInputCache()
  private var cached = GemmaCachedPrefix(), checkpoint = GemmaCachedPrefix()
  private var lastModelLoadSeconds: Double = 0


  // ProjectAnalysisModel owns session leases. Multiple windows share one runtime;
  // only the last session ending releases it. No inference owns the warm lifetime.
  private var sessions: Set<UUID> = []
  private var releasePending = false
  private var drainWaiters: [CheckedContinuation<Void, Never>] = []

  func beginSession(_ id: UUID) async {
    while releasePending { await waitForDrain() }
    sessions.insert(id)
  }

  func endSession(_ id: UUID) async {
    guard sessions.remove(id) != nil, sessions.isEmpty else { return }
    await unload()
  }

  func unload() async {
    releasePending = true
    if busy { await waitForDrain() }
    else { releaseRuntime() }
  }

  private func waitForDrain() async {
    await withCheckedContinuation { drainWaiters.append($0) }
  }

  private func releaseRuntime() {
    precondition(!busy)
    context = nil
    cached = GemmaCachedPrefix(); checkpoint = GemmaCachedPrefix()
    loadedDirectory = nil
    // MLX's allocator cache is process-wide. Release our ownership only;
    // clearing it would also affect other MLX consumers.
    releasePending = false
    let waiters = drainWaiters
    drainWaiters = []
    for waiter in waiters { waiter.resume() }
  }

  private func admit(session: UUID?) throws {
    try Task.checkCancellation()
    if let session, !sessions.contains(session) { throw CancellationError() }
    guard !busy, !releasePending else { throw DirectorRuntimeError.busy }
    busy = true
  }

  private func finishOperation() {
    busy = false
    if releasePending { releaseRuntime() }
  }

  private func ensureLoaded(modelDirectory: URL, session: UUID?) async throws {
    lastModelLoadSeconds = 0
    if context == nil || loadedDirectory != modelDirectory {
      context = nil
      loadedDirectory = nil
      Memory.cacheLimit = min(Memory.cacheLimit, 256 * 1024 * 1024)
      let loadStarted = ProcessInfo.processInfo.systemUptime
      let loaded = try await LLMModelFactory.shared.load(
        from: modelDirectory, using: LocalTokenizerLoader())
      try Task.checkCancellation()
      if let session, !sessions.contains(session) { throw CancellationError() }
      lastModelLoadSeconds = ProcessInfo.processInfo.systemUptime - loadStarted
      context = loaded
      // The unconstrained pipeline needs no decoded vocabulary or grammar trie.
      loadedDirectory = modelDirectory
    }
  }

  /// Shared admission and resident weights; run-local KV follows Engine session boundaries.
  func direct(brief: String, library: DirectorLibrarySnapshot, hard: DirectorHardConstraints,
              music: DirectorMusicContext, modelDirectory: URL, session: UUID?,
              configuration: CreativeDirector.Configuration = .init(), template: MontageTemplate? = nil, look: LookControls = .init(),
              progress: @escaping CreativeDirector.Progress = { _ in },
              recordTrace: @escaping CreativeDirector.RecordTrace = { _ in }) async throws -> DirectorRunResult {
    try admit(session: session)
    tokenInputCache = DirectorTokenInputCache()
    cached = GemmaCachedPrefix(); checkpoint = GemmaCachedPrefix()
    defer { cached = GemmaCachedPrefix(); checkpoint = GemmaCachedPrefix(); tokenInputCache = DirectorTokenInputCache(); finishOperation() }
    try GenerateWorkflow.sync("Gemma prompt validation") { try Self.validatePrompt(brief) }
    let access = modelDirectory.startAccessingSecurityScopedResource()
    defer { if access { modelDirectory.stopAccessingSecurityScopedResource() } }
    try library.validateCurrent(storage: ProjectStorage(opening: library.root, recoverDerivedState: false))
    let input = try await MontageGenerationInput.build(library:library)
    try await GenerateWorkflow.asyncStage("Gemma model load / resident model admission") {
      try await ensureLoaded(modelDirectory: modelDirectory, session: session)
    }
    let loadSeconds = lastModelLoadSeconds
    GeneratePerformance.duration("Gemma load",loadSeconds)
    // Match Engine/systemUptime: sleeping the Mac must not consume inference budget.
    let deadline = SuspendingClock.now.advanced(by: .seconds(configuration.deadlineSeconds))
    let record: CreativeDirector.RecordTrace = { trace in
      var measured = trace
      measured.modelLoadSeconds = loadSeconds
      measured.modelReused = loadSeconds == 0
      measured = await self.tokenizationTrace(measured)
      await recordTrace(measured)
    }
    let result = try await CreativeDirector.run(brief: brief, library: library, input: input, hard: hard, music: music, template: template, look: look,
        configuration: configuration,
        generate: { call in try await self.directorGenerate(call, deadline: deadline) },
        countTokens: { messages in try await self.directorTokenCount(messages) },
        countIndexTokens: { text in try await self.directorIndexTokenCount(text) },
        checkExecution: { timeline in try await self.executionIssues(timeline, library: library) },
        progress: progress, recordTrace: record)
    var measuredTrace = result.trace
    measuredTrace.modelLoadSeconds = loadSeconds
    measuredTrace.modelReused = loadSeconds == 0
    let measuredResult = DirectorRunResult(timeline: result.timeline, trace: tokenizationTrace(measuredTrace))
    try Task.checkCancellation()
    try library.validateCurrent(storage: ProjectStorage(opening: library.root, recoverDerivedState: false))
    return measuredResult
  }

  /// Reuses render preflight only; no analysis model, source ranking or output film is run here.
  func executionIssues(_ timeline: TimelinePlan, library: DirectorLibrarySnapshot) async throws -> [GenerationIssue] {
    var issues: [GenerationIssue] = []
    var leases: [UUID: SourceAccess.Lease] = [:]
    defer { withExtendedLifetime(leases) {} }
    do {
      let current = try ProjectStorage(opening: library.root, recoverDerivedState: false)
      for id in Set(timeline.renderSources.map(\.mediaID)) {
        try Task.checkCancellation()
        do {
          guard let entry = current.index.media.first(where: { $0.mediaId == id }) else { throw RenderError.sourceUnavailable(id) }
          var reference = entry.sourceAccess
          leases[id] = try SourceAccess.acquire(&reference, lastKnownPath: entry.sourcePath)
        } catch is CancellationError { throw CancellationError() }
          catch {
            for index in timeline.items.indices where timeline.items[index].renderSources.contains(where: { $0.mediaID == id }) {
              issues.append(.init(path: "rows[\(index)]", code: "sourceUnavailable", detail: error.localizedDescription, mediaID: id))
            }
          }
      }
      guard issues.isEmpty else { return issues }
      let cards = Dictionary(uniqueKeysWithValues: library.representation.media.map { ($0.card.id, $0.card) })
      let compiler = RenderPlanCompiler()
      let segments = try compiler.compile(timeline, sources: leases.mapValues(\.url), cards: cards)
      for (index, segment) in segments.enumerated() {
        do {
          try await RenderPreflight().check([segment])

        } catch is CancellationError { throw CancellationError() }
          catch { issues.append(.init(path: "rows[\(index)]", code: "renderCapability", detail: MediaInspectorAnalysis.mediaID(timeline.items[index].source.mediaID) + ": " + error.localizedDescription, mediaID: segment.sourceID)) }
      }
      // A library track becomes the project's music only when the revision is saved (MontageRevisionWorkflow.attachLibraryMusic).
      let planMusic = timeline.request.intent.montagePlan?.direction.music
      if timeline.request.intent.musicEnabled ?? true, !(planMusic?.fromLibrary ?? false) {
        do {
          guard let stored = try current.musicSelection() else { throw RenderError.writerFailed("no selected music") }
          var reference = stored.sourceAccess
          let musicLease = try SourceAccess.acquire(&reference, lastKnownPath: stored.sourcePath)
          let selection = planMusic.map { $0.placing(stored) } ?? stored
          let map = try await compiler.compileMusic(selection, sourceURL: musicLease.url, durationFrames: timeline.durationFrames,
                                                    fadeOutFrames: timeline.request.intent.montagePlan?.musicFadeOutFrames)
          withExtendedLifetime(musicLease) {}
          if map == nil { issues.append(.init(path: "intent.musicEnabled", code: "inaudibleMusic", detail: "selected music does not overlap this film or gain=0")) }
        } catch is CancellationError { throw CancellationError() }
          catch { issues.append(.init(path: "intent.musicEnabled", code: "musicCapability", detail: error.localizedDescription)) }
      }
    } catch is CancellationError { throw CancellationError() }
      catch { issues.append(.init(path: "sources", code: "renderCapability", detail: error.localizedDescription)) }
    return issues
  }

  private func tokenizationTrace(_ trace: DirectorRunTrace) -> DirectorRunTrace {
    var measured = trace
    measured.inputTokenizations = tokenInputCache.tokenizations
    measured.inputTokenCacheHits = tokenInputCache.hits
    return measured
  }

  private func directorInputTokens(_ messages: [DirectorMessage]) throws -> [Int] {
    try Task.checkCancellation()
    guard let context else { throw DirectorRuntimeError.inaccessibleModel }
    return try tokenInputCache.prepare(messages) {
      try context.tokenizer.applyChatTemplate(messages: messages.map(\.dictionary), tools: nil,
          additionalContext: ["enable_thinking": false])
    }
  }

  private func directorTokenCount(_ messages: [DirectorMessage]) throws -> Int {
    try directorInputTokens(messages).count
  }

  /// Raw index data only; no chat template, BOS or prompt subtraction estimate.
  private func directorIndexTokenCount(_ text: String) throws -> Int {
    try Task.checkCancellation()
    guard let context else { throw DirectorRuntimeError.inaccessibleModel }
    return context.tokenizer.encode(text: text, addSpecialTokens: false).count
  }

  private func directorGenerate(_ call: DirectorModelCall, deadline: SuspendingClock.Instant) throws -> DirectorModelOutput {
    guard let context else { throw DirectorRuntimeError.inaccessibleModel }
    try checkDirectorMemory()
    let started = ProcessInfo.processInfo.systemUptime
    if call.resetSession { cached = GemmaCachedPrefix(); checkpoint = GemmaCachedPrefix() }
    let tokens = try directorInputTokens(call.messages)
    let input = tokens.count
    var performance = DirectorCallPerformance()
    performance.runtimeInputPreparationSeconds = ProcessInfo.processInfo.systemUptime - started
    do {
      let text = try generatePlain(context: context, tokens: tokens, deadline: deadline, phase: call.phase,
          maxOutputTokens: call.maxOutputTokens, messages: call.messages, performance: &performance)
      performance.memoryPressure = DirectorMemoryPressure.sample()
      let output = performance.sampledTokens
      return .init(text: text, inputTokens: input, outputTokens: output,
          seconds: ProcessInfo.processInfo.systemUptime - started, activeBytes: Memory.activeMemory, peakBytes: Memory.peakMemory, performance: performance)
    } catch {
      let cause: Error
      switch error {
      case DirectorRuntimeError.tokenLimit: cause = DirectorFailure.outputLimit(call.phase)
      case DirectorRuntimeError.timeout: cause = DirectorFailure.timeout(call.phase)
      default: cause = error
      }
      performance.memoryPressure = DirectorMemoryPressure.sample()
      throw DirectorInferenceFailure(cause: cause, partial: .init(text: performance.partialResponse ?? "",
          inputTokens: input, outputTokens: performance.sampledTokens,
          seconds: ProcessInfo.processInfo.systemUptime - started, activeBytes: Memory.activeMemory,
          peakBytes: Memory.peakMemory, performance: performance))
    }
  }

  /// Greedy decoding with the same reusable prefix/checkpoint mechanism as terminal chat.
  private func generatePlain(context: ModelContext, tokens: [Int], deadline: SuspendingClock.Instant,
      phase: String, maxOutputTokens: Int, messages: [DirectorMessage], performance: inout DirectorCallPerformance) throws -> String {
    try Task.checkCancellation()
    guard SuspendingClock.now < deadline else { throw DirectorRuntimeError.timeout }
    try DirectorLibrarySnapshot.validateContextTokenCount(tokens.count)
    let start = ProcessInfo.processInfo.systemUptime
    let observer = GenerateWorkflow.current
    let prefillStage = observer?.begin("Gemma prefill: " + phase)
    var decodeStage: UUID?
    var liveSample = start
    var observedError: String?
    defer {
      if let prefillStage { observer?.end(prefillStage, error: observedError) }
      if let decodeStage { observer?.end(decodeStage, error: observedError) }
    }
    var output: [Int] = [], guardSeconds = 0.0, drainSeconds = 0.0
    var stops = context.configuration.eosTokenIds
    if let eos = context.tokenizer.eosTokenId { stops.insert(eos) }
    for token in context.configuration.extraEOSTokens.union(["<end_of_turn>", "<eos>"]) { if let id = context.tokenizer.convertTokenToId(token) { stops.insert(id) } }
    defer {
      performance.streamDrainSeconds = drainSeconds
      performance.memoryGuardSeconds = guardSeconds
      performance.sampledTokens = output.count
      performance.partialResponse = context.tokenizer.decode(tokenIds: output, skipSpecialTokens: true)
      if let prefill = performance.mlxPrefillSeconds {
        let decode = ProcessInfo.processInfo.systemUptime - start - prefill
        performance.decodeSeconds = decode
        performance.decodeTokensPerSecond = decode > 0 ? Double(max(0, output.count - 1)) / decode : nil
      }
    }
    do {
      defer {
        let drainStart = ProcessInfo.processInfo.systemUptime
        Self.drainGenerationStream()
        drainSeconds = ProcessInfo.processInfo.systemUptime - drainStart
      }
      let closed = try context.tokenizer.applyChatTemplate(messages: (messages + [.init(role: "assistant", content: "")]).map(\.dictionary), tools: nil, additionalContext: ["enable_thinking": false])
      performance.reusedKVTokens = cached.prepare(input: tokens, closed: closed, context: context, checkpoint: &checkpoint)
      try Task.checkCancellation()
      performance.prefilledTokens = tokens.count - (performance.reusedKVTokens ?? 0)
      let stableCount = cached.tokens.count
      performance.cachePreparationTokens = stableCount - (performance.reusedKVTokens ?? 0)
      performance.iteratorInputTokens = tokens.count - stableCount
      var evaluatedOutput: [Int] = []
      defer { cached.finish(input: tokens, evaluatedOutput: evaluatedOutput) }
      var iterator = try TokenIterator(input: .init(text: .init(tokens: MLXArray(Array(tokens.dropFirst(stableCount))))),
          model: context.model, cache: cached.layers, processor: nil, sampler: ArgMaxSampler(), prefillStepSize: 256, maxTokens: maxOutputTokens)
      performance.mlxPrefillSeconds = iterator.promptPrefillTime
      while let token = iterator.next() {
        evaluatedOutput.append(token)
        // next() materializes the first token; init's promptPrefillTime can leave its GPU work pending.
        if output.isEmpty {
          performance.mlxPrefillSeconds = ProcessInfo.processInfo.systemUptime - start
          if let prefillStage { observer?.end(prefillStage, detail: "input tokens: \(tokens.count); KV reused: \(performance.reusedKVTokens.map(String.init) ?? "N/A"); prefilled: \(performance.prefilledTokens.map(String.init) ?? "N/A")") }
          decodeStage = observer?.begin("Gemma decode: " + phase)
        }
        if ProcessInfo.processInfo.systemUptime - liveSample >= 0.5 {
          liveSample = ProcessInfo.processInfo.systemUptime
          if let decodeStage { observer?.detail(decodeStage, "output tokens: \(output.count); MLX active bytes: \(Memory.activeMemory); peak bytes (process): \(Memory.peakMemory)") }
        }
        try Task.checkCancellation()
        guard SuspendingClock.now < deadline else { throw DirectorRuntimeError.timeout }
        let guardStart = ProcessInfo.processInfo.systemUptime
        try checkDirectorMemory()
        guardSeconds += ProcessInfo.processInfo.systemUptime - guardStart
        if stops.contains(token) {
          performance.finishReason = "eos"
          return context.tokenizer.decode(tokenIds: output, skipSpecialTokens: true)
        }
        output.append(token)
      }
      throw DirectorRuntimeError.tokenLimit
    } catch {
      observedError = error.localizedDescription
      performance.finishReason = String(describing: error)
      throw error
    }
  }

  private func checkDirectorMemory() throws {
    guard Memory.activeMemory <= 20 * 1024 * 1024 * 1024 else { throw DirectorFailure.memory(Memory.activeMemory) }
  }

  nonisolated static let promptLimit = 4000

  /// Raw text admission is structural only; duration scope belongs to the model.
  nonisolated static func validatePrompt(_ prompt: String) throws {
    try Task.checkCancellation()
    guard prompt.count <= promptLimit else { throw DirectorRuntimeError.promptTooLong }
  }

  nonisolated static func drainGenerationStream() { Stream().synchronize() }


}

nonisolated struct LocalTokenizerLoader: TokenizerLoader {
  func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
    LocalTokenizer(upstream: try await AutoTokenizer.from(modelFolder: directory))
  }
}
nonisolated private struct LocalTokenizer: MLXLMCommon.Tokenizer {
  let upstream: any Tokenizers.Tokenizer
  func encode(text: String, addSpecialTokens: Bool) -> [Int] {
    upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
  }
  func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
    upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
  }
  func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
  func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
  var bosToken: String? { upstream.bosToken }
  var eosToken: String? { upstream.eosToken }
  var unknownToken: String? { upstream.unknownToken }
  func applyChatTemplate(
    messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
    additionalContext: [String: any Sendable]?
  ) throws -> [Int] {
    try upstream.applyChatTemplate(
      messages: messages, tools: tools, additionalContext: additionalContext)
  }
}
