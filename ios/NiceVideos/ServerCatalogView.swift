import SwiftUI

struct UpdatedRootView: View {
    @EnvironmentObject private var store: VideoStore
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        TabView {
            NavigationStack { OfflineView() }
                .tabItem { Label("本地", systemImage: "internaldrive") }
            NavigationStack { ServerCatalogView() }
                .tabItem { Label("服务器", systemImage: "server.rack") }
            NavigationStack { TransfersView() }
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }
            NavigationStack { SettingsView() }
                .tabItem { Label("设置", systemImage: "gearshape") }
        }
        .fullScreenCover(item: $store.playback) { request in
            PlaybackScreen(request: request).environmentObject(store)
        }
        .alert("提示", isPresented: Binding(
            get: { store.playback == nil && store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) { Button("确定", role: .cancel) { store.errorMessage = nil } }
        message: { Text(store.errorMessage ?? "") }
        .task(id: scenePhase) {
            if scenePhase == .active { await store.refreshDownloadedFiles() }
        }
    }
}

struct ServerCatalogView: View {
    @EnvironmentObject private var store: VideoStore
    @State private var search = ""
    @State private var filter: VideoListFilter = .all
    @State private var confirmAll = false
    @State private var pendingServerDeletion: Video?
    @State private var pendingServerDeletionServer = ""
    @State private var pendingServerDeletionGeneration: UUID?
    @State private var deletingServerNames = Set<String>()
    @State private var deletingDownloaded = false
    @State private var downloadedDeletionResult: DownloadedServerDeletionResult?

