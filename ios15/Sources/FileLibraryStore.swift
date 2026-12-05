import Combine
import Foundation

protocol FileLibraryStoring: Sendable {
    func scan() async throws -> [StoredFile]
    func localURL(_ record: StoredFile) async throws -> URL
    func install(_ temporary: URL, response: HTTPURLResponse, file: LibraryFile,
                 server base: URL, installationID: UUID) async throws -> StoredFile
    func remove(_ record: StoredFile) async throws
    func verifyRemoteCopy(_ record: StoredFile) async throws
}

extension FileStorage: FileLibraryStoring {}

protocol FileTransferControlling: AnyObject {
    func start(_ request: URLRequest)
    func cancel()
}

protocol FileTransferMaking {
    func make(expectedSize: Int64, progress: @escaping (Double) -> Void,
              completion: @escaping (Result<(URL, HTTPURLResponse), Error>) -> Void) -> FileTransferControlling
}

struct DefaultFileTransferFactory: FileTransferMaking {
    func make(expectedSize: Int64, progress: @escaping (Double) -> Void,
              completion: @escaping (Result<(URL, HTTPURLResponse), Error>) -> Void) -> FileTransferControlling {
        FileTransfer(expectedSize: expectedSize, progress: progress, completion: completion)
    }
}

/// Owns one foreground transfer. URLSession's temporary file must be moved before
/// its delegate callback returns; the storage actor then validates and installs it.
private final class FileTransfer: NSObject, URLSessionDownloadDelegate, FileTransferControlling {
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var finished = false
    private let expectedSize: Int64
    private let progress: (Double) -> Void
    private let completion: (Result<(URL, HTTPURLResponse), Error>) -> Void
    private var lastProgress = Date.distantPast

    init(expectedSize: Int64, progress: @escaping (Double) -> Void,
         completion: @escaping (Result<(URL, HTTPURLResponse), Error>) -> Void) {
        self.expectedSize = expectedSize
        self.progress = progress
        self.completion = completion
    }

    func start(_ request: URLRequest) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        self.session = session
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
        let now = Date()
        guard now.timeIntervalSince(lastProgress) >= 0.15 || totalBytesWritten == expectedSize else { return }
        lastProgress = now
        progress(expectedSize > 0 ? min(1, Double(totalBytesWritten) / Double(expectedSize)) : 0)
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

private final class FileRequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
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
    @Published private(set) var remoteNotice = ""

    private let storage: FileLibraryStoring
    private let transferFactory: FileTransferMaking
    private let loadCatalog: (URLRequest) async throws -> (Data, URLResponse)
    private var connectedBase: URL?
    private var catalogToken = UUID()
    private var downloadToken: UUID?
    @Published private var installingToken: UUID?
    private var transfer: FileTransferControlling?
    private var scanRevision = 0
    private var catalogByName: [String: LibraryFile] = [:]
    private var localByID: [String: StoredFile] = [:]
    private var connection = UUID()
    private var batchQueue: [LibraryFile] = []
    private var batchOffset = 0
    private var batchBase: URL?
    private var batchToken: UUID?
    private var pendingRefreshBase: URL?

    var busy: Bool {
        activeID != nil || installingToken != nil || downloadingImages || deletingRemote || !deletingIDs.isEmpty
    }

    init(storage: FileLibraryStoring = FileStorage(),
         transferFactory: FileTransferMaking = DefaultFileTransferFactory(),
         loadCatalog: @escaping (URLRequest) async throws -> (Data, URLResponse) = {
             try await URLSession.shared.data(for: $0)
         }) {
        self.storage = storage
        self.transferFactory = transferFactory
        self.loadCatalog = loadCatalog
    }

    deinit { transfer?.cancel() }

    func serverChanged() {
        // Invalidate deferred work before cancellation can release the busy gate.
        connection = UUID()
        pendingRefreshBase = nil
        cancel()
        catalogToken = UUID()
        connectedBase = nil
        catalog = []
        loading = false
        failures = [:]
        message = "服务器地址已修改，连接后查看文件"
    }

    func show(_ error: Error) { message = error.localizedDescription }

    func refresh(base originalBase: URL) async {
        guard !busy else { pendingRefreshBase = originalBase; return }
        let base: URL
        do {
            base = try FilePolicy.server(originalBase)
        } catch { message = error.localizedDescription; return }
        if connectedBase != base { serverChanged() }
        let token = UUID()
        catalogToken = token
        loading = true
        message = ""
        defer { if catalogToken == token { loading = false } }
        do {
            let url = base.appendingPathComponent("api/files")
            var request = URLRequest(url: url)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 20
            let (data, response) = try await loadCatalog(request)
            guard catalogToken == token else { return }
            guard let response = response as? HTTPURLResponse else {
                throw FileFailure(message: "服务器未返回有效文件列表")
            }
            if response.statusCode == 404 {
                throw FileFailure(message: "服务器暂不支持文件列表，请更新视频服务后重试")
            }
            guard response.statusCode == 200, response.url == url else {
                throw FileFailure(message: "读取文件列表失败（HTTP \(response.statusCode)）")
            }
            catalog = try FilePolicy.catalog(data, server: base)
            connectedBase = base
            UserDefaults.standard.set(base.absoluteString, forKey: "server")
            await scan()
        } catch {
            // A superseded request must not overwrite the current server's status.
            if catalogToken == token && !Task.isCancelled { message = error.localizedDescription }
        }
    }

