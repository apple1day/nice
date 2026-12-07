import XCTest
@testable import NiceVideos

final class ServerVideoDeletionTests: XCTestCase {
    private func video(downloadURL: String) -> Video {
        Video(name: "中文 a+b%#.mp4", size: 1024, contentType: "video/mp4",
              url: "/api/stream/%E4%B8%AD%E6%96%87%20a+b%25%23.mp4",
              downloadUrl: downloadURL)
    }

    func testDeleteEndpointReusesServerEncodedFilenameExactlyOnce() throws {
        let base = try ServerAddress.normalize("http://192.168.19.70:8106")
        let item = video(downloadURL: "/api/download/%E4%B8%AD%E6%96%87%20a+b%25%23.mp4")
        let result = try ServerAddress.deleteEndpoint(for: item, on: base)
        XCTAssertEqual(result.absoluteString,
                       "http://192.168.19.70:8106/api/videos/%E4%B8%AD%E6%96%87%20a+b%25%23.mp4")
        XCTAssertEqual(result.path, "/api/videos/中文 a+b%#.mp4")
    }

    func testDeleteEndpointRejectsUnexpectedDownloadPath() throws {
        let base = try ServerAddress.normalize("http://192.168.19.70:8106")
        for path in [
            "/download/demo.mp4",
            "/api/stream/demo.mp4",
            "/api/download/",
            "/api/download/folder/demo.mp4",
            "/api/download/demo.mp4?token=x",
            "/api/download/demo.mp4#fragment"
        ] {
            XCTAssertThrowsError(try ServerAddress.deleteEndpoint(for: video(downloadURL: path), on: base), path)
        }
    }

    @MainActor private func downloadFixture() throws -> (LocalStorage, [DownloadRecord], VideoStore) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let suite = "remote-deletion-lease." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let base = try ServerAddress.normalize("http://127.0.0.1:9")
        defaults.set(base.absoluteString, forKey: "server")
        let disk = try LocalStorage(root: root)
        var records: [DownloadRecord] = []
        for index in 0..<2 {
            let name = "movie\(index).mp4"
            let version = String(repeating: index == 0 ? "a" : "b", count: 64)
            let video = Video(name: name, size: 4, contentType: "video/mp4", url: "/api/stream/" + name,
                              downloadUrl: "/api/download/" + name, version: version)
            var record = DownloadRecord(video: video, server: base)
            let temp = root.appendingPathComponent("transfer\(index)")
            try Data([1, 2, 3, 4]).write(to: temp)
            let response = try XCTUnwrap(HTTPURLResponse(url: VideoVersionPolicy.downloadURL(for: video, server: base),
                statusCode: 200, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "4",
                    "ETag": "\"" + version + "\"", "X-Nice-Video-Version": "1"]))
            record.remoteDeletionProof = try disk.finish(temp: temp, response: response, record: record)
            record.state = .complete
            records.append(record)
        }
        try disk.saveRecords(records)
        return (disk, records, VideoStore(storage: disk, defaults: defaults, restoreDownloads: false))
    }

    private func deletionResponse(_ request: URLRequest, record: DownloadRecord) throws -> (Data, URLResponse) {
        let version = try XCTUnwrap(record.video.version)
        let response = try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(request.url), statusCode: 200,
            httpVersion: "HTTP/1.1", headerFields: ["ETag": "\"" + version + "\"", "X-Nice-Video-Version": "1"]))
        let data = request.httpMethod == "DELETE"
            ? try JSONSerialization.data(withJSONObject: ["deleted": record.video.name, "version": version]) : Data()
        return (data, response)
    }

    @MainActor func testLocalCopyIsProtectedAcrossPreflightAndDeleteWhileOtherCopiesRemainManageable() async throws {
        let (disk, rows, store) = try downloadFixture()
        let record = rows[0]
        XCTAssertTrue(store.markForDeletion(record.id))
        var methods: [String] = []
        try await store.deleteServerVideo(record.video, downloadedRecord: record, refreshAfterDeletion: false) { request in
            methods.append(request.httpMethod ?? "")
            await Task.yield()
            store.removeFromDevice(record)
            XCTAssertNotNil(disk.verifiedFile(for: record))
            XCTAssertEqual(store.deleteAllPendingVideos(), 0)
            XCTAssertThrowsError(try store.protectRemoteDeletionCopy(record))
            store.retry(record)
            XCTAssertEqual(store.record(for: record.video)?.taskToken, record.taskToken)
            XCTAssertTrue(store.errorMessage?.contains("远程原片") == true)
            if request.httpMethod == "HEAD" {
                let result = store.deleteBatch(BatchDeletionRequest(scope: .localVideos, records: rows))
                XCTAssertEqual(result.removedTokens, [rows[1].taskToken])
                XCTAssertEqual(result.failures.count, 1)
                XCTAssertNil(disk.verifiedFile(for: rows[1]))
            }
            XCTAssertEqual(try Data(contentsOf: disk.destination(for: record)), Data([1, 2, 3, 4]))
            return try self.deletionResponse(request, record: record)
        }
        XCTAssertEqual(methods, ["HEAD", "DELETE"])
        XCTAssertNotNil(disk.verifiedFile(for: record))
        store.removeFromDevice(record)
        XCTAssertNil(disk.verifiedFile(for: record), "A finished remote cleanup must release local protection")
    }

    @MainActor func testPreflightAndDeleteFailuresReleaseLocalProtection() async throws {
        for failingMethod in ["HEAD", "DELETE"] {
            let (disk, rows, store) = try downloadFixture()
            let record = rows[0]
            do {
                try await store.deleteServerVideo(record.video, downloadedRecord: record, refreshAfterDeletion: false) { request in
                    store.removeFromDevice(record)
                    XCTAssertNotNil(disk.verifiedFile(for: record))
                    if request.httpMethod == failingMethod { throw URLError(.timedOut) }
                    return try self.deletionResponse(request, record: record)
                }
                XCTFail("Expected \(failingMethod) failure")
            } catch {
                XCTAssertEqual((error as? URLError)?.code, .timedOut)
            }
            XCTAssertNotNil(disk.verifiedFile(for: record))
            store.removeFromDevice(record)
            XCTAssertNil(disk.verifiedFile(for: record))
        }
    }

    @MainActor func testCanceledRequestReleasesProtectionWithoutDeletingTheLocalCopy() async throws {
        let (disk, rows, store) = try downloadFixture()
        let record = rows[0]
        do {
            try await store.deleteServerVideo(record.video, downloadedRecord: record, refreshAfterDeletion: false) { _ in
                store.removeFromDevice(record)
                XCTAssertNotNil(disk.verifiedFile(for: record))
                throw CancellationError()
            }
            XCTFail("Expected cancellation")
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNotNil(disk.verifiedFile(for: record))
        let next = try store.protectRemoteDeletionCopy(record)
        store.releaseRemoteDeletionCopy(record.id, lease: UUID())
        store.removeFromDevice(record)
        XCTAssertNotNil(disk.verifiedFile(for: record), "An unrelated token must not release a live protection")
        store.releaseRemoteDeletionCopy(record.id, lease: next)
        store.removeFromDevice(record)
        XCTAssertNil(disk.verifiedFile(for: record))
    }
}
