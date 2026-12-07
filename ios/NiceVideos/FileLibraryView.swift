import SwiftUI
import Combine
import UIKit

private enum LibraryFileFilter: String, CaseIterable, Identifiable {
    case all = "全部", images = "图片", other = "其他文件"
    var id: String { rawValue }
    func matches(_ file: LibraryFile) -> Bool {
        self == .all || (self == .images ? file.isImage : !file.isImage)
    }
}

private struct FileImagePreviewSession: Identifiable {
    let id = UUID()
    let records: [LibraryFileRecord]
    let initialToken: String
}

struct FileLibraryTab: View {
    @ObservedObject var videoStore: VideoStore
    var initiallyShowingServer = false
    @StateObject private var files = FileLibraryStore.shared

    var body: some View {
        FileLibraryView(store: files, showingServer: initiallyShowingServer)
            .onReceive(videoStore.$server.removeDuplicates()) { files.selectServer($0) }
    }
}

struct FileLibraryView: View {
    @ObservedObject var store: FileLibraryStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingServer = false
    @State private var search = ""
    @State private var filter = LibraryFileFilter.all
    @State private var pendingDeletion: LibraryFileRecord?
    @State private var pendingRemoteDeletion: FileRemoteDeletionPlan?
    @State private var preview: FileImagePreviewSession?
    @State private var photoSelection = BatchSelection()
    @State private var pendingImageDeletion: [LibraryFileRecord] = []

    init(store: FileLibraryStore, showingServer: Bool = false) {
        self.store = store
        _showingServer = State(initialValue: showingServer)
    }

