import CryptoKit
import Foundation
import Observation
import Synchronization

/// Downloads the models the app cannot find on this Mac: the only thing it uses the network for. Files come in pieces, several
/// at a time, and go on from the last byte after a break, a pause or a new launch. A model gets its place in `folder` only
/// when every file of it has the right SHA-256.
@MainActor @Observable final class ModelDownload {
    enum State: Equatable {
        case idle, running, checking, paused
        /// Goes on by itself.
        case offline, serverSilent
        /// Bytes to free.
        case noSpace(Int)
        /// The server refuses to give the files: waiting does not help.
        case notThere
        /// A file came broken twice.
        case damaged
        case done
    }

    nonisolated static let folder = URL.applicationSupportDirectory.appendingPathComponent("Aftermovie/Models", isDirectory: true)
    /// Files on their way and how much of every piece is there.
    nonisolated private static let unfinished = folder.appendingPathComponent("unfinished", isDirectory: true)
    /// The download goes on at the next launch unless it was paused.
    private static let goesOnKey = "ModelDownloadGoesOn"
    /// Bytes left free for the app's own work.
    private static let spare = 2_000_000_000
    private static var free: Int {
        let disk = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        // The first counts what macOS can clear by itself; a disk other than the system's knows only the second.
        return disk.map { max(Int($0.volumeAvailableCapacityForImportantUsage ?? 0), $0.volumeAvailableCapacity ?? 0) } ?? .max
    }
    /// Without this room nothing is analysed or filmed: Core ML ends the whole app when it cannot write its files.
    static var hasRoom: Bool { free > spare }

    private(set) var state = State.idle
    /// The models missing on this Mac when the setup began, with their bytes here.
    private(set) var models: [DownloadedModel] = []
    private(set) var received: [DownloadedModel.ID: Int] = [:]
    private(set) var minutesLeft: Int?
    var total: Int { models.reduce(0) { $0 + $1.size } }
    var got: Int { received.values.reduce(0, +) }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var ledger = Ledger()
    @ObservationIgnored private var grew = Date.distantPast
    @ObservationIgnored private var samples: [(time: Date, got: Int)] = []

    /// The first launch or a later one with the download unfinished. Until it begins, the list may change.
    func prepare(_ missing: [DownloadedModel]) {
        guard state == .idle else { return }
        models = missing
        ledger = Ledger(file: Self.unfinished.appendingPathComponent("progress.json"), models: missing)
        count()
        guard got > 0 else { return }
        state = .paused
        if UserDefaults.standard.bool(forKey: Self.goesOnKey) { start() }
    }

    func start() {
        task?.cancel()
        let before = task
        let free = Self.free
        guard free > total - got + Self.spare else { state = .noSpace(total - got + Self.spare - free); return }
        UserDefaults.standard.set(true, forKey: Self.goesOnKey)
        switch state {
        case .idle, .paused, .noSpace, .notThere, .damaged: state = .running
        case .running, .checking, .offline, .serverSilent, .done: break
        }
        samples = []; minutesLeft = nil; grew = .now
        task = Task {
            await before?.value
            let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Downloading the models")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            await run()
        }
    }

    func pause() {
        task?.cancel()
        UserDefaults.standard.set(false, forKey: Self.goesOnKey)
        minutesLeft = nil
        state = .paused
    }

    /// The user showed the models in a folder of their own: what is not downloaded to the end goes.
    func stop() {
        task?.cancel()
        let left = task
        task = Task { await left?.value; Self.removeUnfinished() }
        state = .idle; minutesLeft = nil
    }

    private static func removeUnfinished() {
        try? FileManager.default.removeItem(at: unfinished)
        UserDefaults.standard.removeObject(forKey: goesOnKey)
    }

    // MARK: Work

    /// A file came broken twice: no point in going on without the user.
    private struct Broken: Error {}
    /// 403, 404 and the like.
    nonisolated fileprivate struct Refused: Error {}

