import Foundation

/// Shared display formatting for the production PHOTO/VIDEO GMI.
nonisolated enum GlobalMediaIndex {
    static func number(_ value: Double, precision: Int = 2) -> String {
        let text = String(format: "%.*f", locale: Locale(identifier: "en_US_POSIX"), precision, value)
        let trimmed = text.replacingOccurrences(of: #"\.?0+$"#, with: "", options: .regularExpression)
        return trimmed == "-0" ? "0" : trimmed
    }

    static func informative(_ fact: MediaInspectorAnalysis.Fact) -> Bool {
        fact.state == .accepted && !fact.value.isEmpty && fact.value != "unknown"
    }

}
