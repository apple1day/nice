import CryptoKit
import Darwin
import Foundation

struct Video: Codable, Identifiable, Equatable, Sendable {
    let name: String
    let size: Int64
    let contentType: String
    let downloadUrl: String
    let version: String?
    var id: String { name }

    init(name: String, size: Int64, contentType: String, downloadUrl: String, version: String? = nil) {
        self.name = name
        self.size = size
        self.contentType = contentType
        self.downloadUrl = downloadUrl
        self.version = version
    }

    static let extensions: Set<String> = [
        "mp4", "mov", "m4v", "mkv", "avi", "webm", "ogg", "flv", "wmv", "ts"
    ]
    static func supportsFilename(_ name: String) -> Bool {
        extensions.contains((name as NSString).pathExtension.lowercased())
    }
    var supported: Bool {
        size > 0 && Self.supportsFilename(name)
            && !contentType.lowercased().contains("mpegurl")
    }
}

struct Envelope: Decodable { let videos: [Video] }

struct CatalogEntry: Identifiable, Equatable, Sendable {
    let video: Video
    let filename: String
    let supported: Bool
    let server: String?
    var id: String { video.name }

    init(video: Video, filename: String, supported: Bool, server: String? = nil) {
        self.video = video
        self.filename = filename
        self.supported = supported
        self.server = server
    }

    func matches(_ local: LocalVideo) -> Bool {
        guard local.name == filename, local.size == video.size else { return false }
        // Legacy files remain available offline. A versioned catalog can only
        // match a receipt written after that exact response was installed.
        guard video.version != nil else { return true }
        return local.downloadReceipt?.matches(self, local: local) == true
    }
}

