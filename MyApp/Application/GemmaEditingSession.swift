import Foundation

/// One editing window's Gemma lease. Transitions drain in order, so closing or
/// switching projects during model load cannot leave an old runtime session alive.
@MainActor
final class GemmaEditingSession {
    private(set) var id: UUID?
    private(set) var pending: Task<Void, Never>?

    func begin() { transition(to: UUID()) }
    func end() { transition(to: nil) }

    private func transition(to next: UUID?) {
        let previous = id
        let pending = pending
        id = next
        self.pending = Task {
            await pending?.value
            if let previous { await GemmaDirectorRuntime.shared.endSession(previous) }
            if let next { await GemmaDirectorRuntime.shared.beginSession(next) }
        }
    }

    isolated deinit {
        let previous = id
        let pending = pending
        Task {
            await pending?.value
            if let previous { await GemmaDirectorRuntime.shared.endSession(previous) }
        }
    }
}
