import AppKit
import ImageIO
import PDFKit

/// 完成PDFの部品を作って保持し、書き出し要求に応じて組み立てる
///
/// 部品はファイル単位で保持するため、並べ替えや追加の後も変わった分だけを作り直せばよい。
final class ExportEngine: @unchecked Sendable {
    static let shared = ExportEngine()

    typealias PageProgress = (_ completedPages: Int, _ totalPages: Int) -> Void

    /// メモリ上に置く圧縮済み画像の上限。超えた分は一時ファイルへ退避する
    private static let memoryLimit = 256 * 1_024 * 1_024
    /// 事前準備の対象にする入力の上限
    private static let preparationInputLimit = 512 * 1_024 * 1_024
    /// 同時に展開する画素のメモリ量の上限
    private static let decodeBudget = min(1 << 30, Int(ProcessInfo.processInfo.physicalMemory / 8))

    /// 部品の作成を1件ずつに制限するキュー
    private let queue = DispatchQueue(label: "jp.pdfbinder.export")

    /// 画像1件の変換結果
    private enum ImageResult {
        case embedded(EmbeddedImage)
        /// 直接は埋め込めないため、従来どおり描画してPDFKitに結合させる
        case needsDrawing
    }

    /// PDFKitに結合させる1件
    private struct BaseEntry: Hashable {
        let version: FileVersion
        let kind: SourceKind
        /// 描画が必要な画像のときだけ、ページ寸法に影響する
        let imagePageMode: ImagePageMode?
    }

    private struct BaseCache {
        let entries: [BaseEntry]
        let base: PDFKitBase
        /// 項目ごとの、base内でのページ範囲
        let ranges: [Range<Int>]
    }

    private struct LayoutKey: Equatable {
        let versions: [FileVersion?]
        let imagePageMode: ImagePageMode
    }

    // 以下の状態はすべてqueue上でだけ読み書きする
    private var images: [FileVersion: ImageResult] = [:]
    /// 最後に確認できたファイルの状態。準備後に移動・削除されても部品を使えるようにする
    private var knownVersions: [String: FileVersion] = [:]
    private var imageMemory = 0
    private var baseCache: BaseCache?
    private var layoutCache: (key: LayoutKey, layout: PDFLayout)?
    private var hits = 0
    private var misses = 0

    // MARK: - 公開する操作

    /// 書き出しに必要な部品をあらかじめ作る
    func prepare(
        items: [SourceItem],
        imagePageMode: ImagePageMode,
        cancellationToken: PDFCompositionCancellationToken
    ) -> Bool {
        queue.sync {
            let key = layoutKey(items: items, imagePageMode: imagePageMode)
            if layoutCache?.key == key { return true }
            let inputByteCount = items.reduce(0) { $0 + max($1.fileSize, 0) }
            guard !items.isEmpty, inputByteCount <= Self.preparationInputLimit else { return false }
            return makeLayout(
                items: items,
                key: key,
                cancellationToken: cancellationToken,
                pageProgress: nil
            ) != nil
        }
    }

    /// 完成PDFを組み立てる。ページが1つもなければnil
    func layout(
        items: [SourceItem],
        imagePageMode: ImagePageMode,
        countsAccess: Bool = true,
        pageProgress: PageProgress? = nil
    ) -> PDFLayout? {
        queue.sync {
            let key = layoutKey(items: items, imagePageMode: imagePageMode)
            if let cached = layoutCache, cached.key == key {
                if countsAccess { hits += 1 }
                return cached.layout
            }
            if countsAccess { misses += 1 }
            return makeLayout(items: items, key: key, cancellationToken: nil, pageProgress: pageProgress)
        }
    }

    func removeAll(resetStatistics: Bool) {
        images.removeAll()
        knownVersions.removeAll()
        imageMemory = 0
        baseCache = nil
        layoutCache = nil
        if resetStatistics {
            hits = 0
            misses = 0
        }
    }