    func scan() async {
        scanRevision += 1
        let revision = scanRevision
        do {
            let files = try await storage.scan()
            guard revision == scanRevision else { return }
            local = files
        } catch {
            guard revision == scanRevision else { return }
            message = error.localizedDescription
        }
    }

    func localCopy(of file: LibraryFile) -> StoredFile? {
        guard let base = connectedBase, let id = try? FilePolicy.identity(file, server: base) else { return nil }
        return localByID[id]
    }

    func isDownloading(_ file: LibraryFile) -> Bool {
        guard let base = connectedBase else { return false }
        return activeID == (try? FilePolicy.identity(file, server: base))
    }

    func download(_ file: LibraryFile, base: URL) {
        // Set the gate synchronously, before making a request or crossing an await.
        guard !busy, !loading else { return }
        do { try beginDownload(file, base: base) }
        catch { message = error.localizedDescription }
    }

    func downloadImages(_ files: [LibraryFile], base: URL) {
        guard !busy, !loading else { return }
        do {
            let base = try FilePolicy.server(base)
            guard base == connectedBase else { throw FileFailure(message: "服务器已变化，请先刷新文件列表") }
            var seen = Set<String>()
            batchQueue = files.filter {
                $0.isImage && catalogByName[$0.name] == $0 && localCopy(of: $0) == nil && seen.insert($0.name).inserted
            }
            guard !batchQueue.isEmpty else { return }
            batchBase = base
            batchToken = UUID()
            batchOffset = 0
            batchTotal = batchQueue.count
            batchProcessed = 0
            batchFailed = 0
            downloadingImages = true
            startNextImage()
        } catch { message = error.localizedDescription }
    }

    private func startNextImage() {
        guard downloadingImages, activeID == nil, let base = batchBase else { return }
        while batchOffset < batchQueue.count {
            let file = batchQueue[batchOffset]
            batchOffset += 1
            do {
                try beginDownload(file, base: base)
                if activeID != nil { return }
                batchProcessed += 1
            } catch {
                batchProcessed += 1
                batchFailed += 1
                failures[file.name] = error.localizedDescription
            }
        }
        downloadingImages = false
        batchBase = nil
        batchToken = nil
        batchQueue = []
        message = "图片批量下载完成：成功 \(batchProcessed - batchFailed) 张，失败 \(batchFailed) 张。"
    }

    func stopQueuedImages() {
        guard downloadingImages else { return }
        batchQueue = []
        downloadingImages = false
        batchBase = nil
        batchToken = nil
        message = "已停止后续图片下载；当前图片继续下载。"
    }