// A confirmation refers to the exact file the user saw, including replacements
// with the same filename and byte count. Access-time changes do not invalidate it.
struct LocalVideoIdentity: Codable, Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
        modifiedSeconds = info.st_mtimespec.tv_sec
        modifiedNanoseconds = info.st_mtimespec.tv_nsec
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }

    func isSameFileAfterMove(as other: Self) -> Bool {
        device == other.device && inode == other.inode
            && modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

struct VideoDownloadReceipt: Codable, Equatable, Sendable {
    let video: Video
    let server: String
    let filename: String
    let identity: LocalVideoIdentity
    let installationID: UUID

    func matches(_ entry: CatalogEntry, local: LocalVideo) -> Bool {
        guard let version = video.version, VideoVersionPolicy.validVersion(version) else { return false }
        return entry.supported && entry.video == video && entry.server == server
            && entry.filename == filename && local.name == filename && local.size == video.size
            && local.identity == identity && local.downloadReceipt == self
    }
}

struct VideoRemoteDeletionSnapshot: Equatable, Sendable {
    let entry: CatalogEntry
    let local: LocalVideo

    init?(entry: CatalogEntry, local: LocalVideo) {
        guard local.downloadReceipt?.matches(entry, local: local) == true else { return nil }
        self.entry = entry
        self.local = local
    }
}

struct LocalVideo: Identifiable, Equatable, Sendable {
    let url: URL
    let size: Int64
    let name: String
    let identity: LocalVideoIdentity?
    let downloadReceipt: VideoDownloadReceipt?
    var id: URL { url }
    var displayName: String {
        let prefix = name.prefix(16)
        guard prefix.count == 16, prefix.allSatisfy(\.isHexDigit), name.dropFirst(16).first == "_" else { return name }
        return String(name.dropFirst(17))
    }

    init(url: URL, size: Int64, identity: LocalVideoIdentity? = nil, downloadReceipt: VideoDownloadReceipt? = nil) {
        self.url = url
        self.size = size
        self.name = url.lastPathComponent
        self.identity = identity
        self.downloadReceipt = downloadReceipt
    }
}

struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum VideoVersionPolicy {
    static func validVersion(_ value: String) -> Bool {
        value.utf8.count == 64 && value.allSatisfy { "0123456789abcdef".contains($0) }
    }

    static func downloadURL(_ entry: CatalogEntry, base: URL) throws -> URL {
        let video = entry.video
        guard entry.server == base.absoluteString, video.supported,
              ["http", "https"].contains(base.scheme?.lowercased() ?? ""), base.host != nil,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              base.path.isEmpty || base.path == "/",
              video.version.map(validVersion) ?? true,
              !video.name.isEmpty, !video.name.hasPrefix("."),
              !video.name.contains("/"), !video.name.contains("\\"),
              !video.name.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }),
              let route = URLComponents(string: video.downloadUrl), route.scheme == nil, route.host == nil,
              route.query == nil, route.fragment == nil, route.user == nil, route.password == nil,
              route.path == "/api/download/" + video.name,
              let url = URL(string: video.downloadUrl, relativeTo: base)?.absoluteURL,
              url.scheme == base.scheme, url.host == base.host, url.port == base.port else {
            throw Failure(message: "视频版本或下载地址无效，请刷新列表")
        }
        return url
    }

    static func downloadRequest(_ entry: CatalogEntry, base: URL) throws -> URLRequest {
        var request = URLRequest(url: try downloadURL(entry, base: base))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let version = entry.video.version { request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match") }
        return request
    }

    static func deleteRequest(_ snapshot: VideoRemoteDeletionSnapshot, base: URL) throws -> URLRequest {
        let entry = snapshot.entry
        guard snapshot.local.downloadReceipt?.matches(entry, local: snapshot.local) == true,
              let version = entry.video.version, validVersion(version) else {
            throw Failure(message: "此视频缺少下载版本凭据，请更新服务端并重新下载后再清理远程文件")
        }
        var parts = URLComponents(url: try downloadURL(entry, base: base), resolvingAgainstBaseURL: false)!
        parts.path = "/api/videos/" + entry.video.name
        guard let url = parts.url else { throw Failure(message: "视频删除地址无效") }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 300
        request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match")
        return request
    }

    static func preflightRequest(_ snapshot: VideoRemoteDeletionSnapshot, base: URL) throws -> URLRequest {
        _ = try deleteRequest(snapshot, base: base)
        var request = try downloadRequest(snapshot.entry, base: base)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 30
        return request
    }

    static func validatePreflight(_ response: HTTPURLResponse, request: URLRequest) throws {
        guard response.url == request.url else { throw Failure(message: "视频版本确认响应地址无效") }
        if response.statusCode == 412 {
            throw Failure(message: "服务器视频已变化，已保留远程文件；刷新并下载新版本后重试")
        }
        guard response.statusCode == 200, response.value(forHTTPHeaderField: "X-Nice-Video-Version") == "1",
              let expected = request.value(forHTTPHeaderField: "If-Match"),
              response.value(forHTTPHeaderField: "ETag") == expected else {
            throw Failure(message: "服务器未确认视频版本保护，未发送删除请求，请更新服务端并重试")
        }
    }

    static func validateDeletion(_ data: Data, response: HTTPURLResponse, request: URLRequest, name: String) throws {
        guard response.url == request.url else { throw Failure(message: "视频删除响应地址无效") }
        if response.statusCode == 412 {
            throw Failure(message: "服务器视频已变化，已保留远程文件；刷新并下载新版本后重试")
        }
        if response.statusCode == 405 || response.statusCode == 428 {
            throw Failure(message: "服务器暂不支持按视频版本删除，请更新服务端")
        }
        if response.statusCode == 404 { throw Failure(message: "服务器视频不存在，未计为删除成功") }
        struct Result: Decodable { let deleted: String; let version: String }
        guard response.statusCode == 200, response.value(forHTTPHeaderField: "X-Nice-Video-Version") == "1",
              let result = try? JSONDecoder().decode(Result.self, from: data), result.deleted == name,
              "\"" + result.version + "\"" == request.value(forHTTPHeaderField: "If-Match") else {
            throw Failure(message: "服务器未确认删除视频（HTTP \(response.statusCode)），请刷新列表核实")
        }
    }
}

