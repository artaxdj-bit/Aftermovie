import Foundation

/// Optional, monotonic wall-clock spans for the actual production path. Nested spans
/// are intentional; their sum is not the end-to-end elapsed time.
nonisolated enum GeneratePerformance {
    private static let lock = NSLock()
    static func start() -> Double { ProcessInfo.processInfo.systemUptime }
    static func end(_ stage:String, _ started:Double, detail:String = "") {
        duration(stage,start()-started,detail:detail)
    }
    static func duration(_ stage:String, _ seconds:Double, detail:String = "", count:Int? = nil) {
        guard let path = ProcessInfo.processInfo.environment["AFTERMOVIE_PROFILE"] else { return }
        var record: [String:Any] = ["stage":stage,"seconds":seconds,"detail":detail]
        if let count { record["count"] = count }
        guard var data = try? JSONSerialization.data(withJSONObject:record,options:[.sortedKeys]) else { return }
        data.append(10)
        lock.lock(); defer { lock.unlock() }
        // Calls append one complete record; profiling runs retain a single Generate.
        if !FileManager.default.fileExists(atPath:path) { FileManager.default.createFile(atPath:path,contents:nil) }
        guard let file = FileHandle(forWritingAtPath:path) else { return }
        defer { try? file.close() }
        do { try file.seekToEnd(); try file.write(contentsOf:data) } catch { print("Profile write failed: \(error)") }
        print("PROFILE \(stage): \(record["seconds"]!) s \(detail)"); fflush(stdout)
    }

    /// Consecutive stages of one analysed file: each `lap` records the time since the previous lap (or since `init`) as
    /// "Analysis: <stage>" with the file name. Nothing is recorded without AFTERMOVIE_PROFILE.
    struct Laps {
        private let file: String
        private var last = GeneratePerformance.start()
        init(_ file: String) { self.file = file }
        mutating func lap(_ stage: String) {
            GeneratePerformance.end("Analysis: " + stage, last, detail: file)
            last = GeneratePerformance.start()
        }
    }

    /// The Generate times the Developer window shows (`DeveloperDiagnostics.timings`), one record each.
    static func generateTimings(_ run: MontageRunDiagnostic) {
        for timing in DeveloperDiagnostics.timings(run) {
            if let seconds = timing.seconds { duration("Generate: " + timing.name, seconds) }
        }
    }
}

/// Run-owned, ordered observations. No timers or model/renderer decisions live here.
nonisolated struct GenerateWorkflowSnapshot: Codable, Sendable {
    struct Stage: Codable, Sendable, Identifiable {
        let id: UUID
        let name: String
        let startedAt: Date
        let offset: Double
        var finishedAt: Date?
        var seconds: Double?
        var status: String = "running"
        var detail: String?
        var error: String?
    }
    var revision = 0
    var index: String?
    var stages: [Stage] = []
}

nonisolated final class GenerateWorkflowRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var value = GenerateWorkflowSnapshot()
    private let started = ProcessInfo.processInfo.systemUptime
    private let publish: @Sendable (GenerateWorkflowSnapshot) -> Void
    init(publish: @escaping @Sendable (GenerateWorkflowSnapshot) -> Void) { self.publish = publish }
    func snapshot() -> GenerateWorkflowSnapshot { lock.withLock { value } }
    private func update(_ body: (inout GenerateWorkflowSnapshot) -> Bool) {
        let copy = lock.withLock { () -> GenerateWorkflowSnapshot? in
            guard body(&value) else { return nil }
            value.revision += 1
            return value
        }
        if let copy { publish(copy) }
    }
    @discardableResult func begin(_ name: String) -> UUID {
        let id = UUID()
        update { $0.stages.append(.init(id: id, name: name, startedAt: Date(), offset: ProcessInfo.processInfo.systemUptime - started)); return true }
        return id
    }
    func end(_ id: UUID, detail: String? = nil, error: String? = nil, status: String? = nil) {
        update { value in
            guard let i = value.stages.firstIndex(where: { $0.id == id }), value.stages[i].status == "running" else { return false }
            value.stages[i].seconds = ProcessInfo.processInfo.systemUptime - started - value.stages[i].offset
            value.stages[i].finishedAt = Date()
            value.stages[i].status = status ?? (error == nil ? "completed" : "failed")
            if let detail { value.stages[i].detail = detail }
            value.stages[i].error = error
            return true
        }
    }
    func detail(_ id: UUID, _ text: String) {
        update { value in
            guard let i = value.stages.firstIndex(where: { $0.id == id }), value.stages[i].detail != text else { return false }
            value.stages[i].detail = text
            return true
        }
    }
    func index(_ text: String) { update { $0.index = text; return true } }
    func finish(error: String?, cancelled: Bool) {
        for stage in snapshot().stages where stage.status == "running" {
            end(stage.id, error: error ?? (cancelled ? "Cancelled" : nil), status: cancelled ? "cancelled" : nil)
        }
    }
}

nonisolated enum GenerateWorkflow {
    @TaskLocal static var current: GenerateWorkflowRecorder?
    static func sync<T>(_ name: String, _ body: () throws -> T) rethrows -> T {
        let id = current?.begin(name)
        do {
            let result = try body()
            if let id { current?.end(id) }
            return result
        } catch {
            if let id { current?.end(id, error: error.localizedDescription) }
            throw error
        }
    }
    static func asyncStage<T>(_ name: String, _ body: () async throws -> T) async rethrows -> T {
        let id = current?.begin(name)
        do {
            let result = try await body()
            if let id { current?.end(id) }
            return result
        } catch {
            if let id { current?.end(id, error: error.localizedDescription) }
            throw error
        }
    }
}
