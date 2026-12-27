import AppKit
import ImageIO
import PDFKit

/// 画面に現れたときに初めて画像を読み込むプレビュー用ページ
final class PreviewImagePage: PDFPage {
    private let url: URL
    private let version: FileVersion
    private let maximumPixelSize: Int
    private let imageRect: CGRect
    private let observer: ((_ pixelSize: CGSize) -> Void)?
    /// 次に表示される可能性が高いページ
    private weak var nextPage: PreviewImagePage?

    init(
        url: URL,
        version: FileVersion,
        header: ImageHeader,
        mode: ImagePageMode,
        maximumPixelSize: Int,
        observer: ((_ pixelSize: CGSize) -> Void)?
    ) {
        self.url = url
        self.version = version
        self.maximumPixelSize = maximumPixelSize
        self.observer = observer
        let (pageSize, imageRect) = ImagePageGeometry.layout(
            pointSize: header.pointSize,
            pixelSize: header.pixelSize,
            mode: mode
        )
        self.imageRect = imageRect
        super.init()
        setPageBounds(CGRect(origin: .zero, size: pageSize))
    }

    private init(copying page: PreviewImagePage) {
        url = page.url
        version = page.version
        maximumPixelSize = page.maximumPixelSize
        imageRect = page.imageRect
        observer = page.observer
        super.init()
        setPageBounds(page.bounds(for: .mediaBox))
    }

    private func setPageBounds(_ bounds: CGRect) {
        setBounds(bounds, for: .mediaBox)
        setBounds(bounds, for: .cropBox)
    }

    /// PDFKitが内部でページを複製しても、画像の読み込み元を失わないようにする
    override func copy(with zone: NSZone? = nil) -> Any {
        PreviewImagePage(copying: self)
    }

    func setNextPage(_ page: PreviewImagePage) {
        nextPage = page
    }

    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        let image = loadImage()
        observer?(image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero)

        context.saveGState()
        context.setFillColor(NSColor.white.cgColor)
        context.fill(bounds(for: .mediaBox))
        if let image {
            context.interpolationQuality = .high
            context.draw(image, in: imageRect)
        }
        context.restoreGState()

        // スクロールしたときに待たせないよう、次のページを先に読み込む
        if let nextPage {
            DispatchQueue.global(qos: .utility).async { nextPage.prefetch() }
        }
    }

    func prefetch() {
        PreviewImageCache.shared.prefetch(version: version, url: url, maximumPixelSize: maximumPixelSize)
    }

    private func loadImage() -> CGImage? {
        PreviewImageCache.shared.image(version: version, url: url, maximumPixelSize: maximumPixelSize)
    }
}

/// 画素を展開せずに得られる画像の寸法
struct ImageHeader: Sendable {
    let pointSize: CGSize
    /// 回転適用後の画素寸法
    let pixelSize: CGSize

    static func read(url: URL) -> ImageHeader? {
        guard let pointSize = ImagePageGeometry.pointSize(of: url),
              pointSize.width > 0, pointSize.height > 0,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return nil
        }
        let isSideways = ((properties[kCGImagePropertyOrientation] as? Int) ?? 1) >= 5
        return ImageHeader(
            pointSize: pointSize,
            pixelSize: isSideways ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
        )
    }
}

/// 縮小済み画像のLRUキャッシュ。描画スレッドから同時に呼ばれる
final class PreviewImageCache: @unchecked Sendable {
    static let shared = PreviewImageCache()
    private static let costLimit = 256 * 1_024 * 1_024

    private struct Key: Hashable {
        let version: FileVersion
        let maximumPixelSize: Int
    }

    /// 同じ画像を複数の描画スレッドが重複して展開しないよう、項目ごとに排他する
    private final class Entry: @unchecked Sendable {
        let lock = NSLock()
        var isLoaded = false
        var image: CGImage?
        // 以下はキャッシュ全体のロックで保護する
        var cost = 0
        var lastAccess = 0
    }

    private let lock = NSLock()
    private var entries: [Key: Entry] = [:]
    private var totalCost = 0
    private var clock = 0
    private var hits = 0
    private var misses = 0

    func image(version: FileVersion, url: URL, maximumPixelSize: Int) -> CGImage? {
        load(version: version, url: url, maximumPixelSize: maximumPixelSize, countsAccess: true)
    }

    func prefetch(version: FileVersion, url: URL, maximumPixelSize: Int) {
        _ = load(version: version, url: url, maximumPixelSize: maximumPixelSize, countsAccess: false)
    }

    private func load(version: FileVersion, url: URL, maximumPixelSize: Int, countsAccess: Bool) -> CGImage? {
        let key = Key(version: version, maximumPixelSize: maximumPixelSize)
        lock.lock()
        clock += 1
        let entry = entries[key] ?? Entry()
        entries[key] = entry
        entry.lastAccess = clock
        lock.unlock()

        entry.lock.lock()
        defer { entry.lock.unlock() }
        let wasLoaded = entry.isLoaded
        if !wasLoaded {
            entry.image = Self.decode(url: url, maximumPixelSize: maximumPixelSize)
            entry.isLoaded = true
        }

        lock.lock()
        defer { lock.unlock() }
        if countsAccess {
            if wasLoaded { hits += 1 } else { misses += 1 }
        }
        if !wasLoaded, entries[key] === entry {
            entry.cost = entry.image.map { $0.bytesPerRow * $0.height } ?? 0
            totalCost += entry.cost
            evictIfNeeded(keeping: entry)
        }
        return entry.image
    }

    private func evictIfNeeded(keeping current: Entry) {
        guard totalCost > Self.costLimit else { return }
        for (key, entry) in entries.sorted(by: { $0.value.lastAccess < $1.value.lastAccess })
        where entry !== current && entry.cost > 0 {
            entries.removeValue(forKey: key)
            totalCost -= entry.cost
            if totalCost <= Self.costLimit { return }
        }
    }

    private static func decode(url: URL, maximumPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maximumPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    func removeAll(resetStatistics: Bool) {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
        totalCost = 0
        if resetStatistics {
            hits = 0
            misses = 0
        }
    }

    var statistics: (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses)
    }
}
