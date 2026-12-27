import Foundation
import zlib

/// 可逆圧縮（zlib形式）を全コアへ分割して行う
///
/// 行をまとめた帯ごとに独立して圧縮し、連結すると1本の正しいzlibストリームになる。
enum ParallelDeflate {
    /// 1つの帯に割り当てる圧縮前バイト数の目安
    private static let stripByteCount = 1 << 20

    /// PNG予測器（PDFの /Predictor 15）を適用した行データを圧縮する
    /// - Parameters:
    ///   - rowBytes: 1行のバイト数（予測器の種別バイトを含まない）
    ///   - bytesPerPixel: 左隣の画素までのバイト数
    ///   - fillRow: 指定行の画素を書き込む処理。複数スレッドから呼ばれる
    static func compressRows(
        rowCount: Int,
        rowBytes: Int,
        bytesPerPixel: Int,
        fillRow: (_ row: Int, _ destination: UnsafeMutablePointer<UInt8>) -> Void
    ) -> Data? {
        guard rowCount > 0, rowBytes > 0 else { return nil }
        let rowsPerStrip = max(1, stripByteCount / (rowBytes + 1))
        let stripCount = (rowCount + rowsPerStrip - 1) / rowsPerStrip
        var strips = [Strip?](repeating: nil, count: stripCount)

        strips.withUnsafeMutableBufferPointer { buffer in
            let output = UncheckedBox(buffer)
            DispatchQueue.concurrentPerform(iterations: stripCount) { index in
                let start = index * rowsPerStrip
                let end = min(start + rowsPerStrip, rowCount)
                output.value[index] = compressStrip(
                    rows: start..<end,
                    isLast: index == stripCount - 1,
                    rowBytes: rowBytes,
                    bytesPerPixel: bytesPerPixel,
                    fillRow: fillRow
                )
            }
        }

        var result = Data([0x78, 0x01])
        result.reserveCapacity(strips.reduce(6) { $0 + ($1?.data.count ?? 0) })
        var checksum = adler32(0, nil, 0)
        for strip in strips {
            guard let strip else { return nil }
            result.append(strip.data)
            checksum = adler32_combine(checksum, strip.checksum, strip.sourceByteCount)
        }
        withUnsafeBytes(of: UInt32(truncatingIfNeeded: checksum).bigEndian) {
            result.append(contentsOf: $0)
        }
        return result
    }

    private struct Strip {
        let data: Data
        let checksum: uLong
        let sourceByteCount: Int
    }

    private static func compressStrip(
        rows: Range<Int>,
        isLast: Bool,
        rowBytes: Int,
        bytesPerPixel: Int,
        fillRow: (_ row: Int, _ destination: UnsafeMutablePointer<UInt8>) -> Void
    ) -> Strip? {
        let filteredCount = rows.count * (rowBytes + 1)
        let filtered = UnsafeMutablePointer<UInt8>.allocate(capacity: filteredCount)
        // 先頭に0の画素を置き、左端でも分岐なしで左隣を参照できるようにする
        let paddedRowBytes = rowBytes + bytesPerPixel
        let work = UnsafeMutablePointer<UInt8>.allocate(capacity: paddedRowBytes * 2)
        work.initialize(repeating: 0, count: paddedRowBytes * 2)
        defer {
            filtered.deallocate()
            work.deallocate()
        }

        var previous = work + bytesPerPixel
        var current = work + paddedRowBytes + bytesPerPixel
        if rows.lowerBound > 0 {
            fillRow(rows.lowerBound - 1, previous)
        }
        for (offset, row) in rows.enumerated() {
            fillRow(row, current)
            filterRow(
                current: current,
                previous: previous,
                rowBytes: rowBytes,
                bytesPerPixel: bytesPerPixel,
                output: filtered + offset * (rowBytes + 1)
            )
            swap(&previous, &current)
        }

        guard let data = deflateRaw(
            filtered,
            count: filteredCount,
            setting: bestSetting(for: filtered, count: filteredCount),
            isLast: isLast
        ) else {
            return nil
        }
        return Strip(
            data: data,
            checksum: adler32(adler32(0, nil, 0), filtered, uInt(filteredCount)),
            sourceByteCount: filteredCount
        )
    }

