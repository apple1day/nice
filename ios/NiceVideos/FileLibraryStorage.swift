import Foundation
import CryptoKit

enum LibraryFileKind: String, Codable { case image, file }

struct LibraryFile: Codable, Identifiable, Hashable {
    let name: String
    let size: Int64
    let contentType: String
    let downloadUrl: String
    let kind: LibraryFileKind
    var id: String { name }
    var sizeLabel: String { ByteCountFormatter.string(fromByteCount: size, countStyle: .file) }
    var isImage: Bool { kind == .image && FileLibraryPolicy.imageExtensions.contains((name as NSString).pathExtension.lowercased()) }

    func storageID(server: URL) -> String {
        FileLibraryPolicy.digest(server.absoluteString + "\n" + name + "\n" + String(size))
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
    }
}

enum LibraryFileState: String, Codable { case downloading, complete, failed, missing }

struct LibraryFileRecord: Codable, Identifiable, Equatable {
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

// Independent of the video library: these payloads never become playback items.
// Every source and file version gets its own directory, including on case-insensitive APFS.
final class FileLibraryStorage {
    let root: URL
    let filesDirectory: URL
    private let fm = FileManager.default
    private var manifest: URL { root.appendingPathComponent("files.json") }
    private var removals: URL { root.appendingPathComponent("removals", isDirectory: true) }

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

    func install(temp: URL, response: URLResponse?, record: LibraryFileRecord) throws {
        try FileLibraryPolicy.validateResponse(response, for: record)
        guard try itemType(temp) == .typeRegular,
              (try fm.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)?.int64Value == record.file.size else {
            throw ClientError("下载内容不完整或大小不匹配，请刷新列表后重试。")
        }
        let destination = try payloadURL(for: record, createDirectories: true)
        guard try itemType(destination) == nil else { throw ClientError("本地已有该文件，请先删除后再下载。") }
        try fm.moveItem(at: temp, to: destination)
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
