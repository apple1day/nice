import SwiftUI

private enum LibraryFileFilter: String, CaseIterable, Identifiable {
    case all = "全部", images = "图片", other = "其他文件"
    var id: String { rawValue }
    func includes(_ file: LibraryFile) -> Bool {
        self == .all || (self == .images ? file.isImage : !file.isImage)
    }
}

private extension StoredFile {
    var photoToken: String { id + "|" + installationID.uuidString }
    var galleryItem: PhotoGalleryItem { PhotoGalleryItem(id: photoToken, name: file.name) }
}

private struct LocalImageDeletionPlan: Identifiable {
    let id = UUID()
    let records: [StoredFile]
}

@MainActor struct FilesPage: View {
    @ObservedObject var server: ServerState
    @ObservedObject var model: FileLibraryStore
    @ObservedObject var gate: GateState
    @Environment(\.scenePhase) private var scenePhase
    @State private var localOnly = true
    @State private var filter = LibraryFileFilter.all
    @State private var query = ""
    @State private var selectedImage: StoredFile?
    @State private var previewRecords: [StoredFile] = []
    @State private var deletion: StoredFile?
    @State private var remoteDeletion: RemoteImageDeletionPlan?
    @State private var selection = BatchSelection()
    @State private var imageDeletion: LocalImageDeletionPlan?
    @State private var deleteError: String?
    @State private var refreshingLocal = false

    private func matches(_ file: LibraryFile) -> Bool {
        filter.includes(file) && (query.isEmpty || file.name.localizedCaseInsensitiveContains(query))
    }
    private var visibleRemote: [LibraryFile] { model.catalogReady ? model.catalog.filter(matches) : [] }
    private var visibleLocal: [StoredFile] { model.local.filter { matches($0.file) } }
    private var localPhotos: [StoredFile] { visibleLocal.filter { $0.file.isImage } }
    private var photoTokens: [String] { localPhotos.map(\.photoToken) }
    private var pendingImages: [LibraryFile] {
        visibleRemote.filter { $0.isImage && model.localCopy(of: $0) == nil }
    }
    private var remoteDeleteCount: Int { model.remoteDeletionPlan(for: visibleRemote)?.records.count ?? 0 }
    private var localDeletionDisabled: Bool { gate.busy || gate.loading || !model.canStartMediaBatch }

