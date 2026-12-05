import Foundation
import CryptoKit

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
    private var omitImageETag = false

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

    func omitImageVersions(_ omit: Bool) { omitImageETag = omit }

    func observeNextDownload(_ observer: @escaping (URLRequest) async -> Void) { nextDownload = observer }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        dataRequests.append(request)
        let url = request.url!
        let reply: Reply
        if request.httpMethod == "DELETE" {
            let success = url.path.hasPrefix("/api/files/")
                ? Reply(status: 200, body: try JSONEncoder().encode(["deleted": url.lastPathComponent]), type: "application/json")
                : Reply(status: 204, body: Data(), type: "application/json")
            reply = replies["DELETE " + url.absoluteString] ?? success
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
        var headers = ["Content-Type": reply.type, "Content-Length": String(reply.body.count)]
        if reply.type.hasPrefix("image/"), !omitImageETag {
            headers["ETag"] = "\"" + SHA256.hash(data: reply.body).map { String(format: "%02x", $0) }.joined() + "\""
        }
        return HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: headers)!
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
        var headers = ["Content-Type": file.contentType, "Content-Length": String(file.size)]
        if let version = file.version { headers["ETag"] = "\"" + version + "\"" }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: headers)!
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

    private static func version(_ size: Int) -> String {
        SHA256.hash(data: Data(repeating: 0x81, count: size)).map { String(format: "%02x", $0) }.joined()
    }

    private static let video = Video(name: "clip.mp4", size: 24, contentType: "video/mp4", downloadUrl: "/api/download/clip.mp4")
    private static let image = LibraryFile(name: "猫 #?%图.png", size: 18, contentType: "image/png",
        downloadUrl: route("/api/file-download/", "猫 #?%图.png"), kind: "image", version: version(18))
    private static let secondImage = LibraryFile(name: "second.jpg", size: 12, contentType: "image/jpeg",
        downloadUrl: "/api/file-download/second.jpg", kind: "image", version: version(12))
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
        try await checkFilesPageInterfaces()
        try await checkVersionedAndLegacyFiles()
        try await checkDeferredRefreshAfterSingleCancel()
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
            confirmedImages: snapshots, confirmedBase: fixture.base, confirmedConnection: fixture.store.fileLibrary.connectionID)
        let deletes = await fixture.transport.deletes()
        try expect(deletes.count == 2 && deletes[0].url!.path == "/api/videos/clip.mp4"
                   && deletes[1].url!.path == "/api/files/" + image.name,
                   "confirmed batch deletes remote video and downloaded image")
        try expect(deletes[1].httpBody == nil && deletes[1].value(forHTTPHeaderField: "If-Match") == "\"" + image.version! + "\"",
                   "image deletion uses the verified version as a strong If-Match condition")
        try expect(requests[1].value(forHTTPHeaderField: "If-Match") == "\"" + image.version! + "\"",
                   "image download is bound to the catalog version")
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
        let originalConnection = fixture.store.fileLibrary.connectionID
        let originalPlan = fixture.store.fileLibrary.remoteDeletionPlan(for: [image])!
        let deletionURL = URL(string: route("/api/files/", image.name), relativeTo: fixture.base)!.absoluteURL
        await fixture.transport.rejectDelete(deletionURL, status: 412)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base, confirmedConnection: fixture.store.fileLibrary.connectionID)
        try expect(fixture.store.fileLibrary.catalog.contains(image) && fixture.store.fileLibrary.local.contains(record),
                   "server checksum rejection keeps both catalogs and local image")
        try expect(fixture.store.activity.message.contains("图片已变化"), "checksum rejection is explained")
        let previousDeletes = await fixture.transport.deletes().count
        let otherBase = URL(string: "http://media-b.test/")!
        fixture.store.server.address = otherBase.absoluteString
        try expect(!fixture.store.fileLibrary.catalogReady && fixture.store.fileLibrary.catalog.isEmpty,
                   "changing the shared server immediately invalidates image catalog")
        try await fixture.transport.configure(base: otherBase, videos: [], files: [image])
        await fixture.store.refresh()
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base, confirmedConnection: fixture.store.fileLibrary.connectionID)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: otherBase, confirmedConnection: fixture.store.fileLibrary.connectionID)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: nil, confirmedConnection: fixture.store.fileLibrary.connectionID)
        try expect(await fixture.transport.deletes().count == previousDeletes,
                   "old-server, undownloaded-current-server and missing confirmation snapshots never issue DELETE")

        fixture.store.server.address = fixture.base.absoluteString
        await fixture.store.refresh()
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base,
            confirmedConnection: originalConnection)
        await fixture.store.fileLibrary.deleteRemote(originalPlan)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base)
        try expect(await fixture.transport.deletes().count == previousDeletes,
                   "A-to-B-to-A invalidates combined and files-page confirmations, and missing connection is rejected")
        let path = try await fixture.storage.localURL(record)
        try FileManager.default.removeItem(at: path)
        await fixture.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: fixture.base, confirmedConnection: fixture.store.fileLibrary.connectionID)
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

    private static func checkFilesPageInterfaces() async throws {
        let fixture = try BatchFixture()
        defer { fixture.cleanup() }
        try await fixture.load(videos: [video], files: [image, secondImage, document])
        let model = fixture.store.fileLibrary
        await fixture.transport.observeNextDownload { _ in
            // The files-page sub-batch must block the combined batch too.
            await fixture.store.downloadAll()
        }
        let selected = model.downloadImages([secondImage, secondImage, document], base: fixture.base)
        try expect(selected != nil && model.downloadingImages && model.busy && model.batchLocked,
                   "files-page image sub-batch acquires the shared lock synchronously")
        await selected?.value
        let firstRequests = await fixture.transport.downloadRequests
        try expect(firstRequests.count == 1 && firstRequests[0].url!.path == "/api/file-download/second.jpg",
                   "files-page batch respects selected images, deduplicates and excludes documents and combined downloads")
        try expect(model.batchTotal == 1 && model.batchProcessed == 1 && model.batchFailed == 0 && !model.busy,
                   "files-page counters and lock release remain available")
        await model.downloadImages([image], base: fixture.base)?.value
        let both = model.remoteDeletionPlan(for: [image, secondImage, document])!
        let single = model.remoteDeletionPlan(for: [secondImage])!
        try expect(both.records.count == 2 && single.records.count == 1, "files-page single/batch remote plans match selected images")
        await model.deleteRemote(single)
        try expect(!model.catalog.contains(secondImage) && model.local.count == 2 && !model.deletingRemote,
                   "single remote image deletion preserves local copies and releases the lock")
        await model.deleteRemote(both)
        try expect(model.catalog == [document] && model.local.count == 2,
                   "files-page batch remote deletion skips a stale removed entry and keeps ordinary documents")
        try expect(model.remoteNotice.contains("跳过 1") && !model.batchLocked,
                   "files-page remote summary reports skipped snapshots")

        let stopped = try BatchFixture()
        defer { stopped.cleanup() }
        try await stopped.load(videos: [], files: [image, secondImage])
        let stopModel = stopped.store.fileLibrary
        await stopped.transport.observeNextDownload { _ in await stopModel.stopQueuedImages() }
        await stopModel.downloadImages([image, secondImage], base: stopped.base)?.value
        try expect(stopModel.downloadedImageCount == 1 && stopModel.pendingImageCount == 1
                   && stopModel.message.contains("已停止") && !stopModel.batchLocked,
                   "files-page stop finishes current image and leaves the next image queued for later")
        await stopped.transport.observeNextDownload { _ in await stopModel.cancel() }
        await stopModel.downloadImages([secondImage], base: stopped.base)?.value
        try expect(stopModel.downloadedImageCount == 1 && stopModel.activeID == nil && !stopModel.busy,
                   "files-page cancel aborts current image without leaving a partial record or lock")
        await stopModel.downloadImages([secondImage], base: stopped.base)?.value
        try expect(stopModel.downloadedImageCount == 2, "cancelled files-page image can be retried")
    }

    private static func checkVersionedAndLegacyFiles() async throws {
        let fixture = try BatchFixture()
        defer { fixture.cleanup() }
        try await fixture.load(videos: [], files: [image])
        await fixture.transport.omitImageVersions(true)
        await fixture.store.downloadAll()
        try expect(fixture.store.fileLibrary.downloadedImages.isEmpty && fixture.store.activity.message.contains("失败 1"),
                   "missing image ETag fails installation rather than marking the version downloaded")
        await fixture.transport.omitImageVersions(false)
        await fixture.store.downloadAll()
        try expect(fixture.store.fileLibrary.downloadedImageCount == 1, "versioned image succeeds with matching ETag and bytes")

        let legacy = try BatchFixture()
        defer { legacy.cleanup() }
        let old = LibraryFile(name: "legacy.png", size: 6, contentType: "image/png",
                              downloadUrl: "/api/file-download/legacy.png", kind: "image")
        try await legacy.load(videos: [], files: [old])
        await legacy.store.downloadAll()
        let record = legacy.store.fileLibrary.downloadedImages[0]
        _ = try await legacy.store.fileLibrary.imageURL(record)
        try expect(legacy.store.fileLibrary.remoteDeletionPlan(for: [old]) == nil,
                   "legacy unversioned copies remain readable but cannot authorize files-page remote deletion")
        await legacy.store.deleteDownloadedRemote(confirmedNames: [], confirmedImages: [record], confirmedBase: legacy.base,
            confirmedConnection: legacy.store.fileLibrary.connectionID)
        try expect(await legacy.transport.deletes().isEmpty,
                   "combined remote deletion also refuses unversioned copies until redownloaded")
    }


    private static func checkDeferredRefreshAfterSingleCancel() async throws {
        let fixture = try BatchFixture()
        defer { fixture.cleanup() }
        try await fixture.load(videos: [], files: [image])
        let model = fixture.store.fileLibrary
        let before = await fixture.transport.dataRequests.filter { $0.url?.path == "/api/files" }.count
        var refreshWasQueued = false
        await fixture.transport.observeNextDownload { _ in
            let completedImmediately = await model.refresh(base: fixture.base)
            await MainActor.run {
                refreshWasQueued = !completedImmediately
                model.cancel()
            }
        }
        model.download(image, base: fixture.base)
        var refreshed = false
        for _ in 0..<200 {
            let count = await fixture.transport.dataRequests.filter { $0.url?.path == "/api/files" }.count
            if count == before + 1 && !model.loading && model.activeID == nil {
                refreshed = true
                break
            }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        try expect(refreshWasQueued && refreshed && model.catalogReady && model.canStartMediaBatch,
                   "cancelling an ordinary single download resumes its deferred catalog refresh")
        let remaining = try await fixture.storage.scan()
        try expect(remaining.isEmpty && model.local.isEmpty && model.pendingImageCount == 1,
                   "cancelled single download leaves no saved copy after the deferred refresh")
    }

}
