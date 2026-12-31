import Foundation

public enum SocketPathError: Error, Sendable, Equatable {
    case empty
    case containsNUL
    case notAbsolute
    case containsTraversal
    case temporaryDirectoryForbidden
    case exceedsSunPathLimit(actual: Int, limit: Int)
}

/// Canonical filesystem locations and strict `AF_UNIX` `sun_path` validation.
public enum JanusSocketPath {
    /// Darwin `sockaddr_un.sun_path` holds 104 bytes including trailing NUL.
    public static let maxSunPathBytes = 104

    public static var defaultPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Janus/run/janus.sock")
            .path
    }

    public static var defaultAllowlistPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Janus/allowlist.json")
            .path
    }

    public static var defaultAuditLogPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/Janus/audit.log")
            .path
    }

    /// Strict production validation: refuses relative paths, traversal segments,
    /// `/tmp` or `/private/tmp`, NUL bytes, and paths `>= 104` UTF-8 bytes.
    public static func validate(_ rawPath: String) throws -> String {
        try validate(rawPath, allowTemporaryOverride: false)
    }

    /// Internal seam for unit tests that explicitly verify `/tmp` handling.
    static func validate(_ rawPath: String, allowTemporaryOverride: Bool) throws -> String {
        guard !rawPath.isEmpty else {
            throw SocketPathError.empty
        }
        guard !rawPath.utf8.contains(0) else {
            throw SocketPathError.containsNUL
        }
        guard rawPath.hasPrefix("/") else {
            throw SocketPathError.notAbsolute
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw SocketPathError.containsTraversal
        }
        let standardized = URL(fileURLWithPath: rawPath).standardizedFileURL.path
        if !allowTemporaryOverride {
            let isTmp = rawPath == "/tmp"
                || rawPath.hasPrefix("/tmp/")
                || rawPath == "/private/tmp"
                || rawPath.hasPrefix("/private/tmp/")
                || standardized == "/tmp"
                || standardized.hasPrefix("/tmp/")
                || standardized == "/private/tmp"
                || standardized.hasPrefix("/private/tmp/")
            if isTmp {
                throw SocketPathError.temporaryDirectoryForbidden
            }
        }
        let byteCount = rawPath.utf8.count
        guard byteCount < maxSunPathBytes else {
            throw SocketPathError.exceedsSunPathLimit(actual: byteCount, limit: maxSunPathBytes)
        }
        return rawPath
    }
}
