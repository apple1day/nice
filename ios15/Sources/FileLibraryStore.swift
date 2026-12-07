import Combine
import Foundation

protocol FileLibraryStoring: Sendable {
    func scan() async throws -> [StoredFile]
    func localURL(_ record: StoredFile) async throws -> URL
    func install(_ temporary: URL, response: HTTPURLResponse, file: LibraryFile,
                 server base: URL, installationID: UUID) async throws -> StoredFile
    func remove(_ record: StoredFile) async throws
    func remoteImageDeleteRequest(_ record: StoredFile, server base: URL) async throws -> URLRequest
}

extension FileStorage: FileLibraryStoring {}

/// Owns one foreground transfer. URLSession's temporary file must be moved before
/// its delegate callback returns; the storage actor then validates and installs it.
private final class FileTransfer: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var finished = false
    private var lastProgressTime = -Double.infinity
    private let expectedSize: Int64
    private let progress: (Double) -> Void
    private let completion: (Result<(URL, HTTPURLResponse), Error>) -> Void

    init(expectedSize: Int64, progress: @escaping (Double) -> Void,
         completion: @escaping (Result<(URL, HTTPURLResponse), Error>) -> Void) {
        self.expectedSize = expectedSize
        self.progress = progress
        self.completion = completion
    }

    func start(_ original: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        self.session = session
        var request = original
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let task = session.downloadTask(with: request)
        self.task = task
        task.resume()
    }

    func cancel() {
        task?.cancel()
        session?.invalidateAndCancel()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Downloads are served directly by the same dedicated server route.
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let value = expectedSize > 0 ? min(1, Double(totalBytesWritten) / Double(expectedSize)) : 0
        let now = ProcessInfo.processInfo.systemUptime
        guard value >= 1 || now - lastProgressTime >= 0.1 else { return }
        lastProgressTime = now
        progress(value)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !finished else { return }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("nice-file-" + UUID().uuidString)
        do {
            guard let response = downloadTask.response as? HTTPURLResponse else {
                throw FileFailure(message: "服务器未返回有效响应")
            }
            try FileManager.default.moveItem(at: location, to: staged)
            finish(.success((staged, response)))
        } catch {
            try? FileManager.default.removeItem(at: staged)
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error { finish(.failure(error)) }
        else if !finished { finish(.failure(FileFailure(message: "下载未完成，请重试"))) }
    }

    private func finish(_ result: Result<(URL, HTTPURLResponse), Error>) {
        guard !finished else { return }
        finished = true
        completion(result)
        session?.finishTasksAndInvalidate()
        session = nil
        task = nil
    }
}

/// The live implementation streams downloads to disk; tests can inject a transport
/// without using a network server or allocating a video-sized Data buffer.
protocol MediaTransport {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func download(for request: URLRequest, expectedSize: Int64,
                  progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse)
}

private final class MediaRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

final class URLSessionMediaTransport: MediaTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        session = URLSession(configuration: configuration, delegate: MediaRedirectPolicy(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw FileFailure(message: "服务器未返回有效响应") }
        return (data, response)
    }

    func download(for request: URLRequest, expectedSize: Int64,
                  progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse) {
        try await AwaitedFileTransfer.download(request, expectedSize: expectedSize, progress: progress)
    }
}

/// Keep the delegate transfer and cancellation on the main actor. The bytes are
/// written by URLSession; the actor only owns lifecycle and progress callbacks.
@MainActor private final class AwaitedFileTransfer {
    private var transfer: FileTransfer?
    private var continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>?
    private var cancelled = false