    private func beginDownload(_ file: LibraryFile, base originalBase: URL) throws {
        let base = try FilePolicy.server(originalBase)
        guard base == connectedBase, catalogByName[file.name] == file else {
            throw FileFailure(message: "服务器已变化，请先刷新文件列表")
        }
        guard localCopy(of: file) == nil else { return }
        let id = try FilePolicy.identity(file, server: base)
        guard !deletingIDs.contains(id) else { return }
        let request = try FilePolicy.downloadRequest(file, server: base)
        let token = UUID()
        downloadToken = token
        activeID = id
        progress = 0
        failures.removeValue(forKey: file.name)
        message = "正在下载：\(file.name)"
        let transfer = transferFactory.make(expectedSize: file.size, progress: { [weak self] value in
            Task { @MainActor [weak self] in
                guard self?.downloadToken == token else { return }
                self?.progress = value
            }
        }, completion: { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self = self else {
                    if case .success(let staged) = result { try? FileManager.default.removeItem(at: staged.0) }
                    return
                }
                await self.completed(result, file: file, base: base, token: token)
            }
        })
        self.transfer = transfer
        transfer.start(request)
    }

    func cancel() {
        defer { resumeRefreshIfNeeded() }
        stopQueuedImages()
        guard downloadToken != nil else { return }
        let name = catalog.first(where: { isDownloading($0) })?.name
        downloadToken = nil
        transfer?.cancel()
        transfer = nil
        activeID = nil
        progress = 0
        if let name = name { failures[name] = "已取消，可重新下载" }
        message = "已取消下载"
    }

    func remove(_ record: StoredFile) async -> Bool {
        guard !busy else { return false }
        deletingIDs.insert(record.id)
        defer { deletingIDs.remove(record.id); resumeRefreshIfNeeded() }
        do {
            try await storage.remove(record)
            await scan()
            message = "已删除本地文件，服务器文件保留"
            return true
        } catch {
            message = error.localizedDescription
            return false
        }
    }

    func imageURL(_ record: StoredFile) async throws -> URL {
        guard record.file.isImage else { throw FileFailure(message: "此文件不提供预览") }
        return try await storage.localURL(record)
    }

    func remoteDeletionPlan(for files: [LibraryFile]) -> RemoteImageDeletionPlan? {
        guard let base = connectedBase else { return nil }
        var seen = Set<String>()
        let records = files.compactMap { file -> StoredFile? in
            guard file.isImage, file.version != nil, catalogByName[file.name] == file, seen.insert(file.name).inserted,
                  let saved = localCopy(of: file), saved.file == file,
                  (try? FilePolicy.remoteDeleteRequest(saved)) != nil else { return nil }
            return saved
        }
        guard !records.isEmpty else { return nil }
        return RemoteImageDeletionPlan(server: base.absoluteString, connection: connection, records: records)
    }

    func deleteRemote(_ plan: RemoteImageDeletionPlan) async {
        guard !busy, !loading else { return }
        guard connection == plan.connection, connectedBase?.absoluteString == plan.server else {
            remoteNotice = "服务器已切换，未删除任何远程图片。请重新确认。"
            return
        }
        deletingRemote = true
        remoteNotice = "正在核对本地副本并删除服务器图片…"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        let requestSession = URLSession(configuration: configuration, delegate: FileRequestDelegate(), delegateQueue: .main)
        defer {
            requestSession.finishTasksAndInvalidate()
            deletingRemote = false
            resumeRefreshIfNeeded()
        }
        let result = await RemoteImageDeletion.run(plan, connectionIsCurrent: {
            self.connection == plan.connection && self.connectedBase?.absoluteString == plan.server
        }, currentRecord: { snapshot in
            guard self.catalogByName[snapshot.file.name] == snapshot.file else { return nil }
            return self.localByID[snapshot.id]
        }, verifyLocal: { record in
            try await self.storage.verifyRemoteCopy(record)
        }, deleteRemote: { record in
            let request = try FilePolicy.remoteDeleteRequest(record)
            let (data, response) = try await requestSession.data(for: request)
            try FilePolicy.validateRemoteDeletion(data: data, response: response, request: request, name: record.file.name)
        }, didDelete: { record in
            if self.connection == plan.connection {
                self.catalog.removeAll { $0 == record.file }
            }
        })
        remoteNotice = "服务器：\(plan.server)\n" + result.summary
    }

    private func resumeRefreshIfNeeded() {
        guard !busy, let base = pendingRefreshBase else { return }
        pendingRefreshBase = nil
        let expectedConnection = connection
        Task { [weak self] in
            guard let self = self, self.connection == expectedConnection else { return }
            await self.refresh(base: base)
        }
    }

    private func completed(_ result: Result<(URL, HTTPURLResponse), Error>, file: LibraryFile,
                           base: URL, token: UUID) async {
        defer {
            if installingToken == token { installingToken = nil }
            resumeRefreshIfNeeded()
        }
        guard downloadToken == token else {
            if case .success(let staged) = result { try? FileManager.default.removeItem(at: staged.0) }
            return
        }
        let completedBatch = batchToken
        do {
            let (temporary, response) = try result.get()
            // Cancellation must wait for an in-flight install and its rollback
            // before refreshing the catalog or allowing another local mutation.
            installingToken = token
            let record = try await storage.install(temporary, response: response, file: file,
                                                   server: base, installationID: token)
            guard downloadToken == token else {
                // Cancellation can arrive while the storage actor is installing.
                // The installation UUID makes this rollback safe after a new retry.
                do { try await storage.remove(record) }
                catch { message = "下载已停止，但清理本地副本失败：\(error.localizedDescription)" }
                await scan()
                return
            }
            progress = 1
            downloadToken = nil
            activeID = nil
            transfer = nil
            let catalogVersion = catalogToken
            await scan()
            if catalogToken == catalogVersion { message = "下载完成：\(file.name)" }
            if downloadingImages, batchBase == base, completedBatch == batchToken {
                batchProcessed += 1
                startNextImage()
            }
        } catch {
            guard downloadToken == token else {
                if installingToken == token { await scan() }
                return
            }
            downloadToken = nil
            activeID = nil
            transfer = nil
            progress = 0
            failures[file.name] = error.localizedDescription
            message = error.localizedDescription
            if downloadingImages, batchBase == base, completedBatch == batchToken {
                batchProcessed += 1
                batchFailed += 1
                startNextImage()
            }
        }
    }
}
