import SwiftUI
import Synchronization
import UniformTypeIdentifiers

/// The window: the photo's colours behind, the header, one screen with the chat beside it, the status and what lies over them.
struct RootView: View {
    @Environment(\.dismissWindow) private var dismissWindow
    let store: MovieStore
    @State private var player = MoviePlayer()
    @State private var frames = Frames()
    @State private var over: DropKind?
    @State private var viewed: Photo?
    @State private var landed = 0
    @State private var flights: [Flight] = []
    @State private var keys: Any?
    @Environment(\.accessibilityReduceMotion) private var calm

    var body: some View {
        GeometryReader { window in
            ZStack {
                VStack(spacing: 0) {
                    header
                    middle(window.size)
                    StatusBar(status: store.status, busy: store.isBusy)
                }
                overlays
            }
            .animation(Theme.hover, value: over)
            .background { Ambient(picture: ambient) }
            .onDrop(of: FileDrop.types, delegate: FileDrop(over: $over, accepts: store.screen != .setup) { store.add($0, at: $1) })
        }
        // Inside `ignoresSafeArea`: outside it the space would begin under the title bar.
        .coordinateSpace(.named("window"))
        .ignoresSafeArea()
        .environment(\.frames, frames)
        .font(Theme.text)
        .foregroundStyle(Theme.ink)
        .background(Theme.window)
        .preferredColorScheme(.dark)
        .transaction { if calm { $0.animation = nil; $0.disablesAnimations = true } }
        .background { WindowSetup() }
        .fileImporter(isPresented: choosing, allowedContentTypes: types, allowsMultipleSelection: store.choosing == .media) { [choice = store.choosing] result in
            if case .success(let urls) = result, let choice { store.chose(urls, for: choice) }
        }
        .confirmationDialog(store.discarding.count == 1 ? "Move “\(store.discarding[0].name)” to the Trash?" : "Move \(store.discarding.count) earlier movies to the Trash?",
                            isPresented: Binding { !store.discarding.isEmpty } set: { if !$0 { store.discarding = [] } }) {
            Button("Move to Trash", role: .destructive) { store.discard() }
        } message: { Text("Your photos and videos and the movies you saved stay where they are.") }
        .onChange(of: store.launched) { _, number in number == 0 ? (landed = 0) : fly(number) }
        .onAppear { store.start(); listen() }
        // Licenses goes with it: while any window is open, a click in the Dock does not bring this one back.
        .onDisappear { store.quit(); dismissWindow(id: "licenses") }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in store.findRecent() }
    }

    // MARK: Parts

    @ViewBuilder private var overlays: some View {
        if over == .media, store.screen != .empty {
            Text("Let go to add").font(Theme.drop).tracking(-0.6).frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.overlay).transition(.opacity)
        }
        ForEach(flights) { flight in FlyingPhoto(flight: flight) }
        if let viewed { PhotoViewer(photo: viewed, store: store) { self.viewed = nil }.transition(.opacity) }
        toast
        ConcentricRectangle().stroke(Theme.hot, lineWidth: 8).clipShape(ConcentricRectangle()).opacity(over == .media ? 1 : 0).allowsHitTesting(false)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text(verbatim: "Aftermovie").font(Theme.title).padding(.leading, Theme.lights)
            Spacer()
            if store.screen != .setup, store.screen != .empty {
                Button { store.choosing = .media } label: { HStack(spacing: 7) { Icon(name: .plus); Text("Add") } }.buttonStyle(PillStyle())
                Button { withAnimation(Theme.move) { store.newMovie() } } label: { HStack(spacing: 7) { Icon(name: .film); Text("New movie") } }.buttonStyle(PillStyle())
            }
        }
        .padding(.trailing, 14)
        .frame(height: Theme.header)
    }

    private func middle(_ window: CGSize) -> some View {
        let narrow = window.width <= Theme.narrow, chats = store.screen != .setup && store.screen != .empty
        let height = max(0, window.height - Theme.header - Theme.status), chat = Theme.chat(window.width)
        let room = !chats ? CGSize(width: window.width, height: height)
            : narrow ? CGSize(width: window.width, height: height / 2) : CGSize(width: window.width - chat - Theme.chatGap, height: height)
        let layout = narrow ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        return layout {
            screens(room, window: window, narrow: narrow).frame(width: room.width, height: room.height)
            if narrow {
                if chats { ChatView(store: store, narrow: true, trackOver: over == .track).padding(EdgeInsets(top: 0, leading: 8, bottom: 8, trailing: 8)).frame(height: height / 2) }
            } else {
                ChatView(store: store, narrow: false, trackOver: over == .track).frame(width: chat).padding(.bottom, Theme.chatGap).padding(.trailing, Theme.chatGap)
                    .opacity(chats ? 1 : 0).disabled(!chats).accessibilityHidden(!chats)
            }
        }
        .frame(width: window.width, height: height, alignment: .topLeading)
        .clipped()
        .animation(Theme.move, value: chats)
    }

    private func screens(_ room: CGSize, window: CGSize, narrow: Bool) -> some View {
        ZStack {
            if store.screen == .setup { SetupView(store: store, page: Theme.page(window.height)).transition(.opacity) }
            if store.screen == .empty { EmptyScreen(store: store, size: window, over: over == .media).transition(.opacity) }
            layer(store.screen == .library || store.screen == .picking) { LibraryView(store: store, height: Theme.tileHeight(window.height)) { viewed = $0 } }
            layer(store.screen == .cutting || store.screen == .done) { MovieView(store: store, player: player, size: room, landed: landed, narrow: narrow) }
        }
        .animation(Theme.fade, value: store.screen)
    }

    /// Stays in place while hidden, so photos know where they fly from.
    private func layer(_ shown: Bool, @ViewBuilder _ content: () -> some View) -> some View {
        content().opacity(shown ? 1 : 0).allowsHitTesting(shown).accessibilityHidden(!shown)
    }

    private var toast: some View {
        VStack {
            if let toast = store.toast {
                HStack(spacing: 12) {
                    Text(verbatim: toast.text).font(Theme.toastText)
                    if toast.undo != nil { Button("Undo") { withAnimation(Theme.shift) { store.undo() } }.buttonStyle(.plain).font(Theme.toastAction).foregroundStyle(Theme.undo) }
                }
                .foregroundStyle(Theme.onPaper).padding(.horizontal, 18).padding(.vertical, 10)
                .background(Theme.paper, in: .rect(cornerRadius: Theme.Radius.chat)).shadow(color: .black.opacity(0.4), radius: 15, y: 10)
                .padding(.top, 60).padding(.horizontal, 16)
                .id(toast.id).transition(.opacity.combined(with: .offset(y: -30)))
            }
            Spacer()
        }
        .animation(Theme.toast, value: store.toast?.id)
    }

    /// The colours of what is on the screen: the current shot, the photo that has just landed, the first photo.
    private var ambient: CGImage? {
        switch store.screen {
        case .setup, .empty: return nil
        case .done:
            guard let cut = store.movie?.cut, let i = cut.shots.lastIndex(where: { $0.start <= player.position + 0.001 }) else { return nil }
            return cut.soft.indices.contains(i) ? cut.soft[i] : nil
        case .cutting where landed > 0 && landed <= store.picked.count: return store.picked[landed - 1].soft
        default: return store.photos.first?.soft
        }
    }

    // MARK: Photos on their way to the strip

    private func fly(_ number: Int) {
        guard store.picked.indices.contains(number - 1) else { return }
        guard !calm else { landed = number; return }
        let photo = store.picked[number - 1], count = Double(store.picked.count), strip = frames.strip, width = (strip.width - 2 * (count - 1)) / count
        var from = frames.tiles[photo.id] ?? .zero
        if !frames.grid.intersects(from) || from.isEmpty { from = CGRect(x: frames.grid.minX + frames.grid.width * (Double(number) - 0.5) / count, y: frames.grid.maxY, width: 120, height: 80) }
        let flight = Flight(picture: photo.picture, from: from, to: CGRect(x: strip.minX + Double(number - 1) * (width + 2), y: strip.minY, width: width, height: Theme.strip))
        flights.append(flight)
        Task {
            try? await Task.sleep(for: .seconds(Theme.flightSeconds))
            flights.removeAll { $0.id == flight.id }
            if store.screen == .cutting { landed = max(landed, number) }
        }
    }

    // MARK: Files and keys

    private var choosing: Binding<Bool> { Binding { store.choosing != nil } set: { if !$0 { store.choosing = nil } } }
    private var types: [UTType] {
        switch store.choosing { case .track: [.audio]; case .models, .music: [.folder]; default: [.image, .movie, .folder] }
    }

    /// Space plays unless something is being written; Escape closes the photo.
    private func listen() {
        guard keys == nil else { return }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53, viewed != nil { viewed = nil; return nil }
            let writes = (event.window?.firstResponder as? NSTextView).map { !$0.string.isEmpty } ?? false
            guard event.keyCode == 49, store.screen == .done, !writes, let window = event.window, !(window is NSPanel), window.attachedSheet == nil else { return event }
            player.play(!player.isPlaying)
            return nil
        }
    }
}