    private var filtered: [Video] {
        store.videos.filter {
            filter.matches(store.record(for: $0)) &&
                (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search))
        }
    }

    private var playlistIDs: [String] {
        filtered.compactMap { video in
            guard let record = store.record(for: video), record.state == .complete else { return nil }
            return record.id
        }
    }

    private var downloadedPlan: DownloadedServerDeletionPlan {
        DownloadedServerDeletionPlan(server: store.server, generation: store.serverConnectionID, videos: store.videos, records: store.completed)
    }

    private var deletingFromServer: Bool { deletingDownloaded || !deletingServerNames.isEmpty }

    private var emptyMessage: String {
        if store.videos.isEmpty { return "当前服务器暂无视频，请刷新列表。" }
        if !search.isEmpty { return "没有匹配文件名的视频，请调整搜索内容或筛选条件。" }
        switch filter {
        case .all: return "当前服务器暂无视频，请刷新列表。"
        case .favorites: return "当前服务器没有本机已收藏的视频。下载并播放后可点击“收藏”。"
        case .unwatched: return "当前服务器的视频都已在本机观看，可切换到“全部”查看。"
        }
    }

    var body: some View {
        List {
            Section {
                NavigationLink {
                    FileLibraryTab(videoStore: store, initiallyShowingServer: true)
                } label: {
                    Label("图片与文件下载", systemImage: "photo.on.rectangle")
                }
                .accessibilityIdentifier("serverImageLibrary")
            }
            VideoListFilterPicker(selection: $filter)
            downloadedDeletionSection
            Section {
                Text("服务器用于获取列表、下载和远程删除。删除服务器视频不会删除手机中已经下载好的本地副本。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("本地播放会按当前筛选和搜索结果顺序连播，跳过尚未下载完成的视频。收藏和未看状态以本机记录为准。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if store.server.isEmpty {
                    Text("请先在「设置」填写 Mac 的局域网地址。")
                } else {
                    Button("读取 / 刷新服务器列表") { store.refresh() }
                        .disabled(store.loading || deletingFromServer)
                }
                if let notice = store.catalogNotice {
                    Text(notice).font(.footnote).foregroundStyle(.secondary)
                }
                if store.loading {
                    ProgressView("读取列表中；本地播放不受影响")
                }
            }

            ForEach(filtered) { video in
                let record = store.record(for: video)
                VStack(alignment: .leading, spacing: 10) {
                    Label(video.name, systemImage: "film")
                        .font(.headline)
                        .lineLimit(2)
                    Text("\(video.sizeLabel) · \(video.fileExtension.uppercased())")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    if record?.state == .missing {
                        Label("本地文件已删除", systemImage: "film").font(.caption).foregroundStyle(.secondary)
                    }
                    if let record = record, store.isPendingDeletion(record.id) {
                        Label("手机副本待删除", systemImage: "trash")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    if !video.supportsOffline {
                        Text("暂不下载此格式；播放清单不是独立视频。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if let record = record, record.state == .downloading {
                        ProgressView(value: store.progress[record.id] ?? 0)
                        Text("下载中 \(Int((store.progress[record.id] ?? 0) * 100))% · 请先取消下载再删除服务器源文件")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 16) {
                        primaryAction(video: video, record: record)
                        Spacer(minLength: 12)
                        if deletingServerNames.contains(video.name) {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("正在删除服务器视频")
                        } else {
                            Button(role: .destructive) {
                                pendingServerDeletionServer = store.server
                                pendingServerDeletionGeneration = store.serverConnectionID
                                pendingServerDeletion = video
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                            .disabled(record?.state == .downloading || deletingDownloaded || store.restoring || store.loading)
                            .accessibilityIdentifier("deleteServerVideo.\(video.name)")
                        }
                    }
                }
                .padding(.vertical, 6)
                .buttonStyle(.borderless)
            }
            if !store.server.isEmpty && !store.loading && filtered.isEmpty {
                Text(emptyMessage)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("服务器视频")
        .searchable(text: $search, prompt: "搜索文件名")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("全部下载") { confirmAll = true }
                    .disabled(store.restoring || deletingFromServer || !store.videos.contains(where: { $0.supportsOffline }))
            }
        }
        .confirmationDialog("下载全部支持的完整视频文件？",
                            isPresented: $confirmAll,
                            titleVisibility: .visible) {
            Button("加入下载队列") { store.downloadAll() }
        } message: {
            Text("跳过本机已有或正在下载的视频。不下载 ZIP 或播放清单，请确认空间和流量。")
        }
        .confirmationDialog(pendingServerDeletion.map { "删除服务器视频“\($0.name)”？" } ?? "删除服务器视频？",
                            isPresented: Binding(
                                get: { pendingServerDeletion != nil },
                                set: { if !$0 { pendingServerDeletion = nil } }
                            ),
                            titleVisibility: .visible,
                            presenting: pendingServerDeletion) { video in
            Button("从服务器删除", role: .destructive) {
                deleteFromServer(video)
            }
            Button("取消", role: .cancel) { pendingServerDeletion = nil }
        } message: { video in
            Text("服务器中的“\(video.name)”会被删除。手机中已下载完成的本地副本会保留。")
        }
        .onChange(of: store.server) { _, _ in
            pendingServerDeletion = nil
            downloadedDeletionResult = nil
            confirmAll = false
        }
    }

    private var downloadedDeletionSection: some View {
        let plan = downloadedPlan
        return Section {
            Text("清理已完整下载且版本一致的服务器视频，保留手机本地副本。缺少版本凭据、同名视频已更新或本地文件已变化时会保留服务器文件。")
                .font(.footnote).foregroundStyle(.secondary)
            if plan.unverifiedCount > 0 {
                Text("\(plan.unverifiedCount) 个副本无法确认与当前远程版本一致。更新视频服务、刷新列表并重新下载后才可清理远程源文件。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                deleteDownloadedFromServer(plan)
            } label: {
                Label("一键删除已经下载的视频（\(plan.records.count)）", systemImage: "trash")
            }
            .disabled(plan.records.isEmpty || store.restoring || store.loading || deletingFromServer)
            .accessibilityIdentifier("deleteDownloadedServerVideosButton")
            if deletingDownloaded {
                ProgressView("正在核验并清理服务器视频，大文件可能需要较长时间")
            }
            if let result = downloadedDeletionResult {
                Text(result.summary).font(.footnote)
                    .accessibilityIdentifier("downloadedServerDeletionResult")
                if !result.details.isEmpty || !result.failures.isEmpty {
                    DisclosureGroup("查看处理结果") {
                        ForEach(Array((result.details + result.failures).enumerated()), id: \.offset) { _, detail in
                            Text(detail).font(.caption).textSelection(.enabled)
                        }
                    }
                }
            }
        } header: {
            Text("已经下载 · \(plan.records.count)")
        }
    }

    @ViewBuilder
    private func primaryAction(video: Video, record: DownloadRecord?) -> some View {
        if !video.supportsOffline {
            Button { } label: { Label("不支持下载", systemImage: "nosign") }
                .disabled(true)
        } else if let record = record, record.state == .complete {
            Button { store.playLocal(record, playlistIDs: playlistIDs) } label: {
                Label("本地播放", systemImage: "play.fill")
            }
        } else if let record = record, record.state == .downloading {
            Button { } label: { Label("下载中", systemImage: "arrow.down.circle") }
                .disabled(true)
        } else {
            Button { store.download(video) } label: {
                Label(record?.state == .failed || record?.state == .missing ? "重新下载" : "下载到手机",
                      systemImage: "arrow.down.to.line")
            }
            .disabled(store.restoring || deletingFromServer)
        }
    }

    private func deleteFromServer(_ video: Video) {
        let selectedServer = pendingServerDeletionServer
        let selectedGeneration = pendingServerDeletionGeneration
        pendingServerDeletion = nil
        guard store.server == selectedServer, store.serverConnectionID == selectedGeneration, !deletingDownloaded else {
            store.errorMessage = "服务器已切换或正在批量清理，请重新确认删除。"
            return
        }
        deletingServerNames.insert(video.name)
        Task { @MainActor in
            defer { deletingServerNames.remove(video.name) }
            guard store.server == selectedServer else {
                store.errorMessage = "服务器已切换，请重新确认删除。"
                return
            }
            do {
                try await store.deleteServerVideo(video, expectedServer: selectedServer, expectedGeneration: selectedGeneration)
            } catch {
                store.errorMessage = error.localizedDescription
            }
        }
    }

    private func deleteDownloadedFromServer(_ snapshot: DownloadedServerDeletionPlan) {
        guard !deletingFromServer else { return }
        deletingDownloaded = true
        downloadedDeletionResult = nil
        Task { @MainActor in
            defer { deletingDownloaded = false }
            let result = await store.deleteDownloadedServerVideos(snapshot)
            if store.server == snapshot.server { downloadedDeletionResult = result }
        }
    }
}