    private struct Setting {
        let level: Int32
        let strategy: Int32
    }

    /// 帯の一部を試しに圧縮し、内容に合う方式を選ぶ
    ///
    /// 写真は繰り返しを探しても縮まないため連長圧縮が最も速く小さい。文字や図は繰り返しの探索が効く。
    private static func bestSetting(for source: UnsafeMutablePointer<UInt8>, count: Int) -> Setting {
        let photo = Setting(level: 1, strategy: Z_RLE)
        let graphics = Setting(level: 6, strategy: Z_DEFAULT_STRATEGY)
        let sampleCount = min(count, 32_768)
        let sample = source + (count - sampleCount) / 2
        guard let photoSize = deflateRaw(sample, count: sampleCount, setting: photo, isLast: true)?.count,
              let graphicsSize = deflateRaw(sample, count: sampleCount, setting: graphics, isLast: true)?.count else {
            return photo
        }
        return graphicsSize * 10 < photoSize * 9 ? graphics : photo
    }

    /// - Parameter isLast: falseならバイト境界で閉じ、後ろに次の帯を連結できるようにする
    private static func deflateRaw(
        _ source: UnsafeMutablePointer<UInt8>,
        count: Int,
        setting: Setting,
        isLast: Bool
    ) -> Data? {
        var stream = z_stream()
        guard deflateInit2_(
            &stream, setting.level, Z_DEFLATED, -MAX_WBITS, 9, setting.strategy,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)
        ) == Z_OK else {
            return nil
        }
        defer { deflateEnd(&stream) }

        let capacity = Int(deflateBound(&stream, uLong(count))) + 64
        let compressed = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        defer { compressed.deallocate() }
        stream.next_in = source
        stream.avail_in = uInt(count)
        stream.next_out = compressed
        stream.avail_out = uInt(capacity)
        let status = deflate(&stream, isLast ? Z_FINISH : Z_FULL_FLUSH)
        guard status == (isLast ? Z_STREAM_END : Z_OK), stream.avail_in == 0, stream.avail_out > 0 else {
            return nil
        }
        return Data(bytes: compressed, count: capacity - Int(stream.avail_out))
    }

    /// 差分の絶対値の和が最小になる予測器を行ごとに選ぶ
    private static func filterRow(
        current: UnsafeMutablePointer<UInt8>,
        previous: UnsafeMutablePointer<UInt8>,
        rowBytes: Int,
        bytesPerPixel: Int,
        output: UnsafeMutablePointer<UInt8>
    ) {
        let left = current - bytesPerPixel
        var noneCost: UInt32 = 0
        var subCost: UInt32 = 0
        var upCost: UInt32 = 0
        var averageCost: UInt32 = 0
        for index in 0..<rowBytes {
            let value = current[index]
            let average = UInt8(truncatingIfNeeded: (UInt16(left[index]) &+ UInt16(previous[index])) >> 1)
            noneCost &+= magnitude(value)
            subCost &+= magnitude(value &- left[index])
            upCost &+= magnitude(value &- previous[index])
            averageCost &+= magnitude(value &- average)
        }

        let body = output + 1
        let best = min(noneCost, subCost, upCost, averageCost)
        if best == upCost {
            output[0] = 2
            for index in 0..<rowBytes { body[index] = current[index] &- previous[index] }
        } else if best == subCost {
            output[0] = 1
            for index in 0..<rowBytes { body[index] = current[index] &- left[index] }
        } else if best == averageCost {
            output[0] = 3
            for index in 0..<rowBytes {
                let average = UInt8(truncatingIfNeeded: (UInt16(left[index]) &+ UInt16(previous[index])) >> 1)
                body[index] = current[index] &- average
            }
        } else {
            output[0] = 0
            body.update(from: current, count: rowBytes)
        }
    }

    @inline(__always)
    private static func magnitude(_ value: UInt8) -> UInt32 {
        UInt32(min(value, 0 &- value))
    }
}

/// 書き込み先が重ならないことを呼び出し側が保証する並列処理用の入れ物
struct UncheckedBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
