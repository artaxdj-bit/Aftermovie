import Foundation

/// Version 1 controls are normalized to -1...1; zero is an exact identity mapping.
nonisolated struct LookControls: Codable, Equatable, Sendable {
    var mappingVersion = 1
    var brightness = 0.0
    var warmth = 0.0
    var saturation = 0.0
    var contrast = 0.0

    var isNeutral: Bool { brightness == 0 && warmth == 0 && saturation == 0 && contrast == 0 }
    var isValid: Bool {
        mappingVersion == 1 && [brightness, warmth, saturation, contrast]
            .allSatisfy { $0.isFinite && (-1...1).contains($0) }
    }
}

nonisolated struct ManualControls: Codable, Equatable, Sendable {
    var look = LookControls()
    /// Montage template the user chose by id; nil: Auto, Gemma chooses.
    var template: String? = nil
    var constraints = UserConstraint()
}

/// Older control sidecars decode look/constraints; obsolete artistic fields are ignored.
nonisolated struct MontageControlState: Codable, Equatable, Sendable {
    var revision = 0
    var requested: [String] = []
    var resolved = ManualControls()
}
