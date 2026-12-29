import Foundation

/// One IFD entry: the tag, its type, how many values, and the 4 value bytes (which
/// hold the value itself when it fits, or an offset to it when it does not).
struct TiffEntry {
    let tag: UInt16
    let type: UInt16
    let count: Int
    let value: [UInt8]
}

/// One image file directory.
struct TiffIfd {
    let entries: [UInt16: TiffEntry]

    func has(_ tag: UInt16) -> Bool { entries[tag] != nil }
}

/// A bounded reader for the TIFF structure underneath a DNG. Everything it returns
/// has been checked against the length of the file and a sanity ceiling, so a
/// malformed or hostile file yields nils and empty arrays rather than a crash.
///
/// Only the ranges asked for are read, never the whole file. The Swift counterpart
/// of the Windows client's `TiffReader.cs`; keep the two in step.
final class TiffReader {
    private static let maxEntriesPerIfd = 512

    let littleEndian: Bool
    let firstIfd: Int
    let length: Int

    private let source: (Int, Int) -> [UInt8]?

    /// Reads the 8-byte header; nil when this is not a classic TIFF.
    convenience init?(data: Data) {
        self.init(length: data.count) { offset, count in
            let start = data.startIndex + offset
            return [UInt8](data[start..<start + count])
        }
    }

    /// Reads from a file. The handle is closed with the last reference to the reader.
    convenience init?(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        let end = try handle.seekToEnd()
        guard let length = Int(exactly: end) else { return nil }
        self.init(length: length) { offset, count in
            do {
                try handle.seek(toOffset: UInt64(offset))
                guard let data = try handle.read(upToCount: count), data.count == count else { return nil }
                return [UInt8](data)
            } catch {
                return nil
            }
        }
    }

    private init?(length: Int, source: @escaping (Int, Int) -> [UInt8]?) {
        guard length >= 8, let header = source(0, 8) else { return nil }

        // "II" little-endian or "MM" big-endian, then the magic 42.
        switch (header[0], header[1]) {
        case (0x49, 0x49): littleEndian = true
        case (0x4D, 0x4D): littleEndian = false
        default: return nil
        }
        guard Self.uint16(header, 2, littleEndian) == 42 else { return nil }

        self.length = length
        self.source = source
        firstIfd = Int(Self.uint32(header, 4, littleEndian))
    }

    func readIfd(at offset: Int) -> TiffIfd? {
        guard let countBytes = read(at: offset, count: 2) else { return nil }
        let count = Int(Self.uint16(countBytes, 0, littleEndian))
        guard count > 0, count <= Self.maxEntriesPerIfd,
              let table = read(at: offset + 2, count: count * 12 + 4) else { return nil }

        var entries: [UInt16: TiffEntry] = [:]
        for i in 0..<count {
            let p = i * 12
            let entry = TiffEntry(
                tag: Self.uint16(table, p, littleEndian),
                type: Self.uint16(table, p + 2, littleEndian),
                count: Int(Self.uint32(table, p + 4, littleEndian)),
                value: Array(table[(p + 8)..<(p + 12)])
            )
            entries[entry.tag] = entry
        }
        return TiffIfd(entries: entries)
    }

    /// All values of an integer tag. Empty for an absent tag, a type that is not an
    /// integer, more than `maxValues` values, or a block that does not fit the file.
    func values(_ ifd: TiffIfd, _ tag: UInt16, maxValues: Int = 256) -> [Int] {
        guard let entry = ifd.entries[tag], Self.isInteger(entry.type),
              let data = bytes(ifd, tag, maxValues: maxValues) else { return [] }

        let size = Self.typeSize(entry.type)
        return (0..<entry.count).map { i in
            switch size {
            case 1: return Int(data[i])
            case 2: return Int(Self.uint16(data, i * 2, littleEndian))
            default: return Int(Self.uint32(data, i * 4, littleEndian))
            }
        }
    }

    /// All values of a numeric tag as doubles, including the rational types.
    func numbers(_ ifd: TiffIfd, _ tag: UInt16, maxValues: Int = 256) -> [Double] {
        guard let entry = ifd.entries[tag] else { return [] }
        guard entry.type == 5 || entry.type == 10 else {
            return values(ifd, tag, maxValues: maxValues).map(Double.init)
        }
        guard let data = bytes(ifd, tag, maxValues: maxValues) else { return [] }

        return (0..<entry.count).map { i in
            let top = Self.uint32(data, i * 8, littleEndian)
            let bottom = Self.uint32(data, i * 8 + 4, littleEndian)
            guard bottom != 0 else { return 0 }
            return entry.type == 5
                ? Double(top) / Double(bottom)
                : Double(Int32(bitPattern: top)) / Double(Int32(bitPattern: bottom))
        }
    }

    func scalar(_ ifd: TiffIfd, _ tag: UInt16) -> Int? {
        values(ifd, tag).first
    }

    /// A tag's value bytes exactly as stored, in the file's own byte order.
    func bytes(_ ifd: TiffIfd, _ tag: UInt16, maxValues: Int) -> [UInt8]? {
        guard let entry = ifd.entries[tag] else { return nil }
        let size = Self.typeSize(entry.type)
        guard size > 0, entry.count > 0, entry.count <= maxValues else { return nil }

        let total = size * entry.count
        if total <= 4 { return Array(entry.value[..<total]) }
        return read(at: Int(Self.uint32(entry.value, 0, littleEndian)), count: total)
    }

    /// Exactly `count` bytes at `offset`, or nil when that range is outside the file.
    func read(at offset: Int, count: Int) -> [UInt8]? {
        guard offset >= 0, count > 0, offset <= length, count <= length - offset else { return nil }
        return source(offset, count)
    }

    /// Bytes per value for each TIFF type; 0 for one that does not exist.
    static func typeSize(_ type: UInt16) -> Int {
        switch type {
        case 1, 2, 6, 7: return 1    // BYTE, ASCII, SBYTE, UNDEFINED
        case 3, 8: return 2          // SHORT, SSHORT
        case 4, 9, 11, 13: return 4  // LONG, SLONG, FLOAT, IFD
        case 5, 10, 12: return 8     // RATIONAL, SRATIONAL, DOUBLE
        default: return 0
        }
    }

    private static func isInteger(_ type: UInt16) -> Bool {
        [1, 2, 3, 4, 6, 7, 8, 9, 13].contains(type)
    }

    private static func uint16(_ b: [UInt8], _ i: Int, _ little: Bool) -> UInt16 {
        little ? UInt16(b[i]) | UInt16(b[i + 1]) << 8 : UInt16(b[i]) << 8 | UInt16(b[i + 1])
    }

    private static func uint32(_ b: [UInt8], _ i: Int, _ little: Bool) -> UInt32 {
        let first = UInt32(uint16(b, i, little)), second = UInt32(uint16(b, i + 2, little))
        return little ? first | second << 16 : first << 16 | second
    }
}
