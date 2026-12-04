import Foundation
import Combine

// Main-queue confined, including the URLSession delegate queue (Swift 5 mode).
// File transfers intentionally use a foreground session. Interrupted transfers
// have durable retryable records; they are never advertised as completed files.
final class FileLibraryStore: NSObject, ObservableObject, URLSessionDownloadDelegate {
    static let shared = FileLibraryStore()
    @Published private(set) var server = ""
    @Published private(set) var catalog: [LibraryFile] = []
    @Published private(set) var records: [LibraryFileRecord] = []
    @Published private(set) var progress: [String: Double] = [:]
    @Published private(set) var loading = false
    @Published private(set) var catalogMessage: String?
    @Published private(set) var storageMessage: String?
    @Published var errorMessage: String?
    @Published var notice: String?
    private var disk: FileLibraryStorage?
    private let defaults: UserDefaults
    private let configuration: URLSessionConfiguration?
    private var active: [String: URLSessionDownloadTask] = [:]
    private var refreshTask: Task<Void, Never>?
    private var refreshID = UUID()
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
         configuration: URLSessionConfiguration? = nil) {
        self.defaults = defaults
        self.configuration = configuration
        super.init()
        do {
            let storage = try storage ?? FileLibraryStorage()
            let loaded = try storage.loadRecords()
            disk = storage
            records = loaded
            reconcileFiles(recoverInterrupted: true)
        } catch {
            storageMessage = "本地文件索引读取失败，已有文件已保留：\(error.localizedDescription)"
        }
    }

    func invalidate() {
        refreshTask?.cancel()
        active.removeAll()
        session.invalidateAndCancel()
    }

    func selectServer(_ address: String) {
        let normalized = (try? ServerAddress.normalize(address).absoluteString) ?? ""
        guard normalized != server else { return }
        refreshTask?.cancel()
        refreshID = UUID()
        server = normalized
        catalog = []
        catalogMessage = nil
        loading = false
        if !server.isEmpty { refresh() }
    }

    func refresh() {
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
                let (data, response) = try await URLSession.shared.data(for: request)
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
        return records.first { $0.id == id }
    }

    func download(_ file: LibraryFile) {
        do { try start(file, from: ServerAddress.normalize(server)) }
        catch { errorMessage = error.localizedDescription }
    }

    func retry(_ record: LibraryFileRecord) {
        do { try start(record.file, from: ServerAddress.normalize(record.server)) }
        catch { errorMessage = error.localizedDescription }
    }

    private func start(_ file: LibraryFile, from source: URL) throws {
        guard let disk = disk else { throw ClientError(storageMessage ?? "本地文件存储不可用。") }
        let url = try FileLibraryPolicy.downloadURL(for: file, server: source)
        var record = LibraryFileRecord(file: file, server: source)
        guard active[record.id] == nil else { return }
        try disk.prepareForDownload()
        if let existing = records.first(where: { $0.id == record.id }) {
            if existing.state == .complete, try disk.verifiedURL(for: existing) != nil { return }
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
        let task = session.downloadTask(with: request)
        task.taskDescription = record.taskToken
        active[record.id] = task
        progress[record.id] = 0
        notice = nil
        task.resume()
    }

    func cancel(_ record: LibraryFileRecord) {
        guard let index = records.firstIndex(where: { $0.taskToken == record.taskToken && $0.state == .downloading }) else { return }
        // Revoke ownership before cancellation; queued completion callbacks cannot install bytes.
        let task = active.removeValue(forKey: record.id)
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
    }

    @discardableResult func delete(_ record: LibraryFileRecord) -> Bool {
        guard let disk = disk else { return false }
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
        guard let record = matchingRecord(downloadTask), let disk = disk else { return }
        do {
            try disk.install(temp: location, response: downloadTask.response, record: record)
            guard let index = records.firstIndex(where: { $0.taskToken == record.taskToken }) else { return }
            var next = records
            next[index].state = .complete
            next[index].message = nil
            next[index].downloadedAt = Date()
            // If persistence fails, retain the validated payload. Recovery detects it
            // after relaunch; the user can delete it or open it in the current session.
            records = next
            active.removeValue(forKey: record.id)
            progress.removeValue(forKey: record.id)
            lastProgress.removeValue(forKey: record.id)
            do { try disk.saveRecords(next) }
            catch { errorMessage = "文件已下载，但索引更新失败：\(error.localizedDescription)" }
        } catch { fail(record, message: error.localizedDescription) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let record = matchingRecord(task) else { return }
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
