import CryptoKit
import Darwin
import Foundation

struct LibraryFile: Codable, Equatable, Sendable, Identifiable {
    let name: String
    let size: Int64
    let contentType: String
    let downloadUrl: String
    let kind: String
    var id: String { name }
    var isImage: Bool {
        kind == "image" && FilePolicy.imageExtensions.contains((name as NSString).pathExtension.lowercased())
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

    static func downloadURL(_ file: LibraryFile, server base: URL) throws -> URL {
        let base = try server(base)
        guard validName(file.name), file.size >= 0, ["image", "file"].contains(file.kind),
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
        let key = try server(base).absoluteString + "\n" + file.name + "\n" + String(file.size)
        return SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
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
