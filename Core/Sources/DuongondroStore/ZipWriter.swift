import Foundation
import Compression

/// A minimal ZIP writer: stored entries (no compression), enough for an export
/// of a few JSON files and photos. No dependency, so the format stays checkable.
public struct ZipWriter {
    private var data = Data()
    private var central = Data()
    private var count: UInt16 = 0

    public init() {}

    public mutating func add(_ name: String, _ contents: Data, modified: Date = Date()) {
        let nameBytes = Data(name.utf8)
        let crc = CRC32.checksum(contents)
        let (time, date) = Self.dosTimestamp(modified)
        let offset = UInt32(data.count)

        var local = Data()
        local.append(le32: 0x0403_4B50)
        local.append(le16: 20)          // version needed
        local.append(le16: 0x0800)      // UTF-8 names
        local.append(le16: 0)           // stored
        local.append(le16: time)
        local.append(le16: date)
        local.append(le32: crc)
        local.append(le32: UInt32(contents.count))
        local.append(le32: UInt32(contents.count))
        local.append(le16: UInt16(nameBytes.count))
        local.append(le16: 0)
        data.append(local)
        data.append(nameBytes)
        data.append(contents)

        var entry = Data()
        entry.append(le32: 0x0201_4B50)
        entry.append(le16: 20)          // version made by
        entry.append(le16: 20)
        entry.append(le16: 0x0800)
        entry.append(le16: 0)
        entry.append(le16: time)
        entry.append(le16: date)
        entry.append(le32: crc)
        entry.append(le32: UInt32(contents.count))
        entry.append(le32: UInt32(contents.count))
        entry.append(le16: UInt16(nameBytes.count))
        entry.append(le16: 0)           // extra
        entry.append(le16: 0)           // comment
        entry.append(le16: 0)           // disk
        entry.append(le16: 0)           // internal attributes
        entry.append(le32: 0)           // external attributes
        entry.append(le32: offset)
        central.append(entry)
        central.append(nameBytes)
        count += 1
    }

    public func finish() -> Data {
        var out = data
        let centralOffset = UInt32(out.count)
        out.append(central)
        out.append(le32: 0x0605_4B50)
        out.append(le16: 0)
        out.append(le16: 0)
        out.append(le16: count)
        out.append(le16: count)
        out.append(le32: UInt32(central.count))
        out.append(le32: centralOffset)
        out.append(le16: 0)
        return out
    }

    static func dosTimestamp(_ date: Date) -> (time: UInt16, date: UInt16) {
        let c = Calendar.gregorian(in: .current).dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let hour: Int = c.hour ?? 0, minute: Int = c.minute ?? 0, second: Int = c.second ?? 0
        let year: Int = max(0, (c.year ?? 1980) - 1980), month: Int = c.month ?? 1, day: Int = c.day ?? 1
        let time = UInt16(truncatingIfNeeded: (hour << 11) | (minute << 5) | (second / 2))
        let dosDate = UInt16(truncatingIfNeeded: (year << 9) | (month << 5) | day)
        return (time, dosDate)
    }
}

enum CRC32 {
    static let table: [UInt32] = (0..<256).map { i -> UInt32 in
        var c = UInt32(i)
        for _ in 0..<8 { c = c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
        return c
    }

    static func checksum(_ data: Data) -> UInt32 {
        var c: UInt32 = 0xFFFF_FFFF
        for byte in data { c = table[Int((c ^ UInt32(byte)) & 0xFF)] ^ (c >> 8) }
        return c ^ 0xFFFF_FFFF
    }
}

private extension Data {
    mutating func append(le16 v: UInt16) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }
    mutating func append(le32 v: UInt32) { Swift.withUnsafeBytes(of: v.littleEndian) { append(contentsOf: $0) } }

    func readLE16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= count else { return nil }
        return UInt16(self[startIndex + offset]) | (UInt16(self[startIndex + offset + 1]) << 8)
    }

    func readLE32(at offset: Int) -> UInt32? {
        guard offset >= 0, offset + 4 <= count else { return nil }
        return UInt32(self[startIndex + offset])
            | (UInt32(self[startIndex + offset + 1]) << 8)
            | (UInt32(self[startIndex + offset + 2]) << 16)
            | (UInt32(self[startIndex + offset + 3]) << 24)
    }
}

/// Minimal ZIP reader supporting stored (method 0) and raw-deflated (method 8) entries
/// via the Central Directory, so archives written by either iOS or Android's ZipOutputStream open cleanly.
public enum ZipReader {
    public enum Error: Swift.Error, LocalizedError {
        case invalidArchive
        case unsupportedCompression(UInt16)
        case decompressionFailed

