import SwiftUI
import Combine
import ImageIO
import UIKit

private enum LibraryFileFilter: String, CaseIterable, Identifiable {
    case all = "全部", images = "图片", other = "其他文件"
    var id: String { rawValue }
    func matches(_ file: LibraryFile) -> Bool {
        self == .all || (self == .images ? file.isImage : !file.isImage)
    }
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
    @State private var preview: LibraryFileRecord?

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

    var body: some View {
        List {
            Section {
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
            } footer: {
                Text("图片下载后可离线查看。远程已下载图片可单独清理，本地副本保留；其他文件仅保存和本地删除。下载期间请保持 App 在前台。")
            }
            if let problem = store.storageMessage {
                Section { Text(problem).foregroundStyle(.red) }
            }
            if let notice = store.notice {
                Section { Text(notice).font(.footnote).foregroundStyle(.secondary).accessibilityIdentifier("fileLibraryNotice") }
            }
            if store.imageBatchRunning {
                Section {
                    ProgressView("正在批量下载图片，剩余排队 \(store.queuedImageCount) 张")
                    Button("停止后续图片下载") { store.stopImageQueue() }
                        .disabled(store.queuedImageCount == 0)
                        .accessibilityIdentifier("stopImageDownloadQueue")
                    Text("已开始的下载可在对应图片行取消。切换服务器会停止剩余排队。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if store.deletingRemote {
                Section {
                    ProgressView(store.remoteDeletionMessage ?? "正在删除远程图片…")
                    Button("停止后续删除") { store.stopRemoteDeletion() }
                        .accessibilityIdentifier("stopRemoteImageDeletion")
                }
            }
            if showingServer {
                imageBatchSection
                remoteSection
            } else { localSection }
        }
        .navigationTitle("图片与文件")
        .searchable(text: $search, prompt: "搜索文件名")
        .toolbar {
            if showingServer {
                Button { store.refresh() } label: { Label("刷新", systemImage: "arrow.clockwise") }
                    .disabled(store.server.isEmpty || store.loading || store.deletingRemote)
                    .accessibilityIdentifier("refreshFileLibrary")
            }
        }
        .task(id: scenePhase) { if scenePhase == .active { store.reconcileFiles() } }
        .confirmationDialog("删除本地文件？", isPresented: Binding(
            get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }
        ), titleVisibility: .visible, presenting: pendingDeletion) { record in
            Button("删除本地文件", role: .destructive) { _ = store.delete(record); pendingDeletion = nil }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        } message: { record in
            Text("\(record.file.name)\n将清理本机文件和下载记录，服务器原文件保留。")
        }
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
        .onChange(of: store.server) { _, _ in pendingRemoteDeletion = nil }
        .sheet(item: $preview) { record in FileImagePreview(record: record, store: store) }
        .alert("文件操作失败", isPresented: Binding(
            get: { preview == nil && store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )) { Button("确定", role: .cancel) { store.errorMessage = nil } }
        message: { Text(store.errorMessage ?? "") }
    }

    private var imageBatchSection: some View {
        let images = serverFiles.filter(\.isImage)
        let plan = store.remoteDeletionPlan(for: serverFiles)
        return Section {
            Button { store.downloadImages(images) } label: {
                Label("一键下载图片（\(images.count)）", systemImage: "arrow.down.circle")
            }
            .disabled(images.isEmpty || store.loading || store.imageBatchRunning || store.deletingRemote || store.storageMessage != nil)
            .accessibilityIdentifier("downloadAllFileImages")
            Button(role: .destructive) { pendingRemoteDeletion = plan } label: {
                Label("删除远程已下载图片（\(plan.records.count)）", systemImage: "trash")
            }
            .disabled(plan.records.isEmpty || store.loading || store.imageBatchRunning || store.hasActiveTransfers || store.deletingRemote)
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
                                .disabled(store.loading || store.imageBatchRunning || store.hasActiveTransfers || store.deletingRemote)
                                .accessibilityIdentifier("deleteRemoteImage." + file.name)
                            }
                        }
                        else {
                            Button { store.download(file) } label: { Label("下载", systemImage: "arrow.down.circle") }
                                .buttonStyle(.borderless)
                                .disabled(store.deletingRemote || store.imageBatchRunning)
                                .accessibilityIdentifier("downloadFile." + file.name)
                        }
                    }.padding(.vertical, 4)
                }
            }
        } header: { Text("服务器文件") }
    }

    private var localSection: some View {
        Section {
            if localFiles.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Label(search.isEmpty ? "还没有本地文件" : "没有匹配的文件", systemImage: "folder")
                    if search.isEmpty { Text("在上方切换到服务器，下载图片和其他文件；也可调整文件类型筛选。") }
                }.foregroundStyle(.secondary)
            }
            ForEach(localFiles) { record in
                VStack(alignment: .leading, spacing: 10) {
                    details(record.file)
                    Text(record.server).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    actions(record)
                }
                .padding(.vertical, 4)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("localFile." + record.file.name)
            }
        } header: { Text("本机文件 · \(localFiles.count)") }
        footer: { Text("文件保存在“文件 → 我的 iPhone → Nice 视频 → Files”，按服务器和文件分别存放。") }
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
                Button { preview = record } label: { Label("查看图片", systemImage: "photo") }
                    .accessibilityIdentifier("viewFileImage." + record.file.name)
            } else if record.state == .downloading {
                Button("取消下载") { store.cancel(record) }
                    .accessibilityIdentifier("cancelFileDownload." + record.file.name)
            } else if record.state == .failed || record.state == .missing {
                Button { store.retry(record) } label: { Label("重新下载", systemImage: "arrow.clockwise") }
                    .disabled(store.deletingRemote || store.imageBatchRunning)
                    .accessibilityIdentifier("retryFileDownload." + record.file.name)
            }
            Spacer(minLength: 0)
            Button(role: .destructive) { pendingDeletion = record } label: { Label("删除本地", systemImage: "trash") }
                .disabled(store.deletingRemote)
                .accessibilityLabel("删除本地文件 " + record.file.name)
                .accessibilityIdentifier("deleteLocalFile." + record.file.name)
        }
        .buttonStyle(.borderless)
        .font(.subheadline)
    }
}

