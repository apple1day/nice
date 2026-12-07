import SwiftUI
import Combine
import AVKit
import UniformTypeIdentifiers

private func byteLabel(_ bytes: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
}

@main @MainActor struct NiceVideos15App: App {
    @StateObject private var store = Store()
    @Environment(\.scenePhase) private var scenePhase
    @State private var wasInBackground = false

    var body: some Scene {
        WindowGroup {
            TabView {
                NavigationView {
                    RemotePage(store: store)
                }
                .navigationViewStyle(.stack)
                .tabItem { Label("下载", systemImage: "arrow.down.circle") }

                NavigationView {
                    LocalPage(store: store, library: store.library, gate: store.gate)
                }
                .navigationViewStyle(.stack)
                .tabItem { Label("本地视频", systemImage: "play.rectangle") }

                NavigationView {
                    FilesPage(server: store.server, model: store.fileLibrary, gate: store.gate)
                }
                .navigationViewStyle(.stack)
                .tabItem { Label("文件", systemImage: "doc") }
            }
            .task { await store.refresh() }
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    wasInBackground = true
                } else if phase == .active && wasInBackground {
                    wasInBackground = false
                    Task { await store.scan() }
                }
            }
        }
    }
}

@MainActor private final class CatalogSearch: ObservableObject {
    @Published var query = "" {
        didSet { if query != oldValue { filter() } }
    }
    @Published private(set) var rows: [CatalogEntry] = []

    private var entries: [CatalogEntry] = []
    private var subscription: AnyCancellable?
    private var searchTask: Task<Void, Never>?

    init(catalog: CatalogState) {
        subscription = catalog.$entries.sink { [weak self] entries in
            self?.entries = entries
            self?.filter()
        }
    }

    deinit { searchTask?.cancel() }

    private func filter() {
        searchTask?.cancel()
        guard !query.isEmpty, !entries.isEmpty else {
            rows = entries
            return
        }
        searchTask = Task { [weak self, entries, query] in
            let matches = await Self.matching(entries, query: query)
            guard !Task.isCancelled else { return }
            self?.rows = matches
        }
    }

    private nonisolated static func matching(_ entries: [CatalogEntry], query: String) async -> [CatalogEntry] {
        var matches: [CatalogEntry] = []
        for entry in entries {
            if Task.isCancelled { break }
            if entry.video.name.localizedCaseInsensitiveContains(query) {
                matches.append(entry)
            }
        }
        return matches
    }
}

@MainActor private struct RemotePage: View {
    let store: Store
    @StateObject private var search: CatalogSearch

    init(store: Store) {
        self.store = store
        _search = StateObject(wrappedValue: CatalogSearch(catalog: store.catalog))
    }

    var body: some View {
        List {
            Section(header: Text("服务器")) {
                ConnectionControls(store: store, server: store.server, files: store.fileLibrary, gate: store.gate)
                ActivityPanel(store: store, activity: store.activity)
                CatalogActions(store: store, catalog: store.catalog, files: store.fileLibrary, gate: store.gate)
                LocalUsage(library: store.library)
                LocalImageUsage(files: store.fileLibrary)
                OperationMessage(activity: store.activity)
            }
            Section(header: Text("视频")) {
                ForEach(search.rows) { entry in
                    RemoteRow(store: store, catalog: store.catalog, files: store.fileLibrary, gate: store.gate, entry: entry)
                }
            }
            RemoteImagesSection(model: store.fileLibrary, server: store.server,
                                gate: store.gate, query: search.query)
        }
        .buttonStyle(.borderless)
        .searchable(text: $search.query)
        .navigationTitle("服务器视频和图片")
        .refreshable { await store.refresh() }
    }
}

@MainActor private struct ConnectionControls: View {
    let store: Store
    @ObservedObject var server: ServerState
    @ObservedObject var files: FileLibraryStore
    @ObservedObject var gate: GateState

    var body: some View {
        Group {
            TextField("服务器地址", text: $server.address)
                .autocapitalization(.none).disableAutocorrection(true).keyboardType(.URL)
            Button("连接 / 刷新") { Task { await store.refresh() } }
                .disabled(!files.canStartMediaBatch)
        }
        .disabled(gate.busy || gate.loading || files.batchLocked)
    }
}

