import Combine
import Foundation

/// Owns one foreground transfer. URLSession's temporary file must be moved before
/// its delegate callback returns; the storage actor then validates and installs it.
private final class FileTransfer: NSObject, URLSessionDownloadDelegate {
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var finished = false
    private let expectedSize: Int64
    private let progress: (Double) -> Void
    private let completion: (Result<(URL, HTTPURLResponse), Error>) -> Void

    init(expectedSize: Int64, progress: @escaping (Double) -> Void,
         completion: @escaping (Result<(URL, HTTPURLResponse), Error>) -> Void) {
        self.expectedSize = expectedSize
        self.progress = progress
        self.completion = completion
    }

    func start(_ url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 3600
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
        self.session = session
        var request = URLRequest(url: url)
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

@MainActor final class FileLibraryStore: ObservableObject {
    @Published private(set) var catalog: [LibraryFile] = []
    @Published private(set) var local: [StoredFile] = []
    @Published private(set) var loading = false
    @Published private(set) var activeID: String?
    @Published private(set) var progress = 0.0
    @Published private(set) var message = ""
    @Published private(set) var failures: [String: String] = [:]
    @Published private(set) var deletingIDs = Set<String>()

    private let storage: FileStorage
    private var connectedBase: URL?
    private var catalogToken = UUID()
    private var downloadToken: UUID?
    private var transfer: FileTransfer?
    private var scanRevision = 0

    init(storage: FileStorage = FileStorage()) { self.storage = storage }

    deinit { transfer?.cancel() }

    func serverChanged() {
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
            let (data, response) = try await URLSession.shared.data(for: request)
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
        return local.first { $0.id == id }
    }

    func isDownloading(_ file: LibraryFile) -> Bool {
        guard let base = connectedBase else { return false }
        return activeID == (try? FilePolicy.identity(file, server: base))
    }

    func download(_ file: LibraryFile, base: URL) {
        // Set the gate synchronously, before making a request or crossing an await.
        guard activeID == nil, !loading else { return }
        do {
            let base = try FilePolicy.server(base)
            guard base == connectedBase, catalog.contains(file) else {
                throw FileFailure(message: "服务器已变化，请先刷新文件列表")
            }
            guard localCopy(of: file) == nil else { return }
            let id = try FilePolicy.identity(file, server: base)
            guard !deletingIDs.contains(id) else { return }
            let url = try FilePolicy.downloadURL(file, server: base)
            let token = UUID()
            downloadToken = token
            activeID = id
            progress = 0
            failures.removeValue(forKey: file.name)
            message = "正在下载：\(file.name)"
            let transfer = FileTransfer(expectedSize: file.size, progress: { [weak self] value in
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
            transfer.start(url)
        } catch { message = error.localizedDescription }
    }

    func cancel() {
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
        guard !deletingIDs.contains(record.id) else { return false }
        deletingIDs.insert(record.id)
        defer { deletingIDs.remove(record.id) }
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

    private func completed(_ result: Result<(URL, HTTPURLResponse), Error>, file: LibraryFile,
                           base: URL, token: UUID) async {
        guard downloadToken == token else {
            if case .success(let staged) = result { try? FileManager.default.removeItem(at: staged.0) }
            return
        }
        do {
            let (temporary, response) = try result.get()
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
        } catch {
            guard downloadToken == token else { return }
            downloadToken = nil
            activeID = nil
            transfer = nil
            progress = 0
            failures[file.name] = error.localizedDescription
            message = error.localizedDescription
        }
    }
}
