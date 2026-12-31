import Darwin
import Foundation
import JanusProtocol

public struct AllowlistTarget: Codable, Sendable, Equatable {
    public let id: String
    public let bundleIdentifier: String
    public let expectedSHA256: String?
    public let allowedOperations: [String]
    public let windowTitleAllowlist: [String]?
    public let workspaceRoots: [String]?
    public let allowSyntheticInput: Bool?

    public init(
        id: String,
        bundleIdentifier: String,
        expectedSHA256: String? = nil,
        allowedOperations: [String] = [
            JanusOperation.testWindowTitle,
            JanusOperation.axTree,
            JanusOperation.capture,
        ],
        windowTitleAllowlist: [String]? = nil,
        workspaceRoots: [String]? = nil,
        allowSyntheticInput: Bool? = nil
    ) {
        self.id = id
        self.bundleIdentifier = bundleIdentifier
        self.expectedSHA256 = expectedSHA256
        self.allowedOperations = allowedOperations
        self.windowTitleAllowlist = windowTitleAllowlist
        self.workspaceRoots = workspaceRoots
        self.allowSyntheticInput = allowSyntheticInput
    }
}

public struct AllowlistConfig: Codable, Sendable, Equatable {
    public static let supportedVersion = 1

    public let version: Int
    public let policyVersion: String
    public let targets: [AllowlistTarget]
    public let attributionTokens: [AttributionTokenEntry]?

    public init(
        version: Int = AllowlistConfig.supportedVersion,
        policyVersion: String = "v1",
        targets: [AllowlistTarget],
        attributionTokens: [AttributionTokenEntry]? = nil
    ) {
        self.version = version
        self.policyVersion = policyVersion
        self.targets = targets
        self.attributionTokens = attributionTokens
    }

    public static let empty = AllowlistConfig(version: supportedVersion, policyVersion: "v1-empty", targets: [])

    public func target(id: String) -> AllowlistTarget? {
        targets.first { $0.id == id }
    }

    public func isOperationAllowed(_ operation: String, targetID: String) -> Bool {
        guard let target = target(id: targetID) else { return false }
        return target.allowedOperations.contains(operation)
    }
}

public enum AllowlistLoadError: Error, Sendable, Equatable {
    case invalidPath
    case openFailed(errno: Int32)
    case notRegularFile
    case symlinkForbidden
    case wrongOwner(actual: uid_t, expected: uid_t)
    case invalidPermissions(mode: mode_t)
    case fileTooLarge(actual: Int)
    case invalidJSON(String)
    case unsupportedVersion(Int)
    case invalidField(name: String, value: String)
    case duplicateTargetID(String)
    case unknownOperation(String)
}

/// Fail-closed loader for `0600` allowlist JSON files.
public enum AllowlistLoader {
    public static let maxFileBytes = 1_048_576

    public static func load(from path: String) throws -> AllowlistConfig {
        guard !path.isEmpty, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw AllowlistLoadError.invalidPath
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw AllowlistLoadError.invalidPath
        }

