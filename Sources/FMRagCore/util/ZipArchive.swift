import Compression
import Foundation

/// Reads single files out of a ZIP archive held in memory.
///
/// ## Overview
///
/// Word (`.docx`) and OpenDocument (`.odt`) files are ZIP archives with the text in one XML
/// file. Apple's frameworks have no public ZIP reader, so this type reads the little that
/// ``OfficeText`` needs: it finds an entry in the archive's central directory and returns its
/// contents. Decompression is done by the system's Compression framework.
///
/// ## Limitations
///
/// Only stored and deflated entries are supported, which is what office documents use.
/// Encrypted entries, ZIP64 and archives in several parts are not; ``contents(of:)``
/// returns `nil` for them. Checksums aren't verified.
///
/// Every offset comes from the file and may be wrong, so each read is bounds-checked: a
/// damaged archive gives `nil`, never a crash.
struct ZipArchive {
    /// Largest entry that is unpacked, in bytes. A small damaged or hostile file could
    /// otherwise claim any size and use up the memory.
    static let maxEntrySize = 128 * 1024 * 1024

    private let bytes: [UInt8]

    /// Creates a reader for `data`; nothing is read until ``contents(of:)`` is called.
    init(_ data: Data) {
        bytes = [UInt8](data)
    }

    /// The uncompressed contents of the entry called `name`.
    ///
    /// - Parameter name: The entry's full path in the archive, such as `word/document.xml`.
    /// - Returns: `nil` when `bytes` isn't a ZIP archive, has no such entry, or the entry
    ///   can't be unpacked.
    func contents(of name: String) -> Data? {
        guard let end = endOfCentralDirectory(),
              let count = uint16(at: end + 10), var entry = uint32(at: end + 16) else { return nil }
        let wanted = Array(name.utf8)
        for _ in 0..<count {
            guard uint32(at: entry) == 0x0201_4B50,
                  let flags = uint16(at: entry + 8), let method = uint16(at: entry + 10),
                  let packedSize = uint32(at: entry + 20), let size = uint32(at: entry + 24),
                  let nameLength = uint16(at: entry + 28), let extraLength = uint16(at: entry + 30),
                  let commentLength = uint16(at: entry + 32), let header = uint32(at: entry + 42),
                  let entryName = slice(at: entry + 46, count: nameLength) else { return nil }
            if entryName.elementsEqual(wanted) {
                guard flags & 1 == 0 else { return nil }   // encrypted
                return unpack(header: header, method: method, packedSize: packedSize, size: size)
            }
            entry += 46 + nameLength + extraLength + commentLength
        }
        return nil
    }

    // MARK: - Reading

    /// The offset of the end-of-central-directory record: the last one in the file, because
    /// only a comment of at most 65,535 bytes can follow it.
    private func endOfCentralDirectory() -> Int? {
        let last = bytes.count - 22
        guard last >= 0 else { return nil }
        return stride(from: last, through: max(0, last - 0xFFFF), by: -1).first { uint32(at: $0) == 0x0605_4B50 }
    }

    /// Unpacks the entry whose local header is at `header`.
    private func unpack(header: Int, method: Int, packedSize: Int, size: Int) -> Data? {
        // The local header repeats the name and can have a different extra field.
        guard uint32(at: header) == 0x0403_4B50, size <= Self.maxEntrySize,
              let nameLength = uint16(at: header + 26), let extraLength = uint16(at: header + 28),
              let packed = slice(at: header + 30 + nameLength + extraLength, count: packedSize) else { return nil }
        switch method {
        case 0:
            return Data(packed)
        case 8:
            guard size > 0 else { return Data() }
            // COMPRESSION_ZLIB is raw deflate, without the zlib header, as ZIP uses it.
            var result = Data(count: size)
            let written = result.withUnsafeMutableBytes { target in
                packed.withUnsafeBufferPointer { source -> Int in
                    guard let from = source.baseAddress,
                          let to = target.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                    return compression_decode_buffer(to, size, from, source.count, nil, COMPRESSION_ZLIB)
                }
            }
            return written == size ? result : nil
        default:
            return nil
        }
    }

    /// `count` bytes from `offset`, or `nil` if they aren't all inside the file.
    private func slice(at offset: Int, count: Int) -> ArraySlice<UInt8>? {
        guard offset >= 0, count >= 0, offset <= bytes.count - count else { return nil }
        return bytes[offset..<offset + count]
    }

    private func uint16(at offset: Int) -> Int? {
        slice(at: offset, count: 2).map { $0.reversed().reduce(0) { $0 << 8 | Int($1) } }
    }

    private func uint32(at offset: Int) -> Int? {
        slice(at: offset, count: 4).map { $0.reversed().reduce(0) { $0 << 8 | Int($1) } }
    }
}
