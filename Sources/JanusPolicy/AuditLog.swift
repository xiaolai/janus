import Darwin
import Foundation
import JanusProtocol

/// Structurally metadata-only audit log entry.
/// Forbids window titles, screenshots, raw args, or environment variables by construction.
public struct AuditRecord: Codable, Sendable, Equatable {
    public let ts: String
    public let requestId: String
    public let peerBundle: String
    public let peerUID: UInt32
    public let operation: String
    public let durationMs: Int
    public let resultCode: String
    public let policyVersion: String
    public let attributionId: String?

    private static let allowedResultCodes: Set<String> = {
        var set = Set(JanusErrorCode.allCases.map(\.rawValue))
        set.insert("OK")
        return set
    }()

    public init(
        ts: String = AuditRecord.isoTimestampNow(),
        requestId: String,
        peerBundle: String,
        peerUID: UInt32,
        operation: String,
        durationMs: Int,
        resultCode: String,
        policyVersion: String,
        attributionId: String? = nil
    ) {
        self.ts = Self.sanitizeTimestamp(ts)
        self.requestId = Self.sanitizeRequestID(requestId)
        self.peerBundle = Self.sanitizePeerBundle(peerBundle)
        self.peerUID = peerUID
        self.operation = JanusOperation.allKnown.contains(operation) ? operation : "UNKNOWN"
        self.durationMs = max(0, durationMs)
        self.resultCode = Self.allowedResultCodes.contains(resultCode) ? resultCode : JanusErrorCode.internalError.rawValue
        self.policyVersion = Self.sanitizePolicyVersion(policyVersion)
        self.attributionId = attributionId.flatMap { AllowlistLoader.isSafeToken($0, maxLength: 64) ? $0 : nil }
    }

    public static func isoTimestampNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: Date())
    }

    private static func sanitizeTimestamp(_ raw: String) -> String {
        guard !raw.isEmpty, raw.utf8.count <= 40, raw.allSatisfy({ ch in
            ch.isASCII && (ch.isNumber || ch == "-" || ch == ":" || ch == "." || ch == "T" || ch == "Z" || ch == "+")
        }) else {
            return isoTimestampNow()
        }
        return raw
    }

    private static func sanitizeRequestID(_ raw: String) -> String {
        // Strict safe request ID: alphanumeric + hyphen only (rejects spaces, underscores, quotes, '=', '/', etc.).
        guard !raw.isEmpty, raw.utf8.count <= 64 else { return "REDACTED" }
        let ok = raw.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2D
        }
        return ok ? raw : "REDACTED"
    }

    private static func sanitizePeerBundle(_ raw: String) -> String {
        guard !raw.isEmpty, raw.utf8.count <= 128, !raw.contains("..") else { return "REDACTED" }
        let ok = raw.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E || v == 0x2D
        }
        return ok ? raw : "REDACTED"
    }

    private static func sanitizePolicyVersion(_ raw: String) -> String {
        AllowlistLoader.isSafeToken(raw, maxLength: 32) ? raw : "REDACTED"
    }
}

public enum AuditLogError: Error, Sendable, Equatable {
    case invalidPath
    case directoryInsecure
    case symlinkForbidden
    case ioFailed(errno: Int32)
}

/// Append-only `0600` JSONL audit log inside a `0700` directory with `10 MiB` rotation.
public final class AuditLog: @unchecked Sendable {
    public static let defaultMaxBytes: Int = 10 * 1024 * 1024 // 10 MiB
    public static let defaultMaxRotatedFiles: Int = 3

    public let path: String
    private let maxBytes: Int
    private let maxRotatedFiles: Int
    private let lock = NSLock()

    public init(
        path: String,
        maxBytes: Int = AuditLog.defaultMaxBytes,
        maxRotatedFiles: Int = AuditLog.defaultMaxRotatedFiles
    ) throws {
        guard !path.isEmpty, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw AuditLogError.invalidPath
        }
        guard !path.split(separator: "/").contains("..") else {
            throw AuditLogError.invalidPath
        }
        self.path = path
        self.maxBytes = max(256, maxBytes)
        self.maxRotatedFiles = max(1, maxRotatedFiles)
        try ensureSecureParentDirectory()
    }

    public func append(_ record: AuditRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var line = try encoder.encode(record)
        line.append(0x0A) // '\n'

        try lock.withLock {
            try ensureSecureParentDirectory()
            try rotateIfNeededLocked(incomingBytes: line.count)
            try writeLineLocked(line)
        }
    }

    private func ensureSecureParentDirectory() throws {
        let dirPath = (path as NSString).deletingLastPathComponent
        guard !dirPath.isEmpty, dirPath.hasPrefix("/") else {
            throw AuditLogError.invalidPath
        }
        let fm = FileManager.default
        var st = stat()
        if lstat(dirPath, &st) != 0 {
            if errno == ENOENT {
                try fm.createDirectory(
                    atPath: dirPath,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                guard lstat(dirPath, &st) == 0 else {
                    throw AuditLogError.ioFailed(errno: errno)
                }
            } else {
                throw AuditLogError.ioFailed(errno: errno)
            }
        }
        guard (st.st_mode & S_IFMT) != S_IFLNK else {
            throw AuditLogError.symlinkForbidden
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else {
            throw AuditLogError.directoryInsecure
        }
        guard st.st_uid == getuid() else {
            throw AuditLogError.directoryInsecure
        }
        if (st.st_mode & 0o077) != 0 {
            throw AuditLogError.directoryInsecure
        }
    }

    private func rotateIfNeededLocked(incomingBytes: Int) throws {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            if errno == ENOENT { return }
            throw AuditLogError.ioFailed(errno: errno)
        }
        guard (st.st_mode & S_IFMT) != S_IFLNK else {
            throw AuditLogError.symlinkForbidden
        }
        guard st.st_size + Int64(incomingBytes) > Int64(maxBytes) else {
            return
        }
        for idx in stride(from: maxRotatedFiles, through: 1, by: -1) {
            let dst = "\(path).\(idx)"
            if idx == maxRotatedFiles {
                _ = unlink(dst)
            }
            let src = idx == 1 ? path : "\(path).\(idx - 1)"
            var srcStat = stat()
            if lstat(src, &srcStat) == 0 && (srcStat.st_mode & S_IFMT) == S_IFREG {
                _ = rename(src, dst)
                _ = chmod(dst, 0o600)
            }
        }
    }

    private func writeLineLocked(_ line: Data) throws {
        let fd = open(path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw AuditLogError.symlinkForbidden
            }
            throw AuditLogError.ioFailed(errno: errno)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw AuditLogError.ioFailed(errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG, st.st_uid == getuid() else {
            throw AuditLogError.directoryInsecure
        }
        _ = fchmod(fd, 0o600)

        try line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw AuditLogError.ioFailed(errno: errno)
                }
                written += n
            }
        }
    }
}
