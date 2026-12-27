import AppKit
import ImageIO
import PDFKit

/// PDF書き出し処理の進行状況
struct PDFExportProgress: Sendable, Equatable {
    enum Phase: Sendable, Equatable {
        case composing
        case writing
        case completed
    }

    let phase: Phase
    let completedPages: Int
    let totalPages: Int

    /// PDFファイルの書き込みを最後の1作業単位として扱った進捗率
    var fractionCompleted: Double {
        let pageCount = max(totalPages, 0)
        let totalUnitCount = max(pageCount + 1, 1)

        switch phase {
        case .composing:
            return Double(min(max(completedPages, 0), pageCount)) / Double(totalUnitCount)
        case .writing:
            return Double(pageCount) / Double(totalUnitCount)
        case .completed:
            return 1
        }
    }

    /// 進捗ウインドウに表示する説明
    var statusText: String {
        switch phase {
        case .composing where completedPages == 0:
            return "結合の準備中…"
        case .composing:
            return "\(completedPages) / \(totalPages) ページを処理しました"
        case .writing:
            return "PDFファイルを書き込み中…"
        case .completed:
            return "完了しました"
        }
    }

    static func preparing(totalPages: Int) -> PDFExportProgress {
        PDFExportProgress(phase: .composing, completedPages: 0, totalPages: totalPages)
    }
}

/// 複数のSourceItemから1つのPDFDocumentを合成するサービス
enum PDFComposer {

    /// Retina表示でも十分なプレビュー解像度。書き出しには適用しない
    static let previewImageMaximumPixelSize = 2048

    /// プレビューの合成を1本のキューに集約する。書き出しの準備とは互いに待たせない
    private static let previewQueue = DispatchQueue(label: "jp.pdfbinder.preview", qos: .userInitiated)

    /// 読み取り済みの画像寸法。previewQueue上でだけ読み書きする
    private static var headerCache: [FileVersion: ImageHeader] = [:]

    // MARK: - 合成

    /// itemsの順番どおりに原寸品質で連結したPDFDocumentを生成する
    /// - Note: 重い処理なのでバックグラウンドスレッドから呼ぶこと
    static func compose(items: [SourceItem], imagePageMode: ImagePageMode = .original) -> PDFDocument {
        ExportEngine.shared
            .layout(items: items, imagePageMode: imagePageMode, countsAccess: false)
            .flatMap { PDFDocument(data: $0.joined()) } ?? PDFDocument()
    }

    /// 画像を表示時に縮小して読み込むプレビュー用PDFDocumentを生成する
    /// - Parameter previewImageObserver: 画像ページが描画されるたびに、使用した画素寸法を受け取る
    /// - Returns: キャンセルされた場合はnil
    static func composePreview(
        items: [SourceItem],
        imagePageMode: ImagePageMode = .original,
        maximumPixelSize: Int = previewImageMaximumPixelSize,
        cancellationToken: PDFCompositionCancellationToken,
        previewImageObserver: ((_ pixelSize: CGSize) -> Void)? = nil,
        pageProgress: ((_ completedPages: Int, _ totalPages: Int) -> Void)? = nil
    ) -> PDFDocument? {
        previewQueue.sync {
            guard !cancellationToken.isCancelled else { return nil }
            let headers = imageHeaders(for: items, cancellationToken: cancellationToken)
            let document = PDFDocument()
            var previousImagePage: PreviewImagePage?
            var completedPages = 0
            let totalPages = items.reduce(0) { $0 + $1.pageCount }

            func advance(by count: Int) {
                completedPages = min(completedPages + count, totalPages)
                pageProgress?(completedPages, totalPages)
            }

            for (index, item) in items.enumerated() {
                guard !cancellationToken.isCancelled else { return nil }
                switch item.kind {
                case .pdf:
                    guard appendPages(
                        of: item.url,
                        kind: .pdf,
                        expectedPageCount: item.pageCount,
                        imagePageMode: imagePageMode,
                        to: document,
                        cancellationToken: cancellationToken,
                        advance: advance
                    ) else {
                        return nil
                    }
                case .image:
                    if let (version, header) = headers[index] {
                        let page = PreviewImagePage(
                            url: item.url,
                            version: version,
                            header: header,
                            mode: imagePageMode,
                            maximumPixelSize: maximumPixelSize,
                            observer: previewImageObserver
                        )
                        previousImagePage?.setNextPage(page)
                        previousImagePage = page
                        document.insert(page, at: document.pageCount)
                    }
                    advance(by: 1)
                }
            }
            return cancellationToken.isCancelled ? nil : document
        }
    }

