import Foundation

// CLIP byte-pair encoding compatible with Apple's MobileCLIP reference app.
nonisolated final class MobileCLIPTokenizer {
    enum TokenizerError: LocalizedError {
        case missingResource(String)
        case invalidVocabulary
        case promptTooLong

        var errorDescription: String? {
            switch self {
            case .missingResource(let name):
                "Missing MobileCLIP tokenizer resource: \(name)."
            case .invalidVocabulary:
                "The MobileCLIP tokenizer vocabulary is invalid."
            case .promptTooLong:
                "A MobileCLIP prompt exceeds the 77-token context length."
            }
        }
    }

    private struct BytePair: Hashable {
        let first: String
        let second: String
    }

    private let contextLength = 77
    private let encoder: [String: Int]
    private let ranks: [BytePair: Int]
    private let byteEncoder: [UInt8: String]
    private var cache: [String: String] = [:]

    init(bundle: Bundle = .main) throws {
        guard let vocabURL = bundle.url(
            forResource: "clip-vocab",
            withExtension: "json"
        ) else {
            throw TokenizerError.missingResource("clip-vocab.json")
        }
        guard let mergesURL = bundle.url(
            forResource: "clip-merges",
            withExtension: "txt"
        ) else {
            throw TokenizerError.missingResource("clip-merges.txt")
        }

        let vocabData = try Data(contentsOf: vocabURL)
        encoder = try JSONDecoder().decode([String: Int].self, from: vocabData)
        guard encoder["<|startoftext|>"] != nil,
              encoder["<|endoftext|>"] != nil else {
            throw TokenizerError.invalidVocabulary
        }

        let mergeLines = try String(contentsOf: mergesURL, encoding: .utf8)
            .split(whereSeparator: \.isNewline)
        var parsedRanks: [BytePair: Int] = [:]
        for (rank, line) in mergeLines.dropFirst().enumerated() {
            let parts = line.split(separator: " ")
            guard parts.count == 2 else { continue }
            parsedRanks[BytePair(
                first: String(parts[0]),
                second: String(parts[1])
            )] = rank
        }
        ranks = parsedRanks
        byteEncoder = Self.makeByteEncoder()
    }

    func encode(_ text: String) throws -> [Int32] {
        let pattern =
            "<\\|startoftext\\|>|<\\|endoftext\\|>|'s|'t|'re|'ve|'m|'ll|'d|[\\p{L}]+|[\\p{N}]|[^\\s\\p{L}\\p{N}]+"
        let lowercased = text.lowercased()
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(lowercased.startIndex..., in: lowercased)
        var tokenIDs: [Int] = []

        for match in regex.matches(in: lowercased, range: range) {
            guard let matchRange = Range(match.range, in: lowercased) else {
                continue
            }
            let encodedBytes = lowercased[matchRange].utf8.compactMap {
                byteEncoder[$0]
            }.joined()
            tokenIDs.append(contentsOf: bpe(encodedBytes)
                .split(separator: " ")
                .compactMap { encoder[String($0)] })
        }

        guard tokenIDs.count <= contextLength - 2 else {
            throw TokenizerError.promptTooLong
        }
        var result = Array(repeating: Int32(0), count: contextLength)
        result[0] = Int32(encoder["<|startoftext|>"]!)
        for (index, tokenID) in tokenIDs.enumerated() {
            result[index + 1] = Int32(tokenID)
        }
        result[tokenIDs.count + 1] = Int32(encoder["<|endoftext|>"]!)
        return result
    }

    private func bpe(_ token: String) -> String {
        if let cached = cache[token] {
            return cached
        }
        guard token.count > 1 else {
            return token + "</w>"
        }

        var word = token.map(String.init)
        word[word.count - 1] += "</w>"

        while word.count > 1 {
            let pairs = zip(word, word.dropFirst()).map {
                BytePair(first: $0.0, second: $0.1)
            }
            guard let selected = pairs.compactMap({ pair in
                ranks[pair].map { (pair, $0) }
            }).min(by: { $0.1 < $1.1 })?.0 else {
                break
            }

            var merged: [String] = []
            var index = 0
            while index < word.count {
                if index + 1 < word.count,
                   word[index] == selected.first,
                   word[index + 1] == selected.second {
                    merged.append(selected.first + selected.second)
                    index += 2
                } else {
                    merged.append(word[index])
                    index += 1
                }
            }
            word = merged
        }

        let value = word.joined(separator: " ")
        cache[token] = value
        return value
    }

    private static func makeByteEncoder() -> [UInt8: String] {
        var byteValues = Array(33...126) + Array(161...172) + Array(174...255)
        var scalarValues = byteValues
        var extraScalar = 0
        for byte in 0...255 where !byteValues.contains(byte) {
            byteValues.append(byte)
            scalarValues.append(256 + extraScalar)
            extraScalar += 1
        }

        return Dictionary(uniqueKeysWithValues: zip(byteValues, scalarValues).compactMap {
            guard let scalar = UnicodeScalar($0.1) else { return nil }
            return (UInt8($0.0), String(Character(scalar)))
        })
    }
}
