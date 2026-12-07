import Combine
import Foundation

@MainActor final class CatalogState: ObservableObject {
    @Published private(set) var entries: [CatalogEntry] = []
    @Published private(set) var downloadedNames = Set<String>()
    private var byFilename: [String: CatalogEntry] = [:]
    private var supportedCount = 0
    private var supportedBytes: Int64 = 0
    private(set) var pendingBytes: Int64 = 0
    var downloadedCount: Int { downloadedNames.count }
    var pendingCount: Int { supportedCount - downloadedCount }

    func replace(_ list: [CatalogEntry], local: [String: LocalVideo]) {
        byFilename.removeAll(keepingCapacity: true)
        supportedCount = 0
        supportedBytes = 0
        for entry in list where entry.supported {
            byFilename[entry.filename] = entry
            supportedCount += 1
            supportedBytes += entry.video.size
        }
        match(local)
        entries = list
    }

    func match(_ local: [String: LocalVideo]) {
        var complete = Set<String>()
        var bytes = supportedBytes
        for (name, item) in local {
            if let entry = byFilename[name], entry.matches(item) {
                complete.insert(name)
                bytes -= item.size
            }
        }
        pendingBytes = bytes
        if complete != downloadedNames { downloadedNames = complete }
    }

    func contains(_ entry: CatalogEntry) -> Bool { byFilename[entry.filename] == entry }

    func record(_ item: LocalVideo) {
        guard let entry = byFilename[item.name] else { return }
        if entry.matches(item) {
            guard !downloadedNames.contains(item.name) else { return }
            pendingBytes -= item.size
            downloadedNames.insert(item.name)
        } else if downloadedNames.contains(item.name) {
            pendingBytes += entry.video.size
            downloadedNames.remove(item.name)
        }
    }
}

@MainActor final class LibraryState: ObservableObject {
    @Published private(set) var items: [LocalVideo] = []
    private(set) var byName: [String: LocalVideo] = [:]
    private(set) var bytes: Int64 = 0

    func replace(_ sortedItems: [LocalVideo]) {
        byName = Dictionary(sortedItems.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        bytes = sortedItems.reduce(0) { $0 + $1.size }
        items = sortedItems
    }

    func record(_ item: LocalVideo) {
        let previous = byName.updateValue(item, forKey: item.name)
        guard previous != item else { return }
        bytes += item.size - (previous?.size ?? 0)
        var low = 0
        var high = items.count
        while low < high {
            let middle = low + (high - low) / 2
            if items[middle].name < item.name { low = middle + 1 } else { high = middle }
        }
        if previous != nil { items[low] = item } else { items.insert(item, at: low) }
    }
}

// Preserve write order even when successive toggles enqueue tasks in a different order.
private actor MarkPreferences {
    private var lastRevision = 0
    private let defaults: UserDefaults

    init(suiteName: String?) {
        defaults = suiteName.flatMap { UserDefaults(suiteName: $0) } ?? .standard
    }

    func read() -> Set<String> {
        Set(defaults.stringArray(forKey: "pendingDeletion") ?? [])
    }
    func save(_ names: Set<String>, revision: Int) {
        guard revision > lastRevision else { return }
        lastRevision = revision
        defaults.set(Array(names), forKey: "pendingDeletion")
    }
}

@MainActor final class MarkState: ObservableObject {
    @Published private(set) var names = Set<String>()
    private(set) var bytes: Int64 = 0
    private var revision = 0
    private let preferences: MarkPreferences
    private(set) var restored = false

    init(suiteName: String? = nil) {
        preferences = MarkPreferences(suiteName: suiteName)
    }

    func savedNames() async -> Set<String> { await preferences.read() }

    func reconcile(local: [String: LocalVideo], saved: Set<String>? = nil) {
        let source = saved ?? names
        let valid = source.filter { local[$0] != nil }
        let newBytes = valid.reduce(Int64(0)) { $0 + (local[$1]?.size ?? 0) }
        if newBytes != bytes || valid != names {
            bytes = newBytes
            names = valid
        }
        restored = true
        if source != valid { persist() }
    }

    func toggle(_ item: LocalVideo) {
        if names.contains(item.name) {
            bytes -= item.size
            names.remove(item.name)
        } else {
            bytes += item.size
            names.insert(item.name)
        }
        persist()
    }

    func updateSize(of name: String, delta: Int64) {
        if delta != 0 && names.contains(name) {
            objectWillChange.send()
            bytes += delta
        }
    }

