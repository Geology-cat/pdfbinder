import Foundation

/// PDFKitが書き出したPDFを、ページを組み替えられる部品として読み取ったもの
///
/// 任意のPDFを読むパーサーではない。Apple製の書き出し処理が生成する単純な構造だけを受け付け、
/// 少しでも想定と異なる場合は初期化に失敗して従来の結合方式に任せる。
struct PDFKitBase {
    /// ページ辞書。親への参照だけを除いてある
    struct Page {
        let objectNumber: Int
        let entries: Data
    }

    /// ヘッダーから最後のオブジェクトまで（ページ木に関わるオブジェクトは除去済み）
    let body: Data
    /// オブジェクト番号ごとのbody内の位置。存在しないものは-1
    let offsets: [Int]
    let pages: [Page]
    let pagesObjectNumber: Int
    /// 交差参照表の後に書く辞書の項目（/Sizeを除く）
    let trailerEntries: Data

    /// PDFKitが途中のノードへまとめることがある、ページへ継承される属性
    private static let inheritableKeys = ["Resources", "MediaBox", "CropBox", "Rotate"]

    init?(data: Data, expectedPageCount: Int) {
        let parsed = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Self? in
            Self.parse(bytes: raw.bindMemory(to: UInt8.self), expectedPageCount: expectedPageCount)
        }
        guard let parsed else { return nil }
        self = parsed
    }

    private init(body: Data, offsets: [Int], pages: [Page], pagesObjectNumber: Int, trailerEntries: Data) {
        self.body = body
        self.offsets = offsets
        self.pages = pages
        self.pagesObjectNumber = pagesObjectNumber
        self.trailerEntries = trailerEntries
    }

    /// bodyの置き場所だけを変えた複製を返す
    func replacingBody(_ transform: (Data) -> Data) -> Self {
        Self(
            body: transform(body),
            offsets: offsets,
            pages: pages,
            pagesObjectNumber: pagesObjectNumber,
            trailerEntries: trailerEntries
        )
    }

    private static func parse(bytes: UnsafeBufferPointer<UInt8>, expectedPageCount: Int) -> Self? {
        guard bytes.count > 64, bytes.starts(with: Array("%PDF-1.".utf8)),
              let table = crossReferenceTable(in: bytes) else {
            return nil
        }
        let xrefOffset = table.position
        let originalOffsets = table.offsets

        func dictionary(ofObject number: Int) -> [DictionaryEntry]? {
            guard originalOffsets.indices.contains(number), originalOffsets[number] > 0 else { return nil }
            var scanner = PDFScanner(bytes: bytes, position: originalOffsets[number])
            guard scanner.readInteger() == number, scanner.readInteger() == 0,
                  scanner.consume("obj") else {
                return nil
            }
            return scanner.readDictionary()
        }
        func reference(_ key: String, in entries: [DictionaryEntry]) -> Int? {
            guard let entry = entries.first(where: { $0.key == key }) else { return nil }
            var scanner = PDFScanner(bytes: bytes, position: entry.value.lowerBound)
            return scanner.readReference()
        }
        func name(_ key: String, in entries: [DictionaryEntry]) -> String? {
            entries.first { $0.key == key }.map { String(decoding: bytes[$0.value], as: UTF8.self) }
        }

        guard !table.trailer.contains(where: { ["Prev", "Encrypt", "XRefStm"].contains($0.key) }),
              let catalogNumber = reference("Root", in: table.trailer),
              let catalog = dictionary(ofObject: catalogNumber),
              let rootNumber = reference("Pages", in: catalog) else {
            return nil
        }

        var pages: [Page] = []
        pages.reserveCapacity(expectedPageCount)
        var treeObjects = Set<Int>()

        func visit(_ number: Int, inherited: [String: Range<Int>]) -> Bool {
            guard treeObjects.insert(number).inserted, let entries = dictionary(ofObject: number) else {
                return false
            }
            switch name("Type", in: entries) {
            case "/Pages":
                var attributes = inherited
                for entry in entries where inheritableKeys.contains(entry.key) {
                    attributes[entry.key] = entry.value
                }
                guard let kids = entries.first(where: { $0.key == "Kids" }) else { return false }
                var scanner = PDFScanner(bytes: bytes, position: kids.value.lowerBound)
                guard scanner.consume("[") else { return false }
                while !scanner.consume("]") {
                    guard let kid = scanner.readReference(), visit(kid, inherited: attributes) else { return false }
                }
                return true

            case "/Page":
                var output = Data()
                func append(_ key: String, _ value: Range<Int>) {
                    output.append(contentsOf: "/\(key) ".utf8)
                    output.append(contentsOf: bytes[value])
                    output.append(0x0A)
                }
                for entry in entries where entry.key != "Parent" { append(entry.key, entry.value) }
                for key in inheritableKeys where !entries.contains(where: { $0.key == key }) {
                    if let value = inherited[key] { append(key, value) }
                }
                pages.append(Page(objectNumber: number, entries: output))
                return true

            default:
                return false
            }
        }
        guard visit(rootNumber, inherited: [:]), pages.count == expectedPageCount else { return nil }

        // 組み替えで作り直すページ木のオブジェクトを取り除きながら詰める
        let ordered = originalOffsets.indices
            .filter { originalOffsets[$0] > 0 }
            .sorted { originalOffsets[$0] < originalOffsets[$1] }
        guard let first = ordered.first else { return nil }
        var body = Data(capacity: xrefOffset)
        body.append(contentsOf: bytes[0..<originalOffsets[first]])
        var offsets = [Int](repeating: -1, count: originalOffsets.count)
        var runStart = originalOffsets[first]
        for (index, number) in ordered.enumerated() {
            let start = originalOffsets[number]
            let end = index + 1 < ordered.count ? originalOffsets[ordered[index + 1]] : xrefOffset
            guard start < end else { return nil }
            if treeObjects.contains(number) {
                body.append(contentsOf: bytes[runStart..<start])
                runStart = end
            } else {
                offsets[number] = body.count + (start - runStart)
            }
        }
        body.append(contentsOf: bytes[runStart..<xrefOffset])
        // 画像側で使う機能に合わせてPDFのバージョン表記を上げる
        body[7] = UInt8(ascii: "7")

        var trailer = Data()
        for entry in table.trailer where entry.key != "Size" {
            trailer.append(contentsOf: "/\(entry.key) ".utf8)
            trailer.append(contentsOf: bytes[entry.value])
            trailer.append(0x0A)
        }
        return Self(
            body: body,
            offsets: offsets,
            pages: pages,
            pagesObjectNumber: rootNumber,
            trailerEntries: trailer
        )
    }

    // MARK: - 交差参照表

    private struct CrossReferenceTable {
        let position: Int
        let offsets: [Int]
        let trailer: [DictionaryEntry]
    }

    private static func crossReferenceTable(in bytes: UnsafeBufferPointer<UInt8>) -> CrossReferenceTable? {
        let keyword = Array("startxref".utf8)
        var search = bytes.count - keyword.count
        let limit = max(0, bytes.count - 1_024)
        while search >= limit, !bytes[search...].starts(with: keyword) { search -= 1 }
        guard search >= limit else { return nil }

        var tail = PDFScanner(bytes: bytes, position: search + keyword.count)
        guard let position = tail.readInteger(), position > 0, position < search else { return nil }

        var scanner = PDFScanner(bytes: bytes, position: position)
        guard scanner.consume("xref"), scanner.readInteger() == 0,
              let count = scanner.readInteger(), count > 1, count < 8_388_607 else {
            return nil
        }
        var offsets = [Int](repeating: -1, count: count)
        for number in 0..<count {
            guard let offset = scanner.readInteger(), let generation = scanner.readInteger() else { return nil }
            if scanner.consume("n") {
                guard generation == 0, offset < position else { return nil }
                // CoreGraphicsは欠番のオブジェクトを位置0として書き出す
                if offset > 0 { offsets[number] = offset }
            } else if !scanner.consume("f") {
                return nil
            }
        }
        guard scanner.consume("trailer"), let trailer = scanner.readDictionary() else { return nil }
        return CrossReferenceTable(position: position, offsets: offsets, trailer: trailer)
    }
}

