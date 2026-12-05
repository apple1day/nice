import CryptoKit
import Darwin
import Foundation

struct LibraryFile: Codable, Equatable, Sendable, Identifiable {
    let name: String
    let size: Int64
    let contentType: String
    let downloadUrl: String
    let kind: String
    let version: String?
    var id: String { name }
    var isImage: Bool {
        kind == "image" && FilePolicy.imageExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    init(name: String, size: Int64, contentType: String, downloadUrl: String, kind: String, version: String? = nil) {
        self.name = name
        self.size = size
        self.contentType = contentType
        self.downloadUrl = downloadUrl
        self.kind = kind
        self.version = version
    }
}

struct FileEnvelope: Decodable { let files: [LibraryFile] }

struct StoredFile: Codable, Equatable, Sendable, Identifiable {
    let id: String
    let file: LibraryFile
    let server: String
    let filename: String
    let installedAt: Date
    let installationID: UUID
}

struct FileTransaction: Codable {
    enum Operation: String, Codable { case install, remove }
    let operation: Operation
    let record: StoredFile
    let hadOriginal: Bool
    let token: UUID
    var backupName: String { ".file-backup-" + token.uuidString }
}

struct FileFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct RemoteImageDeletionPlan: Identifiable {
    let id = UUID()
    let server: String
    let connection: UUID
    let records: [StoredFile]
}

struct RemoteImageDeletionResult {
    var deleted = 0
    var skipped = 0
    var failures: [String] = []
    var summary: String {
        (["远程删除成功 \(deleted) 张，跳过 \(skipped) 张，失败 \(failures.count) 张。本地副本保留。"] + failures)
            .joined(separator: "\n")
    }
}

enum RemoteImageDeletion {
    @MainActor static func run(_ plan: RemoteImageDeletionPlan,
                              connectionIsCurrent: () -> Bool,
                              currentRecord: (StoredFile) -> StoredFile?,
                              verifyLocal: (StoredFile) async throws -> Void,
                              deleteRemote: (StoredFile) async throws -> Void,
                              didDelete: (StoredFile) -> Void) async -> RemoteImageDeletionResult {
        var result = RemoteImageDeletionResult()
        var handled = Set<String>()
        for (offset, snapshot) in plan.records.enumerated() {
            guard !Task.isCancelled, connectionIsCurrent() else {
                result.skipped += plan.records.count - offset
                break
            }
            guard handled.insert(snapshot.id).inserted, snapshot.server == plan.server,
                  snapshot.file.isImage, currentRecord(snapshot) == snapshot else {
                result.skipped += 1
                continue
            }
            do {
                _ = try FilePolicy.remoteDeleteRequest(snapshot)
                try await verifyLocal(snapshot)
                // Verification crosses an actor boundary. Recheck the confirmation
                // snapshot and connection generation before issuing a destructive request.
                guard !Task.isCancelled, connectionIsCurrent(), currentRecord(snapshot) == snapshot else {
                    result.skipped += 1
                    continue
                }
                try await deleteRemote(snapshot)
                result.deleted += 1
                didDelete(snapshot)
            } catch {
                result.failures.append(snapshot.file.name + "：" + error.localizedDescription)
            }
        }
        return result
    }
}

enum FilePolicy {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"]

    static func server(_ url: URL) throws -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = parts.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty || parts.path == "/" else {
            throw FileFailure(message: "请输入服务器根地址")
        }
        parts.scheme = scheme
        parts.host = host.lowercased()
        if parts.port == (scheme == "https" ? 443 : 80) { parts.port = nil }
        parts.path = "/"
        guard let result = parts.url else { throw FileFailure(message: "服务器地址无效") }
        return result
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".")
            && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    static func validVersion(_ version: String) -> Bool {
        version.count == 64 && version.allSatisfy { "0123456789abcdef".contains($0) }
    }

    static func downloadURL(_ file: LibraryFile, server base: URL) throws -> URL {
        let base = try server(base)
        guard validName(file.name), file.size >= 0, ["image", "file"].contains(file.kind),
              file.version.map(validVersion) ?? true,
              let route = URLComponents(string: file.downloadUrl), route.scheme == nil, route.host == nil,
              route.user == nil, route.password == nil, route.query == nil, route.fragment == nil,
              route.path == "/api/file-download/" + file.name else {
            throw FileFailure(message: "文件名、大小或下载地址无效")
        }
        // Build the URL from the validated filename instead of trusting arbitrary routes.
        var destination = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        destination.path = "/api/file-download/" + file.name
        guard let url = destination.url else { throw FileFailure(message: "无法生成文件下载地址") }
        return url
    }

