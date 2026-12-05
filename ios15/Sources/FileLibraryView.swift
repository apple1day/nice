import ImageIO
import SwiftUI
import UIKit

private enum LibraryFileFilter: String, CaseIterable, Identifiable {
    case all = "全部", images = "图片", other = "其他文件"
    var id: String { rawValue }
    func includes(_ file: LibraryFile) -> Bool {
        self == .all || (self == .images ? file.isImage : !file.isImage)
    }
}

@MainActor struct FilesPage: View {
    @ObservedObject var server: ServerState
    @ObservedObject var model: FileLibraryStore
    @ObservedObject var gate: GateState
    @Environment(\.scenePhase) private var scenePhase
    @State private var localOnly = false
    @State private var filter = LibraryFileFilter.all
    @State private var query = ""
    @State private var selectedImage: StoredFile?
    @State private var deletion: StoredFile?
    @State private var remoteDeletion: RemoteImageDeletionPlan?

    private func matches(_ file: LibraryFile) -> Bool {
        filter.includes(file) && (query.isEmpty || file.name.localizedCaseInsensitiveContains(query))
    }
    private var visibleRemote: [LibraryFile] { model.catalogReady ? model.catalog.filter(matches) : [] }
    private var visibleLocal: [StoredFile] { model.local.filter { matches($0.file) } }
    private var pendingImages: [LibraryFile] {
        visibleRemote.filter { $0.isImage && model.localCopy(of: $0) == nil }
    }
    private var remoteDeleteCount: Int { model.remoteDeletionPlan(for: visibleRemote)?.records.count ?? 0 }

    var body: some View {
        List {
            Section {
                Picker("文件位置", selection: $localOnly) {
                    Text("服务器").tag(false)
                    Text("本地").tag(true)
                }
                .pickerStyle(.segmented)
                Picker("文件类型", selection: $filter) {
                    ForEach(LibraryFileFilter.allCases) { item in Text(item.rawValue).tag(item) }
                }
                .pickerStyle(.segmented)
                if !model.message.isEmpty { Text(model.message).font(.footnote) }
                if !model.remoteNotice.isEmpty { Text(model.remoteNotice).font(.footnote) }
                if model.downloadingImages {
                    ProgressView(value: Double(model.batchProcessed), total: Double(model.batchTotal))
                    Text("图片已处理 \(model.batchProcessed)/\(model.batchTotal)，失败 \(model.batchFailed) 张")
                        .font(.footnote)
                    Button("停止后续图片下载") { model.stopQueuedImages() }
                }
                if model.deletingRemote { ProgressView("正在删除远程图片") }
            }
            if localOnly {
                Section(header: Text("本地文件（\(visibleLocal.count)）")) {
                    if visibleLocal.isEmpty { Text("暂无符合筛选的本地文件").foregroundColor(.secondary) }
                    ForEach(visibleLocal) { record in localRow(record) }
                }
            } else {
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
        .navigationTitle("图片与文件")
        .searchable(text: $query, prompt: "搜索文件名")
        .buttonStyle(.borderless)
        .task {
            await model.scan()
        }
        .refreshable {
            if localOnly { await model.scan() } else { await refresh() }
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { Task { await model.scan() } }
        }
        .sheet(item: $selectedImage) { record in
            FileImageViewer(record: record, model: model, gate: gate)
        }
        .alert("删除本地文件？", isPresented: Binding(
            get: { deletion != nil }, set: { if !$0 { deletion = nil } }
        ), presenting: deletion) { record in
            Button("删除本地文件", role: .destructive) { Task { _ = await model.remove(record) } }
            Button("取消", role: .cancel) {}
        } message: { record in
            Text("删除本机的“\(record.file.name)”，服务器原文件保留。")
        }
        .confirmationDialog("删除服务器原图？", isPresented: Binding(
            get: { remoteDeletion != nil }, set: { if !$0 { remoteDeletion = nil } }
        ), titleVisibility: .visible, presenting: remoteDeletion) { plan in
            Button("删除 \(plan.records.count) 张远程图片", role: .destructive) {
                Task { await model.deleteRemote(plan) }
            }
            Button("取消", role: .cancel) {}
        } message: { plan in
            Text("服务器：\(plan.server)\n仅删除本次确认的 \(plan.records.count) 张图片。服务器原图将被移除，本地副本保留。")
        }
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
                    if !model.batchLocked || model.downloadingImages {
                        Button("取消下载") { model.cancel() }
                    }
                }
            } else if let saved = saved {
                HStack {
                    if file.isImage { Button("查看图片") { selectedImage = saved } }
                    else { Text("已下载").font(.caption).foregroundColor(.secondary) }
                    Spacer()
                    Button(role: .destructive) { deletion = saved } label: {
                        Label("删除本地", systemImage: "trash")
                    }
                    .disabled(gate.busy || model.busy)
                }
                if file.isImage, file.version != nil {
                    Button(role: .destructive) {
                        remoteDeletion = model.remoteDeletionPlan(for: [file])
                    } label: { Label("删除远程图片", systemImage: "externaldrive.badge.minus") }
                    .disabled(gate.busy || gate.loading || !model.canStartMediaBatch)
                }
            } else {
                if let failure = model.failures[file.name] {
                    Text(failure).font(.caption).foregroundColor(.secondary)
                }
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
            Label(record.file.name, systemImage: record.file.isImage ? "photo" : "doc")
            Text(details(record.file)).font(.caption).foregroundColor(.secondary)
            Text("来源：\(record.server)").font(.caption2).foregroundColor(.secondary)
            HStack {
                if record.file.isImage { Button("查看图片") { selectedImage = record } }
                else { Text("文件已保存，不提供预览").font(.caption).foregroundColor(.secondary) }
                Spacer()
                Button(role: .destructive) { deletion = record } label: {
                    Label("删除本地", systemImage: "trash")
                }
                .disabled(gate.busy || model.busy)
            }
        }
        .padding(.vertical, 4)
    }