actor VideoFiles {
    private let manager = FileManager.default
    private let customFolder: URL?
    private lazy var folder = customFolder ?? manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Downloads", isDirectory: true)
    private var backupExcluded = false
    private var importsCleaned = false
    private var receipts: [String: VideoDownloadReceipt]?
    private var receiptIndex: URL { folder.appendingPathComponent(".nice-video-downloads.json") }
    private static let importPrefix = ".nicevideos-import-"
    private static let hexDigits = Array("0123456789abcdef".utf8)

    init(folder: URL? = nil) {
        customFolder = folder
    }

    func catalog(data: Data, base: URL) throws -> [CatalogEntry] {
        let videos = try JSONDecoder().decode(Envelope.self, from: data).videos
        var names = Set<String>()
        var entries: [CatalogEntry] = []
        entries.reserveCapacity(videos.count)
        for video in videos {
            guard names.insert(video.name).inserted else { continue }
            let validVersion = video.version.map(VideoVersionPolicy.validVersion) ?? true
            let filename = Self.catalogFilename(video: video, base: base)
            let entry = CatalogEntry(video: video, filename: filename,
                                     supported: video.supported && validVersion, server: base.absoluteString)
            entries.append(entry)
        }
        return entries
    }

    private static func catalogFilename(video: Video, base: URL) -> String {
        // Preserve legacy filenames/marks. Every versioned generation gets
        // its own file so downloading a replacement never destroys an older
        // local copy, even when the remote name and byte count are identical.
        var components: [String] = [base.absoluteString, video.name, String(video.size)]
        if let version = video.version { components.append(version) }
        let key = components.joined(separator: "\n")
        var hex: [UInt8] = []
        hex.reserveCapacity(16)
        for byte in SHA256.hash(data: Data(key.utf8)).prefix(8) {
            hex.append(Self.hexDigits[Int(byte >> 4)])
            hex.append(Self.hexDigits[Int(byte & 0x0f)])
        }
        let prefix = String(decoding: hex, as: UTF8.self)
        let basename = String((video.name as NSString).lastPathComponent.prefix(100))
            .replacingOccurrences(of: "/", with: "_")
        return prefix + "_" + basename
    }

    func scan() throws -> [LocalVideo] {
        try prepareFolder()
        let urls = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                  options: [.skipsHiddenFiles])
        return try urls.compactMap { url -> LocalVideo? in
            guard Video.supportsFilename(url.lastPathComponent) else { return nil }
            // Construct identities the same way as newly installed downloads.
            let file = folder.appendingPathComponent(url.lastPathComponent, isDirectory: false)
            guard let info = try metadata(at: file), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                return nil // A Files app edit may race enumeration; never follow links.
            }
            return localVideo(at: file, info: info)
        }.sorted { $0.name < $1.name }
    }

    func existing(_ entry: CatalogEntry) throws -> LocalVideo? {
        let url = folder.appendingPathComponent(entry.filename, isDirectory: false)
        guard let info = try metadata(at: url), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size == entry.video.size else { return nil }
        let local = localVideo(at: url, info: info)
        return entry.matches(local) ? local : nil
    }

    func install(_ temporary: URL, response: URLResponse, entry: CatalogEntry) throws -> LocalVideo {
        defer { try? manager.removeItem(at: temporary) }
        guard let server = entry.server.flatMap({ URL(string: $0) }), let http = response as? HTTPURLResponse,
              http.url == (try VideoVersionPolicy.downloadURL(entry, base: server)) else {
            throw Failure(message: "视频下载响应地址无效")
        }
        if http.statusCode == 412 { throw Failure(message: "服务器视频已变化，请刷新列表后重新下载") }
        if let version = entry.video.version {
            guard http.value(forHTTPHeaderField: "ETag") == "\"" + version + "\"",
                  http.value(forHTTPHeaderField: "X-Nice-Video-Version") == "1" else {
                throw Failure(message: "视频下载版本未获服务器确认，请更新服务端并重新下载")
            }
        }
        let mime = response.mimeType?.lowercased() ?? ""
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Range") == nil,
              http.expectedContentLength < 0 || http.expectedContentLength == entry.video.size,
              let info = try metadata(at: temporary),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size == entry.video.size,
              !mime.hasPrefix("text/"), !mime.contains("json"), !mime.contains("mpegurl") else {
            throw Failure(message: "下载失败或文件大小不一致，请刷新列表重试")
        }
        try prepareFolder()
        let target = folder.appendingPathComponent(entry.filename, isDirectory: false)
        // URLSession's temporary file and Documents are on the app's data volume.
        // RENAME_EXCL publishes atomically without replacing a file that arrived
        // after the catalog or even after the last local scan. Never sacrifice
        // the user's existing file to obtain a fresh remote-deletion receipt.
        guard Darwin.renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST {
                throw Failure(message: "下载位置已有本地文件，已保留原文件；请先在本地视频中核实并移走或删除后重试")
            }
            throw posixError()
        }
        guard let installed = try metadata(at: target), installed.st_size == info.st_size,
              installed.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              LocalVideoIdentity(installed).isSameFileAfterMove(as: LocalVideoIdentity(info)) else {
            throw Failure(message: "本地视频安装期间已变化，未创建远程清理凭据")
        }
        var updated = receiptRecords()
        if entry.video.version != nil {
            updated[entry.filename] = VideoDownloadReceipt(video: entry.video, server: server.absoluteString,
                filename: entry.filename, identity: LocalVideoIdentity(installed), installationID: UUID())
        } else {
            updated.removeValue(forKey: entry.filename)
        }
        // Publishing bytes before the index is safe: an interrupted/failed
        // index write leaves no matching identity and can never authorize DELETE.
        receipts?.removeValue(forKey: entry.filename)
        try JSONEncoder().encode(Array(updated.values)).write(to: receiptIndex, options: .atomic)
        receipts = updated
        return localVideo(at: target, info: installed)
    }

    func verified(_ entry: CatalogEntry) throws -> Bool {
        try verified(entry, expected: nil)
    }

    func verified(_ snapshot: VideoRemoteDeletionSnapshot) throws -> Bool {
        guard try existing(snapshot.entry) == snapshot.local,
              snapshot.local.downloadReceipt?.matches(snapshot.entry, local: snapshot.local) == true else { return false }
        return try verified(snapshot.entry, expected: snapshot.local)
    }

    private func verified(_ entry: CatalogEntry, expected: LocalVideo?) throws -> Bool {
        guard entry.supported else { return false }
        let url = folder.appendingPathComponent(entry.filename, isDirectory: false)
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT || errno == ELOOP { return false }
            throw posixError()
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError() }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size == entry.video.size else { return false }
        if let expected = expected, expected.identity != LocalVideoIdentity(info) { return false }
        let length = Int(min(512, info.st_size))
        guard let header = try handle.read(upToCount: length), header.count == length else { return false }
        let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))
        let prefix = String(decoding: header, as: UTF8.self).trimmingCharacters(in: whitespace).lowercased()
        guard !["#extm3u", "<html", "<!doctype", "<?xml", "<mpd", "{", "["].contains(where: { prefix.hasPrefix($0) }) else { return false }
        if let expected = expected {
            var after = stat()
            guard fstat(descriptor, &after) == 0, expected.identity == LocalVideoIdentity(after),
                  let pathInfo = try metadata(at: url), expected.identity == LocalVideoIdentity(pathInfo) else { return false }
        }
        return true
    }

    func importVideo(_ source: URL) throws -> LocalVideo {
        guard source.isFileURL, Video.supportsFilename(source.lastPathComponent) else {
            throw Failure(message: "请选择本地视频文件")
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try prepareFolder()
        let temporary = folder.appendingPathComponent(Self.importPrefix + UUID().uuidString + ".tmp")
        defer { try? manager.removeItem(at: temporary) }
        // NSFileCoordinator also materializes a selected iCloud/file-provider file.
        // This synchronous copy runs on this storage actor, never on the main actor.
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: .withoutChanges,
                                       error: &coordinationError) { coordinated in
            do {
                guard let info = try metadata(at: coordinated),
                      info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0 else {
                    throw Failure(message: "此视频为空、已移动或无法读取")
                }
                try manager.copyItem(at: coordinated, to: temporary)
                guard let copied = try metadata(at: temporary),
                      copied.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), copied.st_size == info.st_size else {
                    throw Failure(message: "视频未完整导入，请重试")
                }
            } catch { copyError = error }
        }
        if let error = coordinationError { throw error }
        if let error = copyError { throw error }

        let ext = source.pathExtension
        var stem = source.deletingPathExtension().lastPathComponent
        // Leave room for the extension and a collision suffix within filesystem limits.
        while stem.utf8.count > 180 { stem.removeLast() }
        if stem.isEmpty || stem.hasPrefix(".") { stem = "本地视频" }
        for suffix in 0..<10_000 {
            let name = stem + (suffix == 0 ? "" : " (\(suffix + 1))") + "." + ext
            let target = folder.appendingPathComponent(name, isDirectory: false)
            if try metadata(at: target) != nil { continue }
            do {
                // A completed hidden copy is published in one move; never overwrite
                // downloads or another imported video with the same name.
                try manager.moveItem(at: temporary, to: target)
                guard let info = try metadata(at: target) else { throw Failure(message: "导入的视频已移动，请刷新列表") }
                return localVideo(at: target, info: info)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                continue
            }
        }
        throw Failure(message: "同名视频过多，请重命名后导入")
    }

    func playbackURL(_ item: LocalVideo) throws -> URL {
        guard owns(item), let info = try metadata(at: item.url),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size > 0,
              info.st_size == item.size, item.identity == LocalVideoIdentity(info) else {
            throw Failure(message: "本地视频已改变、移动或为空，请刷新后重试")
        }
        return item.url
    }

    func remove(_ items: [LocalVideo]) -> [LocalVideo] {
        let candidates = items.filter(owns)
        // Pin the parent directory for the entire operation. unlinkat without AT_REMOVEDIR
        // never recursively removes a directory that replaced a listed file.
        let directory = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directory >= 0 else { return errno == ENOENT ? candidates : [] }
        defer { Darwin.close(directory) }
        return candidates.filter { item in
            var info = stat()
            guard fstatat(directory, item.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { return errno == ENOENT }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size == item.size,
                  item.identity == LocalVideoIdentity(info) else { return false }
            return unlinkat(directory, item.name, 0) == 0 || errno == ENOENT
        }
    }

    private func owns(_ item: LocalVideo) -> Bool {
        item.url.isFileURL && item.url.deletingLastPathComponent().standardizedFileURL.path == folder.standardizedFileURL.path
            && Video.supportsFilename(item.name)
    }

    private func localVideo(at url: URL, info: stat) -> LocalVideo {
        let identity = LocalVideoIdentity(info)
        let receipt = receiptRecords()[url.lastPathComponent]
        let valid = receipt?.identity == identity && receipt?.video.size == info.st_size
            && receipt?.filename == url.lastPathComponent
        return LocalVideo(url: url, size: info.st_size, identity: identity, downloadReceipt: valid ? receipt : nil)
    }

    private func receiptRecords() -> [String: VideoDownloadReceipt] {
        if let receipts = receipts { return receipts }
        // Missing, unreadable or corrupt legacy indexes never confer provenance.
        guard let info = try? metadata(at: receiptIndex), info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              let data = try? Data(contentsOf: receiptIndex),
              let decoded = try? JSONDecoder().decode([VideoDownloadReceipt].self, from: data) else {
            receipts = [:]
            return [:]
        }
        var unique: [String: VideoDownloadReceipt] = [:]
        var seen = Set<String>()
        var duplicates = Set<String>()
        for record in decoded {
            if !seen.insert(record.filename).inserted { duplicates.insert(record.filename) }
            else { unique[record.filename] = record }
        }
        for name in duplicates { unique.removeValue(forKey: name) }
        receipts = unique
        return unique
    }

    private func prepareFolder() throws {
        if let directory = try metadata(at: folder) {
            guard directory.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw Failure(message: "下载目录不可用")
            }
            if backupExcluded { return }
        } else {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if !importsCleaned {
            // No other operation can be copying on this actor here. After a process
            // interruption, discard only our uniquely named regular staging files.
            let leftovers = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for candidate in leftovers {
                let name = candidate.lastPathComponent
                guard name.hasPrefix(Self.importPrefix), name.hasSuffix(".tmp"),
                      UUID(uuidString: String(name.dropFirst(Self.importPrefix.count).dropLast(4))) != nil,
                      let info = try metadata(at: candidate),
                      info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { continue }
                _ = Darwin.unlink(candidate.path)
            }
            importsCleaned = true
        }
        var url = folder
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        backupExcluded = true
    }

    private func metadata(at url: URL) throws -> stat? {
        var info = stat()
        if lstat(url.path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw posixError()
    }

    private func posixError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