    private func persist() {
        revision += 1
        let snapshot = names
        let version = revision
        Task { await preferences.save(snapshot, revision: version) }
    }
}

@MainActor final class ServerState: ObservableObject {
    @Published var address = UserDefaults.standard.string(forKey: "server") ?? "http://192.168.168.2:8106"

    func base() throws -> URL {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        guard var parts = URLComponents(string: text), let scheme = parts.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/" else { throw Failure(message: "请输入服务器根地址") }
        parts.scheme = scheme
        parts.path = "/"
        guard let url = parts.url else { throw Failure(message: "地址无效") }
        return url
    }
}

enum OperationKind {
    case idle, download, importLocal, deleteLocal, deleteRemote
}

@MainActor final class GateState: ObservableObject {
    @Published fileprivate(set) var mode = OperationKind.idle
    var busy: Bool { mode != .idle }
    @Published fileprivate(set) var loading = false
}

@MainActor final class ActivityState: ObservableObject {
    @Published fileprivate(set) var mode = OperationKind.idle
    @Published fileprivate(set) var current = ""
    @Published fileprivate(set) var message = ""
    @Published fileprivate(set) var batchTotal = 0
    @Published fileprivate(set) var batchProcessed = 0
    @Published fileprivate(set) var batchFailed = 0
    @Published fileprivate(set) var stopRequested = false
    var busy: Bool { mode != .idle }
    @Published fileprivate(set) var loading = false
    var deletingRemote: Bool { mode == .deleteRemote }
    var deletingLocal: Bool { mode == .deleteLocal }
    var importingLocal: Bool { mode == .importLocal }
}

private enum MediaBatchItem {
    case video(CatalogEntry), image(LibraryFile)
    var title: String {
        switch self {
        case .video(let entry): return "视频：" + entry.video.name
        case .image(let file): return "图片：" + file.name
        }
    }
}

private enum RemoteMediaItem {
    case video(VideoRemoteDeletionSnapshot), image(StoredFile)
    var title: String {
        switch self {
        case .video(let snapshot): return "视频：" + snapshot.entry.video.name
        case .image(let record): return "图片：" + record.file.name
        }
    }
}

@MainActor final class Store: ObservableObject {
    let catalog = CatalogState()
    let library = LibraryState()
    let marks: MarkState
    let activity = ActivityState()
    let gate = GateState()
    let server = ServerState()
    let fileLibrary: FileLibraryStore
    private let transport: MediaTransport
    private var serverSubscription: AnyCancellable?
    private var catalogToken = UUID()
    private var videoCatalogMessage = ""
    private let files: VideoFiles
    private var catalogBase: URL?
    private var libraryRevision = 0
    private var scanTask: Task<Bool, Never>?

    init(files: VideoFiles = VideoFiles(), markSuiteName: String? = nil,
         fileStorage: FileStorage = FileStorage(), transport: MediaTransport = URLSessionMediaTransport()) {
        self.files = files
        self.transport = transport
        fileLibrary = FileLibraryStore(storage: fileStorage, transport: transport)
        marks = MarkState(suiteName: markSuiteName)
        serverSubscription = server.$address.dropFirst().removeDuplicates().sink { [weak self] _ in
            self?.serverChanged()
        }
    }

    private func begin(_ mode: OperationKind) -> Bool {
        guard gate.mode == .idle, !gate.loading || mode == .deleteLocal || mode == .importLocal else { return false }
        guard fileLibrary.canStartMediaBatch else {
            activity.message = "文件任务进行中，请稍后重试"
            return false
        }
        gate.mode = mode
        activity.mode = mode
        activity.message = ""
        return true
    }

    private func finish() {
        activity.current = ""
        activity.batchTotal = 0
        activity.stopRequested = false
        activity.mode = .idle
        gate.mode = .idle
    }

    func scan() async {
        async let imageFiles = fileLibrary.scan()
        _ = await reconcileFiles()
        _ = await imageFiles
    }

    func serverChanged() {
        catalogToken = UUID()
        catalogBase = nil
        videoCatalogMessage = ""
        catalog.replace([], local: library.byName)
        if gate.mode == .download || gate.mode == .deleteRemote { activity.stopRequested = true }
        fileLibrary.serverChanged()
        gate.loading = false
        activity.loading = false
    }

    private func reconcileFiles() async -> Bool {
        if let scanTask = scanTask { return await scanTask.value }
        let work = Task { @MainActor in
            defer { scanTask = nil }
            do {
                let saved = marks.restored ? nil : await marks.savedNames()
                // A scan can finish just before a download or deletion is committed.
                // Discard that snapshot if the main actor has already published a newer change.
                while true {
                    let revision = libraryRevision
                    let items = try await files.scan()
                    guard revision == libraryRevision else { continue }
                    if items != library.items {
                        library.replace(items)
                        catalog.match(library.byName)
                        marks.reconcile(local: library.byName, saved: saved)
                    } else if !marks.restored {
                        marks.reconcile(local: library.byName, saved: saved)
                    }
                    return true
                }
            } catch {
                activity.message = error.localizedDescription
                return false
            }
        }
        scanTask = work
        return await work.value
    }