    /// 操作を待たせずに部品を破棄する
    func clear() {
        queue.async { self.removeAll(resetStatistics: false) }
    }

    func resetForTesting() {
        queue.sync { removeAll(resetStatistics: true) }
    }

    var statistics: (hits: Int, misses: Int) {
        queue.sync { (hits, misses) }
    }

    // MARK: - 組み立て

    /// ファイルが後から変更された場合も検出できるよう、毎回ディスク上の状態を確認する
    private func layoutKey(items: [SourceItem], imagePageMode: ImagePageMode) -> LayoutKey {
        let versions = items.map { item -> FileVersion? in
            guard let version = FileVersion(url: item.url) else { return knownVersions[item.url.path] }
            knownVersions[item.url.path] = version
            return version
        }
        return LayoutKey(versions: versions, imagePageMode: imagePageMode)
    }

    private func makeLayout(
        items: [SourceItem],
        key: LayoutKey,
        cancellationToken: PDFCompositionCancellationToken?,
        pageProgress: PageProgress?
    ) -> PDFLayout? {
        let progress = ProgressCounter(
            totalPages: items.reduce(0) { $0 + $1.pageCount },
            handler: pageProgress
        )
        let sources = zip(items, key.versions).compactMap { item, version in
            version.map { Source(url: item.url, kind: item.kind, pageCount: item.pageCount, version: $0) }
        }

        guard embedImages(in: sources, progress: progress, cancellationToken: cancellationToken) else { return nil }

        // PDFと、直接は埋め込めなかった画像だけをPDFKitで結合する
        let baseSources = sources.filter { source in
            if source.kind == .pdf { return true }
            if case .needsDrawing = images[source.version] { return true }
            return false
        }
        var base: BaseCache?
        if !baseSources.isEmpty {
            guard cancellationToken?.isCancelled != true else { return nil }
            switch makeBase(
                sources: baseSources,
                imagePageMode: key.imagePageMode,
                progress: progress,
                cancellationToken: cancellationToken
            ) {
            case let .success(result):
                base = result
            case .failure(.cancelled):
                return nil
            case .failure(.unsupported):
                // 想定外の構造なら、全体を従来の方式で結合する
                guard let document = PDFComposer.composeWithPDFKit(items: items, imagePageMode: key.imagePageMode),
                      document.pageCount > 0, let data = document.dataRepresentation() else {
                    return nil
                }
                return store(PDFLayout(segments: [Self.movedIfLarge(data)]), for: key)
            }
        }
        guard cancellationToken?.isCancelled != true else { return nil }

        var rangesByEntry: [BaseEntry: [Range<Int>]] = [:]
        if let base {
            for (entry, range) in zip(base.entries, base.ranges).reversed() {
                rangesByEntry[entry, default: []].append(range)
            }
        }
        var pages: [PDFAssembler.Page] = []
        for source in sources {
            if source.kind == .image, case let .embedded(image) = images[source.version] {
                pages.append(.image(image))
            } else if let range = rangesByEntry[source.baseEntry(mode: key.imagePageMode)]?.popLast() {
                pages.append(contentsOf: range.map(PDFAssembler.Page.base))
            }
        }
        guard !pages.isEmpty else { return nil }
        let layout = PDFAssembler.assemble(pages: pages, base: base?.base, imagePageMode: key.imagePageMode)
        removeUnusedImages(keeping: Set(sources.map(\.version)))
        return store(layout, for: key)
    }

    private func store(_ layout: PDFLayout, for key: LayoutKey) -> PDFLayout {
        layoutCache = (key, layout)
        return layout
    }

    /// 大きなデータは、メモリに残し続けないよう一時ファイルへ移す
    private static func movedIfLarge(_ data: Data) -> Data {
        data.count > memoryLimit ? TemporaryMapping.data(moving: [data]) ?? data : data
    }

