import AVFoundation
import MLX

/// FastVLM captions used by import and source Media Analysis.
actor FastVLMRuntime {
    static let shared = FastVLMRuntime()
    nonisolated static let revision = DownloadedModel.captions.revision
    nonisolated static let prompt = "Describe only visible objects, people and actions in one short English sentence. Do not describe mood, beauty, intentions, relationships, imagined events, geography, brands or written text."
    nonisolated static var available: Bool { DownloadedModel.captions.location != nil }
    private nonisolated static var modelDirectory: URL {
        get throws { if let url = DownloadedModel.captions.location { url } else { throw NotLoaded(reason: "its files are not there") } }
    }
    /// The model does not start: it is about every file, not about the one being captioned.
    struct NotLoaded: LocalizedError {
        let reason: String
        var errorDescription: String? { "The caption model did not start: \(reason)" }
    }
    private let inference = FastVLMInference()
    private var busy = false
    private var idleTask: Task<Void, Never>?
    func release() async {
        guard !busy else { return }
        idleTask?.cancel()
        idleTask = nil
        await inference.release()
    }
    /// Releases the model after 60 s without a caption.
    private func idle() {
        Stream().synchronize()
        busy = false
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60))
                await self?.release() } catch { }
        }
    }
    /// App start: loads the model and runs one short caption of a blank frame (discarded) so the first real caption does
    /// not pay the load and the first-inference warm-up. The usual 60 s idle release applies afterwards.
    func preload(_ sample: PreparedMediaSample) async {
        guard Self.available, !busy, idleTask == nil else { return }
        busy = true
        defer { idle() }
        let measured = GeneratePerformance.start()
        defer { GeneratePerformance.end("Model preload (FastVLM)", measured) }
        do {
            try await inference.load(Self.modelDirectory)
            _ = try await inference.generate(sample.sourceImage, prompt: Self.prompt, maximumTokens: 8)
        } catch { }
    }
    func caption(_ sample: PreparedMediaSample, directory: URL? = nil) async throws -> FastVLMRawSample {
        try MediaAnalysisExecution.requireSourceAnalysis("FastVLM")
        while busy { try await Task.sleep(for: .milliseconds(20)) }
        try Task.checkCancellation()
        busy = true
        idleTask?.cancel()
        defer { idle() }
        MediaAnalysisExecution.captionObserved?(sample.sampleIndex)
        let totalStarted = ProcessInfo.processInfo.systemUptime
        defer { GeneratePerformance.end("FastVLM: caption",totalStarted,detail:"sample \(sample.sampleIndex)") }
        do { try await inference.load(directory ?? Self.modelDirectory) }
        catch is CancellationError { throw CancellationError() }
        catch { throw NotLoaded(reason: error.localizedDescription) }
        let result = try await inference.generate(sample.sourceImage, prompt: Self.prompt)
        return .init(sampleIndex: sample.sampleIndex, actualTime: sample.timeOffset,
                     raw: result.raw, finishReason: result.finishReason)
    }
}
