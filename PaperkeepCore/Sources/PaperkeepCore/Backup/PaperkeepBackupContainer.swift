import CommonCrypto
import CryptoKit
import Foundation
import Security

public enum BackupContainerError: Error, LocalizedError, Equatable, Sendable {
    case invalidFileFormat
    case unsupportedFormatVersion(Int)
    case passwordRequired
    case incorrectPasswordOrTampered
    case corruptedArchive(String)
    case unsupportedKDFParameters
    case archiveBudgetExceeded
    case invalidEntryPath(String)
    case duplicateEntryPath(String)
    case ioFailure(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFileFormat:
            return "This file is not a valid Paperkeep backup."
        case .unsupportedFormatVersion(let v):
            return "This backup was created by a newer version of Paperkeep (format v\(v)). Please update Paperkeep first."
        case .passwordRequired:
            return "This backup is protected with a password."
        case .incorrectPasswordOrTampered:
            return "The password is incorrect, or this backup file is damaged."
        case .corruptedArchive(let reason):
            return "This backup file is incomplete or damaged (\(reason))."
        case .unsupportedKDFParameters:
            return "This backup uses unsupported security settings."
        case .archiveBudgetExceeded:
            return "This backup exceeds Paperkeep's safe restore limits."
        case .invalidEntryPath:
            return "This backup contains an unsafe file path and was rejected."
        case .duplicateEntryPath:
            return "This backup contains duplicate entries and was rejected."
        case .ioFailure(let msg):
            return "Backup storage error: \(msg)"
        }
    }
}

/// Metadata parsed from the 64-byte outer header of a `.paperkeep` archive without decrypting any user content.
public struct BackupContainerHeader: Equatable, Sendable {
    public static let magic: [UInt8] = [0x50, 0x4B, 0x42, 0x4B] // "PKBK"
    public static let currentFormatVersion: UInt16 = 1
    public static let headerByteLength = 64
    public static let defaultChunkSize: UInt32 = 1_048_576 // 1 MiB plaintext chunks
    public static let defaultKDFIterations: UInt32 = 300_000
    public static let minKDFIterations: UInt32 = 100_000
    public static let maxKDFIterations: UInt32 = 2_000_000
    public static let minChunkSize: UInt32 = 65_536
    public static let maxChunkSize: UInt32 = 4_194_304

    public let formatVersion: UInt16
    public let isEncrypted: Bool
    public let kdfIterations: UInt32
    public let chunkSize: UInt32
    public let salt: Data // 32 bytes
    public let noncePrefix: Data // 8 bytes
    public let rawHeaderBytes: Data // 64 bytes (authenticated as AAD on every chunk!)
}

/// Streaming, memory-bounded, chunked AEAD container (`PKBK` v1) built strictly on Apple CryptoKit (`AES.GCM`, `HKDF<SHA256>`, `SHA256`)
/// and CommonCrypto (`PBKDF2-HMAC-SHA256`).
/// - Supports arbitrarily large multi-gigabyte vaults with O(1) ~2 MiB RAM buffers (no 4 GiB 32-bit ZIP cap!).
/// - Authenticates outer header + chunk index + `isFinal` EOF flag via GCM AAD on every 1 MiB chunk,
///   blocking reordering, truncation, header tampering, and bit-flips immediately.
/// - Zero plaintext document titles, folders, tags, or OCR text ever appear outside the encrypted payload!
public enum PaperkeepBackupContainer {
    private static let hkdfInfo = Data("paperkeep-backup-v1-aes256gcm-stream".utf8)
    private static let flagEncrypted: UInt16 = 0x0001

    /// Read and validate only the 64-byte outer header of a `.paperkeep` file.
    public static func inspectHeader(at url: URL) throws -> BackupContainerHeader {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let headerData = try handle.read(upToCount: BackupContainerHeader.headerByteLength),
              headerData.count == BackupContainerHeader.headerByteLength else {
            throw BackupContainerError.invalidFileFormat
        }
        return try parseHeader(headerData)
    }

