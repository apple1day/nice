import Combine
import Foundation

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

@MainActor final class FileLibraryStore: ObservableObject {
    @Published private(set) var catalog: [LibraryFile] = []
    @Published private(set) var local: [StoredFile] = []
    @Published private(set) var loading = false
    @Published private(set) var catalogReady = false
    @Published private(set) var batchLocked = false
    @Published private(set) var activeID: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""
    @Published private(set) var failures: [String: String] = [:]
    @Published private(set) var deletingIDs = Set<String>()

    private let storage: FileStorage
    private let transport: MediaTransport
    private var connectedBase: URL?
    private var catalogToken = UUID()
    private var batchToken: UUID?
    private var downloadToken: UUID?
    private var transferTask: Task<StoredFile, Error>?
    private var storageRevision = 0
    private var scanTask: Task<Bool, Never>?

    init(storage: FileStorage = FileStorage(), transport: MediaTransport = URLSessionMediaTransport()) {
        self.storage = storage
        self.transport = transport
    }

    deinit { transferTask?.cancel() }

    var pendingImages: [LibraryFile] { catalogReady ? catalog.filter { $0.isImage && localCopy(of: $0) == nil } : [] }
    var downloadedImages: [StoredFile] { catalogReady ? catalog.filter(\.isImage).compactMap { localCopy(of: $0) } : [] }
    var pendingImageCount: Int { pendingImages.count }
    var pendingImageBytes: Int64 { pendingImages.reduce(0) { $0 + $1.size } }
    var downloadedImageCount: Int { downloadedImages.count }
    var canStartMediaBatch: Bool { !batchLocked && !loading && activeID == nil && deletingIDs.isEmpty }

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
    }

    func serverChanged() {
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
        guard !batchLocked, activeID == nil, deletingIDs.isEmpty else { return false }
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
        return local.first { $0.id == id && $0.file == file && $0.server == base.absoluteString }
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
        guard activeID == nil, !loading, deletingIDs.isEmpty,
              batchToken == owner, batchLocked == (owner != nil) else {
            throw FileFailure(message: "文件任务进行中，请稍后重试")
        }
        guard hasCatalog(for: base), catalog.contains(file) else {
            throw FileFailure(message: "服务器已变化，请先刷新图片和文件列表")
        }
        guard localCopy(of: file) == nil else { throw FileFailure(message: "此文件已经下载") }
        let id = try FilePolicy.identity(file, server: base)
        let url = try FilePolicy.downloadURL(file, server: base)
        let token = UUID()
        downloadToken = token
        activeID = id
        progress = 0
        failures.removeValue(forKey: file.name)
        message = "正在下载：\(file.name)"
        let task = Task { try await self.performDownload(file, base: base, url: url, token: token) }
        transferTask = task
        return task
    }

    private func performDownload(_ file: LibraryFile, base: URL, url: URL, token: UUID) async throws -> StoredFile {
        do {
            var request = URLRequest(url: url)
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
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
            downloadToken = nil
            activeID = nil
            transferTask = nil
            let catalogVersion = catalogToken
            await scan()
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
            }
            throw error
        }
    }

    func cancel() {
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
        guard !batchLocked, activeID != record.id, !deletingIDs.contains(record.id) else {
            message = "任务进行中，暂不能删除本地文件"
            return false
        }
        deletingIDs.insert(record.id)
        defer { deletingIDs.remove(record.id) }
        do {
            try await storage.remove(record)
            storageRevision += 1
            await scan()
            message = "已删除本地文件，服务器文件保留"
            return true
        } catch { message = error.localizedDescription; return false }
    }

    func imageURL(_ record: StoredFile) async throws -> URL {
        guard record.file.isImage else { throw FileFailure(message: "此文件不提供预览") }
        return try await storage.localURL(record)
    }

    func deleteRemoteImage(_ record: StoredFile, base: URL, batch owner: UUID) async throws {
        guard batchToken == owner, batchLocked, hasCatalog(for: base), record.file.isImage,
              record.server == (try FilePolicy.server(base)).absoluteString,
              catalog.contains(record.file), local.contains(record) else {
            throw FileFailure(message: "图片或服务器已变化，请刷新后重新确认")
        }
        let token = catalogToken
        let request = try await storage.remoteImageDeleteRequest(record, server: base)
        guard catalogToken == token, batchToken == owner, hasCatalog(for: base), local.contains(record), !Task.isCancelled else {
            throw FileFailure(message: "图片或服务器已变化，已跳过远程删除")
        }
        let (_, response) = try await transport.data(for: request)
        guard response.url == request.url else { throw FileFailure(message: "删除响应地址无效") }
        guard response.statusCode == 204 else {
            switch response.statusCode {
            case 404: throw FileFailure(message: "远程图片不存在，或服务器尚未支持安全图片删除，请更新并重启 videos 服务")
            case 405, 501: throw FileFailure(message: "服务器尚未支持图片删除，请更新并重启 videos 服务")
            case 409, 412: throw FileFailure(message: "远程图片已变化，与本地副本不一致，已保留")
            default: throw FileFailure(message: "删除图片失败（HTTP \(response.statusCode)）")
            }
        }
        // A server change while this request was in flight must not edit the new catalog.
        if catalogToken == token { catalog.removeAll { $0 == record.file } }
    }
}
