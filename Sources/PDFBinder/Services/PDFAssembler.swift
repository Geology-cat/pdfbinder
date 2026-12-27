import Foundation

/// 完成PDFを構成する断片の列。元ファイルや圧縮済みデータを複製せずに参照する
struct PDFLayout: @unchecked Sendable {
    let segments: [Data]
    let byteCount: Int

    init(segments: [Data]) {
        self.segments = segments
        byteCount = segments.reduce(0) { $0 + $1.count }
    }

    func joined() -> Data {
        var result = Data(capacity: byteCount)
        for segment in segments { result.append(segment) }
        return result
    }

    /// 一時ファイルへ書いてから置き換える。結合元と同じファイルへの上書きも安全に行える
    func write(to url: URL) -> Bool {
        let destination = url.resolvingSymlinksInPath()
        if replaceFile(at: destination) { return true }
        // 置き換え用の一時領域を使えない保存先では、標準の安全な書き込みに任せる
        return (try? joined().write(to: destination, options: .atomic)) != nil
    }

    private func replaceFile(at destination: URL) -> Bool {
        let manager = FileManager.default
        guard let directory = try? manager.url(
            for: .itemReplacementDirectory,
            in: .userDomainMask,
            appropriateFor: destination,
            create: true
        ) else {
            return false
        }
        defer { try? manager.removeItem(at: directory) }

        let temporary = directory.appendingPathComponent(UUID().uuidString)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL, 0o666)
        guard descriptor >= 0 else { return false }
        var isWritten = segments.allSatisfy { Self.writeAll($0, to: descriptor) }

        // 上書きの場合は、既存ファイルのアクセス権を引き継ぐ
        var existing = stat()
        if stat(destination.path, &existing) == 0 { fchmod(descriptor, existing.st_mode & 0o777) }
        isWritten = close(descriptor) == 0 && isWritten
        return isWritten && rename(temporary.path, destination.path) == 0
    }

    static func writeAll(_ data: Data, to descriptor: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            var position = 0
            while position < bytes.count {
                // 1回のwriteで扱える上限（INT_MAX）を超えないように分ける
                let length = min(bytes.count - position, 1 << 30)
                let written = Darwin.write(descriptor, bytes.baseAddress! + position, length)
                if written < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                position += written
            }
            return true
        }
    }
}

/// 画像ページとPDFKitが結合したページを、指定された順番で1つのPDFに組み立てる
struct PDFAssembler {
    enum Page {
        case image(EmbeddedImage)
        /// PDFKitBase内のページ番号（0始まり）
        case base(Int)
    }

    private var segments: [Data] = []
    private var pending = Data()
    private var position = 0
    private var offsets: [Int]
    private var profileObjects: [Data: Int] = [:]
    private var imageObjects: [Int: [(source: Data, number: Int)]] = [:]

    static func assemble(pages: [Page], base: PDFKitBase?, imagePageMode: ImagePageMode) -> PDFLayout {
        var assembler = PDFAssembler(offsets: base?.offsets ?? [-1])
        return assembler.build(pages: pages, base: base, imagePageMode: imagePageMode)
    }

    private init(offsets: [Int]) {
        self.offsets = offsets
    }

    private mutating func build(pages: [Page], base: PDFKitBase?, imagePageMode: ImagePageMode) -> PDFLayout {
        let pagesObject: Int
        var trailer: Data
        if let base {
            appendLarge(base.body)
            pagesObject = base.pagesObjectNumber
            trailer = base.trailerEntries
        } else {
            append("%PDF-1.7\n%")
            append(Data([0xE2, 0xE3, 0xCF, 0xD3, 0x0A]))
            pagesObject = reserveObject()
            let catalog = reserveObject()
            beginObject(catalog)
            append("<< /Type /Catalog /Pages \(pagesObject) 0 R >>\nendobj\n")
            let info = reserveObject()
            beginObject(info)
            append("<< /Producer (PDFBinder) >>\nendobj\n")
            let identifier = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            trailer = Data("/Root \(catalog) 0 R\n/Info \(info) 0 R\n/ID [<\(identifier)> <\(identifier)>]\n".utf8)
        }

        var kids: [Int] = []
        kids.reserveCapacity(pages.count)
        for page in pages {
            switch page {
            case let .image(image):
                kids.append(appendImagePage(image, mode: imagePageMode, parent: pagesObject))
            case let .base(index):
                guard let source = base?.pages[index] else { continue }
                beginObject(source.objectNumber)
                append("<< /Parent \(pagesObject) 0 R\n")
                append(source.entries)
                append(">>\nendobj\n")
                kids.append(source.objectNumber)
            }
        }

        beginObject(pagesObject)
        append("<< /Type /Pages /Count \(kids.count) /Kids [\n")
        for kid in kids { append("\(kid) 0 R\n") }
        append("] >>\nendobj\n")

        let tablePosition = position
        append("xref\n0 \(offsets.count)\n0000000000 65535 f \n")
        for offset in offsets.dropFirst() {
            append(offset < 0 ? "0000000000 65535 f \n" : Self.paddedOffset(offset) + " 00000 n \n")
        }
        append("trailer\n<< /Size \(offsets.count)\n")
        append(trailer)
        append(">>\nstartxref\n\(tablePosition)\n%%EOF\n")
        flush()
        return PDFLayout(segments: segments)
    }