    public static func parseHeader(_ data: Data) throws -> BackupContainerHeader {
        guard data.count == BackupContainerHeader.headerByteLength else {
            throw BackupContainerError.invalidFileFormat
        }
        guard Array(data[0..<4]) == BackupContainerHeader.magic else {
            throw BackupContainerError.invalidFileFormat
        }
        let version = data.readLE_UInt16(at: 4)
        guard version == BackupContainerHeader.currentFormatVersion else {
            throw BackupContainerError.unsupportedFormatVersion(Int(version))
        }
        let flags = data.readLE_UInt16(at: 6)
        guard (flags & ~flagEncrypted) == 0 else {
            throw BackupContainerError.unsupportedFormatVersion(Int(version))
        }
        let isEncrypted = (flags & flagEncrypted) != 0
        let kdfIterations = data.readLE_UInt32(at: 8)
        let chunkSize = data.readLE_UInt32(at: 12)
        guard chunkSize >= BackupContainerHeader.minChunkSize && chunkSize <= BackupContainerHeader.maxChunkSize else {
            throw BackupContainerError.unsupportedKDFParameters
        }
        if isEncrypted {
            guard kdfIterations >= BackupContainerHeader.minKDFIterations &&
                  kdfIterations <= BackupContainerHeader.maxKDFIterations else {
                throw BackupContainerError.unsupportedKDFParameters
            }
        }
        let salt = Data(data[16..<48])
        let noncePrefix = Data(data[48..<56])
        return BackupContainerHeader(
            formatVersion: version,
            isEncrypted: isEncrypted,
            kdfIterations: kdfIterations,
            chunkSize: chunkSize,
            salt: salt,
            noncePrefix: noncePrefix,
            rawHeaderBytes: data
        )
    }

