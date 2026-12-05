import ImageIO
import SwiftUI
import UIKit

@MainActor struct FilesPage: View {
    @ObservedObject var server: ServerState
    @ObservedObject var model: FileLibraryStore
    @ObservedObject var gate: GateState
    @Environment(\.scenePhase) private var scenePhase
    @State private var localOnly = false
    @State private var selectedImage: StoredFile?
    @State private var deletion: StoredFile?

    var body: some View {
        List {
            Section {
                Picker("文件位置", selection: $localOnly) {
                    Text("服务器").tag(false)
                    Text("本地").tag(true)
                }
                .pickerStyle(.segmented)
                if !model.message.isEmpty { Text(model.message).font(.footnote) }
            }
            if localOnly {
                Section(header: Text("本地文件（\(model.local.count)）")) {
                    if model.local.isEmpty { Text("下载的图片和其他文件会显示在这里").foregroundColor(.secondary) }
                    ForEach(model.local) { record in localRow(record) }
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
                Section(header: Text("图片与其他文件")) {
                    if model.catalog.isEmpty && !model.loading {
                        Text("没有可下载的文件").foregroundColor(.secondary)
                    }
                    ForEach(model.catalogReady ? model.catalog : []) { file in remoteRow(file) }
                }
            }
        }
        .navigationTitle("文件")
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
            Button("删除", role: .destructive) { Task { _ = await model.remove(record) } }
            Button("取消", role: .cancel) {}
        } message: { record in
            Text("删除本机的“\(record.file.name)”，服务器原文件保留。")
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
                    if !model.batchLocked { Button("取消下载") { model.cancel() } }
                }
            } else if let saved = saved {
                HStack {
                    if file.isImage { Button("查看图片") { selectedImage = saved } }
                    else { Text("已下载").font(.caption).foregroundColor(.secondary) }
                    Spacer()
                    Button(role: .destructive) { deletion = saved } label: {
                        Label("删除", systemImage: "trash")
                    }
                    .disabled(gate.busy || model.batchLocked || model.deletingIDs.contains(saved.id))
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
                    Label("删除", systemImage: "trash")
                }
                .disabled(gate.busy || model.batchLocked || model.deletingIDs.contains(record.id))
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
                    }.disabled(gate.busy || model.batchLocked || model.deletingIDs.contains(record.id))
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
