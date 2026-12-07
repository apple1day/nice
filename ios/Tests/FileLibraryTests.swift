import XCTest
import Combine
import UIKit
@testable import NiceVideos

private final class LibraryFileProtocol: URLProtocol {
    static let bytes = Data("file fixture".utf8)
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "files.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/plain", "Content-Length": String(Self.bytes.count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.bytes)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class FileLibraryTests: XCTestCase {
    private let source = URL(string: "http://files.test/")!

    private func disk() throws -> FileLibraryStorage {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try FileLibraryStorage(root: root)
    }

    private func file(_ name: String = "notes.txt", size: Int64 = 4, kind: LibraryFileKind = .file) -> LibraryFile {
        var path = URLComponents()
        path.path = "/api/file-download/" + name
        return LibraryFile(name: name, size: size, contentType: kind == .image ? "image/png" : "text/plain",
                           downloadUrl: path.percentEncodedPath, kind: kind)
    }

    private func install(_ record: LibraryFileRecord, bytes: Data, disk: FileLibraryStorage,
                         status: Int = 200, headers: [String: String] = [:]) throws {
        let temp = disk.root.appendingPathComponent(UUID().uuidString)
        try bytes.write(to: temp)
        defer { try? FileManager.default.removeItem(at: temp) }
        let response = HTTPURLResponse(url: try FileLibraryPolicy.downloadURL(for: record.file, server: source),
            statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        try disk.install(temp: temp, response: response, record: record)
    }

    func testFilePolicyAcceptsEncodedNamesAndRestrictsImagePreview() throws {
        for ext in ["jpg", "PNG", "gif", "webp", "heic", "avif"] {
            let image = file("旅行:2026 👨‍👩‍👧‍👦 + #%." + ext, kind: .image)
            XCTAssertTrue(image.isImage)
            let url = try FileLibraryPolicy.downloadURL(for: image, server: source)
            XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.path, "/api/file-download/" + image.name)
        }
        XCTAssertFalse(file("notes.txt").isImage)
        XCTAssertFalse(file("photo.png", kind: .file).isImage)
        XCTAssertThrowsError(try FileLibraryPolicy.validate(file("notes.txt", kind: .image)))
        for name in ["../secret.txt", ".hidden", "nested/file.txt", "nested\\file.txt", "bad\u{0000}.txt"] {
            XCTAssertThrowsError(try FileLibraryPolicy.validate(file(name)), name)
        }
        XCTAssertThrowsError(try FileLibraryPolicy.validate(file(size: -1)))
        let foreign = LibraryFile(name: "notes.txt", size: 4, contentType: "text/plain",
            downloadUrl: "https://other.test/api/file-download/notes.txt", kind: .file)
        XCTAssertThrowsError(try FileLibraryPolicy.downloadURL(for: foreign, server: source))
        let wrong = LibraryFile(name: "notes.txt", size: 4, contentType: "text/plain",
            downloadUrl: "/api/file-download/another.txt", kind: .file)
        XCTAssertThrowsError(try FileLibraryPolicy.downloadURL(for: wrong, server: source))
    }

    func testSameNameAndSizeFromDifferentServersCannotSharePayload() throws {
        let storage = try disk()
        let a = LibraryFileRecord(file: file(), server: source)
        let b = LibraryFileRecord(file: file(), server: URL(string: "http://other.test/")!)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertNotEqual(try storage.payloadURL(for: a), try storage.payloadURL(for: b))
        try install(a, bytes: Data([1, 2, 3, 4]), disk: storage)
        XCTAssertNil(try storage.verifiedURL(for: b))
    }

    func testInstallRejectsHTTPAndByteMismatchesButAllowsDeclaredEmptyFile() throws {
        let storage = try disk()
        let record = LibraryFileRecord(file: file(), server: source)
        XCTAssertThrowsError(try install(record, bytes: Data([1, 2, 3, 4]), disk: storage, status: 404))
        XCTAssertThrowsError(try install(record, bytes: Data([1, 2, 3]), disk: storage))
        XCTAssertThrowsError(try install(record, bytes: Data([1, 2, 3, 4]), disk: storage,
                                        headers: ["Content-Length": "5"]))
        XCTAssertThrowsError(try install(record, bytes: Data([1, 2, 3, 4]), disk: storage,
                                        headers: ["Content-Range": "bytes 0-3/4"]))
        XCTAssertNil(try storage.verifiedURL(for: record))
        let empty = LibraryFileRecord(file: file("empty.txt", size: 0), server: source)
        try install(empty, bytes: Data(), disk: storage, headers: ["Content-Length": "0"])
        XCTAssertNotNil(try storage.verifiedURL(for: empty))
    }

    func testPayloadDirectoriesCannotBeReplacedWithLinks() throws {
        let storage = try disk()
        let record = LibraryFileRecord(file: file(), server: source)
        let directory = try storage.payloadURL(for: record, createDirectories: true).deletingLastPathComponent()
        try FileManager.default.removeItem(at: directory)
        try FileManager.default.createSymbolicLink(at: directory, withDestinationURL: storage.root)
        XCTAssertThrowsError(try storage.payloadURL(for: record))
        XCTAssertThrowsError(try storage.remove(record, remaining: []))
    }

    @MainActor func testRemovalPersistsAndLateTaskCallbacksCannotRestoreDeletedFile() throws {
        let storage = try disk()
        var removed = LibraryFileRecord(file: file(), server: source)
        var kept = LibraryFileRecord(file: file("kept.txt"), server: source)
        try install(removed, bytes: Data([1, 2, 3, 4]), disk: storage)
        try install(kept, bytes: Data([4, 3, 2, 1]), disk: storage)
        removed.state = .complete
        kept.state = .complete
        try storage.saveRecords([removed, kept])
        let store = FileLibraryStore(storage: storage)
        XCTAssertTrue(store.delete(removed))
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: try FileLibraryPolicy.downloadURL(for: removed.file, server: source))
        task.taskDescription = removed.taskToken
        // Never resume the task; deliver stale events after the deletion commit.
        let temp = storage.root.appendingPathComponent("late-response")
        try Data([1, 2, 3, 4]).write(to: temp)
        store.urlSession(session, downloadTask: task, didFinishDownloadingTo: temp)
        store.urlSession(session, downloadTask: task, didWriteData: 4, totalBytesWritten: 4, totalBytesExpectedToWrite: 4)
        store.urlSession(session, task: task, didCompleteWithError: URLError(.cancelled))
        XCTAssertEqual(store.records.map(\.id), [kept.id])
        XCTAssertNil(store.progress[removed.id])
        XCTAssertNil(try storage.verifiedURL(for: removed))
        XCTAssertTrue(FileManager.default.fileExists(atPath: temp.path))
        let reopened = FileLibraryStore(storage: try FileLibraryStorage(root: storage.root))
        XCTAssertEqual(reopened.records.map(\.id), [kept.id])
        XCTAssertEqual(try Data(contentsOf: reopened.localURL(for: kept)), Data([4, 3, 2, 1]))
    }