    func refresh() async {
        guard !gate.busy, !gate.loading, fileLibrary.canStartMediaBatch else { return }
        let token = UUID()
        catalogToken = token
        gate.loading = true
        activity.loading = true
        activity.message = ""
        videoCatalogMessage = ""
        catalogBase = nil
        catalog.replace([], local: library.byName)
        defer {
            if catalogToken == token {
                activity.loading = false
                gate.loading = false
            }
        }
        do {
            let base = try FilePolicy.server(server.base())
            async let localReady = reconcileFiles()
            async let imagesReady = fileLibrary.refresh(base: base)
            do {
                let url = base.appendingPathComponent("api/videos")
                let (data, response) = try await transport.data(for: URLRequest(url: url))
                guard catalogToken == token else { return }
                guard response.statusCode == 200, response.url == url else { throw Failure(message: "视频列表请求失败（HTTP \(response.statusCode)）") }
                let entries = try await files.catalog(data: data, base: base)
                _ = await localReady
                guard catalogToken == token else { return }
                catalogBase = base
                catalog.replace(entries, local: library.byName)
            } catch {
                guard catalogToken == token else { return }
                videoCatalogMessage = error.localizedDescription
            }
            _ = await imagesReady
            _ = await localReady
            guard catalogToken == token else { return }
            activity.message = unavailableCatalogs(base: base).joined(separator: "\n")
            if catalogBase == base || fileLibrary.hasCatalog(for: base) {
                UserDefaults.standard.set(base.absoluteString, forKey: "server")
            }
        } catch {
            if catalogToken == token { activity.message = error.localizedDescription }
        }
    }

    private func connectedBase() throws -> URL {
        let base = try FilePolicy.server(server.base())
        guard catalogBase == base || fileLibrary.hasCatalog(for: base) else {
            throw Failure(message: "请先连接当前服务器并刷新视频和图片列表")
        }
        return base
    }

    private func unavailableCatalogs(base: URL) -> [String] {
        var warnings: [String] = []
        if catalogBase != base { warnings.append("视频列表不可用：" + (videoCatalogMessage.isEmpty ? "请刷新后重试" : videoCatalogMessage)) }
        if !fileLibrary.hasCatalog(for: base) {
            warnings.append("图片列表不可用：" + (fileLibrary.message.isEmpty ? "请刷新后重试" : fileLibrary.message))
        }
        return warnings
    }

    private func shouldStopBatch(base: URL) -> Bool {
        if activity.stopRequested || Task.isCancelled || (try? FilePolicy.server(server.base())) != base {
            activity.stopRequested = true
            return true
        }
        return false
    }

    private func record(_ item: LocalVideo) {
        libraryRevision += 1
        let oldSize = library.byName[item.name]?.size ?? 0
        library.record(item)
        marks.updateSize(of: item.name, delta: item.size - oldSize)
        catalog.record(item)
    }

    private func transfer(_ entry: CatalogEntry, base: URL) async throws {
        if let existing = try await files.existing(entry) {
            record(existing)
            return
        }
        let request = try VideoVersionPolicy.downloadRequest(entry, base: base)
        let (temp, response) = try await transport.download(for: request, expectedSize: entry.video.size, progress: { _ in })
        guard response.url == request.url else {
            try? FileManager.default.removeItem(at: temp)
            throw Failure(message: "下载响应地址无效")
        }
        let item = try await files.install(temp, response: response, entry: entry)
        record(item)
    }

    func show(_ error: Error) { activity.message = error.localizedDescription }

    func importVideo(_ source: URL) async {
        guard begin(.importLocal) else { return }
        defer { finish() }
        activity.current = source.lastPathComponent
        do {
            let item = try await files.importVideo(source)
            record(item)
            activity.message = "已导入：\(item.displayName)"
        } catch { activity.message = error.localizedDescription }
    }

    func playbackURL(_ item: LocalVideo) async throws -> URL {
        guard gate.mode != .deleteLocal else { throw Failure(message: "正在清理本地视频，请稍后再试") }
        return try await files.playbackURL(item)
    }

