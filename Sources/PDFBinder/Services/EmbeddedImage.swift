import AppKit
import ImageIO

/// ファイルの内容が変わったことを検出できるキャッシュキー
struct FileVersion: Hashable, Sendable {
    let path: String
    let byteCount: Int
    let modifiedSeconds: Int
    let modifiedNanoseconds: Int
    let inode: UInt64

    /// 現在のファイルの状態を読み取る
    init?(url: URL) {
        var status = stat()
        guard url.withUnsafeFileSystemRepresentation({ path in
            path.map { stat($0, &status) == 0 } ?? false
        }) else {
            return nil
        }
        path = url.path
        byteCount = Int(status.st_size)
        modifiedSeconds = status.st_mtimespec.tv_sec
        modifiedNanoseconds = status.st_mtimespec.tv_nsec
        inode = status.st_ino
    }
}

/// 再描画せずにPDFへ直接埋め込める画像
struct EmbeddedImage: @unchecked Sendable {
    enum ColorSpace: Equatable {
        case icc(Data, componentCount: Int)
        case indexed(baseICC: Data, palette: Data)

        var iccProfile: Data {
            switch self {
            case let .icc(profile, _): return profile
            case let .indexed(profile, _): return profile
            }
        }
    }

    /// 画像XObjectの本体。元ファイルをメモリマップした断片の場合もある
    struct Stream {
        let attributes: String
        let chunks: [Data]
        var byteCount: Int { chunks.reduce(0) { $0 + $1.count } }
    }

    let pixelWidth: Int
    let pixelHeight: Int
    /// EXIFの回転情報（1〜8）。画素は回転させず、配置の行列で表現する
    let orientation: Int
    /// NSImageが報告するページ寸法（回転適用後）
    let pointSize: CGSize
    let colorSpace: ColorSpace
    let stream: Stream
    let alphaStream: Stream?
    /// 同一画像の重複排除に使う元ファイルの内容
    let source: Data
    /// 新たに確保したメモリ量（元ファイルを参照するだけなら0に近い）
    let memoryCost: Int

    /// 回転適用後の画素寸法
    var orientedPixelSize: CGSize {
        orientation >= 5
            ? CGSize(width: pixelHeight, height: pixelWidth)
            : CGSize(width: pixelWidth, height: pixelHeight)
    }

    /// 単位正方形の画像を、回転を適用して指定矩形へ配置する行列
    func placement(in rect: CGRect) -> CGAffineTransform {
        let unit: CGAffineTransform
        switch orientation {
        case 2: unit = CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: 1, ty: 0)
        case 3: unit = CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: 1, ty: 1)
        case 4: unit = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: 1)
        case 5: unit = CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: 1, ty: 1)
        case 6: unit = CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: 1)
        case 7: unit = CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
        case 8: unit = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 1, ty: 0)
        default: unit = .identity
        }
        return unit.concatenating(
            CGAffineTransform(a: rect.width, b: 0, c: 0, d: rect.height, tx: rect.minX, ty: rect.minY)
        )
    }
}

/// 画像ファイルを直接埋め込める形へ変換するサービス
///
/// 確実に扱えると判定できた画像だけを対象とし、それ以外はnilを返して従来の描画方式に任せる。
enum ImageEmbedder {

