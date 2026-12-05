import XCTest
import Combine
@testable import NiceVideos

// All fixture state and callbacks are deliberately delivered on the main queue,
// like FileLibraryStore's URLSession delegate. No test opens a real connection.
private final class RemoteImageTestProtocol: URLProtocol {
    @MainActor static var handler: (@MainActor (RemoteImageTestProtocol) -> Void)?
    private var stopped = false

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "files.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        DispatchQueue.main.async {
            guard !self.stopped else { return }
            guard let handler = Self.handler else {
                self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                return
            }
            handler(self)
        }
    }

    override func stopLoading() { DispatchQueue.main.async { self.stopped = true } }

    @MainActor func respond(status: Int = 200, data: Data, headers: [String: String] = [:]) {
        guard !stopped else { return }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class StagedValidationGate: @unchecked Sendable {
    let entered: XCTestExpectation
    let exited: XCTestExpectation
    private let lock = NSLock()
    private let releaseSignal = DispatchSemaphore(value: 0)
    private var firstClaimed = false
    private var location: URL?
    private var mainThread: Bool?
    private var returned = false

    init(entered: XCTestExpectation, exited: XCTestExpectation) {
        self.entered = entered
        self.exited = exited
    }

    var stagedURL: URL? { lock.lock(); defer { lock.unlock() }; return location }
    var startedOnMainThread: Bool? { lock.lock(); defer { lock.unlock() }; return mainThread }
    var didReturn: Bool { lock.lock(); defer { lock.unlock() }; return returned }

    // The test calls this after obtaining the proof, so cancellation cannot
    // prevent a deliberately late successful return. Production ownership
    // checks, rather than cancellation cooperation, must reject that result.
    func holdFirst(_ url: URL) throws {
        lock.lock()
        guard !firstClaimed else { lock.unlock(); return }
        firstClaimed = true
        location = url
        mainThread = Thread.isMainThread
        lock.unlock()
        entered.fulfill()
        let result = releaseSignal.wait(timeout: .now() + 15)
        lock.lock()
        returned = true
        lock.unlock()
        exited.fulfill()
        guard result == .success else { throw ClientError("Test validation gate timed out") }
    }

    func release() { releaseSignal.signal() }
}

final class FileRemoteDeletionTests: XCTestCase {
    private static let contentVersion = "3a6eb0790f39ac87c94f3856b2dd2c5d110e6811602261a9a923d3bb23adc8b7" // SHA-256("data")
    private static let editedVersion = "262121c5372be8af3ae6ff0d3d138d9e6e1249335222c7f0e02535e35073bb0b" // SHA-256("edit")
    private let server = URL(string: "http://files.test/")!

    private func file(_ name: String = "photo.png", size: Int64 = 4,
                      kind: LibraryFileKind = .image,
                      version: String? = FileRemoteDeletionTests.contentVersion) -> LibraryFile {
        var route = URLComponents()
        route.path = "/api/file-download/" + name
        return LibraryFile(name: name, size: size, contentType: kind == .image ? "image/png" : "text/plain",
                           downloadUrl: route.percentEncodedPath, kind: kind, version: version)
    }

    private func record(_ image: LibraryFile, state: LibraryFileState = .complete,
                        source: URL? = nil) -> LibraryFileRecord {
        var result = LibraryFileRecord(file: image, server: source ?? server)
        result.state = state
        return result
    }

    private func storage() throws -> FileLibraryStorage {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("RemoteImages." + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try FileLibraryStorage(root: root)
    }

    private func install(_ record: LibraryFileRecord, in storage: FileLibraryStorage,
                         bytes: Data = Data("data".utf8)) throws {
        let temp = storage.root.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        var headers = ["Content-Length": String(bytes.count)]
        if let version = record.file.version { headers["ETag"] = "\"" + version + "\"" }
        let url = try FileLibraryPolicy.downloadURL(for: record.file, server: URL(string: record.server)!)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        try storage.install(temp: temp, response: response, record: record)
    }

    @MainActor private func store(storage: FileLibraryStorage,
        validateStaged: @escaping @Sendable (URL, URLResponse?, LibraryFileRecord) throws -> ValidatedLibraryDownload = {
            try FileLibraryStorage.validateDownload(temp: $0, response: $1, record: $2)
        }) -> FileLibraryStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RemoteImageTestProtocol.self]
        return FileLibraryStore(storage: storage, configuration: configuration, validateStaged: validateStaged)
    }

    private func validationGate() -> StagedValidationGate {
        StagedValidationGate(entered: expectation(description: "staged validation started"),
                             exited: expectation(description: "staged validation returned"))
    }

    @MainActor private func waitForStageRemoval(_ url: URL) async {
        let removed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            !FileManager.default.fileExists(atPath: url.path)
        }, object: nil)
        await fulfillment(of: [removed], timeout: 10)
    }

    @MainActor private func respondToCatalogOrDownload(_ request: RemoteImageTestProtocol, files: [LibraryFile]) {
        if request.request.url?.path == "/api/files", request.request.httpMethod == "GET" {
            request.respond(data: try! JSONEncoder().encode(["files": files]), headers: ["Content-Type": "application/json"])
        } else if request.request.url?.path.hasPrefix("/api/file-download/") == true,
                  request.request.httpMethod == "GET" {
            request.respond(data: Data("data".utf8),
                headers: ["Content-Length": "4", "Content-Type": "image/png", "ETag": "\"" + Self.contentVersion + "\""])
        } else {
            XCTFail("Unexpected fixture request: \(request.request)")
            request.respond(status: 404, data: Data())
        }
    }

    @MainActor private func connect(_ store: FileLibraryStore) async {
        let loaded = expectation(description: "versioned image catalog loaded")
        let subscription = store.$catalog.first { !$0.isEmpty }.sink { _ in loaded.fulfill() }
        defer { subscription.cancel() }
        store.selectServer(server.absoluteString)
        await fulfillment(of: [loaded], timeout: 10)
    }

    @MainActor private func downloadImage(_ image: LibraryFile, store: FileLibraryStore) async throws -> LibraryFileRecord {
        let completed = expectation(description: "versioned image download completed")
        let subscription = store.$records.first { records in
            records.contains { $0.file == image && ($0.state == .complete || $0.state == .failed) }
        }.sink { _ in completed.fulfill() }
        defer { subscription.cancel() }
        store.downloadImages([image])
        await fulfillment(of: [completed], timeout: 10)
        let record = try XCTUnwrap(store.records.first { $0.file == image })
        XCTAssertEqual(record.state, .complete, record.message ?? "")
        XCTAssertFalse(store.imageBatchRunning)
        return record
    }

    func testLegacyManifestWithoutVersionKeepsItsIdentityAndPayload() throws {
        let disk = try storage()
        let legacyID = "356151cebcd4ea4c0f810ef94dcdd651553744d8f132ef82b0a9ef47c985349f"
        let attempt = UUID().uuidString
        // This is the pre-version on-disk format, rather than JSON generated by
        // the new model. Optional fields were absent in the original manifest.
        let legacy: [String: Any] = ["version": 1, "records": [[
            "id": legacyID, "server": server.absoluteString, "attempt": attempt, "state": "complete",
            "file": ["name": "photo.png", "size": 4, "contentType": "image/png",
                     "downloadUrl": "/api/file-download/photo.png", "kind": "image"]
        ]]]
        try JSONSerialization.data(withJSONObject: legacy).write(to: disk.root.appendingPathComponent("files.json"))
        let loaded = try XCTUnwrap(disk.loadRecords().first)
        XCTAssertEqual(loaded.id, legacyID)
        XCTAssertNil(loaded.file.version)
        XCTAssertEqual(loaded.file.storageID(server: server), legacyID)
        try install(loaded, in: disk)
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(disk.verifiedURL(for: loaded))), Data("data".utf8))
        XCTAssertThrowsError(try disk.verifiedImageURL(for: loaded))
        XCTAssertThrowsError(try FileLibraryPolicy.deleteRequest(for: loaded.file, server: server))
        XCTAssertEqual(try disk.loadRecords(), [loaded])
    }

    func testCatalogDecodesVersionAndSeparatesSameNameSameSizeReplacements() throws {
        let original = file()
        let changed = file(version: Self.editedVersion)
        let legacy = file(version: nil)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(LibraryFile.self, from: encoded)
        XCTAssertEqual(decoded.version, Self.contentVersion)
        XCTAssertNotEqual(original.storageID(server: server), changed.storageID(server: server))
        XCTAssertNotEqual(original.storageID(server: server), legacy.storageID(server: server))
        XCTAssertNotEqual(original.storageID(server: server), original.storageID(server: URL(string: "http://other.test/")!))
        for invalid in ["", "*", String(repeating: "g", count: 64), Self.contentVersion.uppercased(), "\"" + Self.contentVersion + "\""] {
            XCTAssertThrowsError(try FileLibraryPolicy.validate(file(version: invalid)))
        }
    }

    func testVersionedInstallRequiresMatchingETagAndActualContentHash() throws {
        let disk = try storage()
        let local = record(file())
        let url = try FileLibraryPolicy.downloadURL(for: local.file, server: server)
        for tag in [nil, Self.contentVersion, "W/\"" + Self.contentVersion + "\"", "\"" + Self.editedVersion + "\""] as [String?] {
            var headers = ["Content-Length": "4"]
            if let tag = tag { headers["ETag"] = tag }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
            XCTAssertThrowsError(try FileLibraryPolicy.validateResponse(response, for: local))
        }
        // Matching headers and byte length are insufficient if the body changed.
        XCTAssertThrowsError(try install(local, in: disk, bytes: Data("edit".utf8)))
        XCTAssertNil(try disk.verifiedURL(for: local))
        try install(local, in: disk)
        XCTAssertEqual(try disk.verifiedImageURL(for: local), try disk.verifiedURL(for: local))
    }

    func testSameSizeLocalEditIsRejectedBeforeRemoteDeletion() throws {
        let disk = try storage()
        let local = record(file())
        try install(local, in: disk)
        try disk.saveRecords([local])
        let url = try disk.verifiedImageURL(for: local)
        try Data("edit".utf8).write(to: url)
        XCTAssertNotNil(try disk.verifiedURL(for: local), "The old length-only check cannot detect this edit")
        XCTAssertThrowsError(try disk.verifiedImageURL(for: local))
        XCTAssertEqual(try Data(contentsOf: url), Data("edit".utf8))
        XCTAssertEqual(try disk.loadRecords(), [local])
        try FileManager.default.removeItem(at: url)
        XCTAssertThrowsError(try disk.verifiedImageURL(for: local))
    }

    func testContentHasherRefusesSymlinkAndDirectoryPayloads() throws {
        let disk = try storage()
        let target = disk.root.appendingPathComponent("target.png")
        let link = disk.root.appendingPathComponent("link.png")
        try Data("data".utf8).write(to: target)
        XCTAssertEqual(try FileLibraryPolicy.digestFile(at: target), Self.contentVersion)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try FileLibraryPolicy.digestFile(at: link))
        XCTAssertThrowsError(try FileLibraryPolicy.digestFile(at: disk.root))
        XCTAssertEqual(try Data(contentsOf: target), Data("data".utf8))
    }

    func testDeleteRequestEscapesFilenameAndRequiresImageVersion() throws {
        let image = file("旅行 + #?%2F:👨‍👩‍👧‍👦.PNG")
        let request = try FileLibraryPolicy.deleteRequest(for: image, server: server)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.value(forHTTPHeaderField: "If-Match"), "\"" + Self.contentVersion + "\"")
        XCTAssertEqual(URLComponents(url: try XCTUnwrap(request.url), resolvingAgainstBaseURL: false)?.path,
                       "/api/files/" + image.name)
        XCTAssertNil(request.url?.query)
        XCTAssertNil(request.url?.fragment)
        XCTAssertEqual(request.url?.host, server.host)
        XCTAssertThrowsError(try FileLibraryPolicy.deleteRequest(for: file(version: nil), server: server))
        XCTAssertThrowsError(try FileLibraryPolicy.deleteRequest(for: file("notes.txt", kind: .file), server: server))
        let foreign = LibraryFile(name: image.name, size: image.size, contentType: image.contentType,
            downloadUrl: "https://other.test/api/file-download/photo.png", kind: .image, version: image.version)
        XCTAssertThrowsError(try FileLibraryPolicy.deleteRequest(for: foreign, server: server))
    }

    func testDeleteResponseRequiresExactStatusFilenameAndOrigin() throws {
        let image = file("照片 +%.png")
        let url = try XCTUnwrap(FileLibraryPolicy.deleteRequest(for: image, server: server).url)
        let body = try JSONSerialization.data(withJSONObject: ["deleted": image.name])
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        XCTAssertNoThrow(try FileLibraryPolicy.validateDeletionResponse(response, data: body, for: image, server: server))

        for status in [204, 301, 307, 404, 405, 412, 428, 500] {
            let rejected = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
            XCTAssertThrowsError(try FileLibraryPolicy.validateDeletionResponse(rejected, data: body, for: image, server: server))
        }
        for invalidBody in [Data("<!doctype html><title>NiceVideos</title>".utf8), Data("{}".utf8),
                            try JSONSerialization.data(withJSONObject: ["deleted": "another.png"])] {
            XCTAssertThrowsError(try FileLibraryPolicy.validateDeletionResponse(response, data: invalidBody, for: image, server: server))
        }
        var foreign = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        foreign.host = "other.test"
        var wrongPath = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        wrongPath.path = "/api/files/another.png"
        var query = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        query.query = "ignored=1"
        var fragment = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        fragment.fragment = "ignored"
        for wrongURL in [foreign.url!, wrongPath.url!, query.url!, fragment.url!] {
            let rejected = HTTPURLResponse(url: wrongURL, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            XCTAssertThrowsError(try FileLibraryPolicy.validateDeletionResponse(rejected, data: body, for: image, server: server))
        }
        XCTAssertThrowsError(try FileLibraryPolicy.validateDeletionResponse(nil, data: body, for: image, server: server))
    }

    func testPlanKeepsOnlyCompletedCurrentVersionedImagesFromSelectedServer() {
        let image = file("current.png")
        let legacy = file("legacy.png", version: nil)
        let document = file("notes.txt", kind: .file)
        let downloading = file("downloading.png")
        let missing = file("missing.png")
        let failed = file("failed.png")
        let foreign = file("foreign.png")
        let oldVersion = file("replaced.png")
        let currentVersion = file("replaced.png", version: Self.editedVersion)
        let good = record(image)
        let visible = [image, legacy, document, downloading, missing, failed, foreign, currentVersion]
        let records = [good, good, record(legacy), record(document), record(downloading, state: .downloading),
            record(missing, state: .missing), record(failed, state: .failed), record(file("not-confirmed.png")),
            record(foreign, source: URL(string: "http://other.test/")!), record(oldVersion)]
        let generation = UUID()
        let plan = FileRemoteDeletionPlan(server: server.absoluteString, generation: generation, files: visible, records: records)
        XCTAssertEqual(plan.records, [good])
        XCTAssertEqual(plan.generation, generation)
        XCTAssertTrue(FileRemoteDeletionPlan(server: "", generation: generation, files: visible, records: records).records.isEmpty)
    }

    @MainActor func testRunSkipsMissingLocalCopyContinuesAfterFailureAndKeepsLocalBytes() async throws {
        let disk = try storage()
        let records = ["first.png", "missing.png", "failure.png", "last.png"].map { record(file($0)) }
        for item in records where item.file.name != "missing.png" { try install(item, in: disk) }
        try disk.saveRecords(records)
        let generation = UUID()
        let plan = FileRemoteDeletionPlan(server: server.absoluteString, generation: generation,
            files: records.map(\.file), records: records)
        var requested: [String] = []
        let result = await FileRemoteDeletion.run(plan, currentServer: { self.server.absoluteString },
            currentGeneration: { generation }, currentRecord: { snapshot in records.first { $0.id == snapshot.id } },
            verifyLocalFile: { _ = try disk.verifiedImageURL(for: $0) }, deleteRemote: { item in
                requested.append(item.file.name)
                if item.file.name == "failure.png" { throw ClientError("HTTP 412") }
            })
        XCTAssertEqual(requested, ["first.png", "failure.png", "last.png"])
        XCTAssertEqual(result.deleted, 2)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertEqual(try disk.loadRecords(), records)
        for item in records where item.file.name != "missing.png" {
            XCTAssertEqual(try Data(contentsOf: disk.verifiedImageURL(for: item)), Data("data".utf8))
        }
    }

    @MainActor func testRunRejectsConfirmationAfterSwitchingAwayAndBackToSameAddress() async {
        let local = record(file())
        let plan = FileRemoteDeletionPlan(server: server.absoluteString, generation: UUID(), files: [local.file], records: [local])
        let currentGeneration = UUID()
        var verified = false
        var deleted = false
        let result = await FileRemoteDeletion.run(plan, currentServer: { self.server.absoluteString },
            currentGeneration: { currentGeneration }, currentRecord: { _ in local },
            verifyLocalFile: { _ in verified = true }, deleteRemote: { _ in deleted = true })
        XCTAssertFalse(verified)
        XCTAssertFalse(deleted)
        XCTAssertEqual(result.skipped, 1)
    }

    @MainActor func testRunRechecksGenerationAfterAsyncLocalVerification() async {
        let records = [record(file("first.png")), record(file("second.png"))]
        var generation = UUID()
        let plan = FileRemoteDeletionPlan(server: server.absoluteString, generation: generation,
            files: records.map(\.file), records: records)
        var requested: [String] = []
        let result = await FileRemoteDeletion.run(plan, currentServer: { self.server.absoluteString },
            currentGeneration: { generation }, currentRecord: { snapshot in records.first { $0.id == snapshot.id } },
            verifyLocalFile: { _ in
                await Task.yield()
                generation = UUID()
            }, deleteRemote: { requested.append($0.file.name) })
        XCTAssertTrue(requested.isEmpty)
        XCTAssertEqual(result.deleted, 0)
        XCTAssertEqual(result.skipped, 2)
    }

    @MainActor func testRunRechecksDownloadInstanceAfterAsyncLocalVerification() async {
        let local = record(file())
        var current = local
        let generation = UUID()
        let plan = FileRemoteDeletionPlan(server: server.absoluteString, generation: generation, files: [local.file], records: [local])
        var deleted = false
        let result = await FileRemoteDeletion.run(plan, currentServer: { self.server.absoluteString },
            currentGeneration: { generation }, currentRecord: { _ in current }, verifyLocalFile: { _ in
                await Task.yield()
                current.attempt = UUID().uuidString
            }, deleteRemote: { _ in deleted = true })
        XCTAssertFalse(deleted)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(result.deleted, 0)
    }

    @MainActor func testRunSkipsAlreadyReplacedOrIncompleteLocalRecord() async {
        let original = record(file())
        let generation = UUID()
        let plan = FileRemoteDeletionPlan(server: server.absoluteString, generation: generation, files: [original.file], records: [original])
        var replacement = original
        replacement.attempt = UUID().uuidString
        var missing = original
        missing.state = .missing
        for current in [nil, replacement, missing] as [LibraryFileRecord?] {
            var verified = false
            var deleted = false
            let result = await FileRemoteDeletion.run(plan, currentServer: { self.server.absoluteString },
                currentGeneration: { generation }, currentRecord: { _ in current },
                verifyLocalFile: { _ in verified = true }, deleteRemote: { _ in deleted = true })
            XCTAssertFalse(verified)
            XCTAssertFalse(deleted)
            XCTAssertEqual(result.skipped, 1)
        }
    }

    @MainActor func testRunStopsRemainingQueueAfterServerChangesDuringFirstDelete() async {
        let records = [record(file("first.png")), record(file("second.png")), record(file("third.png"))]
        let generation = UUID()
        var selectedServer = server.absoluteString
        let plan = FileRemoteDeletionPlan(server: selectedServer, generation: generation, files: records.map(\.file), records: records)
        var requested: [String] = []
        let result = await FileRemoteDeletion.run(plan, currentServer: { selectedServer },
            currentGeneration: { generation }, currentRecord: { snapshot in records.first { $0.id == snapshot.id } },
            verifyLocalFile: { _ in }, deleteRemote: { item in
                requested.append(item.file.name)
                await Task.yield()
                selectedServer = "http://other.test/"
            })
        XCTAssertEqual(requested, ["first.png"])
        XCTAssertEqual(result.deleted, 1)
        XCTAssertEqual(result.skipped, 2)
    }

    @MainActor func testStoreCancellationSettlesTheRealBatchAndReleasesTheTransferGate() async throws {
        let image = file()
        let disk = try storage()
        let store = self.store(storage: disk)
        RemoteImageTestProtocol.handler = { [self] request in respondToCatalogOrDownload(request, files: [image]) }
        defer { store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        XCTAssertEqual(store.catalog, [image])
        store.downloadImages(store.catalog)
        let downloading = try XCTUnwrap(store.records.first)
        XCTAssertTrue(store.imageBatchRunning)
        XCTAssertTrue(store.hasActiveTransfers)
        // Main-queue completion callbacks cannot run until this synchronous
        // section yields. Cancel the actual task, not a fabricated stale token.
        store.cancel(downloading)
        XCTAssertFalse(store.imageBatchRunning)
        XCTAssertFalse(store.hasActiveTransfers)
        XCTAssertEqual(store.queuedImageCount, 0)
        XCTAssertEqual(store.records.first?.state, .failed)
        XCTAssertEqual(try disk.loadRecords().first?.state, .failed)
        XCTAssertNil(try disk.verifiedURL(for: downloading))
    }

    @MainActor func testStoreDownloadsThenDeletesRemoteWhileProtectingTheLocalCopy() async throws {
        let image = file()
        let disk = try storage()
        let store = self.store(storage: disk)
        let deleteReceived = expectation(description: "versioned DELETE received")
        var heldDelete: RemoteImageTestProtocol?
        var remoteDeleted = false
        RemoteImageTestProtocol.handler = { [self] request in
            if request.request.httpMethod == "DELETE" {
                XCTAssertEqual(request.request.value(forHTTPHeaderField: "If-Match"), "\"" + Self.contentVersion + "\"")
                XCTAssertEqual(request.request.url?.path, "/api/files/" + image.name)
                heldDelete = request
                deleteReceived.fulfill()
            } else { respondToCatalogOrDownload(request, files: remoteDeleted ? [] : [image]) }
        }
        defer { store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        let local = try await downloadImage(image, store: store)
        let plan = store.remoteDeletionPlan(for: store.catalog)
        XCTAssertEqual(plan.records, [local])
        let operation = Task { @MainActor in await store.deleteDownloadedRemoteImages(plan) }
        await fulfillment(of: [deleteReceived], timeout: 10)
        XCTAssertTrue(store.deletingRemote)
        XCTAssertFalse(store.delete(local))
        store.retry(local)
        XCTAssertFalse(store.hasActiveTransfers)
        XCTAssertEqual(store.records, [local])
        XCTAssertEqual(try Data(contentsOf: store.localURL(for: local)), Data("data".utf8))
        remoteDeleted = true
        try XCTUnwrap(heldDelete).respond(data: JSONSerialization.data(withJSONObject: ["deleted": image.name]))
        await operation.value
        XCTAssertFalse(store.deletingRemote)
        XCTAssertTrue(store.catalog.isEmpty)
        XCTAssertEqual(store.records, [local])
        XCTAssertEqual(try disk.loadRecords(), [local])
        XCTAssertEqual(try Data(contentsOf: disk.verifiedImageURL(for: local)), Data("data".utf8))
        XCTAssertTrue(store.notice?.contains("已删除远程图片 1 张") == true)
    }

    @MainActor func testStoreRejectsLegacyServerHTML200AndPreservesLocalImage() async throws {
        let image = file()
        let disk = try storage()
        let store = self.store(storage: disk)
        var deleteRequests = 0
        RemoteImageTestProtocol.handler = { [self] request in
            if request.request.httpMethod == "DELETE" {
                deleteRequests += 1
                request.respond(data: Data("<!doctype html><title>NiceVideos</title>".utf8), headers: ["Content-Type": "text/html"])
            } else { respondToCatalogOrDownload(request, files: [image]) }
        }
        defer { store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        let local = try await downloadImage(image, store: store)
        await store.deleteDownloadedRemoteImages(store.remoteDeletionPlan(for: store.catalog))
        XCTAssertEqual(deleteRequests, 1)
        XCTAssertTrue(store.notice?.contains("已删除远程图片 0 张") == true)
        XCTAssertTrue(store.notice?.contains("失败 1 张") == true)
        XCTAssertEqual(store.records, [local])
        XCTAssertEqual(try Data(contentsOf: disk.verifiedImageURL(for: local)), Data("data".utf8))
    }

    @MainActor func testStoreLoadsNewServerAfterAnInFlightOldServerDeletionFinishes() async throws {
        let image = file()
        let otherImage = file("new-server.png")
        let disk = try storage()
        let store = self.store(storage: disk)
        let deleteReceived = expectation(description: "old server DELETE received")
        var heldDelete: RemoteImageTestProtocol?
        RemoteImageTestProtocol.handler = { [self] request in
            if request.request.httpMethod == "DELETE" {
                XCTAssertNil(request.request.url?.port, "An old confirmation must keep its original server")
                heldDelete = request
                deleteReceived.fulfill()
            } else {
                respondToCatalogOrDownload(request, files: request.request.url?.port == 8106 ? [otherImage] : [image])
            }
        }
        defer { store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        let local = try await downloadImage(image, store: store)
        let plan = store.remoteDeletionPlan(for: store.catalog)
        let operation = Task { @MainActor in await store.deleteDownloadedRemoteImages(plan) }
        await fulfillment(of: [deleteReceived], timeout: 10)
        let newCatalog = expectation(description: "new server catalog refreshed after remote deletion unlocks")
        let subscription = store.$catalog.first { $0 == [otherImage] }.sink { _ in newCatalog.fulfill() }
        defer { subscription.cancel() }
        store.selectServer("http://files.test:8106")
        try XCTUnwrap(heldDelete).respond(data: JSONSerialization.data(withJSONObject: ["deleted": image.name]))
        await operation.value
        await fulfillment(of: [newCatalog], timeout: 10)
        XCTAssertEqual(store.server, "http://files.test:8106/")
        XCTAssertEqual(store.catalog, [otherImage])
        XCTAssertEqual(store.records, [local])
        XCTAssertEqual(try Data(contentsOf: disk.verifiedImageURL(for: local)), Data("data".utf8))
    }

    @MainActor func testStagedValidationRunsOffMainAndKeepsTheDownloadPendingUntilCommit() async throws {
        let image = file()
        let disk = try storage()
        let gate = validationGate()
        let store = self.store(storage: disk, validateStaged: { url, response, record in
            let validated = try FileLibraryStorage.validateDownload(temp: url, response: response, record: record)
            try gate.holdFirst(url)
            return validated
        })
        RemoteImageTestProtocol.handler = { [self] request in respondToCatalogOrDownload(request, files: [image]) }
        defer { gate.release(); store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        let committed = expectation(description: "validated image committed")
        let subscription = store.$records.first { $0.contains { $0.state == .complete } }
            .sink { _ in committed.fulfill() }
        defer { subscription.cancel() }
        store.downloadImages([image])
        await fulfillment(of: [gate.entered], timeout: 10)
        let heartbeat = expectation(description: "main queue responds while file validation is suspended")
        DispatchQueue.main.async { heartbeat.fulfill() }
        await fulfillment(of: [heartbeat], timeout: 5)
        XCTAssertEqual(gate.startedOnMainThread, false)
        XCTAssertFalse(gate.didReturn)
        let pending = try XCTUnwrap(store.records.first)
        XCTAssertEqual(pending.state, .downloading, pending.message ?? "")
        XCTAssertTrue(store.isVerifying(pending))
        XCTAssertTrue(store.hasActiveTransfers)
        XCTAssertTrue(store.imageBatchRunning)
        XCTAssertNil(store.errorMessage)
        XCTAssertNil(try disk.verifiedURL(for: pending))
        let stage = try XCTUnwrap(gate.stagedURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.path))
        gate.release()
        await fulfillment(of: [gate.exited, committed], timeout: 10)
        let complete = try XCTUnwrap(store.records.first)
        XCTAssertEqual(complete.state, .complete, complete.message ?? "")
        XCTAssertFalse(store.isVerifying(complete))
        XCTAssertFalse(store.hasActiveTransfers)
        XCTAssertFalse(store.imageBatchRunning)
        XCTAssertEqual(try Data(contentsOf: disk.verifiedImageURL(for: complete)), Data("data".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    @MainActor func testCancelledValidationCannotInstallItsLateResultOverARetriedDownload() async throws {
        let image = file()
        let disk = try storage()
        let gate = validationGate()
        let store = self.store(storage: disk, validateStaged: { url, response, record in
            let validated = try FileLibraryStorage.validateDownload(temp: url, response: response, record: record)
            try gate.holdFirst(url)
            return validated
        })
        RemoteImageTestProtocol.handler = { [self] request in respondToCatalogOrDownload(request, files: [image]) }
        defer { gate.release(); store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        store.downloadImages([image])
        await fulfillment(of: [gate.entered], timeout: 10)
        let original = try XCTUnwrap(store.records.first)
        let oldStage = try XCTUnwrap(gate.stagedURL)
        store.cancel(original)
        XCTAssertFalse(store.hasActiveTransfers)
        XCTAssertFalse(store.imageBatchRunning)
        XCTAssertFalse(store.isVerifying(original))
        let retryCompleted = expectation(description: "replacement download committed before old validator returns")
        let subscription = store.$records.first { records in
            records.contains { $0.state == .complete && $0.taskToken != original.taskToken }
        }.sink { _ in retryCompleted.fulfill() }
        defer { subscription.cancel() }
        store.retry(try XCTUnwrap(store.records.first))
        await fulfillment(of: [retryCompleted], timeout: 10)
        let replacement = try XCTUnwrap(store.records.first)
        XCTAssertEqual(replacement.id, original.id)
        XCTAssertNotEqual(replacement.taskToken, original.taskToken)
        XCTAssertFalse(gate.didReturn)
        gate.release()
        await fulfillment(of: [gate.exited], timeout: 10)
        await waitForStageRemoval(oldStage)
        XCTAssertEqual(store.records, [replacement])
        XCTAssertEqual(try disk.loadRecords(), [replacement])
        XCTAssertEqual(try Data(contentsOf: disk.verifiedImageURL(for: replacement)), Data("data".utf8))
        XCTAssertFalse(store.hasActiveTransfers)
    }

    @MainActor func testInvalidationRevokesPendingValidationAndCleansItsStagedCopy() async throws {
        let image = file()
        let disk = try storage()
        let gate = validationGate()
        let store = self.store(storage: disk, validateStaged: { url, response, record in
            let validated = try FileLibraryStorage.validateDownload(temp: url, response: response, record: record)
            try gate.holdFirst(url)
            return validated
        })
        RemoteImageTestProtocol.handler = { [self] request in respondToCatalogOrDownload(request, files: [image]) }
        defer { gate.release(); store.invalidate(); RemoteImageTestProtocol.handler = nil }
        await connect(store)
        store.downloadImages([image])
        await fulfillment(of: [gate.entered], timeout: 10)
        let pending = try XCTUnwrap(store.records.first)
        let stage = try XCTUnwrap(gate.stagedURL)
        store.invalidate()
        XCTAssertFalse(store.hasActiveTransfers)
        gate.release()
        await fulfillment(of: [gate.exited], timeout: 10)
        await waitForStageRemoval(stage)
        XCTAssertNotEqual(store.records.first?.state, .complete)
        XCTAssertNotEqual(try disk.loadRecords().first?.state, .complete)
        XCTAssertNil(try disk.verifiedURL(for: pending))
    }

    func testValidatedDownloadCannotCommitForAnotherAttemptOrAReplacedStagedFile() throws {
        let disk = try storage()
        let pending = record(file(), state: .downloading)
        let temporary = disk.root.appendingPathComponent("incoming.png")
        try Data("data".utf8).write(to: temporary)
        let stage = try disk.stageDownload(temp: temporary, record: pending)
        let response = HTTPURLResponse(url: try FileLibraryPolicy.downloadURL(for: pending.file, server: server),
            statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4", "ETag": "\"" + Self.contentVersion + "\""])!
        let validated = try FileLibraryStorage.validateDownload(temp: stage, response: response, record: pending)
        var replacement = pending
        replacement.attempt = UUID().uuidString
        XCTAssertThrowsError(try disk.installValidated(validated, record: replacement))
        // Atomic replacement retains the same pathname and length but changes
        // file identity after the expensive background content check completed.
        try Data("edit".utf8).write(to: stage, options: .atomic)
        XCTAssertThrowsError(try disk.installValidated(validated, record: pending))
        XCTAssertNil(try disk.verifiedURL(for: pending))
        XCTAssertEqual(try Data(contentsOf: stage), Data("edit".utf8))
    }

    @MainActor func testRestartCleansOnlyOwnedStagingFilesAndLeavesInterruptedDownloadRetryable() throws {
        let disk = try storage()
        let pending = record(file(), state: .downloading)
        try disk.saveRecords([pending])
        let temporary = disk.root.appendingPathComponent("interrupted.png")
        try Data("data".utf8).write(to: temporary)
        let stage = try disk.stageDownload(temp: temporary, record: pending)
        let unrelated = stage.deletingLastPathComponent().appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelated)
        let reopenedDisk = try FileLibraryStorage(root: disk.root)
        let reopenedStore = FileLibraryStore(storage: reopenedDisk)
        defer { reopenedStore.invalidate() }
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data("keep".utf8))
        XCTAssertEqual(reopenedStore.records.first?.state, .failed)
        XCTAssertNil(try reopenedDisk.verifiedURL(for: pending))
    }
}
