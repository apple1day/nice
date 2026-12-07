import Foundation

private actor StoreEvents {
    private var values: [String] = []
    func add(_ value: String) { values.append(value) }
    func snapshot() -> [String] { values }
}

private actor CatalogFixture {
    private var files: [String: [LibraryFile]] = [:]
    private var counts: [String: Int] = [:]
    private let events: StoreEvents

    init(events: StoreEvents) { self.events = events }

    func set(_ files: [LibraryFile], at base: URL) { self.files[base.host!] = files }
    func count(at base: URL) -> Int { counts[base.host!, default: 0] }

    func load(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url!
        let host = url.host!
        counts[host, default: 0] += 1
        await events.add("catalog:\(host):\(counts[host]!)")
        let data = try JSONEncoder().encode(["files": files[host, default: []]])
        return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

/// The transport deliberately leaves canceled downloads suspended until the test
/// supplies a late result, reproducing a non-cooperative network completion.
private actor ControlledMediaTransport: MediaTransport {
    private let fixture: CatalogFixture
    private var requests: [URLRequest] = []
    private var pending: [CheckedContinuation<(URL, HTTPURLResponse), Error>] = []

    init(fixture: CatalogFixture) { self.fixture = fixture }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try await fixture.load(request)
    }

    func download(for request: URLRequest, expectedSize: Int64,
                  progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse) {
        try await withCheckedThrowingContinuation { continuation in
            requests.append(request)
            pending.append(continuation)
        }
    }

    func requestCount() -> Int { requests.count }
    func request(at index: Int) -> URLRequest { requests[index] }
    func finish(_ result: Result<(URL, HTTPURLResponse), Error>) {
        pending.removeFirst().resume(with: result)
    }
}

/// Pauses the actual storage operation at an actor boundary, then uses the real
/// transactional install/remove so assertions cover reconciliation as well as UI.
private actor PausedStorage: FileLibraryStoring {
    private let disk: FileStorage
    private let events: StoreEvents
    private let failsInstallation: Bool
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var installStarted = false

    init(folder: URL, events: StoreEvents, failsInstallation: Bool = false) {
        disk = FileStorage(folder: folder)
        self.events = events
        self.failsInstallation = failsInstallation
    }

    func scan() async throws -> [StoredFile] { try await disk.scan() }
    func localURL(_ record: StoredFile) async throws -> URL { try await disk.localURL(record) }
    func remoteImageDeleteRequest(_ record: StoredFile, server base: URL) async throws -> URLRequest {
        try await disk.remoteImageDeleteRequest(record, server: base)
    }

    func install(_ temporary: URL, response: HTTPURLResponse, file: LibraryFile,
                 server base: URL, installationID: UUID) async throws -> StoredFile {
        await events.add("installStarted")
        await withCheckedContinuation {
            continuation = $0
            installStarted = true
        }
        if failsInstallation {
            try? FileManager.default.removeItem(at: temporary)
            await events.add("installFailed")
            throw FileFailure(message: "simulated install failure")
        }
        let record = try await disk.install(temporary, response: response, file: file,
                                            server: base, installationID: installationID)
        await events.add("installFinished")
        return record
    }

    func releaseInstall() {
        continuation?.resume()
        continuation = nil
    }

    func remove(_ record: StoredFile) async throws {
        try await disk.remove(record)
        await events.add("removeFinished")
    }
}

private actor PhotoDeletionStorage: FileLibraryStoring {
    let disk: FileStorage
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var removalStarted = false
    private(set) var calls: [String] = []

    init(disk: FileStorage) { self.disk = disk }
    func scan() async throws -> [StoredFile] { try await disk.scan() }
    func localURL(_ record: StoredFile) async throws -> URL { try await disk.localURL(record) }
    func remoteImageDeleteRequest(_ record: StoredFile, server base: URL) async throws -> URLRequest {
        try await disk.remoteImageDeleteRequest(record, server: base)
    }
    func install(_ temporary: URL, response: HTTPURLResponse, file: LibraryFile,
                 server base: URL, installationID: UUID) async throws -> StoredFile {
        try await disk.install(temporary, response: response, file: file, server: base, installationID: installationID)
    }
    func remove(_ record: StoredFile) async throws {
        calls.append(record.file.name)
        if record.file.name == "failure.png" { throw FileFailure(message: "simulated protected image") }
        await withCheckedContinuation {
            continuation = $0
            removalStarted = true
        }
        try await disk.remove(record)
    }
    func releaseRemoval() {
        continuation?.resume()
        continuation = nil
    }
}

@main @MainActor struct FileLibraryStoreChecks {
    private static let serverA = URL(string: "http://a.example.test:8106/")!
    private static let serverB = URL(string: "http://b.example.test:8106/")!

    private static func file(_ name: String) -> LibraryFile {
        LibraryFile(name: name, size: 4, contentType: "image/png",
                    downloadUrl: "/api/file-download/" + name, kind: "image")
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw FileFailure(message: message) }
    }

    private static func eventually(_ message: String, _ condition: () async -> Bool) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw FileFailure(message: message)
    }

    static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-store-checks-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await cancellationRestoresRefresh(root: root)
        try await switchDiscardsOldRefresh(root: root, explicitCancel: false)
        try await switchDiscardsOldRefresh(root: root, explicitCancel: true)
        try await cancellationDuringInstall(root: root, switchServer: false, failInstall: false)
        try await cancellationDuringInstall(root: root, switchServer: true, failInstall: false)
        try await cancellationDuringInstall(root: root, switchServer: false, failInstall: true)
        try await photoDeletionUsesConfirmedInstallations(root: root)
        try await photoDeletionKeepsFailuresAndReservesBatch(root: root)
        print("FileLibraryStoreChecks passed")
    }

    private static func installPhotoFixture(_ file: LibraryFile, disk: FileStorage, root: URL) async throws -> StoredFile {
        let temporary = root.appendingPathComponent("photo-staging-" + UUID().uuidString)
        try Data([1, 2, 3, 4]).write(to: temporary)
        let url = try FilePolicy.downloadURL(file, server: serverA)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                       headerFields: ["Content-Length": "4"])!
        return try await disk.install(temporary, response: response, file: file,
                                      server: serverA, installationID: UUID())
    }

    private static func photoDeletionUsesConfirmedInstallations(root: URL) async throws {
        let disk = FileStorage(folder: root.appendingPathComponent("PhotoSnapshots"))
        let removed = try await installPhotoFixture(file("selected.png"), disk: disk, root: root)
        let old = try await installPhotoFixture(file("replacement.png"), disk: disk, root: root)
        let text = LibraryFile(name: "keep.txt", size: 4, contentType: "text/plain",
                               downloadUrl: "/api/file-download/keep.txt", kind: "file")
        let document = try await installPhotoFixture(text, disk: disk, root: root)
        let store = FileLibraryStore(storage: disk)
        await store.scan()
        let replacement = try await installPhotoFixture(file("replacement.png"), disk: disk, root: root)
        // The model has not seen this new installation yet. Confirmation must
        // reconcile before removing anything, then compare full identity.
        try expect(!(await store.remove(old)), "single stale image deletion is not reported as success")
        let result = await store.removeImages([removed, old, document, removed])
        try expect(result.deleted == [removed.id + "|" + removed.installationID.uuidString],
                   "batch deletes each selected image once")
        try expect(result.skipped == 2 && result.failures.isEmpty,
                   "changed installations and ordinary files are skipped")
        try expect(Set(store.local.map(\.id)) == Set([replacement.id, document.id]),
                   "newly downloaded replacement and ordinary file survive")
        let replacementURL = try await disk.localURL(replacement)
        try expect(FileManager.default.fileExists(atPath: replacementURL.path), "replacement remains available on disk")
        try expect(!store.busy && !store.deletingLocalImages && store.localDeleteProcessed == 3,
                   "batch publishes completion and releases its operation lock")
        do {
            _ = try await store.imageURL(old)
            throw FileFailure(message: "old image preview unexpectedly opened a replacement")
        } catch let failure as FileFailure {
            try expect(failure.message.contains("重新下载"), "old preview is rejected with a useful message")
        }
    }

    private static func photoDeletionKeepsFailuresAndReservesBatch(root: URL) async throws {
        let disk = FileStorage(folder: root.appendingPathComponent("PhotoFailures"))
        let selected = try await installPhotoFixture(file("selected.png"), disk: disk, root: root)
        let failure = try await installPhotoFixture(file("failure.png"), disk: disk, root: root)
        let storage = PhotoDeletionStorage(disk: disk)
        let store = FileLibraryStore(storage: storage)
        await store.scan()
        let removal = Task { await store.removeImages([selected, failure]) }
        try await eventually("image deletion reaches the storage actor") { await storage.removalStarted }
        try expect(store.busy && store.batchLocked && store.deletingLocalImages,
                   "image deletion reserves the shared video/file batch gate")
        let rejectedSingle = await store.remove(failure)
        try expect(store.beginMediaBatch() == nil && !rejectedSingle,
                   "a repeated deletion or media batch cannot race the active batch")
        let duplicate = await store.removeImages([selected])
        try expect(duplicate.deleted.isEmpty && !duplicate.failures.isEmpty,
                   "a duplicate confirmation cannot start another storage mutation")
        await storage.releaseRemoval()
        let result = await removal.value
        try expect(result.deleted.count == 1 && result.skipped == 0 && result.failures.count == 1,
                   "partial failure counts only committed removals")
        try expect(store.local == [failure] && store.message.contains("失败 1"),
                   "the failed image and its retryable record remain visible")
        try expect(await storage.calls == ["selected.png", "failure.png"],
                   "conflicting attempts never reach storage")
        try expect(!store.batchLocked && !store.deletingLocalImages && store.canStartMediaBatch,
                   "partial failures release the lock for later work")
    }

    private static func cancellationRestoresRefresh(root: URL) async throws {
        let original = file("original.png"), replacement = file("replacement.png")
        let events = StoreEvents(), fixture = CatalogFixture(events: events)
        await fixture.set([original], at: serverA)
        let transport = ControlledMediaTransport(fixture: fixture)
        let disk = FileStorage(folder: root.appendingPathComponent("Cancel"))
        let store = FileLibraryStore(storage: disk, transport: transport)
        await store.refresh(base: serverA)
        store.download(original, base: serverA)
        try expect(store.busy, "download reserves the busy gate")
        try await eventually("download reaches the shared media transport") { await transport.requestCount() == 1 }
        await fixture.set([replacement], at: serverA)
        await store.refresh(base: serverA)
        try expect(await fixture.count(at: serverA) == 1, "refresh stays deferred during download")
        let cancelledRequest = await transport.request(at: 0)
        store.cancel()
        try expect(store.activeID == nil, "cancel releases the active network transfer")
        try await eventually("cancel must resume the deferred refresh without waiting for a callback") {
            await fixture.count(at: serverA) == 2 && store.catalog == [replacement] && !store.loading
        }
        let lateFile = root.appendingPathComponent("late-cancelled-download")
        try Data([1, 2, 3, 4]).write(to: lateFile)
        let response = HTTPURLResponse(url: cancelledRequest.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        await transport.finish(.success((lateFile, response)))
        try await eventually("stale success callback must discard its staged file") {
            !FileManager.default.fileExists(atPath: lateFile.path)
        }
        try expect(await fixture.count(at: serverA) == 2 && store.catalog == [replacement],
                   "late callback must not repeat or undo the resumed refresh")
        try expect(try await disk.scan().isEmpty, "a canceled staged file is never installed")
    }

    private static func switchDiscardsOldRefresh(root: URL, explicitCancel: Bool) async throws {
        let original = file("a.png"), other = file("b.png")
        let events = StoreEvents(), fixture = CatalogFixture(events: events)
        await fixture.set([original], at: serverA)
        await fixture.set([other], at: serverB)
        let transport = ControlledMediaTransport(fixture: fixture)
        let store = FileLibraryStore(storage: FileStorage(folder: root.appendingPathComponent("Switch-\(explicitCancel)")),
                                     transport: transport)
        await store.refresh(base: serverA)
        store.download(original, base: serverA)
        try await eventually("download reaches the shared media transport") { await transport.requestCount() == 1 }
        await store.refresh(base: serverA)
        if explicitCancel { store.cancel() }
        store.serverChanged()
        await store.refresh(base: serverB)
        await transport.finish(.failure(URLError(.cancelled)))
        try await eventually("new server must remain selected after old cancellation callbacks") {
            store.catalog == [other] && !store.loading && !store.busy
        }
        // Allow a previously scheduled resume task to run before checking counts.
        try await Task.sleep(nanoseconds: 30_000_000)
        let oldServerCalls = await fixture.count(at: serverA)
        let newServerCalls = await fixture.count(at: serverB)
        try expect(oldServerCalls == 1 && newServerCalls == 1,
                   "changing servers must discard deferred and already-scheduled refreshes for the old server")
        try expect(store.catalog == [other], "old refresh must not reconnect the prior server")
    }

    private static func cancellationDuringInstall(root: URL, switchServer: Bool, failInstall: Bool) async throws {
        let original = file("install.png"), replacement = file("latest.png")
        let events = StoreEvents(), fixture = CatalogFixture(events: events)
        await fixture.set([original], at: serverA)
        await fixture.set([replacement], at: serverB)
        let transport = ControlledMediaTransport(fixture: fixture)
        let disk = PausedStorage(folder: root.appendingPathComponent("Install-\(switchServer)-\(failInstall)"),
                                 events: events, failsInstallation: failInstall)
        let store = FileLibraryStore(storage: disk, transport: transport)
        await store.refresh(base: serverA)
        store.download(original, base: serverA)
        try await eventually("download reaches the shared media transport") { await transport.requestCount() == 1 }
        let request = await transport.request(at: 0)
        // Keep staging distinct from the Install-* folder on case-insensitive APFS.
        let staged = root.appendingPathComponent("staged-install-\(switchServer)-\(failInstall).download")
        try Data([1, 2, 3, 4]).write(to: staged)
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        await transport.finish(.success((staged, response)))
        try await eventually("test transfer must reach the storage actor") { await disk.installStarted }
        await fixture.set([replacement], at: serverA)
        await store.refresh(base: serverA)
        if switchServer {
            store.serverChanged()
            await store.refresh(base: serverB)
        } else { store.cancel() }
        try expect(store.activeID == nil && store.busy, "cancel keeps the storage gate until install rollback completes")
        let oldServerCalls = await fixture.count(at: serverA)
        let newServerCalls = await fixture.count(at: serverB)
        try expect(oldServerCalls == 1 && newServerCalls == 0,
                   "deferred refresh must not race the in-flight canceled install")
        await disk.releaseInstall()
        let selected = switchServer ? serverB : serverA
        let expectedCalls = switchServer ? 1 : 2
        try await eventually("install completion must reconcile cancellation and resume the current deferred refresh") {
            await fixture.count(at: selected) == expectedCalls && store.catalog == [replacement] && !store.busy && !store.loading
        }
        try expect(try await disk.scan().isEmpty && store.local.isEmpty,
                   "canceled install is rolled back before the refreshed UI is released")
        let trace = await events.snapshot()
        let finished = trace.firstIndex(of: failInstall ? "installFailed" : "removeFinished")
        let fetched = trace.lastIndex(of: "catalog:\(selected.host!):\(expectedCalls)")
        try expect(finished != nil && fetched != nil && finished! < fetched!,
                   "catalog reload must follow canceled install recovery")
        if switchServer {
            try expect(await fixture.count(at: serverA) == 1, "old server's deferred refresh is discarded during install cancellation")
        }
    }
}
