import CoreGraphics
import Foundation
import Observation
import UniformTypeIdentifiers

/// The one layer between the screens and the brains: what is going on, the photos, the chat and the versions of the film.
/// The screens read it and call its actions; it calls `ProjectAnalysisModel` and knows nothing about views.
@MainActor @Observable final class MovieStore {
    enum Screen { case setup, empty, library, picking, cutting, done }
    /// What a file panel is asked for.
    enum Choice { case media, track, models, music }

    private(set) var screen = Screen.empty
    private(set) var photos: [Photo] = []
    private(set) var messages: [Message] = []
    /// The bubble that tells how far the film is.
    private(set) var live: String?
    private(set) var toast: Toast?
    private(set) var movie: Movie?
    /// Style of the next film; the picker is part of the chat.
    var style = Style.all[0]
    var picksStyle = false
    var choosing: Choice?
    /// Name of the user's own track.
    private(set) var track: String?
    /// Where the last files were dropped, in the window; nil: chosen in a panel.
    private(set) var dropPoint: CGPoint?
    /// The film being put together: its photos in order, how many are on their way to the strip, the style once it is known.
    private(set) var picked: [Photo] = []
    private(set) var launched = 0
    private(set) var pickedStyle: String?
    private(set) var syncing = false
    /// The shot that is being removed.
    private(set) var removing: Int?

    /// Films made earlier, the latest first.
    private(set) var recent: [RecentMovie] = []
    /// Projects of the app's own other than the one in the window; those the user asked to throw away wait for a confirmation.
    private(set) var earlier: [RecentMovie] = []
    var discarding: [RecentMovie] = []

    private var busy: Status?
    private var ready = false
    private let model = ProjectAnalysisModel()
    private let download = ModelDownload()
    /// The request that waits for the analysis or for the film before it to stop.
    private var request: String?
    private var lastRequest = ""
    /// The photos were already prepared anew for this request.
    private var refreshed = false
    private enum TrackChange { case use(URL), remove }
    private var trackChange: TrackChange?
    /// One queue: a track, the analysis and a film never run at the same time.
    private var working: Task<Void, Never>?
    /// The movie the user left lets go of its project; the next one waits for it.
    private var closing: Task<Void, Never>?
    /// The tallest tile (150 pt) on a Retina display, stretched to 1.45 to fill its line and a little more under the pointer.
    private static let tilePixels = 464
    private var importing = 0
    /// Grows with every new movie: files on their way into an earlier one stop.
    private var epoch = 0

    var status: Status {
        if let busy { return busy }
        let text = switch screen {
        case .setup: String(localized: "First launch")
        case .empty: String(localized: "Waiting for photos and videos")
        case .done: String(localized: "Your movie is ready")
        default: ready ? String(localized: "All set, tell me what you want") : String(localized: "Looking through your photos")
        }
        return Status(text: text)
    }
    var isBusy: Bool { busy != nil }
    var isMaking: Bool { screen == .picking || screen == .cutting }

    // MARK: Start

    func start() {
        checkModels()
        findRecent()
        MediaImport.dropHanded()
        Task { [weak self, model] in for await rows in Observations({ (model.rows, model.completedCount, model.preparedSourceCount) }) { self?.show(rows.0) } }
        Task {
            await MusicLibraryState.shared.prepare()
            await ProjectFolders.dropPreparedFrames(except: model.projectURL)
        }
    }

    private func checkModels() {
        let absent = DownloadedModel.all.filter { $0.location == nil }, installed = absent.isEmpty
        // The ones downloaded earlier count in the size and the progress.
        let missing = DownloadedModel.all.filter { model in absent.contains { $0.id == model.id } || FileManager.default.fileExists(atPath: model.folder.path) }
        if installed { if ModelDownload.hasRoom { model.preloadModels() } } else { download.prepare(missing) }
        if screen == .setup || screen == .empty { screen = installed ? .empty : .setup }
    }

    // MARK: First launch