    var body: some View {
        remoteDeletionContent
        .alert("图片删除结果", isPresented: Binding(
            get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }
        )) {
            Button("确定", role: .cancel) { deleteError = nil }
        } message: { Text(deleteError ?? "") }
    }

    private var pageContent: some View {
        Group {
            if localOnly { localContent }
            else { remoteContent }
        }
        .navigationTitle("图片与文件")
        .searchable(text: $query, prompt: "搜索文件名")
        .buttonStyle(.borderless)
        .toolbar { libraryToolbar }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if localOnly && selection.isSelecting { selectionBar }
        }
    }

    @ToolbarContentBuilder private var libraryToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            if localOnly {
                Button {
                    guard !refreshingLocal, !localDeletionDisabled else { return }
                    refreshingLocal = true
                    Task {
                        defer { refreshingLocal = false }
                        await model.scan()
                    }
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .disabled(refreshingLocal || localDeletionDisabled)
                .accessibilityIdentifier("refreshLocalFileLibrary")
            }
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            if localOnly && (!localPhotos.isEmpty || selection.isSelecting) {
                Button(selection.isSelecting ? "取消" : "选择") {
                    if selection.isSelecting { selection.cancel() }
                    else { selection.begin() }
                }
                .disabled(model.deletingLocalImages)
                .accessibilityIdentifier("filePhotoSelection")
            }
        }
    }

    private var refreshedContent: some View {
        pageContent
            .task { await model.scan() }
            .refreshable {
                if localOnly { await model.scan() } else { await refresh() }
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active { Task { await model.scan() } }
            }
    }

    private var selectionObservedContent: some View {
        refreshedContent
            .onChange(of: photoTokens) { tokens in selection.retainVisible(tokens) }
            .onChange(of: localOnly) { _ in clearSelection() }
            .onChange(of: filter) { _ in clearSelection() }
    }

    private var previewContent: some View {
        selectionObservedContent
            .onChange(of: query) { _ in
                selection.retainVisible(photoTokens)
                imageDeletion = nil
            }
            .onChange(of: server.address) { _ in remoteDeletion = nil }
            .fullScreenCover(item: $selectedImage) { record in
                FileImageViewer(record: record, records: previewRecords, model: model, gate: gate)
            }
    }

    private var localDeletionContent: some View {
        previewContent
        .alert("删除本地文件？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { record in
            Button("删除本地文件", role: .destructive) {
                deletion = nil
                Task {
                    guard !localDeletionDisabled else { return }
                    if !(await model.remove(record)) { deleteError = model.message }
                }
            }
            Button("取消", role: .cancel) { deletion = nil }
        } message: { record in
            Text("删除本机的“\(record.file.name)”，服务器原文件保留。")
        }
    }

    private var imageDeletionContent: some View {
        localDeletionContent
        .confirmationDialog("删除所选本地图片？", isPresented: Binding(
            get: { imageDeletion != nil }, set: { if !$0 { imageDeletion = nil } }
        ), titleVisibility: .visible, presenting: imageDeletion) { plan in
            Button("删除本地图片（\(plan.records.count) 张）", role: .destructive) {
                imageDeletion = nil
                Task {
                    guard !localDeletionDisabled else { return }
                    let result = await model.removeImages(plan.records)
                    selection.retainVisible(photoTokens)
                    if selection.tokens.isEmpty { selection.cancel() }
                    if !result.failures.isEmpty { deleteError = result.summary }
                }
            }
            Button("取消", role: .cancel) { imageDeletion = nil }
        } message: { plan in
            Text("将删除已选择的 \(plan.records.count) 张手机本地图片。服务器原图保留；已经变化的下载记录会跳过。")
        }
    }

    private var remoteDeletionContent: some View {
        imageDeletionContent
        .confirmationDialog("删除服务器原图？", isPresented: Binding(
            get: { remoteDeletion != nil }, set: { if !$0 { remoteDeletion = nil } }
        ), titleVisibility: .visible, presenting: remoteDeletion) { plan in
            Button("删除 \(plan.records.count) 张远程图片", role: .destructive) {
                remoteDeletion = nil
                Task { await model.deleteRemote(plan) }
            }
            Button("取消", role: .cancel) { remoteDeletion = nil }
        } message: { plan in
            Text("服务器：\(plan.server)\n仅删除本次确认的 \(plan.records.count) 张图片。服务器原图将被移除，本地副本保留。")
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("文件位置", selection: $localOnly) {
                Text("本地").tag(true)
                Text("服务器").tag(false)
            }
            .pickerStyle(.segmented)
            .disabled(model.deletingLocalImages)
            .accessibilityIdentifier("fileLibraryLocation")
            Picker("文件类型", selection: $filter) {
                ForEach(LibraryFileFilter.allCases) { item in Text(item.rawValue).tag(item) }
            }
            .pickerStyle(.segmented)
            .disabled(model.deletingLocalImages)
            .accessibilityIdentifier("fileLibraryType")
            if !model.message.isEmpty {
                Text(model.message).font(.footnote).foregroundColor(.secondary)
                    .accessibilityIdentifier("fileLibraryNotice")
            }
            if !localOnly && !model.remoteNotice.isEmpty { Text(model.remoteNotice).font(.footnote) }
            if model.downloadingImages {
                ProgressView(value: Double(model.batchProcessed), total: Double(max(1, model.batchTotal)))
                Text("图片已处理 \(model.batchProcessed)/\(model.batchTotal)，失败 \(model.batchFailed) 张").font(.footnote)
                Button("停止后续图片下载") { model.stopQueuedImages() }
            }
            if model.deletingRemote { ProgressView("正在删除远程图片") }
            if model.deletingLocalImages {
                ProgressView("正在删除本地图片 \(model.localDeleteProcessed)/\(model.localDeleteTotal)",
                             value: Double(model.localDeleteProcessed), total: Double(max(1, model.localDeleteTotal)))
                    .accessibilityIdentifier("localImageDeletionProgress")
            }
        }
    }

    private var localContent: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                controls
                if visibleLocal.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(query.isEmpty ? "还没有本地文件" : "没有匹配的文件", systemImage: "photo.on.rectangle")
                        Text("切换到服务器下载图片，或调整文件类型筛选。")
                            .font(.footnote)
                    }
                    .foregroundColor(.secondary)
                    .padding(.vertical, 24)
                }
                if !localPhotos.isEmpty {
                    Text("本地图片 · \(localPhotos.count) 张")
                        .font(.headline)
                    PhotoMasonryGallery(
                        items: localPhotos.map(\.galleryItem),
                        isSelecting: selection.isSelecting,
                        selectedIDs: selection.tokens,
                        loadURL: { item in
                            guard let record = model.local.first(where: { $0.photoToken == item.id }) else {
                                throw FileFailure(message: "图片已经删除或重新下载")
                            }
                            return try await model.imageURL(record)
                        },
                        onTap: { item in
                            if selection.isSelecting { selection.toggle(item.id) }
                            else if let record = localPhotos.first(where: { $0.photoToken == item.id }) {
                                open(record, from: localPhotos)
                            }
                        }
                    )
                    .disabled(model.deletingLocalImages)
                }
                let otherFiles = visibleLocal.filter { !$0.file.isImage }
                if !otherFiles.isEmpty {
                    Text("其他文件 · \(otherFiles.count)").font(.headline)
                    ForEach(otherFiles) { record in
                        localRow(record)
                        Divider()
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
        }
        .accessibilityIdentifier("localPhotoLibrary")
    }

    private var remoteContent: some View {
        List {
            Section { controls }
            Section(header: Text("服务器")) {
                TextField("服务器地址", text: $server.address)
                    .autocapitalization(.none).disableAutocorrection(true).keyboardType(.URL)
                    .disabled(gate.busy || gate.loading || model.batchLocked)
                Button("连接 / 刷新") { Task { await refresh() } }
                    .disabled(gate.busy || gate.loading || !model.canStartMediaBatch)
                if model.loading { ProgressView("正在读取文件列表") }
                Text("与下载页共用图片列表和下载记录；普通文件可在这里单独下载。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section(header: Text("图片批量操作")) {
                Button("一键下载图片（\(pendingImages.count)）") {
                    do { model.downloadImages(pendingImages, base: try server.base()) }
                    catch { model.show(error) }
                }
                .disabled(gate.busy || gate.loading || !model.canStartMediaBatch || pendingImages.isEmpty)
                Button(role: .destructive) {
                    remoteDeletion = model.remoteDeletionPlan(for: visibleRemote)
                } label: {
                    Text("删除远程已下载图片（\(remoteDeleteCount)）")
                }
                .disabled(gate.busy || gate.loading || !model.canStartMediaBatch || remoteDeleteCount == 0)
                Text("批量操作只处理当前筛选和搜索结果中的图片。远程删除会核对本地完整副本，删除后手机图片保留。")
                    .font(.footnote).foregroundColor(.secondary)
            }
            Section(header: Text("图片与其他文件（\(visibleRemote.count)）")) {
                if visibleRemote.isEmpty && !model.loading {
                    Text("没有符合筛选的文件").foregroundColor(.secondary)
                }
                ForEach(visibleRemote) { file in remoteRow(file) }
            }
        }
    }

    private var selectionBar: some View {
        HStack(spacing: 12) {
            Button(selection.allSelected(in: photoTokens) ? "取消全选" : "全选") {
                selection.toggleAll(in: photoTokens)
            }
            .accessibilityIdentifier("filePhotoSelectAll")
            Spacer(minLength: 0)
            Text("已选 \(selection.tokens.count) 张")
                .font(.subheadline).monospacedDigit()
                .accessibilityIdentifier("filePhotoSelectionCount")
            Spacer(minLength: 0)
            Button(role: .destructive) {
                let records = localPhotos.filter { selection.contains($0.photoToken) }
                if !records.isEmpty { imageDeletion = LocalImageDeletionPlan(records: records) }
            } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(selection.tokens.isEmpty || localDeletionDisabled)
            .accessibilityIdentifier("deleteSelectedFileImages")
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .background(.regularMaterial)
        .disabled(model.deletingLocalImages)
    }

    private func clearSelection() {
        selection.cancel()
        imageDeletion = nil
    }

    private func open(_ record: StoredFile, from records: [StoredFile]) {
        previewRecords = records
        selectedImage = record
    }

    private func refresh() async {
        guard !gate.busy, !gate.loading, !model.batchLocked else { return }
        do { await model.refresh(base: try server.base()) }
        catch { model.show(error) }
    }

    @ViewBuilder private func remoteRow(_ file: LibraryFile) -> some View {
        let saved = model.localCopy(of: file)
        let downloading = model.isDownloading(file)
        VStack(alignment: .leading, spacing: 8) {
            Label(file.name, systemImage: file.isImage ? "photo" : "doc")
            Text(details(file)).font(.caption).foregroundColor(.secondary)
            if downloading {
                ProgressView(value: model.progress)
                HStack {
                    Text("下载中 \(Int(model.progress * 100))%").font(.caption)
                    Spacer()
                    if !model.batchLocked || model.downloadingImages { Button("取消下载") { model.cancel() } }
                }
            } else if let saved = saved {
                HStack {
                    if file.isImage {
                        Button("查看图片") {
                            open(saved, from: visibleRemote.filter(\.isImage).compactMap { model.localCopy(of: $0) })
                        }
                    } else { Text("已下载").font(.caption).foregroundColor(.secondary) }
                    Spacer()
                    Button(role: .destructive) { deletion = saved } label: { Label("删除本地", systemImage: "trash") }
                        .disabled(localDeletionDisabled)
                }
                if file.isImage, file.version != nil {
                    Button(role: .destructive) { remoteDeletion = model.remoteDeletionPlan(for: [file]) } label: {
                        Label("删除远程图片", systemImage: "externaldrive.badge.minus")
                    }
                    .disabled(gate.busy || gate.loading || !model.canStartMediaBatch)
                }
            } else {
                if let failure = model.failures[file.name] { Text(failure).font(.caption).foregroundColor(.secondary) }
                Button(model.failures[file.name] == nil ? "下载" : "重新下载") {
                    do { model.download(file, base: try server.base()) }
                    catch { model.show(error) }
                }
                .disabled(gate.busy || gate.loading || !model.canStartMediaBatch)
            }
            if file.isImage, file.version == nil {
                Text("更新服务端并重新下载图片后，可删除远程原图。")
                    .font(.caption).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func localRow(_ record: StoredFile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(record.file.name, systemImage: "doc")
            Text(details(record.file)).font(.caption).foregroundColor(.secondary)
            Text("来源：\(record.server)").font(.caption2).foregroundColor(.secondary)
            HStack {
                Text("文件已保存，不提供预览").font(.caption).foregroundColor(.secondary)
                Spacer()
                Button(role: .destructive) { deletion = record } label: { Label("删除本地", systemImage: "trash") }
                    .disabled(localDeletionDisabled)
                    .accessibilityIdentifier("deleteLocalFile." + record.file.name)
            }
        }
        .padding(.vertical, 4)
    }

    private func details(_ file: LibraryFile) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
        return "\(file.isImage ? "图片" : "文件") · \(bytes) · \(file.contentType)"
    }
}

@MainActor struct FileImageViewer: View {
    private let snapshots: [StoredFile]
    @ObservedObject var model: FileLibraryStore
    @ObservedObject var gate: GateState
    @Environment(\.dismiss) private var dismiss
    @State private var currentID: String
    @State private var deletion: StoredFile?
    @State private var deleting = false
    @State private var deleteError: String?

    init(record: StoredFile, records: [StoredFile]? = nil, model: FileLibraryStore, gate: GateState) {
        let candidates = (records ?? model.local).filter { $0.file.isImage }
        snapshots = candidates.contains(record) ? candidates : [record]
        self.model = model
        self.gate = gate
        _currentID = State(initialValue: record.photoToken)
    }

    private var records: [StoredFile] {
        let live = Set(model.local.map(\.photoToken))
        return snapshots.filter { live.contains($0.photoToken) }
    }
    private var current: StoredFile? { records.first { $0.photoToken == currentID } }
    private var currentIndex: Int { records.firstIndex { $0.photoToken == currentID } ?? 0 }
    private var tokens: [String] { records.map(\.photoToken) }

    var body: some View {
        NavigationView { presentedPreviewContent }
            .navigationViewStyle(.stack)
            .interactiveDismissDisabled(deleting)
    }

    private var pagerContent: some View {
        VStack(spacing: 0) {
            PhotoGalleryPager(items: records.map(\.galleryItem), selection: $currentID, loadURL: { item in
                guard let record = records.first(where: { $0.photoToken == item.id }) else {
                    throw FileFailure(message: "图片已经删除或重新下载")
                }
                return try await model.imageURL(record)
            })
            if !records.isEmpty {
                Text("\(currentIndex + 1) / \(records.count)")
                    .font(.footnote).monospacedDigit().foregroundColor(.secondary)
                    .padding(10)
                    .accessibilityIdentifier("photoPreviewPosition")
            }
        }
    }

    private var navigationContent: some View {
        pagerContent
            .navigationTitle(current?.file.name ?? "图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { previewToolbar }
    }

    @ToolbarContentBuilder private var previewToolbar: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            Button("关闭") { dismiss() }.accessibilityIdentifier("closeFileImage")
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            Button(role: .destructive) { deletion = current } label: {
                Label("删除", systemImage: "trash")
            }
            .disabled(current == nil || deleting || gate.busy || gate.loading || !model.canStartMediaBatch)
            .accessibilityIdentifier("deletePreviewImage")
        }
    }

    private var deletionContent: some View {
        navigationContent
        .confirmationDialog("删除本地图片？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), titleVisibility: .visible, presenting: deletion) { record in
            Button("删除本地文件", role: .destructive) {
                deletion = nil
                Task { await remove(record) }
            }
            Button("取消", role: .cancel) { deletion = nil }
        } message: { record in
            Text("删除本机的“\(record.file.name)”，服务器原文件保留。")
        }
    }

    private var presentedPreviewContent: some View {
        deletionContent
        .alert("删除失败", isPresented: Binding(
            get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }
        )) {
            Button("确定", role: .cancel) { deleteError = nil }
        } message: { Text(deleteError ?? "") }
        .onChange(of: tokens) { ids in
            if ids.isEmpty { dismiss() }
            else if !ids.contains(currentID) && !deleting { currentID = ids[0] }
        }
    }

    private func remove(_ record: StoredFile) async {
        guard !deleting, !gate.busy, !gate.loading, model.canStartMediaBatch else { return }
        let priorIndex = records.firstIndex { $0.photoToken == record.photoToken } ?? currentIndex
        deleting = true
        defer { deleting = false }
        if await model.remove(record) {
            let remaining = records
            if remaining.isEmpty { dismiss() }
            else { currentID = remaining[min(priorIndex, remaining.count - 1)].photoToken }
        } else { deleteError = model.message }
    }
}