    func download(_ entry: CatalogEntry) async {
        guard catalog.contains(entry), begin(.download) else { return }
        defer { finish() }
        guard let owner = fileLibrary.beginMediaBatch() else { activity.message = fileLibrary.message; return }
        defer { fileLibrary.endMediaBatch(owner) }
        activity.current = entry.video.name
        do {
            let base = try connectedBase()
            guard catalogBase == base else { throw Failure(message: "请先刷新视频列表") }
            try await transfer(entry, base: base)
            activity.message = "下载完成"
        } catch { activity.message = error.localizedDescription }
    }

    func downloadAll() async {
        guard begin(.download) else { return }
        defer { finish() }
        guard let owner = fileLibrary.beginMediaBatch() else { activity.message = fileLibrary.message; return }
        defer { fileLibrary.endMediaBatch(owner) }
        do {
            let base = try connectedBase()
            guard await reconcileFiles() else { return }
            let imageLocalReady = await fileLibrary.scan()
            var notices = unavailableCatalogs(base: base)
            if !imageLocalReady { notices.append("本地图片检查失败：" + fileLibrary.message) }
            let videos = catalogBase == base ? catalog.entries.filter { $0.supported && !catalog.downloadedNames.contains($0.filename) } : []
            let images = imageLocalReady && fileLibrary.hasCatalog(for: base) ? fileLibrary.pendingImages : []
            let queue = videos.map(MediaBatchItem.video) + images.map(MediaBatchItem.image)
            guard !queue.isEmpty else {
                activity.message = ([notices.isEmpty ? "所有支持的视频和图片均已下载" : "已获取列表中没有待下载项目，仍有列表未能读取"] + notices).joined(separator: "\n")
                return
            }
            activity.batchTotal = queue.count
            activity.batchProcessed = 0
            activity.batchFailed = 0
            var failures: [String] = []
            for item in queue {
                if shouldStopBatch(base: base) { break }
                activity.current = item.title
                do {
                    switch item {
                    case .video(let entry): try await transfer(entry, base: base)
                    case .image(let file): try await fileLibrary.downloadImage(file, base: base, batch: owner)
                    }
                } catch {
                    if shouldStopBatch(base: base) { break }
                    activity.batchFailed += 1
                    failures.append(item.title + "：" + error.localizedDescription)
                }
                activity.batchProcessed += 1
            }
            let processed = activity.batchProcessed
            let failed = activity.batchFailed
            let status = activity.stopRequested ? "视频和图片批量下载已停止" : "视频和图片批量下载结束"
            activity.message = (["\(status)：成功或已存在 \(processed - failed)，失败 \(failed)，未处理 \(queue.count - processed)（本轮视频 \(videos.count)，图片 \(images.count)）"] + notices + failures).joined(separator: "\n")
        } catch { activity.message = error.localizedDescription }
    }

    func requestStop() {
        if gate.mode == .download && activity.batchTotal > 0 { activity.stopRequested = true }
    }

    func toggleMark(_ item: LocalVideo) {
        guard gate.mode != .deleteLocal, let current = library.byName[item.name] else { return }
        marks.toggle(current)
    }

    var downloadedVideoSnapshots: [VideoRemoteDeletionSnapshot] {
        catalog.entries.compactMap { entry in
            guard let local = library.byName[entry.filename] else { return nil }
            return VideoRemoteDeletionSnapshot(entry: entry, local: local)
        }
    }