    var setup: Setup {
        let memory = Int(ProcessInfo.processInfo.physicalMemory)
        return Setup(state: download.state, received: download.got, size: download.total, minutes: download.minutesLeft,
                     rows: download.models.map { .init(id: $0.id, name: $0.name, received: download.received[$0.id] ?? 0, size: $0.size, page: $0.page, license: $0.license) },
                     memory: memory < DownloadedModel.memory ? Int((Double(memory) / 1_073_741_824).rounded()) : nil)
    }

    /// The one button of the first launch.
    func continueSetup() {
        switch download.state {
        case .running, .checking: download.pause()
        case .done: checkModels()
        case .idle, .paused, .noSpace, .notThere, .damaged: download.start()
        case .offline, .serverSilent:
            download.start()
            Task {
                try? await Task.sleep(for: .seconds(2))
                if download.state == .offline { say(toast: String(localized: "Still offline")) }
            }
        }
    }

    func quit() { model.endEditingSession() }

    /// The list of Open Recent follows the disk.
    func findRecent() {
        Task {
            recent = await model.projectsWithFilms().map { RecentMovie(folder: $0.folder, name: $0.name) }
            earlier = await model.earlierProjects().map { RecentMovie(folder: $0, name: $0.lastPathComponent) }.sorted { $0.name > $1.name }
        }
    }

    /// The confirmed ones go to the Trash; the movie in the window stays.
    func discard() {
        let chosen = Set(discarding.map(\.folder))
        discarding = []
        Task {
            let done = await ProjectFolders.moveToTrash(await model.earlierProjects().filter(chosen.contains))
            say(toast: done ? String(localized: "Moved to the Trash") : String(localized: "I could not move everything to the Trash"))
            findRecent()
        }
    }

    /// The answer of a file panel.
    func chose(_ urls: [URL], for choice: Choice) {
        guard let url = urls.first else { return }
        switch choice {
        case .media: add(urls)
        case .track: use(track: url)
        case .models:
            let before = download.models.count
            DownloadedModel.keep(url)
            checkModels()
            if screen == .setup { if download.models.count == before { say(toast: String(localized: "The models are not in this folder")) } }
            else if download.state != .done { download.stop() }
        case .music:
            do { try MusicLibraryState.shared.use(url) } catch { say(toast: String(localized: "I could not open this folder")) }
        }
    }

    func useBuiltInMusic() { MusicLibraryState.shared.useBuiltIn() }

    // MARK: Photos

    func add(_ urls: [URL], at point: CGPoint? = nil) {
        guard screen != .setup else { return say(toast: String(localized: "Finish the setup first")) }
        guard !urls.isEmpty else { return say(toast: String(localized: "I could not open these files")) }
        let audio = urls.filter { UTType(filenameExtension: $0.pathExtension)?.conforms(to: .audio) == true }
        let media = urls.filter { !audio.contains($0) }
        if let track = audio.first {
            guard !photos.isEmpty || !media.isEmpty else { return say(toast: String(localized: "Drop your photos and videos first")) }
            use(track: track)
        }
        guard !media.isEmpty else { return }
        let closing = closing, epoch = epoch
        importing += 1
        busy = busy ?? Status(text: String(localized: "Adding files"))
        // In the sandbox a chosen folder opens its files only while it is held: until every file has a bookmark of its own.
        let chosen = media.map { SourceAccess.access($0) }
        Task {
            defer { withExtendedLifetime(chosen) {} }
            await closing?.value
            await take(media, at: point, epoch: epoch)
            importing -= 1
            if importing == 0, working == nil { busy = nil }
        }
    }

