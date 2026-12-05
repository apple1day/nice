import Foundation
import CryptoKit
import Darwin

enum LibraryFileKind: String, Codable, Sendable { case image, file }

struct LibraryFile: Codable, Identifiable, Hashable, Sendable {
    let name: String
    let size: Int64
    let contentType: String
    let downloadUrl: String
    let kind: LibraryFileKind
    let version: String?
    var id: String { name }
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    var isImage: Bool { kind == .image && FileLibraryPolicy.imageExtensions.contains((name as NSString).pathExtension.lowercased()) }

    init(name: String, size: Int64, contentType: String, downloadUrl: String,
         kind: LibraryFileKind, version: String? = nil) {
        self.name = name
        self.size = size
        self.contentType = contentType
        self.downloadUrl = downloadUrl
        self.kind = kind
        self.version = version
    }

    func storageID(server: URL) -> String {
        let legacy = server.absoluteString + "\n" + name + "\n" + String(size)
        // Keep every pre-version manifest and payload at its original identity.
        return FileLibraryPolicy.digest(legacy + (version.map { "\n" + $0 } ?? ""))
    }
}

struct LibraryFileEnvelope: Decodable { let files: [LibraryFile] }

enum FileLibraryPolicy {
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "avif"]

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func validate(_ file: LibraryFile) throws {
        guard !file.name.isEmpty, !file.name.hasPrefix("."), file.name.utf8.count <= 255,
              !file.name.contains("/"), !file.name.contains("\\"),
              !file.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              file.size >= 0 else { throw ClientError("服务器返回了无效的文件名或大小。") }
        guard file.kind != .image || file.isImage else {
            throw ClientError("服务器返回了不受支持的图片类型。")
        }
        if let version = file.version {
            guard version.count == 64, version.allSatisfy({ "0123456789abcdef".contains($0) }) else {
                throw ClientError("服务器返回了无效的图片版本，请更新服务端后重试。")
            }
        }
    }

    static func downloadURL(for file: LibraryFile, server: URL) throws -> URL {
        try validate(file)
        let endpoint = try ServerAddress.endpoint(file.downloadUrl, on: server)
        guard let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              parts.path == "/api/file-download/" + file.name,
              parts.query == nil else { throw ClientError("服务器返回了无效的文件下载地址。") }
        return endpoint
    }

    static func validateResponse(_ response: URLResponse?, for record: LibraryFileRecord) throws {
        guard let http = response as? HTTPURLResponse else { throw ClientError("服务器未返回有效的下载响应。") }
        guard http.statusCode == 200 else { throw ClientError("文件下载失败（HTTP \(http.statusCode)）。") }
        let expected = try downloadURL(for: record.file, server: ServerAddress.normalize(record.server))
        guard let received = http.url,
              received.scheme == expected.scheme, received.host == expected.host, received.port == expected.port,
              URLComponents(url: received, resolvingAgainstBaseURL: false)?.path == URLComponents(url: expected, resolvingAgainstBaseURL: false)?.path,
              received.query == nil, received.fragment == nil,
              http.value(forHTTPHeaderField: "Content-Range") == nil else {
            throw ClientError("下载响应地址或范围不匹配，请刷新列表后重试。")
        }
        if http.expectedContentLength >= 0 && http.expectedContentLength != record.file.size {
            throw ClientError("文件大小已变化，请刷新服务器列表后重试。")
        }
        if let version = record.file.version,
           http.value(forHTTPHeaderField: "ETag") != "\"" + version + "\"" {
            throw ClientError("图片版本已变化或服务器未返回版本，请刷新列表后重新下载。")
        }
    }

    static func deleteRequest(for file: LibraryFile, server: URL) throws -> URLRequest {
        _ = try downloadURL(for: file, server: server)
        guard file.isImage, let version = file.version else {
            throw ClientError("这张图片没有可核验的版本，请更新服务端、刷新列表并重新下载后再删除远程图片。")
        }
        var path = URLComponents()
        path.path = "/api/files/" + file.name
        var request = URLRequest(url: try ServerAddress.endpoint(path.percentEncodedPath, on: server))
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match")
        return request
    }

    static func validateDeletionResponse(_ response: URLResponse?, data: Data,
                                         for file: LibraryFile, server: URL) throws {
        let expected = try deleteRequest(for: file, server: server).url!
        guard let http = response as? HTTPURLResponse,
              let received = http.url,
              received.scheme == expected.scheme, received.host == expected.host, received.port == expected.port,
              URLComponents(url: received, resolvingAgainstBaseURL: false)?.path == URLComponents(url: expected, resolvingAgainstBaseURL: false)?.path,
              received.query == nil, received.fragment == nil else {
            throw ClientError("服务器删除响应地址不匹配，未确认删除。")
        }
        switch http.statusCode {
        case 200: break
        case 412: throw ClientError("服务器上的图片已被替换，已保留新图片；请刷新列表。")
        case 404: throw ClientError("服务器上已无此图片，或服务端尚未支持图片删除；请刷新列表并检查服务端版本。")
        case 405, 428: throw ClientError("服务端尚未支持当前图片删除方式，请更新服务端。")
        default: throw ClientError("远程图片删除失败（HTTP \(http.statusCode)）。")
        }
        struct DeletedFile: Decodable { let deleted: String }
        guard let result = try? JSONDecoder().decode(DeletedFile.self, from: data), result.deleted == file.name else {
            throw ClientError("服务器未确认删除指定图片，请更新服务端并刷新列表。")
        }
    }

    static func digestFile(at url: URL) throws -> String {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw ClientError("图片已不再是普通文件，已停止操作。")
        }
        var hash = SHA256()
        while let data = try handle.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        try Task.checkCancellation()
        var after = stat()
        var current = stat()
        func matches(_ lhs: stat, _ rhs: stat) -> Bool {
            lhs.st_dev == rhs.st_dev && lhs.st_ino == rhs.st_ino && lhs.st_size == rhs.st_size &&
                lhs.st_mtimespec.tv_sec == rhs.st_mtimespec.tv_sec && lhs.st_mtimespec.tv_nsec == rhs.st_mtimespec.tv_nsec &&
                lhs.st_ctimespec.tv_sec == rhs.st_ctimespec.tv_sec && lhs.st_ctimespec.tv_nsec == rhs.st_ctimespec.tv_nsec
        }
        guard fstat(descriptor, &after) == 0, lstat(url.path, &current) == 0,
              current.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              matches(before, after), matches(after, current) else {
            throw ClientError("核验期间图片已变化，已停止操作，请刷新后重试。")
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum LibraryFileState: String, Codable, Sendable { case downloading, complete, failed, missing }

struct LibraryFileRecord: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let file: LibraryFile
    let server: String
    var attempt: String
    var state: LibraryFileState
    var message: String?
    var downloadedAt: Date?
    var taskToken: String { id + "|" + attempt }

    init(file: LibraryFile, server: URL) {
        self.file = file
        self.server = server.absoluteString
        id = file.storageID(server: server)
        attempt = UUID().uuidString
        state = .downloading
    }
}