    private struct Source {
        let url: URL
        let kind: SourceKind
        let pageCount: Int
        let version: FileVersion

        func baseEntry(mode: ImagePageMode) -> BaseEntry {
            BaseEntry(version: version, kind: kind, imagePageMode: kind == .image ? mode : nil)
        }
    }

    // MARK: - 画像

    /// 未変換の画像を並列に変換する
    /// - Returns: キャンセルされた場合はfalse
    private func embedImages(
        in sources: [Source],
        progress: ProgressCounter,
        cancellationToken: PDFCompositionCancellationToken?
    ) -> Bool {
        var seen = Set<FileVersion>()
        var targets: [Source] = []
        var readyPageCount = 0
        for source in sources where source.kind == .image {
            if case .needsDrawing = images[source.version] {
                continue
            } else if images[source.version] != nil || !seen.insert(source.version).inserted {
                readyPageCount += 1
            } else {
                targets.append(source)
            }
        }
        progress.advance(by: readyPageCount)
        guard !targets.isEmpty else { return cancellationToken?.isCancelled != true }

        let budget = MemoryBudget(limit: Self.decodeBudget)
        let resultLock = NSLock()
        let work = UncheckedBox(targets)
        DispatchQueue.concurrentPerform(iterations: targets.count) { index in
            guard cancellationToken?.isCancelled != true else { return }
            let source = work.value[index]
            let cost = Self.decodingCost(of: source.url)
            budget.acquire(cost)
            defer { budget.release(cost) }
            guard cancellationToken?.isCancelled != true else { return }

            var image = autoreleasepool { ImageEmbedder.embed(url: source.url) }
            resultLock.lock()
            let exceedsLimit = imageMemory + (image?.memoryCost ?? 0) > Self.memoryLimit
            if !exceedsLimit { imageMemory += image?.memoryCost ?? 0 }
            resultLock.unlock()
            if exceedsLimit { image = image?.movedToTemporaryFile() }

            resultLock.lock()
            images[source.version] = image.map(ImageResult.embedded) ?? .needsDrawing
            resultLock.unlock()
            if image != nil { progress.advance(by: 1) }
        }
        return cancellationToken?.isCancelled != true
    }

    /// 展開と圧縮に使うメモリ量の見積もり。無変換で埋め込むJPEGは数えない
    private static func decodingCost(of url: URL) -> Int {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceGetType(source) as String? != "public.jpeg",
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            return 0
        }
        // HDR写真は16bitで展開されるため、多めに見積もる
        return width * height * 16
    }

    /// 上限を超えて保持しているときだけ、使われていない画像を手放す
    private func removeUnusedImages(keeping versions: Set<FileVersion>) {
        guard imageMemory > Self.memoryLimit / 2 || images.count > versions.count + 500 else { return }
        for (version, result) in images where !versions.contains(version) {
            if case let .embedded(image) = result { imageMemory -= image.memoryCost }
            images.removeValue(forKey: version)
        }
    }

    // MARK: - PDFKitによる結合

    private enum BaseError: Error {
        case cancelled
        case unsupported
    }

    private func makeBase(
        sources: [Source],
        imagePageMode: ImagePageMode,
        progress: ProgressCounter,
        cancellationToken: PDFCompositionCancellationToken?
    ) -> Result<BaseCache, BaseError> {
        // ページ順は組み立て時に決めるため、ここでは並びをそろえて並べ替え後も再利用する
        let ordered = sources
            .map { (source: $0, entry: $0.baseEntry(mode: imagePageMode)) }
            .sorted { $0.source.version.path < $1.source.version.path }
        let entries = ordered.map(\.entry)
        if let baseCache, baseCache.entries == entries {
            progress.advance(by: sources.reduce(0) { $0 + $1.pageCount })
            return .success(baseCache)
        }
        baseCache = nil

        return autoreleasepool {
            let document = PDFDocument()
            var ranges: [Range<Int>] = []
            for (source, _) in ordered {
                let start = document.pageCount
                guard PDFComposer.appendPages(
                    of: source.url,
                    kind: source.kind,
                    expectedPageCount: source.pageCount,
                    imagePageMode: imagePageMode,
                    to: document,
                    cancellationToken: cancellationToken,
                    advance: progress.advance
                ) else {
                    return .failure(.cancelled)
                }
                ranges.append(start..<document.pageCount)
            }
            // 読めるページが1つもない場合は、空の結果として扱う
            guard document.pageCount > 0 else { return .failure(.unsupported) }
            guard let data = document.dataRepresentation(),
                  let base = PDFKitBase(data: data, expectedPageCount: document.pageCount)?
                    .replacingBody(Self.movedIfLarge) else {
                return .failure(.unsupported)
            }
            let cache = BaseCache(entries: entries, base: base, ranges: ranges)
            baseCache = cache
            return .success(cache)
        }
    }
}

