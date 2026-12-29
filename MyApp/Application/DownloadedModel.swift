import Foundation

/// A model the app does not carry inside: what it is, where it is on this Mac and what to download, one revision of a
/// Hugging Face repository. The only place that names the models: another model is another entry of the list at the end.
nonisolated struct DownloadedModel: Sendable, Identifiable {
    struct File: Sendable { let path: String; let size: Int; let sha256: String }
    /// Name of its folder in `ModelDownload.folder`.
    let id: String
    let name: String
    let author: String
    let licenseName: String
    /// The setting that keeps the folder the user pointed at.
    let setting: String
    /// Files that make a folder this model.
    let marks: [String]
    /// The folder's name begins with this, when the files alone say too little.
    var family = ""
    let repository: String
    let revision: String
    let license: URL
    let files: [File]

    var size: Int { files.reduce(0) { $0 + $1.size } }
    var page: URL { URL(string: "https://huggingface.co/\(repository)")! }
    var folder: URL { ModelDownload.folder.appendingPathComponent(id, isDirectory: true) }
    /// Where the model is looked for: the downloaded one; a Debug build also takes the developer's folder.
    var places: [URL] {
        #if DEBUG
        [folder, FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Developer/AI-Models/\(id)")]
        #else
        [folder]
        #endif
    }
    func address(_ file: File) -> URL { URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.path)")! }

    /// The model on this Mac: the folder the user pointed at, then `places`.
    var location: URL? {
        if let url = SourceAccess.folder(setting: setting) {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            if isWhole(url) { return url }
        }
        return places.first(where: isWhole)
    }

    /// The files that make the model are there, the weights to the last byte.
    private func isWhole(_ folder: URL) -> Bool {
        struct Index: Decodable { let weight_map: [String: String]; let metadata: Size; struct Size: Decodable { let total_size: Int } }
        func size(_ name: String) -> Int? {
            // The Hugging Face cache keeps links to the files.
            let url = folder.appendingPathComponent(name).resolvingSymlinksInPath()
            return FileManager.default.isReadableFile(atPath: url.path) ? (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize : nil
        }
        guard !marks.map(size).contains(nil) else { return false }
        guard files.contains(where: { $0.path.hasSuffix(".safetensors") }) else { return true }
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("model.safetensors.index.json")),
              let index = try? JSONDecoder().decode(Index.self, from: data) else { return size("model.safetensors") != nil }
        let parts = Set(index.weight_map.values).map(size)
        return !parts.contains(nil) && parts.compactMap { $0 }.reduce(0, +) >= index.metadata.total_size
    }

    /// Keeps the models found in the folder the user pointed at or right inside it.
    static func keep(_ url: URL) {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let inside = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        for folder in [url] + inside {
            guard let model = all.first(where: { folder.lastPathComponent.lowercased().hasPrefix($0.family) && $0.isWhole(folder) }),
                  let bookmark = try? folder.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else { continue }
            UserDefaults.standard.set(bookmark, forKey: model.setting)
        }
    }

    // MARK: The models of the app

    static let all = [director, captions, scenes]
    /// Smaller Macs cannot hold them together with a film.
    static let memory = 24 * 1024 * 1024 * 1024

    /// Comes up with the movie.
    static let director = DownloadedModel(id: "gemma-4-12B-it-8bit", name: "Gemma 4 12B", author: "Google", licenseName: "Apache License 2.0",
        setting: "GemmaModelBookmark", marks: ["config.json", "tokenizer.json"], family: "gemma-4",
        repository: "mlx-community/gemma-4-12B-it-8bit",
        revision: "200bb6db075e137a4deb08838865ac4ddb86292e", license: URL(string: "https://ai.google.dev/gemma/docs/gemma_4_license")!, files: [
            File(path: "chat_template.jinja", size: 17466, sha256: "36e3a42e5cf14cd0020e72d92e1fdd9970f59b82170e421f0cbe1bb42bead3f0"),
            File(path: "config.json", size: 5415, sha256: "c1933cabefab56dbaa24f5d2a8daba6fd6aa896b5e288393f6fb772c76c29567"),
            File(path: "generation_config.json", size: 260, sha256: "a8349d9bd64cc5841297fcb5002f0fdc4749c473c8f1b10ea337f9ce4ee7014e"),
            File(path: "model-00001-of-00003.safetensors", size: 5350433419, sha256: "9225e78a9029520d8e2a895510eb82fc1ac4d656ee25259702e60ef1f767dfcf"),
            File(path: "model-00002-of-00003.safetensors", size: 5358994123, sha256: "f500b695934f78b3686f9e0e36930495a329cf1c5e9397b11fe7d04175e6e4da"),
            File(path: "model-00003-of-00003.safetensors", size: 2006775171, sha256: "865f6be184505562f3c0e52157e82b1be4bd3e9cc89b934af455af37b4b99c56"),
            File(path: "model.safetensors.index.json", size: 135330, sha256: "a7b134f6e43578dfcc112555898f94b26a54df0278db6746945d077ed8863ffd"),
            File(path: "processor_config.json", size: 868, sha256: "016a1db9c4f41ea0c61919c46855ea5e7c45c6e4ae4bfbedfb5b6bed79a2fe92"),
            File(path: "tokenizer.json", size: 32169626, sha256: "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
            File(path: "tokenizer_config.json", size: 2719, sha256: "fc1384a911d2c9860ac07bc3ceafff20bff26695991744b7dbe5e1e4522bfa57"),
        ])

    /// Looks at the photos: Apple's FastVLM-0.5B fine-tuned for captions and quantized to 4 bits; the captions of Apple's own files are different ones.
    static let captions = DownloadedModel(id: "fastvlm-0.5b-captions", name: "FastVLM 0.5B", author: "Apple, tuned for captions by riddhimanrana",
        licenseName: "Apple Machine Learning Research Model License", setting: "FastVLMModelBookmark",
        marks: ["config.json", "model.safetensors", "fastvithd.mlpackage/Manifest.json"],
        repository: "riddhimanrana/fastvlm-0.5b-captions",
        revision: "cc7459a5401faff09f98df213a4b6a180da6af8c", license: URL(string: "https://huggingface.co/apple/FastVLM-0.5B/blob/main/LICENSE")!, files: [
            File(path: "added_tokens.json", size: 101, sha256: "f86f2a952b4888d195b8d77e3d56ad96864ecc696cca2155d0d4ac933fcfd55f"),
            File(path: "config.json", size: 1452, sha256: "6cae9759c04368217cda8e5eb31b4abc57b0c3d3ba3ed51f8dd8caa74f0baae2"),
            File(path: "fastvithd.mlpackage/Data/com.apple.CoreML/model.mlmodel", size: 323557, sha256: "1c83bdaeb1b378c90a0af03a7b736d5acc13c5544432ea2df8fbe735037e037c"),
            File(path: "fastvithd.mlpackage/Data/com.apple.CoreML/weights/weight.bin", size: 490786624, sha256: "93776b5c75c327a0d6a114f49f58c9dad17b1202aa3aee52b088799ab2080339"),
            File(path: "fastvithd.mlpackage/Manifest.json", size: 617, sha256: "c8d00bf654d43569b6dd2221b4dc8ead254460442638d59b781a5921d6a2a507"),
            File(path: "merges.txt", size: 1670344, sha256: "455e0caaa06abffc663e9282dfe71dde07fd1991eaf24146bf08793c4dba4497"),
            File(path: "model.safetensors", size: 356655116, sha256: "d2094ccb332cf37122cdd3583a12a3a193d3ce2b58dcc1cf45c95e5147559147"),
            File(path: "model.safetensors.index.json", size: 54371, sha256: "dd0f7714e54a416e4664e1a9f6c31a383e93cc0b0e74289b37823afad819d2b7"),
            File(path: "preprocessor_config.json", size: 467, sha256: "ac5585cfa58949aa7ce8350f63a69f304791632eed73a09dcb2e34f6263ef415"),
            File(path: "processor_config.json", size: 168, sha256: "08414d4eb54fd1669d6ef0dc105d811058278565d2d1925c14a60691fc244aa1"),
            File(path: "special_tokens_map.json", size: 367, sha256: "f4f79e08d97f4d1c87f8d89264f525c8789da3b73b3bb55d1e12f692f41a7b1b"),
            File(path: "tokenizer.json", size: 11413284, sha256: "8bb55926dbf36523cd143a5805102a9a516df89f7010313d182e1e710d94fb15"),
            File(path: "tokenizer_config.json", size: 1637, sha256: "fa998849c525a9c0d73cbe94a68aac2927596ee103c6f8dfb0baba154ce0a596"),
            File(path: "vocab.json", size: 2776833, sha256: "ca10d7e9fb3ed18575dd1e277a2579c16d108e32f27439684afa0e10b1440910"),
        ])

    /// Tells the scenes apart.
    static let scenes = DownloadedModel(id: "mobileclip-s2", name: "MobileCLIP S2", author: "Apple", licenseName: "Apple Machine Learning Research Model License",
        setting: "MobileCLIPModelBookmark", marks: ["mobileclip_s2_image.mlpackage/Manifest.json", "mobileclip_s2_text.mlpackage/Manifest.json"],
        repository: "apple/coreml-mobileclip",
        revision: "3e0a7bfb9fe83da8a3efaa3fd8f7df24214bb947", license: URL(string: "https://github.com/apple/ml-mobileclip/blob/main/LICENSE_MODELS")!, files: [
            File(path: "mobileclip_s2_image.mlpackage/Data/com.apple.CoreML/model.mlmodel", size: 299056, sha256: "2aeb3359f6cde65e9f9248ec2a742e9939bd4bbf48c2f55fcd255b4504d96a1b"),
            File(path: "mobileclip_s2_image.mlpackage/Data/com.apple.CoreML/weights/weight.bin", size: 71397632, sha256: "6cbc7fb06b6072c1cae9c4496d67e0e6217adbf726dfeb82e44d4efe87c34c00"),
            File(path: "mobileclip_s2_image.mlpackage/Manifest.json", size: 617, sha256: "6a1a3f93b8dca6c237dbb5dc7b19bb3c987042d14860288304986c099d8796b6"),
            File(path: "mobileclip_s2_text.mlpackage/Data/com.apple.CoreML/model.mlmodel", size: 128127, sha256: "b8651b6d030bae419a9548b41c8fae11f96b59cfa21b6e532a4c4434522b4b80"),
            File(path: "mobileclip_s2_text.mlpackage/Data/com.apple.CoreML/weights/weight.bin", size: 126866880, sha256: "8e8d5454f104b6cbb58d98bf11e038ff1f1943599efea111260a832f094cd0ce"),
            File(path: "mobileclip_s2_text.mlpackage/Manifest.json", size: 617, sha256: "ea6a189d82fee2ee36eadb99022cda66a7f6b50a4bf9cc1d9541c7ea3b4242a0"),
        ])
}