    private var localFiles: [LibraryFileRecord] {
        store.records.filter { filter.matches($0.file) && (search.isEmpty || $0.file.name.localizedCaseInsensitiveContains(search)) }
    }
    private var serverFiles: [LibraryFile] {
        store.catalog.filter { filter.matches($0) && (search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)) }
    }
    private var localImages: [LibraryFileRecord] { localFiles.filter { $0.file.isImage && $0.state == .complete } }
    private var visiblePhotoTokens: [String] { showingServer ? [] : localImages.map(\.taskToken) }
    private var localRows: [LibraryFileRecord] { localFiles.filter { !$0.file.isImage || $0.state != .complete } }
    private var photoActionsDisabled: Bool {
        store.deletingRemote || store.deletingLocalImages || store.imageBatchRunning || store.hasActiveTransfers
    }

    var body: some View {
        lifecycleContent
            .alert("文件操作失败", isPresented: Binding(
                get: { preview == nil && store.errorMessage != nil },
                set: { if !$0 { store.errorMessage = nil } }
            )) { Button("确定", role: .cancel) { store.errorMessage = nil } }
            message: { Text(store.errorMessage ?? "") }
    }

    private var lifecycleContent: some View {
        remoteDeletionContent
            .onChange(of: store.server) { _, _ in pendingRemoteDeletion = nil }
            .onChange(of: visiblePhotoTokens) { _, tokens in photoSelection.retainVisible(tokens) }
            .onChange(of: showingServer) { _, _ in
                photoSelection.cancel()
                pendingImageDeletion = []
            }
            .fullScreenCover(item: $preview) { session in FileImagePreview(session: session, store: store) }
            .task(id: scenePhase) { if scenePhase == .active { store.reconcileFiles() } }
    }

    @ViewBuilder private var libraryContent: some View {
        Group {
            if showingServer {
                List {
                    Section { libraryControls } footer: {
                        Text("图片下载后可离线查看。远程清理会保留本地副本。下载期间请保持 App 在前台。")
                    }
                    Section { statusContent }
                    imageBatchSection
                    remoteSection
                }
            } else { localGalleryContent }
        }
    }

    private var navigationContent: some View {
        libraryContent
            .navigationTitle("图片与文件")
            .searchable(text: $search, prompt: "搜索文件名")
            .toolbar { libraryToolbar }
            .safeAreaInset(edge: .bottom) { if photoSelection.isSelecting { photoSelectionBar } }
    }

    @ToolbarContentBuilder private var libraryToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            if showingServer {
                Button { store.refresh() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(store.server.isEmpty || store.loading || store.deletingRemote || store.deletingLocalImages)
                    .accessibilityIdentifier("refreshFileLibrary")
            } else if !localImages.isEmpty || photoSelection.isSelecting {
                Button(photoSelection.isSelecting ? "取消" : "选择") {
                    if photoSelection.isSelecting { photoSelection.cancel() }
                    else { photoSelection.begin() }
                }
                .disabled(store.deletingLocalImages)
                .accessibilityIdentifier("filePhotoSelection")
            }
        }
    }

    private var localDeletionContent: some View {
        navigationContent
        .confirmationDialog("删除本地文件？", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingDeletion) { record in
            Button("删除本地文件", role: .destructive) { _ = store.delete(record); pendingDeletion = nil }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: { record in
            Text("\(record.file.name)\n将清理本机文件和下载记录，服务器原文件保留。")
        }
    }

    private var imageDeletionContent: some View {
        localDeletionContent
        .confirmationDialog("删除所选本地图片？", isPresented: Binding(
            get: { !pendingImageDeletion.isEmpty }, set: { if !$0 { pendingImageDeletion = [] } }
        ), titleVisibility: .visible, presenting: pendingImageDeletion.isEmpty ? nil : pendingImageDeletion) { snapshots in
            Button("删除本地图片（\(snapshots.count) 张）", role: .destructive) {
                pendingImageDeletion = []
                Task {
                    _ = await store.deleteImages(snapshots)
                    photoSelection.retainVisible(visiblePhotoTokens)
                    if photoSelection.tokens.isEmpty { photoSelection.cancel() }
                }
            }
            Button("取消", role: .cancel) { pendingImageDeletion = [] }
        } message: { snapshots in
            Text("将删除所选的 \(snapshots.count) 张手机本地图片及下载记录，服务器原图保留。此操作无法撤销。")
        }
    }

    private var remoteDeletionContent: some View {
        imageDeletionContent
        .confirmationDialog("删除远程已下载图片？", isPresented: Binding(
            get: { pendingRemoteDeletion != nil }, set: { if !$0 { pendingRemoteDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingRemoteDeletion) { plan in
            Button("删除远程图片（\(plan.records.count) 张）", role: .destructive) {
                pendingRemoteDeletion = nil
                Task { await store.deleteDownloadedRemoteImages(plan) }
            }
            Button("取消", role: .cancel) { pendingRemoteDeletion = nil }
        } message: { plan in
            Text("服务器：\(plan.server)\n将核验并删除已确认的 \(plan.records.count) 张远程原图，手机本地图片保留。未下载完成、本地缺失或内容已变化的图片会跳过。")
        }
    }

    private var libraryControls: some View {
        VStack(spacing: 12) {
            Picker("文件位置", selection: $showingServer) {
                Text("本地下载").tag(false)
                Text("服务器").tag(true)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("fileLibraryLocation")
            Picker("文件类型", selection: $filter) {
                ForEach(LibraryFileFilter.allCases) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("fileLibraryType")
        }
        .disabled(store.deletingLocalImages)
    }

    @ViewBuilder private var statusContent: some View {
        if let problem = store.storageMessage { Text(problem).foregroundStyle(.red) }
        if let notice = store.notice {
            Text(notice).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("fileLibraryNotice")
        }
        if store.imageBatchRunning {
            ProgressView("正在批量下载图片，剩余排队 \(store.queuedImageCount) 张")
            Button("停止后续图片下载") { store.stopImageQueue() }
                .disabled(store.queuedImageCount == 0)
                .accessibilityIdentifier("stopImageDownloadQueue")
            Text("已开始的下载可在对应图片行取消。切换服务器会停止剩余排队。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if store.deletingRemote {
            ProgressView(store.remoteDeletionMessage ?? "正在删除远程图片…")
            Button("停止后续删除") { store.stopRemoteDeletion() }
                .accessibilityIdentifier("stopRemoteImageDeletion")
        }
        if store.deletingLocalImages {
            ProgressView(store.localImageDeletionMessage ?? "正在删除本地图片…")
                .accessibilityIdentifier("filePhotoDeletionProgress")
        }
    }

    private var photoSelectionBar: some View {
        HStack(spacing: 12) {
            Button(photoSelection.allSelected(in: visiblePhotoTokens) ? "取消全选" : "全选") {
                photoSelection.toggleAll(in: visiblePhotoTokens)
            }
            .accessibilityIdentifier("filePhotoSelectAll")
            Spacer(minLength: 4)
            Text("已选 \(photoSelection.tokens.count) 张")
                .font(.subheadline).monospacedDigit()
                .accessibilityIdentifier("filePhotoSelectionCount")
            Spacer(minLength: 4)
            Button(role: .destructive) {
                pendingImageDeletion = localImages.filter { photoSelection.contains($0.taskToken) }
            } label: { Label("删除", systemImage: "trash") }
            .disabled(photoSelection.tokens.isEmpty || photoActionsDisabled)
            .accessibilityIdentifier("deleteSelectedFileImages")
        }
        .disabled(store.deletingLocalImages)
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(.regularMaterial)
    }

    private func openImage(_ record: LibraryFileRecord) {
        let candidates = showingServer ? serverFiles.compactMap { store.record(for: $0) }
            .filter { $0.file.isImage && $0.state == .complete } : localImages
        let records = candidates.contains(where: { $0.taskToken == record.taskToken }) ? candidates : [record]
        preview = FileImagePreviewSession(records: records, initialToken: record.taskToken)
    }

    private var imageBatchSection: some View {
        let images = serverFiles.filter(\.isImage)
        let plan = store.remoteDeletionPlan(for: serverFiles)
        return Section {
            Button { store.downloadImages(images) } label: {
                Label("一键下载图片（\(images.count)）", systemImage: "arrow.down.circle")
            }
            .disabled(images.isEmpty || store.loading || store.imageBatchRunning || store.deletingRemote || store.deletingLocalImages || store.storageMessage != nil)
            .accessibilityIdentifier("downloadAllFileImages")
            Button(role: .destructive) { pendingRemoteDeletion = plan } label: {
                Label("删除远程已下载图片（\(plan.records.count)）", systemImage: "trash")
            }
            .disabled(plan.records.isEmpty || store.loading || photoActionsDisabled)
            .accessibilityIdentifier("deleteDownloadedRemoteImages")
            if images.contains(where: { $0.version == nil }) {
                Text("此服务器的部分图片没有版本信息。可继续下载；更新服务端后重新下载，才能清理远程已下载图片。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("图片批量操作") }
        footer: { Text("只处理当前筛选和搜索结果中的图片，跳过已经下载的副本。普通文件不参加批量操作。") }
    }

    private var remoteSection: some View {
        Section {
            if store.server.isEmpty {
                Label("请先在设置中连接服务器", systemImage: "server.rack")
                    .foregroundStyle(.secondary)
            } else {
                Text(store.server).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if store.loading { ProgressView("正在读取文件列表…") }
                if let message = store.catalogMessage {
                    Text(message).foregroundStyle(.secondary)
                    Button("重试读取列表") { store.refresh() }.disabled(store.loading || store.deletingRemote)
                }
                if serverFiles.isEmpty && !store.loading && store.catalogMessage == nil {
                    Text(search.isEmpty ? "服务器暂无图片或其他文件" : "没有匹配的文件").foregroundStyle(.secondary)
                }
                ForEach(serverFiles) { file in
                    VStack(alignment: .leading, spacing: 10) {
                        details(file)
                        if let record = store.record(for: file) {
                            actions(record)
                            if record.state == .complete, file.isImage, file.version != nil {
                                Button(role: .destructive) {
                                    pendingRemoteDeletion = store.remoteDeletionPlan(for: [file])
                                } label: { Label("删除远程图片", systemImage: "server.rack") }
                                .buttonStyle(.borderless)
                                .disabled(store.loading || photoActionsDisabled)
                                .accessibilityIdentifier("deleteRemoteImage." + file.name)
                            }
                        }
                        else {
                            Button { store.download(file) } label: { Label("下载", systemImage: "arrow.down.circle") }
                                .buttonStyle(.borderless)
                                .disabled(store.deletingRemote || store.imageBatchRunning || store.deletingLocalImages)
                                .accessibilityIdentifier("downloadFile." + file.name)
                        }
                    }.padding(.vertical, 4)
                }
            }
        } header: { Text("服务器文件") }
    }

    private var localGalleryContent: some View {
        let images = localImages
        let recordsByToken = Dictionary(uniqueKeysWithValues: images.map { ($0.taskToken, $0) })
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                libraryControls
                statusContent
                if localFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(search.isEmpty ? "还没有本地文件" : "没有匹配的文件", systemImage: "photo.on.rectangle.angled")
                        if search.isEmpty { Text("在上方切换到服务器，下载图片和其他文件；也可调整文件类型筛选。") }
                    }
                    .foregroundStyle(.secondary).padding(.vertical, 32)
                }
                if !images.isEmpty {
                    HStack {
                        Text("本地图片").font(.headline)
                        Spacer()
                        Text("\(images.count) 张").font(.subheadline).foregroundStyle(.secondary)
                    }
                    PhotoMasonryGallery(
                        items: images.map { PhotoGalleryItem(id: $0.taskToken, name: $0.file.name) },
                        isSelecting: photoSelection.isSelecting,
                        selectedIDs: photoSelection.tokens,
                        loadURL: { item in
                            guard let record = recordsByToken[item.id] else { throw ClientError("图片记录已变化，请刷新。") }
                            return try store.localURL(for: record)
                        },
                        onTap: { item in
                            guard !store.deletingLocalImages, let record = recordsByToken[item.id] else { return }
                            if photoSelection.isSelecting { photoSelection.toggle(item.id) }
                            else { openImage(record) }
                        }
                    )
                }
                if !localRows.isEmpty {
                    Text("其他文件与下载任务 · \(localRows.count)").font(.headline)
                    ForEach(localRows) { record in
                        VStack(alignment: .leading, spacing: 10) {
                            details(record.file)
                            Text(record.server).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            actions(record)
                        }
                        .padding(12)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("localFile." + record.file.name)
                    }
                }
                Text("本地图片可离线查看。文件保存在“文件 → 我的 iPhone → Nice 视频 → Files”。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12).padding(.vertical, 16)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .refreshable { store.reconcileFiles() }
    }

    private func details(_ file: LibraryFile) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: file.isImage ? "photo" : "doc")
                .foregroundStyle(file.isImage ? Color.teal : Color.secondary)
                .font(.title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(file.name).font(.body).lineLimit(3)
                Text("\(file.isImage ? "图片" : "文件") · \(file.sizeLabel)").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func actions(_ record: LibraryFileRecord) -> some View {
        if record.state == .downloading {
            if store.isVerifying(record) {
                ProgressView("正在保存图片或文件…")
            } else {
                ProgressView(value: store.progress[record.id] ?? 0)
                Text("正在下载 \(Int((store.progress[record.id] ?? 0) * 100))%").font(.caption).foregroundStyle(.secondary)
            }
        } else if let message = record.message {
            Text(message).font(.caption).foregroundStyle(.secondary)
        } else if record.state == .complete {
            Text(record.file.isImage ? "已下载，可离线查看" : "已下载 · 无需预览")
                .font(.caption).foregroundStyle(.secondary)
        }
        HStack(spacing: 20) {
            if record.state == .complete && record.file.isImage {
                Button { openImage(record) } label: { Label("查看图片", systemImage: "photo") }
                    .accessibilityIdentifier("viewFileImage." + record.file.name)
            } else if record.state == .downloading {
                Button("取消下载") { store.cancel(record) }
                    .accessibilityIdentifier("cancelFileDownload." + record.file.name)
            } else if record.state == .failed || record.state == .missing {
                Button { store.retry(record) } label: { Label("重新下载", systemImage: "arrow.clockwise") }
                    .disabled(store.deletingRemote || store.imageBatchRunning || store.deletingLocalImages)
                    .accessibilityIdentifier("retryFileDownload." + record.file.name)
            }
            Spacer(minLength: 0)
            Button(role: .destructive) { pendingDeletion = record } label: { Label("删除本地", systemImage: "trash") }
                .disabled(store.deletingRemote || store.deletingLocalImages)
                .accessibilityLabel("删除本地文件 " + record.file.name)
                .accessibilityIdentifier("deleteLocalFile." + record.file.name)
        }
        .buttonStyle(.borderless)
        .font(.subheadline)
    }
}

private struct FileImagePreview: View {
    let session: FileImagePreviewSession
    @ObservedObject var store: FileLibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var selectedToken: String
    @State private var deleteError: String?
    @State private var pendingDeletion: LibraryFileRecord?

    init(session: FileImagePreviewSession, store: FileLibraryStore) {
        self.session = session
        self.store = store
        _selectedToken = State(initialValue: session.initialToken)
    }

    private var records: [LibraryFileRecord] {
        let available = Set(store.records.filter { $0.file.isImage && $0.state == .complete }.map(\.taskToken))
        return session.records.filter { available.contains($0.taskToken) }
    }
    private var current: LibraryFileRecord? { records.first { $0.taskToken == selectedToken } }
    private var tokens: [String] { records.map(\.taskToken) }

    var body: some View {
        NavigationStack {
            deletionContent
                .alert("删除失败", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                    Button("确定", role: .cancel) { deleteError = nil }
                } message: { Text(deleteError ?? "") }
                .onChange(of: tokens) { previous, _ in reconcileSelection(previous: previous) }
        }
    }

    private var pager: some View {
        let shownRecords = records
        let byToken = Dictionary(uniqueKeysWithValues: shownRecords.map { ($0.taskToken, $0) })
        return PhotoGalleryPager(
            items: shownRecords.map { PhotoGalleryItem(id: $0.taskToken, name: $0.file.name) },
            selection: $selectedToken,
            loadURL: { item in
                guard let record = byToken[item.id] else { throw ClientError("图片已删除或下载记录已变化。") }
                return try store.localURL(for: record)
            }
        )
    }

    @ViewBuilder private var positionBar: some View {
        if let record = current, let index = records.firstIndex(where: { $0.taskToken == selectedToken }) {
            Text("\(index + 1) / \(records.count)")
                .font(.subheadline).monospacedDigit()
                .frame(maxWidth: .infinity).padding(12)
                .background(.regularMaterial)
                .accessibilityIdentifier("filePhotoPreviewPosition")
                .accessibilityLabel(record.file.name)
                .accessibilityValue("\(index + 1) / \(records.count)")
        }
    }

    private var navigationContent: some View {
        pager
            .safeAreaInset(edge: .bottom) { positionBar }
            .navigationTitle(current?.file.name ?? "图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { previewToolbar }
    }

    @ToolbarContentBuilder private var previewToolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button("关闭") { dismiss() }.accessibilityIdentifier("closeFileImage")
        }
        ToolbarItem(placement: .primaryAction) {
            Button(role: .destructive) { pendingDeletion = current } label: { Label("删除", systemImage: "trash") }
                .disabled(current == nil || store.deletingRemote || store.deletingLocalImages)
                .accessibilityIdentifier("deletePreviewImage")
        }
    }

    private var deletionContent: some View {
        navigationContent
            .confirmationDialog("删除本地图片？", isPresented: Binding(
                get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
            ), titleVisibility: .visible, presenting: pendingDeletion) { record in
                Button("删除本地文件", role: .destructive) {
                    let previous = tokens
                    pendingDeletion = nil
                    if store.delete(record) { reconcileSelection(previous: previous) }
                    else { deleteError = store.errorMessage ?? "删除失败，请重试。"; store.errorMessage = nil }
                }
                Button("取消", role: .cancel) { pendingDeletion = nil }
            } message: { record in Text("\(record.file.name)\n服务器原文件保留。") }
    }

    private func reconcileSelection(previous: [String]) {
        let remaining = tokens
        guard !remaining.isEmpty else { dismiss(); return }
        guard !remaining.contains(selectedToken) else { return }
        let previousIndex = previous.firstIndex(of: selectedToken) ?? 0
        selectedToken = remaining[min(previousIndex, remaining.count - 1)]
        pendingDeletion = nil
    }
}

#if DEBUG
// Use the production list, storage, viewer and delete flow with deterministic bytes.
// The fixture never opens a server connection or reads the user's library.
@MainActor struct FileLibraryUITestFixture: View {
    @StateObject private var store: FileLibraryStore
    init() {
        do {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("FileLibraryUITest." + UUID().uuidString)
            let disk = try FileLibraryStorage(root: root)
            let server = try ServerAddress.normalize("http://127.0.0.1:9")
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32))
            let png = renderer.image { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            }.pngData()!
            var samples: [(String, Data, LibraryFileKind, String)] = [("sample.png", png, .image, "image/png")]
            if ProcessInfo.processInfo.arguments.contains("--ui-test-file-gallery-many") {
                for (name, size, color) in [
                    ("portrait.png", CGSize(width: 48, height: 72), UIColor.systemOrange),
                    ("landscape.png", CGSize(width: 96, height: 48), UIColor.systemIndigo)
                ] {
                    let bytes = UIGraphicsImageRenderer(size: size).image { context in
                        color.setFill()
                        context.fill(CGRect(origin: .zero, size: size))
                    }.pngData()!
                    samples.append((name, bytes, .image, "image/png"))
                }
            }
            samples.append(("notes.txt", Data("NiceVideos file fixture".utf8), .file, "text/plain"))
            var records: [LibraryFileRecord] = []
            for (name, data, kind, contentType) in samples {
                let file = LibraryFile(name: name, size: Int64(data.count), contentType: contentType,
                                       downloadUrl: "/api/file-download/" + name, kind: kind)
                var record = LibraryFileRecord(file: file, server: server)
                let temp = root.appendingPathComponent(UUID().uuidString)
                try data.write(to: temp)
                let response = HTTPURLResponse(url: try FileLibraryPolicy.downloadURL(for: file, server: server), statusCode: 200,
                    httpVersion: "HTTP/1.1", headerFields: ["Content-Type": contentType, "Content-Length": String(data.count)])!
                try disk.install(temp: temp, response: response, record: record)
                record.state = .complete
                records.append(record)
            }
            try disk.saveRecords(records)
            _store = StateObject(wrappedValue: FileLibraryStore(storage: disk))
        } catch {
            fatalError("Unable to initialize file library fixture: \(error)")
        }
    }
    var body: some View { NavigationStack { FileLibraryView(store: store) } }
}
#endif
