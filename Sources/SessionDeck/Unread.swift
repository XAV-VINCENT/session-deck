import Foundation

/// The sessions Claude Desktop shows with a blue unread dot in its sidebar.
///
/// The sidebar keeps them in its Local Storage, `epitaxy-unread-v1` on the `https://claude.ai` origin:
/// `{"state":{"unreadIds":["local_..."],"explicitUnreadIds":[...]}}`. Local Storage is a LevelDB folder,
/// so this reads its tables (`.ldb`, blocks optionally Snappy-compressed) and its write-ahead log (`.log`)
/// read-only, and keeps the newest write of that one key. Parsed again only when a file in the folder changes.
final class UnreadReader {
    private var cache: [String: (signature: String, ids: Set<String>?)] = [:]

    /// `nil` when the folder or the key cannot be read: the deck then shows no unread state for that profile.
    func ids(dataDir: URL) -> Set<String>? {
        let folder = dataDir.appendingPathComponent("Local Storage/leveldb")
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".ldb") || $0.hasSuffix(".log") }
            .sorted()
        let signature = files.map { name -> String in
            let values = try? folder.appendingPathComponent(name).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return "\(name):\(values?.fileSize ?? 0):\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "|")
        if let hit = cache[folder.path], hit.signature == signature { return hit.ids }

        var newest: LevelDB.Write?
        for name in files {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent(name)) else { continue }
            let bytes = [UInt8](data)
            let writes = name.hasSuffix(".ldb") ? LevelDB.tableWrites(bytes, keySuffix: Self.key) : LevelDB.logWrites(bytes, keySuffix: Self.key)
            for write in writes where write.sequence >= (newest?.sequence ?? 0) {
                newest = write
            }
        }
        let ids = newest.map { Self.decode($0.value) } ?? nil
        cache[folder.path] = (signature, ids)
        return ids
    }

    private static let key = Array("epitaxy-unread-v1".utf8)

    /// A Local Storage value starts with 0 (UTF-16LE text) or 1 (Latin-1 text). A deleted key reads as no unread.
    private static func decode(_ value: Data?) -> Set<String>? {
        guard let value else { return [] }
        guard let first = value.first else { return nil }
        let body = value.dropFirst()
        guard let text = first == 0 ? String(data: body, encoding: .utf16LittleEndian) : String(data: body, encoding: .isoLatin1),
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let state = json["state"] as? [String: Any] else { return nil }
        let unread = state["unreadIds"] as? [String] ?? []
        let explicit = state["explicitUnreadIds"] as? [String] ?? []
        return Set(unread + explicit)
    }
}

/// Just enough of the LevelDB file formats to find one key. Any malformed part is skipped, never trusted.
enum LevelDB {
    struct Write {
        let sequence: UInt64
        /// `nil`: the key was deleted.
        let value: Data?
    }

    /// Writes in a table file: footer, index block, then the data blocks it points to.
    static func tableWrites(_ file: [UInt8], keySuffix: [UInt8]) -> [Write] {
        guard file.count >= 48 else { return [] }
        var reader = Reader(file, at: file.count - 48)
        guard reader.varint() != nil, reader.varint() != nil,
              let indexOffset = reader.varint(), let indexSize = reader.varint(),
              let index = block(file, offset: indexOffset, size: indexSize) else { return [] }
        var writes: [Write] = []
        for (_, handle) in entries(index) {
            var handleReader = Reader(Array(handle), at: 0)
            guard let offset = handleReader.varint(), let size = handleReader.varint(),
                  let data = block(file, offset: offset, size: size) else { continue }
            for (internalKey, value) in entries(data) where internalKey.count > 8 {
                let userKey = internalKey.dropLast(8)
                guard userKey.ends(with: keySuffix) else { continue }
                let tag = littleEndian(internalKey.suffix(8))
                writes.append(Write(sequence: tag >> 8, value: tag & 0xFF == 1 ? Data(value) : nil))
            }
        }
        return writes
    }

    /// Writes in a log file: 32 KiB blocks of records, each record a write batch.
    static func logWrites(_ file: [UInt8], keySuffix: [UInt8]) -> [Write] {
        var batches: [[UInt8]] = []
        var pending: [UInt8] = []
        var position = 0
        while position + 7 <= file.count {
            let left = 32768 - position % 32768
            if left < 7 { position += left; continue }
            let length = Int(littleEndian(file[position + 4..<position + 6]))
            let type = file[position + 6]
            let start = position + 7
            guard type != 0, start + length <= file.count else { break }
            let chunk = Array(file[start..<start + length])
            position = start + length
            switch type {
            case 1: batches.append(chunk)
            case 2: pending = chunk
            case 3: pending += chunk
            case 4: batches.append(pending + chunk); pending = []
            default: break
            }
        }
        var writes: [Write] = []
        for batch in batches where batch.count >= 12 {
            var reader = Reader(batch, at: 0)
            guard let sequence = reader.bytes(8).map(littleEndian), let count = reader.bytes(4).map(littleEndian) else { continue }
            for index in 0..<count {
                guard let kind = reader.byte(), let key = reader.slice() else { break }
                var value: [UInt8]?
                if kind == 1 {
                    guard let bytes = reader.slice() else { break }
                    value = bytes
                }
                if key.ends(with: keySuffix) {
                    writes.append(Write(sequence: sequence &+ index, value: value.map { Data($0) }))
                }
            }
        }
        return writes
    }