private struct Flight: Identifiable { let id = UUID(); let picture: CGImage; let from: CGRect; let to: CGRect }

private struct FlyingPhoto: View {
    let flight: Flight
    @State private var there = false
    var body: some View {
        let box = there ? flight.to : flight.from
        Color.clear.overlay { Image(decorative: flight.picture, scale: 1).resizable().scaledToFill() }
            .frame(width: box.width, height: box.height)
            .clipShape(.rect(cornerRadius: there ? Theme.Radius.slot : Theme.Radius.tile))
            .shadow(color: .black.opacity(0.45), radius: 15, y: 10)
            .position(x: box.midX, y: box.midY)
            .allowsHitTesting(false)
            .transition(.identity)
            .onAppear { withAnimation(Theme.flight) { there = true } }
    }
}

/// The soft colours behind everything; they change slowly.
private struct Ambient: View {
    let picture: CGImage?
    /// Before there are photos.
    private static let first = NSImage(named: "Sunset")?.cgImage(forProposedRect: nil, context: nil, hints: nil).flatMap(MediaPictures.soft)
    var body: some View {
        ZStack {
            if let picture = picture ?? Self.first {
                Image(decorative: picture, scale: 1).resizable().interpolation(.high).padding(-50).opacity(0.5).id(ObjectIdentifier(picture)).transition(.opacity)
            }
            Theme.veil
        }
        .animation(Theme.ambient, value: picture.map { ObjectIdentifier($0) })
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct StatusBar: View {
    let status: Status
    let busy: Bool
    var body: some View {
        HStack(spacing: 10) {
            Bars(busy: busy)
            Text(verbatim: status.text).id(status.text).transition(.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .identity))
            Spacer(minLength: 0)
        }
        .font(Theme.small)
        .padding(.horizontal, 20)
        .frame(height: Theme.status)
        .background(Theme.bar)
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.hot).frame(height: 2)
                .scaleEffect(x: status.progress ?? 0, anchor: .leading)
                .animation(Theme.creep(status.seconds), value: status.progress)
                .opacity(status.progress == nil ? 0 : 1)
                .animation(Theme.barFade, value: status.progress == nil)
        }
        .animation(Theme.toast, value: status.text)
        .accessibilityElement(children: .combine)
    }
}