    private func run() async {
        let ticks = Task { while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)); tick() } }
        defer { ticks.cancel(); ledger.save() }
        while !Task.isCancelled {
            do {
                for model in models { try await get(model) }
                guard !Task.isCancelled else { return }
                count()
                state = .done
                return Self.removeUnfinished()
            } catch {
                guard !Task.isCancelled else { return }
                if error is Broken { pause(); state = .damaged; return }
                if error is Refused { minutesLeft = nil; state = .notThere; return }
                if (error as? CocoaError)?.code == .fileWriteOutOfSpace || (error as? POSIXError)?.code == .ENOSPC {
                    state = .noSpace(total - got + Self.spare)
                    return
                }
                if let code = (error as? URLError)?.code, [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff].contains(code) {
                    state = .offline
                } else if Date.now.timeIntervalSince(grew) > 15 {
                    // One lost connection among others is no trouble yet.
                    state = .serverSilent
                }
                samples = []; minutesLeft = nil
                try? await Task.sleep(for: .seconds(state == .running ? 1 : 5))
            }
        }
    }

    /// Twice a second: the bytes that came, the time left; `progress.json` follows the files.
    private func tick() {
        let before = got
        count()
        guard got > before else { return }
        ledger.save()
        grew = .now
        if state == .offline || state == .serverSilent { state = .running }
        samples.append((.now, got))
        samples.removeAll { $0.time < .now - 20 }
        // The last pieces come over one or two connections: their speed foretells nothing.
        guard total - got > total / 100 else { return minutesLeft = nil }
        guard let first = samples.first, Date.now.timeIntervalSince(first.time) > 5, got > first.got else { return }
        minutesLeft = Int((Double(total - got) / (Double(got - first.got) / Date.now.timeIntervalSince(first.time)) / 60).rounded(.up))
    }

    private func count() {
        for model in models { received[model.id] = FileManager.default.fileExists(atPath: model.folder.path) ? model.size : ledger.count(model) }
    }

    private func get(_ model: DownloadedModel) async throws {
        guard !FileManager.default.fileExists(atPath: model.folder.path) else { return }
        let place = Self.unfinished.appendingPathComponent(model.id, isDirectory: true)
        // A file that came broken is downloaded once more.
        for attempt in 1...2 {
            try await Self.download(model, to: place, ledger: ledger)
            try Task.checkCancellation()
            state = .checking
            let broken = try await Self.broken(model, at: place)
            try Task.checkCancellation()
            state = .running
            grew = .now
            if broken.isEmpty {
                try FileManager.default.moveItem(at: place, to: model.folder)
                var folder = Self.folder, values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? folder.setResourceValues(values)
                return
            }
            for file in broken { ledger.forget(model, file) }
            ledger.save()
            count()
            if attempt == 2 { throw Broken() }
        }
    }

    /// Every piece still missing, twelve at a time: one connection of the server alone can be very slow.
    @concurrent nonisolated private static func download(_ model: DownloadedModel, to place: URL, ledger: Ledger) async throws {
        var handles: [String: FileHandle] = [:]
        defer { handles.values.forEach { try? $0.close() } }
        for file in model.files {
            let url = place.appendingPathComponent(file.path)
            if !FileManager.default.fileExists(atPath: url.path) {
                ledger.forget(model, file)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: url)
            }
            handles[file.path] = try FileHandle(forWritingTo: url)
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            for file in model.files {
                for index in 0..<Ledger.pieces(file) where ledger.done(model, file, index) < Ledger.length(file, index) {
                    if running == 12 { try await group.next(); running -= 1 }
                    let handle = handles[file.path]!, address = model.address(file)
                    group.addTask { try await fetch(address, index, of: file, model: model, into: handle, ledger: ledger) }
                    running += 1
                }
            }
            try await group.waitForAll()
        }
    }

    nonisolated private static func fetch(_ address: URL, _ index: Int, of file: DownloadedModel.File, model: DownloadedModel, into handle: FileHandle,
                                          ledger: Ledger) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        // Many connections of the server crawl: each is left after a while, the next one goes on from its last byte.
        configuration.timeoutIntervalForResource = 20
        configuration.httpAdditionalHeaders = ["Accept-Encoding": "identity"]
        let start = index * Ledger.piece, length = Ledger.length(file, index)
        while true {
            try Task.checkCancellation()
            let done = ledger.done(model, file, index)
            guard done < length else { return }
            var request = URLRequest(url: address)
            request.setValue("bytes=\(start + done)-\(start + length - 1)", forHTTPHeaderField: "Range")
            // A session of its own is a connection of its own: a shared one would carry all pieces at the speed of one.
            let session = URLSession(configuration: configuration)
            defer { session.finishTasksAndInvalidate() }
            let task = session.dataTask(with: request)
            let receiver = Receiver(handle: handle, offset: start + done, left: length - done) { ledger.add($0, model, file, index) }
            task.delegate = receiver
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { receiver.wait($0); task.resume() }
                } onCancel: { task.cancel() }
            } catch let error as URLError where error.code != .cancelled && ledger.done(model, file, index) > done {
                // It brought something: once more from there.
            }
        }
    }

    /// Files whose bytes are not the ones of the pinned revision.
    @concurrent nonisolated private static func broken(_ model: DownloadedModel, at place: URL) async throws -> [DownloadedModel.File] {
        try await withThrowingTaskGroup(of: DownloadedModel.File?.self) { group in
            for file in model.files {
                group.addTask { @concurrent in
                    let handle = try FileHandle(forReadingFrom: place.appendingPathComponent(file.path))
                    defer { try? handle.close() }
                    var hash = SHA256()
                    while try autoreleasepool(invoking: {
                        guard let data = try handle.read(upToCount: 8 << 20), !data.isEmpty else { return false }
                        hash.update(data: data)
                        return true
                    }) { try Task.checkCancellation() }
                    return hash.finalize().map { String(format: "%02x", $0) }.joined() == file.sha256 ? nil : file
                }
            }
            return try await group.reduce(into: []) { if let file = $1 { $0.append(file) } }
        }
    }
}