    // MARK: - 画像ページ

    private mutating func appendImagePage(_ image: EmbeddedImage, mode: ImagePageMode, parent: Int) -> Int {
        let imageObject = appendImage(image)
        let (pageSize, rect) = ImagePageGeometry.layout(
            pointSize: image.pointSize,
            pixelSize: image.orientedPixelSize,
            mode: mode
        )
        let width = Self.number(pageSize.width)
        let height = Self.number(pageSize.height)
        let matrix = image.placement(in: rect)
        let placement = [matrix.a, matrix.b, matrix.c, matrix.d, matrix.tx, matrix.ty]
            .map(Self.number)
            .joined(separator: " ")
        // 白い背景の上に画像を置く（透過画像の見え方を従来と同じにする）
        let content = "q 1 g 0 0 \(width) \(height) re f Q\nq \(placement) cm /Im1 Do Q\n"

        let contentObject = reserveObject()
        beginObject(contentObject)
        append("<< /Length \(content.utf8.count) >>\nstream\n\(content)\nendstream\nendobj\n")

        let pageObject = reserveObject()
        beginObject(pageObject)
        append(
            "<< /Type /Page /Parent \(parent) 0 R /MediaBox [0 0 \(width) \(height)] "
                + "/Contents \(contentObject) 0 R /Resources << /XObject << /Im1 \(imageObject) 0 R >> >> >>\nendobj\n"
        )
        return pageObject
    }

    private mutating func appendImage(_ image: EmbeddedImage) -> Int {
        // 同じ内容のファイルが複数回追加されていれば、画像データを共有する
        if let existing = imageObjects[image.source.count]?.first(where: { $0.source == image.source }) {
            return existing.number
        }

        let profileObject = appendProfile(image.colorSpace)
        let colorSpace: String
        switch image.colorSpace {
        case .icc:
            colorSpace = "[/ICCBased \(profileObject) 0 R]"
        case let .indexed(_, palette):
            let hex = palette.map { String(format: "%02x", $0) }.joined()
            colorSpace = "[/Indexed [/ICCBased \(profileObject) 0 R] \(palette.count / 3 - 1) <\(hex)>]"
        }

        var maskEntry = ""
        if let alpha = image.alphaStream {
            let mask = appendImageStream(alpha, of: image, colorSpace: "/DeviceGray", extra: "")
            maskEntry = " /SMask \(mask) 0 R"
        }
        let number = appendImageStream(
            image.stream,
            of: image,
            colorSpace: colorSpace,
            extra: " /Intent /Perceptual" + maskEntry
        )
        imageObjects[image.source.count, default: []].append((image.source, number))
        return number
    }

    private mutating func appendImageStream(
        _ stream: EmbeddedImage.Stream,
        of image: EmbeddedImage,
        colorSpace: String,
        extra: String
    ) -> Int {
        let number = reserveObject()
        beginObject(number)
        append(
            "<< /Type /XObject /Subtype /Image /Width \(image.pixelWidth) /Height \(image.pixelHeight) "
                + "/Interpolate true /ColorSpace \(colorSpace) \(stream.attributes)\(extra) "
                + "/Length \(stream.byteCount) >>\nstream\n"
        )
        for chunk in stream.chunks { appendLarge(chunk) }
        append("\nendstream\nendobj\n")
        return number
    }

    private mutating func appendProfile(_ colorSpace: EmbeddedImage.ColorSpace) -> Int {
        let profile = colorSpace.iccProfile
        if let existing = profileObjects[profile] { return existing }
        let componentCount: Int
        switch colorSpace {
        case let .icc(_, count): componentCount = count
        case .indexed: componentCount = 3
        }
        let number = reserveObject()
        beginObject(number)
        append(
            "<< /N \(componentCount) /Alternate \(componentCount == 1 ? "/DeviceGray" : "/DeviceRGB") "
                + "/Length \(profile.count) >>\nstream\n"
        )
        append(profile)
        append("\nendstream\nendobj\n")
        profileObjects[profile] = number
        return number
    }

    // MARK: - 出力

    private mutating func reserveObject() -> Int {
        offsets.append(-1)
        return offsets.count - 1
    }

    private mutating func beginObject(_ number: Int) {
        offsets[number] = position
        append("\(number) 0 obj\n")
    }

    private mutating func append(_ text: String) {
        pending.append(contentsOf: text.utf8)
        position += text.utf8.count
    }

    private mutating func append(_ data: Data) {
        pending.append(data)
        position += data.count
    }

    /// 大きなデータは複製せず、独立した断片として参照する
    private mutating func appendLarge(_ data: Data) {
        guard data.count > 16_384 else {
            append(data)
            return
        }
        flush()
        segments.append(data)
        position += data.count
    }

    private mutating func flush() {
        guard !pending.isEmpty else { return }
        segments.append(pending)
        pending = Data()
    }

    private static func paddedOffset(_ value: Int) -> String {
        let digits = String(value)
        return String(repeating: "0", count: max(0, 10 - digits.count)) + digits
    }

    /// 指数表記を使わない数値表現
    private static func number(_ value: CGFloat) -> String {
        if value == value.rounded(), abs(value) < 1e9 { return String(Int(value)) }
        var text = String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), Double(value))
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text
    }
}
