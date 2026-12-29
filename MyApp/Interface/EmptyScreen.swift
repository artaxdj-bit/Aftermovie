import SwiftUI

/// Nothing here yet: drop files or a folder, or choose them.
struct EmptyScreen: View {
    let store: MovieStore
    let size: CGSize
    let over: Bool
    @State private var hovered = false
    var body: some View {
        let page = Theme.page(size.height)
        VStack(spacing: Theme.words) {
            Fan(card: min(210, page * 0.3), spread: over ? .drop : hovered ? .hover : .rest)
                .frame(maxWidth: 560).frame(height: min(300, page * 0.42)).padding(.bottom, 22)
            Text(over ? "Let go" : "Drop your photos and videos").font(Theme.headline(size.width)).tracking(-0.9)
            Text("A whole folder works too").font(Theme.lead).foregroundStyle(Theme.dim).padding(.bottom, 14)
            Button("Choose files") { store.choosing = .media }.buttonStyle(BigStyle())
        }
        .multilineTextAlignment(.center)
        .padding(Theme.edge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .onHover { hovered = $0 }
    }
}