/// How many bytes of every piece of every file are written.
nonisolated private final class Ledger: Sendable {
    static let piece = 64 << 20
    static func pieces(_ file: DownloadedModel.File) -> Int { (file.size + piece - 1) / piece }
    static func length(_ file: DownloadedModel.File, _ index: Int) -> Int { min(piece, file.size - index * piece) }

    private let file: URL?
    private let bytes: Mutex<[String: [Int]]>

    init() { file = nil; bytes = Mutex([:]) }
    init(file: URL, models: [DownloadedModel]) {
        self.file = file
        let saved = (try? JSONDecoder().decode([String: [Int]].self, from: Data(contentsOf: file))) ?? [:]
        var all: [String: [Int]] = [:]
        for model in models {
            for file in model.files {
                let empty = Array(repeating: 0, count: Self.pieces(file)), key = Self.key(model, file)
                all[key] = saved[key].flatMap { $0.count == empty.count ? $0 : nil } ?? empty
            }
        }
        bytes = Mutex(all)
    }

    private static func key(_ model: DownloadedModel, _ file: DownloadedModel.File) -> String { "\(model.revision)/\(file.path)" }
    func done(_ model: DownloadedModel, _ file: DownloadedModel.File, _ index: Int) -> Int { bytes.withLock { $0[Self.key(model, file)]?[index] ?? 0 } }
    func add(_ count: Int, _ model: DownloadedModel, _ file: DownloadedModel.File, _ index: Int) { bytes.withLock { $0[Self.key(model, file)]?[index] += count } }
    func forget(_ model: DownloadedModel, _ file: DownloadedModel.File) { bytes.withLock { $0[Self.key(model, file)] = Array(repeating: 0, count: Self.pieces(file)) } }
    func count(_ model: DownloadedModel) -> Int { bytes.withLock { all in model.files.reduce(0) { $0 + (all[Self.key(model, $1)]?.reduce(0, +) ?? 0) } } }
    func save() {
        guard let file, let data = try? JSONEncoder().encode(bytes.withLock { $0 }) else { return }
        try? data.write(to: file, options: .atomic)
    }
}

/// Writes the answer to one request into its place in the file as it arrives. Its calls come one after another.
nonisolated private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// A task cancelled before its start ends at once, maybe before anyone waits: the end is kept for the one who comes.
    private let end = Mutex<(waiting: CheckedContinuation<Void, any Error>?, result: Result<Void, any Error>?)>((nil, nil))
    private let handle: FileHandle
    private var offset: Int, left: Int
    private let wrote: @Sendable (Int) -> Void
    private var failure: (any Error)?

    init(handle: FileHandle, offset: Int, left: Int, wrote: @escaping @Sendable (Int) -> Void) {
        self.handle = handle; self.offset = offset; self.left = left; self.wrote = wrote
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse) async -> URLSession.ResponseDisposition {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 206 else {
            // Too many requests and a timeout pass by themselves, the other refusals do not.
            failure = (400..<500).contains(status) && ![408, 425, 429].contains(status) ? ModelDownload.Refused() : URLError(.badServerResponse)
            return .cancel
        }
        return .allow
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        let data = data.prefix(left)
        let count = data.withUnsafeBytes { pwrite(handle.fileDescriptor, $0.baseAddress, $0.count, off_t(offset)) }
        guard count == data.count else {
            failure = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            return dataTask.cancel()
        }
        offset += count; left -= count
        wrote(count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let result: Result<Void, any Error> = (failure ?? error).map { .failure($0) } ?? .success(())
        end.withLock { end in
            if let waiting = end.waiting { waiting.resume(with: result); end.waiting = nil } else { end.result = result }
        }
    }

    func wait(_ continuation: CheckedContinuation<Void, any Error>) {
        end.withLock { end in
            if let result = end.result { continuation.resume(with: result) } else { end.waiting = continuation }
        }
    }
}