    static func identity(_ file: LibraryFile, server base: URL) throws -> String {
        _ = try downloadURL(file, server: base)
        // Keep the exact old identity for existing indexes without a version.
        var key = try server(base).absoluteString + "\n" + file.name + "\n" + String(file.size)
        if let version = file.version { key += "\n" + version }
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func downloadRequest(_ file: LibraryFile, server base: URL) throws -> URLRequest {
        var request = URLRequest(url: try downloadURL(file, server: base))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let version = file.version { request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match") }
        return request
    }

    static func remoteDeleteRequest(_ record: StoredFile) throws -> URLRequest {
        guard record.file.isImage, let version = record.file.version, validVersion(version),
              let source = URL(string: record.server),
              try server(source).absoluteString == record.server,
              try identity(record.file, server: source) == record.id else {
            throw FileFailure(message: "此图片尚未校验服务器版本，请更新服务端并重新下载后再删除远程图片")
        }
        var components = URLComponents(url: try downloadURL(record.file, server: source), resolvingAgainstBaseURL: false)!
        components.path = "/api/files/" + record.file.name
        guard let url = components.url else { throw FileFailure(message: "无法生成远程图片删除地址") }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 30
        request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match")
        return request
    }

    static func validateRemoteDeletion(data: Data, response: URLResponse, request: URLRequest, name: String) throws {
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw FileFailure(message: "远程删除响应地址无效")
        }
        if http.statusCode == 412 {
            throw FileFailure(message: "服务器图片已变化，已保留远程文件；刷新并下载新版本后重试")
        }
        if http.statusCode == 404 { throw FileFailure(message: "服务器图片不存在，未计为删除成功") }
        if http.statusCode == 405 || http.statusCode == 428 {
            throw FileFailure(message: "服务器暂不支持此版本的图片删除，请更新服务端")
        }
        struct Result: Decodable { let deleted: String }
        guard http.statusCode == 200,
              let result = try? JSONDecoder().decode(Result.self, from: data), result.deleted == name else {
            throw FileFailure(message: "服务器未确认删除图片（HTTP \(http.statusCode)），请刷新列表核实")
        }
    }

    static func filename(_ file: LibraryFile, server base: URL) throws -> String {
        var name = ""
        for character in file.name {
            let next = String(character)
            if name.utf8.count + next.utf8.count > 180 { break }
            name += next
        }
        return String(try identity(file, server: base).prefix(24)) + "_" + (name.isEmpty ? "file" : name)
    }

    static func catalog(_ data: Data, server base: URL) throws -> [LibraryFile] {
        let decoded = try JSONDecoder().decode(FileEnvelope.self, from: data).files
        var names = Set<String>()
        return decoded.filter { file in
            (try? downloadURL(file, server: base)) != nil && names.insert(file.name).inserted
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

/// File I/O stays off the main actor; only completed files enter the durable index.
actor FileStorage {
    let folder: URL
    private let manager = FileManager.default
    private var records: [String: StoredFile]?
    private var index: URL { folder.appendingPathComponent(".nice-files-index.json") }
    private var journal: URL { folder.appendingPathComponent(".nice-files-transaction.json") }

    init(folder: URL? = nil) {
        self.folder = folder ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Files", isDirectory: true)
    }

    func scan() throws -> [StoredFile] {
        try load()
        let present = try records!.values.filter { record in
            guard let info = try metadata(url(record)) else { return false }
            return info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) && info.st_size == record.file.size
        }
        if present.count != records!.count {
            let fresh = Dictionary(uniqueKeysWithValues: present.map { ($0.id, $0) })
            try save(fresh)
            records = fresh
        }
        return present.sorted { $0.installedAt > $1.installedAt }
    }

    func localURL(_ record: StoredFile) throws -> URL {
        try load()
        guard records![record.id] == record, let info = try metadata(url(record)),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size == record.file.size else {
            throw FileFailure(message: "本地文件已移动或删除，请刷新列表")
        }
        return url(record)
    }

    /// Compatibility entry point for callers that construct the request separately.
    /// The combined media queue uses remoteImageDeleteRequest directly.
    func verifyRemoteCopy(_ record: StoredFile) throws {
        guard let base = URL(string: record.server) else {
            throw FileFailure(message: "图片来源无效，已保留服务器图片")
        }
        _ = try remoteImageDeleteRequest(record, server: base)
    }

    /// This actor performs the bounded-memory hash off the main actor. The caller
    /// keeps local deletion/replacement locked until the network request finishes.
    /// No local bytes or index records are removed by this operation.
    func remoteImageDeleteRequest(_ record: StoredFile, server base: URL) throws -> URLRequest {
        try Task.checkCancellation()
        try load()
        let expectedServer = try FilePolicy.server(base)
        guard records![record.id] == record, record.file.isImage, record.file.size > 0,
              let recordedServer = URL(string: record.server),
              (try? FilePolicy.server(recordedServer)) == expectedServer else {
            throw FileFailure(message: "图片副本或服务器已变化，请刷新后重试")
        }
        try validate(record)
        // Reuse the versioned download/delete protocol shared with the full app.
        // Legacy records remain readable, but cannot authorize remote deletion.
        let request = try FilePolicy.remoteDeleteRequest(record)

        // Pin the real directory and open its child without following substituted
        // links. O_NONBLOCK prevents an externally substituted FIFO from hanging.
        let directory = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw fileAccessError() }
        defer { Darwin.close(directory) }
        var directoryBefore = stat()
        guard fstat(directory, &directoryBefore) == 0 else { throw fileAccessError() }
        guard directoryBefore.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw FileFailure(message: "本地图片目录已变化，请重试")
        }
        var locationBefore = stat()
        guard fstatat(directory, record.filename, &locationBefore, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw fileAccessError()
        }
        guard locationBefore.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              locationBefore.st_size == record.file.size else {
            throw FileFailure(message: "本地图片缺失、不完整或已变成链接，保留服务器图片")
        }
        let descriptor = openat(directory, record.filename, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw fileAccessError() }
        defer { Darwin.close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0 else { throw fileAccessError() }
        guard sameFileSnapshot(before, locationBefore) else {
            throw FileFailure(message: "本地图片正在变化，保留服务器图片")
        }

        var hash = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        var total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress!, $0.count) }
            if count < 0 {
                if errno == EINTR { continue }
                throw fileAccessError()
            }
            if count == 0 { break }
            guard Int64(count) <= record.file.size - total else {
                throw FileFailure(message: "本地图片大小已变化，保留服务器图片")
            }
            total += Int64(count)
            hash.update(data: Data(buffer.prefix(count)))
        }
        var after = stat()
        var locationAfter = stat()
        guard fstat(descriptor, &after) == 0,
              fstatat(directory, record.filename, &locationAfter, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw fileAccessError()
        }
        guard total == record.file.size, sameFileSnapshot(before, after), sameFileSnapshot(before, locationAfter),
              let currentDirectory = try metadata(folder),
              currentDirectory.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR),
              currentDirectory.st_dev == directoryBefore.st_dev,
              currentDirectory.st_ino == directoryBefore.st_ino else {
            throw FileFailure(message: "核验期间本地图片已变化，保留服务器图片")
        }
        try Task.checkCancellation()
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest == record.file.version else {
            throw FileFailure(message: "本地图片内容已变化，已保留服务器图片；请重新下载后再试")
        }
        return request
    }

    private func sameFileSnapshot(_ lhs: stat, _ rhs: stat) -> Bool {
        lhs.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG)
            && lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino
            && lhs.st_mode == rhs.st_mode && lhs.st_nlink == rhs.st_nlink && lhs.st_size == rhs.st_size
            && lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec
            && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec
            && lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec
            && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
    }

    private func fileAccessError() -> FileFailure {
        FileFailure(message: "无法核验本地图片（系统错误 \(errno)），保留服务器图片")
    }

    func install(_ temporary: URL, response: HTTPURLResponse, file: LibraryFile,
                 server base: URL, installationID: UUID) throws -> StoredFile {
        defer { _ = Darwin.unlink(temporary.path) }
        let expectedURL = try FilePolicy.downloadURL(file, server: base)
        guard response.statusCode == 200, response.url == expectedURL,
              response.value(forHTTPHeaderField: "Content-Range") == nil,
              response.expectedContentLength < 0 || response.expectedContentLength == file.size,
              response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
              let info = try metadata(temporary), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size == file.size else {
            throw FileFailure(message: "下载失败或文件大小不一致，请刷新后重试")
        }
        if let version = file.version {
            guard response.value(forHTTPHeaderField: "ETag") == "\"" + version + "\"",
                  try contentVersion(temporary) == version else {
                throw FileFailure(message: "图片版本或内容校验失败，请刷新服务器列表后重试")
            }
        }
        try load()
        let record = StoredFile(id: try FilePolicy.identity(file, server: base), file: file,
                                server: try FilePolicy.server(base).absoluteString,
                                filename: try FilePolicy.filename(file, server: base),
                                installedAt: Date(), installationID: installationID)
        let target = url(record)
        let oldExists = try regularFileExists(target)
        let previous = records!
        let transaction = FileTransaction(operation: .install, record: record, hadOriginal: oldExists, token: UUID())
        let backup = folder.appendingPathComponent(transaction.backupName)
        try saveJournal(transaction)
        do {
            if oldExists { try manager.moveItem(at: target, to: backup) }
            try manager.moveItem(at: temporary, to: target)
            var next = records!
            next[record.id] = record
            try save(next)
            records = next
            // The manifest is the commit point. Recovery can finish cleanup after
            // process termination at any earlier or later file-system operation.
            try? recover(transaction, committed: next)
            return record
        } catch {
            try? recover(transaction, committed: previous)
            records = previous
            throw error
        }
    }

    func remove(_ record: StoredFile) throws {
        try load()
        // A stale dialog or cancelled callback cannot delete a newer installation.
        guard records![record.id] == record else { return }
        let target = url(record)
        let exists = try regularFileExists(target)
        let previous = records!
        let transaction = FileTransaction(operation: .remove, record: record, hadOriginal: exists, token: UUID())
        let backup = folder.appendingPathComponent(transaction.backupName)
        try saveJournal(transaction)
        do {
            if exists { try manager.moveItem(at: target, to: backup) }
            var next = records!
            next.removeValue(forKey: record.id)
            try save(next)
            records = next
            try? recover(transaction, committed: next)
        } catch {
            try? recover(transaction, committed: previous)
            records = previous
            throw error
        }
    }

    private func url(_ record: StoredFile) -> URL { folder.appendingPathComponent(record.filename) }

    private func contentVersion(_ url: URL) throws -> String {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FileFailure(message: "图片已不再是普通文件，已停止操作")
        }
        var digest = SHA256()
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty { digest.update(data: bytes) }
        var after = stat()
        guard fstat(descriptor, &after) == 0, let current = try metadata(url),
              before.st_dev == after.st_dev, before.st_ino == after.st_ino, before.st_size == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
              current.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), current.st_dev == after.st_dev,
              current.st_ino == after.st_ino, current.st_size == after.st_size,
              current.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              current.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              current.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw FileFailure(message: "校验期间图片已变化，请刷新后重试")
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func load() throws {
        try prepare()
        if records != nil {
            if try metadata(journal) == nil { return }
        }
        let decoded: [StoredFile]
        let indexExists = try regularFileExists(index)
        if indexExists {
            decoded = try JSONDecoder().decode([StoredFile].self, from: Data(contentsOf: index))
        } else { decoded = [] }
        var result: [String: StoredFile] = [:]
        for record in decoded {
            try validate(record)
            result[record.id] = record
        }
        if try regularFileExists(journal) {
            let transaction = try JSONDecoder().decode(FileTransaction.self, from: Data(contentsOf: journal))
            try validate(transaction.record)
            guard indexExists || (transaction.operation == .install && !transaction.hadOriginal) else {
                throw FileFailure(message: "文件索引缺失，无法确认操作是否完成；原件备份与恢复记录已保留")
            }
            try recover(transaction, committed: result)
        }
        records = result
    }

    private func validate(_ record: StoredFile) throws {
        guard let server = URL(string: record.server),
              (try? FilePolicy.identity(record.file, server: server)) == record.id,
              (try? FilePolicy.filename(record.file, server: server)) == record.filename else {
            throw FileFailure(message: "文件索引含有无效路径")
        }
    }

    private func saveJournal(_ transaction: FileTransaction) throws {
        _ = try regularFileExists(journal)
        try JSONEncoder().encode(transaction).write(to: journal, options: .atomic)
    }

    private func recover(_ transaction: FileTransaction, committed: [String: StoredFile]) throws {
        let target = url(transaction.record)
        let backup = folder.appendingPathComponent(transaction.backupName)
        let isCommitted = transaction.operation == .install
            ? committed[transaction.record.id] == transaction.record
            : committed[transaction.record.id] != transaction.record
        if isCommitted {
            try unlinkRegular(backup)
        } else if try regularFileExists(backup) {
            if transaction.operation == .install { try unlinkRegular(target) }
            else if try regularFileExists(target) {
                throw FileFailure(message: "文件恢复遇到同名副本，已保留两份文件")
            }
            try manager.moveItem(at: backup, to: target)
        } else if transaction.operation == .install && !transaction.hadOriginal {
            try unlinkRegular(target)
        }
        try unlinkRegular(journal)
    }

    private func regularFileExists(_ url: URL) throws -> Bool {
        guard let info = try metadata(url) else { return false }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw FileFailure(message: "文件位置已变成目录或链接，操作已停止")
        }
        return true
    }

    private func unlinkRegular(_ url: URL) throws {
        guard try regularFileExists(url) else { return }
        guard Darwin.unlink(url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    private func prepare() throws {
        if let info = try metadata(folder) {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw FileFailure(message: "本地文件目录不可用")
            }
        } else { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        var target = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
    }

    private func save(_ next: [String: StoredFile]) throws {
        if let info = try metadata(index), info.st_mode & mode_t(S_IFMT) != mode_t(S_IFREG) {
            throw FileFailure(message: "文件索引不可写")
        }
        try JSONEncoder().encode(next.values.sorted { $0.id < $1.id }).write(to: index, options: .atomic)
    }

    private func metadata(_ url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