private struct LibraryFileManifest: Codable {
    var version = 1
    let records: [LibraryFileRecord]
}

fileprivate struct FileDownloadIdentity: Equatable, Sendable {
    let device: Int64
    let inode: UInt64
    let size: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64
    let changedSeconds: Int64
    let changedNanoseconds: Int64

    init(at url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw ClientError("下载内容不是普通文件。") }
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }
}

struct ValidatedLibraryDownload: Sendable {
    let location: URL
    let record: LibraryFileRecord
    fileprivate let identity: FileDownloadIdentity
}

// Independent of the video library: these payloads never become playback items.
// Every source and file version gets its own directory, including on case-insensitive APFS.
final class FileLibraryStorage {
    let root: URL
    let filesDirectory: URL
    private let fm = FileManager.default
    private var manifest: URL { root.appendingPathComponent("files.json") }
    private var removals: URL { root.appendingPathComponent("removals", isDirectory: true) }
    private var downloadStaging: URL { root.appendingPathComponent("download-staging", isDirectory: true) }

    init(root: URL? = nil, documents: URL? = nil) throws {
        self.root = try root ?? FileManager.default.url(for: .applicationSupportDirectory,
            in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("FileLibrary", isDirectory: true)
        let documents = try documents ?? root?.appendingPathComponent("Documents", isDirectory: true)
            ?? FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        filesDirectory = documents.appendingPathComponent("Files", isDirectory: true)
        try ensureDirectory(self.root)
        // An unavailable user-visible folder must not hide the private index.
        try? ensureDirectory(filesDirectory)
    }

    private func itemType(_ url: URL) throws -> FileAttributeType? {
        try LocalRemovalTransaction.itemType(at: url)
    }

    private func ensureDirectory(_ url: URL) throws {
        if let type = try itemType(url) {
            guard type == .typeDirectory else { throw ClientError("文件目录被其他文件或链接占用。") }
        } else {
            try fm.createDirectory(at: url, withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        }
    }

    private func validate(_ record: LibraryFileRecord) throws {
        let server = try ServerAddress.normalize(record.server)
        _ = try FileLibraryPolicy.downloadURL(for: record.file, server: server)
        guard record.server == server.absoluteString, record.id == record.file.storageID(server: server),
              UUID(uuidString: record.attempt) != nil else { throw ClientError("本地文件索引无效。") }
    }

    func payloadURL(for record: LibraryFileRecord, createDirectories: Bool = false) throws -> URL {
        try validate(record)
        let source = filesDirectory.appendingPathComponent(FileLibraryPolicy.digest(record.server), isDirectory: true)
        let directory = source.appendingPathComponent(record.id, isDirectory: true)
        for parent in [filesDirectory, source, directory] {
            if createDirectories { try ensureDirectory(parent) }
            else if let type = try itemType(parent), type != .typeDirectory {
                throw ClientError("本地文件目录已变化，无法访问。")
            }
        }
        return directory.appendingPathComponent(record.file.name, isDirectory: false)
    }

    func verifiedURL(for record: LibraryFileRecord) throws -> URL? {
        let url = try payloadURL(for: record)
        guard let type = try itemType(url) else { return nil }
        guard type == .typeRegular else { throw ClientError("本地路径不是普通文件。") }
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == record.file.size else { return nil }
        return url
    }

    func verifiedImageURL(for record: LibraryFileRecord) throws -> URL {
        guard record.state == .complete, record.file.isImage, let version = record.file.version,
              let url = try verifiedURL(for: record), try FileLibraryPolicy.digestFile(at: url) == version,
              try verifiedURL(for: record) == url else {
            throw ClientError("本地图片缺失、内容已变化或没有版本记录，已保留服务器图片。")
        }
        return url
    }

    func loadRecords() throws -> [LibraryFileRecord] {
        guard let type = try itemType(manifest) else {
            // Without the commit-point index, a staged payload could be the only
            // surviving original. Never infer an authorized deletion from absence.
            if let stagedType = try itemType(removals) {
                guard stagedType == .typeDirectory,
                      try fm.contentsOfDirectory(at: removals, includingPropertiesForKeys: nil).isEmpty else {
                    throw ClientError("本地文件索引缺失，但存在删除暂存文件；已保留原文件，请勿卸载 App。")
                }
            }
            return []
        }
        guard type == .typeRegular else { throw ClientError("本地文件索引不是普通文件。") }
        let decoded = try JSONDecoder().decode(LibraryFileManifest.self, from: Data(contentsOf: manifest))
        guard decoded.version == 1 else { throw ClientError("本地文件索引版本暂不受支持。") }
        try validateRecords(decoded.records)
        try recoverRemovals(records: decoded.records)
        return decoded.records
    }

    // Call before adding a new downloading record. A previously committed
    // removal may still own the same ID in staging after an unlink failure.
    // Recovery must use the old on-disk index, never the proposed new record.
    func prepareForDownload() throws {
        _ = try loadRecords()
    }

    private func validateRecords(_ records: [LibraryFileRecord]) throws {
        guard Set(records.map(\.id)).count == records.count else { throw ClientError("本地文件索引存在重复记录。") }
        for record in records { try validate(record) }
    }

    func saveRecords(_ records: [LibraryFileRecord]) throws {
        try validateRecords(records)
        try ensureDirectory(root)
        if let type = try itemType(manifest), type != .typeRegular { throw ClientError("本地文件索引路径被占用。") }
        try JSONEncoder().encode(LibraryFileManifest(records: records)).write(to: manifest, options: .atomic)
    }

    // URLSession deletes its temporary download after the delegate returns.
    // Move it into an app-private, unique path before starting background work.
    func stageDownload(temp: URL, record: LibraryFileRecord) throws -> URL {
        try validate(record)
        _ = try FileDownloadIdentity(at: temp)
        try ensureDirectory(downloadStaging)
        let location = downloadStaging.appendingPathComponent(UUID().uuidString)
        try fm.moveItem(at: temp, to: location)
        return location
    }

    // Called once when restoring this store, before starting any new transfer.
    // Only our UUID-named ordinary staging files are eligible for cleanup.
    func clearAbandonedDownloadStaging() throws {
        guard let type = try itemType(downloadStaging) else { return }
        guard type == .typeDirectory else { throw ClientError("下载暂存目录异常，已保留现有文件。") }
        for file in try fm.contentsOfDirectory(at: downloadStaging, includingPropertiesForKeys: nil) {
            if UUID(uuidString: file.lastPathComponent) != nil, try itemType(file) == .typeRegular {
                try fm.removeItem(at: file)
            }
        }
    }

    // Pure file validation: execute off the main queue. The immutable witness
    // lets the short final commit detect replacement during the actor hop.
    static func validateDownload(temp: URL, response: URLResponse?, record: LibraryFileRecord) throws -> ValidatedLibraryDownload {
        try FileLibraryPolicy.validateResponse(response, for: record)
        let identity = try FileDownloadIdentity(at: temp)
        guard identity.size == record.file.size else {
            throw ClientError("下载内容不完整或大小不匹配，请刷新列表后重试。")
        }
        if let version = record.file.version, try FileLibraryPolicy.digestFile(at: temp) != version {
            throw ClientError("图片内容与服务器版本不一致，请刷新列表后重新下载。")
        }
        guard try FileDownloadIdentity(at: temp) == identity else { throw ClientError("校验期间下载文件已变化，请重新下载。") }
        return ValidatedLibraryDownload(location: temp, record: record, identity: identity)
    }

    func installValidated(_ download: ValidatedLibraryDownload, record: LibraryFileRecord) throws {
        guard download.record == record, try FileDownloadIdentity(at: download.location) == download.identity else {
            throw ClientError("下载内容或任务已变化，请重新下载。")
        }
        let destination = try payloadURL(for: record, createDirectories: true)
        guard try itemType(destination) == nil else { throw ClientError("本地已有该文件，请先删除后再下载。") }
        try fm.moveItem(at: download.location, to: destination)
    }

    func install(temp: URL, response: URLResponse?, record: LibraryFileRecord) throws {
        try installValidated(Self.validateDownload(temp: temp, response: response, record: record), record: record)
    }

    // The manifest is the commit point. A failed write restores the payload;
    // a process exit is recovered from the staging directory on next launch.
    func remove(_ record: LibraryFileRecord, remaining: [LibraryFileRecord]) throws -> String? {
        let file = try payloadURL(for: record)
        try ensureDirectory(removals)
        let staged = removals.appendingPathComponent(record.id)
        guard try itemType(staged) == nil else { throw ClientError("此文件有未完成的删除，请重新打开 App 后重试。") }
        let type = try itemType(file)
        guard type == nil || type == .typeRegular else { throw ClientError("本地路径不是普通文件，已停止删除。") }
        if type != nil { try fm.moveItem(at: file, to: staged) }
        do { try saveRecords(remaining) }
        catch {
            if type != nil {
                do { try fm.moveItem(at: staged, to: file) }
                catch { throw ClientError("索引保存失败，原文件已保留在删除暂存目录，请重新打开 App 恢复。") }
            }
            throw error
        }
        if type != nil {
            do { try fm.removeItem(at: staged) }
            catch { return "记录已删除；空间将在重新打开 App 后继续清理。" }
        }
        return nil
    }

    private func recoverRemovals(records: [LibraryFileRecord]) throws {
        guard let type = try itemType(removals) else { return }
        guard type == .typeDirectory else { throw ClientError("删除暂存目录异常，请保留现有文件。") }
        let referenced = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0) })
        for staged in try fm.contentsOfDirectory(at: removals, includingPropertiesForKeys: nil) {
            guard staged.lastPathComponent.count == 64,
                  staged.lastPathComponent.allSatisfy({ "0123456789abcdef".contains($0) }),
                  try itemType(staged) == .typeRegular else { throw ClientError("删除暂存文件异常，请保留现有文件。") }
            if let record = referenced[staged.lastPathComponent] {
                let original = try payloadURL(for: record, createDirectories: true)
                guard try itemType(original) == nil else { throw ClientError("原文件与删除暂存文件同时存在，已保留两份文件。") }
                try fm.moveItem(at: staged, to: original)
            } else { try fm.removeItem(at: staged) }
        }
    }
}