    func testDeletionRollsBackWhenManifestCannotBeSaved() throws {
        let storage = try disk()
        var record = LibraryFileRecord(file: file(), server: source)
        try install(record, bytes: Data([1, 2, 3, 4]), disk: storage)
        record.state = .complete
        try storage.saveRecords([record])
        let manifest = storage.root.appendingPathComponent("files.json")
        try FileManager.default.removeItem(at: manifest)
        try FileManager.default.createDirectory(at: manifest, withIntermediateDirectories: true)
        XCTAssertThrowsError(try storage.remove(record, remaining: []))
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(storage.verifiedURL(for: record))), Data([1, 2, 3, 4]))
    }

    func testMissingIndexNeverDiscardsStagedOriginal() throws {
        let storage = try disk()
        let record = LibraryFileRecord(file: file(), server: source)
        let bytes = Data([1, 2, 3, 4])
        try install(record, bytes: bytes, disk: storage)
        let removals = storage.root.appendingPathComponent("removals", isDirectory: true)
        try FileManager.default.createDirectory(at: removals, withIntermediateDirectories: true)
        let staged = removals.appendingPathComponent(record.id)
        try FileManager.default.moveItem(at: storage.payloadURL(for: record), to: staged)
        // The index is absent, so we cannot tell whether deletion ever committed.
        XCTAssertThrowsError(try storage.loadRecords())
        XCTAssertThrowsError(try storage.prepareForDownload())
        XCTAssertEqual(try Data(contentsOf: staged), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: storage.root.appendingPathComponent("files.json").path))
    }

    @MainActor func testRetryFinishesCommittedRemovalBeforeReusingTheFileIdentity() throws {
        let storage = try disk()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LibraryFileProtocol.self]
        var old = LibraryFileRecord(file: file(size: Int64(LibraryFileProtocol.bytes.count)), server: source)
        try install(old, bytes: LibraryFileProtocol.bytes, disk: storage)
        old.state = .complete
        try storage.saveRecords([old])
        let store = FileLibraryStore(storage: storage, configuration: configuration)
        defer { store.invalidate() }
        XCTAssertTrue(store.delete(old))
        XCTAssertTrue(try storage.loadRecords().isEmpty)
        // Reproduce a successful index commit followed by failed staged unlink.
        let staged = storage.root.appendingPathComponent("removals").appendingPathComponent(old.id)
        try LibraryFileProtocol.bytes.write(to: staged)
        store.retry(old)
        let next = try XCTUnwrap(store.records.first)
        XCTAssertEqual(next.id, old.id)
        XCTAssertNotEqual(next.attempt, old.attempt)
        XCTAssertEqual(next.state, .downloading)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.path))
        XCTAssertEqual(try storage.loadRecords(), [next])
        store.cancel(next)
    }

    @MainActor func testFailedRemovalRecoveryPreventsWritingNewDownloadRecord() throws {
        let storage = try disk()
        try storage.saveRecords([])
        let store = FileLibraryStore(storage: storage)
        let record = LibraryFileRecord(file: file(), server: source)
        let invalidStage = storage.root.appendingPathComponent("removals").appendingPathComponent(record.id)
        try FileManager.default.createDirectory(at: invalidStage, withIntermediateDirectories: true)
        store.retry(record)
        XCTAssertTrue(store.records.isEmpty)
        XCTAssertTrue(store.progress.isEmpty)
        XCTAssertNotNil(store.errorMessage)
        let encodedIndex = try Data(contentsOf: storage.root.appendingPathComponent("files.json"))
        let index = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedIndex) as? [String: Any])
        XCTAssertEqual((index["records"] as? [[String: Any]])?.count, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: invalidStage.path))
    }

    @MainActor func testRelaunchRecoversInstalledBytesAndMarksUnfinishedTransferRetryable() throws {
        let storage = try disk()
        let interrupted = LibraryFileRecord(file: file("interrupted.txt"), server: source)
        let installed = LibraryFileRecord(file: file("installed.txt"), server: source)
        try install(installed, bytes: Data([1, 2, 3, 4]), disk: storage)
        try storage.saveRecords([interrupted, installed])
        let store = FileLibraryStore(storage: storage)
        XCTAssertEqual(store.records.map(\.state), [.failed, .complete])
        XCTAssertTrue(store.records[0].message?.contains("中断") == true)
        XCTAssertEqual(try storage.loadRecords().map(\.state), [.failed, .complete])
        try FileManager.default.removeItem(at: store.localURL(for: installed))
        store.reconcileFiles()
        XCTAssertEqual(store.records[1].state, .missing)
    }

    @MainActor func testRealDownloadTaskPublishesValidatedFileAndIgnoresDuplicateStart() async throws {
        let storage = try disk()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LibraryFileProtocol.self]
        let store = FileLibraryStore(storage: storage, configuration: configuration)
        defer { store.invalidate() }
        let file = file(size: Int64(LibraryFileProtocol.bytes.count))
        let record = LibraryFileRecord(file: file, server: source)
        let done = expectation(description: "file download committed")
        let subscription = store.$records.first { $0.first?.state == .complete || $0.first?.state == .failed }
            .sink { _ in done.fulfill() }
        defer { subscription.cancel() }
        store.retry(record)
        store.retry(record)
        await fulfillment(of: [done], timeout: 10)
        XCTAssertEqual(store.records.count, 1)
        let completed = try XCTUnwrap(store.records.first)
        XCTAssertEqual(completed.state, .complete, completed.message ?? "")
        XCTAssertEqual(try Data(contentsOf: store.localURL(for: completed)), LibraryFileProtocol.bytes)
        XCTAssertEqual(try storage.loadRecords().first?.state, .complete)
    }

    @MainActor func testOldCancellationAndDeleteConfirmationCannotAffectRetriedAttempt() throws {
        let storage = try disk()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LibraryFileProtocol.self]
        let store = FileLibraryStore(storage: storage, configuration: configuration)
        defer { store.invalidate() }
        let sourceRecord = LibraryFileRecord(file: file(size: Int64(LibraryFileProtocol.bytes.count)), server: source)
        store.retry(sourceRecord)
        let old = try XCTUnwrap(store.records.first)
        XCTAssertEqual(old.state, .downloading)
        store.cancel(old)
        store.retry(try XCTUnwrap(store.records.first))
        let current = try XCTUnwrap(store.records.first)
        XCTAssertNotEqual(current.attempt, old.attempt)
        XCTAssertEqual(current.state, .downloading)

        // Both URLSession tasks are real, but their main-queue delegates cannot
        // run until this synchronous MainActor test yields. Exercise the old UI snapshot.
        store.cancel(old)
        XCTAssertEqual(store.records.first, current)
        XCTAssertFalse(store.delete(old))
        XCTAssertEqual(store.records.first, current)
        XCTAssertEqual(try storage.loadRecords().first, current)
        XCTAssertTrue(store.errorMessage?.contains("已变化") == true)
        store.cancel(current)
        XCTAssertEqual(store.records.first?.state, .failed)
    }

    @MainActor func testOldPreviewCannotOpenOrDeleteReplacementWithSameNameAndSize() throws {
        let storage = try disk()
        let old = LibraryFileRecord(file: file(), server: source)
        var replacement = LibraryFileRecord(file: file(), server: source)
        try install(replacement, bytes: Data([4, 3, 2, 1]), disk: storage)
        replacement.state = .complete
        try storage.saveRecords([replacement])
        let store = FileLibraryStore(storage: storage)
        XCTAssertEqual(old.id, replacement.id)
        XCTAssertNotEqual(old.attempt, replacement.attempt)
        XCTAssertThrowsError(try store.localURL(for: old))
        XCTAssertFalse(store.delete(old))
        XCTAssertEqual(store.records, [replacement])
        XCTAssertEqual(try Data(contentsOf: store.localURL(for: replacement)), Data([4, 3, 2, 1]))
        XCTAssertEqual(try storage.loadRecords(), [replacement])
    }

    @MainActor func testImageDecoderBoundsDecodedSizeAndReportsCorruptImages() throws {
        let storage = try disk()
        let url = storage.root.appendingPathComponent("large.png")
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 600), format: {
            let value = UIGraphicsImageRendererFormat()
            value.scale = 1
            return value
        }())
        let bytes = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1200, height: 600))
        }.pngData()!
        try bytes.write(to: url)
        let image = try PhotoImageDecoder.decode(url, maximumPixelSize: 120).image
        XCTAssertLessThanOrEqual(image.cgImage!.width, 120)
        XCTAssertLessThanOrEqual(image.cgImage!.height, 120)
        try Data("not an image".utf8).write(to: url)
        XCTAssertThrowsError(try PhotoImageDecoder.decode(url, maximumPixelSize: 2560))
    }

    @MainActor func testImageBatchDeletionKeepsDocumentsUnselectedImagesAndNewDownloadAttempts() async throws {
        let storage = try disk()
        let names: [(String, LibraryFileKind)] = [
            ("delete.png", .image), ("keep.png", .image), ("retry.png", .image), ("notes.txt", .file)
        ]
        var records: [LibraryFileRecord] = []
        for (name, kind) in names {
            var record = LibraryFileRecord(file: file(name, kind: kind), server: source)
            try install(record, bytes: Data([1, 2, 3, 4]), disk: storage)
            record.state = .complete
            records.append(record)
        }
        let staleRetry = records[2]
        records[2].attempt = UUID().uuidString
        try storage.saveRecords(records)
        let store = FileLibraryStore(storage: storage)
        defer { store.invalidate() }

        let result = await store.deleteImages([records[0], records[0], staleRetry, records[3]])
        XCTAssertEqual(result.deleted, 1)
        XCTAssertEqual(result.skipped, 2)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertEqual(store.records, Array(records.dropFirst()))
        XCTAssertEqual(try storage.loadRecords(), Array(records.dropFirst()))
        XCTAssertNil(try storage.verifiedURL(for: records[0]))
        for record in records.dropFirst() {
            XCTAssertEqual(try Data(contentsOf: store.localURL(for: record)), Data([1, 2, 3, 4]))
        }
        XCTAssertFalse(store.deletingLocalImages)
    }

    @MainActor func testImageBatchPartialFailureKeepsFailedRecordAndReportsActualSuccesses() async throws {
        let storage = try disk()
        var records: [LibraryFileRecord] = []
        for name in ["first.png", "protected.png", "last.png"] {
            var record = LibraryFileRecord(file: file(name, kind: .image), server: source)
            try install(record, bytes: Data([1, 2, 3, 4]), disk: storage)
            record.state = .complete
            records.append(record)
        }
        try storage.saveRecords(records)
        let store = FileLibraryStore(storage: storage)
        defer { store.invalidate() }
        // A path changed outside the app after confirmation must be protected,
        // while independent confirmed images can still be removed.
        let protected = try storage.payloadURL(for: records[1])
        try FileManager.default.removeItem(at: protected)
        try FileManager.default.createDirectory(at: protected, withIntermediateDirectories: false)
        let child = protected.appendingPathComponent("do-not-delete.txt")
        try Data("keep".utf8).write(to: child)

        let result = await store.deleteImages(records)
        XCTAssertEqual(result.deleted, 2)
        XCTAssertEqual(result.skipped, 0)
        XCTAssertEqual(result.failures.count, 1)
        XCTAssertTrue(result.failures[0].contains("protected.png"))
        XCTAssertEqual(store.records, [records[1]])
        XCTAssertEqual(try storage.loadRecords(), [records[1]])
        XCTAssertEqual(try String(contentsOf: child, encoding: .utf8), "keep")
        XCTAssertNotNil(store.errorMessage)
        XCTAssertFalse(store.deletingLocalImages)
        XCTAssertNil(store.localImageDeletionMessage)
    }
}