        // Pre-check with lstat to distinguish symlink errors cleanly, then open with O_NOFOLLOW + fstat (TOCTOU-safe).
        var lst = stat()
        guard lstat(path, &lst) == 0 else {
            throw AllowlistLoadError.openFailed(errno: errno)
        }
        if (lst.st_mode & S_IFMT) == S_IFLNK {
            throw AllowlistLoadError.symlinkForbidden
        }

        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw AllowlistLoadError.symlinkForbidden
            }
            throw AllowlistLoadError.openFailed(errno: errno)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw AllowlistLoadError.openFailed(errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw AllowlistLoadError.notRegularFile
        }
        let expectedUID = getuid()
        guard st.st_uid == expectedUID else {
            throw AllowlistLoadError.wrongOwner(actual: st.st_uid, expected: expectedUID)
        }
        // Require strict owner-only permissions (rejects 0644, 0666, 0620, etc.).
        if (st.st_mode & 0o077) != 0 {
            throw AllowlistLoadError.invalidPermissions(mode: st.st_mode & 0o777)
        }
        if st.st_size < 0 || st.st_size > Int64(maxFileBytes) {
            throw AllowlistLoadError.fileTooLarge(actual: Int(clamping: st.st_size))
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw AllowlistLoadError.openFailed(errno: errno)
            }
            data.append(contentsOf: buffer.prefix(n))
            if data.count > maxFileBytes {
                throw AllowlistLoadError.fileTooLarge(actual: data.count)
            }
        }
        return try parseAndValidate(data: data)
    }

    public static func parseAndValidate(data: Data) throws -> AllowlistConfig {
        guard String(data: data, encoding: .utf8) != nil else {
            throw AllowlistLoadError.invalidJSON("invalid_utf8")
        }
        let config: AllowlistConfig
        do {
            config = try JSONDecoder().decode(AllowlistConfig.self, from: data)
        } catch {
            throw AllowlistLoadError.invalidJSON(String(describing: error))
        }
        try validate(config)
        return config
    }

    public static func validate(_ config: AllowlistConfig) throws {
        guard config.version == AllowlistConfig.supportedVersion else {
            throw AllowlistLoadError.unsupportedVersion(config.version)
        }
        guard isSafeToken(config.policyVersion, maxLength: 32) else {
            throw AllowlistLoadError.invalidField(name: "policyVersion", value: config.policyVersion)
        }
        var seenIDs = Set<String>()
        for target in config.targets {
            guard isSafeToken(target.id, maxLength: 64) else {
                throw AllowlistLoadError.invalidField(name: "target.id", value: target.id)
            }
            guard !seenIDs.contains(target.id) else {
                throw AllowlistLoadError.duplicateTargetID(target.id)
            }
            seenIDs.insert(target.id)

            guard isSafeToken(target.bundleIdentifier, maxLength: 128), target.bundleIdentifier.contains(".") else {
                throw AllowlistLoadError.invalidField(name: "target.bundleIdentifier", value: target.bundleIdentifier)
            }
            if let sha = target.expectedSHA256 {
                guard isLowerHexSHA256(sha) else {
                    throw AllowlistLoadError.invalidField(name: "target.expectedSHA256", value: sha)
                }
            }
            for op in target.allowedOperations {
                guard JanusOperation.allKnown.contains(op),
                      !JanusOperation.controlOperations.contains(op),
                      !JanusOperation.hostScopedOperations.contains(op) else {
                    throw AllowlistLoadError.unknownOperation(op)
                }
            }
            if let titles = target.windowTitleAllowlist {
                for title in titles {
                    guard !title.isEmpty,
                          title.count <= 256,
                          !title.utf8.contains(0),
                          title.rangeOfCharacter(from: .controlCharacters) == nil else {
                        throw AllowlistLoadError.invalidField(name: "target.windowTitleAllowlist", value: "invalid_title")
                    }
                }
            }
            if let roots = target.workspaceRoots {
                for root in roots {
                    guard isAllowedWorkspaceRoot(root) else {
                        throw AllowlistLoadError.invalidField(name: "target.workspaceRoots", value: "denied_root")
                    }
                }
            }
        }
        if let tokens = config.attributionTokens {
            var seenTokenIDs = Set<String>()
            var seenSHAs = Set<String>()
            for entry in tokens {
                guard isSafeToken(entry.tokenId, maxLength: 64) else {
                    throw AllowlistLoadError.invalidField(name: "attributionTokens.tokenId", value: "invalid_token_id")
                }
                guard !seenTokenIDs.contains(entry.tokenId) else {
                    throw AllowlistLoadError.invalidField(name: "attributionTokens.tokenId", value: "duplicate_token_id")
                }
                seenTokenIDs.insert(entry.tokenId)

                guard isLowerHexSHA256(entry.sha256) else {
                    throw AllowlistLoadError.invalidField(name: "attributionTokens.sha256", value: "invalid_sha256")
                }
                guard !seenSHAs.contains(entry.sha256) else {
                    throw AllowlistLoadError.invalidField(name: "attributionTokens.sha256", value: "duplicate_sha256")
                }
                seenSHAs.insert(entry.sha256)

                guard !entry.label.isEmpty,
                      entry.label.count <= 128,
                      !entry.label.utf8.contains(0),
                      entry.label.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw AllowlistLoadError.invalidField(name: "attributionTokens.label", value: "invalid_label")
                }
                if let ops = entry.allowedOperations {
                    for op in ops {
                        guard JanusOperation.allKnown.contains(op), !JanusOperation.controlOperations.contains(op) else {
                            throw AllowlistLoadError.unknownOperation(op)
                        }
                    }
                }
            }
        }
    }

    private static let deniedWorkspaceExactRoots: Set<String> = [
        "/",
        "/private",
        "/system",
        "/library",
        "/usr",
        "/bin",
        "/sbin",
        "/etc",
        "/private/etc",
        "/var",
        "/private/var",
        "/dev",
        "/volumes",
    ]

    private static let deniedWorkspacePrefixes: [String] = [
        "/system/",
        "/library/",
        "/usr/",
        "/bin/",
        "/sbin/",
        "/etc/",
        "/private/etc/",
        "/dev/",
        "/volumes/",
    ]

    private static let deniedSensitiveSegments: Set<String> = [
        ".ssh",
        ".gnupg",
        ".aws",
        "com.apple.tcc",
        ".env",
        ".git",
        ".kube",
        ".docker",
        ".netrc",
    ]

    /// Shared case-insensitive denylist matching both workspace roots and relative path components.
    public static func containsDeniedSensitivePath(loweredSegments: [String]) -> Bool {
        for idx in 0..<loweredSegments.count {
            let seg = loweredSegments[idx]
            if deniedSensitiveSegments.contains(seg) || seg.hasPrefix(".env.") {
                return true
            }
            if seg == "library" {
                if idx + 1 < loweredSegments.count, loweredSegments[idx + 1] == "keychains" {
                    return true
                }
                if idx + 2 < loweredSegments.count,
                   loweredSegments[idx + 2] == "janus",
                   (loweredSegments[idx + 1] == "application support" || loweredSegments[idx + 1] == "logs") {
                    return true
                }
            }
        }
        return false
    }

    /// Rejects non-absolute paths, traversal, NUL/control chars, OS system roots, and credential/self-state directories.
    /// Compares case-insensitively to match macOS APFS semantics.
    /// Permits real temp paths such as `/var/folders/...` and `/private/var/folders/...` while rejecting `/var` and `/private/var`.
    public static func isAllowedWorkspaceRoot(_ rawPath: String) -> Bool {
        guard !rawPath.isEmpty,
              rawPath.hasPrefix("/"),
              !rawPath.utf8.contains(0),
              rawPath.rangeOfCharacter(from: .controlCharacters) == nil else {
            return false
        }
        var normalized = rawPath
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        while normalized.count > 1 && normalized.hasSuffix("/") {
            normalized.removeLast()
        }
        let lowered = normalized.lowercased()
        if deniedWorkspaceExactRoots.contains(lowered) {
            return false
        }
        for prefix in deniedWorkspacePrefixes {
            if lowered.hasPrefix(prefix) {
                return false
            }
        }
        if (lowered.hasPrefix("/var/") && !lowered.hasPrefix("/var/folders/"))
            || (lowered.hasPrefix("/private/var/") && !lowered.hasPrefix("/private/var/folders/")) {
            return false
        }
        let segments = lowered.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if segments.contains("..") || segments.contains(".") {
            return false
        }
        if containsDeniedSensitivePath(loweredSegments: segments) {
            return false
        }
        return true
    }

    /// Strict `[A-Za-z0-9._-]+` token validator rejecting whitespace, path traversal, NUL, and shell metacharacters.
    public static func isSafeToken(_ value: String, maxLength: Int) -> Bool {
        guard !value.isEmpty, value.utf8.count <= maxLength else { return false }
        guard !value.contains("..") else { return false }
        guard value.first != ".", value.first != "-" else { return false }
        for scalar in value.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
            let isPunct = (v == 0x2E || v == 0x5F || v == 0x2D) // . _ -
            if !(isAlphaNum || isPunct) {
                return false
            }
        }
        return true
    }

    public static func isLowerHexSHA256(_ value: String) -> Bool {
        guard value.utf8.count == 64 else { return false }
        for byte in value.utf8 {
            let ok = (byte >= 0x30 && byte <= 0x39) || (byte >= 0x61 && byte <= 0x66)
            if !ok { return false }
        }
        return true
    }
}
