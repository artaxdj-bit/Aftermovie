import Foundation

/// The record of one Generate: what was asked, what Gemma answered, how long it took, how it ended. Written next to the
/// project; nothing is decided by it.
@MainActor @Observable final class MontageRunLog {
    var run: MontageRunDiagnostic?
    @ObservationIgnored private var recorder: GenerateWorkflowRecorder?
    @ObservationIgnored private var started: Double?
    /// The last write under way. Rendering waits for it before it reads the record of its revision.
    @ObservationIgnored private(set) var writing: Task<Void, Never>?

    func clear() { run = nil }
    func saved() async { await writing?.value }

    func begin(prompt: String, controls: MontageControlState, generation: Int, storage: ProjectStorage) -> (recorder: GenerateWorkflowRecorder, id: UUID, start: Double) {
        let id = UUID(), start = ProcessInfo.processInfo.systemUptime
        run = .init(runID: id, generation: generation, startedAt: Date(), prompt: prompt, targetSeconds: 0, controls: controls)
        run?.memoryPressureSamples = [DirectorMemoryPressure.sample()]
        started = start
        save(in: storage)
        let recorder = GenerateWorkflowRecorder { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self, run?.runID == id, (run?.workflow?.revision ?? -1) < snapshot.revision else { return }
                run?.workflow = snapshot
            }
        }
        self.recorder = recorder
        return (recorder, id, start)
    }

    /// Cancel can move the window on before the GPU stream has drained: the late partial answer stays with its own run,
    /// never with the newly opened project or the next run.
    func addLate(_ trace: DirectorRunTrace, runID: UUID, started: Double, storage: ProjectStorage) async {
        await writing?.value
        guard let late = try? await MontageRevisionWorkflow.recordLateTrace(trace, runID: runID, storage: storage, started: started),
              run?.runID == runID else { return }
        run = late
    }

    func finish(in storage: ProjectStorage?) {
        guard var run, run.finishedAt == nil else { return }
        recorder?.finish(error: run.error, cancelled: run.status == "cancelled")
        run.workflow = recorder?.snapshot() ?? run.workflow
        run.finishedAt = Date()
        run.memoryPressureSamples = (run.memoryPressureSamples ?? []) + [DirectorMemoryPressure.sample()]
        let pressures = (run.memoryPressureSamples ?? []) + (run.directorRun?.calls.compactMap { $0.performance?.memoryPressure } ?? [])
        if let peak = pressures.compactMap(\.level).max() {
            run.memoryPressure = peak == 1 ? "normal (boundary samples)" : peak == 2 ? "warning (boundary samples)" : peak == 4 ? "critical (boundary samples)" : "level \(peak) (boundary samples)"
        } else { run.memoryPressure = "measurement unavailable; see samples" }
        run.elapsedSeconds = started.map { ProcessInfo.processInfo.systemUptime - $0 }
        self.run = run
        if let storage { save(in: storage) }
    }

    /// Writes go one after another, the final one included, without holding the window.
    func save(in storage: ProjectStorage) {
        guard let run else { return }
        let earlier = writing
        writing = Task {
            await earlier?.value
            do { try await MontageRevisionWorkflow.saveDiagnostic(run, storage: storage) }
            catch { if self.run?.runID == run.runID { self.run?.persistenceWarning = error.localizedDescription } }
        }
    }
}