        public var errorDescription: String? {
            switch self {
            case .invalidArchive: return "Not a valid ZIP archive."
            case .unsupportedCompression(let m): return "Unsupported ZIP compression method (\(m))."
            case .decompressionFailed: return "Could not decompress ZIP entry."
            }
        }
    }

    /// Reads the entry whose basename matches `fileName` (e.g. `"practice.json"`), or returns nil if absent.
    public static func readEntry(named fileName: String, from data: Data) throws -> Data? {
        for entry in try readAllEntries(from: data) {
            let baseName = entry.name.split(separator: "/").last.map(String.init) ?? entry.name
            if !entry.name.hasSuffix("/"), baseName == fileName {
                return entry.data
            }
        }
        return nil
    }

    /// Reads all non-directory entries from a ZIP archive via its Central Directory.
    public static func readAllEntries(from data: Data) throws -> [(name: String, data: Data)] {
        guard data.count >= 22 else { throw Error.invalidArchive }
        // Locate End of Central Directory (0x06054b50), searching backwards within the last 64 KiB + 22 bytes.
        let searchStart = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var pos = data.count - 22
        while pos >= searchStart {
            if data.readLE32(at: pos) == 0x0605_4B50 {
                eocdOffset = pos
                break
            }
            pos -= 1
        }
        guard let eocd = eocdOffset,
              let totalEntries = data.readLE16(at: eocd + 10),
              let cdSize = data.readLE32(at: eocd + 12),
              let cdOffset = data.readLE32(at: eocd + 16) else {
            throw Error.invalidArchive
        }
        let cdEnd = Int(cdOffset) + Int(cdSize)
        guard Int(cdOffset) >= 0, cdEnd <= data.count else { throw Error.invalidArchive }

        var results: [(name: String, data: Data)] = []
        var cursor = Int(cdOffset)
        for _ in 0..<Int(totalEntries) {
            guard cursor + 46 <= cdEnd,
                  data.readLE32(at: cursor) == 0x0201_4B50,
                  let method = data.readLE16(at: cursor + 10),
                  let compSize = data.readLE32(at: cursor + 20),
                  let uncompSize = data.readLE32(at: cursor + 24),
                  let nameLen = data.readLE16(at: cursor + 28),
                  let extraLen = data.readLE16(at: cursor + 30),
                  let commentLen = data.readLE16(at: cursor + 32),
                  let localHeaderOffset = data.readLE32(at: cursor + 42) else {
                throw Error.invalidArchive
            }
            let nameStart = cursor + 46
            let nameEnd = nameStart + Int(nameLen)
            guard nameEnd <= cdEnd else { throw Error.invalidArchive }
            let entryName = String(decoding: data[data.startIndex + nameStart ..< data.startIndex + nameEnd], as: UTF8.self)
            cursor = nameEnd + Int(extraLen) + Int(commentLen)

            if entryName.hasSuffix("/") { continue }

            let lh = Int(localHeaderOffset)
            guard lh + 30 <= data.count,
                  data.readLE32(at: lh) == 0x0403_4B50,
                  let lhNameLen = data.readLE16(at: lh + 26),
                  let lhExtraLen = data.readLE16(at: lh + 28) else {
                throw Error.invalidArchive
            }
            let payloadStart = lh + 30 + Int(lhNameLen) + Int(lhExtraLen)
            let payloadEnd = payloadStart + Int(compSize)
            guard payloadEnd <= data.count else { throw Error.invalidArchive }
            let payload = data[data.startIndex + payloadStart ..< data.startIndex + payloadEnd]

            let entryData: Data
            switch method {
            case 0:
                entryData = Data(payload)
            case 8:
                entryData = try inflateRaw(Data(payload), expectedSize: Int(uncompSize))
            default:
                throw Error.unsupportedCompression(method)
            }
            results.append((entryName, entryData))
        }
        return results
    }

    private static func inflateRaw(_ compressed: Data, expectedSize: Int) throws -> Data {
        if compressed.isEmpty && expectedSize == 0 { return Data() }
        // Guard against absurdly large allocation from corrupt headers; grow buffer if needed.
        var capacity = max(expectedSize, 4096)
        if capacity > 64 * 1024 * 1024 { capacity = 64 * 1024 * 1024 }
        return try compressed.withUnsafeBytes { srcRaw -> Data in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else { throw Error.decompressionFailed }
            var out = Data(count: capacity)
            let written = out.withUnsafeMutableBytes { dstRaw -> Int in
                guard let dstPtr = dstRaw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dstPtr, capacity, srcPtr, compressed.count, nil, COMPRESSION_ZLIB)
            }
            guard written > 0 else { throw Error.decompressionFailed }
            out.count = written
            return out
        }
    }
}