enum FileImageLoader {
    static func downsample(_ url: URL, maximumPixelSize: Int = 2560) throws -> UIImage {
        try Task.checkCancellation()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw ClientError("无法读取这张图片，文件可能损坏或格式暂不受支持。")
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maximumPixelSize, 2560))
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw ClientError("当前设备无法显示这张图片；你仍可删除本地文件。")
        }
        try Task.checkCancellation()
        return UIImage(cgImage: thumbnail)
    }
}

private struct FileImagePreview: View {
    let record: LibraryFileRecord
    @ObservedObject var store: FileLibraryStore
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var loadError: String?
    @State private var deleteError: String?
    @State private var confirmingDeletion = false

    var body: some View {
        NavigationStack {
            Group {
                if let image = image {
                    Image(uiImage: image).resizable().scaledToFit().padding()
                        .accessibilityLabel(record.file.name)
                        .accessibilityIdentifier("localImagePreview")
                } else if let loadError = loadError {
                    VStack(spacing: 12) {
                        Image(systemName: "photo.badge.exclamationmark").font(.largeTitle)
                        Text(loadError).multilineTextAlignment(.center)
                    }.padding().accessibilityIdentifier("fileImageLoadError")
                } else { ProgressView("正在读取图片…") }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(record.file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("closeFileImage")
                }
                ToolbarItem(placement: .primaryAction) {
                    Button(role: .destructive) { confirmingDeletion = true } label: { Label("删除", systemImage: "trash") }
                        .disabled(store.deletingRemote)
                        .accessibilityIdentifier("deletePreviewImage")
                }
            }
            .confirmationDialog("删除本地图片？", isPresented: $confirmingDeletion, titleVisibility: .visible) {
                Button("删除本地文件", role: .destructive) {
                    if store.delete(record) { dismiss() }
                    else { deleteError = store.errorMessage ?? "删除失败，请重试。"; store.errorMessage = nil }
                }
                Button("取消", role: .cancel) {}
            } message: { Text("\(record.file.name)\n服务器原文件保留。") }
            .alert("删除失败", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
                Button("确定", role: .cancel) { deleteError = nil }
            } message: { Text(deleteError ?? "") }
            .task(id: record.id) {
                do {
                    let url = try store.localURL(for: record)
                    let worker = Task.detached(priority: .userInitiated) { try FileImageLoader.downsample(url) }
                    let result = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                    try Task.checkCancellation()
                    image = result
                } catch {
                    if !Task.isCancelled { loadError = error.localizedDescription }
                }
            }
        }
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
            let samples: [(String, Data, LibraryFileKind, String)] = [
                ("sample.png", png, .image, "image/png"),
                ("notes.txt", Data("NiceVideos file fixture".utf8), .file, "text/plain")
            ]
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