    private func details(_ file: LibraryFile) -> String {
        let bytes = ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file)
        let type = file.isImage ? "图片" : "文件"
        return "\(type) · \(bytes) · \(file.contentType)"
    }
}

private struct DecodedFileImage: @unchecked Sendable { let image: UIImage }

private enum FileImageDecoder {
    static func decode(_ url: URL) throws -> DecodedFileImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else {
            throw FileFailure(message: "此图片无法查看，文件仍已保存")
        }
        // Bound decoded memory on older iPhones; GIFs display their first frame.
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw FileFailure(message: "此图片格式暂无法查看，文件仍已保存")
        }
        return DecodedFileImage(image: UIImage(cgImage: image))
    }
}

@MainActor struct FileImageViewer: View {
    let record: StoredFile
    @ObservedObject var model: FileLibraryStore
    @ObservedObject var gate: GateState
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var error = ""
    @State private var loading = true
    @State private var confirmingDeletion = false

    var body: some View {
        NavigationView {
            Group {
                if let image = image {
                    Image(uiImage: image).resizable().scaledToFit()
                        .accessibilityLabel(record.file.name)
                } else if loading {
                    ProgressView("正在读取图片")
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "photo").font(.largeTitle)
                        Text(error).multilineTextAlignment(.center)
                    }.padding()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(record.file.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(role: .destructive) { confirmingDeletion = true } label: {
                        Label("删除", systemImage: "trash")
                    }.disabled(gate.busy || model.busy)
                }
            }
            .alert("删除本地图片？", isPresented: $confirmingDeletion) {
                Button("删除", role: .destructive) {
                    Task {
                        if await model.remove(record) { dismiss() }
                        else { error = model.message; image = nil }
                    }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("删除本机的“\(record.file.name)”，服务器原文件保留。")
            }
            .task {
                do {
                    let url = try await model.imageURL(record)
                    let decoded = try await Task.detached(priority: .userInitiated) {
                        try FileImageDecoder.decode(url)
                    }.value
                    guard !Task.isCancelled else { return }
                    image = decoded.image
                } catch {
                    self.error = error.localizedDescription
                }
                loading = false
            }
        }
        .navigationViewStyle(.stack)
    }
}
