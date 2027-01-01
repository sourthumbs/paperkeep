import Foundation

/// Pure-Swift, zero-dependency RFC-1951 / PKZIP archive writer (STORED method 0, IEEE 802.3 CRC-32, UTF-8 paths).
/// Strictly rejects path traversal (`..`, absolute paths, NUL bytes, duplicate entries) and writes atomically.
public enum StoredZIPWriter {

    public enum ZIPError: Error, LocalizedError, Sendable {
        case invalidEntryPath(String)
        case duplicateEntryPath(String)
        case entryTooLarge

        public var errorDescription: String? {
            switch self {
            case .invalidEntryPath(let p): return "Invalid archive entry path: \(p)"
            case .duplicateEntryPath(let p): return "Duplicate archive entry path: \(p)"
            case .entryTooLarge: return "Archive exceeds 32-bit ZIP size limit."
            }
        }
    }

    public struct Entry: Sendable {
        public let path: String
        public let data: Data

        public init(path: String, data: Data) {
            self.path = path
            self.data = data
        }
    }

    /// Build a complete, standards-compliant ZIP archive in memory (small XML OOXML parts) or write atomically to disk.
    public static func writeArchive(entries: [Entry], to destinationURL: URL) throws {
        let archiveData = try buildArchiveData(entries: entries)
        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: tmp) }
        #if os(iOS)
        try archiveData.write(to: tmp, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try archiveData.write(to: tmp, options: [.atomic])
        #endif
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tmp)
        } else {
            try FileManager.default.moveItem(at: tmp, to: destinationURL)
        }
    }

    public static func buildArchiveData(entries: [Entry]) throws -> Data {
        var seen = Set<String>()
        var output = Data()
        var centralDirectory = Data()

        for entry in entries {
            let path = entry.path
            guard !path.isEmpty,
                  !path.hasPrefix("/"),
                  !path.contains("\\"),
                  !path.contains("\0"),
                  !path.split(separator: "/").contains("..") else {
                throw ZIPError.invalidEntryPath(path)
            }
            guard seen.insert(path).inserted else {
                throw ZIPError.duplicateEntryPath(path)
            }
            guard entry.data.count <= Int(UInt32.max), output.count <= Int(UInt32.max) else {
                throw ZIPError.entryTooLarge
            }

            let nameBytes = Data(path.utf8)
            let crc = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let localOffset = UInt32(output.count)

            // Local File Header (30 bytes + filename)
            output.appendLE(UInt32(0x04034B50)) // signature
            output.appendLE(UInt16(20))         // version needed (2.0)
            output.appendLE(UInt16(0x0800))     // general purpose bit flag: UTF-8 filename
            output.appendLE(UInt16(0))          // compression method: 0 (STORED)
            output.appendLE(UInt16(0))          // mod time
            output.appendLE(UInt16(0x5A21))     // mod date (2025-01-01)
            output.appendLE(crc)                // CRC-32
            output.appendLE(size)               // compressed size
            output.appendLE(size)               // uncompressed size
            output.appendLE(UInt16(nameBytes.count))
            output.appendLE(UInt16(0))          // extra field length
            output.append(nameBytes)
            output.append(entry.data)

            // Central Directory File Header (46 bytes + filename)
            centralDirectory.appendLE(UInt32(0x02014B50)) // signature
            centralDirectory.appendLE(UInt16(20))         // version made by
            centralDirectory.appendLE(UInt16(20))         // version needed
            centralDirectory.appendLE(UInt16(0x0800))     // UTF-8 flag
            centralDirectory.appendLE(UInt16(0))          // method: STORED
            centralDirectory.appendLE(UInt16(0))          // mod time
            centralDirectory.appendLE(UInt16(0x5A21))     // mod date
            centralDirectory.appendLE(crc)                // CRC-32
            centralDirectory.appendLE(size)               // compressed size
            centralDirectory.appendLE(size)               // uncompressed size
            centralDirectory.appendLE(UInt16(nameBytes.count))
            centralDirectory.appendLE(UInt16(0))          // extra length
            centralDirectory.appendLE(UInt16(0))          // comment length
            centralDirectory.appendLE(UInt16(0))          // disk number start
            centralDirectory.appendLE(UInt16(0))          // internal attrs
            centralDirectory.appendLE(UInt32(0))          // external attrs
            centralDirectory.appendLE(localOffset)        // relative offset of local header
            centralDirectory.append(nameBytes)
        }

        let cdOffset = UInt32(output.count)
        let cdSize = UInt32(centralDirectory.count)
        let entryCount = UInt16(entries.count)
        output.append(centralDirectory)

        // End of Central Directory Record (22 bytes)
        output.appendLE(UInt32(0x06054B50))
        output.appendLE(UInt16(0))          // disk number
        output.appendLE(UInt16(0))          // central dir disk
        output.appendLE(entryCount)         // entries on disk
        output.appendLE(entryCount)         // total entries
        output.appendLE(cdSize)             // size of central directory
        output.appendLE(cdOffset)           // offset of central directory
        output.appendLE(UInt16(0))          // zip file comment length

        return output
    }

    /// Standard IEEE 802.3 CRC-32 (verified against zlib / Python zipfile).
    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        for byte in data {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = (crc >> 8) ^ crcTable[idx]
        }
        return crc ^ 0xFFFFFFFF
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()
}

private extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
