import Foundation

@main
struct VideoFilesChecks {
    private static func expect(_ value: Bool, _ message: String) throws {
        guard value else { throw Failure(message: message) }
    }

    static func main() async throws {
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }
        let downloads = scratch.appendingPathComponent("Downloads", isDirectory: true)
        let files = VideoFiles(folder: downloads)
        let base = URL(string: "http://192.168.168.2:8106/")!
        let clip = Video(name: "猫 #1.mp4", size: 24, contentType: "video/mp4", downloadUrl: "/api/download/%E7%8C%AB%20%231.mp4")
        let stream = Video(name: "stream.mp4", size: 5, contentType: "application/vnd.apple.mpegurl", downloadUrl: "/api/download/stream.mp4")
        let json = try JSONEncoder().encode(["videos": [clip, stream]])
        let entries = try await files.catalog(data: json, base: base)
        try expect(entries.count == 2, "catalog order/count")
        let entry = entries[0]
        try expect(entry.filename == "18abe98ea7c1e4e4_猫 #1.mp4", "legacy filename for Unicode and special characters")
        try expect(entry.supported && !entries[1].supported, "supported video and playlist")
        let otherBase = URL(string: "http://other.test/")!
        let otherEntries = try await files.catalog(data: json, base: otherBase)
        try expect(otherEntries[0].filename != entry.filename, "separate servers use separate local copies")
        try expect(try await files.scan().isEmpty, "new directory")
        try expect(try await files.existing(entry) == nil, "missing download")
        let binary = Data(repeating: 0x80, count: 24)
        let temporary = scratch.appendingPathComponent("temp-video")
        try binary.write(to: temporary)
        let ok = HTTPURLResponse(url: URL(string: clip.downloadUrl, relativeTo: base)!.absoluteURL, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "video/mp4"])!
        let item = try await files.install(temporary, response: ok, entry: entry)
        try expect(try Data(contentsOf: item.url) == binary, "download installation")
        try expect(try await files.existing(entry) == item, "installed size lookup")
        try expect(try await files.verified(entry), "complete binary file")
        try expect(item.displayName == clip.name, "local display name hides server hash")
        try expect(try await files.playbackURL(item) == item.url, "open complete local file without network")
        let scanned = try await files.scan()
        try expect(scanned == [item], "scan discovers installed file: expected \(item), found \(scanned)")

        let unsupportedData = Data("#EXTM3U".utf8) + Data(repeating: 32, count: 17)
        try unsupportedData.write(to: item.url)
        try expect(try await files.verified(entry) == false, "reject same-sized playlist as local backup")
        try Data([1, 2, 3]).write(to: item.url)
        try expect(try await files.existing(entry) == nil, "wrong-sized copy")
        try expect(try await files.verified(entry) == false, "reject truncated backup")

        // A failed replacement must not destroy the old copy or leave a temporary file.
        try binary.write(to: item.url)
        try Data([0]).write(to: temporary)
        let badInstall = try? await files.install(temporary, response: ok, entry: entry)
        try expect(badInstall == nil, "reject truncated download")
        try expect(try Data(contentsOf: item.url) == binary, "existing copy survives bad replacement")
        try expect(!fm.fileExists(atPath: temporary.path), "temporary file cleanup")

        let replacement = Data(repeating: 0x01, count: 24)
        try replacement.write(to: temporary)
        let occupiedInstall = try? await files.install(temporary, response: ok, entry: entry)
        try expect(occupiedInstall == nil && (try? Data(contentsOf: item.url)) == binary,
                   "an occupied download path is never overwritten even by a valid same-size download")
        let existingBeforeRetry = try await files.scan()[0]
        try expect(await files.remove([existingBeforeRetry]) == [existingBeforeRetry], "only an explicit local removal frees an occupied path")
        try replacement.write(to: temporary)
        let changed = try await files.install(temporary, response: ok, entry: entry)
        try expect(changed.url == item.url && changed.size == item.size && changed.identity != item.identity
                   && (try? Data(contentsOf: item.url)) == replacement, "valid replacement gets a fresh identity")
        try expect(await files.remove([item]).isEmpty, "stale confirmation cannot delete same-sized replacement")
        let stalePlayback = try? await files.playbackURL(item)
        try expect(stalePlayback == nil, "playback rejects a stale local selection")

        // A directory substituted at a known file URL must never be recursively removed.
        try fm.removeItem(at: item.url)
        try fm.createDirectory(at: item.url, withIntermediateDirectories: false)
        let keep = item.url.appendingPathComponent("keep")
        try binary.write(to: keep)
        try expect(await files.remove([item]).isEmpty && fm.fileExists(atPath: keep.path), "directory replacement protected")
        try fm.removeItem(at: item.url)
        let external = scratch.appendingPathComponent("outside-video")
        try binary.write(to: external)
        try fm.createSymbolicLink(at: item.url, withDestinationURL: external)
        try expect(try await files.verified(entry) == false, "symbolic link cannot authorize remote deletion")
        try expect(await files.remove([item]).isEmpty && fm.fileExists(atPath: external.path), "symbolic link replacement protected")
        try fm.removeItem(at: item.url)
        try binary.write(to: item.url)
        let current = try await files.scan().first!
        try expect(await files.remove([current]) == [current] && !fm.fileExists(atPath: item.url.path), "local removal")
        try expect(await files.remove([current]) == [current], "local removal idempotent")

        try await checkLocalImports(files: files, folder: downloads, scratch: scratch)
        try await checkVideoVersionReceipts(scratch: scratch, base: base)

        print("VideoFilesChecks passed")
    }

    private static func checkVideoVersionReceipts(scratch: URL, base: URL) async throws {
        let fm = FileManager.default
        let folder = scratch.appendingPathComponent("VersionedDownloads")
        let files = VideoFiles(folder: folder)
        let version = String(repeating: "a", count: 64)
        let video = Video(name: "same.mp4", size: 24, contentType: "video/mp4", downloadUrl: "/api/download/same.mp4", version: version)
        let entries = try await files.catalog(data: JSONEncoder().encode(["videos": [video]]), base: base)
        let entry = entries[0]
        let url = try VideoVersionPolicy.downloadURL(entry, base: base)
        let request = try VideoVersionPolicy.downloadRequest(entry, base: base)
        try expect(request.value(forHTTPHeaderField: "If-Match") == "\"" + version + "\"", "versioned request uses exact If-Match")
        let bytes = Data(repeating: 0x80, count: 24)
        let temporary = scratch.appendingPathComponent("versioned-download.tmp")
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "video/mp4", "ETag": "\"" + version + "\"", "X-Nice-Video-Version": "1"])!
        try bytes.write(to: temporary)
        let installed = try await files.install(temporary, response: response, entry: entry)
        guard let snapshot = VideoRemoteDeletionSnapshot(entry: entry, local: installed) else {
            throw Failure(message: "versioned download did not receive provenance")
        }
        let restarted = VideoFiles(folder: folder)
        let restored = try await restarted.scan()
        let restoredIsVerified = try await restarted.verified(snapshot)
        try expect(restored == [installed] && restoredIsVerified,
                   "persisted video receipt survives restart with its original installation identity")

        let changed = Video(name: video.name, size: video.size, contentType: video.contentType,
                            downloadUrl: video.downloadUrl, version: String(repeating: "b", count: 64))
        let next = try await files.catalog(data: JSONEncoder().encode(["videos": [changed]]), base: base)[0]
        try expect(next.filename != entry.filename && !next.matches(installed), "different remote versions receive separate local file paths")
        try expect(try await files.existing(next) == nil && VideoRemoteDeletionSnapshot(entry: next, local: installed) == nil,
                   "a catalog refresh never lends a newer version to old local bytes")
        try Data(repeating: 0x81, count: 24).write(to: temporary)
        let badReplacement = try? await files.install(temporary, response: response, entry: next)
        try expect(badReplacement == nil && (try? Data(contentsOf: installed.url)) == bytes,
                   "response version mismatch preserves the previous local copy")

        let secondBytes = Data(repeating: 0x81, count: 24)
        let secondResponse = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "video/mp4", "ETag": "\"" + changed.version! + "\"", "X-Nice-Video-Version": "1"])!
        try secondBytes.write(to: temporary)
        let second = try await files.install(temporary, response: secondResponse, entry: next)
        try expect(second.url != installed.url && (try? Data(contentsOf: installed.url)) == bytes
                   && (try? Data(contentsOf: second.url)) == secondBytes,
                   "same-name same-size generations coexist with both original byte sequences preserved")
        let localCopies = try await files.scan()
        try expect(localCopies.count == 2 && localCopies.contains(installed) && localCopies.contains(second),
                   "both video generations remain visible in the local library")

        let oldDate = try fm.attributesOfItem(atPath: installed.url.path)[.modificationDate] as! Date
        try Data(repeating: 0x82, count: 24).write(to: installed.url)
        try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: installed.url.path)
        let editedIsVerified = try await files.verified(snapshot)
        let existingEdited = try await files.existing(entry)
        try expect(!editedIsVerified && existingEdited == nil,
                   "in-place same-length edits with restored mtime still lose provenance through ctime")
        let edited = try await files.scan().first(where: { $0.url == installed.url })!
        let editedPlayback = try await files.playbackURL(edited)
        try expect(edited.downloadReceipt == nil && editedPlayback == edited.url,
                   "modified local files stay playable without authorizing remote cleanup")

        try expect(await files.remove([edited]) == [edited], "explicit local deletion permits a same-version retry")
        try bytes.write(to: temporary)
        _ = try await files.install(temporary, response: response, entry: entry)
        let index = folder.appendingPathComponent(".nice-video-downloads.json")
        try Data("not a receipt".utf8).write(to: index)
        let corrupt = VideoFiles(folder: folder)
        let recovered = try await corrupt.scan().first(where: { $0.url == installed.url })!
        try expect(recovered.downloadReceipt == nil && VideoRemoteDeletionSnapshot(entry: entry, local: recovered) == nil,
                   "a corrupt provenance index fails closed without hiding local video")

        try expect(await corrupt.remove([recovered]) == [recovered], "index-failure fixture explicitly removes its old local copy")
        try fm.removeItem(at: index)
        try fm.createDirectory(at: index, withIntermediateDirectories: false)
        try bytes.write(to: temporary)
        let interrupted = try? await corrupt.install(temporary, response: response, entry: entry)
        let failedReceipt = try await corrupt.existing(entry)
        try expect(interrupted == nil && failedReceipt == nil,
                   "an index commit failure cannot publish a cleanup receipt for newly installed bytes")
    }

    private static func checkLocalImports(files: VideoFiles, folder: URL, scratch: URL) async throws {
        let fm = FileManager.default
        let source = scratch.appendingPathComponent("本地 #视频.MOV")
        let contents = Data(repeating: 0x81, count: 33)
        try contents.write(to: source)
        let first = try await files.importVideo(source)
        let second = try await files.importVideo(source)
        try expect(first.name == source.lastPathComponent && first.url != source, "import preserves original name inside Downloads")
        try expect(second.name == "本地 #视频 (2).MOV" && second.url != first.url, "same-name import never overwrites an existing video")
        try expect(try Data(contentsOf: source) == contents && (try? Data(contentsOf: first.url)) == contents,
                   "import copies the complete video and preserves its source")
        try expect(try await files.playbackURL(first) == first.url, "imported copy is available for offline playback")
        let restarted = VideoFiles(folder: folder)
        try expect(try await restarted.scan() == [second, first].sorted { $0.name < $1.name }, "imports survive storage restart")
        let nonVideo = folder.appendingPathComponent("notes.txt")
        let hidden = folder.appendingPathComponent(".unfinished.mp4")
        let link = folder.appendingPathComponent("linked.mp4")
        try contents.write(to: nonVideo)
        try contents.write(to: hidden)
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        try expect(try await files.scan().count == 2, "local video list excludes non-videos, hidden copies and symlinks")
        let outside = LocalVideo(url: source, size: first.size, identity: first.identity)
        try expect(await files.remove([outside]).isEmpty && fm.fileExists(atPath: source.path), "local deletion cannot escape Downloads")
        try expect(await files.remove([first]) == [first], "single imported video deletion")
        try expect(fm.fileExists(atPath: second.url.path) && fm.fileExists(atPath: source.path)
                   && fm.fileExists(atPath: nonVideo.path), "single deletion keeps other files and imported source")

        let empty = scratch.appendingPathComponent("empty.mp4")
        try Data().write(to: empty)
        let emptyImport = try? await files.importVideo(empty)
        let textImport = try? await files.importVideo(nonVideo)
        try expect(emptyImport == nil && textImport == nil, "reject empty and non-video imports")
        let leftovers = try fm.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".nicevideos-import-") }
        try expect(leftovers.isEmpty, "failed/successful imports leave no partial copies")
        let interrupted = folder.appendingPathComponent(".nicevideos-import-" + UUID().uuidString + ".tmp")
        let unrelatedHidden = folder.appendingPathComponent(".nicevideos-import-user-notes.tmp")
        try contents.write(to: interrupted)
        try contents.write(to: unrelatedHidden)
        _ = try await VideoFiles(folder: folder).scan()
        try expect(!fm.fileExists(atPath: interrupted.path) && fm.fileExists(atPath: unrelatedHidden.path),
                   "restart removes only known interrupted import copies")
    }
}
