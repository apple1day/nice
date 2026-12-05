import Foundation

private struct BatchCheckFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private actor StubMediaTransport: MediaTransport {
    private struct Reply { let status: Int; let body: Data; let type: String }
    private var replies: [String: Reply] = [:]
    private var downloads: [String: Reply] = [:]
    private(set) var dataRequests: [URLRequest] = []
    private(set) var downloadRequests: [URLRequest] = []
    private var nextDownload: ((URLRequest) async -> Void)?

    func configure(base: URL, videos: [Video], files: [LibraryFile], videoStatus: Int = 200, fileStatus: Int = 200) throws {
        replies[base.appendingPathComponent("api/videos").absoluteString] = Reply(status: videoStatus,
            body: try JSONEncoder().encode(["videos": videos]), type: "application/json")
        replies[base.appendingPathComponent("api/files").absoluteString] = Reply(status: fileStatus,
            body: try JSONEncoder().encode(["files": files]), type: "application/json")
        for video in videos {
            let url = URL(string: video.downloadUrl, relativeTo: base)!.absoluteURL
            downloads[url.absoluteString] = Reply(status: 200, body: Data(repeating: 0x80, count: Int(video.size)), type: video.contentType)
        }
        for file in files {
            let url = try FilePolicy.downloadURL(file, server: base)
            downloads[url.absoluteString] = Reply(status: 200, body: Data(repeating: 0x81, count: Int(file.size)), type: file.contentType)
        }
    }

    func failDownload(_ url: URL) {
        let old = downloads[url.absoluteString]!
        downloads[url.absoluteString] = Reply(status: 500, body: old.body, type: old.type)
    }

    func rejectDelete(_ url: URL, status: Int) {
        replies["DELETE " + url.absoluteString] = Reply(status: status, body: Data(), type: "application/json")
    }

    func observeNextDownload(_ observer: @escaping (URLRequest) async -> Void) { nextDownload = observer }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        dataRequests.append(request)
        let url = request.url!
        let reply: Reply
        if request.httpMethod == "DELETE" {
            reply = replies["DELETE " + url.absoluteString] ?? Reply(status: 204, body: Data(), type: "application/json")
        } else {
            reply = replies[url.absoluteString] ?? Reply(status: 404, body: Data(), type: "text/plain")
        }
        return (reply.body, response(url, reply))
    }

    func download(for request: URLRequest, expectedSize: Int64,
                  progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse) {
        downloadRequests.append(request)
        let observer = nextDownload
        nextDownload = nil
        progress(0.2)
        if let observer = observer { await observer(request) }
        try Task.checkCancellation()
        let url = request.url!
        let reply = downloads[url.absoluteString] ?? Reply(status: 404, body: Data(), type: "text/plain")
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("media-check-" + UUID().uuidString)
        try reply.body.write(to: temporary)
        progress(1)
        return (temporary, response(url, reply))
    }

    private func response(_ url: URL, _ reply: Reply) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil,
            headerFields: ["Content-Type": reply.type, "Content-Length": String(reply.body.count)])!
    }

    func deletes() -> [URLRequest] { dataRequests.filter { $0.httpMethod == "DELETE" } }
}

@MainActor private final class BatchFixture {
    let base: URL
    let root: URL
    let transport: StubMediaTransport
    let suite: String
    let storage: FileStorage
    let store: Store

    init() throws {
        let base = URL(string: "http://media-a.test/")!
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-batch-" + UUID().uuidString)
        let transport = StubMediaTransport()
        let suite = "NiceVideos15.MediaBatch." + UUID().uuidString
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = FileStorage(folder: root.appendingPathComponent("Files"))
        let store = Store(files: VideoFiles(folder: root.appendingPathComponent("Downloads")), markSuiteName: suite,
                          fileStorage: storage, transport: transport)
        self.base = base
        self.root = root
        self.transport = transport
        self.suite = suite
        self.storage = storage
        self.store = store
        store.server.address = base.absoluteString
    }

    func load(videos: [Video], files: [LibraryFile], videoStatus: Int = 200, fileStatus: Int = 200) async throws {
        try await transport.configure(base: base, videos: videos, files: files, videoStatus: videoStatus, fileStatus: fileStatus)
        await store.refresh()
    }

    func seed(_ file: LibraryFile) async throws -> StoredFile {
        let temporary = root.appendingPathComponent(UUID().uuidString)
        try Data(repeating: 0x81, count: Int(file.size)).write(to: temporary)
        let url = try FilePolicy.downloadURL(file, server: base)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": file.contentType, "Content-Length": String(file.size)])!
        let record = try await storage.install(temporary, response: response, file: file, server: base, installationID: UUID())
        await store.fileLibrary.scan()
        return record
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }
}