    /// `epoch`: the movie the files were added to.
    private func take(_ urls: [URL], at point: CGPoint?, epoch added: Int) async {
        var added = added
        guard added == epoch else { return }
        if let project = urls.first(where: { FileManager.default.fileExists(atPath: $0.appendingPathComponent("project.json").path) }) {
            // The movie in the window goes only for one that opens.
            let opens = await ProjectFolders.opens(project)
            guard added == epoch else { return }
            guard opens else { return say(toast: String(localized: "I could not open this folder")) }
            newMovie()
            added = epoch
            await closing?.value
            guard added == epoch else { return }
            model.openProject(at: project)
            guard model.projectURL != nil else { return say(toast: String(localized: "I could not open this folder")) }
            findRecent()
            track = model.ownTrack.map { URL(fileURLWithPath: $0.sourcePath).deletingPathExtension().lastPathComponent }
            await model.refreshSourceAvailability()
            guard added == epoch else { return }
            if !model.missingMedia.isEmpty, model.missingMedia.count == model.storedMedia.count, model.pendingMedia.isEmpty { return await showAlone(added) }
            // All of them were taken out before the movie was left: it starts with them again.
            let paths = Set(model.storedMedia.map { ProjectStorage.canonicalPath($0.sourcePath) } + model.pendingMedia.map { ProjectStorage.canonicalPath($0.path) })
            if paths.isSubset(of: model.excludedPaths) { model.exclude(paths, false) }
        } else {
            var files = await MediaImport.files(in: urls)
            guard added == epoch else { return }
            guard !files.isEmpty else { return say(toast: String(localized: "No photos or videos here")) }
            let limit = ProjectAnalysisModel.mediaLimit
            guard Set(files.map { ProjectStorage.canonicalPath($0.path) }).union(photos.map(\.id)).count <= limit else {
                return say(toast: String(localized: "Too many for one movie. I can take up to \(limit) photos and videos"))
            }
            if model.projectURL == nil { model.startOwnProject() }
            if let project = model.projectURL { files = await MediaImport.adopt(files, in: project) }
            guard added == epoch else { return }
            model.exclude(Set(files.map { ProjectStorage.canonicalPath($0.path) }), false)
            _ = try? await model.register(files)
            guard added == epoch else { return }
        }
        guard !hidden().isEmpty else {
            if photos.isEmpty { newMovie(); return say(toast: String(localized: "I could not open these files")) }
            return say(toast: String(localized: "These photos are already here"))
        }
        // The film in the making knows nothing of the new photos: it starts over with them.
        if isMaking {
            model.cancelMontage()
            request = request ?? lastRequest
            live = nil
            say(String(localized: "New photos! I will look through them and start this movie over"))
        }
        await show(from: point, epoch: added)
    }

    /// The materials of the project that are not in the window, without those the user took out.
    private func hidden() -> [(path: String, access: SourceAccess.Reference?, mediaID: UUID?)] {
        let shown = Set(photos.map(\.id))
        var materials: [(path: String, access: SourceAccess.Reference?, mediaID: UUID?)] = model.storedMedia.map { (ProjectStorage.canonicalPath($0.sourcePath), $0.sourceAccess, $0.mediaId) }
        materials += model.pendingMedia.map { (ProjectStorage.canonicalPath($0.path), $0.sourceAccess, nil) }
        return materials.filter { !shown.contains($0.path) && !model.excludedPaths.contains($0.path) }
    }

    /// Puts them into the window, forty at a time.
    private func show(from point: CGPoint?, epoch added: Int) async {
        let materials = hidden()
        dropPoint = point
        ready = false
        for start in stride(from: 0, to: materials.count, by: 40) {
            let part = Array(materials[start..<min(start + 40, materials.count)])
            let pictures = await MediaPictures.pictures(of: part.map { (URL(fileURLWithPath: $0.path), $0.access) }, maxPixel: 720, maxHeight: Self.tilePixels)
            guard added == epoch else { return }
            // Files dropped a moment ago may have come with others already.
            let shown = Set(photos.map(\.id))
            photos += part.enumerated().compactMap { i, item in
                shown.contains(item.path) ? nil : pictures[i].map { picture in
                    let photo = Photo(id: item.path, picture: picture, place: i)
                    photo.mediaID = item.mediaID
                    if item.mediaID != nil { photo.mark = .seen }
                    return photo
                }
            }
            if start == 0 { greet() }
            work()
        }
    }