/// 並列処理の進捗を、必ず増加する順序で通知する
private final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private let totalPages: Int
    private let handler: ExportEngine.PageProgress?
    private var completedPages = 0

    init(totalPages: Int, handler: ExportEngine.PageProgress?) {
        self.totalPages = totalPages
        self.handler = handler
    }

    func advance(by count: Int) {
        guard let handler, count > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        completedPages = min(completedPages + count, totalPages)
        handler(completedPages, totalPages)
    }
}

/// 同時に使うメモリ量を制限する
private final class MemoryBudget: @unchecked Sendable {
    private let condition = NSCondition()
    private let limit: Int
    private var used = 0

    init(limit: Int) {
        self.limit = limit
    }

    /// 上限を超える1件は、ほかの処理がないときに単独で実行する
    func acquire(_ amount: Int) {
        condition.lock()
        while used > 0, used + amount > limit { condition.wait() }
        used += amount
        condition.unlock()
    }

    func release(_ amount: Int) {
        condition.lock()
        used -= amount
        condition.broadcast()
        condition.unlock()
    }
}

extension EmbeddedImage {
    /// 圧縮済みデータを一時ファイルへ移し、メモリマップで参照する
    ///
    /// ファイルは開いた直後に削除するため、参照がなくなれば領域も自動的に解放される。
    func movedToTemporaryFile() -> EmbeddedImage {
        guard memoryCost > 0,
              let moved = Self.moveToTemporaryFile(stream) else {
            return self
        }
        var movedAlpha: Stream?
        if let alphaStream {
            guard let result = Self.moveToTemporaryFile(alphaStream) else { return self }
            movedAlpha = result
        }
        return EmbeddedImage(
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            orientation: orientation,
            pointSize: pointSize,
            colorSpace: colorSpace,
            stream: moved,
            alphaStream: movedAlpha,
            source: source,
            memoryCost: 0
        )
    }

    private static func moveToTemporaryFile(_ stream: Stream) -> Stream? {
        TemporaryMapping.data(moving: stream.chunks).map {
            Stream(attributes: stream.attributes, chunks: [$0])
        }
    }
}

/// 大きなデータをメモリに置き続けないための一時ファイル
enum TemporaryMapping {
    /// 一時ファイルへ書き出し、メモリマップしたデータを返す。失敗した場合はnil
    static func data(moving chunks: [Data]) -> Data? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDFBinder-\(UUID().uuidString)")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        guard descriptor >= 0 else { return nil }
        unlink(url.path)
        defer { close(descriptor) }

        let byteCount = chunks.reduce(0) { $0 + $1.count }
        guard byteCount > 0,
              chunks.allSatisfy({ PDFLayout.writeAll($0, to: descriptor) }),
              let address = mmap(nil, byteCount, PROT_READ, MAP_PRIVATE, descriptor, 0),
              address != MAP_FAILED else {
            return nil
        }
        return Data(bytesNoCopy: address, count: byteCount, deallocator: .unmap)
    }
}