    static func embed(url: URL) -> EmbeddedImage? {
        guard let file = try? Data(contentsOf: url, options: .mappedIfSafe),
              let source = CGImageSourceCreateWithData(file as CFData, nil),
              // 複数の画像を含むファイルはNSImageの選択規則に任せる
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              // ここでは画素を展開しない（必要になった時点で展開される）
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0, image.height > 0,
              !image.isMask, image.decode == nil,
              let colorSpace = image.colorSpace,
              let pointSize = ImagePageGeometry.pointSize(of: url),
              pointSize.width > 0, pointSize.height > 0 else {
            return nil
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
        guard (1...8).contains(orientation) else { return nil }

        let input = Input(
            file: file,
            image: image,
            colorSpace: colorSpace,
            orientation: orientation,
            pointSize: pointSize
        )
        switch CGImageSourceGetType(source) as String? {
        case "public.jpeg":
            // JPEGを展開して可逆圧縮し直すと巨大になるため、対象外なら従来方式に任せる
            return embedJPEG(input)
        case "public.png":
            return embedPNG(input) ?? embedPixels(input)
        default:
            return embedPixels(highDynamicRangeInput(input, url: url) ?? input)
        }
    }

    /// 明るさの補助情報を持つ写真（iPhoneのHEICなど）は、NSImageが展開するHDR画像を使う
    ///
    /// ImageIOの既定では標準の明るさへ丸められ、白を超える明るさが失われる。
    private static func highDynamicRangeInput(_ input: Input, url: URL) -> Input? {
        guard input.image.bitsPerComponent == 8,
              let image = NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil),
              image.bitsPerComponent > 8,
              let colorSpace = image.colorSpace else {
            return nil
        }
        // NSImageは回転を適用済みの画素を返す
        return Input(file: input.file, image: image, colorSpace: colorSpace, orientation: 1, pointSize: input.pointSize)
    }

    private struct Input {
        let file: Data
        let image: CGImage
        let colorSpace: CGColorSpace
        let orientation: Int
        let pointSize: CGSize

        func result(
            colorSpace: EmbeddedImage.ColorSpace,
            stream: EmbeddedImage.Stream,
            alphaStream: EmbeddedImage.Stream? = nil,
            memoryCost: Int = 0
        ) -> EmbeddedImage {
            EmbeddedImage(
                pixelWidth: image.width,
                pixelHeight: image.height,
                orientation: orientation,
                pointSize: pointSize,
                colorSpace: colorSpace,
                stream: stream,
                alphaStream: alphaStream,
                source: file,
                memoryCost: memoryCost
            )
        }
    }

    /// 色空間のICCプロファイルを、成分数が一致する場合だけ取り出す
    private static func iccProfile(of colorSpace: CGColorSpace, componentCount: Int) -> Data? {
        let model: CGColorSpaceModel = componentCount == 1 ? .monochrome : .rgb
        guard colorSpace.model == model,
              colorSpace.numberOfComponents == componentCount,
              let profile = colorSpace.copyICCData() as Data?,
              !profile.isEmpty else {
            return nil
        }
        return profile
    }

    // MARK: - JPEG

    /// 圧縮済みのJPEGデータを無変換で埋め込む。撮影場所などのメタデータは取り除く
    private static func embedJPEG(_ input: Input) -> EmbeddedImage? {
        guard let jpeg = JPEGLayout(data: input.file),
              jpeg.width == input.image.width,
              jpeg.height == input.image.height,
              let profile = iccProfile(of: input.colorSpace, componentCount: jpeg.componentCount) else {
            return nil
        }
        return input.result(
            colorSpace: .icc(profile, componentCount: jpeg.componentCount),
            stream: EmbeddedImage.Stream(
                attributes: "/BitsPerComponent 8 /Filter /DCTDecode",
                chunks: jpeg.chunks
            )
        )
    }

    /// JPEGのマーカー構造。描画に必要な部分だけを断片として保持する
    private struct JPEGLayout {
        private(set) var width = 0
        private(set) var height = 0
        private(set) var componentCount = 0
        private(set) var chunks: [Data] = []

        init?(data: Data) {
            var kept: [Range<Int>] = []
            var end: Int?
            var hasScan = false

            let isValid = data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> Bool in
                let count = bytes.count
                guard count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return false }
                kept.append(0..<2)
                var position = 2

