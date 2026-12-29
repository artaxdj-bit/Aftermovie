import Foundation

/// Numeric render-local operations constructed by the production policies.
nonisolated struct MontageOperation: Sendable {
    var name: String
    var values: [Double] = []
}
