import ImageIO
import SwiftUI
import UIKit

/// Use a download/installation token here, rather than a name or array offset.
/// Replacing an image must also replace its selection and cached thumbnail.
struct PhotoGalleryItem: Identifiable, Equatable {
    let id: String
    let name: String
}

private struct PhotoGalleryWidth: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// The parent owns scrolling, so its controls and non-image files can scroll
/// with the gallery. Only visible lazy-stack tiles request decoded images.
struct PhotoMasonryGallery: View {
    let items: [PhotoGalleryItem]
    let isSelecting: Bool
    let selectedIDs: Set<String>
    let loadURL: @MainActor (PhotoGalleryItem) async throws -> URL
    let onTap: (PhotoGalleryItem) -> Void
    @State private var availableWidth: CGFloat = 320

    private let spacing: CGFloat = 8
    private var columnCount: Int { max(2, min(5, Int(availableWidth / 180))) }
    private var tileWidth: CGFloat {
        max(1, (availableWidth - CGFloat(columnCount - 1) * spacing) / CGFloat(columnCount))
    }

    private var columns: [[PhotoGalleryItem]] {
        var result = Array(repeating: [PhotoGalleryItem](), count: columnCount)
        // Keep column membership stable as thumbnails arrive. Redistributing
        // visible cells after each decode makes selected images jump columns.
        for (index, item) in items.enumerated() { result[index % columnCount].append(item) }
        return result
    }