    /// 画像の寸法だけを並列に読み取る
    private static func imageHeaders(
        for items: [SourceItem],
        cancellationToken: PDFCompositionCancellationToken
    ) -> [(FileVersion, ImageHeader)?] {
        let known = headerCache
        var headers = [(FileVersion, ImageHeader)?](repeating: nil, count: items.count)
        headers.withUnsafeMutableBufferPointer { buffer in
            let output = UncheckedBox(buffer)
            DispatchQueue.concurrentPerform(iterations: items.count) { index in
                guard items[index].kind == .image, !cancellationToken.isCancelled,
                      let version = FileVersion(url: items[index].url) else {
                    return
                }
                let header = known[version] ?? autoreleasepool { ImageHeader.read(url: items[index].url) }
                output.value[index] = header.map { (version, $0) }
            }
        }
        for case let (version, header)? in headers { headerCache[version] = header }
        return headers
    }

    // MARK: - 書き出し

    /// 原寸品質の完成PDFを事前準備する
    /// - Returns: 準備済み、または新たに準備できた場合はtrue
    static func prepareExportCache(
        items: [SourceItem],
        imagePageMode: ImagePageMode = .original,
        cancellationToken: PDFCompositionCancellationToken
    ) -> Bool {
        ExportEngine.shared.prepare(
            items: items,
            imagePageMode: imagePageMode,
            cancellationToken: cancellationToken
        )
    }

    /// 合成したPDFを指定URLへ書き出す。準備済みの部品があれば再利用する
    /// - Returns: 書き出しに成功したらtrue
    static func export(
        items: [SourceItem],
        imagePageMode: ImagePageMode = .original,
        to url: URL,
        progress: (@Sendable (PDFExportProgress) -> Void)? = nil
    ) -> Bool {
        let totalPages = items.reduce(0) { $0 + $1.pageCount }
        progress?(.preparing(totalPages: totalPages))

        guard let layout = ExportEngine.shared.layout(
            items: items,
            imagePageMode: imagePageMode,
            pageProgress: { completedPages, _ in
                progress?(
                    PDFExportProgress(
                        phase: .composing,
                        completedPages: completedPages,
                        totalPages: totalPages
                    )
                )
            }
        ) else {
            return false
        }

        progress?(PDFExportProgress(phase: .writing, completedPages: totalPages, totalPages: totalPages))
        guard layout.write(to: url) else { return false }
        progress?(PDFExportProgress(phase: .completed, completedPages: totalPages, totalPages: totalPages))
        return true
    }

    // MARK: - PDFKitによる結合

    /// すべてのファイルをPDFKitだけで結合する。高速な方式で扱えない場合に使う
    static func composeWithPDFKit(items: [SourceItem], imagePageMode: ImagePageMode) -> PDFDocument? {
        let document = PDFDocument()
        for item in items {
            _ = appendPages(
                of: item.url,
                kind: item.kind,
                expectedPageCount: item.pageCount,
                imagePageMode: imagePageMode,
                to: document,
                cancellationToken: nil,
                advance: { _ in }
            )
        }
        return document
    }

