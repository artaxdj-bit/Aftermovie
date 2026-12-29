import CoreML

/// A downloaded Core ML package, compiled once and kept beside the downloaded models. Core ML keeps its own copy of the
/// weights in Caches for every compiled model it has not seen: compiled anew at each load, they pile up.
nonisolated enum CompiledModel {
    private static let folder = ModelDownload.folder.appendingPathComponent("compiled", isDirectory: true)

    /// Compiles `package` when there is no compiled model yet, its files or the files of the compiled model are not the ones
    /// noted, or the compiled model does not load.
    static func load(_ package: URL, computeUnits: MLComputeUnits) async throws -> sending MLModel {
        let name = package.deletingPathExtension().lastPathComponent
        let kept = folder.appendingPathComponent(name + ".mlmodelc", isDirectory: true)
        let note = folder.appendingPathComponent(name + ".json")
        if let noted = try? JSONDecoder().decode([[String]].self, from: Data(contentsOf: note)), (try? [files(package), files(kept)]) == noted,
           let model = try? open(kept, computeUnits) { return model }

        let compiled = try await MLModel.compileModel(at: package)
        defer { try? FileManager.default.removeItem(at: compiled) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for old in [note, kept] where FileManager.default.fileExists(atPath: old.path) { try FileManager.default.removeItem(at: old) }
        try FileManager.default.moveItem(at: compiled, to: kept)
        try JSONEncoder().encode([files(package), files(kept)]).write(to: note, options: .atomic)
        return try open(kept, computeUnits)
    }

    private static func open(_ compiled: URL, _ computeUnits: MLComputeUnits) throws -> sending MLModel {
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        return try MLModel(contentsOf: compiled, configuration: configuration)
    }

    /// Path, size and time of change of every file.
    private static func files(_ folder: URL) throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted().compactMap { path in
            let file = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(path).path)
            guard file[.type] as? FileAttributeType == .typeRegular, let size = file[.size] as? Int, let changed = file[.modificationDate] as? Date else { return nil }
            return "\(path) \(size) \(changed.timeIntervalSince1970)"
        }
    }
}
