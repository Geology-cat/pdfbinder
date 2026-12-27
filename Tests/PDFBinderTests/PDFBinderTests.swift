import AppKit
import Combine
import PDFKit
import Sparkle
import XCTest
@testable import PDFBinder

final class PDFBinderTests: XCTestCase {
    private var temporaryDirectory: URL!

    override func setUpWithError() throws {
        PDFComposer.resetCachesForTesting()
        temporaryDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PDFBinderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryDirectory,
            withIntermediateDirectories: true
        )
    }

    override func tearDownWithError() throws {
        PDFComposer.resetCachesForTesting()
        if let temporaryDirectory {
            try? FileManager.default.removeItem(at: temporaryDirectory)
        }
    }

    func test名前の自然順ソート() throws {
        let ten = try makeImageFile(name: "10.png", size: CGSize(width: 100, height: 100))
        let two = try makeImageFile(name: "2.png", size: CGSize(width: 100, height: 100))
        let one = try makeImageFile(name: "1.png", size: CGSize(width: 100, height: 100))
        let items = try [ten, two, one].map { try XCTUnwrap(SourceItem.make(from: $0)) }

        XCTAssertEqual(
            SortOption.nameAscending.sorted(items).map(\.fileName),
            ["1.png", "2.png", "10.png"]
        )
    }

    @MainActor
    func test複数ファイル追加時は名前昇順になる() throws {
        let ten = try makeImageFile(name: "10.png", size: CGSize(width: 100, height: 100))
        let two = try makeImageFile(name: "2.png", size: CGSize(width: 100, height: 100))
        let one = try makeImageFile(name: "1.png", size: CGSize(width: 100, height: 100))
        let viewModel = MergeListViewModel()

        viewModel.addFiles(urls: [ten, two, one])

        XCTAssertEqual(viewModel.items.map(\.fileName), ["1.png", "2.png", "10.png"])
        viewModel.clearAll()
    }

    @MainActor
    func testソート順の選択状態が並び替え操作に追従する() throws {
        let one = try makeImageFile(name: "1.png", size: CGSize(width: 100, height: 100))
        let two = try makeImageFile(name: "2.png", size: CGSize(width: 100, height: 100))
        let viewModel = MergeListViewModel()

        viewModel.addFiles(urls: [one, two])
        XCTAssertEqual(viewModel.selectedSortOption, .nameAscending)

        viewModel.sort(by: .nameDescending)

        XCTAssertEqual(viewModel.selectedSortOption, .nameDescending)
        XCTAssertEqual(viewModel.items.map(\.fileName), ["2.png", "1.png"])

        viewModel.move(from: IndexSet(integer: 0), to: 2)

        XCTAssertNil(viewModel.selectedSortOption)
        viewModel.clearAll()
    }

    @MainActor
    func testすべてクリアで読み込み内容と選択を消去する() throws {
        let one = try makeImageFile(name: "1.png", size: CGSize(width: 100, height: 100))
        let two = try makeImageFile(name: "2.png", size: CGSize(width: 100, height: 100))
        let viewModel = MergeListViewModel()
        viewModel.addFiles(urls: [one, two])
        viewModel.selection = Set(viewModel.items.map(\.id))
        viewModel.sort(by: .nameDescending)

        viewModel.clearAll()

        XCTAssertTrue(viewModel.items.isEmpty)
        XCTAssertTrue(viewModel.selection.isEmpty)
        XCTAssertNil(viewModel.previewDocument)
        XCTAssertEqual(viewModel.selectedSortOption, .nameAscending)
    }

    @MainActor
    func test画像ページモードの初期値は原寸() {
        let viewModel = MergeListViewModel()

        XCTAssertEqual(viewModel.imagePageMode, .original)
    }

    func test画像をA4ページへ変換する() throws {
        let imageURL = try makeImageFile(
            name: "横長.png",
            size: CGSize(width: 1600, height: 900)
        )
        let item = try XCTUnwrap(SourceItem.make(from: imageURL))

        let document = PDFComposer.compose(items: [item], imagePageMode: .fitA4)

        XCTAssertEqual(document.pageCount, 1)
        let bounds = try XCTUnwrap(document.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(bounds.width, 595.28, accuracy: 0.1)
        XCTAssertEqual(bounds.height, 841.89, accuracy: 0.1)
    }

    func test画像の原寸ページを維持する() throws {
        let imageURL = try makeImageFile(
            name: "原寸.png",
            size: CGSize(width: 320, height: 240)
        )
        let item = try XCTUnwrap(SourceItem.make(from: imageURL))

        let document = PDFComposer.compose(items: [item])

        let bounds = try XCTUnwrap(document.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(bounds.width, 320, accuracy: 0.1)
        XCTAssertEqual(bounds.height, 240, accuracy: 0.1)
    }

    func testプレビュー画像を縮小して原寸ページ寸法を維持する() throws {
        let imageURL = try makeImageFile(
            name: "大きな画像.png",
            size: CGSize(width: 2400, height: 1800)
        )
        let item = try XCTUnwrap(SourceItem.make(from: imageURL))
        let cancellationToken = PDFCompositionCancellationToken()
        var observedPixelSizes: [CGSize] = []

        let document = try XCTUnwrap(
            PDFComposer.composePreview(
                items: [item],
                imagePageMode: .original,
                maximumPixelSize: 512,
                cancellationToken: cancellationToken
            ) { pixelSize in
                observedPixelSizes.append(pixelSize)
            }
        )

        let bounds = try XCTUnwrap(document.page(at: 0)).bounds(for: .mediaBox)
        XCTAssertEqual(bounds.width, 2400, accuracy: 0.1)
        XCTAssertEqual(bounds.height, 1800, accuracy: 0.1)
        // 画像は表示されるまで読み込まない
        XCTAssertTrue(observedPixelSizes.isEmpty)
        draw(try XCTUnwrap(document.page(at: 0)))
        let pixelSize = try XCTUnwrap(observedPixelSizes.first)
        XCTAssertGreaterThan(pixelSize.width, 0)
        XCTAssertLessThanOrEqual(max(pixelSize.width, pixelSize.height), 512)
    }

    func testプレビュー用ページを同一条件でキャッシュする() throws {
        let imageURL = try makeImageFile(
            name: "キャッシュ.png",
            size: CGSize(width: 1200, height: 900)
        )
        let item = try XCTUnwrap(SourceItem.make(from: imageURL))

        func drawPreview() throws {
            let document = try XCTUnwrap(
                PDFComposer.composePreview(
                    items: [item],
                    cancellationToken: PDFCompositionCancellationToken()
                )
            )
            draw(try XCTUnwrap(document.page(at: 0)))
        }

        try drawPreview()
        var statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.previewMisses, 1)
        XCTAssertEqual(statistics.previewHits, 0)

        try drawPreview()
        statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.previewMisses, 1)
        XCTAssertEqual(statistics.previewHits, 1)
    }

    func testプレビュー合成をページ間でキャンセルする() throws {
        let sourcePDF = try makePDFFile(name: "キャンセル.pdf", pageSizes: [
            CGSize(width: 300, height: 400),
            CGSize(width: 400, height: 500),
            CGSize(width: 500, height: 600)
        ])
        let item = try XCTUnwrap(SourceItem.make(from: sourcePDF))
        let cancellationToken = PDFCompositionCancellationToken()

        let document = PDFComposer.composePreview(
            items: [item],
            cancellationToken: cancellationToken,
            pageProgress: { completedPages, _ in
                if completedPages == 1 {
                    cancellationToken.cancel()
                }
            }
        )

        XCTAssertNil(document)
    }

    func test同一条件のPDF書き出しで完成データを再利用する() throws {
        let imageURL = try makeImageFile(
            name: "再利用.png",
            size: CGSize(width: 640, height: 480)
        )
        let secondImageURL = try makeImageFile(
            name: "再利用2.png",
            size: CGSize(width: 480, height: 640)
        )
        let item = try XCTUnwrap(SourceItem.make(from: imageURL))
        let secondItem = try XCTUnwrap(SourceItem.make(from: secondImageURL))
        let items = [item, secondItem]
        let firstURL = temporaryDirectory.appendingPathComponent("1回目.pdf")
        let secondURL = temporaryDirectory.appendingPathComponent("2回目.pdf")
        let changedURL = temporaryDirectory.appendingPathComponent("条件変更.pdf")
        let reorderedURL = temporaryDirectory.appendingPathComponent("順序変更.pdf")

        XCTAssertTrue(PDFComposer.export(items: items, to: firstURL))
        var statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.exportMisses, 1)
        XCTAssertEqual(statistics.exportHits, 0)

        XCTAssertTrue(PDFComposer.export(items: items, to: secondURL))
        statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.exportMisses, 1)
        XCTAssertEqual(statistics.exportHits, 1)
        XCTAssertEqual(try Data(contentsOf: firstURL), try Data(contentsOf: secondURL))

        XCTAssertTrue(PDFComposer.export(items: items, imagePageMode: .fitA4, to: changedURL))
        statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.exportMisses, 2)

        XCTAssertTrue(PDFComposer.export(items: Array(items.reversed()), to: reorderedURL))
        statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.exportMisses, 3)
    }

    func testプレビュー後の事前準備を最初のPDF保存で再利用する() throws {
        let imageURL = try makeImageFile(
            name: "事前準備.png",
            size: CGSize(width: 800, height: 600)
        )
        let item = try XCTUnwrap(SourceItem.make(from: imageURL))
        let outputURL = temporaryDirectory.appendingPathComponent("事前準備済み.pdf")

        XCTAssertTrue(
            PDFComposer.prepareExportCache(
                items: [item],
                cancellationToken: PDFCompositionCancellationToken()
            )
        )
        var statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.exportHits, 0)
        XCTAssertEqual(statistics.exportMisses, 0)

        XCTAssertTrue(PDFComposer.export(items: [item], to: outputURL))
        statistics = PDFComposer.cacheStatistics()
        XCTAssertEqual(statistics.exportHits, 1)
        XCTAssertEqual(statistics.exportMisses, 0)
        XCTAssertEqual(PDFDocument(url: outputURL)?.pageCount, 1)
    }

    func testPDF書き出しの進捗が単調に進み完了する() throws {
        let sourcePDF = try makePDFFile(name: "2ページ.pdf", pageSizes: [
            CGSize(width: 300, height: 400),
            CGSize(width: 400, height: 500)
        ])
        let imageURL = try makeImageFile(
            name: "末尾.png",
            size: CGSize(width: 640, height: 480)
        )
        let items = try [sourcePDF, imageURL].map {
            try XCTUnwrap(SourceItem.make(from: $0))
        }
        let outputURL = temporaryDirectory.appendingPathComponent("進捗確認.pdf")
        let recorder = ProgressRecorder()

        let success = PDFComposer.export(items: items, to: outputURL) { progress in
            recorder.append(progress)
        }
        let updates = recorder.values

        XCTAssertTrue(success)
        XCTAssertEqual(updates.first, .preparing(totalPages: 3))
        XCTAssertEqual(updates.last?.phase, .completed)
        XCTAssertEqual(updates.last?.fractionCompleted, 1)
        XCTAssertTrue(updates.contains { $0.phase == .writing })
        XCTAssertEqual(updates.map(\.fractionCompleted), updates.map(\.fractionCompleted).sorted())
    }

    func testPDFと画像を指定順で結合して書き出す() throws {
        let sourcePDF = try makePDFFile(name: "2ページ.pdf", pageSizes: [
            CGSize(width: 300, height: 400),
            CGSize(width: 400, height: 500)
        ])
        let imageURL = try makeImageFile(
            name: "末尾.png",
            size: CGSize(width: 640, height: 480)
        )
        let items = try [sourcePDF, imageURL].map {
            try XCTUnwrap(SourceItem.make(from: $0))
        }
        let outputURL = temporaryDirectory.appendingPathComponent("結合結果.pdf")

        XCTAssertTrue(PDFComposer.export(items: items, imagePageMode: .fitA4, to: outputURL))

        let exported = try XCTUnwrap(PDFDocument(url: outputURL))
        XCTAssertEqual(exported.pageCount, 3)
        XCTAssertEqual(exported.page(at: 0)?.bounds(for: .mediaBox).width ?? 0, 300, accuracy: 0.1)
        XCTAssertEqual(exported.page(at: 1)?.bounds(for: .mediaBox).width ?? 0, 400, accuracy: 0.1)
        XCTAssertEqual(exported.page(at: 2)?.bounds(for: .mediaBox).width ?? 0, 595.28, accuracy: 0.1)

        // PDFBINDER_TEST_OUTPUT指定時のみ、目視確認用の成果物を残す
        if let verificationPath = ProcessInfo.processInfo.environment["PDFBINDER_TEST_OUTPUT"] {
            let verificationURL = URL(fileURLWithPath: verificationPath)
            try? FileManager.default.removeItem(at: verificationURL)
            try FileManager.default.copyItem(at: outputURL, to: verificationURL)
        }
    }

    // MARK: - 自動更新

    @MainActor
    func test書き出しが終わってから更新の再起動を1回だけ行う() {
        let isExporting = CurrentValueSubject<Bool, Never>(true)
        var relaunchCount = 0
        let finished = expectation(description: "再起動")
        let observation = AppUpdater.run({
            relaunchCount += 1
            finished.fulfill()
        }, whenFinished: isExporting)

        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(relaunchCount, 0)

        isExporting.send(false)
        isExporting.send(true)
        isExporting.send(false)
        wait(for: [finished], timeout: 2)
        XCTAssertEqual(relaunchCount, 1)
        observation.cancel()
    }

    @MainActor
    func test一覧が空なら確認を挟まずに更新して再起動する() {
        let driver = OneClickUserDriver(hostBundle: Bundle(for: PDFBinderTests.self), delegate: nil)
        driver.canRelaunchWithoutAsking = { true }
        var choices: [SPUUserUpdateChoice] = []

        driver.showReady(toInstallAndRelaunch: { choices.append($0) })

        XCTAssertEqual(choices, [.install])
    }

    @MainActor
    func test更新の設定がない環境では確認を行わない() {
        let updater = AppUpdater(viewModel: MergeListViewModel(), bundle: Bundle(for: PDFBinderTests.self))

        XCTAssertFalse(updater.canCheckForUpdates)
        updater.checkForUpdates()
    }

    // MARK: - 高速な書き出し方式

    func testすべての回転情報で従来方式と同じ見た目になる() throws {
        for orientation in 1...8 {
            for mode in ImagePageMode.allCases {
                let url = try makePhotoFile(name: "回転\(orientation).jpg", orientation: orientation)
                // 反転した画像は縮小時の補間位置がわずかにずれる。向きを誤ると100以上の差になる
                try assertSameAppearanceAsPDFKit(url, mode: mode, tolerance: 12)
            }
        }
    }

    func test可逆形式と透過画像で従来方式と同じ見た目になる() throws {
        // 1MBごとの分割圧縮の境目をまたぐ大きさにする
        let size = CGSize(width: 1500, height: 1100)
        for (name, type, hasAlpha) in [
            ("不透明.png", "public.png", false),
            ("透過.png", "public.png", true),
            ("透過.tiff", "public.tiff", true),
            ("写真.heic", "public.heic", false)
        ] {
            let url = try makePhotoFile(name: name, type: type, size: size, hasAlpha: hasAlpha)
            for mode in ImagePageMode.allCases {
                try assertSameAppearanceAsPDFKit(url, mode: mode)
            }
        }
    }

    func testHDR写真の明るさを従来方式と同じく保持する() throws {
        let colorSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.displayP3_PQ))
        let base = try XCTUnwrap(CIImage(contentsOf: try makePhotoFile(name: "元.png", type: "public.png")))
        let bright = base.applyingFilter("CIExposureAdjust", parameters: ["inputEV": 1.5])
        let url = temporaryDirectory.appendingPathComponent("HDR.heic")
        try CIContext().writeHEIF10Representation(of: bright, to: url, colorSpace: colorSpace, options: [:])

        let image = try XCTUnwrap(ImageEmbedder.embed(url: url))
        XCTAssertTrue(image.stream.attributes.contains("/BitsPerComponent 16"))
        try assertSameAppearanceAsPDFKit(url, mode: .original)
    }

    func testJPEGを再圧縮せず位置情報だけを取り除く() throws {
        let url = try makePhotoFile(name: "位置情報.jpg", includesLocation: true)
        let source = try Data(contentsOf: url)
        XCTAssertNotNil(source.range(of: Data("Exif".utf8)))
        let outputURL = temporaryDirectory.appendingPathComponent("位置情報.pdf")

        XCTAssertTrue(PDFComposer.export(items: [try XCTUnwrap(SourceItem.make(from: url))], to: outputURL))

        let output = try Data(contentsOf: outputURL)
        XCTAssertNil(output.range(of: Data("Exif".utf8)))
        // 圧縮データ本体は1バイトも変わらない
        XCTAssertNotNil(output.range(of: source.suffix(source.count / 2)))
    }

    func test並べ替え後もPDFと画像のページ順が正しい() throws {
        let first = try makePDFFile(name: "あ.pdf", pageSizes: [CGSize(width: 110, height: 100), CGSize(width: 120, height: 100)])
        let second = try makePDFFile(name: "い.pdf", pageSizes: [CGSize(width: 130, height: 100)])
        let photo = try makePhotoFile(name: "写真.jpg", size: CGSize(width: 140, height: 100))
        let items = try [first, second, photo].map { try XCTUnwrap(SourceItem.make(from: $0)) }
        let outputURL = temporaryDirectory.appendingPathComponent("順序.pdf")

        // 同じファイルを2回使う場合も含める
        for (order, expected) in [
            ([0, 1, 2], [110, 120, 130, 140]),
            ([2, 1, 0], [140, 130, 110, 120]),
            ([1, 2, 0, 1], [130, 140, 110, 120, 130])
        ] {
            XCTAssertTrue(PDFComposer.export(items: order.map { items[$0] }, to: outputURL))
            let document = try XCTUnwrap(PDFDocument(url: outputURL))
            let widths = (0..<document.pageCount).compactMap {
                document.page(at: $0).map { Int($0.bounds(for: .mediaBox).width.rounded()) }
            }
            XCTAssertEqual(widths, expected)
        }
    }

    func test追加後に変更されたファイルは最新の内容で書き出す() throws {
        let url = try makePhotoFile(name: "変更.jpg", size: CGSize(width: 200, height: 100))
        let item = try XCTUnwrap(SourceItem.make(from: url))
        let outputURL = temporaryDirectory.appendingPathComponent("変更.pdf")
        XCTAssertTrue(PDFComposer.export(items: [item], to: outputURL))

        _ = try makePhotoFile(name: "変更.jpg", size: CGSize(width: 300, height: 100))
        XCTAssertTrue(PDFComposer.export(items: [item], to: outputURL))

        let page = try XCTUnwrap(PDFDocument(url: outputURL)?.page(at: 0))
        XCTAssertEqual(page.bounds(for: .mediaBox).width, 300, accuracy: 0.1)
    }

    func test準備後に元ファイルがなくなっても全ページを保存できる() throws {
        let pdf = try makePDFFile(name: "消える.pdf", pageSizes: [CGSize(width: 110, height: 100), CGSize(width: 120, height: 100)])
        let photo = try makePhotoFile(name: "消える.jpg")
        let picture = try makePhotoFile(name: "消える.heic", type: "public.heic")
        let items = try [pdf, photo, picture].map { try XCTUnwrap(SourceItem.make(from: $0)) }
        XCTAssertTrue(PDFComposer.prepareExportCache(items: items, cancellationToken: PDFCompositionCancellationToken()))
        for url in [pdf, photo, picture] { try FileManager.default.removeItem(at: url) }
        let outputURL = temporaryDirectory.appendingPathComponent("保存.pdf")

        // 並べ替えた後でも、準備済みの部品から組み立てられる
        for order in [items, Array(items.reversed())] {
            XCTAssertTrue(PDFComposer.export(items: order, to: outputURL))
            XCTAssertEqual(PDFDocument(url: outputURL)?.pageCount, 4)
        }
    }

    func test一時ファイルへ移したデータは内容が変わらない() throws {
        let chunks = [Data((0..<50_000).map { UInt8(truncatingIfNeeded: $0) }), Data("末尾".utf8)]
        let moved = try XCTUnwrap(TemporaryMapping.data(moving: chunks))

        XCTAssertEqual(moved, chunks[0] + chunks[1])
    }

    func test結合元のPDFへ上書き保存できる() throws {
        let source = try makePDFFile(name: "上書き.pdf", pageSizes: [CGSize(width: 110, height: 100)])
        let photo = try makePhotoFile(name: "写真.jpg")
        let items = try [source, photo].map { try XCTUnwrap(SourceItem.make(from: $0)) }

        XCTAssertTrue(PDFComposer.export(items: items, to: source))

        XCTAssertEqual(PDFDocument(url: source)?.pageCount, 2)
    }

    func test壊れたJPEGは従来方式で処理する() throws {
        let url = try makePhotoFile(name: "途中まで.jpg", size: CGSize(width: 800, height: 600))
        let data = try Data(contentsOf: url)
        try data.prefix(data.count / 2).write(to: url)

        XCTAssertNil(ImageEmbedder.embed(url: url))
        try assertSameAppearanceAsPDFKit(url, mode: .original)
    }

    /// 直接埋め込んだページと、PDFKitで描画したページの画素を比べる
    private func assertSameAppearanceAsPDFKit(
        _ url: URL, mode: ImagePageMode, tolerance: Int = 2, line: UInt = #line
    ) throws {
        PDFComposer.resetCachesForTesting()
        let item = try XCTUnwrap(SourceItem.make(from: url))
        let fast = try XCTUnwrap(PDFComposer.compose(items: [item], imagePageMode: mode).page(at: 0))
        let document = try XCTUnwrap(PDFComposer.composeWithPDFKit(items: [item], imagePageMode: mode))
        let reference = try XCTUnwrap(document.page(at: 0))

        XCTAssertEqual(fast.bounds(for: .mediaBox), reference.bounds(for: .mediaBox), line: line)
        let difference = zip(draw(fast), draw(reference)).map { abs(Int($0) - Int($1)) }.max() ?? 255
        XCTAssertLessThanOrEqual(difference, tolerance, url.lastPathComponent, line: line)
    }

    @discardableResult
    private func draw(_ page: PDFPage) -> [UInt8] {
        let bounds = page.bounds(for: .mediaBox)
        let scale = min(1, 400 / max(bounds.width, bounds.height))
        let width = max(1, Int(bounds.width * scale))
        let height = max(1, Int(bounds.height * scale))
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return }
            context.scaleBy(x: scale, y: scale)
            page.draw(with: .mediaBox, to: context)
        }
        return pixels
    }

    /// 向きの違いを検出できるよう、四隅の色が異なる画像を作る
    private func makePhotoFile(
        name: String,
        type: String = "public.jpeg",
        size: CGSize = CGSize(width: 320, height: 200),
        orientation: Int = 1,
        hasAlpha: Bool = false,
        includesLocation: Bool = false
    ) throws -> URL {
        let width = Int(size.width), height = Int(size.height)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let index = (y * width + x) * 4
                pixels[index] = UInt8(x * 255 / width)
                pixels[index + 1] = UInt8(y * 255 / height)
                pixels[index + 2] = UInt8((x * 7 ^ y * 13) & 0x3F)
                if hasAlpha { pixels[index + 3] = UInt8(255 - x * 200 / width) }
            }
        }
        let alpha: CGImageAlphaInfo = hasAlpha ? .last : .noneSkipLast
        let image = try XCTUnwrap(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: alpha.rawValue),
            provider: try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData)),
            decode: nil, shouldInterpolate: true, intent: .defaultIntent
        ))
        var properties: [CFString: Any] = [kCGImagePropertyOrientation: orientation]
        if includesLocation {
            properties[kCGImagePropertyGPSDictionary] = [
                kCGImagePropertyGPSLatitude: 35.0, kCGImagePropertyGPSLatitudeRef: "N"
            ]
        }
        let url = temporaryDirectory.appendingPathComponent(name)
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func makeImageFile(name: String, size: CGSize) throws -> URL {
        let image = makeImage(size: size)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: try XCTUnwrap(image.tiffRepresentation)))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let url = temporaryDirectory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }

    private func makePDFFile(name: String, pageSizes: [CGSize]) throws -> URL {
        let document = PDFDocument()
        for (index, size) in pageSizes.enumerated() {
            let page = try XCTUnwrap(PDFPage(image: makeImage(size: size)))
            document.insert(page, at: index)
        }
        let url = temporaryDirectory.appendingPathComponent(name)
        XCTAssertTrue(document.write(to: url))
        return url
    }

    private func makeImage(size: CGSize) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.white.setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor.systemBlue.setFill()
        NSRect(
            x: size.width * 0.1,
            y: size.height * 0.1,
            width: size.width * 0.8,
            height: size.height * 0.8
        ).fill()
        image.unlockFocus()
        return image
    }
}

/// Sendableな進捗コールバックからテスト結果を安全に収集する
private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [PDFExportProgress] = []

    var values: [PDFExportProgress] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ progress: PDFExportProgress) {
        lock.lock()
        storage.append(progress)
        lock.unlock()
    }
}
