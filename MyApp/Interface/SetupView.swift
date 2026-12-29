import SwiftUI

/// First launch: the models are on their way to this Mac. One screen for every state of the download.
struct SetupView: View {
    let store: MovieStore
    let page: Double
    @Environment(\.openWindow) private var openWindow
    @State private var details = false
    var body: some View {
        let setup = store.setup, share = setup.size > 0 ? Double(setup.received) / Double(setup.size) : 0
        ScrollView {
            VStack(spacing: Theme.words) {
                Fan(card: min(160, page * 0.22), lit: Int(share * 5)).frame(maxWidth: 560).frame(height: min(230, page * 0.3)).padding(.bottom, 14)
                Text(title(setup.state)).font(Theme.headline(1000)).tracking(-0.9)
                Text(lead(setup)).font(Theme.lead).lineHeight(Theme.lines).foregroundStyle(Theme.dim).frame(maxWidth: 325).padding(.bottom, 6)
                if let memory = setup.memory, setup.state == .idle {
                    Text("This Mac has \(memory) GB of memory. Movies need 24 GB: they may be slow here or not work at all.").lineHeight(Theme.lines).frame(maxWidth: 470).padding(.bottom, 6)
                }
                bar(share, moving: setup.state == .running || setup.state == .checking || setup.state == .done).opacity(setup.state == .idle ? 0 : 1)
                Text(count(setup)).font(Theme.text.monospacedDigit()).padding(.bottom, 8)
                Button(button(setup.state)) { withAnimation(Theme.shift) { store.continueSetup() } }
                    .buttonStyle(BigStyle(soft: setup.state == .running || setup.state == .checking))
                if setup.state == .idle {
                    Button { openWindow(id: "licenses") } label: {
                        Text("By downloading, you accept the \(Text("model licenses").foregroundStyle(Theme.ink))").contentShape(.rect)
                    }
                    .buttonStyle(.plain).font(Theme.small).foregroundStyle(Theme.dim).padding(.top, 6)
                }
                VStack(spacing: 4) {
                    Button { withAnimation(Theme.shift) { details.toggle() } } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrowtriangle.right.fill").font(Theme.mark).rotationEffect(.degrees(details ? 90 : 0))
                            Text("What is downloaded")
                        }
                        .padding(6).contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    if details {
                        Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 6) {
                            ForEach(setup.rows) { row in
                                GridRow {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(purpose(row))
                                        Text("[Page](\(row.page.absoluteString)) · [License](\(row.license.absoluteString))")
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(row.received >= row.size ? "Done" : "\(Setup.gigabytes(row.received)) of \(Setup.gigabytes(row.size)) GB")
                                        .monospacedDigit().gridColumnAlignment(.trailing)
                                }
                            }
                        }
                        .multilineTextAlignment(.leading)
                    }
                }
                .font(Theme.small).foregroundStyle(Theme.dim).frame(maxWidth: 420).padding(.top, 6)
            }
            .tint(Theme.ink)
            .multilineTextAlignment(.center)
            .padding(Theme.edge)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .defaultScrollAnchor(.center, for: .alignment)
    }

    private func purpose(_ row: Setup.Row) -> LocalizedStringKey {
        row.id == DownloadedModel.director.id ? "\(row.name), comes up with the movie"
            : row.id == DownloadedModel.captions.id ? "\(row.name), looks at your photos" : "\(row.name), tells the scenes apart"
    }

    private func bar(_ share: Double, moving: Bool) -> some View {
        Capsule().fill(.white.opacity(0.16))
            .overlay(alignment: .leading) { GeometryReader { box in Capsule().fill(moving ? Theme.hot : Theme.still).frame(width: box.size.width * share) } }
            .clipShape(.capsule)
            .frame(maxWidth: 420).frame(height: 8)
            .accessibilityElement().accessibilityLabel("Download").accessibilityValue(share.formatted(.percent.precision(.fractionLength(0))))
    }

    private func title(_ state: ModelDownload.State) -> LocalizedStringKey {
        switch state {
        case .idle: "Set up Aftermovie"
        case .running, .checking: "Downloading"
        case .paused: "Download paused"
        case .offline: "No internet connection"
        case .serverSilent: "The server is not responding"
        case .noSpace: "Not enough space"
        case .notThere: "The files are not available"
        case .damaged: "A file came damaged"
        case .done: "All set"
        }
    }

    private func lead(_ setup: Setup) -> LocalizedStringKey {
        switch setup.state {
        case .idle: "Aftermovie makes your movies right on this Mac, so your photos never leave it. To do that, it downloads its models once."
        case .running, .checking: "You only do this once. If you quit, the download continues where it stopped."
        case .paused: "What is already downloaded is kept."
        case .offline: "What is already downloaded is kept. The download continues by itself when you are back online."
        case .serverSilent: "What is already downloaded is kept. The download continues by itself when the server answers."
        case .noSpace(let bytes): "Free up \(Setup.gigabytes(max(bytes, 100_000_000))) GB on this Mac and try again."
        case .notThere: "The server refuses to give them. Try again later or get a newer version of Aftermovie. What is already downloaded is kept."
        case .damaged: "It came damaged twice in a row. Check your internet connection and try again. Everything else is kept."
        case .done: "Everything is on your Mac. You can work without the internet now."
        }
    }

    private func count(_ setup: Setup) -> LocalizedStringKey {
        let size = Setup.gigabytes(setup.size), received = Setup.gigabytes(setup.received)
        switch setup.state {
        case .idle: return "\(size) GB to download"
        case .running:
            guard let minutes = setup.minutes else { return "\(received) of \(size) GB" }
            if minutes > 90 { return "\(received) of \(size) GB. About \(Int((Double(minutes) / 60).rounded())) hours left" }
            return minutes > 1 ? "\(received) of \(size) GB. About \(minutes) minutes left" : "\(received) of \(size) GB. Less than a minute left"
        case .checking: return "\(received) of \(size) GB. Checking the files"
        case .offline: return "\(received) of \(size) GB. Waiting for the connection"
        case .serverSilent: return "\(received) of \(size) GB. Waiting for the server"
        case .paused, .noSpace, .notThere, .damaged: return "\(received) of \(size) GB"
        case .done: return "\(size) GB downloaded"
        }
    }

    private func button(_ state: ModelDownload.State) -> LocalizedStringKey {
        switch state {
        case .idle: "Download"
        case .running, .checking: "Pause"
        case .paused: "Resume"
        case .offline, .serverSilent, .noSpace, .notThere, .damaged: "Try Again"
        case .done: "Start"
        }
    }
}