    func deleteDownloadedRemote(confirmedVideos: [VideoRemoteDeletionSnapshot] = [], confirmedImages: [StoredFile] = [], confirmedBase: URL? = nil, confirmedConnection: UUID? = nil) async {
        guard begin(.deleteRemote) else { return }
        defer { finish() }
        guard let owner = fileLibrary.beginMediaBatch() else { activity.message = fileLibrary.message; return }
        defer { fileLibrary.endMediaBatch(owner) }
        do {
            let base = try connectedBase()
            guard let confirmedBase = confirmedBase, let confirmedConnection = confirmedConnection,
                  confirmedConnection == fileLibrary.connectionID, try FilePolicy.server(confirmedBase) == base else {
                throw Failure(message: "服务器或确认信息已变化，请重新确认需要删除的视频和图片")
            }
            let token = catalogToken
            var seenVideos = Set<String>()
            let videos = confirmedVideos.filter { seenVideos.insert($0.entry.filename).inserted }
            var seenImages = Set<String>()
            let images = confirmedImages.filter { $0.file.isImage && seenImages.insert($0.id).inserted }
            let queue = videos.map(RemoteMediaItem.video) + images.map(RemoteMediaItem.image)
            var deletedVideos = Set<String>()
            var deletedImages = 0
            var processed = 0
            var skipped = 0
            var failures: [String] = []
            var skippedReasons: [String] = []
            deletions: for item in queue {
                if shouldStopBatch(base: base) || confirmedConnection != fileLibrary.connectionID { skipped += queue.count - processed; break }
                activity.current = item.title
                do {
                    switch item {
                    case .video(let snapshot):
                        let entry = snapshot.entry
                        guard catalogBase == base, catalog.contains(entry), library.byName[entry.filename] == snapshot.local,
                              snapshot.local.downloadReceipt?.matches(entry, local: snapshot.local) == true else {
                            skipped += 1; processed += 1
                            skippedReasons.append(entry.video.name + "：视频版本或本地下载凭据已变化，保留服务器文件。")
                            continue
                        }
                        let preflight = try VideoVersionPolicy.preflightRequest(snapshot, base: base)
                        let (_, preflightResponse) = try await transport.data(for: preflight)
                        try VideoVersionPolicy.validatePreflight(preflightResponse, request: preflight)
                        guard try await files.verified(snapshot) else {
                            skipped += 1; processed += 1
                            skippedReasons.append(entry.video.name + "：本地下载副本已变化，保留服务器文件。")
                            continue
                        }
                        guard !shouldStopBatch(base: base), catalogToken == token, confirmedConnection == fileLibrary.connectionID else {
                            skipped += queue.count - processed
                            break deletions
                        }
                        guard catalog.contains(entry), library.byName[entry.filename] == snapshot.local else {
                            skipped += 1; processed += 1
                            skippedReasons.append(entry.video.name + "：确认后本地副本或视频列表已变化，保留服务器文件。")
                            continue
                        }
                        let request = try VideoVersionPolicy.deleteRequest(snapshot, base: base)
                        let (data, response) = try await transport.data(for: request)
                        try VideoVersionPolicy.validateDeletion(data, response: response, request: request, name: entry.video.name)
                        deletedVideos.insert(entry.filename)
                    case .image(let record):
                        guard record.file.size > 0, record.file.version != nil, record.server == base.absoluteString,
                              fileLibrary.hasCatalog(for: base), fileLibrary.downloadedImages.contains(record) else {
                            skipped += 1; processed += 1; continue
                        }
                        try await fileLibrary.deleteRemoteImage(record, base: base, batch: owner)
                        deletedImages += 1
                    }
                } catch { failures.append(item.title + "：" + error.localizedDescription) }
                processed += 1
                if processed >= queue.count { break }
            }
            if !deletedVideos.isEmpty, catalogToken == token {
                catalog.replace(catalog.entries.filter { !deletedVideos.contains($0.filename) }, local: library.byName)
            }
            if skipped > 0 || !failures.isEmpty {
                _ = await reconcileFiles()
                await fileLibrary.scan()
            }
            activity.message = (["远程删除成功：视频 \(deletedVideos.count) 个、图片 \(deletedImages) 个；跳过 \(skipped) 个，失败 \(failures.count) 个。本地副本保留。"] + skippedReasons + failures).joined(separator: "\n")
        } catch { activity.message = error.localizedDescription }
    }

    func deleteMarked() async { await deleteLocal(onlyMarked: true) }
    func deleteAll() async { await deleteLocal(onlyMarked: false) }

    func delete(_ item: LocalVideo) async {
        guard begin(.deleteLocal) else { return }
        defer { finish() }
        guard library.byName[item.name] == item else {
            activity.message = "此视频已改变或删除，请刷新后重试"
            return
        }
        let removed = await removeLocal([item])
        activity.message = removed == 1 ? "已删除本地视频：\(item.displayName)" : "视频已改变或删除失败，请刷新列表后重试"
    }

    private func deleteLocal(onlyMarked: Bool) async {
        guard begin(.deleteLocal) else { return }
        defer { finish() }
        let items = onlyMarked ? marks.names.compactMap { library.byName[$0] } : library.items
        let removed = await removeLocal(items)
        let failed = items.count - removed
        if onlyMarked {
            activity.message = "已删除待删除视频 \(removed) 个，失败 \(failed) 个"
        } else {
            activity.message = failed == 0 ? "已清理本地视频" : "部分文件删除失败：\(failed)"
        }
    }

    private func removeLocal(_ items: [LocalVideo]) async -> Int {
        let removed = await files.remove(items)
        libraryRevision += 1
        let names = Set(removed.map(\.name))
        if !names.isEmpty {
            library.replace(library.items.filter { !names.contains($0.name) })
            catalog.match(library.byName)
            marks.reconcile(local: library.byName)
        }
        if removed.count < items.count { _ = await reconcileFiles() }
        return removed.count
    }
}
