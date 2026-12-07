import XCTest
@testable import NiceVideos

final class VideoVersionPolicyTests: XCTestCase {
    private let version = String(repeating: "a", count: 64)
    private let base = URL(string: "http://127.0.0.1:8106/")!

    private func video(version: String? = String(repeating: "a", count: 64)) -> Video {
        Video(name: "movie.mp4", size: 4, contentType: "video/mp4", url: "/api/stream/movie.mp4",
              downloadUrl: "/api/download/movie.mp4", version: version)
    }

    private func response(etag: String? = nil, status: Int = 200, url: URL? = nil,
                          extra: [String: String] = [:]) throws -> HTTPURLResponse {
        var headers = ["Content-Type": "video/mp4", "Content-Length": "4", "ETag": etag ?? "\"" + version + "\"",
                       "X-Nice-Video-Version": "1"]
        headers.merge(extra) { _, latest in latest }
        return try XCTUnwrap(HTTPURLResponse(url: url ?? base.appendingPathComponent("api/download/movie.mp4"),
            statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers))
    }

    private func fixture() throws -> (LocalStorage, DownloadRecord) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let disk = try LocalStorage(root: root)
        var record = DownloadRecord(video: video(), server: base)
        let temp = root.appendingPathComponent("transfer")
        try Data([1, 2, 3, 4]).write(to: temp)
        record.remoteDeletionProof = try disk.finish(temp: temp, response: response(), record: record)
        record.state = .complete
        try disk.saveRecords([record])
        return (disk, record)
    }

    func testEveryVersionGetsAnIndependentDownloadIdentity() {
        let old = video(version: nil), first = video(), next = video(version: String(repeating: "b", count: 64))
        XCTAssertNotEqual(old.storageID(server: base), first.storageID(server: base))
        XCTAssertNotEqual(first.storageID(server: base), next.storageID(server: base))
        XCTAssertEqual(old.storageID(server: base), video(version: nil).storageID(server: base))
    }

    func testDownloadAndDeleteRequestsUseTheExactVersion() throws {
        let download = try VideoVersionPolicy.downloadRequest(for: video(), server: base)
        let deletion = try VideoVersionPolicy.deleteRequest(for: video(), server: base)
        XCTAssertEqual(download.value(forHTTPHeaderField: "If-Match"), "\"" + version + "\"")
        XCTAssertEqual(download.value(forHTTPHeaderField: "Accept-Encoding"), "identity")
        XCTAssertEqual(deletion.value(forHTTPHeaderField: "If-Match"), download.value(forHTTPHeaderField: "If-Match"))
        XCTAssertEqual(deletion.httpMethod, "DELETE")
        XCTAssertEqual(deletion.url?.path, "/api/videos/movie.mp4")
        XCTAssertGreaterThanOrEqual(deletion.timeoutInterval, 300)
    }

    func testLegacyDownloadsRemainPossibleButCannotAuthorizeDeletion() throws {
        let legacy = video(version: nil)
        let record = DownloadRecord(video: legacy, server: base)
        XCTAssertNil(try VideoVersionPolicy.downloadRequest(for: legacy, server: base).value(forHTTPHeaderField: "If-Match"))
        XCTAssertNil(try VideoVersionPolicy.downloadedVersion(response: response(), record: record))
        XCTAssertThrowsError(try VideoVersionPolicy.deleteRequest(for: legacy, server: base))
        XCTAssertFalse(record.hasRemoteDeletionProof)
    }

    func testInvalidVersionsAndDifferentDownloadNamesAreRejected() throws {
        for token in ["", "*", String(repeating: "a", count: 63), String(repeating: "A", count: 64), "W/\"" + version + "\""] {
            XCTAssertThrowsError(try VideoVersionPolicy.downloadRequest(for: video(version: token), server: base))
            XCTAssertThrowsError(try VideoVersionPolicy.deleteRequest(for: video(version: token), server: base))
        }
        let mismatch = Video(name: "movie.mp4", size: 4, contentType: "video/mp4", url: "/api/stream/movie.mp4",
                             downloadUrl: "/api/download/other.mp4", version: version)
        XCTAssertThrowsError(try VideoVersionPolicy.deleteRequest(for: mismatch, server: base))
    }

    func testDownloadProofRequiresAnExactSuccessfulResponse() throws {
        let record = DownloadRecord(video: video(), server: base)
        XCTAssertEqual(try VideoVersionPolicy.downloadedVersion(response: response(), record: record), version)
        for etag in ["", "*", "W/\"" + version + "\"", "\"" + String(repeating: "b", count: 64) + "\""] {
            XCTAssertThrowsError(try VideoVersionPolicy.downloadedVersion(response: response(etag: etag), record: record))
        }
        for status in [206, 302, 412, 428] {
            XCTAssertThrowsError(try VideoVersionPolicy.downloadedVersion(response: response(status: status), record: record))
        }
        XCTAssertThrowsError(try VideoVersionPolicy.downloadedVersion(response: response(url: URL(string: "http://other.example/api/download/movie.mp4")!), record: record))
        XCTAssertThrowsError(try VideoVersionPolicy.downloadedVersion(response: response(extra: ["Content-Range": "bytes 0-3/4"]), record: record))
        XCTAssertThrowsError(try VideoVersionPolicy.downloadedVersion(response: response(extra: ["Content-Length": "8"]), record: record))
        XCTAssertThrowsError(try VideoVersionPolicy.downloadedVersion(response: response(extra: ["X-Nice-Video-Version": ""]), record: record))
    }

    func testPreflightRejectsAnOldServerThatIgnoresIfMatch() throws {
        let request = try VideoVersionPolicy.deletionPreflightRequest(for: video(), server: base)
        XCTAssertEqual(request.httpMethod, "HEAD")
        XCTAssertThrowsError(try VideoVersionPolicy.validateDeletionPreflight(response(extra: ["X-Nice-Video-Version": ""]), request: request, video: video()))
        XCTAssertNoThrow(try VideoVersionPolicy.validateDeletionPreflight(response(extra: ["X-Nice-Video-Version": "1"]), request: request, video: video()))
        XCTAssertThrowsError(try VideoVersionPolicy.validateDeletionPreflight(response(etag: "\"stale\"", extra: ["X-Nice-Video-Version": "1"]), request: request, video: video()))
    }

    func testPersistedProofSurvivesRelaunchWithoutInventingLegacyProof() throws {
        let (disk, record) = try fixture()
        XCTAssertTrue(record.hasRemoteDeletionProof)
        let restored = try LocalStorage(root: disk.root)
        let loaded = try XCTUnwrap(restored.loadRecords().first)
        XCTAssertEqual(loaded.remoteDeletionProof, record.remoteDeletionProof)
        XCTAssertNoThrow(try restored.verifyRemoteDeletionCopy(for: loaded))
        var legacy = loaded
        legacy.remoteDeletionProof = nil
        XCTAssertNotNil(restored.verifiedFile(for: legacy))
        XCTAssertThrowsError(try restored.verifyRemoteDeletionCopy(for: legacy))
    }

    func testSameSizeLocalReplacementCannotAuthorizeRemoteDeletion() throws {
        let (disk, record) = try fixture()
        let file = try disk.destination(for: record)
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate]
        try Data([5, 6, 7, 8]).write(to: file, options: .atomic)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path) }
        XCTAssertNotNil(disk.verifiedFile(for: record), "Playable legacy size checks are independent from deletion permission")
        XCTAssertThrowsError(try disk.verifyRemoteDeletionCopy(for: record))
    }

    func testSameSizeInPlaceEditWithRestoredMtimeInvalidatesTheProof() throws {
        let (disk, record) = try fixture()
        let file = try disk.destination(for: record)
        let modified = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate])
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data([5, 6, 7, 8]))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        XCTAssertThrowsError(try disk.verifyRemoteDeletionCopy(for: record))
    }

    func testMismatchedDownloadResponseNeverPublishesAFileOrProof() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = try LocalStorage(root: root)
        let record = DownloadRecord(video: video(), server: base)
        let temp = root.appendingPathComponent("transfer")
        try Data([1, 2, 3, 4]).write(to: temp)
        XCTAssertThrowsError(try disk.finish(temp: temp, response: response(etag: "\"stale\""), record: record))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try disk.destination(for: record).path))
        XCTAssertNil(record.remoteDeletionProof)
    }
}