@main @MainActor
struct MediaBatchChecks {
    private static func expect(_ value: Bool, _ message: String) throws {
        guard value else { throw BatchCheckFailure(message: message) }
    }

    private static func route(_ prefix: String, _ name: String) -> String {
        var parts = URLComponents()
        parts.path = prefix + name
        return parts.string!
    }

    private static let video = Video(name: "clip.mp4", size: 24, contentType: "video/mp4", downloadUrl: "/api/download/clip.mp4")
    private static let image = LibraryFile(name: "猫 #?%图.png", size: 18, contentType: "image/png",
        downloadUrl: route("/api/file-download/", "猫 #?%图.png"), kind: "image")
    private static let secondImage = LibraryFile(name: "second.jpg", size: 12, contentType: "image/jpeg",
        downloadUrl: "/api/file-download/second.jpg", kind: "image")
    private static let document = LibraryFile(name: "keep.pdf", size: 9, contentType: "application/pdf",
        downloadUrl: "/api/file-download/keep.pdf", kind: "file")

    static func main() async throws {
        let savedServer = UserDefaults.standard.object(forKey: "server")
        defer {
            if let savedServer = savedServer { UserDefaults.standard.set(savedServer, forKey: "server") }
            else { UserDefaults.standard.removeObject(forKey: "server") }
        }
        try await checkMixedBatchAndRemoteDeletion()
        try await checkOnlyImagesAndFailureContinuation()
        try await checkStopAndSharedLock()
        try await checkConfirmationAndMissingCopy()
        try await checkOldServerAndAddressChange()
        print("MediaBatchChecks passed")
    }

    private static func checkMixedBatchAndRemoteDeletion() async throws {
        let fixture = try BatchFixture()
        defer { fixture.cleanup() }
        try await fixture.load(videos: [video], files: [image, document])
        let store = fixture.store
        try expect(store.catalog.pendingCount == 1 && store.fileLibrary.pendingImageCount == 1,
                   "refresh loads both video and image catalogs; documents are excluded")
        await store.downloadAll()
        let requests = await fixture.transport.downloadRequests
        try expect(requests.map { $0.url!.path } == ["/api/download/clip.mp4", "/api/file-download/" + image.name],
                   "one batch streams videos then images, not ordinary documents")
        try expect(store.library.items.count == 1 && store.fileLibrary.downloadedImageCount == 1,
                   "both downloaded media types are reflected in the shared stores")
        try expect(store.fileLibrary.pendingImageCount == 0 && !store.fileLibrary.batchLocked && !store.gate.busy,
                   "successful batch releases both gates and updates counts")
        let snapshots = store.fileLibrary.downloadedImages
        let localVideo = store.library.items[0]
        await store.deleteDownloadedRemote(confirmedNames: store.catalog.downloadedNames,
            confirmedImages: snapshots, confirmedBase: fixture.base)
        let deletes = await fixture.transport.deletes()
        try expect(deletes.count == 2 && deletes[0].url!.path == "/api/videos/clip.mp4"
                   && deletes[1].url!.path == "/api/images/" + image.name,
                   "confirmed batch deletes remote video and downloaded image")
        let proof = try JSONSerialization.jsonObject(with: deletes[1].httpBody!) as! [String: Any]
        try expect((proof["size"] as? Int) == Int(image.size) && (proof["sha256"] as? String)?.count == 64,
                   "image deletion carries the verified local size and SHA-256")
        try expect(FileManager.default.fileExists(atPath: localVideo.url.path), "remote deletion keeps local video")
        _ = try await fixture.storage.localURL(snapshots[0])
        try expect(store.fileLibrary.local.contains(snapshots[0]) && store.fileLibrary.catalog == [document],
                   "remote image deletion keeps the local record and ordinary remote files")
    }

    private static func checkOnlyImagesAndFailureContinuation() async throws {
        let onlyImages = try BatchFixture()
        defer { onlyImages.cleanup() }
        try await onlyImages.load(videos: [], files: [image], videoStatus: 500)
        await onlyImages.store.downloadAll()
        try expect(onlyImages.store.fileLibrary.downloadedImageCount == 1,
                   "image-only batches work even if the video endpoint failed")
        try expect(onlyImages.store.activity.message.contains("视频列表不可用"), "partial catalog failure remains visible")

        let failure = try BatchFixture()
        defer { failure.cleanup() }
        try await failure.load(videos: [video], files: [image, document])
        await failure.transport.failDownload(failure.base.appendingPathComponent("api/download/clip.mp4"))
        await failure.store.downloadAll()
        try expect(failure.store.library.items.isEmpty && failure.store.fileLibrary.downloadedImageCount == 1,
                   "a failed video does not prevent subsequent image downloads")
        try expect(failure.store.activity.message.contains("失败 1") && !failure.store.fileLibrary.batchLocked,
                   "failure count is reported and batch lock is released")
    }