                while position + 1 < count {
                    guard bytes[position] == 0xFF else { return false }
                    let marker = bytes[position + 1]
                    if marker == 0xFF {
                        position += 1
                        continue
                    }
                    if marker == 0xD9 {
                        guard hasScan else { return false }
                        kept.append(position..<(position + 2))
                        end = position + 2
                        return true
                    }
                    guard position + 3 < count else { return false }
                    let length = Int(bytes[position + 2]) << 8 | Int(bytes[position + 3])
                    let segmentEnd = position + 2 + length
                    guard length >= 2, segmentEnd <= count else { return false }

                    switch marker {
                    case 0xC0, 0xC1, 0xC2:
                        guard componentCount == 0, length >= 8, bytes[position + 4] == 8 else { return false }
                        height = Int(bytes[position + 5]) << 8 | Int(bytes[position + 6])
                        width = Int(bytes[position + 7]) << 8 | Int(bytes[position + 8])
                        componentCount = Int(bytes[position + 9])
                        // CMYKは反転の扱いが処理系で異なるため従来方式に任せる
                        guard componentCount == 1 || componentCount == 3,
                              length >= 8 + componentCount * 3 else { return false }
                        // 成分名がR・G・BのJPEGは、色変換の有無の解釈が処理系で異なる
                        if componentCount == 3, bytes[position + 10] == UInt8(ascii: "R") { return false }
                        kept.append(position..<segmentEnd)
                        position = segmentEnd
                    case 0xC3, 0xC5...0xC7, 0xC9...0xCB, 0xCD...0xCF, 0xDC:
                        return false
                    case 0xE0, 0xEE:
                        // 色変換の解釈に関わるJFIFとAdobeの宣言は残す
                        kept.append(position..<segmentEnd)
                        position = segmentEnd
                    case 0xE1...0xED, 0xEF, 0xFE:
                        position = segmentEnd
                    case 0xDA:
                        guard componentCount > 0 else { return false }
                        hasScan = true
                        guard let scanEnd = Self.endOfScan(in: bytes, from: segmentEnd) else { return false }
                        kept.append(position..<scanEnd)
                        position = scanEnd
                    default:
                        kept.append(position..<segmentEnd)
                        position = segmentEnd
                    }
                }
                return false
            }
            guard isValid, end != nil, width > 0, height > 0 else { return nil }