    static func download(_ request: URLRequest, expectedSize: Int64,
                         progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse) {
        let operation = AwaitedFileTransfer()
        return try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(request, expectedSize: expectedSize, progress: progress, continuation: continuation)
            }
        }, onCancel: {
            Task { @MainActor in operation.cancel() }
        })
    }

    private func start(_ request: URLRequest, expectedSize: Int64, progress: @escaping (Double) -> Void,
                       continuation: CheckedContinuation<(URL, HTTPURLResponse), Error>) {
        guard !cancelled, !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
        self.continuation = continuation
        let transfer = FileTransfer(expectedSize: expectedSize, progress: progress) { result in
            Task { @MainActor in self.finish(result) }
        }
        self.transfer = transfer
        transfer.start(request)
    }

    private func cancel() {
        cancelled = true
        transfer?.cancel()
        transfer = nil
        continuation?.resume(throwing: CancellationError())
        continuation = nil
    }

    private func finish(_ result: Result<(URL, HTTPURLResponse), Error>) {
        transfer = nil
        if let continuation = continuation {
            self.continuation = nil
            continuation.resume(with: result)
        } else if case .success(let staged) = result {
            try? FileManager.default.removeItem(at: staged.0)
        }
    }
}

struct LocalImageDeletionResult {
    var deleted = Set<String>()
    var skipped = 0
    var failures: [String] = []

    var summary: String {
        (["已删除本地图片 \(deleted.count) 张，跳过 \(skipped) 张，失败 \(failures.count) 张。服务器原图保留。"] + failures)
            .joined(separator: "\n")
    }
}

