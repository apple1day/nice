import Foundation
import Combine

struct LocalImageDeletionResult {
    var deleted = 0
    var skipped = 0
    var failures: [String] = []
    var summary: String {
        "本地图片删除完成：已删除 \(deleted) 张，跳过 \(skipped) 张，失败 \(failures.count) 张。服务器原图保留。"
    }
}

// Main-queue confined, including the URLSession delegate queue (Swift 5 mode).
// File transfers intentionally use a foreground session. Interrupted transfers
// have durable retryable records; they are never advertised as completed files.
final class FileLibraryStore: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = FileLibraryStore()
    @Published private(set) var server = ""
    @Published private(set) var catalog: [LibraryFile] = []
    @Published private(set) var records: [LibraryFileRecord] = [] {
        didSet { recordsByID = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) }) }
    }
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var loading = false
    @Published private(set) var catalogMessage: String?
    @Published private(set) var storageMessage: String?
    @Published private(set) var imageBatchRunning = false
    @Published private(set) var queuedImageCount = 0
    @Published private(set) var deletingRemote = false
    @Published private(set) var remoteDeletionMessage: String?
    @Published private(set) var deletingLocalImages = false
    @Published private(set) var localImageDeletionMessage: String?
    @Published var errorMessage: String?
    @Published var notice: String?
    private var disk: FileLibraryStorage?
    private var recordsByID: [String: LibraryFileRecord] = [:]
    private let defaults: UserDefaults
    private let configuration: URLSessionConfiguration?
    private let validateStaged: @Sendable (URL, URLResponse?, LibraryFileRecord) throws -> ValidatedLibraryDownload
    private var active: [String: URLSessionDownloadTask] = [:]
    private var validations: [String: Task<ValidatedLibraryDownload, Error>] = [:]
    private var refreshTask: Task<Void, Never>?
    private var refreshID = UUID()
    private var serverGeneration = UUID()
    private var remoteDeletionCancelled = false
    private var imageQueue: ArraySlice<LibraryFile> = []
    private var imageQueueSource: URL?
    private var imageQueueGeneration = UUID()
    private var imageBatchIDs = Set<String>()
    private var imageBatchTotal = 0
    private var imageBatchCompleted = 0
    private var imageBatchSkipped = 0
    private var imageBatchFailures: [String] = []
    private var lastProgress: [String: Date] = [:]
    private lazy var session: URLSession = {
        let configuration = self.configuration ?? URLSessionConfiguration.default
        configuration.urlCache = nil
        configuration.httpMaximumConnectionsPerHost = 2
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 24 * 60 * 60
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    init(storage: FileLibraryStorage? = nil, defaults: UserDefaults = .standard,
         configuration: URLSessionConfiguration? = nil,
         validateStaged: @escaping @Sendable (URL, URLResponse?, LibraryFileRecord) throws -> ValidatedLibraryDownload = {
             try FileLibraryStorage.validateDownload(temp: $0, response: $1, record: $2)
         }) {
        self.defaults = defaults
        self.configuration = configuration
        self.validateStaged = validateStaged
        super.init()
        do {
            let storage = try storage ?? FileLibraryStorage()
            let loaded = try storage.loadRecords()
            do { try storage.clearAbandonedDownloadStaging() }
            catch { notice = "未完成下载的暂存文件尚未清理：\(error.localizedDescription)" }
            disk = storage
            records = loaded
            recordsByID = Dictionary(uniqueKeysWithValues: loaded.map { ($0.id, $0) })
            reconcileFiles(recoverInterrupted: true)
        } catch {
            storageMessage = "本地文件索引读取失败，已有文件已保留：\(error.localizedDescription)"
        }
    }

    func invalidate() {
        refreshTask?.cancel()
        remoteDeletionCancelled = true
        imageQueue.removeAll()
        queuedImageCount = 0
        imageBatchIDs.removeAll()
        imageBatchRunning = false
        active.removeAll()
        validations.values.forEach { $0.cancel() }
        validations.removeAll()
        session.invalidateAndCancel()
    }

    func selectServer(_ address: String) {
        let normalized = (try? ServerAddress.normalize(address).absoluteString) ?? ""
        guard normalized != server else { return }
        stopImageQueue()
        remoteDeletionCancelled = true
        serverGeneration = UUID()
        refreshTask?.cancel()
        refreshID = UUID()
        server = normalized
        catalog = []
        catalogMessage = nil
        loading = false
        if !server.isEmpty { refresh() }
    }

    func refresh() {
        guard !deletingRemote else { return }
        refreshTask?.cancel()
        let generation = UUID()
        refreshID = generation
        guard !server.isEmpty else {
            loading = false
            catalog = []
            catalogMessage = "请先在设置中连接服务器。"
            return
        }
        let selectedServer = server
        loading = true
        catalogMessage = nil
        refreshTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            defer { if self.refreshID == generation { self.loading = false } }
            do {
                let base = try ServerAddress.normalize(selectedServer)
                var request = URLRequest(url: try ServerAddress.endpoint("/api/files", on: base))
                request.timeoutInterval = 20
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.allowsCellularAccess = self.defaults.bool(forKey: "allowCellular")
                let (data, response) = try await self.session.data(for: request)
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else { throw ClientError("服务器返回了无效响应。") }
                if http.statusCode == 404 {
                    throw ClientError("此服务器尚未提供文件列表，请更新 NiceVideos 服务端后重试。")
                }
                guard http.statusCode == 200 else { throw ClientError("文件列表读取失败（HTTP \(http.statusCode)）。") }
                let files = try JSONDecoder().decode(LibraryFileEnvelope.self, from: data).files
                guard Set(files.map(\.name)).count == files.count else { throw ClientError("服务器文件列表有重复名称。") }
                for file in files { _ = try FileLibraryPolicy.downloadURL(for: file, server: base) }
                guard self.refreshID == generation, self.server == selectedServer else { return }
                self.catalog = files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            } catch {
                guard !Task.isCancelled, self.refreshID == generation, self.server == selectedServer else { return }
                self.catalogMessage = error.localizedDescription
            }
        }
    }

    func record(for file: LibraryFile) -> LibraryFileRecord? {
        guard let source = try? ServerAddress.normalize(server) else { return nil }
        let id = file.storageID(server: source)
        return recordsByID[id]
    }

    func download(_ file: LibraryFile) {
        guard !imageBatchRunning else { errorMessage = "图片正在批量下载，请等待完成或停止排队后重试。"; return }
        do { try start(file, from: ServerAddress.normalize(server)) }
        catch { errorMessage = error.localizedDescription }
    }

    func retry(_ record: LibraryFileRecord) {
        guard !imageBatchRunning else { errorMessage = "图片正在批量下载，请等待完成或停止排队后重试。"; return }
        do { try start(record.file, from: ServerAddress.normalize(record.server)) }
        catch { errorMessage = error.localizedDescription }
    }

    @discardableResult private func start(_ file: LibraryFile, from source: URL) throws -> Bool {
        guard !deletingLocalImages else { throw ClientError("正在批量删除本地图片，请稍后再下载。") }
        guard !deletingRemote else { throw ClientError("正在核验并删除远程图片，请稍后再下载。") }
        guard let disk = disk else { throw ClientError(storageMessage ?? "本地文件存储不可用。") }
        let url = try FileLibraryPolicy.downloadURL(for: file, server: source)
        var record = LibraryFileRecord(file: file, server: source)
        guard active[record.id] == nil else { return false }
        try disk.prepareForDownload()
        if let existing = recordsByID[record.id] {
            if existing.state == .complete, try disk.verifiedURL(for: existing) != nil { return false }
            // Prevent a changed file in the shared Documents folder from being overwritten.
            if try LocalRemovalTransaction.itemType(at: disk.payloadURL(for: existing)) != nil {
                throw ClientError("本地已有该文件，请先删除本地文件后再下载。")
            }
        }
        record.message = nil
        var next = records.filter { $0.id != record.id }
        next.insert(record, at: 0)
        try disk.saveRecords(next)
        records = next
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.allowsCellularAccess = defaults.bool(forKey: "allowCellular")
        // Validate the saved byte count against the catalog without transparent compression.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let version = file.version { request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match") }
        let task = session.downloadTask(with: request)
        task.taskDescription = record.taskToken
        active[record.id] = task
        progress[record.id] = 0
        notice = nil
        task.resume()
        return true
    }

    var hasActiveTransfers: Bool { !active.isEmpty }

    func downloadImages(_ files: [LibraryFile]) {
        guard !deletingRemote, !deletingLocalImages, !imageBatchRunning else { return }
        do {
            let source = try ServerAddress.normalize(server)
            let available = Set(catalog)
            var seen = Set<String>()
            imageQueue = ArraySlice(files.filter { $0.isImage && available.contains($0) && seen.insert($0.storageID(server: source)).inserted })
            guard !imageQueue.isEmpty else { notice = "当前列表没有可下载的图片。"; return }
            imageQueueSource = source
            imageQueueGeneration = serverGeneration
            imageBatchIDs.removeAll()
            imageBatchTotal = imageQueue.count
            imageBatchCompleted = 0
            imageBatchSkipped = 0
            imageBatchFailures = []
            queuedImageCount = imageQueue.count
            imageBatchRunning = true
            fillImageQueue()
        } catch { errorMessage = error.localizedDescription }
    }

    func stopImageQueue() {
        guard imageBatchRunning else { return }
        imageBatchSkipped += imageQueue.count
        imageQueue.removeAll()
        queuedImageCount = 0
        finishImageBatchIfNeeded()
    }

    private func fillImageQueue() {
        guard imageBatchRunning, !deletingRemote else { return }
        guard let source = imageQueueSource, source.absoluteString == server, imageQueueGeneration == serverGeneration else {
            stopImageQueue()
            return
        }
        // Bound the number of URLSession tasks as well as network connections.
        while active.count < 2, !imageQueue.isEmpty {
            let file = imageQueue.removeFirst()
            queuedImageCount = imageQueue.count
            do {
                if try start(file, from: source) { imageBatchIDs.insert(file.storageID(server: source)) }
                else { imageBatchSkipped += 1 }
            } catch { imageBatchFailures.append("\(file.name)：\(error.localizedDescription)") }
        }
        finishImageBatchIfNeeded()
    }

    private func finishQueuedImage(_ record: LibraryFileRecord, failure: String? = nil) {
        if imageBatchIDs.remove(record.id) != nil {
            if let failure = failure { imageBatchFailures.append("\(record.file.name)：\(failure)") }
            else { imageBatchCompleted += 1 }
        }
        fillImageQueue()
        finishImageBatchIfNeeded()
    }

    private func finishImageBatchIfNeeded() {
        guard imageBatchRunning, imageQueue.isEmpty, imageBatchIDs.isEmpty else { return }
        imageBatchRunning = false
        imageQueueSource = nil
        notice = (["图片批量下载完成：新增 \(imageBatchCompleted) 张，跳过或停止 \(imageBatchSkipped) 张，失败 \(imageBatchFailures.count) 张（共 \(imageBatchTotal) 张）。"] + imageBatchFailures).joined(separator: "\n")
    }

    func remoteDeletionPlan(for files: [LibraryFile]) -> FileRemoteDeletionPlan {
        FileRemoteDeletionPlan(server: server, generation: serverGeneration, files: files, records: records)
    }

    func stopRemoteDeletion() {
        remoteDeletionCancelled = true
        remoteDeletionMessage = "正在停止后续删除，已发出的请求将完成。"
    }

    @MainActor func deleteDownloadedRemoteImages(_ plan: FileRemoteDeletionPlan) async {
        guard !deletingRemote, !deletingLocalImages else { return }
        guard !hasActiveTransfers, !imageBatchRunning else {
            errorMessage = "请等待文件下载完成，再清理远程已下载图片。"
            return
        }
        guard let disk = disk, !plan.records.isEmpty else { notice = "当前列表没有可核验的已下载图片。"; return }
        deletingRemote = true
        remoteDeletionCancelled = false
        remoteDeletionMessage = "正在核验本地图片…"
        refreshTask?.cancel()
        refreshID = UUID()
        loading = false
        defer {
            deletingRemote = false
            remoteDeletionMessage = nil
            if !server.isEmpty { refresh() }
        }
        var checked = 0
        let result = await FileRemoteDeletion.run(plan,
            currentServer: { self.server }, currentGeneration: { self.serverGeneration },
            currentRecord: { snapshot in self.recordsByID[snapshot.id] },
            shouldContinue: { !self.remoteDeletionCancelled },
            verifyLocalFile: { record in
                checked += 1
                self.remoteDeletionMessage = "正在核验 \(checked)/\(plan.records.count)：\(record.file.name)"
                let worker = Task.detached(priority: .userInitiated) { _ = try disk.verifiedImageURL(for: record) }
                try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
            },
            deleteRemote: { record in
                self.remoteDeletionMessage = "正在删除远程图片：\(record.file.name)"
                let source = try ServerAddress.normalize(record.server)
                var request = try FileLibraryPolicy.deleteRequest(for: record.file, server: source)
                request.allowsCellularAccess = self.defaults.bool(forKey: "allowCellular")
                let (data, response) = try await self.session.data(for: request)
                try FileLibraryPolicy.validateDeletionResponse(response, data: data, for: record.file, server: source)
                if self.server == plan.server, self.serverGeneration == plan.generation {
                    self.catalog.removeAll { $0 == record.file }
                }
            })
        notice = ([result.summary] + result.details + result.failures).joined(separator: "\n")
    }

    func cancel(_ record: LibraryFileRecord) {
        guard let index = records.firstIndex(where: { $0.taskToken == record.taskToken && $0.state == .downloading }) else { return }
        // Revoke ownership before cancellation; queued completion callbacks cannot install bytes.
        let task = active.removeValue(forKey: record.id)
        validations.removeValue(forKey: record.taskToken)?.cancel()
        var next = records
        next[index].attempt = UUID().uuidString
        next[index].state = .failed
        next[index].message = "下载已取消，可重试。"
        records = next
        progress.removeValue(forKey: record.id)
        lastProgress.removeValue(forKey: record.id)
        task?.cancel()
        do { try disk?.saveRecords(next) }
        catch { errorMessage = "取消已生效，但状态保存失败：\(error.localizedDescription)" }
        finishQueuedImage(record, failure: "下载已取消")
    }

    @discardableResult func delete(_ record: LibraryFileRecord) -> Bool {
        guard !deletingLocalImages else {
            errorMessage = "正在批量删除本地图片，请等待完成。"
            return false
        }
        return removeLocalRecord(record)
    }

    /// Confirmation owns these exact download attempts. A retry or a newly
    /// downloaded file with the same name must never inherit that permission.
    @MainActor func deleteImages(_ snapshots: [LibraryFileRecord]) async -> LocalImageDeletionResult {
        var result = LocalImageDeletionResult()
        guard !deletingLocalImages, !deletingRemote, !imageBatchRunning, !hasActiveTransfers else {
            result.failures = ["请等待当前文件任务完成，再批量删除本地图片。"]
            errorMessage = result.failures.first
            return result
        }
        var seen = Set<String>()
        let candidates = snapshots.filter { seen.insert($0.taskToken).inserted }
        guard !candidates.isEmpty else { return result }
        deletingLocalImages = true
        errorMessage = nil
        defer {
            deletingLocalImages = false
            localImageDeletionMessage = nil
        }
        for (offset, snapshot) in candidates.enumerated() {
            if Task.isCancelled {
                result.skipped += candidates.count - offset
                break
            }
            localImageDeletionMessage = "正在删除本地图片 \(offset + 1)/\(candidates.count)"
            guard snapshot.file.isImage, snapshot.state == .complete,
                  let current = recordsByID[snapshot.id], current.taskToken == snapshot.taskToken,
                  current.state == .complete else {
                result.skipped += 1
                continue
            }
            if removeLocalRecord(snapshot) { result.deleted += 1 }
            else {
                result.failures.append("\(snapshot.file.name)：\(errorMessage ?? "删除失败，记录已保留。")")
                errorMessage = nil
            }
            // Let progress, cancellation, and other main-queue work run between
            // the existing recoverable, per-file removal transactions.
            await Task.yield()
        }
        notice = result.summary
        if !result.failures.isEmpty { errorMessage = result.failures.joined(separator: "\n") }
        return result
    }

    private func removeLocalRecord(_ record: LibraryFileRecord) -> Bool {
        guard !deletingRemote else {
            errorMessage = "正在核验并删除远程图片，请稍后再删除本地副本。"
            return false
        }
        guard let disk = disk else {
            errorMessage = storageMessage ?? "本地文件存储不可用。"
            return false
        }
        guard let current = records.first(where: { $0.taskToken == record.taskToken }) else {
            errorMessage = "此文件的下载记录已变化，请关闭旧提示并重新确认删除。"
            return false
        }
        if current.state == .downloading { cancel(current) }
        let next = records.filter { $0.id != current.id }
        do {
            notice = try disk.remove(current, remaining: next) ?? "已删除本地文件，服务器原文件保留。"
            records = next
            progress.removeValue(forKey: current.id)
            lastProgress.removeValue(forKey: current.id)
            return true
        } catch {
            errorMessage = "删除失败，记录已保留：\(error.localizedDescription)"
            return false
        }
    }

    func localURL(for record: LibraryFileRecord) throws -> URL {
        guard let current = records.first(where: { $0.taskToken == record.taskToken }), current.state == .complete,
              let url = try disk?.verifiedURL(for: current) else { throw ClientError("本地文件已删除、移动或大小发生变化，请重新下载。") }
        return url
    }

    func reconcileFiles(recoverInterrupted: Bool = false) {
        guard let disk = disk else { return }
        var next = records
        for index in next.indices {
            if next[index].state == .downloading && !recoverInterrupted { continue }
            do {
                if try disk.verifiedURL(for: next[index]) != nil {
                    next[index].state = .complete
                    next[index].message = nil
                } else if next[index].state == .downloading {
                    next[index].state = .failed
                    next[index].message = "下载已中断，请重试。"
                } else if next[index].state == .complete {
                    next[index].state = .missing
                    next[index].message = "本地文件已删除、移动或大小变化。"
                }
            } catch {
                next[index].state = .missing
                next[index].message = error.localizedDescription
            }
        }
        guard next != records else { return }
        records = next
        do { try disk.saveRecords(next) }
        catch { errorMessage = "文件状态保存失败：\(error.localizedDescription)" }
    }

    private func matchingRecord(_ task: URLSessionTask) -> LibraryFileRecord? {
        guard let token = task.taskDescription,
              let record = records.first(where: { $0.taskToken == token && $0.state == .downloading }),
              active[record.id]?.taskIdentifier == task.taskIdentifier else { return nil }
        return record
    }

    private func fail(_ record: LibraryFileRecord, message: String) {
        validations.removeValue(forKey: record.taskToken)?.cancel()
        active.removeValue(forKey: record.id)
        progress.removeValue(forKey: record.id)
        lastProgress.removeValue(forKey: record.id)
        guard let index = records.firstIndex(where: { $0.taskToken == record.taskToken }) else { return }
        var next = records
        next[index].state = .failed
        next[index].message = message
        records = next
        do { try disk?.saveRecords(next) }
        catch { errorMessage = "下载失败，状态保存也未完成：\(error.localizedDescription)" }
        finishQueuedImage(record, failure: message)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard let record = matchingRecord(downloadTask) else { return }
        if totalBytesWritten > record.file.size {
            fail(record, message: "文件大小已变化，请刷新服务器列表后重试。")
            downloadTask.cancel()
            return
        }
        let now = Date()
        guard now.timeIntervalSince(lastProgress[record.id] ?? .distantPast) >= 0.15 else { return }
        lastProgress[record.id] = now
        progress[record.id] = record.file.size > 0 ? min(1, Double(totalBytesWritten) / Double(record.file.size)) : 0
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let record = matchingRecord(downloadTask), let disk = disk, validations[record.taskToken] == nil else { return }
        do {
            let staged = try disk.stageDownload(temp: location, record: record)
            let response = downloadTask.response
            let validator = validateStaged
            let worker = Task.detached(priority: .utility) {
                try Task.checkCancellation()
                return try validator(staged, response, record)
            }
            validations[record.taskToken] = worker
            progress[record.id] = 1
            Task { @MainActor [weak self] in
                let result = await worker.result
                // The path is unique to this attempt, never a user's final file.
                defer { try? FileManager.default.removeItem(at: staged) }
                guard let self = self, self.validations[record.taskToken] != nil,
                      self.matchingRecord(downloadTask)?.taskToken == record.taskToken else { return }
                self.validations.removeValue(forKey: record.taskToken)
                do {
                    let validated = try result.get()
                    try disk.installValidated(validated, record: record)
                    guard let index = self.records.firstIndex(where: { $0.taskToken == record.taskToken }) else { return }
                    var next = self.records
                    next[index].state = .complete
                    next[index].message = nil
                    next[index].downloadedAt = Date()
                    // Preserve validated bytes even if the index commit fails;
                    // the existing startup recovery will reconcile them.
                    self.records = next
                    self.active.removeValue(forKey: record.id)
                    self.progress.removeValue(forKey: record.id)
                    self.lastProgress.removeValue(forKey: record.id)
                    do { try disk.saveRecords(next) }
                    catch { self.errorMessage = "文件已下载，但索引更新失败：\(error.localizedDescription)" }
                    self.finishQueuedImage(record)
                } catch { self.fail(record, message: error.localizedDescription) }
            }
        } catch { fail(record, message: error.localizedDescription) }
    }

    func isVerifying(_ record: LibraryFileRecord) -> Bool { validations[record.taskToken] != nil }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let record = matchingRecord(task) else { return }
        if error == nil, validations[record.taskToken] != nil { return }
        fail(record, message: error?.localizedDescription ?? "下载未保存完成，请重试。")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // A catalog points to one exact endpoint. Never follow redirects to other origins
        // or login/error pages and then treat their bytes as the requested file.
        completionHandler(nil)
    }
}