            // 隣り合う断片をまとめ、書き込み回数を減らす
            var merged: [Range<Int>] = []
            for range in kept {
                if let last = merged.last, last.upperBound == range.lowerBound {
                    merged[merged.count - 1] = last.lowerBound..<range.upperBound
                } else {
                    merged.append(range)
                }
            }
            let base = data.startIndex
            chunks = merged.map { data[(base + $0.lowerBound)..<(base + $0.upperBound)] }
        }

        /// 圧縮データの終わり（次のマーカーの位置）を探す
        private static func endOfScan(in bytes: UnsafeRawBufferPointer, from start: Int) -> Int? {
            guard let base = bytes.baseAddress else { return nil }
            var position = start
            while position + 1 < bytes.count {
                guard let found = memchr(base + position, 0xFF, bytes.count - position - 1) else { return nil }
                position = UnsafeRawPointer(found) - base
                switch bytes[position + 1] {
                case 0x00, 0xD0...0xD7:
                    position += 2
                case 0xFF:
                    position += 1
                default:
                    return position
                }
            }
            return nil
        }
    }

    // MARK: - PNG

    /// 透過もインターレースもないPNGの圧縮データを無変換で埋め込む
    private static func embedPNG(_ input: Input) -> EmbeddedImage? {
        guard let png = PNGLayout(data: input.file),
              png.width == input.image.width,
              png.height == input.image.height else {
            return nil
        }

        let colorSpace: EmbeddedImage.ColorSpace
        let componentCount: Int
        switch png.colorType {
        case 0, 2:
            componentCount = png.colorType == 0 ? 1 : 3
            guard let profile = iccProfile(of: input.colorSpace, componentCount: componentCount) else {
                return nil
            }
            colorSpace = .icc(profile, componentCount: componentCount)
        case 3:
            componentCount = 1
            let base = input.colorSpace.model == .indexed ? input.colorSpace.baseColorSpace : input.colorSpace
            guard let base, let profile = iccProfile(of: base, componentCount: 3),
                  let palette = png.palette else {
                return nil
            }
            colorSpace = .indexed(baseICC: profile, palette: palette)
        default:
            return nil
        }

        return input.result(
            colorSpace: colorSpace,
            stream: EmbeddedImage.Stream(
                attributes: "/BitsPerComponent \(png.bitDepth) /Filter /FlateDecode "
                    + "/DecodeParms << /Predictor 15 /Colors \(componentCount) "
                    + "/BitsPerComponent \(png.bitDepth) /Columns \(png.width) >>",
                chunks: png.chunks
            )
        )
    }

    private struct PNGLayout {
        let width: Int
        let height: Int
        let bitDepth: Int
        let colorType: Int
        private(set) var palette: Data?
        private(set) var chunks: [Data] = []

        init?(data: Data) {
            func integer(at offset: Int) -> Int {
                let start = data.startIndex + offset
                return data[start..<(start + 4)].reduce(0) { $0 << 8 | Int($1) }
            }
            func name(at offset: Int) -> String {
                let start = data.startIndex + offset
                return String(decoding: data[start..<(start + 4)], as: UTF8.self)
            }

            guard data.count > 45,
                  data.prefix(8).elementsEqual([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
                  integer(at: 8) == 13, name(at: 12) == "IHDR" else {
                return nil
            }
            width = integer(at: 16)
            height = integer(at: 20)
            bitDepth = Int(data[data.startIndex + 24])
            colorType = Int(data[data.startIndex + 25])
            let interlace = data[data.startIndex + 28]
            guard width > 0, height > 0, [1, 2, 4, 8].contains(bitDepth), interlace == 0 else { return nil }

            var position = 33
            var isComplete = false
            while !isComplete {
                guard position + 12 <= data.count else { return nil }
                let length = integer(at: position)
                guard length >= 0, position + 12 + length <= data.count else { return nil }
                let start = data.startIndex + position + 8
                switch name(at: position + 4) {
                case "PLTE": palette = Data(data[start..<(start + length)])
                case "tRNS": return nil
                case "IDAT" where length > 0: chunks.append(data[start..<(start + length)])
                case "IEND": isComplete = true
                default: break
                }
                position += 12 + length
            }
            guard !chunks.isEmpty else { return nil }
            if let palette, palette.isEmpty || palette.count % 3 != 0 || palette.count > 768 { return nil }
        }
    }

    // MARK: - 画素データ

    /// 展開した画素を、元のビット深度のまま可逆圧縮して埋め込む（HEICや透過PNGなど）
    private static func embedPixels(_ input: Input) -> EmbeddedImage? {
        if input.image.bitsPerComponent == 10 { return embedPackedPixels(input) }
        let image = input.image
        let width = image.width
        let height = image.height
        let bitDepth = image.bitsPerComponent
        guard !image.bitmapInfo.contains(.floatComponents),
              let layout = PixelLayout(image: image),
              let profile = iccProfile(of: input.colorSpace, componentCount: layout.componentCount),
              let pixels = image.dataProvider?.data as Data?,
              pixels.count >= image.bytesPerRow * (height - 1) + width * layout.bytesPerPixel else {
            return nil
        }

        let bytesPerRow = image.bytesPerRow
        let step = layout.bytesPerPixel
        let componentCount = layout.componentCount

        return pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> EmbeddedImage? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let source = UncheckedBox(base)

            var usesAlpha = false
            if !layout.alphaOffsets.isEmpty {
                usesAlpha = !layout.alphaOffsets.allSatisfy {
                    isOpaque(base + $0, width: width, height: height, step: step, bytesPerRow: bytesPerRow)
                }
                // 乗算済みの半透明画素は元の色を正確に戻せない
                if usesAlpha, layout.isPremultiplied { return nil }
            }

            func compress(offsets: [Int]) -> Data? {
                // 1画素を構成するバイト数。16bitでは1成分が2バイトになる
                let channelCount = offsets.count
                let first = offsets[0]
                let second = channelCount == 3 ? offsets[1] : 0
                let third = channelCount == 3 ? offsets[2] : 0
                return ParallelDeflate.compressRows(
                    rowCount: height,
                    rowBytes: width * channelCount,
                    bytesPerPixel: channelCount
                ) { row, destination in
                    let line = source.value + row * bytesPerRow
                    if channelCount == 3 {
                        for x in 0..<width {
                            destination[x * 3] = line[x * step + first]
                            destination[x * 3 + 1] = line[x * step + second]
                            destination[x * 3 + 2] = line[x * step + third]
                        }
                    } else if channelCount == 1 {
                        for x in 0..<width { destination[x] = line[x * step + first] }
                    } else {
                        for (channel, offset) in offsets.enumerated() {
                            for x in 0..<width { destination[x * channelCount + channel] = line[x * step + offset] }
                        }
                    }
                }
            }
            guard let color = compress(offsets: layout.colorOffsets) else { return nil }
            var alphaStream: EmbeddedImage.Stream?
            if usesAlpha {
                guard let alpha = compress(offsets: layout.alphaOffsets) else { return nil }
                alphaStream = pixelStream(alpha, width: width, componentCount: 1, bitDepth: bitDepth)
            }
            return input.result(
                colorSpace: .icc(profile, componentCount: componentCount),
                stream: pixelStream(color, width: width, componentCount: componentCount, bitDepth: bitDepth),
                alphaStream: alphaStream,
                memoryCost: color.count + (alphaStream?.byteCount ?? 0)
            )
        }
    }

    /// 1画素を32bitに詰めた10bit画像（HDR写真）を、16bitへ広げて埋め込む
    private static func embedPackedPixels(_ input: Input) -> EmbeddedImage? {
        let image = input.image
        let width = image.width
        let height = image.height
        let bytesPerRow = image.bytesPerRow
        guard image.pixelFormatInfo == .RGB101010, image.bitsPerPixel == 32,
              image.byteOrderInfo == .order32Little, image.alphaInfo == .noneSkipFirst,
              let profile = iccProfile(of: input.colorSpace, componentCount: 3),
              let pixels = image.dataProvider?.data as Data?,
              pixels.count >= bytesPerRow * (height - 1) + width * 4 else {
            return nil
        }

        let compressed = pixels.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Data? in
            let source = UncheckedBox(raw)
            return ParallelDeflate.compressRows(
                rowCount: height, rowBytes: width * 6, bytesPerPixel: 6
            ) { row, destination in
                let start = row * bytesPerRow
                for x in 0..<width {
                    let pixel = UInt32(littleEndian: source.value.loadUnaligned(
                        fromByteOffset: start + x * 4, as: UInt32.self
                    ))
                    for component in 0..<3 {
                        let value = (pixel >> UInt32(20 - component * 10)) & 0x3FF
                        // 10bitの最大値が16bitの最大値になるように広げる
                        let expanded = value << 6 | value >> 4
                        destination[x * 6 + component * 2] = UInt8(truncatingIfNeeded: expanded >> 8)
                        destination[x * 6 + component * 2 + 1] = UInt8(truncatingIfNeeded: expanded)
                    }
                }
            }
        }
        guard let compressed else { return nil }
        return input.result(
            colorSpace: .icc(profile, componentCount: 3),
            stream: pixelStream(compressed, width: width, componentCount: 3, bitDepth: 16),
            memoryCost: compressed.count
        )
    }

    private static func pixelStream(
        _ data: Data, width: Int, componentCount: Int, bitDepth: Int
    ) -> EmbeddedImage.Stream {
        EmbeddedImage.Stream(
            attributes: "/BitsPerComponent \(bitDepth) /Filter /FlateDecode "
                + "/DecodeParms << /Predictor 15 /Colors \(componentCount) "
                + "/BitsPerComponent \(bitDepth) /Columns \(width) >>",
            chunks: [data]
        )
    }

    private static func isOpaque(
        _ alpha: UnsafePointer<UInt8>, width: Int, height: Int, step: Int, bytesPerRow: Int
    ) -> Bool {
        for y in 0..<height {
            let line = alpha + y * bytesPerRow
            var combined: UInt8 = 0xFF
            for x in 0..<width { combined &= line[x * step] }
            if combined != 0xFF { return false }
        }
        return true
    }

    /// 1画素の中で、各成分のバイトが並ぶ位置（PDFが求める上位バイト先頭の順）
    private struct PixelLayout {
        let bytesPerPixel: Int
        let componentCount: Int
        let colorOffsets: [Int]
        /// 透過成分がなければ空
        let alphaOffsets: [Int]
        let isPremultiplied: Bool

        init?(image: CGImage) {
            guard let model = image.colorSpace?.model, model == .rgb || model == .monochrome,
                  image.bitsPerComponent == 8 || image.bitsPerComponent == 16 else {
                return nil
            }
            let sampleBytes = image.bitsPerComponent / 8
            let colorCount = model == .rgb ? 3 : 1
            componentCount = colorCount
            bytesPerPixel = image.bitsPerPixel / 8

            let hasLeadingExtra: Bool
            let hasExtra: Bool
            var hasAlpha = false
            switch image.alphaInfo {
            case .none: (hasLeadingExtra, hasExtra) = (false, false)
            case .noneSkipLast: (hasLeadingExtra, hasExtra) = (false, true)
            case .noneSkipFirst: (hasLeadingExtra, hasExtra) = (true, true)
            case .last, .premultipliedLast: (hasLeadingExtra, hasExtra, hasAlpha) = (false, true, true)
            case .first, .premultipliedFirst: (hasLeadingExtra, hasExtra, hasAlpha) = (true, true, true)
            default: return nil
            }
            let sampleCount = colorCount + (hasExtra ? 1 : 0)
            guard image.bitsPerPixel == sampleCount * image.bitsPerComponent else { return nil }
            isPremultiplied = image.alphaInfo == .premultipliedLast || image.alphaInfo == .premultipliedFirst

            // 成分の並びが逆順か、16bitの上下バイトが逆順かを区別する
            let isPixelReversed: Bool
            let isSampleReversed: Bool
            switch (image.byteOrderInfo, sampleBytes) {
            case (.orderDefault, _), (.order32Big, 1), (.order16Big, 2):
                (isPixelReversed, isSampleReversed) = (false, false)
            case (.order32Little, 1) where bytesPerPixel == 4:
                (isPixelReversed, isSampleReversed) = (true, false)
            case (.order16Little, 2):
                (isPixelReversed, isSampleReversed) = (false, true)
            default:
                return nil
            }

            func byteOffsets(ofSample sample: Int) -> [Int] {
                let start = (isPixelReversed ? sampleCount - 1 - sample : sample) * sampleBytes
                let bytes = Array(start..<(start + sampleBytes))
                return isSampleReversed ? bytes.reversed() : bytes
            }
            let firstColor = hasLeadingExtra ? 1 : 0
            colorOffsets = (0..<colorCount).flatMap { byteOffsets(ofSample: firstColor + $0) }
            alphaOffsets = hasAlpha ? byteOffsets(ofSample: hasLeadingExtra ? 0 : colorCount) : []
        }
    }
}

/// 画像ページの寸法計算
enum ImagePageGeometry {
    static let a4PageSize = CGSize(width: 595.28, height: 841.89)

    /// NSImageが解像度情報から求めるページ寸法。画素は展開しない
    static func pointSize(of url: URL) -> CGSize? {
        NSImage(contentsOf: url)?.size
    }

    /// 画像モードに応じたページ寸法と画像の配置矩形
    static func layout(
        pointSize: CGSize,
        pixelSize: CGSize,
        mode: ImagePageMode
    ) -> (pageSize: CGSize, imageRect: CGRect) {
        switch mode {
        case .original:
            return (pointSize, CGRect(origin: .zero, size: pointSize))
        case .fitA4:
            let page = a4PageSize
            let scale = min(page.width / pixelSize.width, page.height / pixelSize.height)
            let fitted = CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
            return (
                page,
                CGRect(
                    x: (page.width - fitted.width) / 2,
                    y: (page.height - fitted.height) / 2,
                    width: fitted.width,
                    height: fitted.height
                )
            )
        }
    }
}