@MainActor final class FileLibraryStore: ObservableObject {
    @Published private(set) var catalog: [LibraryFile] = [] {
        didSet { catalogByName = Dictionary(uniqueKeysWithValues: catalog.map { ($0.name, $0) }) }
    }
    @Published private(set) var local: [StoredFile] = [] {
        didSet { localByID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) }) }
    }
    @Published private(set) var loading = false
    @Published private(set) var catalogReady = false
    @Published private(set) var batchLocked = false
    @Published private(set) var activeID: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""
    @Published private(set) var failures: [String: String] = [:]
    @Published private(set) var deletingIDs = Set<String>()
    @Published private(set) var downloadingImages = false
    @Published private(set) var batchTotal = 0
    @Published private(set) var batchProcessed = 0
    @Published private(set) var batchFailed = 0
    @Published private(set) var deletingRemote = false
    @Published private(set) var deletingLocalImages = false
    @Published private(set) var localDeleteProcessed = 0
    @Published private(set) var localDeleteTotal = 0
    @Published private(set) var remoteNotice = ""
    @Published private(set) var connectionID = UUID()

    private let storage: FileLibraryStoring
    private let transport: MediaTransport
    private var connectedBase: URL?
    private var catalogToken = UUID()
    private var batchToken: UUID?
    private var downloadToken: UUID?
    @Published private var installingToken: UUID?
    private var transferTask: Task<StoredFile, Error>?
    private var storageRevision = 0
    private var scanTask: Task<Bool, Never>?
    private var catalogByName: [String: LibraryFile] = [:]
    private var localByID: [String: StoredFile] = [:]
    private var imageBatchTask: Task<Void, Never>?
    private var imageBatchOwner: UUID?
    private var stopImagesRequested = false
    private var pendingRefreshBase: URL?

    init(storage: FileLibraryStoring = FileStorage(), transport: MediaTransport = URLSessionMediaTransport()) {
        self.storage = storage
        self.transport = transport
    }

    deinit {
        transferTask?.cancel()
        imageBatchTask?.cancel()
    }

    var pendingImages: [LibraryFile] { catalogReady ? catalog.filter { $0.isImage && localCopy(of: $0) == nil } : [] }
    var downloadedImages: [StoredFile] { catalogReady ? catalog.filter(\.isImage).compactMap { localCopy(of: $0) } : [] }
    var pendingImageCount: Int { pendingImages.count }
    var pendingImageBytes: Int64 { pendingImages.reduce(0) { $0 + $1.size } }
    var downloadedImageCount: Int { downloadedImages.count }
    var busy: Bool {
        batchLocked || activeID != nil || installingToken != nil || downloadingImages || deletingRemote || !deletingIDs.isEmpty
    }
    var canStartMediaBatch: Bool { !busy && !loading }

    func hasCatalog(for base: URL) -> Bool { catalogReady && connectedBase == (try? FilePolicy.server(base)) }

    func beginMediaBatch() -> UUID? {
        guard canStartMediaBatch else { message = "文件任务进行中，请稍后重试"; return nil }
        let token = UUID()
        batchToken = token
        batchLocked = true
        return token
    }

    func endMediaBatch(_ token: UUID) {
        guard batchToken == token else { return }
        batchToken = nil
        batchLocked = false
        resumeRefreshIfNeeded()
    }

    func serverChanged() {
        // Invalidate deferred work before cancellation can release the busy gate.
        connectionID = UUID()
        pendingRefreshBase = nil
        stopImagesRequested = true
        imageBatchTask?.cancel()
        cancelTransfer()
        catalogToken = UUID()
        connectedBase = nil
        catalogReady = false
        catalog = []
        loading = false
        failures = [:]
        message = "服务器地址已修改，连接后查看图片和文件"
    }

    func show(_ error: Error) { message = error.localizedDescription }

    @discardableResult
    func refresh(base originalBase: URL) async -> Bool {
        guard !busy else { pendingRefreshBase = originalBase; return false }
        let base: URL
        do { base = try FilePolicy.server(originalBase) }
        catch { message = error.localizedDescription; return false }
        if connectedBase != base { serverChanged() }
        let token = UUID()
        catalogToken = token
        loading = true
        catalogReady = false
        message = ""
        defer { if catalogToken == token { loading = false } }
        do {
            let url = base.appendingPathComponent("api/files")
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            let (data, response) = try await transport.data(for: request)
            guard catalogToken == token, !Task.isCancelled else { return false }
            if response.statusCode == 404 {
                throw FileFailure(message: "服务器暂不支持图片和文件列表，请更新视频服务后重试")
            }
            guard response.statusCode == 200, response.url == url else {
                throw FileFailure(message: "读取图片和文件列表失败（HTTP \(response.statusCode)）")
            }
            catalog = try FilePolicy.catalog(data, server: base)
            connectedBase = base
            catalogReady = true
            UserDefaults.standard.set(base.absoluteString, forKey: "server")
            let localReady = await scan()
            if catalogToken == token && !localReady { catalogReady = false }
            return catalogToken == token && localReady
        } catch {
            if catalogToken == token && !Task.isCancelled { message = error.localizedDescription }
            return false
        }
    }

    @discardableResult
    func scan() async -> Bool {
        if let scanTask = scanTask { return await scanTask.value }
        let work = Task { @MainActor in
            defer { scanTask = nil }
            do {
                while true {
                    let revision = storageRevision
                    let files = try await storage.scan()
                    // An install/removal can complete while its older snapshot waits
                    // for the main actor. Re-read instead of publishing stale state.
                    guard revision == storageRevision else { continue }
                    local = files
                    return true
                }
            } catch {
                message = error.localizedDescription
                return false
            }
        }
        scanTask = work
        return await work.value
    }

    func localCopy(of file: LibraryFile) -> StoredFile? {
        guard let base = connectedBase, let id = try? FilePolicy.identity(file, server: base) else { return nil }
        guard let record = localByID[id], record.file == file, record.server == base.absoluteString else { return nil }
        return record
    }

    func isDownloading(_ file: LibraryFile) -> Bool {
        guard let base = connectedBase else { return false }
        return activeID == (try? FilePolicy.identity(file, server: base))
    }

    func download(_ file: LibraryFile, base: URL) {
        guard !batchLocked else { message = "正在处理视频和图片批次，请等待完成"; return }
        do { _ = try startDownload(file, base: base, owner: nil) }
        catch { message = error.localizedDescription }
    }

    /// Files-page image batches and the combined media batch borrow the same lock.
    /// Returning the task also lets callers await completion without polling UI state.
    @discardableResult
    func downloadImages(_ files: [LibraryFile], base originalBase: URL) -> Task<Void, Never>? {
        guard canStartMediaBatch else { return nil }
        do {
            let base = try FilePolicy.server(originalBase)
            guard hasCatalog(for: base) else { throw FileFailure(message: "服务器已变化，请刷新文件列表") }
            var seen = Set<String>()
            let queue = files.filter {
                $0.isImage && catalogByName[$0.name] == $0 && localCopy(of: $0) == nil && seen.insert($0.name).inserted
            }
            guard !queue.isEmpty else { message = "当前筛选中没有待下载图片"; return nil }
            guard let owner = beginMediaBatch() else { return nil }
            imageBatchOwner = owner
            stopImagesRequested = false
            downloadingImages = true
            batchTotal = queue.count
            batchProcessed = 0
            batchFailed = 0
            let connection = connectionID
            let task = Task { await self.performImageBatch(queue, base: base, owner: owner, connection: connection) }
            imageBatchTask = task
            return task
        } catch { message = error.localizedDescription; return nil }
    }

    private func performImageBatch(_ queue: [LibraryFile], base: URL, owner: UUID, connection: UUID) async {
        defer {
            downloadingImages = false
            imageBatchOwner = nil
            imageBatchTask = nil
            endMediaBatch(owner)
        }
        var problems: [String] = []
        for file in queue {
            if stopImagesRequested || Task.isCancelled || connectionID != connection { break }
            do { try await downloadImage(file, base: base, batch: owner) }
            catch {
                if stopImagesRequested || Task.isCancelled || connectionID != connection { break }
                batchFailed += 1
                problems.append(file.name + "：" + error.localizedDescription)
            }
            batchProcessed += 1
        }
        if connectionID == connection {
            let status = stopImagesRequested || Task.isCancelled ? "图片批量下载已停止" : "图片批量下载完成"
            message = (["\(status)：成功 \(batchProcessed - batchFailed) 张，失败 \(batchFailed) 张，未处理 \(queue.count - batchProcessed) 张。"] + problems).joined(separator: "\n")
        }
    }

    func stopQueuedImages() {
        guard downloadingImages else { return }
        stopImagesRequested = true
        message = "已停止后续图片下载；等待当前图片完成。"
    }

    func downloadImage(_ file: LibraryFile, base: URL, batch owner: UUID) async throws {
        guard file.isImage, batchToken == owner, batchLocked, hasCatalog(for: base) else {
            throw FileFailure(message: "图片或服务器已变化，请刷新后重试")
        }
        if let existing = localCopy(of: file) {
            do { _ = try await storage.localURL(existing); return }
            catch { await scan() }
        }
        let task = try startDownload(file, base: base, owner: owner)
        _ = try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private func startDownload(_ file: LibraryFile, base originalBase: URL, owner: UUID?) throws -> Task<StoredFile, Error> {
        let base = try FilePolicy.server(originalBase)
        guard activeID == nil, installingToken == nil, !loading, deletingIDs.isEmpty,
              batchToken == owner, batchLocked == (owner != nil) else {
            throw FileFailure(message: "文件任务进行中，请稍后重试")
        }
        guard hasCatalog(for: base), catalogByName[file.name] == file else {
            throw FileFailure(message: "服务器已变化，请先刷新图片和文件列表")
        }
        guard localCopy(of: file) == nil else { throw FileFailure(message: "此文件已经下载") }
        let id = try FilePolicy.identity(file, server: base)
        let request = try FilePolicy.downloadRequest(file, server: base)
        let token = UUID()
        downloadToken = token
        activeID = id
        progress = 0
        failures.removeValue(forKey: file.name)
        message = "正在下载：\(file.name)"
        let task = Task { try await self.performDownload(file, base: base, request: request, token: token) }
        transferTask = task
        return task
    }

    private func performDownload(_ file: LibraryFile, base: URL, request: URLRequest, token: UUID) async throws -> StoredFile {
        defer {
            if installingToken == token { installingToken = nil }
            resumeRefreshIfNeeded()
        }
        do {
            let (temporary, response) = try await transport.download(for: request, expectedSize: file.size) { [weak self] value in
                Task { @MainActor in
                    guard self?.downloadToken == token else { return }
                    self?.progress = value
                }
            }
            guard downloadToken == token, !Task.isCancelled else {
                try? FileManager.default.removeItem(at: temporary)
                throw CancellationError()
            }
            // Keep cancellation busy until an in-flight install, rollback and
            // reconciliation finish. The shared media lock can then be released safely.
            installingToken = token
            let record = try await storage.install(temporary, response: response, file: file,
                                                   server: base, installationID: token)
            storageRevision += 1
            guard downloadToken == token, !Task.isCancelled else {
                // The installation UUID prevents an old callback from removing a newer retry.
                try await storage.remove(record)
                storageRevision += 1
                await scan()
                throw CancellationError()
            }
            progress = 1
            let catalogVersion = catalogToken
            await scan()
            // Cancellation/server changes can arrive while the post-install scan
            // waits for storage. Roll back only this installation, never a retry.
            guard downloadToken == token, !Task.isCancelled else {
                try await storage.remove(record)
                storageRevision += 1
                await scan()
                throw CancellationError()
            }
            downloadToken = nil
            activeID = nil
            transferTask = nil
            if catalogToken == catalogVersion { message = "下载完成：\(file.name)" }
            return record
        } catch {
            if downloadToken == token {
                downloadToken = nil
                activeID = nil
                transferTask = nil
                progress = 0
                failures[file.name] = error is CancellationError ? "已取消，可重新下载" : error.localizedDescription
                message = failures[file.name]!
            } else if installingToken == token {
                // A canceled install may have failed or rolled back while this task
                // was suspended on storage. Publish the reconciled local state first.
                await scan()
            }
            throw error
        }
    }

    func cancel() {
        defer { resumeRefreshIfNeeded() }
        if imageBatchOwner != nil {
            stopImagesRequested = true
            imageBatchTask?.cancel()
            cancelTransfer()
            return
        }
        guard !batchLocked else { message = "请在下载页停止后续视频和图片"; return }
        cancelTransfer()
    }

    private func cancelTransfer() {
        guard downloadToken != nil else { return }
        let name = catalog.first(where: { isDownloading($0) })?.name
        downloadToken = nil
        transferTask?.cancel()
        transferTask = nil
        activeID = nil
        progress = 0
        if let name = name { failures[name] = "已取消，可重新下载" }
        message = "已取消下载"
    }

    func remove(_ record: StoredFile) async -> Bool {
        await remove(record, batch: nil)
    }

    private func remove(_ record: StoredFile, batch owner: UUID?) async -> Bool {
        guard (!batchLocked || (owner != nil && owner == batchToken)), installingToken == nil,
              activeID != record.id, !deletingIDs.contains(record.id) else {
            message = "任务进行中，暂不能删除本地文件"
            return false
        }
        deletingIDs.insert(record.id)
        defer { deletingIDs.remove(record.id); resumeRefreshIfNeeded() }
        if owner == nil, !(await scan()) { return false }
        guard localByID[record.id] == record else {
            message = "此文件已经删除或重新下载，请重新选择后再删除"
            return false
        }
        do {
            try await storage.remove(record)
            storageRevision += 1
            local.removeAll { $0 == record }
            // A batch scans once at the end, instead of rescanning the whole
            // folder after every image. The storage transaction remains per file.
            if owner == nil { await scan() }
            message = "已删除本地文件，服务器文件保留"
            return true
        } catch { message = error.localizedDescription; return false }
    }

    func removeImages(_ snapshot: [StoredFile]) async -> LocalImageDeletionResult {
        var result = LocalImageDeletionResult()
        guard !snapshot.isEmpty else { return result }
        guard let owner = beginMediaBatch() else {
            result.failures = ["文件任务进行中，请稍后重新确认删除。"]
            return result
        }
        deletingLocalImages = true
        localDeleteProcessed = 0
        var seen = Set<String>()
        let records = snapshot.filter { seen.insert($0.id).inserted }
        localDeleteTotal = records.count
        defer {
            deletingLocalImages = false
            endMediaBatch(owner)
        }
        // Reconcile external file changes before comparing the confirmation
        // snapshot. A replacement with the same name has a new installationID.
        guard await scan() else {
            result.failures = ["本地文件读取失败，未执行删除：" + message]
            message = result.summary
            return result
        }
        for (offset, record) in records.enumerated() {
            if Task.isCancelled {
                result.skipped += records.count - offset
                break
            }
            if !record.file.isImage || localByID[record.id] != record {
                result.skipped += 1
            } else if await remove(record, batch: owner) {
                result.deleted.insert(record.id + "|" + record.installationID.uuidString)
            } else {
                result.failures.append(record.file.name + "：" + message)
            }
            localDeleteProcessed += 1
        }
        await scan()
        message = result.summary
        return result
    }

    func imageURL(_ record: StoredFile) async throws -> URL {
        guard record.file.isImage, localByID[record.id] == record else {
            throw FileFailure(message: "图片已删除或重新下载，请返回列表后重新打开")
        }
        return try await storage.localURL(record)
    }

    func remoteDeletionPlan(for files: [LibraryFile]) -> RemoteImageDeletionPlan? {
        guard catalogReady, let base = connectedBase else { return nil }
        var seen = Set<String>()
        let records = files.compactMap { file -> StoredFile? in
            guard file.isImage, file.size > 0, file.version != nil, catalogByName[file.name] == file,
                  seen.insert(file.name).inserted, let saved = localCopy(of: file),
                  (try? FilePolicy.remoteDeleteRequest(saved)) != nil else { return nil }
            return saved
        }
        guard !records.isEmpty else { return nil }
        return RemoteImageDeletionPlan(server: base.absoluteString, connection: connectionID, records: records)
    }

    func deleteRemote(_ plan: RemoteImageDeletionPlan) async {
        guard canStartMediaBatch else { return }
        guard plan.connection == connectionID, let base = connectedBase,
              base.absoluteString == plan.server, hasCatalog(for: base) else {
            remoteNotice = "服务器已切换，未删除任何远程图片。请重新确认。"
            return
        }
        guard let owner = beginMediaBatch() else { return }
        deletingRemote = true
        remoteNotice = "正在核对本地副本并删除服务器图片…"
        defer {
            deletingRemote = false
            endMediaBatch(owner)
        }
        var result = RemoteImageDeletionResult()
        var seen = Set<String>()
        for (offset, record) in plan.records.enumerated() {
            guard !Task.isCancelled, connectionID == plan.connection else {
                result.skipped += plan.records.count - offset
                break
            }
            guard record.server == plan.server, record.file.isImage,
                  seen.insert(record.id).inserted, catalogByName[record.file.name] == record.file,
                  localByID[record.id] == record else { result.skipped += 1; continue }
            do {
                try await deleteRemoteImage(record, base: base, batch: owner)
                result.deleted += 1
            } catch { result.failures.append(record.file.name + "：" + error.localizedDescription) }
        }
        if !result.failures.isEmpty || result.skipped > 0 { await scan() }
        remoteNotice = "服务器：\(plan.server)\n" + result.summary
    }

    private func resumeRefreshIfNeeded() {
        guard canStartMediaBatch, let base = pendingRefreshBase else { return }
        pendingRefreshBase = nil
        let connection = connectionID
        Task { [weak self] in
            guard let self = self, self.connectionID == connection else { return }
            await self.refresh(base: base)
        }
    }

    func deleteRemoteImage(_ record: StoredFile, base: URL, batch owner: UUID) async throws {
        guard batchToken == owner, batchLocked, hasCatalog(for: base), record.file.isImage,
              record.server == (try FilePolicy.server(base)).absoluteString,
              catalogByName[record.file.name] == record.file, localByID[record.id] == record else {
            throw FileFailure(message: "图片或服务器已变化，请刷新后重新确认")
        }
        let token = catalogToken
        let request = try await storage.remoteImageDeleteRequest(record, server: base)
        guard catalogToken == token, batchToken == owner, hasCatalog(for: base), localByID[record.id] == record, !Task.isCancelled else {
            throw FileFailure(message: "图片或服务器已变化，已跳过远程删除")
        }
        let (data, response) = try await transport.data(for: request)
        try FilePolicy.validateRemoteDeletion(data: data, response: response, request: request, name: record.file.name)
        // A server change while this request was in flight must not edit the new catalog.
        if catalogToken == token { catalog.removeAll { $0 == record.file } }
    }
}