    var body: some View {
        HStack(alignment: .top, spacing: spacing) {
            ForEach(Array(columns.enumerated()), id: \.offset) { _, column in
                LazyVStack(spacing: 12) {
                    ForEach(column) { item in
                        PhotoThumbnailTile(item: item, width: tileWidth,
                                           isSelecting: isSelecting,
                                           isSelected: selectedIDs.contains(item.id),
                                           loadURL: loadURL) { onTap(item) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .background(GeometryReader { geometry in
            Color.clear.preference(key: PhotoGalleryWidth.self, value: geometry.size.width)
        })
        .onPreferenceChange(PhotoGalleryWidth.self) { width in
            if width > 0, abs(width - availableWidth) > 0.5 { availableWidth = width }
        }
        .accessibilityIdentifier("filePhotoGallery")
    }
}

private struct PhotoThumbnailTile: View {
    let item: PhotoGalleryItem
    let width: CGFloat
    let isSelecting: Bool
    let isSelected: Bool
    let loadURL: @MainActor (PhotoGalleryItem) async throws -> URL
    let onTap: () -> Void
    @State private var image: UIImage?
    @State private var aspectRatio: CGFloat = 1
    @State private var failed = false

    private var imageHeight: CGFloat { width / max(aspectRatio, 0.01) }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 5) {
                ZStack {
                    Color(uiColor: .secondarySystemGroupedBackground)
                    if let image = image {
                        Image(uiImage: image).resizable().scaledToFit()
                    } else if failed {
                        VStack(spacing: 8) {
                            Image(systemName: "photo.badge.exclamationmark").font(.title2)
                            Text("无法预览").font(.caption)
                        }.foregroundColor(.secondary)
                    } else {
                        ProgressView().accessibilityLabel("正在读取图片")
                    }
                }
                .frame(width: width, height: imageHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10)
                    .stroke(isSelected && isSelecting ? Color.accentColor : Color.clear, lineWidth: 3))
                .overlay(alignment: .topTrailing) {
                    if isSelecting {
                        ZStack {
                            Circle().fill(isSelected ? Color.accentColor : Color.black.opacity(0.25))
                            Circle().stroke(Color.white, lineWidth: 2)
                            if isSelected {
                                Image(systemName: "checkmark").font(.system(size: 13, weight: .bold))
                                    .foregroundColor(.white)
                            }
                        }
                        .frame(width: 25, height: 25)
                        .padding(9)
                        .shadow(color: .black.opacity(0.2), radius: 2, y: 1)
                    }
                }
                Text(item.name).font(.caption).lineLimit(1).foregroundColor(.primary)
            }
            .frame(width: width)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.name)
        .accessibilityValue(isSelecting ? (isSelected ? "已选择" : "未选择") : (failed ? "无法预览" : "图片"))
        .accessibilityHint(isSelecting ? "点按切换选择状态" : "点按查看大图")
        .accessibilityAddTraits(isSelecting && isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("viewFileImage." + item.name)
        .task(id: item.id) {
            failed = false
            if let ratio = PhotoImagePipeline.shared.aspectRatio(for: item.id) { aspectRatio = ratio }
            do {
                let url = try await loadURL(item)
                let decoded = try await PhotoImagePipeline.shared.load(url: url, identity: item.id,
                                                                      maximumPixelSize: 800, cache: true)
                try Task.checkCancellation()
                image = decoded.image
                aspectRatio = decoded.aspectRatio
            } catch {
                if !Task.isCancelled { image = nil; failed = true }
            }
        }
        .onDisappear { image = nil }
    }
}

/// Navigation chrome and deletion are deliberately owned by the app's store
/// adapter; the pager never removes files or changes a download record.
struct PhotoGalleryPager: View {
    let items: [PhotoGalleryItem]
    @Binding var selection: String
    let loadURL: @MainActor (PhotoGalleryItem) async throws -> URL

    var body: some View {
        if items.isEmpty {
            // The parent dismisses after deleting the last image. Do not ask
            // UIPageViewController to page an empty collection during that turn.
            Color.black.accessibilityIdentifier("filePhotoPager")
        } else {
            let current = items.firstIndex(where: { $0.id == selection }) ?? 0
            TabView(selection: $selection) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    PhotoGalleryPage(item: item, shouldLoad: abs(index - current) <= 1,
                                     isCurrent: item.id == selection, loadURL: loadURL)
                        .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .background(Color.black)
            .accessibilityIdentifier("filePhotoPager")
        }
    }
}

private struct PhotoGalleryPage: View {
    let item: PhotoGalleryItem
    let shouldLoad: Bool
    let isCurrent: Bool
    let loadURL: @MainActor (PhotoGalleryItem) async throws -> URL
    @State private var image: UIImage?
    @State private var loadError: String?

    // Adjacent pages need only a smaller preview; only the current page keeps
    // the 2560px image. This avoids three full-size decodes on older iPhones.
    private var maximumPixelSize: Int { isCurrent ? 2560 : 1024 }
    private var requestID: String { item.id + ":" + String(shouldLoad ? maximumPixelSize : 0) }

    var body: some View {
        ZStack {
            Color.black
            if let image = image, shouldLoad {
                PhotoZoomableImage(image: image, identity: item.id, name: item.name, isCurrent: isCurrent)
            } else if let loadError = loadError, shouldLoad {
                VStack(spacing: 12) {
                    Image(systemName: "photo.badge.exclamationmark").font(.largeTitle)
                    Text(loadError).multilineTextAlignment(.center)
                }
                .foregroundColor(.white)
                .padding()
                .accessibilityIdentifier(isCurrent ? "fileImageLoadError" : "")
            } else if shouldLoad {
                ProgressView("正在读取图片…").tint(.white).foregroundColor(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: requestID) {
            guard shouldLoad else { image = nil; loadError = nil; return }
            loadError = nil
            do {
                let url = try await loadURL(item)
                let decoded = try await PhotoImagePipeline.shared.load(url: url, identity: item.id,
                                                                      maximumPixelSize: maximumPixelSize,
                                                                      cache: false)
                try Task.checkCancellation()
                image = decoded.image
            } catch {
                if !Task.isCancelled { image = nil; loadError = error.localizedDescription }
            }
        }
        .onDisappear { image = nil }
    }
}

private struct PhotoZoomableImage: UIViewRepresentable {
    let image: UIImage
    let identity: String
    let name: String
    let isCurrent: Bool

    func makeUIView(context: Context) -> PhotoZoomScrollView { PhotoZoomScrollView() }

    func updateUIView(_ scrollView: PhotoZoomScrollView, context: Context) {
        scrollView.display(image, identity: identity)
        scrollView.picture.isAccessibilityElement = isCurrent
        scrollView.picture.accessibilityLabel = name
        scrollView.picture.accessibilityHint = "双指缩放，双击放大或还原，左右滑动切换图片"
        scrollView.picture.accessibilityIdentifier = isCurrent ? "localImagePreview" : nil
    }
}

private final class PhotoZoomScrollView: UIScrollView, UIScrollViewDelegate {
    let picture = UIImageView()
    private var identity: String?
    private var viewport = CGSize.zero

    init() {
        super.init(frame: .zero)
        backgroundColor = .black
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 5
        bouncesZoom = true
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        picture.contentMode = .scaleAspectFit
        picture.accessibilityTraits = .image
        addSubview(picture)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        panGestureRecognizer.isEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ image: UIImage, identity: String) {
        guard picture.image !== image else { return }
        picture.image = image
        if self.identity != identity {
            self.identity = identity
            viewport = .zero
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0, let image = picture.image else { return }
        if viewport != bounds.size {
            viewport = bounds.size
            setZoomScale(1, animated: false)
            let scale = min(viewport.width / image.size.width, viewport.height / image.size.height)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            picture.frame = CGRect(origin: .zero, size: size)
            contentSize = size
        }
        centerPicture()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        panGestureRecognizer.isEnabled = zoomScale > minimumZoomScale + 0.01
        centerPicture()
    }

    private func centerPicture() {
        let horizontal = max(0, (bounds.width - picture.frame.width) / 2)
        let vertical = max(0, (bounds.height - picture.frame.height) / 2)
        let inset = UIEdgeInsets(top: vertical, left: horizontal, bottom: vertical, right: horizontal)
        if contentInset != inset { contentInset = inset }
        if zoomScale <= minimumZoomScale + 0.01 {
            let offset = CGPoint(x: -horizontal, y: -vertical)
            if contentOffset != offset { contentOffset = offset }
        }
    }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let target = min(maximumZoomScale, 2.5)
            let point = gesture.location(in: picture)
            let size = CGSize(width: bounds.width / target, height: bounds.height / target)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                            width: size.width, height: size.height), animated: true)
        }
    }
}

struct PhotoDecodedImage: @unchecked Sendable {
    let image: UIImage
    var aspectRatio: CGFloat { image.size.width / max(image.size.height, 1) }
}

private struct PhotoImageError: LocalizedError {
    var errorDescription: String? { "无法显示这张图片，文件可能已移走、损坏或格式暂不受支持。你仍可选择并删除它。" }
}

enum PhotoImageDecoder {
    static func decode(_ url: URL, maximumPixelSize: Int) throws -> PhotoDecodedImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { throw PhotoImageError() }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maximumPixelSize, 2560))
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw PhotoImageError()
        }
        return PhotoDecodedImage(image: UIImage(cgImage: thumbnail))
    }
}