    private static func checkStopAndSharedLock() async throws {
        let fixture = try BatchFixture()
        defer { fixture.cleanup() }
        try await fixture.load(videos: [video], files: [image, secondImage, document])
        let existing = try await fixture.seed(image)
        let store = fixture.store
        await fixture.transport.observeNextDownload { _ in
            await MainActor.run {
                store.fileLibrary.download(document, base: fixture.base)
                store.requestStop()
            }
            _ = await store.fileLibrary.remove(existing)
        }
        await store.downloadAll()
        let requests = await fixture.transport.downloadRequests
        try expect(requests.count == 1 && requests[0].url!.path == "/api/download/clip.mp4",
                   "stop waits for the current video and prevents remaining images and conflicting file downloads")
        _ = try await fixture.storage.localURL(existing)
        try expect(store.fileLibrary.local.contains(existing), "batch lock blocks local image deletion during the video stage")
        try expect(store.activity.message.contains("已停止") && store.activity.message.contains("未处理 1"),
                   "stopped batch reports remaining image count")
        try expect(!store.fileLibrary.batchLocked && store.fileLibrary.canStartMediaBatch && !store.gate.busy,
                   "stopped batch releases all locks")
    }

    private static func checkConfirmationAndMissingCopy() async throws {
        let fixture = try BatchFixture()
        defer { fixture.cleanup() }
        try await fixture.load(videos: [], files: [image])
        await fixture.store.downloadAll()
        let record = fixture.store.fileLibrary.downloadedImages[0]
        let deletionURL = URL(string: route("/api/images/", image.name), relativeTo: fixture.base)!.absoluteURL
        await fixture.transport.rejectDelete(deletionURL, status: 412)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base)
        try expect(fixture.store.fileLibrary.catalog.contains(image) && fixture.store.fileLibrary.local.contains(record),
                   "server checksum rejection keeps both catalogs and local image")
        try expect(fixture.store.activity.message.contains("远程图片已变化"), "checksum rejection is explained")
        let previousDeletes = await fixture.transport.deletes().count
        let otherBase = URL(string: "http://media-b.test/")!
        fixture.store.server.address = otherBase.absoluteString
        try expect(!fixture.store.fileLibrary.catalogReady && fixture.store.fileLibrary.catalog.isEmpty,
                   "changing the shared server immediately invalidates image catalog")
        try await fixture.transport.configure(base: otherBase, videos: [], files: [image])
        await fixture.store.refresh()
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: otherBase)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: nil)
        try expect(await fixture.transport.deletes().count == previousDeletes,
                   "old-server, undownloaded-current-server and missing confirmation snapshots never issue DELETE")

        fixture.store.server.address = fixture.base.absoluteString
        await fixture.store.refresh()
        let path = try await fixture.storage.localURL(record)
        try FileManager.default.removeItem(at: path)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base)
        try expect(await fixture.transport.deletes().count == previousDeletes,
                   "a missing local image cannot authorize a remote deletion")
        try expect(fixture.store.fileLibrary.local.isEmpty, "failed local verification reconciles missing image records")
    }

    private static func checkOldServerAndAddressChange() async throws {
        let old = try BatchFixture()
        defer { old.cleanup() }
        try await old.load(videos: [video], files: [], fileStatus: 404)
        await old.store.downloadAll()
        try expect(old.store.library.items.count == 1 && !old.store.fileLibrary.catalogReady,
                   "old servers keep video download available while reporting image API absence")
        await old.store.downloadAll()
        try expect(old.store.activity.message.contains("图片列表不可用")
                   && !old.store.activity.message.contains("所有支持的视频和图片均已下载"),
                   "unavailable image catalog is never described as all downloaded")

        let change = try BatchFixture()
        defer { change.cleanup() }
        try await change.load(videos: [video], files: [image])
        await change.transport.observeNextDownload { _ in
            await MainActor.run { change.store.server.address = "http://media-b.test/" }
        }
        await change.store.downloadAll()
        try expect(await change.transport.downloadRequests.count == 1, "server change stops remaining batch items")
        try expect(change.store.catalog.entries.isEmpty && !change.store.fileLibrary.catalogReady,
                   "old download completion cannot restore the previous server catalog")
        try expect(!change.store.fileLibrary.batchLocked && !change.store.gate.busy, "server change releases batch gates")

        // Concurrent readers share one scan and do not turn a valid image catalog into an error.
        change.store.server.address = change.base.absoluteString
        async let refreshed: Void = change.store.refresh()
        async let scanned = change.store.fileLibrary.scan()
        _ = await (refreshed, scanned)
        try expect(change.store.fileLibrary.catalogReady, "overlapping local scans do not invalidate a successful catalog refresh")
    }
}