    private func greet() {
        picked = []; photos.forEach { $0.chosen = nil }
        screen = .library
        if messages.isEmpty {
            say(String(localized: "Looking through your photos. Tell me meanwhile, what movie do you want?"))
            if let revision = model.savedMontage { Task { await showSaved(revision) } }
        }
        suggest([String(localized: "Upbeat, 15 seconds"), String(localized: "Slow, about the two of us"), String(localized: "The story of our trip")])
    }

    /// An opened project none of whose photos are on this Mac: its film can still be watched and saved.
    private func showAlone(_ added: Int) async {
        let saved = model.savedMontage, film: Movie? = if let saved { await film(of: saved) } else { nil }
        guard added == epoch else { return }
        guard let film else { newMovie(); return say(toast: String(localized: "The photos of this movie are not on this Mac")) }
        messages = [Message(kind: .movie(film))]
        say(String(localized: "The photos of this movie are not on this Mac. You can watch it and save it, but not make another one"))
        movie = film
        screen = .done
    }

    /// The film an opened project already has.
    private func showSaved(_ revision: ProjectStorage.SavedMontageRevision) async {
        guard let film = await film(of: revision), model.savedMontage?.manifest.revisionID == revision.manifest.revisionID else { return }
        messages.insert(Message(kind: .movie(film)), at: min(1, messages.count))
    }

    func remove(_ photo: Photo) {
        guard !isMaking, let index = photos.firstIndex(where: { $0.id == photo.id }) else { return }
        photos.remove(at: index)
        model.exclude([photo.id])
        guard !photos.isEmpty else { return newMovie() }
        say(toast: String(localized: "Removed. The file itself is untouched")) { [weak self] in
            guard let self, !photos.contains(where: { $0.id == photo.id }) else { return }
            photos.insert(photo, at: min(index, photos.count))
            model.exclude([photo.id], false)
        }
    }

    /// The photo as large as the window needs it.
    func large(_ photo: Photo) async -> CGImage {
        let access = model.storedMedia.first { $0.mediaId == photo.mediaID }?.sourceAccess
            ?? model.pendingMedia.first { ProjectStorage.canonicalPath($0.path) == photo.id }?.sourceAccess
        return await MediaPictures.picture(of: URL(fileURLWithPath: photo.id), access: access, maxPixel: 2400)?.image ?? photo.picture
    }

