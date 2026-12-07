import Foundation

extension ServerAddress {
    static func deleteEndpoint(for video: Video, on server: URL) throws -> URL {
        // Reuse the API-provided encoded filename instead of encoding `name`
        // again. This keeps Chinese, spaces, +, %, and # consistent with the
        // existing Go server's url.PathEscape output.
        let prefix = "/api/download/"
        guard video.downloadUrl.hasPrefix(prefix) else {
            throw ClientError("服务器返回的视频下载地址格式异常，无法安全生成删除地址。")
        }
        let encodedName = String(video.downloadUrl.dropFirst(prefix.count))
        guard !encodedName.isEmpty,
              !encodedName.contains("/"),
              !encodedName.contains("?"),
              !encodedName.contains("#"),
              encodedName.removingPercentEncoding == video.name,
              !video.name.hasPrefix("."), !video.name.contains("/"), !video.name.contains("\\") else {
            throw ClientError("服务器返回的视频文件名格式异常，已取消删除。")
        }
        return try endpoint("/api/videos/" + encodedName, on: server)
    }
}

extension VideoStore {
    @MainActor
    func deleteServerVideo(_ video: Video, expectedServer: String? = nil, expectedGeneration: UUID? = nil,
                           downloadedRecord: DownloadRecord? = nil, refreshAfterDeletion: Bool = true,
                           sendRequest: @MainActor (URLRequest) async throws -> (Data, URLResponse) = {
                               try await URLSession.shared.data(for: $0)
                           }) async throws {
        guard expectedServer == nil || expectedServer == server else {
            throw ClientError("服务器已切换，请重新确认删除。")
        }
        guard expectedGeneration == nil || expectedGeneration == serverConnectionID else {
            throw ClientError("服务器连接已变化，请重新确认删除。")
        }
        guard !server.isEmpty else { throw ClientError("请先配置视频服务器。") }
        if let record = record(for: video), record.state == .downloading {
            throw ClientError("这个视频正在下载。请先在“下载任务”中取消下载，再删除服务器源文件。")
        }

        let selectedServer = server
        let selectedGeneration = serverConnectionID
        let base = try ServerAddress.normalize(selectedServer)
        let request = try VideoVersionPolicy.deleteRequest(for: video, server: base)
        let preflight = try VideoVersionPolicy.deletionPreflightRequest(for: video, server: base)
        let lease = try downloadedRecord.map { try protectRemoteDeletionCopy($0) }
        defer {
            if let snapshot = downloadedRecord, let lease {
                releaseRemoteDeletionCopy(snapshot.id, lease: lease)
            }
        }
        let (_, preflightResponse) = try await sendRequest(preflight)
        try VideoVersionPolicy.validateDeletionPreflight(preflightResponse, request: preflight, video: video)
        try Task.checkCancellation()
        guard server == selectedServer, serverConnectionID == selectedGeneration else {
            throw ClientError("服务器已切换，已停止删除。")
        }
        if record(for: video)?.state == .downloading {
            throw ClientError("视频已开始下载，已停止删除服务器源文件。")
        }
        if let snapshot = downloadedRecord {
            guard let current = record(for: video), current.taskToken == snapshot.taskToken,
                  current.video == snapshot.video, current.server == snapshot.server,
                  current.publicFileName == snapshot.publicFileName,
                  current.remoteDeletionProof == snapshot.remoteDeletionProof else {
                throw ClientError("下载记录已变化，已保留服务器视频。")
            }
            try verifyRemoteDeletionCopy(current)
        }

        let (data, response) = try await sendRequest(request)
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw ClientError("删除失败：服务器响应无效。")
        }
        guard (200..<300).contains(http.statusCode) else {
            let serverMessage = (try? JSONSerialization.jsonObject(with: data))
                .flatMap { $0 as? [String: Any] }?["error"] as? String
            if http.statusCode == 404 {
                throw ClientError("服务器视频已经不存在，请刷新列表。")
            }
            if http.statusCode == 412 || http.statusCode == 428 {
                throw ClientError("服务器视频已更换或缺少版本凭据，已保留远程文件。请刷新列表并重新下载当前版本。")
            }
            throw ClientError(serverMessage.map { "删除失败：\($0)" } ?? "删除失败：HTTP \(http.statusCode)。")
        }
        let receipt = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "X-Nice-Video-Version") == "1",
              receipt?["deleted"] as? String == video.name,
              let version = video.version, receipt?["version"] as? String == version else {
            throw ClientError("服务器未返回有效的版本删除回执，请刷新列表核实结果。")
        }

        // The local DownloadRecord/file is deliberately untouched. Refresh only
        // the remote catalog, and only if the user has not switched servers.
        if refreshAfterDeletion && server == selectedServer {
            refresh()
        }
    }

    @MainActor
    func deleteDownloadedServerVideos(_ plan: DownloadedServerDeletionPlan) async -> DownloadedServerDeletionResult {
        guard !restoring else {
            var result = DownloadedServerDeletionResult()
            result.skipped = plan.records.count
            result.details = ["正在恢复下载任务，未删除服务器视频，请稍后重试。"]
            return result
        }
        let result = await DownloadedServerDeletion.run(
            plan,
            currentServer: { self.server },
            currentGeneration: { plan.generation == nil ? nil : self.serverConnectionID },
            currentRecord: { self.record(for: $0.video) },
            verifyLocalFile: { try self.verifyRemoteDeletionCopy($0) },
            deleteRemote: {
                try await self.deleteServerVideo($0.video, expectedServer: plan.server, expectedGeneration: plan.generation,
                                                downloadedRecord: $0, refreshAfterDeletion: false)
            }
        )
        // One refresh for the whole batch, not one request per deleted video.
        if !plan.records.isEmpty && server == plan.server { refresh() }
        return result
    }
}