    /// Derive the 256-bit AES-GCM stream key from password + 32-byte salt via PBKDF2-HMAC-SHA256 -> HKDF-SHA256.
    /// Applies Unicode NFC canonical normalization (`precomposedStringWithCanonicalMapping`) so composed and
    /// decomposed Unicode passwords (accented characters, password managers) interoperate identically across devices.
    public static func deriveStreamKey(
        password: String,
        salt: Data,
        iterations: UInt32
    ) throws -> SymmetricKey {
        guard salt.count == 32,
              iterations >= BackupContainerHeader.minKDFIterations,
              iterations <= BackupContainerHeader.maxKDFIterations else {
            throw BackupContainerError.unsupportedKDFParameters
        }
        let canonicalPassword = password.precomposedStringWithCanonicalMapping
        let pwdBytes = Array(canonicalPassword.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status: CCCryptorStatus = salt.withUnsafeBytes { saltPtr in
            let saltBase = saltPtr.bindMemory(to: UInt8.self).baseAddress
            return pwdBytes.withUnsafeBufferPointer { pwdPtr in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwdPtr.baseAddress,
                    pwdPtr.count,
                    saltBase,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    iterations,
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw BackupContainerError.ioFailure("Key derivation failed (\(status)).")
        }
        let masterKey = SymmetricKey(data: derived)
        // Zero temporary key material on stack
        for i in derived.indices { derived[i] = 0 }
        return HKDF<SHA256>.deriveKey(
            inputKeyMaterial: masterKey,
            salt: salt,
            info: hkdfInfo,
            outputByteCount: 32
        )
    }

    /// Stream plaintext from `sourceURL` into an authenticated `.paperkeep` container at `destinationURL`
    /// using bounded 1 MiB chunks (never loads whole archive into memory!).
    public static func sealFile(
        from sourceURL: URL,
        to destinationURL: URL,
        password: String?,
        kdfIterations: UInt32 = BackupContainerHeader.defaultKDFIterations,
        chunkSize: UInt32 = BackupContainerHeader.defaultChunkSize
    ) throws {
        let isEncrypted = (password != nil && !(password!.isEmpty))
        let salt = try randomBytes(count: 32)
        let noncePrefix = try randomBytes(count: 8)
        let effectiveIterations: UInt32 = isEncrypted ? kdfIterations : 0

        var headerBytes = Data(capacity: BackupContainerHeader.headerByteLength)
        headerBytes.append(contentsOf: BackupContainerHeader.magic)
        headerBytes.appendLE(BackupContainerHeader.currentFormatVersion)
        headerBytes.appendLE(isEncrypted ? flagEncrypted : UInt16(0))
        headerBytes.appendLE(effectiveIterations)
        headerBytes.appendLE(chunkSize)
        headerBytes.append(salt)
        headerBytes.append(noncePrefix)
        headerBytes.append(Data(repeating: 0, count: 8))
        precondition(headerBytes.count == BackupContainerHeader.headerByteLength)

        let key: SymmetricKey? = isEncrypted
            ? try deriveStreamKey(password: password!, salt: salt, iterations: effectiveIterations)
            : nil

        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let tmpURL = destDir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmpURL) }

        fm.createFile(atPath: tmpURL.path, contents: nil, attributes: fileProtectionAttributes())
        let reader = try FileHandle(forReadingFrom: sourceURL)
        defer { try? reader.close() }
        let writer = try FileHandle(forWritingTo: tmpURL)
        defer { try? writer.close() }

        try writer.write(contentsOf: headerBytes)

        let chunkLimit = Int(chunkSize)
        var chunkIndex: UInt32 = 0
        var nextChunk: Data? = try reader.read(upToCount: chunkLimit) ?? Data()

        while let current = nextChunk {
            let peek = try reader.read(upToCount: chunkLimit)
            let isFinal = (peek == nil || peek!.isEmpty)

            try autoreleasepool {
                if let key {
                    let nonce = try makeChunkNonce(prefix: noncePrefix, index: chunkIndex)
                    let aad = makeChunkAAD(headerBytes: headerBytes, index: chunkIndex, isFinal: isFinal)
                    let sealed = try AES.GCM.seal(current, using: key, nonce: nonce, authenticating: aad)
                    var frame = Data(capacity: 5 + sealed.ciphertext.count + 16)
                    frame.appendLE(UInt32(sealed.ciphertext.count))
                    frame.append(isFinal ? UInt8(1) : UInt8(0))
                    frame.append(sealed.ciphertext)
                    frame.append(sealed.tag)
                    try writer.write(contentsOf: frame)
                } else {
                    var hasher = SHA256()
                    hasher.update(data: makeChunkAAD(headerBytes: headerBytes, index: chunkIndex, isFinal: isFinal))
                    hasher.update(data: current)
                    let digest = Data(hasher.finalize())
                    var frame = Data(capacity: 5 + current.count + 32)
                    frame.appendLE(UInt32(current.count))
                    frame.append(isFinal ? UInt8(1) : UInt8(0))
                    frame.append(current)
                    frame.append(digest)
                    try writer.write(contentsOf: frame)
                }
            }

            if isFinal {
                break
            }
            guard chunkIndex < UInt32.max else {
                throw BackupContainerError.archiveBudgetExceeded
            }
            chunkIndex += 1
            nextChunk = peek
        }

        try writer.synchronize()
        try writer.close()

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: destinationURL)
        }
    }

    /// Stream-verify and open an authenticated `.paperkeep` archive into a quarantined plaintext stream file.
    /// Verifies EVERY chunk's GCM tag (or SHA-256 checksum) AND exact `isFinal == 1` EOF termination
    /// BEFORE returning! Any tamper, truncation, trailing garbage, or wrong password deletes output and throws.
    public static func openFile(
        from archiveURL: URL,
        to destinationURL: URL,
        password: String?,
        maxOutputBytes: UInt64 = 12 * 1024 * 1024 * 1024 // 12 GiB safety ceiling
    ) throws -> BackupContainerHeader {
        let fm = FileManager.default
        let destDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)
        let tmpURL = destDir.appendingPathComponent(".\(destinationURL.lastPathComponent).\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tmpURL) }

        let reader = try FileHandle(forReadingFrom: archiveURL)
        defer { try? reader.close() }
        guard let headerData = try reader.read(upToCount: BackupContainerHeader.headerByteLength),
              headerData.count == BackupContainerHeader.headerByteLength else {
            throw BackupContainerError.invalidFileFormat
        }
        let header = try parseHeader(headerData)

        let key: SymmetricKey?
        if header.isEncrypted {
            guard let password, !password.isEmpty else {
                throw BackupContainerError.passwordRequired
            }
            key = try deriveStreamKey(password: password, salt: header.salt, iterations: header.kdfIterations)
        } else {
            key = nil
        }

        fm.createFile(atPath: tmpURL.path, contents: nil, attributes: fileProtectionAttributes())
        let writer = try FileHandle(forWritingTo: tmpURL)
        defer { try? writer.close() }

        var chunkIndex: UInt32 = 0
        var totalWritten: UInt64 = 0
        var sawFinal = false

        while true {
            guard let prefix = try reader.read(upToCount: 5), !prefix.isEmpty else {
                break
            }
            guard prefix.count == 5 else {
                throw BackupContainerError.corruptedArchive("truncated chunk header")
            }
            let payloadLen = Int(prefix.readLE_UInt32(at: 0))
            let isFinalByte = prefix[4]
            guard isFinalByte == 0 || isFinalByte == 1 else {
                throw BackupContainerError.corruptedArchive("invalid chunk flag")
            }
            let isFinal = (isFinalByte == 1)
            guard payloadLen <= Int(header.chunkSize) else {
                throw BackupContainerError.corruptedArchive("chunk exceeds declared size")
            }

            try autoreleasepool {
                if let key {
                    let needed = payloadLen + 16
                    guard let body = try reader.read(upToCount: needed), body.count == needed else {
                        throw BackupContainerError.corruptedArchive("truncated encrypted chunk")
                    }
                    let ciphertext = body.prefix(payloadLen)
                    let tag = body.suffix(16)
                    let nonce = try makeChunkNonce(prefix: header.noncePrefix, index: chunkIndex)
                    let aad = makeChunkAAD(headerBytes: header.rawHeaderBytes, index: chunkIndex, isFinal: isFinal)
                    do {
                        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
                        let plain = try AES.GCM.open(box, using: key, authenticating: aad)
                        totalWritten += UInt64(plain.count)
                        guard totalWritten <= maxOutputBytes else {
                            throw BackupContainerError.archiveBudgetExceeded
                        }
                        try writer.write(contentsOf: plain)
                    } catch let err as BackupContainerError {
                        throw err
                    } catch {
                        throw BackupContainerError.incorrectPasswordOrTampered
                    }
                } else {
                    let needed = payloadLen + 32
                    guard let body = try reader.read(upToCount: needed), body.count == needed else {
                        throw BackupContainerError.corruptedArchive("truncated chunk payload")
                    }
                    let plain = body.prefix(payloadLen)
                    let expectedDigest = body.suffix(32)
                    var hasher = SHA256()
                    hasher.update(data: makeChunkAAD(headerBytes: header.rawHeaderBytes, index: chunkIndex, isFinal: isFinal))
                    hasher.update(data: plain)
                    let actualDigest = Data(hasher.finalize())
                    guard actualDigest == expectedDigest else {
                        throw BackupContainerError.corruptedArchive("checksum mismatch")
                    }
                    totalWritten += UInt64(plain.count)
                    guard totalWritten <= maxOutputBytes else {
                        throw BackupContainerError.archiveBudgetExceeded
                    }
                    try writer.write(contentsOf: plain)
                }
            }

            if isFinal {
                sawFinal = true
                // Reject trailing unauthenticated bytes after final chunk!
                if let trailing = try reader.read(upToCount: 1), !trailing.isEmpty {
                    throw BackupContainerError.corruptedArchive("unexpected trailing bytes")
                }
                break
            }
            guard chunkIndex < UInt32.max else {
                throw BackupContainerError.archiveBudgetExceeded
            }
            chunkIndex += 1
        }

        guard sawFinal else {
            throw BackupContainerError.corruptedArchive("missing final archive terminator")
        }

        try writer.synchronize()
        try writer.close()

        if fm.fileExists(atPath: destinationURL.path) {
            _ = try fm.replaceItemAt(destinationURL, withItemAt: tmpURL)
        } else {
            try fm.moveItem(at: tmpURL, to: destinationURL)
        }
        return header
    }

    /// Streaming zero-disk-write verification pass (M8.1 P0.6): verifies EVERY chunk's GCM authentication tag
    /// (or SHA-256 digest), header AAD, chunk ordering, `isFinal == 1` EOF terminator, and absence of trailing bytes
    /// with O(1) RAM before declaring a freshly created backup verified!
    public static func verifyArchiveIntegrity(
        at archiveURL: URL,
        password: String?,
        maxOutputBytes: UInt64 = 12 * 1024 * 1024 * 1024
    ) throws -> BackupContainerHeader {
        let reader = try FileHandle(forReadingFrom: archiveURL)
        defer { try? reader.close() }
        guard let headerData = try reader.read(upToCount: BackupContainerHeader.headerByteLength),
              headerData.count == BackupContainerHeader.headerByteLength else {
            throw BackupContainerError.invalidFileFormat
        }
        let header = try parseHeader(headerData)

        let key: SymmetricKey?
        if header.isEncrypted {
            guard let password, !password.isEmpty else {
                throw BackupContainerError.passwordRequired
            }
            key = try deriveStreamKey(password: password, salt: header.salt, iterations: header.kdfIterations)
        } else {
            key = nil
        }

        var chunkIndex: UInt32 = 0
        var totalPlain: UInt64 = 0
        var sawFinal = false

        while let prefix = try reader.read(upToCount: 5), !prefix.isEmpty {
            guard prefix.count == 5 else {
                throw BackupContainerError.corruptedArchive("truncated chunk header")
            }
            let payloadLen = Int(prefix.readLE_UInt32(at: 0))
            let isFinalByte = prefix[4]
            guard isFinalByte == 0 || isFinalByte == 1 else {
                throw BackupContainerError.corruptedArchive("invalid chunk flag")
            }
            let isFinal = (isFinalByte == 1)
            guard payloadLen <= Int(header.chunkSize) else {
                throw BackupContainerError.corruptedArchive("chunk exceeds declared size")
            }

            try autoreleasepool {
                if let key {
                    let needed = payloadLen + 16
                    guard let body = try reader.read(upToCount: needed), body.count == needed else {
                        throw BackupContainerError.corruptedArchive("truncated encrypted chunk")
                    }
                    let nonce = try makeChunkNonce(prefix: header.noncePrefix, index: chunkIndex)
                    let aad = makeChunkAAD(headerBytes: header.rawHeaderBytes, index: chunkIndex, isFinal: isFinal)
                    do {
                        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: body.prefix(payloadLen), tag: body.suffix(16))
                        let plain = try AES.GCM.open(box, using: key, authenticating: aad)
                        totalPlain += UInt64(plain.count)
                        guard totalPlain <= maxOutputBytes else { throw BackupContainerError.archiveBudgetExceeded }
                    } catch let err as BackupContainerError {
                        throw err
                    } catch {
                        throw BackupContainerError.incorrectPasswordOrTampered
                    }
                } else {
                    let needed = payloadLen + 32
                    guard let body = try reader.read(upToCount: needed), body.count == needed else {
                        throw BackupContainerError.corruptedArchive("truncated chunk payload")
                    }
                    let plain = body.prefix(payloadLen)
                    var hasher = SHA256()
                    hasher.update(data: makeChunkAAD(headerBytes: header.rawHeaderBytes, index: chunkIndex, isFinal: isFinal))
                    hasher.update(data: plain)
                    guard Data(hasher.finalize()) == body.suffix(32) else {
                        throw BackupContainerError.corruptedArchive("checksum mismatch")
                    }
                    totalPlain += UInt64(plain.count)
                    guard totalPlain <= maxOutputBytes else { throw BackupContainerError.archiveBudgetExceeded }
                }
            }

            if isFinal {
                sawFinal = true
                if let trailing = try reader.read(upToCount: 1), !trailing.isEmpty {
                    throw BackupContainerError.corruptedArchive("unexpected trailing bytes")
                }
                break
            }
            guard chunkIndex < UInt32.max else { throw BackupContainerError.archiveBudgetExceeded }
            chunkIndex += 1
        }
        guard sawFinal else {
            throw BackupContainerError.corruptedArchive("missing final archive terminator")
        }
        return header
    }

    // MARK: - Helpers

    private static func makeChunkNonce(prefix: Data, index: UInt32) throws -> AES.GCM.Nonce {
        var bytes = Data(capacity: 12)
        bytes.append(prefix)
        var be = index.bigEndian
        withUnsafeBytes(of: &be) { bytes.append(contentsOf: $0) }
        return try AES.GCM.Nonce(data: bytes)
    }

    private static func makeChunkAAD(headerBytes: Data, index: UInt32, isFinal: Bool) -> Data {
        var aad = Data(capacity: headerBytes.count + 9)
        aad.append(headerBytes)
        aad.appendLE(UInt64(index))
        aad.append(isFinal ? UInt8(1) : UInt8(0))
        return aad
    }

    private static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw BackupContainerError.ioFailure("Random generator unavailable (\(status)).")
        }
        return Data(bytes)
    }

    private static func fileProtectionAttributes() -> [FileAttributeKey: Any]? {
        #if os(iOS)
        return [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        return nil
        #endif
    }
}

// MARK: - Little-Endian Binary Helpers

extension Data {
    mutating func appendLE(_ value: UInt16) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt32) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    mutating func appendLE(_ value: UInt64) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }

    func readLE_UInt16(at offset: Int) -> UInt16 {
        let base = startIndex + offset
        return UInt16(self[base]) | (UInt16(self[base + 1]) << 8)
    }

    func readLE_UInt32(at offset: Int) -> UInt32 {
        let base = startIndex + offset
        return UInt32(self[base])
            | (UInt32(self[base + 1]) << 8)
            | (UInt32(self[base + 2]) << 16)
            | (UInt32(self[base + 3]) << 24)
    }

    func readLE_UInt64(at offset: Int) -> UInt64 {
        let base = startIndex + offset
        var result: UInt64 = 0
        for i in 0..<8 {
            result |= UInt64(self[base + i]) << (UInt64(i) * 8)
        }
        return result
    }
}