    private func show(_ rows: [MediaAnalysisRun.Row]) {
        guard !rows.isEmpty, model.isRunning else { return }
        let known = Dictionary(photos.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for row in rows {
            guard let photo = known[ProjectStorage.canonicalPath(row.url.path)] else { continue }
            photo.mediaID = row.id
            switch row.status {
            case .waiting, .failed: break
            case .analyzing: if photo.mark == .waiting { photo.mark = .now }
            case .analyzed, .complete: if photo.mark != .seen { photo.mark = .seen }
            }
        }
        // Most of the time goes to the photos themselves; preparing them for the cut is the rest.
        let looked = Double(model.completedCount) / Double(rows.count)
        let prepared = model.preparationSourceTotal > 0 && looked == 1 ? Double(model.preparedSourceCount) / Double(model.preparationSourceTotal) : 0.0
        // Between the two the captions of long videos give no count: the bar creeps on by itself.
        let waits = looked == 1 && prepared == 0
        busy = Status(text: String(localized: "Looking through your photos"), progress: waits ? 0.84 : looked == 1 ? 0.84 + prepared * 0.16 : max(0.02, looked * 0.7), seconds: waits ? 90 : 0.4)
    }

    // MARK: Chat

    private func say(_ text: String) { messages.append(Message(kind: .app(text))) }
    func say(toast text: String, undo: (() -> Void)? = nil) {
        let shown = Toast(text: text, undo: undo)
        toast = shown
        Task {
            try? await Task.sleep(for: .seconds(4.2))
            if toast?.id == shown.id { toast = nil }
        }
    }
    func undo() { toast?.undo?(); toast = nil }
    private func suggest(_ titles: [String]) { suggest(titles.map { Message.Suggestion(title: $0) }) }
    private func suggest(_ list: [Message.Suggestion]) { dropSuggestions(); messages.append(Message(kind: .suggestions(list))) }
    private func dropSuggestions() { messages.removeAll { if case .suggestions = $0.kind { true } else { false } } }

    /// False: the text is not taken and stays where it was written.
    @discardableResult
    func send(_ text: String, request: String? = nil) -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines), most = GemmaDirectorRuntime.promptLimit
        guard !text.isEmpty else { return false }
        guard text.count <= most else {
            say(String(localized: "This is too long for me: \(text.count) characters. I can read up to \(most)"))
            return false
        }
        dropSuggestions()
        picksStyle = false
        messages.append(Message(kind: .user(text)))
        if screen == .done, request == nil, Self.removesShot(text) {
            say(String(localized: "To remove a shot, stop on it and press Remove shot"))
            return true
        }
        make(request ?? text)
        return true
    }

    /// «Remove this photo», «удали второй кадр»: a word for removing and a word for a shot, or hardly any words at all. «Remove
    /// the sad mood, make it fun» asks for another film.
    static func removesShot(_ text: String) -> Bool {
        func has(_ pattern: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
        let words = text.split(separator: " ").count
        return has(#"^(remove|delete|cut out)\b|\b(убер|убра|удали)"#)
            && (words <= 2 || words == 3 && has(#"\b(this|that|it|это\w*)\b"#) || has(#"\b(shots?|frames?|clips?|photos?|pictures?|videos?)\b|\b(кадр|фот|снимок|снимк|видео|клип)"#))
    }

    /// Create: a film in the chosen style without words.
    func create() {
        dropSuggestions()
        picksStyle = false
        messages.append(Message(kind: .user(style.id == nil ? String(localized: "Surprise me") : String(localized: "\(style.title) style"))))
        make("")
    }

    private func make(_ text: String) {
        request = text
        refreshed = false
        if isMaking { model.cancelMontage(); live = nil; toLibrary() }
        if ready { begin() } else if !photos.isEmpty { say(String(localized: "I will start as soon as I have seen everything")) }
        work()
    }

    private func begin() {
        screen = .picking
        live = String(localized: "Coming up with a story")
        busy = Status(text: live!, progress: 0.18, seconds: 25)
        picked = []; launched = 0; syncing = false; pickedStyle = nil
    }

    // MARK: Track

    func use(track url: URL) {
        guard !isMaking else { return say(toast: String(localized: "Wait until the movie is done")) }
        track = url.deletingPathExtension().lastPathComponent
        trackChange = .use(url)
        if screen == .done {
            say(String(localized: "I will use “\(track!)” in the next movie"))
            suggest([.init(title: String(localized: "Make it again with this music"), request: lastRequest)])
        }
        work()
    }

    func removeTrack() {
        guard !isMaking else { return say(toast: String(localized: "Wait until the movie is done")) }
        track = nil
        trackChange = .remove
        work()
    }

    // MARK: Work

    private func work() {
        guard working == nil else { return }
        working = Task {
            // A covered window must not slow the work down.
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Making a movie")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            while !Task.isCancelled, await next() {}
            guard !Task.isCancelled else { return }
            working = nil
            if importing == 0 { busy = nil }
        }
    }

    /// The next piece of work; false when nothing is left.
    private func next() async -> Bool {
        await model.jobsFinished()
        await model.montageFinished()
        guard !Task.isCancelled, model.projectURL != nil else { return false }
        if let change = trackChange {
            trackChange = nil
            model.clearError()
            switch change {
            case .use(let url): model.chooseMusicTrack(url)
            case .remove: model.clearMusicTrack()
            }
            await model.jobsFinished()
            guard !Task.isCancelled else { return false }
            if model.errorMessage != nil {
                track = nil
                // The chat has already promised it for the next movie.
                if screen == .done { dropSuggestions() }
                say(String(localized: "I could not use this track"))
            }
            return true
        }
        let changes = await model.dropMissing()
        guard !Task.isCancelled else { return false }
        photos.removeAll { photo in photo.mediaID.map { changes.gone[$0] != nil || changes.away[$0] != nil } ?? false }
        func names(_ files: [UUID: String]) -> [String] {
            files.values.filter { !model.excludedPaths.contains(ProjectStorage.canonicalPath($0)) }.map { ($0 as NSString).lastPathComponent }.sorted()
        }
        let gone = names(changes.gone), away = names(changes.away)
        if !gone.isEmpty {
            say(gone.count <= 3 ? String(localized: "Skipped, no longer on this Mac: \(gone.formatted(.list(type: .and)))")
                : String(localized: "Skipped \(gone.count) files that are no longer on this Mac"))
        }
        if !away.isEmpty {
            say(away.count <= 3 ? String(localized: "Left out until you connect their disk: \(away.formatted(.list(type: .and)))")
                : String(localized: "Left out \(away.count) files until you connect their disk"))
        }
        if model.missingMedia.isEmpty, !changes.back.isEmpty || photos.isEmpty, !hidden().isEmpty {
            await show(from: nil, epoch: epoch)
            guard !Task.isCancelled else { return false }
            if request != nil { dropSuggestions() }
        }
        guard model.missingMedia.isEmpty else {
            if request != nil { say(String(localized: "These photos are not on this Mac any more. If they are on a disk, connect it and try again")) }
            request = nil
            if isMaking { live = nil; toLibrary() }
            return false
        }
        await model.updateUnanalyzed()
        guard !Task.isCancelled else { return false }
        guard model.unanalyzed.count == 0 && request == nil || ModelDownload.hasRoom else {
            say(String(localized: "This Mac is almost out of space. Free up 2 GB, then tell me what movie you want"))
            request = nil
            if isMaking { live = nil; toLibrary() }
            return false
        }
        // Files without analysis, or a movie prepared by an earlier version of the app.
        if model.unanalyzed.count > 0 || model.montageError == .analysis {
            busy = Status(text: String(localized: "Looking through your photos"), progress: 0.02)
            model.clearError()
            model.analyzeNewMedia()
            await model.jobsFinished()
            guard !Task.isCancelled else { return false }
            return looked()
        }
        if !ready { photos.forEach { $0.mark = .seen }; ready = true }
        guard let text = request else { return false }
        request = nil
        lastRequest = text
        await film(for: text)
        return !Task.isCancelled
    }

    /// The analysis ended: files that cannot be read leave the grid, one line names them.
    private func looked() -> Bool {
        let failed = model.rows.filter { $0.status == .failed }
        // Not about the files: a model that does not start, a full disk. They stay for the next try.
        if model.errorMessage != nil, failed.count < model.rows.count || !ModelDownload.hasRoom {
            say(String(localized: "I could not look through your photos. Tell me what movie you want and I will try again"))
            request = nil
            if isMaking { live = nil; toLibrary() }
            return false
        }
        let paths = Set(failed.map { ProjectStorage.canonicalPath($0.url.path) })
        let broken = failed.map(\.url)
        photos.removeAll { paths.contains($0.id) }
        if model.storedMedia.isEmpty || photos.isEmpty {
            newMovie()
            say(toast: String(localized: "I could not open these files"))
            return false
        }
        if !broken.isEmpty {
            let names = broken.prefix(3).map(\.lastPathComponent).formatted(.list(type: .and))
            say(broken.count <= 3 ? String(localized: "Skipped, could not open: \(names)")
                : String(localized: "Skipped \(broken.count) files I could not open"))
        }
        return true
    }

    private func film(for text: String) async {
        begin()
        await MusicLibraryState.shared.updated()
        guard isMaking, request == nil, !Task.isCancelled else { return }
        let before = model.savedMontage?.manifest.revisionID
        model.editMontagePrompt(text.isEmpty ? "A short film from these photos and videos." : text)
        model.chooseTemplate(style.id)
        model.runPhotoMontage()
        let steps = Task { await follow() }
        await model.montageFinished()
        await steps.value
        // Stopped, or another request came: the screen already shows what follows.
        guard isMaking, request == nil, !Task.isCancelled else { return }
        live = nil
        if model.montageError == .analysis, !refreshed {
            refreshed = true
            request = text
            return toLibrary()
        }
        guard let revision = model.savedMontage, revision.manifest.revisionID != before, let film = await film(of: revision) else {
            let why = switch model.montageError {
                case .noMusic: String(localized: "I have no music. Drop a track here, or choose a music folder in the Aftermovie menu")
                case .tooMuchMedia: String(localized: "This is too much for one movie. Remove some photos and videos and try again")
                case .noMaterial: String(localized: "I found no moment for a movie in these videos. Add photos or other videos and try again")
                case .refused(let names): String(localized: "I cannot use \(names.prefix(3).formatted(.list(type: .and))) in a movie. Remove it and try again")
                default: String(localized: "This movie did not work out. Try once more or describe it differently")
            }
            say(why)
            return toLibrary()
        }
        guard isMaking, !Task.isCancelled else { return }
        busy = nil
        photos.forEach { $0.chosen = nil }
        movie = film
        screen = .done
        messages.append(Message(kind: .movie(film)))
        say(String(localized: "Done! Want another movie? Describe it"))
        if let miss = RequestedLength.miss(text, revision.intent.montagePlan, materials: photos.count) { say(Self.line(miss)) }
        findRecent()
        suggest([String(localized: "Slow and romantic, 30 seconds"), String(localized: "A birthday party, 20 seconds")])
    }

    /// Why the film is not as long as asked.
    private static func line(_ miss: RequestedLength.Miss) -> String {
        let made = Movie.clock(miss.made), asked = Movie.clock(miss.asked)
        if miss.made > miss.asked { return String(localized: "It came out at \(made) instead of \(asked), to end with the music") }
        return switch miss.cause {
        case .limit(let longest): String(localized: "It came out at \(made) instead of \(asked): my movies are up to \(Movie.clock(longest)) long")
        case .track: String(localized: "It came out at \(made) instead of \(asked): the track is too short")
        case .materials: String(localized: "It came out at \(made) instead of \(asked): there are not enough photos and videos")
        case .other: String(localized: "It came out shorter than you asked: \(made) instead of \(asked)")
        }
    }

    /// Shows the steps of the running Generate until it ends.
    private func follow() async {
        for await step in Observations({ [model] in model.montageStep }) {
            guard isMaking, request == nil else { return }
            switch step {
            case .none: return
            case .story: break
            case .template(let id): pickedStyle = id; tell(String(localized: "Going with \(Style.title(id))"), 0.24, 20)
            case .materials(let media): await place(media)
            case .music: syncing = true; tell(String(localized: "Syncing to the music"), 0.8, 2)
            case .rendering: syncing = true; tell(String(localized: "Almost done"), 0.98, 8)
            }
        }
    }

    private func tell(_ text: String, _ progress: Double, _ seconds: Double) {
        busy = Status(text: text, progress: progress, seconds: seconds)
        live = text
    }

    /// The chosen photos light up, then fly to the strip one after another.
    private func place(_ media: [UUID]) async {
        let byID = Dictionary(photos.compactMap { photo in photo.mediaID.map { ($0, photo) } }, uniquingKeysWith: { a, _ in a })
        let film = media.compactMap { byID[$0] }, chosen = Set(film.map(\.id))
        for photo in photos {
            photo.chosen = chosen.contains(photo.id)
            try? await Task.sleep(for: .seconds(1.5 / Double(photos.count)))
            guard isMaking, request == nil else { return photos.forEach { $0.chosen = nil } }
        }
        try? await Task.sleep(for: .seconds(0.9))
        guard isMaking, request == nil, !film.isEmpty else { return }
        picked = film
        screen = .cutting
        for number in 1...film.count {
            launched = number
            tell(String(localized: "Putting shots together"), 0.25 + 0.4 * Double(number) / Double(film.count), 0.4)
            try? await Task.sleep(for: .seconds(3.2 / Double(film.count)))
            guard isMaking, request == nil else { return }
        }
        try? await Task.sleep(for: .seconds(0.5))
    }

    /// The film of a saved revision with the pictures of its shots; nil when it is not rendered.
    private func film(of revision: ProjectStorage.SavedMontageRevision) async -> Movie? {
        guard let cut = await cut(of: revision) else { return nil }
        return Movie(style: Style.title(revision.intent.montagePlan?.direction.template?.id), cut: cut)
    }

    private func cut(of revision: ProjectStorage.SavedMontageRevision) async -> Movie.Cut? {
        guard let plan = revision.intent.montagePlan, let url = model.movieURL(revision.manifest.revisionID) else { return nil }
        let times = plan.shots.map { (start: Double($0.startFrame) / 30, length: Double($0.endFrame - $0.startFrame) / 30) }
        let seconds = times.last.map { $0.start + $0.length } ?? 0
        async let poster = MediaPictures.frames(of: url, at: [seconds * 0.3], maxPixel: 720)
        let pictures = await MediaPictures.frames(of: url, at: times.map { $0.start + $0.length / 2 }, maxPixel: 240)
        let soft = plan.shots.map { shot in photos.first { $0.mediaID == shot.canonicalID }?.soft }
        return Movie.Cut(revision: revision.manifest.revisionID, url: url,
                         shots: zip(times, pictures).map { Movie.Shot(start: $0.start, length: $0.length, picture: $1) },
                         poster: await poster.first ?? nil, soft: soft)
    }

    // MARK: Film

    func stop() {
        guard isMaking else { return }
        model.cancelMontage()
        request = nil
        live = nil
        say(String(localized: "Stopped. Tell me what movie you want"))
        toLibrary()
    }

    func toLibrary() {
        photos.forEach { $0.chosen = nil }
        busy = nil
        screen = .library
    }

    func open(_ film: Movie) {
        guard !isMaking else { return }
        movie = film
        screen = .done
    }

    func removeShot(_ index: Int) {
        guard let film = movie, screen == .done, removing == nil, busy == nil else { return }
        guard film.cut.shots.count > MontageShotRemoval.minimumShots else { return say(toast: String(localized: "A movie needs at least three shots")) }
        let old = film.cut
        removing = index
        busy = Status(text: String(localized: "Putting shots together"), progress: 0.95, seconds: 8)
        Task {
            defer { removing = nil; if working == nil { busy = nil } }
            do {
                let revision = try await model.removeShot(index, from: old.revision)
                guard var new = await cut(of: revision) else { return }
                for (i, shot) in old.shots.enumerated() where i != index { new.shots[i > index ? i - 1 : i].id = shot.id }
                film.cut = new
                say(toast: String(localized: "Shot removed")) { [weak self] in
                    film.cut = old
                    try? self?.model.makeCurrent(old.revision)
                }
            } catch is CancellationError {
            } catch { say(toast: String(localized: "I could not remove this shot")) }
        }
    }

    func save(_ film: Movie, to destination: URL) {
        Task {
            do {
                try await model.saveMovie(film.cut.revision, to: destination)
                say(toast: String(localized: "Saved"))
            } catch { say(toast: String(localized: "I could not save the movie here")) }
        }
    }

    func newMovie() {
        let left = working, before = closing
        epoch += 1
        left?.cancel()
        model.cancel()
        model.cancelMontage()
        working = nil; request = nil; trackChange = nil; busy = nil; ready = false
        photos = []; messages = []; live = nil; movie = nil; picked = []; track = nil; picksStyle = false; toast = nil
        screen = .empty
        closing = Task {
            await before?.value
            await left?.value
            await model.jobsFinished()
            model.closeProject()
            await ProjectFolders.dropPreparedFrames(except: nil)
            findRecent()
        }
    }
}
