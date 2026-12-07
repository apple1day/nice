import Foundation

/// Metadata-only snapshot. Opening the server list never scans local video files.
struct DownloadedServerDeletionPlan {
    let server: String
    let generation: UUID?
    let records: [DownloadRecord]
    let unverifiedCount: Int

    init(server: String, generation: UUID? = nil, videos: [Video], records: [DownloadRecord]) {
        self.server = server
        self.generation = generation
        guard let base = try? ServerAddress.normalize(server) else {
            self.records = []
            unverifiedCount = 0
            return
        }
        let visible = Dictionary(grouping: videos, by: { $0.storageID(server: base) })
        let names = Set(videos.map(\.name))
        var seen = Set<String>()
        let candidates = records.filter {
            $0.state == .complete && $0.server == base.absoluteString && names.contains($0.video.name) &&
            seen.insert($0.id).inserted
        }
        self.records = candidates.filter {
            $0.hasRemoteDeletionProof && $0.id == $0.video.storageID(server: base) &&
                visible[$0.id]?.count == 1 && visible[$0.id]?.first == $0.video
        }
        unverifiedCount = candidates.count - self.records.count
    }
}

struct DownloadedServerDeletionResult {
    var deleted = 0
    var skipped = 0
    var failures: [String] = []
    var details: [String] = []

    var summary: String {
        "已删除服务器视频 \(deleted) 个，跳过 \(skipped) 个，失败 \(failures.count) 个。手机本地副本保留。"
    }
}

enum DownloadedServerDeletion {
    /// Revalidate each download attempt and local file immediately before DELETE.
    /// Dependencies are explicit so safety rules can be tested without real servers.
    @MainActor
    static func run(
        _ plan: DownloadedServerDeletionPlan,
        currentServer: () -> String,
        currentGeneration: () -> UUID? = { nil },
        currentRecord: (DownloadRecord) -> DownloadRecord?,
        verifyLocalFile: (DownloadRecord) throws -> Void,
        deleteRemote: @MainActor (DownloadRecord) async throws -> Void
    ) async -> DownloadedServerDeletionResult {
        var result = DownloadedServerDeletionResult()
        result.skipped = plan.unverifiedCount
        if plan.unverifiedCount > 0 {
            result.details.append("\(plan.unverifiedCount) 个本地副本缺少版本凭据或与服务器当前版本不同，已保留服务器文件。")
        }
        for (index, snapshot) in plan.records.enumerated() {
            guard !Task.isCancelled, currentServer() == plan.server, currentGeneration() == plan.generation else {
                result.skipped += plan.records.count - index
                result.details.append("服务器已切换或操作已取消，剩余项目未删除。")
                break
            }
            guard let record = currentRecord(snapshot),
                  record.id == snapshot.id, record.taskToken == snapshot.taskToken,
                  record.state == .complete, record.server == snapshot.server,
                  record.video == snapshot.video, record.publicFileName == snapshot.publicFileName,
                  record.remoteDeletionProof == snapshot.remoteDeletionProof, record.hasRemoteDeletionProof else {
                result.skipped += 1
                result.details.append("\(snapshot.video.name)：本地副本已移除或下载状态已变化，保留服务器文件。")
                continue
            }
            do {
                try verifyLocalFile(record)
            } catch {
                result.skipped += 1
                result.details.append("\(snapshot.video.name)：本地文件无法验证，保留服务器文件。\(error.localizedDescription)")
                continue
            }
            do {
                try await deleteRemote(record)
                result.deleted += 1
            } catch {
                result.failures.append("\(snapshot.video.name)：\(error.localizedDescription)")
            }
        }
        return result
    }
}
