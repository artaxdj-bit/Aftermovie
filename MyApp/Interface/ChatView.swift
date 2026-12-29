import SwiftUI

/// The chat: what was asked and answered, the films as cards, the style picker and the line to write in.
struct ChatView: View {
    let store: MovieStore
    let narrow: Bool
    let trackOver: Bool
    @State private var text = ""
    @State private var overSend = false
    @FocusState private var writing: Bool

    var body: some View {
        VStack(spacing: 0) {
            list
            if store.picksStyle { StylePicker(store: store, narrow: narrow).transition(.opacity.combined(with: .offset(y: 20))) }
            box
        }
        .background(Theme.glass, in: .rect(cornerRadius: Theme.Radius.chat))
        .overlay { RoundedRectangle(cornerRadius: Theme.Radius.chat).strokeBorder(Theme.line) }
        .overlay(alignment: .top) { RoundedRectangle(cornerRadius: Theme.Radius.chat).strokeBorder(.white.opacity(0.22)).mask(alignment: .top) { Rectangle().frame(height: 1) } }
        .clipShape(.rect(cornerRadius: Theme.Radius.chat))
        .animation(Theme.rise, value: store.picksStyle)
    }

    private var list: some View {
        ScrollViewReader { scroll in
            GeometryReader { room in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.gap) {
                        ForEach(store.messages) { message in
                            row(message, width: room.size.width - Theme.chatPadding.leading - Theme.chatPadding.trailing).transition(.opacity.combined(with: .offset(y: 16)).combined(with: .scale(scale: 0.94)))
                        }
                        if let live = store.live {
                            HStack(spacing: 9) { Bars(busy: true); Text(verbatim: live) }.modifier(Bubble(mine: false)).id("live").transition(.opacity.combined(with: .offset(y: 16)))
                        }
                        Color.clear.frame(height: 0).id("end")
                    }
                    .padding(Theme.chatPadding)
                    .frame(minHeight: room.size.height, alignment: .bottom)
                    .animation(Theme.bubble, value: store.messages.count)
                    .animation(Theme.bubble, value: store.live)
                }
                .scrollIndicators(.never)
                .defaultScrollAnchor(.bottom)
                .onChange(of: room.size.height) { scroll.scrollTo("end", anchor: .bottom) }
                .onChange(of: store.messages.count + (store.live == nil ? 0 : 1) + (store.picksStyle ? 1 : 0)) {
                    withAnimation(Theme.bubble) { scroll.scrollTo("end", anchor: .bottom) }
                }
            }
        }
    }

    @ViewBuilder private func row(_ message: Message, width: Double) -> some View {
        switch message.kind {
        case .user(let text):
            Text(verbatim: text).textSelection(.enabled).modifier(Bubble(mine: true)).frame(maxWidth: width * 0.88, alignment: .trailing).frame(maxWidth: .infinity, alignment: .trailing)
        case .app(let text):
            Text(verbatim: text).textSelection(.enabled).modifier(Bubble(mine: false)).frame(maxWidth: width * 0.88, alignment: .leading)
        case .movie(let film): MovieCard(film: film, current: store.movie === film && store.screen == .done) { store.open(film) }.frame(width: width * 0.88)
        case .suggestions(let list):
            Flow { ForEach(list) { item in Button { store.send(item.title, request: item.request) } label: { Text(verbatim: item.title) }.buttonStyle(ChipStyle()) } }
        }
    }

    private var box: some View {
        VStack(spacing: 0) {
            TextField("", text: $text, prompt: Text(store.screen == .done ? "Describe a new movie" : "Describe your movie").foregroundStyle(Theme.placeholder), axis: .vertical)
                .textFieldStyle(.plain).font(Theme.input).lineLimit(1...4).focused($writing)
                .padding(Theme.inputPadding)
                .onSubmit(send)
                .accessibilityLabel(Text("Describe your movie"))
            HStack(spacing: 6) {
                Button { store.picksStyle.toggle() } label: { HStack(spacing: 7) { Icon(name: .style, size: 15); Text("Style") } }
                    .buttonStyle(ChipStyle(on: store.picksStyle))
                Button { store.choosing = .track } label: {
                    HStack(spacing: 7) {
                        Icon(name: .music, size: 15)
                        if let track = store.track { Text(verbatim: track).lineLimit(1).truncationMode(.tail).frame(maxWidth: 104).fixedSize(horizontal: true, vertical: false) } else { Text("Music") }
                    }
                }
                .buttonStyle(ChipStyle(on: store.track != nil, hot: trackOver))
                .phaseAnimator(store.track == nil ? [1] : [1, 0.94, 1.05], trigger: store.track) { $0.scaleEffect($1) } animation: { _ in Theme.pop }
                if store.track != nil {
                    Button { store.removeTrack() } label: { Icon(name: .cross, size: 10).frame(width: 30, height: 36).contentShape(.rect) }
                        .buttonStyle(.plain).accessibilityLabel(Text("Remove track"))
                }
                Spacer(minLength: 0)
                Button(action: send) { Icon(name: .send, size: 17).foregroundStyle(Theme.onHot).frame(width: 40, height: 40).background(Theme.hot, in: .circle).contentShape(.circle) }
                    .buttonStyle(.plain).accessibilityLabel(Text("Send"))
                    .scaleEffect(overSend ? 1.08 : 1).animation(Theme.press, value: overSend).onHover { overSend = $0 }
            }
        }
        .padding(EdgeInsets(top: 0, leading: 6, bottom: 6, trailing: 6))
        .background(.white.opacity(0.1), in: .rect(cornerRadius: Theme.Radius.box))
        .overlay { RoundedRectangle(cornerRadius: Theme.Radius.box).strokeBorder(writing ? .white.opacity(0.65) : Theme.line, lineWidth: writing ? 2 : 1) }
        .padding(EdgeInsets(top: Theme.gap, leading: Theme.boxGap, bottom: Theme.boxGap, trailing: Theme.boxGap))
    }

    /// Without words: the first press opens the styles, the next one creates.
    private func send() {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { if store.send(text) { text = "" }; return }
        if store.picksStyle { store.create() } else { writing = true }
    }
}