    /// 1ファイルのページをdocumentの末尾へ追加する
    /// - Returns: キャンセルされた場合はfalse
    static func appendPages(
        of url: URL,
        kind: SourceKind,
        expectedPageCount: Int,
        imagePageMode: ImagePageMode,
        to document: PDFDocument,
        cancellationToken: PDFCompositionCancellationToken?,
        advance: (Int) -> Void
    ) -> Bool {
        switch kind {
        case .pdf:
            guard let source = PDFDocument(url: url) else {
                advance(expectedPageCount)
                return true
            }
            for pageIndex in 0..<source.pageCount {
                guard cancellationToken?.isCancelled != true else { return false }
                // 元ドキュメントに属するページはコピーしてから挿入する
                if let copied = source.page(at: pageIndex)?.copy() as? PDFPage {
                    document.insert(copied, at: document.pageCount)
                }
                advance(1)
            }
            if source.pageCount < expectedPageCount {
                advance(expectedPageCount - source.pageCount)
            }

        case .image:
            if let page = drawnImagePage(url: url, mode: imagePageMode) {
                document.insert(page, at: document.pageCount)
            }
            advance(1)
        }
        return cancellationToken?.isCancelled != true
    }

    // MARK: - 画像ページ

    /// 画像を描画して原寸品質のページを生成する
    private static func drawnImagePage(url: URL, mode: ImagePageMode) -> PDFPage? {
        guard let image = NSImage(contentsOf: url) else { return nil }

        var proposedRect = CGRect(origin: .zero, size: image.size)
        guard let cgImage = image.cgImage(
            forProposedRect: &proposedRect,
            context: nil,
            hints: nil
        ) else {
            return nil
        }

        let (pageSize, imageRect) = ImagePageGeometry.layout(
            pointSize: image.size,
            pixelSize: CGSize(width: cgImage.width, height: cgImage.height),
            mode: mode
        )
        guard let data = renderedPageData(from: cgImage, pageSize: pageSize, imageRect: imageRect) else {
            return nil
        }
        return page(from: data)
    }

    /// 指定したページサイズへ画像を描画し、1ページPDFのDataを生成する
    private static func renderedPageData(from image: CGImage, pageSize: CGSize, imageRect: CGRect) -> Data? {
        guard pageSize.width > 0, pageSize.height > 0 else { return nil }

        var mediaBox = CGRect(origin: .zero, size: pageSize)
        let data = NSMutableData()
        guard let consumer = CGDataConsumer(data: data as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &mediaBox, nil) else {
            return nil
        }

        context.beginPDFPage(nil)
        context.setFillColor(NSColor.white.cgColor)
        context.fill(mediaBox)
        context.interpolationQuality = .high
        context.draw(image, in: imageRect)
        context.endPDFPage()
        context.closePDF()
        return data as Data
    }

    /// 1ページPDFのDataから独立したPDFPageを生成する
    private static func page(from data: Data) -> PDFPage? {
        guard let document = PDFDocument(data: data),
              let sourcePage = document.page(at: 0) else {
            return nil
        }
        return sourcePage.copy() as? PDFPage
    }

    // MARK: - キャッシュ

    /// アプリ操作を止めずにキャッシュを破棄する
    static func clearCaches() {
        previewQueue.async { headerCache.removeAll() }
        PreviewImageCache.shared.removeAll(resetStatistics: false)
        ExportEngine.shared.clear()
    }

    /// テスト用にキャッシュと統計を同期的に初期化する
    static func resetCachesForTesting() {
        PreviewImageCache.shared.removeAll(resetStatistics: true)
        ExportEngine.shared.resetForTesting()
    }

    /// キャッシュ統計を取得する
    static func cacheStatistics() -> PDFComposerCacheStatistics {
        let preview = PreviewImageCache.shared.statistics
        let export = ExportEngine.shared.statistics
        return PDFComposerCacheStatistics(
            previewHits: preview.hits,
            previewMisses: preview.misses,
            exportHits: export.hits,
            exportMisses: export.misses
        )
    }
}
