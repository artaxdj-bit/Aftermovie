import Foundation

/// Request-local source aliases. Saved evidence and executable clocks remain canonical.
nonisolated struct DirectorPromptIndex: Sendable {
    let mediaToLocal: [String: String]
    let uuidToLocal: [String: String]

    init(library: DirectorLibrarySnapshot) {
        let ids = library.addresses.keys.sorted()
        mediaToLocal = Dictionary(uniqueKeysWithValues: ids.enumerated().map { ($0.element, "m\($0.offset + 1)") })
        let aliases = mediaToLocal
        uuidToLocal = Dictionary(uniqueKeysWithValues: ids.map { (library.addresses[$0]!.mediaID.uuidString, aliases[$0]!) })
    }


}
