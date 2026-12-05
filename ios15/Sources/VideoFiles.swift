import CryptoKit
import Darwin
import Foundation

struct Video: Codable, Identifiable, Equatable, Sendable {
    let name: String
    let size: Int64
    let contentType: String
    let downloadUrl: String
    var id: String { name }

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
    var id: String { video.name }
}

// A confirmation refers to the exact file the user saw, including replacements
// with the same filename and byte count. Access-time changes do not invalidate it.
struct LocalVideoIdentity: Equatable, Sendable {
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
}

struct LocalVideo: Identifiable, Equatable, Sendable {
    let url: URL
    let size: Int64
    let name: String
    let identity: LocalVideoIdentity?
    var id: URL { url }
    var displayName: String {
        let prefix = name.prefix(16)
        guard prefix.count == 16, prefix.allSatisfy(\.isHexDigit), name.dropFirst(16).first == "_" else { return name }
        return String(name.dropFirst(17))
    }

    init(url: URL, size: Int64, identity: LocalVideoIdentity? = nil) {
        self.url = url
        self.size = size
        self.name = url.lastPathComponent
        self.identity = identity
    }
}

struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

actor VideoFiles {
    private let manager = FileManager.default
    private let customFolder: URL?
    private lazy var folder = customFolder ?? manager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Downloads", isDirectory: true)
    private var backupExcluded = false
    private var importsCleaned = false
    private static let importPrefix = ".nicevideos-import-"
    private static let hexDigits = Array("0123456789abcdef".utf8)

    init(folder: URL? = nil) {
        customFolder = folder
    }

    func catalog(data: Data, base: URL) throws -> [CatalogEntry] {
        let videos = try JSONDecoder().decode(Envelope.self, from: data).videos
        var names = Set<String>()
        return videos.compactMap { video in
            guard names.insert(video.name).inserted else { return nil }
            // Keep the on-disk identity used by previous releases and their saved deletion marks.
            let key = base.absoluteString + "\n" + video.name + "\n" + String(video.size)
            var hex: [UInt8] = []
            hex.reserveCapacity(16)
            for byte in SHA256.hash(data: Data(key.utf8)).prefix(8) {
                hex.append(Self.hexDigits[Int(byte >> 4)])
                hex.append(Self.hexDigits[Int(byte & 0x0f)])
            }
            let prefix = String(decoding: hex, as: UTF8.self)
            let basename = String((video.name as NSString).lastPathComponent.prefix(100))
                .replacingOccurrences(of: "/", with: "_")
            return CatalogEntry(video: video, filename: prefix + "_" + basename, supported: video.supported)
        }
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
        return localVideo(at: url, info: info)
    }

    func install(_ temporary: URL, response: URLResponse, entry: CatalogEntry) throws -> LocalVideo {
        defer { try? manager.removeItem(at: temporary) }
        let mime = response.mimeType?.lowercased() ?? ""
        guard (response as? HTTPURLResponse)?.statusCode == 200, let info = try metadata(at: temporary),
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size == entry.video.size,
              !mime.hasPrefix("text/"), !mime.contains("json"), !mime.contains("mpegurl") else {
            throw Failure(message: "下载失败或文件大小不一致，请刷新列表重试")
        }
        try prepareFolder()
        let target = folder.appendingPathComponent(entry.filename, isDirectory: false)
        if let old = try metadata(at: target), old.st_mode & mode_t(S_IFMT) != mode_t(S_IFREG) {
            throw Failure(message: "同名位置不是普通文件")
        }
        // URLSession's temporary file and Documents are on the app's data volume.
        // Rename atomically publishes the completed file, including when replacing a partial copy.
        guard Darwin.rename(temporary.path, target.path) == 0 else { throw posixError() }
        guard let installed = try metadata(at: target) else { throw Failure(message: "本地视频已移动，请刷新列表") }
        return localVideo(at: target, info: installed)
    }

    func verified(_ entry: CatalogEntry) throws -> Bool {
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
        let length = Int(min(512, info.st_size))
        guard let header = try handle.read(upToCount: length), header.count == length else { return false }
        let whitespace = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}"))
        let prefix = String(decoding: header, as: UTF8.self).trimmingCharacters(in: whitespace).lowercased()
        return !["#extm3u", "<html", "<!doctype", "<?xml", "<mpd", "{", "["].contains { prefix.hasPrefix($0) }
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
        LocalVideo(url: url, size: info.st_size, identity: LocalVideoIdentity(info))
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
