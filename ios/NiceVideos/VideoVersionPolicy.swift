import Foundation
import Darwin

/// The server version is an opaque generation, not a checksum of movie bytes.
enum VideoVersionPolicy {
    static func isValid(_ version: String?) -> Bool {
        guard let version else { return false }
        return version.utf8.count == 64 && version.utf8.allSatisfy {
            (48...57).contains($0) || (97...102).contains($0)
        }
    }

    static func downloadURL(for video: Video, server: URL) throws -> URL {
        guard !video.name.isEmpty, !video.name.hasPrefix("."),
              !video.name.contains("/"), !video.name.contains("\\"),
              video.name.rangeOfCharacter(from: .controlCharacters) == nil,
              video.version == nil || isValid(video.version) else {
            throw ClientError("服务器返回了无效的视频名称或版本，请刷新列表。")
        }
        let url = try ServerAddress.endpoint(video.downloadUrl, on: server)
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.path == "/api/download/" + video.name, parts.query == nil else {
            throw ClientError("视频下载地址与文件名不一致，已停止操作。")
        }
        return url
    }

    static func downloadRequest(for video: Video, server: URL) throws -> URLRequest {
        var request = URLRequest(url: try downloadURL(for: video, server: server))
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let version = video.version {
            request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match")
        }
        return request
    }

    /// Old servers may still supply playable downloads, but no deletion proof.
    static func downloadedVersion(response: URLResponse?, record: DownloadRecord) throws -> String? {
        guard let version = record.video.version else { return nil }
        let expected = try downloadURL(for: record.video, server: ServerAddress.normalize(record.server))
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == expected,
              http.value(forHTTPHeaderField: "Content-Range") == nil,
              http.value(forHTTPHeaderField: "X-Nice-Video-Version") == "1",
              http.value(forHTTPHeaderField: "ETag") == "\"" + version + "\"",
              http.expectedContentLength < 0 || http.expectedContentLength == record.video.size else {
            throw ClientError("下载响应的地址、大小或版本不匹配。请刷新列表并重新下载，远程视频已保留。")
        }
        return version
    }

    static func deleteRequest(for video: Video, server: URL) throws -> URLRequest {
        _ = try downloadURL(for: video, server: server)
        guard let version = video.version, isValid(version) else {
            throw ClientError("这个视频没有可核验的版本。请更新视频服务、刷新列表后再删除；清理已下载视频还需重新下载以保存版本凭据。")
        }
        var request = URLRequest(url: try ServerAddress.deleteEndpoint(for: video, on: server))
        request.httpMethod = "DELETE"
        // Large movies are checked again by the service before removal.
        request.timeoutInterval = 300
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("\"" + version + "\"", forHTTPHeaderField: "If-Match")
        return request
    }

    static func deletionPreflightRequest(for video: Video, server: URL) throws -> URLRequest {
        // Reject legacy/invalid versions before sending any request.
        _ = try deleteRequest(for: video, server: server)
        var request = try downloadRequest(for: video, server: server)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        return request
    }

    static func validateDeletionPreflight(_ response: URLResponse?, request: URLRequest, video: Video) throws {
        guard let http = response as? HTTPURLResponse, http.url == request.url,
              http.statusCode == 200, http.value(forHTTPHeaderField: "X-Nice-Video-Version") == "1",
              let version = video.version, http.value(forHTTPHeaderField: "ETag") == "\"" + version + "\"" else {
            throw ClientError("远程视频版本已变化，或视频服务不支持安全删除。请更新服务并刷新列表；远程视频已保留。")
        }
    }
}

/// Persisted only after the downloaded response and installed file agree.
/// A completed flag or a namesake file never creates this proof during recovery.
struct DownloadedVideoProof: Codable, Equatable {
    let version: String
    let file: DownloadedVideoFileIdentity
}

struct DownloadedVideoFileIdentity: Codable, Equatable {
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
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw ClientError("本地视频不是普通文件，已保留远程视频。")
        }
        device = Int64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }

    // A move may change ctime. All later checks use full identity equality.
    func isSameFileAfterMove(as other: Self) -> Bool {
        device == other.device && inode == other.inode && size == other.size &&
            modifiedSeconds == other.modifiedSeconds && modifiedNanoseconds == other.modifiedNanoseconds
    }
}

extension DownloadRecord {
    var hasRemoteDeletionProof: Bool {
        guard let proof = remoteDeletionProof else { return false }
        return VideoVersionPolicy.isValid(video.version) && proof.version == video.version && proof.file.size == video.size
    }
}
