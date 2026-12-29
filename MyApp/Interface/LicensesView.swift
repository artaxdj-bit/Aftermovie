import SwiftUI

/// The models the app downloads, with their licenses, and the license texts of everything that comes inside the app.
struct LicensesView: View {
    private let texts = Bundle.main.url(forResource: "Licenses", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.words) {
                Text("Downloaded models").font(Theme.title)
                ForEach(DownloadedModel.all) { row($0) }
                Text("Inside the app").font(Theme.title).padding(.top, Theme.edge)
                Text(verbatim: texts).font(Theme.legal).foregroundStyle(Theme.dim).textSelection(.enabled)
            }
            .padding(Theme.edge)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Theme.small)
        .foregroundStyle(Theme.ink)
        .tint(Theme.ink)
        .background(Theme.window)
        .preferredColorScheme(.dark)
    }

    private func row(_ model: DownloadedModel) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(model.name), \(model.author)")
            HStack(spacing: Theme.gap) {
                Link(destination: model.license) { Text(verbatim: model.licenseName).underline() }
                Link(destination: model.page) { Text("Page").underline() }
            }
            .foregroundStyle(Theme.dim)
        }
    }
}

/// The menu item that opens the licenses.
struct LicensesButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Button("Licenses") { openWindow(id: "licenses") } }
}
