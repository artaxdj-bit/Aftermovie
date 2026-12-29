import SwiftUI

@main struct MyApp: App {
    @State private var store = MovieStore()
    var body: some Scene {
        Window("Aftermovie", id: "main") {
            RootView(store: store).frame(minWidth: 560, minHeight: 520)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1288, height: 760)
        .commands {
            CommandGroup(after: .appInfo) { LicensesButton() }
            CommandGroup(replacing: .appSettings) {
                Button("Choose Music Folder…") { store.choosing = .music }
                Button("Use Built-In Music") { store.useBuiltInMusic() }
                Button("Choose Model Folder…") { store.choosing = .models }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Movie") { store.newMovie() }.keyboardShortcut("n").disabled(store.screen == .setup || store.screen == .empty)
                Menu("Open Recent") {
                    ForEach(store.recent) { movie in Button(movie.name) { store.add([movie.folder]) } }
                }
                .disabled(store.recent.isEmpty || store.screen == .setup)
                Menu("Move to Trash") {
                    ForEach(store.earlier) { movie in Button("\(movie.name)…") { store.discarding = [movie] } }
                    Divider()
                    Button("All Earlier Movies…") { store.discarding = store.earlier }
                }
                .disabled(store.earlier.isEmpty || store.screen == .setup)
                Button("Add Photos and Videos…") { store.choosing = .media }.keyboardShortcut("o").disabled(store.screen == .setup)
                Button("Save Movie…") { SavePanel.run(store) }.keyboardShortcut("s").disabled(store.screen != .done)
            }
        }
        Window("Licenses", id: "licenses") { LicensesView() }
            .defaultSize(width: 720, height: 640)
            .defaultLaunchBehavior(.suppressed)
            .restorationBehavior(.disabled)
            .commandsRemoved()
    }
}
