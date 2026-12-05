import Foundation

/// A confirmation owns exactly these downloaded versions and download attempts.
/// Building the preview does not read or hash files on the UI thread.
struct FileRemoteDeletionPlan {
    let server: String
    let generation: UUID
    let records: [LibraryFileRecord]

    init(server: String, generation: UUID, files: [LibraryFile], records: [LibraryFileRecord]) {
        self.server = server
        self.generation = generation
        guard let base = try? ServerAddress.normalize(server), base.absoluteString == server else {
            self.records = []
            return
        }
        let eligible = Set(files.filter { $0.isImage && $0.version != nil }.map { $0.storageID(server: base) })
        var seen = Set<String>()
        self.records = records.filter {
            $0.state == .complete && $0.file.isImage && $0.file.version != nil &&
            $0.server == server && eligible.contains($0.id) &&
            $0.id == $0.file.storageID(server: base) && seen.insert($0.id).inserted
        }
    }
}

struct FileRemoteDeletionResult {
    var deleted = 0
    var skipped = 0
    var failures: [String] = []
    var details: [String] = []

    var summary: String {
        "已删除远程图片 \(deleted) 张，跳过 \(skipped) 张，失败 \(failures.count) 张。本地图片保留。"
    }
}

enum FileRemoteDeletion {
    @MainActor static func run(
        _ plan: FileRemoteDeletionPlan,
        currentServer: () -> String,
        currentGeneration: () -> UUID,
        currentRecord: (LibraryFileRecord) -> LibraryFileRecord?,
        shouldContinue: () -> Bool = { true },
        verifyLocalFile: @MainActor (LibraryFileRecord) async throws -> Void,
        deleteRemote: @MainActor (LibraryFileRecord) async throws -> Void
    ) async -> FileRemoteDeletionResult {
        var result = FileRemoteDeletionResult()
        func stillSelected() -> Bool {
            !Task.isCancelled && shouldContinue() && currentServer() == plan.server && currentGeneration() == plan.generation
        }
        func current(_ snapshot: LibraryFileRecord) -> LibraryFileRecord? {
            guard let record = currentRecord(snapshot), record.id == snapshot.id,
                  record.taskToken == snapshot.taskToken, record.file == snapshot.file,
                  record.server == snapshot.server, record.state == .complete else { return nil }
            return record
        }
        for (index, snapshot) in plan.records.enumerated() {
            guard stillSelected() else {
                result.skipped += plan.records.count - index
                result.details.append("服务器已切换或操作已停止，剩余图片未删除。")
                break
            }
            guard let record = current(snapshot) else {
                result.skipped += 1
                result.details.append("\(snapshot.file.name)：下载记录已变化，已保留远程图片。")
                continue
            }
            do { try await verifyLocalFile(record) }
            catch {
                result.skipped += 1
                result.details.append("\(snapshot.file.name)：\(error.localizedDescription)")
                continue
            }
            // Hashing is asynchronous: a server switch or fresh download may have
            // happened while verifying bytes. Check the confirmation again.
            guard stillSelected() else {
                result.skipped += plan.records.count - index
                result.details.append("服务器已切换或操作已停止，剩余图片未删除。")
                break
            }
            guard current(snapshot) != nil else {
                result.skipped += 1
                result.details.append("\(snapshot.file.name)：核验期间下载记录已变化，已保留远程图片。")
                continue
            }
            do {
                try await deleteRemote(record)
                result.deleted += 1
            } catch { result.failures.append("\(snapshot.file.name)：\(error.localizedDescription)") }
        }
        return result
    }
}
