import Accelerate
import CoreGraphics
@preconcurrency import CoreML
import Foundation

actor MobileCLIPS2Analyzer {
    nonisolated private struct ClassDefinition: Sendable {
        let name: String
        let description: String?
        let promptVariants: [String]?

        init(
            name: String,
            description: String? = nil,
            promptVariants: [String]? = nil
        ) {
            self.name = name
            self.description = description
            self.promptVariants = promptVariants
        }
    }

    nonisolated private struct Prototype: Sendable {
        let name: String
        let embedding: [Float]
    }

    nonisolated private struct Prototypes: Sendable {
        let shotScale: [Prototype]
        let viewpoint: [Prototype]
        let actionEvent: [Prototype]
        let sceneContext: [Prototype]
        let candidateRole: [Prototype]
    }

    nonisolated private struct Score: Sendable {
        let winner: String
        let margin: Float
    }

    nonisolated private enum AnalyzerError: LocalizedError {
        case missingOutput(String)
        case invalidEmbeddingDimension(Int)
        case imagePreprocessingFailed

        var errorDescription: String? {
            switch self {
            case .missingOutput(let name):
                "MobileCLIP-S2 did not produce the expected output \(name)."
            case .invalidEmbeddingDimension(let dimension):
                "MobileCLIP-S2 returned \(dimension) values instead of 512."
            case .imagePreprocessingFailed:
                "The image could not be converted to the MobileCLIP-S2 256×256 RGB input."
            }
        }
    }

    nonisolated private static let embeddingDimension = 512
    nonisolated private static let imageSize = 256
    nonisolated private static let promptTemplates = [
        "a photo showing %@",
        "a travel photo showing %@",
        "a cinematic frame showing %@",
    ]

    nonisolated private static let shotScaleDefinitions = [
        ClassDefinition(
            name: "wide",
            promptVariants: [
                "a wide shot showing the full scene and extensive surroundings",
                "an establishing shot with subjects small relative to the environment",
                "a distant view with a large amount of background visible",
            ]
        ),
        ClassDefinition(
            name: "medium",
            promptVariants: [
                "a medium shot showing the main subject and a substantial part of its surroundings",
                "a moderately framed view neither close-up nor distant",
                "the subject occupies a moderate portion of the frame",
            ]
        ),
        ClassDefinition(
            name: "close",
            promptVariants: [
                "a close-up shot where one main subject occupies most of the image",
                "a tightly framed close view with little surrounding environment visible",
                "the main subject fills most of the frame",
            ]
        ),
        ClassDefinition(
            name: "detail",
            promptVariants: [
                "an extreme close-up or detail shot of a small part of a subject",
                "a tightly cropped detail where the overall scene is not visible",
                "a macro-like detail view focused on a small object or feature",
            ]
        ),
    ]

    nonisolated private static let viewpointDefinitions = [
        ClassDefinition(
            name: "eyeLevel",
            promptVariants: [
                "a ground-level eye-level photograph taken from normal human standing height",
                "a straight-on view from approximately the same height as the subject",
                "a normal eye-level camera angle",
            ]
        ),
        ClassDefinition(
            name: "highAngle",
            promptVariants: [
                "a camera positioned above the subject and looking downward from nearby",
                "a high-angle shot looking down at the subject",
                "an elevated viewpoint above the subject but not an aerial view",
            ]
        ),
        ClassDefinition(
            name: "lowAngle",
            promptVariants: [
                "a camera positioned below the subject and looking upward",
                "a low-angle shot looking up at the subject",
                "a ground-level upward-looking camera angle",
            ]
        ),
        ClassDefinition(
            name: "topDown",
            promptVariants: [
                "a directly overhead top-down view looking vertically downward",
                "an overhead photograph with the camera pointing straight down",
                "a bird's-eye top-down composition directly above the subject",
            ]
        ),
        ClassDefinition(
            name: "aerial",
            promptVariants: [
                "a drone or aircraft photograph taken from high altitude with the ground far below",
                "a true aerial view from far above the landscape or city",
                "a high-altitude drone perspective showing a large area of terrain",
            ]
        ),
    ]

    nonisolated private static let actionEventDefinitions = [
        ClassDefinition(name: "none", promptVariants: [
            "a still scene with no visible action or event", "no person or subject performing an activity", "an inactive scene without an ongoing action",
            ]),
        ClassDefinition(
            name: "posing",
            promptVariants: [
                "a person deliberately posing for a photograph", "people standing posed for the camera",
                "a posed portrait moment",
            ]),
        ClassDefinition(
            name: "walking",
            promptVariants: [
                "a person walking through the scene", "people visibly walking on foot",
                "a travel moment involving walking",
            ]),
        ClassDefinition(
            name: "running",
            promptVariants: [
                "a person actively running", "people captured while jogging or running",
                "a running action in progress",
            ]),
        ClassDefinition(
            name: "ridingDriving",
            promptVariants: [
                "a person riding or driving a vehicle",
                "travel by car bicycle motorcycle or similar vehicle",
                "someone actively operating or riding transport",
            ]),
        ClassDefinition(
            name: "eatingDrinking",
            promptVariants: [
                "people eating food or drinking", "a meal cafe or dining action in progress",
                "someone actively consuming food or a beverage",
            ]),
        ClassDefinition(
            name: "photographing",
            promptVariants: [
                "a person taking a photograph or recording video",
                "someone actively using a camera or phone to photograph",
                "a photographer capturing the scene",
            ]),
        ClassDefinition(
            name: "observing",
            promptVariants: [
                "a person actively observing a view exhibit or event",
                "someone looking attentively at the surroundings",
                "a traveler watching or contemplating the scene",
            ]),
        ClassDefinition(
            name: "talkingInteracting",
            promptVariants: [
                "people talking or socially interacting",
                "a conversation or interpersonal interaction in progress",
                "people actively engaging with each other",
            ]),
        ClassDefinition(
            name: "performingDancing",
            promptVariants: [
                "a person performing music theater or dance", "people dancing or giving a performance",
                "a live performance action in progress",
            ]),
        ClassDefinition(
            name: "swimmingWaterActivity",
            promptVariants: [
                "a person swimming or doing an activity in water",
                "people actively playing swimming or moving in water", "a water activity in progress",
            ]),
        ClassDefinition(
            name: "sportActivity",
            promptVariants: [
                "a person actively participating in sport", "an athletic or competitive sporting activity",
                "people playing or practicing a sport",
            ]),
        ClassDefinition(
            name: "otherActivity",
            promptVariants: [
                "a visible activity not covered by the other categories",
                "a person actively doing another kind of task", "an ongoing miscellaneous human activity",
            ]),
    ]

    nonisolated private static let sceneContextDefinitions = [
        ClassDefinition(name: "urbanStreet", description: "an urban street or city scene"),
        ClassDefinition(name: "architectureLandmark", description: "architecture, a building, monument, or landmark"),
        ClassDefinition(name: "natureLandscape", description: "a natural landscape, countryside, mountain, forest, or open nature"),
        ClassDefinition(name: "waterCoast", description: "a waterfront, coast, beach, sea, lake, or river scene"),
        ClassDefinition(name: "interior", description: "an indoor interior space"),
        ClassDefinition(name: "foodDining", description: "food, drinks, a cafe, restaurant, or dining scene"),
        ClassDefinition(name: "transportTransit", description: "transportation, a vehicle, station, airport, road trip, or transit scene"),
        ClassDefinition(name: "marketShopping", description: "a market, shop, shopping street, or retail scene"),
    ]

    nonisolated private static let candidateRoleDefinitions = [
        ClassDefinition(name: "establishing", description: "an establishing shot that introduces a place or overall scene"),
        ClassDefinition(name: "hero", description: "a visually striking hero shot suitable as the main memorable image"),
        ClassDefinition(name: "portrait", description: "a portrait shot centered on a person or character"),
        ClassDefinition(name: "action", description: "an action shot capturing an active event or movement"),
        ClassDefinition(name: "reaction", description: "a reaction shot emphasizing a person's response"),
        ClassDefinition(name: "detail", description: "a detail insert focusing on a small object feature or texture"),
        ClassDefinition(name: "atmosphere", description: "an atmospheric shot primarily conveying mood and ambience"),
        ClassDefinition(name: "context", description: "a contextual shot providing supporting information about the situation"),
    ]


    private var models: [String: Task<MLModel, any Error>] = [:]
    private var cachedTokenizer: MobileCLIPTokenizer?
    private var cachedPrototypes: Prototypes?

    func analyze(

        samples preparedSamples: [PreparedMediaSample]
    ) async -> MediaSemanticAnalysis? {
        var samples: [MediaSemanticAnalysis.Sample] = []
        for prepared in preparedSamples {
            if Task.isCancelled { break }
            do {
                samples.append(try await analyze(
                    image: prepared.sourceImage,

                        actualTime: prepared.timeOffset,
                        sampleIndex: prepared.sampleIndex
                    ))
            } catch {
                if Task.isCancelled { break }
            }
        }
        return samples.isEmpty ? nil : .init(samples: samples)
    }

    private func analyze(
        image: CGImage,

        actualTime: TimeInterval?,
        sampleIndex: Int
    ) async throws -> MediaSemanticAnalysis.Sample {
        let textModel = try await model(resource: "mobileclip_s2_text")
        let prototypes = try await prototypes(using: textModel)
        let imageEmbedding = try await imageEmbedding(for: image)

        let shotScale = score(
            imageEmbedding,
            against: prototypes.shotScale
        )
        let viewpoint = score(
            imageEmbedding,
            against: prototypes.viewpoint
        )
        let actionEvent = score(
            imageEmbedding,
            against: prototypes.actionEvent
        )
        let sceneContext = score(
            imageEmbedding,
            against: prototypes.sceneContext
        )
        let candidateRole = score(
            imageEmbedding,
            against: prototypes.candidateRole
        )

        guard let shotScaleValue = MediaSemanticAnalysis.ShotScale(
            rawValue: shotScale.winner
        ), let viewpointValue = MediaSemanticAnalysis.Viewpoint(
            rawValue: viewpoint.winner
        ), let actionEventValue = MediaSemanticAnalysis.ActionEvent(
            rawValue: actionEvent.winner
        ), let sceneContextValue = MediaSemanticAnalysis.SceneContext(
            rawValue: sceneContext.winner
        ), let candidateRoleValue = MediaSemanticAnalysis.CandidateRole(
                rawValue: candidateRole.winner
            )
        else {
            preconditionFailure("MobileCLIP-S2 prompt definitions and semantic enums diverged.")
        }
        return .init(
            sampleIndex: sampleIndex,
            margins: [
                "shotScale": shotScale.margin, "viewpoint": viewpoint.margin,
                "actionEvent": actionEvent.margin, "sceneContext": sceneContext.margin,
                "candidateRole": candidateRole.margin,
            ],
            actualTime: actualTime,
                shotScale: shotScaleValue,
                viewpoint: viewpointValue,
                actionEvent: actionEventValue,
                sceneContext: sceneContextValue,
            candidateRole: candidateRoleValue)
    }

    /// Load image/text encoders lazily for primary semantic classification; requests at the same time share one load.
    private func model(resource: String) async throws -> MLModel {
        let task = models[resource] ?? Task {
            guard let folder = DownloadedModel.scenes.location else { throw CocoaError(.fileNoSuchFile) }
            let scope = folder.startAccessingSecurityScopedResource()
            defer { if scope { folder.stopAccessingSecurityScopedResource() } }
            return try await CompiledModel.load(folder.appendingPathComponent(resource + ".mlpackage"), computeUnits: .all)
        }
        models[resource] = task
        do { return try await task.value } catch { models[resource] = nil; throw error }
    }

    private func prototypes(using textModel: MLModel) async throws -> Prototypes {
        if let cachedPrototypes {
            return cachedPrototypes
        }
        let shotScale = try await makePrototypes(
            Self.shotScaleDefinitions,
            using: textModel
        )
        let viewpoint = try await makePrototypes(
            Self.viewpointDefinitions,
            using: textModel
        )
        let actionEvent = try await makePrototypes(
            Self.actionEventDefinitions,
            using: textModel
        )
        let sceneContext = try await makePrototypes(
            Self.sceneContextDefinitions,
            using: textModel
        )
        let candidateRole = try await makePrototypes(Self.candidateRoleDefinitions, using: textModel)
        let value = Prototypes(
            shotScale: shotScale,
            viewpoint: viewpoint,
            actionEvent: actionEvent,
            sceneContext: sceneContext,
            candidateRole: candidateRole
        )
        cachedPrototypes = value
        return value
    }

    private func makePrototypes(
        _ definitions: [ClassDefinition],
        using textModel: MLModel
    ) async throws -> [Prototype] {
        var values: [Prototype] = []
        for definition in definitions {
            var promptEmbeddings: [[Float]] = []
            let prompts = definition.promptVariants ?? Self.promptTemplates.map {
                String(format: $0, definition.description!)
            }
            for prompt in prompts {
                promptEmbeddings.append(try await textEmbedding(
                    for: prompt,
                    using: textModel
                ))
            }
            var average = Array(
                repeating: Float(0),
                count: Self.embeddingDimension
            )
            for embedding in promptEmbeddings {
                for index in average.indices {
                    average[index] += embedding[index]
                }
            }
            var divisor = Float(promptEmbeddings.count)
            vDSP_vsdiv(average, 1, &divisor, &average, 1, vDSP_Length(average.count))
            values.append(Prototype(
                name: definition.name,
                embedding: try normalize(average)
            ))
        }
        return values
    }

    private func textEmbedding(
        for prompt: String,
        using model: MLModel
    ) async throws -> [Float] {
        let tokenizer: MobileCLIPTokenizer
        if let cachedTokenizer {
            tokenizer = cachedTokenizer
        } else {
            let value = try MobileCLIPTokenizer()
            cachedTokenizer = value
            tokenizer = value
        }

        let tokenIDs = try tokenizer.encode(prompt)
        let tokenArray = try MLMultiArray(shape: [1, 77], dataType: .int32)
        for (index, tokenID) in tokenIDs.enumerated() {
            tokenArray[index] = NSNumber(value: tokenID)
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "text": MLFeatureValue(multiArray: tokenArray)
        ])
        let prediction = try await model.prediction(from: provider)
        guard let array = prediction.featureValue(for: "final_emb_1")?.multiArrayValue else {
            throw AnalyzerError.missingOutput("final_emb_1")
        }
        return try normalizedEmbedding(from: array)
    }

    private func imageEmbedding(for image: CGImage) async throws -> [Float] {
        let model = try await model(resource: "mobileclip_s2_image")
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "image": MLFeatureValue(pixelBuffer: try preprocess(image))
        ])
        let prediction = try await model.prediction(from: provider)
        guard let array = prediction.featureValue(for: "final_emb_1")?.multiArrayValue else {
            throw AnalyzerError.missingOutput("final_emb_1")
        }
        return try normalizedEmbedding(from: array)
    }

    private func score(
        _ imageEmbedding: [Float],
        against prototypes: [Prototype]
    ) -> Score {
        var ranked: [(name: String, similarity: Float)] = []
        for prototype in prototypes {
            var similarity = Float(0)
            vDSP_dotpr(
                imageEmbedding,
                1,
                prototype.embedding,
                1,
                &similarity,
                vDSP_Length(imageEmbedding.count)
            )
            ranked.append((prototype.name, similarity))
        }
        ranked.sort {
            $0.similarity == $1.similarity
                ? $0.name < $1.name
                : $0.similarity > $1.similarity
        }
        let top1 = ranked[0]
        let top2 = ranked[1]
        return Score(
            winner: top1.name, margin: top1.similarity - top2.similarity)
    }

    private func normalizedEmbedding(from array: MLMultiArray) throws -> [Float] {
        let values = (0..<array.count).map { array[$0].floatValue }
        guard values.count == Self.embeddingDimension else {
            throw AnalyzerError.invalidEmbeddingDimension(values.count)
        }
        return try normalize(values)
    }

    private func normalize(_ values: [Float]) throws -> [Float] {
        var sumOfSquares = Float(0)
        vDSP_svesq(values, 1, &sumOfSquares, vDSP_Length(values.count))
        let magnitude = sqrt(sumOfSquares)
        guard magnitude.isFinite, magnitude > 0 else {
            throw AnalyzerError.invalidEmbeddingDimension(values.count)
        }
        var divisor = magnitude
        var result = Array(repeating: Float(0), count: values.count)
        vDSP_vsdiv(values, 1, &divisor, &result, 1, vDSP_Length(values.count))
        return result
    }

    private func preprocess(_ image: CGImage) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            nil,
            Self.imageSize,
            Self.imageSize,
            kCVPixelFormatType_32BGRA,
            attributes as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw AnalyzerError.imagePreprocessingFailed
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: baseAddress,
                width: Self.imageSize,
                height: Self.imageSize,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue
              ) else {
            throw AnalyzerError.imagePreprocessingFailed
        }

        // Aspect-fill is shortest-side resize followed by a centered 256×256 crop.
        let scale = CGFloat(Self.imageSize) / min(
            CGFloat(image.width),
            CGFloat(image.height)
        )
        let scaledWidth = CGFloat(image.width) * scale
        let scaledHeight = CGFloat(image.height) * scale
        let drawRect = CGRect(
            x: (CGFloat(Self.imageSize) - scaledWidth) / 2,
            y: (CGFloat(Self.imageSize) - scaledHeight) / 2,
            width: scaledWidth,
            height: scaledHeight
        )
        context.interpolationQuality = .medium
        context.draw(image, in: drawRect)
        return pixelBuffer
    }

}