/// PDF辞書の1項目。値は元データ内の範囲で表す
struct DictionaryEntry {
    let key: String
    let value: Range<Int>
}

/// PDFの字句を先頭から順に読む最小限の走査器
struct PDFScanner {
    let bytes: UnsafeBufferPointer<UInt8>
    private(set) var position: Int

    init(bytes: UnsafeBufferPointer<UInt8>, position: Int) {
        self.bytes = bytes
        self.position = position
    }

    private static func isSpace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (0x09...0x0D).contains(byte) || byte == 0
    }

    private static func isDelimiter(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "("), UInt8(ascii: ")"), UInt8(ascii: "<"), UInt8(ascii: ">"),
             UInt8(ascii: "["), UInt8(ascii: "]"), UInt8(ascii: "/"), UInt8(ascii: "%"):
            return true
        default:
            return false
        }
    }

    private mutating func skipSpaces() {
        while position < bytes.count {
            if Self.isSpace(bytes[position]) {
                position += 1
            } else if bytes[position] == UInt8(ascii: "%") {
                while position < bytes.count, bytes[position] != 0x0A, bytes[position] != 0x0D { position += 1 }
            } else {
                return
            }
        }
    }

    mutating func consume(_ keyword: StaticString) -> Bool {
        skipSpaces()
        let length = keyword.utf8CodeUnitCount
        guard position + length <= bytes.count, let base = bytes.baseAddress,
              memcmp(base + position, keyword.utf8Start, length) == 0 else {
            return false
        }
        position += length
        return true
    }

    /// 符号なし整数を読む
    mutating func readInteger() -> Int? {
        skipSpaces()
        let start = position
        var value = 0
        while position < bytes.count, position - start < 18,
              (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[position]) {
            value = value * 10 + Int(bytes[position] - UInt8(ascii: "0"))
            position += 1
        }
        return position > start ? value : nil
    }

    /// 「番号 0 R」形式の参照を読む
    mutating func readReference() -> Int? {
        guard let number = readInteger(), readInteger() == 0, consume("R") else { return nil }
        return number
    }

    /// 辞書を読み、各項目の値の範囲を返す
    mutating func readDictionary() -> [DictionaryEntry]? {
        guard consume("<<") else { return nil }
        var entries: [DictionaryEntry] = []
        while !consume(">>") {
            skipSpaces()
            guard position < bytes.count, bytes[position] == UInt8(ascii: "/") else { return nil }
            let keyStart = position + 1
            guard skipRegularToken() else { return nil }
            let key = String(decoding: bytes[keyStart..<position], as: UTF8.self)
            skipSpaces()
            let valueStart = position
            guard skipValue(depth: 0) else { return nil }
            entries.append(DictionaryEntry(key: key, value: valueStart..<position))
        }
        return entries
    }

    /// 名前・数値・キーワードを1つ読み飛ばす
    private mutating func skipRegularToken() -> Bool {
        let start = position
        position += 1
        while position < bytes.count, !Self.isSpace(bytes[position]), !Self.isDelimiter(bytes[position]) {
            position += 1
        }
        return position > start && position < bytes.count
    }

    private mutating func skipValue(depth: Int) -> Bool {
        skipSpaces()
        guard depth < 64, position < bytes.count else { return false }
        switch bytes[position] {
        case UInt8(ascii: "("):
            var nesting = 0
            while position < bytes.count {
                switch bytes[position] {
                case UInt8(ascii: "\\"): position += 1
                case UInt8(ascii: "("): nesting += 1
                case UInt8(ascii: ")"): nesting -= 1
                default: break
                }
                position += 1
                if nesting == 0 { return true }
            }
            return false

        case UInt8(ascii: "["):
            position += 1
            while !consume("]") {
                guard skipValue(depth: depth + 1) else { return false }
            }
            return true

        case UInt8(ascii: "<"):
            if position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: "<") {
                position += 2
                while !consume(">>") {
                    guard skipValue(depth: depth + 1) else { return false }
                }
                return true
            }
            while position < bytes.count, bytes[position] != UInt8(ascii: ">") { position += 1 }
            position += 1
            return position <= bytes.count

        case UInt8(ascii: ")"), UInt8(ascii: ">"), UInt8(ascii: "]"):
            return false

        default:
            let isNumber = (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(bytes[position])
            guard skipRegularToken() else { return false }
            // 整数の後に「0 R」が続く場合は参照としてまとめて扱う
            if isNumber {
                var lookahead = self
                if lookahead.readInteger() != nil, lookahead.consume("R") { self = lookahead }
            }
            return true
        }
    }
}