@MainActor private struct ActivityPanel: View {
    let store: Store
    @ObservedObject var activity: ActivityState

    var body: some View {
        if activity.loading {
            ProgressView("正在刷新")
        }
        if activity.busy {
            if activity.importingLocal {
                ProgressView("正在导入：\(activity.current)")
            } else if activity.deletingLocal {
                ProgressView("正在清理本地视频")
            } else if activity.deletingRemote {
                ProgressView(activity.current.isEmpty ? "正在确认本地副本" : "正在删除远程：\(activity.current)")
            } else {
                ProgressView(activity.current.isEmpty ? "正在准备下载" : "正在下载：\(activity.current)")
            }
            if activity.batchTotal > 0 {
                ProgressView(value: Double(activity.batchProcessed), total: Double(activity.batchTotal))
                Text("已处理 \(activity.batchProcessed)/\(activity.batchTotal)，失败 \(activity.batchFailed)")
                Button(activity.stopRequested ? "等待当前文件完成" : "停止后续下载") { store.requestStop() }
                    .disabled(activity.stopRequested)
            }
        }
    }
}

@MainActor private struct CatalogActions: View {
    let store: Store
    @ObservedObject var catalog: CatalogState
    @ObservedObject var files: FileLibraryStore
    @ObservedObject var gate: GateState
    @State private var confirmDownload = false
    @State private var confirmRemote = false
    @State private var remoteSelection: [VideoRemoteDeletionSnapshot] = []
    @State private var remoteImages: [StoredFile] = []
    @State private var remoteBase: URL?
    @State private var remoteConnection: UUID?

    private var unavailable: Bool { gate.busy || gate.loading || !files.canStartMediaBatch }
    private var pendingCount: Int { catalog.pendingCount + files.pendingImageCount }
    private var deletableImages: [StoredFile] {
        files.remoteDeletionPlan(for: files.catalog.filter(\.isImage))?.records ?? []
    }
    private var downloadedCount: Int { store.downloadedVideoSnapshots.count + deletableImages.count }