    /// A block's bytes, decompressed when its trailer says Snappy (type 1).
    private static func block(_ file: [UInt8], offset: UInt64, size: UInt64) -> [UInt8]? {
        let start = Int(clamping: offset), length = Int(clamping: size)
        guard start <= file.count, length <= file.count - start - 5 else { return nil }
        let data = Array(file[start..<start + length])
        switch file[start + length] {
        case 0: return data
        case 1: return Snappy.decompress(data)
        default: return nil
        }
    }

    /// Key/value pairs of a block, undoing the shared-prefix key compression.
    private static func entries(_ block: [UInt8]) -> [([UInt8], ArraySlice<UInt8>)] {
        guard block.count >= 4 else { return [] }
        let restarts = Int(littleEndian(block.suffix(4)))
        let end = block.count - 4 - 4 * restarts
        guard end >= 0 else { return [] }
        var reader = Reader(block, at: 0)
        var key: [UInt8] = []
        var result: [([UInt8], ArraySlice<UInt8>)] = []
        while reader.position < end {
            guard let shared = reader.varint(), let unshared = reader.varint(), let valueLength = reader.varint(),
                  shared <= UInt64(key.count),
                  let suffix = reader.bytes(Int(clamping: unshared)), let value = reader.bytes(Int(clamping: valueLength)) else { break }
            key = Array(key.prefix(Int(shared))) + suffix
            result.append((key, value))
        }
        return result
    }
}

/// Snappy decompression (the raw format LevelDB uses for blocks).
enum Snappy {
    static func decompress(_ input: [UInt8]) -> [UInt8]? {
        var reader = Reader(input, at: 0)
        guard let expected = reader.varint(), expected < 64 << 20 else { return nil }
        var output: [UInt8] = []
        output.reserveCapacity(Int(expected))
        while let tag = reader.byte() {
            let length: Int
            let offset: Int
            switch tag & 3 {
            case 0:
                var literalLength = Int(tag >> 2)
                if literalLength >= 60 {
                    guard let extra = reader.bytes(literalLength - 59) else { return nil }
                    literalLength = Int(littleEndian(extra))
                }
                guard let literal = reader.bytes(literalLength + 1) else { return nil }
                output += literal
                continue
            case 1:
                guard let next = reader.byte() else { return nil }
                length = Int((tag >> 2) & 7) + 4
                offset = Int(tag >> 5) << 8 | Int(next)
            case 2:
                guard let bytes = reader.bytes(2) else { return nil }
                length = Int(tag >> 2) + 1
                offset = Int(littleEndian(bytes))
            default:
                guard let bytes = reader.bytes(4) else { return nil }
                length = Int(tag >> 2) + 1
                offset = Int(littleEndian(bytes))
            }
            guard offset > 0, offset <= output.count else { return nil }
            for _ in 0..<length { output.append(output[output.count - offset]) }
        }
        return output.count == Int(expected) ? output : nil
    }
}

/// Bounds-checked reading: every accessor returns `nil` instead of reading past the end.
struct Reader {
    let bytes: [UInt8]
    var position: Int

    init(_ bytes: [UInt8], at position: Int) {
        self.bytes = bytes
        self.position = position
    }

    mutating func byte() -> UInt8? {
        guard position < bytes.count else { return nil }
        defer { position += 1 }
        return bytes[position]
    }

    mutating func bytes(_ count: Int) -> ArraySlice<UInt8>? {
        guard count >= 0, count <= bytes.count - position else { return nil }
        defer { position += count }
        return bytes[position..<position + count]
    }

    mutating func varint() -> UInt64? {
        var result: UInt64 = 0
        for shift in stride(from: 0, to: 64, by: 7) {
            guard let byte = byte() else { return nil }
            result |= UInt64(byte & 0x7F) << UInt64(shift)
            if byte < 0x80 { return result }
        }
        return nil
    }

    /// A varint length, then that many bytes.
    mutating func slice() -> [UInt8]? {
        guard let length = varint(), let data = bytes(Int(clamping: length)) else { return nil }
        return Array(data)
    }
}

/// Up to 8 bytes, least significant first, as one number.
private func littleEndian<Bytes: Sequence>(_ bytes: Bytes) -> UInt64 where Bytes.Element == UInt8 {
    bytes.enumerated().reduce(0) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
}

private extension Collection where Element == UInt8 {
    func ends(with suffix: [UInt8]) -> Bool {
        count >= suffix.count && self.suffix(suffix.count).elementsEqual(suffix)
    }
}