private struct Bubble: ViewModifier {
    let mine: Bool
    func body(content: Content) -> some View {
        content
            .lineHeight(Theme.lines)
            .foregroundStyle(mine ? Theme.onPaper : Theme.ink)
            .padding(.horizontal, 14).padding(.vertical, 9)
            .background(mine ? .white : .white.opacity(0.11), in: UnevenRoundedRectangle(topLeadingRadius: Theme.Radius.bubble, bottomLeadingRadius: mine ? Theme.Radius.bubble : 6, bottomTrailingRadius: mine ? 6 : Theme.Radius.bubble, topTrailingRadius: Theme.Radius.bubble))
    }
}

/// A finished film in the chat.
struct MovieCard: View {
    let film: Movie
    let current: Bool
    let open: () -> Void
    @State private var over = false
    var body: some View {
        Button(action: open) {
            Color.clear.aspectRatio(16 / 9, contentMode: .fit)
                .overlay { if let poster = film.cut.poster { Image(decorative: poster, scale: 1).resizable().scaledToFill() } }
                .background(Theme.screen)
                .overlay(alignment: .bottom) {
                    Text(verbatim: "\(film.style), \(Movie.clock(film.cut.seconds))").font(Theme.strong)
                        .padding(EdgeInsets(top: 22, leading: 12, bottom: 8, trailing: 12)).frame(maxWidth: .infinity, alignment: .leading)
                        .background(LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .top, endPoint: .bottom))
                }
                .clipShape(.rect(cornerRadius: Theme.Radius.movie))
                .overlay { RoundedRectangle(cornerRadius: Theme.Radius.movie + (current ? 3 : 1)).strokeBorder(current ? .white : Theme.line, lineWidth: current ? 3 : 1).padding(current ? -3 : -1) }
                .contentShape(.rect(cornerRadius: Theme.Radius.movie))
        }
        .buttonStyle(.plain)
        .scaleEffect(over ? 1.03 : 1)
        .animation(Theme.touch, value: over)
        .onHover { over = $0 }
    }
}