    var body: some View {
        Button("一键下载全部视频和图片") { confirmDownload = true }
            .disabled(unavailable || pendingCount == 0)
            .alert("下载全部视频和图片？", isPresented: $confirmDownload) {
                Button("下载") { Task { await store.downloadAll() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("下载当前服务器尚未下载的 \(catalog.pendingCount) 个视频和 \(files.pendingImageCount) 张图片，不受搜索筛选影响。预计新增 \(byteLabel(catalog.pendingBytes + files.pendingImageBytes))。\(files.catalogReady ? "" : "图片列表尚未获取成功，请留意刷新提示。")")
            }

        Button(role: .destructive) {
            remoteSelection = store.downloadedVideoSnapshots
            remoteImages = deletableImages
            remoteBase = try? store.server.base()
            remoteConnection = files.connectionID
            confirmRemote = true
        } label: {
            Text("删除已经下载的远程视频和图片（\(downloadedCount)）")
        }
        .disabled(unavailable || downloadedCount == 0)
        .confirmationDialog("删除服务器源文件？", isPresented: $confirmRemote, titleVisibility: .visible) {
            Button("删除远程视频和图片", role: .destructive) {
                let confirmed = remoteSelection
                let images = remoteImages
                let base = remoteBase
                let connection = remoteConnection
                Task {
                    await store.deleteDownloadedRemote(confirmedVideos: confirmed,
                                                       confirmedImages: images, confirmedBase: base,
                                                       confirmedConnection: connection)
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将核验 \(remoteSelection.count) 个视频和 \(remoteImages.count) 张图片的下载版本及本地副本，再按原版本删除服务器源文件。旧版无版本凭据、同名新版本或本地核验不通过的内容会跳过。大视频核验可能需要数分钟。手机副本保留；服务器删除不可撤销。")
        }

        Text("待下载：视频 \(catalog.pendingCount) 个 · \(byteLabel(catalog.pendingBytes))；图片 \(files.pendingImageCount) 张 · \(byteLabel(files.pendingImageBytes))")
            .font(.footnote)
        if catalog.downloadedCount > store.downloadedVideoSnapshots.count {
            Text("部分旧视频缺少下载版本凭据，可继续本地播放；更新服务器并重新下载后才能清理远程视频。")
                .font(.footnote)
        }
    }
}

@MainActor private struct LocalImageUsage: View {
    @ObservedObject var files: FileLibraryStore

    var body: some View {
        let pictures = files.local.filter { $0.file.isImage }
        Text("本地图片：\(pictures.count) 张 · 占用 \(byteLabel(pictures.reduce(Int64(0)) { $0 + $1.file.size }))")
            .font(.footnote)
    }
}

@MainActor private struct RemoteImagesSection: View {
    @ObservedObject var model: FileLibraryStore
    @ObservedObject var server: ServerState
    @ObservedObject var gate: GateState
    let query: String
    @State private var selected: StoredFile?

    private var images: [LibraryFile] {
        guard model.catalogReady else { return [] }
        return model.catalog.filter { $0.isImage && (query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)) }
    }

    var body: some View {
        Section(header: Text("图片")) {
            if model.loading {
                ProgressView("正在获取服务器图片")
            } else if !model.catalogReady {
                Text(model.message.isEmpty ? "请连接服务器获取图片列表" : model.message)
                    .font(.footnote).foregroundColor(.secondary)
            } else if images.isEmpty {
                Text(query.isEmpty ? "服务器没有图片" : "没有匹配的图片")
                    .foregroundColor(.secondary)
            }
            ForEach(images) { file in
                VStack(alignment: .leading, spacing: 8) {
                    Label(file.name, systemImage: "photo")
                    Text(byteLabel(file.size)).font(.caption).foregroundColor(.secondary)
                    if model.isDownloading(file) {
                        ProgressView(value: model.progress)
                        HStack {
                            Text("下载中 \(Int(model.progress * 100))%").font(.caption)
                            Spacer()
                            if !model.batchLocked || model.downloadingImages {
                                Button("取消下载") { model.cancel() }
                            }
                        }
                    } else if let record = model.localCopy(of: file) {
                        Button("查看图片") { selected = record }
                        if file.version == nil {
                            Text("更新服务端并重新下载后，可同时清理远程图片。")
                                .font(.caption).foregroundColor(.secondary)
                        }
                    } else {
                        if let failure = model.failures[file.name] {
                            Text(failure).font(.caption).foregroundColor(.secondary)
                        }
                        Button(model.failures[file.name] == nil ? "下载图片" : "重新下载") {
                            do { model.download(file, base: try server.base()) }
                            catch { model.show(error) }
                        }
                        .disabled(gate.busy || gate.loading || !model.canStartMediaBatch)
                    }
                }
                .padding(.vertical, 4)
            }
            if model.catalogReady {
                if !model.message.isEmpty && model.activeID == nil {
                    Text(model.message).font(.footnote).foregroundColor(.secondary)
                }
                Text("图片与“文件”页共用下载记录，下载后可离线查看。")
                    .font(.footnote).foregroundColor(.secondary)
            }
        }
        .sheet(item: $selected) { record in
            FileImageViewer(record: record, model: model, gate: gate)
        }
    }
}

@MainActor private struct LocalUsage: View {
    @ObservedObject var library: LibraryState

    var body: some View {
        Text("本地视频：\(library.items.count) 个 · 占用 \(byteLabel(library.bytes))").font(.headline)
    }
}

@MainActor private struct OperationMessage: View {
    @ObservedObject var activity: ActivityState
    var showLocalProgress = false

    var body: some View {
        if showLocalProgress {
            if activity.deletingLocal { ProgressView("正在清理本地视频") }
            if activity.importingLocal { ProgressView("正在导入：\(activity.current)") }
        }
        if !activity.message.isEmpty { Text(activity.message).font(.footnote) }
    }
}

@MainActor private struct RemoteRow: View {
    let store: Store
    @ObservedObject var catalog: CatalogState
    @ObservedObject var files: FileLibraryStore
    @ObservedObject var gate: GateState
    let entry: CatalogEntry

    var body: some View {
        let downloaded = catalog.downloadedNames.contains(entry.filename)
        VStack(alignment: .leading) {
            Text(entry.video.name)
            HStack {
                Text(byteLabel(entry.video.size)).font(.caption)
                Spacer()
                Button(downloaded ? "已下载" : entry.supported ? "下载" : "不支持") {
                    Task { await store.download(entry) }
                }
                .disabled(gate.busy || gate.loading || !files.canStartMediaBatch || !entry.supported || downloaded)
            }
        }
    }
}

@MainActor private struct LocalPage: View {
    let store: Store
    @ObservedObject var library: LibraryState
    @ObservedObject var gate: GateState
    @State private var selected: LocalVideo?
    @State private var deletion: LocalVideo?
    @State private var importing = false

    // Include the existing server-video extensions when a provider gives them
    // a more specific type than public.movie (for example MKV or WebM).
    private var videoTypes: [UTType] {
        [.movie, .video] + Video.extensions.sorted().compactMap { UTType(filenameExtension: $0) }
    }

    var body: some View {
        List {
            Section {
                LocalUsage(library: library)
                Button { importing = true } label: {
                    Label("从文件导入视频", systemImage: "square.and.arrow.down")
                }
                .disabled(gate.busy)
                Text("点击视频即可播放，向左滑动可删除单个视频。支持查看下载内容和导入的视频。")
                    .font(.footnote).foregroundColor(.secondary)
                MarkSummary(marks: store.marks)
                ClearDownloads(store: store, gate: store.gate, isEmpty: library.items.isEmpty)
                OperationMessage(activity: store.activity, showLocalProgress: true)
            }
            Section(header: Text("视频（\(library.items.count)）")) {
                if library.items.isEmpty {
                    Text("还没有本地视频。下载或导入视频后，即可离线观看。")
                        .foregroundColor(.secondary)
                }
                ForEach(library.items) { item in
                    Button { selected = item } label: {
                        HStack {
                            LocalRow(item: item, marks: store.marks)
                            Spacer(minLength: 12)
                            Image(systemName: "play.circle").font(.title2).foregroundColor(.accentColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .disabled(gate.mode == .deleteLocal)
                    .accessibilityLabel("播放 \(item.displayName)")
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        // The destructive operation starts only after confirmation;
                        // avoid List's optimistic removal for a destructive swipe button.
                        Button { deletion = item } label: { Label("删除", systemImage: "trash") }
                            .tint(.red)
                            .disabled(gate.busy)
                            .accessibilityLabel("删除本地视频 \(item.displayName)")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            MarkedDeletionButton(store: store, marks: store.marks, gate: store.gate)
        }
        .navigationTitle("本地视频")
        .task { await store.scan() }
        .refreshable { await store.scan() }
        .sheet(item: $selected) { item in
            LocalPlayer(store: store, item: item).id(item.id)
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: videoTypes) { result in
            switch result {
            case .success(let url): Task { await store.importVideo(url) }
            case .failure(let error): store.show(error)
            }
        }
        .alert("删除本地视频？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { item in
            Button("删除", role: .destructive) { Task { await store.delete(item) } }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("删除本机的“\(item.displayName)”（\(byteLabel(item.size))），服务器和导入来源文件保留。")
        }
    }
}

@MainActor private struct MarkSummary: View {
    @ObservedObject var marks: MarkState

    var body: some View {
        Text("待删除：\(marks.names.count) 个 · \(byteLabel(marks.bytes))").foregroundColor(.orange)
    }
}

@MainActor private struct ClearDownloads: View {
    let store: Store
    @ObservedObject var gate: GateState
    let isEmpty: Bool
    @State private var confirm = false

    var body: some View {
        Button("一键删除全部本地视频", role: .destructive) { confirm = true }
            .disabled(gate.busy || isEmpty)
            .alert("删除全部本地视频？", isPresented: $confirm) {
                Button("删除", role: .destructive) { Task { await store.deleteAll() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除本 App 的下载和导入视频，服务器和导入来源文件保留。")
            }
    }
}

@MainActor private struct LocalRow: View {
    let item: LocalVideo
    @ObservedObject var marks: MarkState


    var body: some View {
        VStack(alignment: .leading) {
            Text(item.displayName).foregroundColor(.primary)
            if marks.names.contains(item.name) {
                Label("待删除", systemImage: "trash").foregroundColor(.orange).font(.caption)
            }
            Text(byteLabel(item.size)).font(.caption)
        }
    }
}

@MainActor private struct MarkedDeletionButton: View {
    let store: Store
    @ObservedObject var marks: MarkState
    @ObservedObject var gate: GateState
    @State private var confirm = false

    var body: some View {
        let disabled = marks.names.isEmpty || gate.busy
        HStack {
            Spacer()
            Button { confirm = true } label: {
                Label("一键删除待删除（\(marks.names.count)）", systemImage: "trash")
                    .font(.subheadline.bold()).padding(12).foregroundColor(.white)
                    .background(disabled ? Color.gray : Color.red).clipShape(Capsule())
            }
            .disabled(disabled)
            .padding(.trailing, 12)
            .confirmationDialog("删除已标记的本地视频？", isPresented: $confirm, titleVisibility: .visible) {
                Button("删除待删除视频", role: .destructive) { Task { await store.deleteMarked() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除 \(marks.names.count) 个已标记视频，其他本地视频不受影响。")
            }
        }
        .padding(.vertical, 6)
    }
}

@MainActor private struct LocalPlayer: View {
    let store: Store
    let item: LocalVideo
    @State private var player: AVPlayer?
    @State private var observation: NSKeyValueObservation?
    @State private var loading = true
    @State private var error = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(item.displayName).font(.headline).lineLimit(2)
                Spacer()
                Button("关闭") { dismiss() }
            }
            .padding()
            ZStack {
                VideoPlayer(player: player)
                if loading { ProgressView("正在读取本地视频").tint(.white) }
                if !error.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle").font(.largeTitle)
                        Text("无法播放此视频").font(.headline)
                        Text(error).font(.footnote).multilineTextAlignment(.center)
                        Text("文件仍保留，可关闭后左滑删除。此版本使用系统播放器，格式和编码需受系统支持。")
                            .font(.footnote).multilineTextAlignment(.center)
                    }
                    .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black)
                }
            }
            HStack {
                Spacer()
                PlayerMarkButton(store: store, item: item, marks: store.marks).padding()
            }
        }
        .background(Color.black).foregroundColor(.white)
        .task {
            do {
                let url = try await store.playbackURL(item)
                guard !Task.isCancelled else { return }
                let movie = AVPlayerItem(url: url)
                let activePlayer = AVPlayer(playerItem: movie)
                player = activePlayer
                observation = movie.observe(\.status, options: [.initial, .new]) { movie, _ in
                    Task { @MainActor in
                        guard player?.currentItem === movie else { return }
                        if movie.status == .readyToPlay { loading = false }
                        if movie.status == .failed {
                            loading = false
                            error = movie.error?.localizedDescription ?? "系统无法解码这个视频文件"
                        }
                    }
                }
                activePlayer.play()
            } catch {
                guard !Task.isCancelled else { return }
                loading = false
                self.error = error.localizedDescription
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime).receive(on: RunLoop.main)) { note in
            guard let movie = note.object as? AVPlayerItem, player?.currentItem === movie else { return }
            loading = false
            error = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
                ?? "播放失败，请关闭后重试"
        }
        .onDisappear {
            observation?.invalidate()
            observation = nil
            player?.pause()
            player?.replaceCurrentItem(with: nil)
            player = nil
        }
    }
}

@MainActor private struct PlayerMarkButton: View {
    let store: Store
    let item: LocalVideo
    @ObservedObject var marks: MarkState

    var body: some View {
        let marked = marks.names.contains(item.name)
        Button { store.toggleMark(item) } label: {
            Label(marked ? "已标记 · 取消待删除" : "待删除", systemImage: marked ? "checkmark.circle.fill" : "trash")
                .padding(12).foregroundColor(.white)
                .background(marked ? Color.orange : Color.gray).clipShape(Capsule())
        }
    }
}