/// Cancellation resumes the Swift task immediately, including when its decode
/// operation is still waiting in the bounded queue. A cancelled operation can
/// never resume the continuation a second time or publish an obsolete image.
private final class PhotoImageRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<PhotoDecodedImage, Error>?
    private var continuation: CheckedContinuation<PhotoDecodedImage, Error>?
    private var operation: Operation?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock(); defer { lock.unlock() }
        return cancelled
    }

    func begin(_ continuation: CheckedContinuation<PhotoDecodedImage, Error>) {
        lock.lock()
        let result = self.result
        if result == nil { self.continuation = continuation }
        lock.unlock()
        if let result = result { continuation.resume(with: result) }
    }

    func attach(_ operation: Operation) {
        lock.lock()
        let shouldCancel = cancelled || result != nil
        // Cancellation can happen before withCheckedThrowingContinuation
        // starts. Do not retain an operation that can no longer complete: its
        // closure owns this request and would otherwise form a retain cycle.
        if !shouldCancel { self.operation = operation }
        lock.unlock()
        if shouldCancel { operation.cancel() }
    }

    func finish(_ value: Result<PhotoDecodedImage, Error>) {
        lock.lock()
        guard result == nil else { lock.unlock(); return }
        result = value
        let continuation = self.continuation
        self.continuation = nil
        operation = nil
        lock.unlock()
        continuation?.resume(with: value)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let operation = self.operation
        lock.unlock()
        operation?.cancel()
        finish(.failure(CancellationError()))
    }
}

final class PhotoImagePipeline: @unchecked Sendable {
    static let shared = PhotoImagePipeline()
    private let queue: OperationQueue
    private let thumbnails = NSCache<NSString, UIImage>()
    private let ratios = NSCache<NSString, NSNumber>()
    private var memoryWarning: NSObjectProtocol?

    private init() {
        queue = OperationQueue()
        queue.name = "NiceVideos.PhotoThumbnails"
        queue.qualityOfService = .userInitiated
        queue.maxConcurrentOperationCount = 2
        thumbnails.totalCostLimit = 48 * 1024 * 1024
        thumbnails.countLimit = 96
        ratios.countLimit = 4096
        memoryWarning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                               object: nil, queue: nil) { [weak self] _ in
            self?.thumbnails.removeAllObjects()
            self?.ratios.removeAllObjects()
        }
    }

    deinit {
        if let memoryWarning = memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
    }

    func aspectRatio(for identity: String) -> CGFloat? {
        ratios.object(forKey: identity as NSString).map { CGFloat($0.doubleValue) }
    }

    func load(url: URL, identity: String, maximumPixelSize: Int, cache: Bool) async throws -> PhotoDecodedImage {
        try Task.checkCancellation()
        let request = PhotoImageRequest()
        let decoded: PhotoDecodedImage = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                request.begin(continuation)
                let operation = BlockOperation { [self] in
                    guard !request.isCancelled else { return }
                    let result: Result<PhotoDecodedImage, Error> = Result {
                        try autoreleasepool {
                            // Metadata is read off the main thread, even on cache
                            // hits. An externally replaced file cannot reuse an
                            // old thumbnail with the same download token.
                            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
                            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
                            let key = "\(identity)|\(url.path)|\(maximumPixelSize)|\(attributes[.size] ?? 0)|\(attributes[.systemFileNumber] ?? 0)|\(modified)" as NSString
                            if request.isCancelled { throw CancellationError() }
                            if cache, let image = thumbnails.object(forKey: key) {
                                return PhotoDecodedImage(image: image)
                            }
                            let decoded = try PhotoImageDecoder.decode(url, maximumPixelSize: maximumPixelSize)
                            if request.isCancelled { throw CancellationError() }
                            ratios.setObject(NSNumber(value: Double(decoded.aspectRatio)), forKey: identity as NSString)
                            if cache, let cgImage = decoded.image.cgImage {
                                thumbnails.setObject(decoded.image, forKey: key,
                                                     cost: cgImage.bytesPerRow * cgImage.height)
                            }
                            return decoded
                        }
                    }
                    request.finish(result)
                }
                request.attach(operation)
                queue.addOperation(operation)
            }
        }, onCancel: { request.cancel() })
        try Task.checkCancellation()
        return decoded
    }
}