enum DropKind { case media, track }

/// Files from Finder, pictures and videos from programs that have no files to show, such as Photos: a lone track lights the
/// Music chip, everything else the window.
private struct FileDrop: DropDelegate {
    static let types: [UTType] = [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { UTType($0) ?? UTType(importedAs: $0) }
    @Binding var over: DropKind?
    let accepts: Bool
    let take: ([URL], CGPoint) -> Void
    func validateDrop(info: DropInfo) -> Bool { !info.hasItemsConforming(to: [MovieFile.mark]) }
    func dropEntered(info: DropInfo) {
        guard accepts else { return }
        // The text field being written in would take the file and write its path; it stands aside until the text changes.
        for window in NSApp.windows { (window.firstResponder as? NSTextView)?.unregisterDraggedTypes() }
        // An item provider of a file knows only that it is a file; the drag itself knows its kind.
        let drag = NSPasteboard(name: .drag)
        let tracks = drag.readObjects(forClasses: [NSURL.self], options: [.urlReadingContentsConformToTypes: [UTType.audio.identifier]]) ?? []
        over = !tracks.isEmpty && tracks.count == drag.pasteboardItems?.count ? .track : .media
    }
    func dropExited(info: DropInfo) { over = nil }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .copy) }
    func performDrop(info: DropInfo) -> Bool {
        over = nil
        let files = info.itemProviders(for: [.fileURL]), point = info.location
        // Asked for while the drag is here; a promise comes first, it is the original.
        let promised = NSPasteboard(name: .drag).readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        let coming = promised.compactMap(Self.receive)
        Task {
            var urls: [URL] = []
            for files in coming { for await url in files { urls.append(url) } }
            if coming.isEmpty { for file in files { if let url = await Self.url(file) { urls.append(url) } } }
            take(urls, point)
        }
        return true
    }
    private static func url(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { done in _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) } }
    }
    /// The other program writes its files into a folder of ours, one after another.
    private static func receive(_ promise: NSFilePromiseReceiver) -> AsyncStream<URL>? {
        guard let folder = try? MediaImport.folderForHanded() else { return nil }
        let (files, came) = AsyncStream.makeStream(of: URL.self), queue = OperationQueue(), left = Mutex(0)
        queue.maxConcurrentOperationCount = 1
        queue.isSuspended = true
        promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: queue) { @Sendable url, error in
            if error == nil { came.yield(url) }
            if left.withLock({ $0 -= 1; return $0 <= 0 }) { came.finish() }
        }
        left.withLock { $0 = promise.fileNames.count }
        queue.isSuspended = false
        return files
    }
}

/// The real window buttons, in the middle of the 52-point header.
private struct WindowSetup: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            guard let window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.titlebarSeparatorStyle = .none
            window.toolbar = NSToolbar()
            window.toolbarStyle = .unified
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {}
}
