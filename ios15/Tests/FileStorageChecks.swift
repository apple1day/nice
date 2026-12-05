import CryptoKit
import Foundation

@main struct FileStorageChecks {
    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition { throw FileFailure(message: message) }
    }

    private static func file(_ name: String, bytes: Int64 = 4, kind: String = "file", version: String? = nil) -> LibraryFile {
        var route = URLComponents()
        route.path = "/api/file-download/" + name
        return LibraryFile(name: name, size: bytes, contentType: kind == "image" ? "image/png" : "application/octet-stream",
                           downloadUrl: route.percentEncodedPath, kind: kind, version: version)
    }

    static func main() async throws {
        let manager = FileManager.default
        let scratch = manager.temporaryDirectory.appendingPathComponent("file-check-" + UUID().uuidString)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: scratch) }
        let folder = scratch.appendingPathComponent("Files")
        let storage = FileStorage(folder: folder)
        let base = URL(string: "http://example.test:8106/")!
        let picture = file("猫 空格 #50%.PNG", kind: "image")
        let document = file("说明.txt")
        let empty = file("empty.zip", bytes: 0)
        let bytes = Data([1, 2, 3, 4])
        let temp = scratch.appendingPathComponent("transfer")
        let response = HTTPURLResponse(url: try FilePolicy.downloadURL(picture, server: base), statusCode: 200,
                                       httpVersion: nil, headerFields: [:])!

        try expect(picture.isImage && !document.isImage, "picture/file classification")
        try expect(!file("not-an-image.pdf", kind: "image").isImage, "unsupported picture extension has no preview")
        try expect(try FilePolicy.downloadURL(picture, server: base).path == "/api/file-download/" + picture.name,
                   "Unicode, spaces, percent and hash names round trip")
        for name in ["", ".hidden", "../outside.txt", "a/b.txt", "a\\b.txt", "bad\n.txt"] {
            try expect((try? FilePolicy.downloadURL(file(name), server: base)) == nil, "unsafe name accepted: \(name)")
        }
        for route in ["https://other.test/api/file-download/说明.txt", "//other.test/api/file-download/说明.txt",
                      "/api/file-download/说明.txt?token=1", "/api/file-download/说明.txt#part",
                      "/api/download/说明.txt", "/api/file-download/../说明.txt"] {
            let bad = LibraryFile(name: document.name, size: 4, contentType: "text/plain", downloadUrl: route, kind: "file")
            try expect((try? FilePolicy.downloadURL(bad, server: base)) == nil, "untrusted download route accepted")
        }
        let catalog = try FilePolicy.catalog(JSONEncoder().encode(["files": [picture, document, document, file("../bad")]]), server: base)
        try expect(catalog.count == 2, "catalog filters invalid entries and duplicate names")
        let long = file(String(repeating: "猫", count: 70) + ".png", kind: "image")
        try expect(try FilePolicy.filename(long, server: base).utf8.count < 255, "local UTF-8 filename is bounded")
        try expect(FilePolicy.validName(String(repeating: "a", count: 251) + ".txt"), "255-byte server names are supported")
        try expect(!FilePolicy.validName(String(repeating: "a", count: 252) + ".txt"), "256-byte server names are rejected")
        try expect(FilePolicy.validName("家庭👨‍👩‍👧‍👦.jpg"), "emoji joining characters are valid server filenames")
        try expect(!FilePolicy.validName("bad\0.txt"), "NUL remains invalid")
        try expect(try FilePolicy.identity(document, server: URL(string: "HTTP://EXAMPLE.TEST:80/")!) ==
                   FilePolicy.identity(document, server: URL(string: "http://example.test/")!), "canonical server identity")
        try expect(try FilePolicy.identity(document, server: base) !=
                   FilePolicy.identity(document, server: URL(string: "http://other.test:8106/")!), "server isolation")

        try expect(try await storage.scan().isEmpty, "empty initial library")
        try bytes.write(to: temp)
        let original = try await storage.install(temp, response: response, file: picture, server: base, installationID: UUID())
        let originalURL = try await storage.localURL(original)
        try expect(try Data(contentsOf: originalURL) == bytes, "completed image installed")
        try expect(try await FileStorage(folder: folder).scan() == [original], "cold launch restores index")

        try Data([1]).write(to: temp)
        try expect((try? await storage.install(temp, response: response, file: picture, server: base, installationID: UUID())) == nil,
                   "truncated download rejected")
        try expect(!manager.fileExists(atPath: temp.path), "failed download temporary file removed")
        try expect(try Data(contentsOf: originalURL) == bytes, "bad replacement preserves installed image")
        for status in [206, 404, 500] {
            try bytes.write(to: temp)
            let errorResponse = HTTPURLResponse(url: response.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
            try expect((try? await storage.install(temp, response: errorResponse, file: picture, server: base, installationID: UUID())) == nil,
                       "HTTP \(status) rejected even when length matches")
        }
        for headers in [["Content-Range": "bytes 0-3/4"], ["Content-Length": "5"], ["Content-Encoding": "gzip"]] {
            try bytes.write(to: temp)
            let unsafeResponse = HTTPURLResponse(url: response.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
            try expect((try? await storage.install(temp, response: unsafeResponse, file: picture, server: base, installationID: UUID())) == nil,
                       "partial, mismatched-length or compressed response rejected")
        }
        try bytes.write(to: temp)
        let redirected = HTTPURLResponse(url: URL(string: "http://other.test/download")!, statusCode: 200,
                                         httpVersion: nil, headerFields: nil)!
        try expect((try? await storage.install(temp, response: redirected, file: picture, server: base, installationID: UUID())) == nil,
                   "cross-origin response rejected")

        try Data([9, 8, 7, 6]).write(to: temp)
        let newer = try await storage.install(temp, response: response, file: picture, server: base, installationID: UUID())
        try await storage.remove(original)
        try expect(try await storage.scan() == [newer], "stale cancellation or delete dialog cannot remove newer installation")
        try expect(try Data(contentsOf: originalURL) == Data([9, 8, 7, 6]), "newer bytes survive stale removal")

        // A failed index update rolls back the file move instead of losing data.
        let index = folder.appendingPathComponent(".nice-files-index.json")
        let indexData = try Data(contentsOf: index)
        try manager.removeItem(at: index)
        try manager.createDirectory(at: index, withIntermediateDirectories: false)
        let failedRemoval: Void? = try? await storage.remove(newer)
        try expect(failedRemoval == nil && manager.fileExists(atPath: originalURL.path), "delete/index transaction rollback")
        try manager.removeItem(at: index)
        try indexData.write(to: index)

        // Do not follow a substituted link or recursively delete a directory.
        try manager.removeItem(at: originalURL)
        let external = scratch.appendingPathComponent("external")
        try bytes.write(to: external)
        try manager.createSymbolicLink(at: originalURL, withDestinationURL: external)
        try expect((try? await storage.localURL(newer)) == nil, "image viewer cannot open symbolic link")
        let linkRemoval: Void? = try? await storage.remove(newer)
        try expect(linkRemoval == nil && (try? Data(contentsOf: external)) == bytes, "outside file protected")
        try manager.removeItem(at: originalURL)
        try manager.createDirectory(at: originalURL, withIntermediateDirectories: false)
        let keep = originalURL.appendingPathComponent("keep")
        try bytes.write(to: keep)
        let directoryRemoval: Void? = try? await storage.remove(newer)
        try expect(directoryRemoval == nil && manager.fileExists(atPath: keep.path), "substituted directory protected")
        try manager.removeItem(at: originalURL)
        try bytes.write(to: originalURL)
        try await storage.remove(newer)
        try expect(try await FileStorage(folder: folder).scan().isEmpty, "deletion survives relaunch")

        let textBytes = Data("text".utf8)
        try textBytes.write(to: temp)
        let textResponse = HTTPURLResponse(url: try FilePolicy.downloadURL(document, server: base), statusCode: 200,
                                          httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!
        let textRecord = try await storage.install(temp, response: textResponse, file: document, server: base, installationID: UUID())
        try expect(!textRecord.file.isImage, "ordinary text files saved without image preview")
        try Data().write(to: temp)
        let emptyResponse = HTTPURLResponse(url: try FilePolicy.downloadURL(empty, server: base), statusCode: 200,
                                           httpVersion: nil, headerFields: nil)!
        let emptyRecord = try await storage.install(temp, response: emptyResponse, file: empty, server: base, installationID: UUID())
        try expect(try await storage.scan().count == 2 && emptyRecord.file.size == 0, "zero-byte ordinary file is valid")
        try Data([1]).write(to: try await storage.localURL(textRecord))
        try expect(try await storage.scan() == [emptyRecord], "externally truncated file is not treated as complete")

        let linkedFolder = scratch.appendingPathComponent("LinkedFiles")
        try manager.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
        try expect((try? await FileStorage(folder: linkedFolder).scan()) == nil, "library root cannot be symbolic link")
        try await recoveryChecks(scratch: scratch, base: base, picture: picture, response: response)
        try await imageVersionChecks(scratch: scratch, base: base)
        try await remoteImageDeletionChecks(scratch: scratch, base: base)
        print("FileStorageChecks passed")
    }

    private static func imageVersionChecks(scratch: URL, base: URL) async throws {
        // Cross a hashing chunk boundary to exercise streaming, without a huge fixture.
        let bytes = Data(repeating: 37, count: 1024 * 1024 + 11)
        let version = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let picture = file("新版猫 #50%.PNG", bytes: Int64(bytes.count), kind: "image", version: version)
        let legacy = file(picture.name, bytes: picture.size, kind: "image")
        let storage = FileStorage(folder: scratch.appendingPathComponent("VersionedFiles"))
        let temporary = scratch.appendingPathComponent("versioned-transfer")
        let request = try FilePolicy.downloadRequest(picture, server: base)
        try expect(request.value(forHTTPHeaderField: "If-Match") == "\"" + version + "\"", "download is pinned to catalog version")
        try expect(try FilePolicy.downloadRequest(legacy, server: base).value(forHTTPHeaderField: "If-Match") == nil,
                   "old server downloads remain supported")
        try expect(try FilePolicy.identity(picture, server: base) != FilePolicy.identity(legacy, server: base),
                   "legacy file cannot impersonate a versioned download")
        let changedVersion = file(picture.name, bytes: picture.size, kind: "image", version: String(repeating: "b", count: 64))
        try expect(try FilePolicy.identity(picture, server: base) != FilePolicy.identity(changedVersion, server: base),
                   "same-name and same-size replacement has an independent identity")
        for invalid in ["", "*", "\"" + version + "\"", version.uppercased(), String(repeating: "x", count: 64)] {
            try expect((try? FilePolicy.downloadURL(file("bad.png", kind: "image", version: invalid), server: base)) == nil,
                       "malformed version rejected")
        }
        let validResponse = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil,
                                            headerFields: ["ETag": "\"" + version + "\""])!
        for headers in [[:], ["ETag": version], ["ETag": "W/\"" + version + "\""], ["ETag": "\"changed\""]] {
            try bytes.write(to: temporary)
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: headers)!
            try expect((try? await storage.install(temporary, response: response, file: picture, server: base, installationID: UUID())) == nil,
                       "download requires matching strong ETag")
        }
        try Data(repeating: 44, count: bytes.count).write(to: temporary)
        try expect((try? await storage.install(temporary, response: validResponse, file: picture, server: base, installationID: UUID())) == nil,
                   "same-size wrong bytes rejected even with matching ETag")
        try bytes.write(to: temporary)
        let installed = try await storage.install(temporary, response: validResponse, file: picture, server: base, installationID: UUID())
        try await storage.verifyRemoteCopy(installed)
        let localURL = try await storage.localURL(installed)
        try Data(repeating: 44, count: bytes.count).write(to: localURL)
        let modifiedVerification: Void? = try? await storage.verifyRemoteCopy(installed)
        try expect(modifiedVerification == nil, "same-size local edits block remote deletion")
        try bytes.write(to: localURL)
        try await storage.verifyRemoteCopy(installed)
        let deleteRequest = try FilePolicy.remoteDeleteRequest(installed)
        try expect(deleteRequest.httpMethod == "DELETE" && deleteRequest.url?.path == "/api/files/" + picture.name,
                   "remote deletion uses dedicated escaped file route")
        try expect(deleteRequest.value(forHTTPHeaderField: "If-Match") == "\"" + version + "\"",
                   "delete cannot affect a changed server version")
        let oldRecord = StoredFile(id: try FilePolicy.identity(legacy, server: base), file: legacy,
                                   server: base.absoluteString, filename: try FilePolicy.filename(legacy, server: base),
                                   installedAt: Date(), installationID: UUID())
        try expect((try? FilePolicy.remoteDeleteRequest(oldRecord)) == nil, "unversioned old downloads cannot authorize deletion")
        let document = file("notes.txt", version: version)
        let documentRecord = StoredFile(id: try FilePolicy.identity(document, server: base), file: document,
                                        server: base.absoluteString, filename: try FilePolicy.filename(document, server: base),
                                        installedAt: Date(), installationID: UUID())
        try expect((try? FilePolicy.remoteDeleteRequest(documentRecord)) == nil, "ordinary files never enter image cleanup")
        let success = HTTPURLResponse(url: deleteRequest.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let successData = try JSONEncoder().encode(["deleted": picture.name])
        try FilePolicy.validateRemoteDeletion(data: successData, response: success, request: deleteRequest, name: picture.name)
        for payload in [Data("<html>old server</html>".utf8), try JSONEncoder().encode(["deleted": "another.png"])] {
            let accepted: Void? = try? FilePolicy.validateRemoteDeletion(data: payload, response: success,
                                                                        request: deleteRequest, name: picture.name)
            try expect(accepted == nil, "HTTP 200 alone is not proof that the server deleted the requested image")
        }
        for code in [204, 301, 404, 405, 412, 428, 500] {
            let response = HTTPURLResponse(url: deleteRequest.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            let accepted: Void? = try? FilePolicy.validateRemoteDeletion(data: successData, response: response,
                                                                        request: deleteRequest, name: picture.name)
            try expect(accepted == nil, "HTTP \(code) must not be counted as a successful remote deletion")
        }
        let redirected = HTTPURLResponse(url: URL(string: "https://other.test/api/files/anything")!, statusCode: 200,
                                         httpVersion: nil, headerFields: nil)!
        let acceptedRedirect: Void? = try? FilePolicy.validateRemoteDeletion(data: successData, response: redirected,
                                                                           request: deleteRequest, name: picture.name)
        try expect(acceptedRedirect == nil, "redirected deletion response rejected")
        try await remoteDeletionChecks(first: installed, base: base)
    }

    @MainActor private static func remoteDeletionChecks(first: StoredFile, base: URL) async throws {
        let secondFile = file("second.png", bytes: first.file.size, kind: "image", version: first.file.version)
        let second = StoredFile(id: try FilePolicy.identity(secondFile, server: base), file: secondFile,
                                server: base.absoluteString, filename: try FilePolicy.filename(secondFile, server: base),
                                installedAt: Date(), installationID: UUID())
        let connection = UUID()
        let plan = RemoteImageDeletionPlan(server: base.absoluteString, connection: connection, records: [first, second])
        var connected = true
        var current = [first.id: first, second.id: second]
        var requested: [String] = []
        let switchedDuringVerify = await RemoteImageDeletion.run(plan, connectionIsCurrent: { connected },
            currentRecord: { current[$0.id] }, verifyLocal: { _ in connected = false },
            deleteRemote: { requested.append($0.id) }, didDelete: { _ in })
        try expect(requested.isEmpty && switchedDuringVerify.skipped == 2,
                   "server changes during verification prevent even the first DELETE")
        connected = true
        let switchedAfterFirst = await RemoteImageDeletion.run(plan, connectionIsCurrent: { connected },
            currentRecord: { current[$0.id] }, verifyLocal: { _ in },
            deleteRemote: { requested.append($0.id); connected = false }, didDelete: { _ in })
        try expect(requested == [first.id] && switchedAfterFirst.deleted == 1 && switchedAfterFirst.skipped == 1,
                   "switching servers stops the remainder of the confirmed batch")
        connected = true
        requested = []
        let replaced = StoredFile(id: first.id, file: first.file, server: first.server, filename: first.filename,
                                  installedAt: first.installedAt, installationID: UUID())
        current[first.id] = replaced
        let stale = await RemoteImageDeletion.run(plan, connectionIsCurrent: { connected },
            currentRecord: { current[$0.id] }, verifyLocal: { _ in },
            deleteRemote: { requested.append($0.id) }, didDelete: { _ in })
        try expect(requested == [second.id] && stale.skipped == 1 && stale.deleted == 1,
                   "a stale dialog cannot authorize deletion using a new local installation")
        requested = []
        current[first.id] = first
        let failed = await RemoteImageDeletion.run(plan, connectionIsCurrent: { connected },
            currentRecord: { current[$0.id] }, verifyLocal: { record in
                if record.id == first.id { throw FileFailure(message: "local copy missing") }
            }, deleteRemote: { requested.append($0.id) }, didDelete: { _ in })
        try expect(requested == [second.id] && failed.deleted == 1 && failed.failures.count == 1,
                   "missing or changed local copy is reported and never sent for deletion")
        requested = []
        let duplicates = RemoteImageDeletionPlan(server: base.absoluteString, connection: connection, records: [first, first])
        let deduplicated = await RemoteImageDeletion.run(duplicates, connectionIsCurrent: { true },
            currentRecord: { current[$0.id] }, verifyLocal: { _ in },
            deleteRemote: { requested.append($0.id) }, didDelete: { _ in })
        try expect(requested == [first.id] && deduplicated.deleted == 1 && deduplicated.skipped == 1,
                   "the same confirmed local record can be deleted remotely at most once")
    }

    private static func remoteImageDeletionChecks(scratch: URL, base: URL) async throws {
        let manager = FileManager.default
        let folder = scratch.appendingPathComponent("RemoteImageFiles")
        let storage = FileStorage(folder: folder)
        let temp = scratch.appendingPathComponent("remote-image-transfer")
        let originalBytes = Data([1, 2, 3, 4])
        let originalHash = "9f64a747e1b97f131fabb6b447296c9b6f0201e79fb3c5356e6c77e89b6a806a"
        let image = file("猫 空格 #50%2F.PNG", kind: "image", version: originalHash)

        func install(_ item: LibraryFile, data: Data) async throws -> StoredFile {
            try data.write(to: temp)
            let response = HTTPURLResponse(url: try FilePolicy.downloadURL(item, server: base), statusCode: 200,
                                           httpVersion: nil,
                                           headerFields: item.version.map { ["ETag": "\"" + $0 + "\""] })!
            return try await storage.install(temp, response: response, file: item,
                                             server: base, installationID: UUID())
        }

        let original = try await install(image, data: originalBytes)
        let localURL = try await storage.localURL(original)
        let request = try await storage.remoteImageDeleteRequest(original, server: base)
        try expect(request.httpMethod == "DELETE" && request.httpBody == nil,
                   "remote image deletion uses the shared versioned endpoint without a second proof protocol")
        try expect(request.url?.host == base.host && request.url?.port == base.port
                   && request.url?.path == "/api/files/" + image.name,
                   "image deletion stays on the original server and preserves the exact Unicode filename")
        try expect(request.url?.absoluteString.contains("%252F") == true && request.url?.fragment == nil,
                   "literal percent escapes and hash characters are encoded once")
        try expect(request.value(forHTTPHeaderField: "If-Match") == "\"" + originalHash + "\"",
                   "strong If-Match equals the known SHA256 of actual local bytes")
        let unchangedRecords = try await storage.scan()
        try expect(try Data(contentsOf: localURL) == originalBytes && unchangedRecords == [original],
                   "preparing a remote delete keeps the downloaded image and index")

        let canonicalRequest = try await storage.remoteImageDeleteRequest(original,
            server: URL(string: "HTTP://EXAMPLE.TEST:8106/")!)
        try expect(canonicalRequest.url == request.url, "equivalent canonical server accepted")
        try expect((try? await storage.remoteImageDeleteRequest(original,
                   server: URL(string: "http://another.test:8106/")!)) == nil,
                   "wrong-server image deletion is rejected")
        try expect((try? await storage.remoteImageDeleteRequest(original,
                   server: URL(string: "https://example.test:8106/")!)) == nil,
                   "a changed scheme is a different server")

        for item in [file("ordinary.png", version: originalHash), file("document.pdf", kind: "image", version: originalHash),
                     file("empty.png", bytes: 0, kind: "image", version: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")] {
            let data = item.size == 0 ? Data() : originalBytes
            let record = try await install(item, data: data)
            try expect((try? await storage.remoteImageDeleteRequest(record, server: base)) == nil,
                       "only nonempty supported images qualify for remote deletion")
        }

        // The recorded version was verified during installation. A same-size
        // external edit must fail locally before any DELETE can be sent.
        try Data([4, 3, 2, 1]).write(to: localURL)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "same-size external edits fail content verification before remote deletion")
        try Data([1]).write(to: localURL)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "truncated local image cannot authorize deletion")
        try Data([1, 2, 3, 4, 5]).write(to: localURL)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "larger local replacement cannot authorize deletion")
        try manager.removeItem(at: localURL)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "missing local image cannot authorize deletion")

        let outside = scratch.appendingPathComponent("outside-image.png")
        try originalBytes.write(to: outside)
        try manager.createSymbolicLink(at: localURL, withDestinationURL: outside)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "symbolic links cannot serve as downloaded image evidence")
        try expect(try Data(contentsOf: outside) == originalBytes, "proof verification leaves outside files untouched")
        try manager.removeItem(at: localURL)
        try manager.createDirectory(at: localURL, withIntermediateDirectories: false)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "a substituted directory cannot authorize deletion")
        try manager.removeItem(at: localURL)
        try originalBytes.write(to: localURL)

        let replacement = try await install(image, data: originalBytes)
        try expect((try? await storage.remoteImageDeleteRequest(original, server: base)) == nil,
                   "an old confirmation cannot authorize deletion after the local image was reinstalled")
        _ = try await storage.remoteImageDeleteRequest(replacement, server: base)
        let absent = StoredFile(id: replacement.id, file: replacement.file, server: replacement.server,
                                filename: replacement.filename, installedAt: replacement.installedAt, installationID: UUID())
        try expect((try? await storage.remoteImageDeleteRequest(absent, server: base)) == nil,
                   "a fabricated installation snapshot is rejected")

        let largeBytes = Data(repeating: 0x5a, count: 2 * 1024 * 1024 + 17)
        let largeVersion = "c8eb7ce230a6e501f7a84684fbe5108a58703a22733e7b579039c939f38f9a88"
        let large = try await install(file("large.png", bytes: Int64(largeBytes.count), kind: "image", version: largeVersion), data: largeBytes)
        let largeRequest = try await storage.remoteImageDeleteRequest(large, server: base)
        try expect(largeRequest.value(forHTTPHeaderField: "If-Match") == "\"" + largeVersion + "\"",
                   "streaming hash covers multiple chunks and the final partial chunk")
        let relaunched = FileStorage(folder: folder)
        let relaunchRequest = try await relaunched.remoteImageDeleteRequest(large, server: base)
        try expect(relaunchRequest.value(forHTTPHeaderField: "If-Match") == largeRequest.value(forHTTPHeaderField: "If-Match"),
                   "versioned stored records remain valid after relaunch")
        let legacy = try await install(file("legacy.png", kind: "image"), data: originalBytes)
        let legacyURL = try await storage.localURL(legacy)
        try expect(try Data(contentsOf: legacyURL) == originalBytes, "legacy unversioned records remain readable")
        try expect((try? await storage.remoteImageDeleteRequest(legacy, server: base)) == nil,
                   "legacy downloads cannot authorize remote deletion without a verified recorded version")
        let legacyAfterRelaunch = try await FileStorage(folder: folder).localURL(legacy)
        try expect(legacyAfterRelaunch == legacyURL, "legacy unversioned index survives relaunch")

        let linkedFolder = scratch.appendingPathComponent("LinkedRemoteImageFiles")
        try manager.createSymbolicLink(at: linkedFolder, withDestinationURL: folder)
        try expect((try? await FileStorage(folder: linkedFolder).remoteImageDeleteRequest(replacement, server: base)) == nil,
                   "a substituted library root is rejected before hashing")
    }

    private static func recoveryChecks(scratch: URL, base: URL, picture: LibraryFile, response: HTTPURLResponse) async throws {
        let manager = FileManager.default
        let folder = scratch.appendingPathComponent("RecoveryFiles")
        let storage = FileStorage(folder: folder)
        let temp = scratch.appendingPathComponent("recovery-transfer")
        let originalBytes = Data([1, 2, 3, 4])
        let replacementBytes = Data([9, 8, 7, 6])
        try originalBytes.write(to: temp)
        let original = try await storage.install(temp, response: response, file: picture, server: base, installationID: UUID())
        let target = try await storage.localURL(original)
        let index = folder.appendingPathComponent(".nice-files-index.json")
        let journal = folder.appendingPathComponent(".nice-files-transaction.json")

        // Process exits after moving a file for deletion, before committing index.
        let interruptedDelete = FileTransaction(operation: .remove, record: original, hadOriginal: true, token: UUID())
        let pendingDeleteBackup = folder.appendingPathComponent(interruptedDelete.backupName)
        try JSONEncoder().encode(interruptedDelete).write(to: journal)
        try manager.moveItem(at: target, to: pendingDeleteBackup)
        let savedIndex = try Data(contentsOf: index)
        try manager.removeItem(at: index)
        try expect((try? await FileStorage(folder: folder).scan()) == nil,
                   "missing index must not be mistaken for a committed deletion")
        try expect(try Data(contentsOf: pendingDeleteBackup) == originalBytes,
                   "missing index preserves the only original backup")
        try expect(manager.fileExists(atPath: journal.path) && !manager.fileExists(atPath: index.path),
                   "missing index preserves recovery evidence without creating an empty index")
        try savedIndex.write(to: index)
        try expect(try await FileStorage(folder: folder).scan() == [original], "uncommitted deletion is restored after termination")
        try expect(try Data(contentsOf: target) == originalBytes, "restored deletion bytes")

        // Process exits after replacing the bytes, before updating the index.
        let replacement = StoredFile(id: original.id, file: picture, server: original.server, filename: original.filename,
                                     installedAt: Date(), installationID: UUID())
        let interruptedInstall = FileTransaction(operation: .install, record: replacement, hadOriginal: true, token: UUID())
        try JSONEncoder().encode(interruptedInstall).write(to: journal)
        try manager.moveItem(at: target, to: folder.appendingPathComponent(interruptedInstall.backupName))
        try replacementBytes.write(to: target)
        try expect(try await FileStorage(folder: folder).scan() == [original], "uncommitted replacement rolls back after termination")
        try expect(try Data(contentsOf: target) == originalBytes, "original bytes survive interrupted replacement")

        // Process exits after committing the replacement, before backup cleanup.
        let committedInstall = FileTransaction(operation: .install, record: replacement, hadOriginal: true, token: UUID())
        let installBackup = folder.appendingPathComponent(committedInstall.backupName)
        try JSONEncoder().encode(committedInstall).write(to: journal)
        try manager.moveItem(at: target, to: installBackup)
        try replacementBytes.write(to: target)
        try JSONEncoder().encode([replacement]).write(to: index)
        try expect(try await FileStorage(folder: folder).scan() == [replacement], "committed replacement survives termination")
        try expect(!manager.fileExists(atPath: installBackup.path), "committed replacement backup is cleaned")

        let committedDelete = FileTransaction(operation: .remove, record: replacement, hadOriginal: true, token: UUID())
        let deleteBackup = folder.appendingPathComponent(committedDelete.backupName)
        try JSONEncoder().encode(committedDelete).write(to: journal)
        try manager.moveItem(at: target, to: deleteBackup)
        try JSONEncoder().encode([StoredFile]()).write(to: index)
        try expect(try await FileStorage(folder: folder).scan().isEmpty, "committed deletion survives termination")
        try expect(!manager.fileExists(atPath: deleteBackup.path) && !manager.fileExists(atPath: journal.path),
                   "committed deletion leaves no hidden copy or transaction")
    }
}
