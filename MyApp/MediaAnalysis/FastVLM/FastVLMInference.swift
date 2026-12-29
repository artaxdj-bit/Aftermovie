import AVFoundation
import CoreML
import MLX
import MLXLMCommon
import MLXNN
import Tokenizers

/// Shared local Core ML + MLX inference; no chat history or montage policy.
actor FastVLMInference {
    struct Result: Sendable { let raw: String; let finishReason: String }
    private var scopedDirectory: URL?
    private var tokenizer: (any Tokenizers.Tokenizer)?
    private var language: CaptionQwen2Model?
    private var projector: Sequential?
    private var vision: MLModel?
    private var prefix: [Int] = [], suffix: [Int] = []
    private var loadedDirectory: URL?
    func release() {
        // Startup validation can fail before MLX has ever been initialized.
        if language != nil || projector != nil { Stream().synchronize() }
        tokenizer = nil
        language = nil
        projector = nil
        vision = nil
        loadedDirectory = nil
        prefix = []
        suffix = []
        scopedDirectory?.stopAccessingSecurityScopedResource()
        scopedDirectory = nil
    }
    func load(_ modelDirectory: URL) async throws {
        if loadedDirectory == modelDirectory { return }
        let loadStarted = GeneratePerformance.start()
        defer { GeneratePerformance.end("FastVLM: model load", loadStarted) }
        scopedDirectory?.stopAccessingSecurityScopedResource()
        scopedDirectory = nil
        if modelDirectory.startAccessingSecurityScopedResource() { scopedDirectory = modelDirectory }
        tokenizer = try await AutoTokenizer.from(modelFolder: modelDirectory)
        let config = try JSONDecoder().decode(CaptionQwen2Configuration.self, from: Data(contentsOf: modelDirectory.appendingPathComponent("config.json")))
        language = CaptionQwen2Model(config)
        projector = Sequential { Linear(3072, 896)
            GELU()
            Linear(896, 896) }
        let weights = try MLX.loadArrays(url: modelDirectory.appendingPathComponent("model.safetensors"))
        let languageWeights = Dictionary(uniqueKeysWithValues: weights.filter { $0.key.hasPrefix("language_model.") }.map { (String($0.key.dropFirst(15)), $0.value) })
        let projectorWeights = Dictionary(uniqueKeysWithValues: weights.filter { $0.key.hasPrefix("multi_modal_projector.") }.map { ($0.key.replacingOccurrences(of: "multi_modal_projector.linear_", with: "layers."), $0.value) })
        quantize(model: language!, groupSize: 64, bits: 4, filter: { path, _ in languageWeights[path + ".scales"] != nil })
        quantize(model: projector!, groupSize: 64, bits: 4, filter: { path, _ in projectorWeights[path + ".scales"] != nil })
        try language!.update(parameters: ModuleParameters.unflattened(languageWeights), verify: .all)
        try projector!.update(parameters: ModuleParameters.unflattened(projectorWeights), verify: .all)
        eval(language!, projector!)
        vision = nil
        vision = try await CompiledModel.load(modelDirectory.appendingPathComponent("fastvithd.mlpackage"), computeUnits: .cpuAndGPU)
        prefix = tokenizer!.encode(text: "<|im_start|>system\nYou are a helpful vision-language model that analyzes images for context-aware reasoning.<|im_end|>\n<|im_start|>user\n", addSpecialTokens: false)

        loadedDirectory = modelDirectory
    }
    func generate(_ image: CGImage, prompt: String, maximumTokens: Int = 96) throws -> Result {
        precondition(maximumTokens > 0)
        guard loadedDirectory != nil else { throw NSError(domain: "FastVLM model not loaded", code: 1) }
        suffix = tokenizer!.encode(text: "\n" + prompt + "<|im_end|>\n<|im_start|>assistant\n", addSpecialTokens: false)
        var measured = GeneratePerformance.start()
        let input = try Self.pixels(image)
        GeneratePerformance.end("FastVLM: image input", measured, detail: "\(image.width)x\(image.height)")
        measured = GeneratePerformance.start()
        // Keep the non-Sendable model on this background actor, including inference.
        let predict: (MLFeatureProvider, MLPredictionOptions) throws -> MLFeatureProvider = vision!.prediction(from:options:)
        let visual = try predict(MLDictionaryFeatureProvider(dictionary: ["images": input]), MLPredictionOptions())
        try Task.checkCancellation()
        guard let features = visual.featureValue(for: "image_features")?.multiArrayValue else { throw NSError(domain: "FastVLM features", code: 3) }
        GeneratePerformance.end("FastVLM: vision (Core ML)", measured)
        measured = GeneratePerformance.start()
        let values = Self.floats(features)
        let embedded = projector!(MLXArray(values, [1, 256, 3072]))
        let embeddings = concatenated([language!.model.embedTokens(MLXArray(prefix, [1, prefix.count])), embedded, language!.model.embedTokens(MLXArray(suffix, [1, suffix.count])),
            ], axis: 1)
        let cache: [KVCache] = (0..<24).map { _ in KVCacheSimple() }
        let logits = language!.forward(MLXArray([Int32(0)]), cache: cache, embeddings: embeddings)
        var tokens: [Int] = []
        var ended = false
        // Greedy decode, pipelined: step k+1 is queued on the GPU from the still-lazy token k before the CPU reads
        // token k, so graph building overlaps evaluation. The same tokens as one synchronous step at a time.
        var next = argMax(logits[0, -1, 0...])
        asyncEval(next)
        for step in 0..<maximumTokens {
            try Task.checkCancellation()
            let current = next
            if step + 1 < maximumTokens {
                next = argMax(language!(current.reshaped([1, 1]), cache: cache)[0, -1, 0...])
                asyncEval(next)
            }
            let token = current.item(Int.self)
            if step == 0 {
                GeneratePerformance.end("FastVLM: features, projection, prefill", measured)
                measured = GeneratePerformance.start()
            }
            if token == 151645 || token == 151643 {
                ended = true
                break
            }
            tokens.append(token)
        }
        Stream().synchronize()
        let text = tokenizer!.decode(tokens: tokens, skipSpecialTokens: true)
        GeneratePerformance.end("FastVLM: decode", measured, detail: "\(tokens.count) tokens")

        return Result(raw: text, finishReason: ended ? "eos" : "token_limit")
    }
    /// Core ML features as Float, read from the buffer when it is dense (float32 or float16); otherwise element by element.
    private static func floats(_ array: MLMultiArray) -> [Float] {
        var expected = 1, dense = true
        for (size, stride) in zip(array.shape.reversed(), array.strides.reversed()) {
            if stride.intValue != expected { dense = false }
            expected *= size.intValue
        }
        if dense, array.dataType == .float32 {
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(array.count)) }
        }
        if dense, array.dataType == .float16 {
            return array.withUnsafeBufferPointer(ofType: Float16.self) { $0.prefix(array.count).map(Float.init) }
        }
        return (0..<array.count).map { array[$0].floatValue }
    }
    /// The 256 values of byte / 255, exactly as `Float(byte) / 255`.
    private static let unit: [Float] = (0..<256).map { Float($0) / 255 }
    /// RGB / 255, zero mean, unit std, square padding; CGContext high interpolation at 1024.
    /// Matches published dimensions/normalization, not a bit-exact PIL bicubic implementation.
    private static func pixels(_ image: CGImage) throws -> MLMultiArray {
        let size = 1024
        var rgba = [UInt8](repeating: 0, count: size * size * 4)
        let scale = min(Double(size) / Double(image.width), Double(size) / Double(image.height))
        let width = Double(image.width) * scale
        let height = Double(image.height) * scale
        let ok = rgba.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: (Double(size)-width)/2, y: (Double(size)-height)/2, width: width, height: height))
            return true
        }
        guard ok else { throw NSError(domain: "FastVLM pixels", code: 4) }
        let array = try MLMultiArray(shape: [1,3,1024,1024], dataType: .float32)
        let pointer = array.dataPointer.assumingMemoryBound(to: Float.self)
        rgba.withUnsafeBufferPointer { bytes in
            unit.withUnsafeBufferPointer { unit in
                for c in 0..<3 {
                    let plane = pointer + c*size*size
                    for p in 0..<(size*size) { plane[p] = unit[Int(bytes[p*4+c])] }
                }
            }
        }
        return array
    }
}
