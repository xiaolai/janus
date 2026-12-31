import CryptoKit
import Darwin
import Foundation
import JanusPolicy
import JanusProtocol

public struct LauncherAllowlistEntry: Codable, Sendable, Equatable {
    public let id: String
    public let executablePath: String
    public let expectedSHA256: String
    public let allowedArgPrefixes: [String]?
    public let allowedEnvKeys: [String]?

    public init(
        id: String,
        executablePath: String,
        expectedSHA256: String,
        allowedArgPrefixes: [String]? = nil,
        allowedEnvKeys: [String]? = nil
    ) {
        self.id = id
        self.executablePath = executablePath
        self.expectedSHA256 = expectedSHA256
        self.allowedArgPrefixes = allowedArgPrefixes
        self.allowedEnvKeys = allowedEnvKeys
    }
}

public struct LauncherAllowlist: Codable, Sendable, Equatable {
    public static let supportedVersion = 1

    public let version: Int
    public let entries: [LauncherAllowlistEntry]

    public init(version: Int = LauncherAllowlist.supportedVersion, entries: [LauncherAllowlistEntry]) {
        self.version = version
        self.entries = entries
    }

    public func entry(id: String) -> LauncherAllowlistEntry? {
        entries.first { $0.id == id }
    }
}

public enum LauncherErrorCode: String, Codable, Sendable {
    case invalidRequest = "INVALID_REQUEST"
    case policyDenied = "POLICY_DENIED"
    case invalidParentAttribution = "INVALID_PARENT_ATTRIBUTION"
    case allowlistError = "ALLOWLIST_ERROR"
    case spawnFailed = "SPAWN_FAILED"
}

public struct LauncherResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let entryId: String?
    public let exitCode: Int32?
    public let timedOut: Bool
    public let durationMs: Int
    public let binarySHA256: String?
    public let errorCode: String?
    public let detailCode: String?
    public let version: String

    public init(
        ok: Bool,
        entryId: String?,
        exitCode: Int32?,
        timedOut: Bool,
        durationMs: Int,
        binarySHA256: String?,
        errorCode: String? = nil,
        detailCode: String? = nil,
        version: String = JanusVersion.current
    ) {
        self.ok = ok
        self.entryId = entryId
        self.exitCode = exitCode
        self.timedOut = timedOut
        self.durationMs = durationMs
        self.binarySHA256 = binarySHA256
        self.errorCode = errorCode
        self.detailCode = detailCode
        self.version = version
    }

    public static func failure(
        entryId: String? = nil,
        durationMs: Int = 0,
        binarySHA256: String? = nil,
        timedOut: Bool = false,
        exitCode: Int32? = nil,
        code: LauncherErrorCode,
        detailCode: String
    ) -> LauncherResult {
        LauncherResult(
            ok: false,
            entryId: entryId,
            exitCode: exitCode,
            timedOut: timedOut,
            durationMs: max(0, durationMs),
            binarySHA256: binarySHA256,
            errorCode: code.rawValue,
            detailCode: detailCode,
            version: JanusVersion.current
        )
    }
}

public struct LauncherCheckEntryResult: Codable, Sendable, Equatable {
    public let id: String
    public let executablePath: String
    public let ok: Bool
    public let binarySHA256: String?
    public let detailCode: String?

    public init(
        id: String,
        executablePath: String,
        ok: Bool,
        binarySHA256: String? = nil,
        detailCode: String? = nil
    ) {
        self.id = id
        self.executablePath = executablePath
        self.ok = ok
        self.binarySHA256 = binarySHA256
        self.detailCode = detailCode
    }
}

public struct LauncherCheckResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let entries: [LauncherCheckEntryResult]
    public let errorCode: String?
    public let detailCode: String?
    public let version: String

    public init(
        ok: Bool,
        entries: [LauncherCheckEntryResult] = [],
        errorCode: String? = nil,
        detailCode: String? = nil,
        version: String = JanusVersion.current
    ) {
        self.ok = ok
        self.entries = entries
        self.errorCode = errorCode
        self.detailCode = detailCode
        self.version = version
    }
}

public struct LauncherListEntry: Codable, Sendable, Equatable {
    public let id: String
    public let executablePath: String
    public let expectedSHA256: String
    public let allowedArgPrefixes: [String]?
    public let allowedEnvKeys: [String]?

    public init(
        id: String,
        executablePath: String,
        expectedSHA256: String,
        allowedArgPrefixes: [String]?,
        allowedEnvKeys: [String]?
    ) {
        self.id = id
        self.executablePath = executablePath
        self.expectedSHA256 = expectedSHA256
        self.allowedArgPrefixes = allowedArgPrefixes
        self.allowedEnvKeys = allowedEnvKeys
    }
}

public struct LauncherListResult: Codable, Sendable, Equatable {
    public let ok: Bool
    public let entries: [LauncherListEntry]
    public let errorCode: String?
    public let detailCode: String?
    public let version: String

    public init(
        ok: Bool,
        entries: [LauncherListEntry] = [],
        errorCode: String? = nil,
        detailCode: String? = nil,
        version: String = JanusVersion.current
    ) {
        self.ok = ok
        self.entries = entries
        self.errorCode = errorCode
        self.detailCode = detailCode
        self.version = version
    }
}

public enum LauncherAllowlistLoadError: Error, Sendable, Equatable {
    case invalidPath
    case openFailed(errno: Int32)
    case symlinkForbidden
    case notRegularFile
    case wrongOwner(actual: uid_t, expected: uid_t)
    case invalidPermissions(mode: mode_t)
    case fileTooLarge
    case invalidJSON
    case unsupportedVersion(Int)
    case invalidField(String)
    case duplicateEntryID(String)
}

/// Fail-closed `0600` allowlist loader for the standalone Class-2 companion (`janus-launcher`).
public enum LauncherAllowlistLoader {
    public static let maxFileBytes = 1_048_576

    public static func load(from path: String) throws -> LauncherAllowlist {
        guard !path.isEmpty, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw LauncherAllowlistLoadError.invalidPath
        }
        if path.split(separator: "/", omittingEmptySubsequences: false).contains("..") {
            throw LauncherAllowlistLoadError.invalidPath
        }

        var lst = stat()
        guard lstat(path, &lst) == 0 else {
            throw LauncherAllowlistLoadError.openFailed(errno: errno)
        }
        if (lst.st_mode & S_IFMT) == S_IFLNK {
            throw LauncherAllowlistLoadError.symlinkForbidden
        }

        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw LauncherAllowlistLoadError.symlinkForbidden
            }
            throw LauncherAllowlistLoadError.openFailed(errno: errno)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw LauncherAllowlistLoadError.openFailed(errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LauncherAllowlistLoadError.notRegularFile
        }
        let expectedUID = getuid()
        guard st.st_uid == expectedUID else {
            throw LauncherAllowlistLoadError.wrongOwner(actual: st.st_uid, expected: expectedUID)
        }
        if (st.st_mode & 0o077) != 0 {
            throw LauncherAllowlistLoadError.invalidPermissions(mode: st.st_mode & 0o777)
        }
        guard st.st_size >= 0 && st.st_size <= Int64(maxFileBytes) else {
            throw LauncherAllowlistLoadError.fileTooLarge
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw LauncherAllowlistLoadError.openFailed(errno: errno)
            }
            data.append(contentsOf: buffer.prefix(n))
            if data.count > maxFileBytes {
                throw LauncherAllowlistLoadError.fileTooLarge
            }
        }
        return try parseAndValidate(data: data)
    }

    public static func parseAndValidate(data: Data) throws -> LauncherAllowlist {
        let allowlist: LauncherAllowlist
        do {
            allowlist = try JSONDecoder().decode(LauncherAllowlist.self, from: data)
        } catch {
            throw LauncherAllowlistLoadError.invalidJSON
        }
        try validate(allowlist)
        return allowlist
    }

    public static func validate(_ allowlist: LauncherAllowlist) throws {
        guard allowlist.version == LauncherAllowlist.supportedVersion else {
            throw LauncherAllowlistLoadError.unsupportedVersion(allowlist.version)
        }
        var seenIDs = Set<String>()
        for entry in allowlist.entries {
            guard AllowlistLoader.isSafeToken(entry.id, maxLength: 64) else {
                throw LauncherAllowlistLoadError.invalidField("entry.id")
            }
            guard !seenIDs.contains(entry.id) else {
                throw LauncherAllowlistLoadError.duplicateEntryID(entry.id)
            }
            seenIDs.insert(entry.id)

            guard !entry.executablePath.isEmpty,
                  entry.executablePath.hasPrefix("/"),
                  !entry.executablePath.contains("//"),
                  !entry.executablePath.utf8.contains(0),
                  entry.executablePath.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw LauncherAllowlistLoadError.invalidField("entry.executablePath")
            }
            let pathSegments = entry.executablePath.split(separator: "/", omittingEmptySubsequences: false)
            guard !pathSegments.contains(".."), !pathSegments.contains(".") else {
                throw LauncherAllowlistLoadError.invalidField("entry.executablePath")
            }
            guard AllowlistLoader.isLowerHexSHA256(entry.expectedSHA256) else {
                throw LauncherAllowlistLoadError.invalidField("entry.expectedSHA256")
            }
            if let prefixes = entry.allowedArgPrefixes {
                for prefix in prefixes {
                    guard !prefix.utf8.contains(0),
                          prefix.rangeOfCharacter(from: .controlCharacters) == nil else {
                        throw LauncherAllowlistLoadError.invalidField("entry.allowedArgPrefixes")
                    }
                }
            }
            if let envKeys = entry.allowedEnvKeys {
                for key in envKeys {
                    guard isValidEnvKey(key) else {
                        throw LauncherAllowlistLoadError.invalidField("entry.allowedEnvKeys")
                    }
                }
            }
        }
    }

    private static func isValidEnvKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 64 else { return false }
        if key.uppercased().hasPrefix("DYLD_") { return false }
        for (idx, scalar) in key.unicodeScalars.enumerated() {
            let v = scalar.value
            let isLetter = (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isDigit = (v >= 0x30 && v <= 0x39)
            let isUnderscore = (v == 0x5F)
            if idx == 0 {
                if !(isLetter || isUnderscore) { return false }
            } else {
                if !(isLetter || isDigit || isUnderscore) { return false }
            }
        }
        return true
    }
}

/// Standalone Class-2 companion executor (`JAN-C04`).
/// Strictly separate from `JanusHost.app` (`JAN-W09`); links zero GUI/TCC frameworks.
public final class LauncherEngine: @unchecked Sendable {
    private let ppidProvider: @Sendable () -> pid_t

    public init(ppidProvider: @escaping @Sendable () -> pid_t = { getppid() }) {
        self.ppidProvider = ppidProvider
    }

    public static func sha256HexOfFile(at path: String) throws -> String {
        var lst = stat()
        guard lstat(path, &lst) == 0 else {
            throw LauncherAllowlistLoadError.openFailed(errno: errno)
        }
        guard (lst.st_mode & S_IFMT) != S_IFLNK else {
            throw LauncherAllowlistLoadError.symlinkForbidden
        }
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw LauncherAllowlistLoadError.symlinkForbidden
            }
            throw LauncherAllowlistLoadError.openFailed(errno: errno)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            throw LauncherAllowlistLoadError.openFailed(errno: errno)
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw LauncherAllowlistLoadError.notRegularFile
        }

        return try sha256Hex(ofFD: fd)
    }

    private static func sha256Hex(ofFD fd: Int32) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw LauncherAllowlistLoadError.openFailed(errno: errno)
            }
            hasher.update(data: buffer.prefix(n))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private struct VerifiedAncestor {
        let path: String
        let dev: dev_t
        let ino: ino_t
    }

    /// Maps only macOS's built-in `/tmp -> /private/tmp` and `/var -> /private/var` prefixes
    /// so ancestor directory checks examine real directories without rejecting system paths.
    public static func canonicalizeSystemPrefix(for path: String) -> String {
        let lowered = path.lowercased()
        if lowered == "/tmp" {
            return "/private/tmp"
        }
        if lowered.hasPrefix("/tmp/") {
            return "/private/tmp" + path.dropFirst("/tmp".count)
        }
        if lowered == "/var" {
            return "/private/var"
        }
        if lowered.hasPrefix("/var/") {
            return "/private/var" + path.dropFirst("/var".count)
        }
        return path
    }

    private func verifyAncestorDirectories(for executablePath: String, currentUID: uid_t) -> [VerifiedAncestor]? {
        let rawParent = (executablePath as NSString).deletingLastPathComponent
        guard !rawParent.isEmpty, rawParent.hasPrefix("/") else { return nil }
        let canonicalParent = Self.canonicalizeSystemPrefix(for: rawParent)
        let components = canonicalParent.split(separator: "/", omittingEmptySubsequences: true).map(String.init)

        var pathsToCheck: [String] = ["/"]
        var current = ""
        for comp in components {
            current += "/\(comp)"
            pathsToCheck.append(current)
        }

        var verified: [VerifiedAncestor] = []
        verified.reserveCapacity(pathsToCheck.count)
        for dirPath in pathsToCheck {
            var st = stat()
            guard lstat(dirPath, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR,
                  (st.st_uid == 0 || st.st_uid == currentUID),
                  (st.st_mode & 0o022) == 0 else {
                return nil
            }
            verified.append(VerifiedAncestor(path: dirPath, dev: st.st_dev, ino: st.st_ino))
        }
        return verified
    }

    public func listAllowlist(at allowlistPath: String) -> LauncherListResult {
        do {
            let allowlist = try LauncherAllowlistLoader.load(from: allowlistPath)
            let entries = allowlist.entries
                .sorted { $0.id < $1.id }
                .map {
                    LauncherListEntry(
                        id: $0.id,
                        executablePath: $0.executablePath,
                        expectedSHA256: $0.expectedSHA256,
                        allowedArgPrefixes: $0.allowedArgPrefixes,
                        allowedEnvKeys: $0.allowedEnvKeys
                    )
                }
            return LauncherListResult(ok: true, entries: entries)
        } catch {
            return LauncherListResult(
                ok: false,
                errorCode: LauncherErrorCode.allowlistError.rawValue,
                detailCode: allowlistErrorDetail(error)
            )
        }
    }

    public func checkAllowlist(at allowlistPath: String) -> LauncherCheckResult {
        let allowlist: LauncherAllowlist
        do {
            allowlist = try LauncherAllowlistLoader.load(from: allowlistPath)
        } catch {
            return LauncherCheckResult(
                ok: false,
                errorCode: LauncherErrorCode.allowlistError.rawValue,
                detailCode: allowlistErrorDetail(error)
            )
        }

        let currentUID = getuid()
        var results: [LauncherCheckEntryResult] = []
        var allOK = true
        for entry in allowlist.entries.sorted(by: { $0.id < $1.id }) {
            guard verifyAncestorDirectories(for: entry.executablePath, currentUID: currentUID) != nil else {
                allOK = false
                results.append(LauncherCheckEntryResult(
                    id: entry.id,
                    executablePath: entry.executablePath,
                    ok: false,
                    detailCode: "unsafe_parent_directory"
                ))
                continue
            }

            let binFD = open(entry.executablePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard binFD >= 0 else {
                allOK = false
                results.append(LauncherCheckEntryResult(
                    id: entry.id,
                    executablePath: entry.executablePath,
                    ok: false,
                    detailCode: errno == ELOOP ? "symlink_forbidden" : "binary_unreadable"
                ))
                continue
            }
            var binStat = stat()
            guard fstat(binFD, &binStat) == 0, (binStat.st_mode & S_IFMT) == S_IFREG else {
                close(binFD)
                allOK = false
                results.append(LauncherCheckEntryResult(
                    id: entry.id,
                    executablePath: entry.executablePath,
                    ok: false,
                    detailCode: "binary_not_regular_file"
                ))
                continue
            }
            guard (binStat.st_uid == 0 || binStat.st_uid == currentUID),
                  (binStat.st_mode & 0o022) == 0 else {
                close(binFD)
                allOK = false
                results.append(LauncherCheckEntryResult(
                    id: entry.id,
                    executablePath: entry.executablePath,
                    ok: false,
                    detailCode: "unsafe_executable_permissions"
                ))
                continue
            }
            let sha: String
            do {
                sha = try Self.sha256Hex(ofFD: binFD)
            } catch {
                close(binFD)
                allOK = false
                results.append(LauncherCheckEntryResult(
                    id: entry.id,
                    executablePath: entry.executablePath,
                    ok: false,
                    detailCode: "binary_unreadable"
                ))
                continue
            }
            close(binFD)

            let matches = AttributionTokenStore.constantTimeEqual(sha, entry.expectedSHA256)
            if !matches { allOK = false }
            results.append(LauncherCheckEntryResult(
                id: entry.id,
                executablePath: entry.executablePath,
                ok: matches,
                binarySHA256: sha,
                detailCode: matches ? nil : "binary_sha_mismatch"
            ))
        }

        return LauncherCheckResult(
            ok: allOK,
            entries: results,
            errorCode: allOK ? nil : LauncherErrorCode.policyDenied.rawValue,
            detailCode: allOK ? nil : "entry_check_failed"
        )
    }

    public func run(
        allowlistPath: String,
        entryID: String,
        args: [String] = [],
        env: [String: String] = ProcessInfo.processInfo.environment,
        timeoutMs: Int = 5_000,
        graceMs: Int = 250,
        launchdMode: Bool = false
    ) -> LauncherResult {
        let startNs = DispatchTime.now().uptimeNanoseconds

        if launchdMode && ppidProvider() != 1 {
            return .failure(
                entryId: entryID,
                durationMs: elapsedMs(since: startNs),
                code: .invalidParentAttribution,
                detailCode: "parent_not_launchd"
            )
        }

        // Allow timeoutMs == 0 (long-running mode) strictly when launchdMode is set.
        if timeoutMs < 0 || timeoutMs > 60_000 || (timeoutMs == 0 && !launchdMode) {
            return .failure(
                entryId: entryID,
                durationMs: elapsedMs(since: startNs),
                code: .invalidRequest,
                detailCode: "invalid_timeout_ms"
            )
        }
        let longRunning = (timeoutMs == 0 && launchdMode)
        let boundedTimeoutMs = timeoutMs
        let boundedGraceMs = max(10, min(graceMs, 5_000))

        let allowlist: LauncherAllowlist
        do {
            allowlist = try LauncherAllowlistLoader.load(from: allowlistPath)
        } catch {
            return .failure(
                entryId: entryID,
                durationMs: elapsedMs(since: startNs),
                code: .allowlistError,
                detailCode: allowlistErrorDetail(error)
            )
        }

        guard let entry = allowlist.entry(id: entryID) else {
            return .failure(
                entryId: entryID,
                durationMs: elapsedMs(since: startNs),
                code: .policyDenied,
                detailCode: "entry_not_allowed"
            )
        }

        if !args.isEmpty {
            guard let prefixes = entry.allowedArgPrefixes, !prefixes.isEmpty else {
                return .failure(
                    entryId: entry.id,
                    durationMs: elapsedMs(since: startNs),
                    code: .policyDenied,
                    detailCode: "args_not_allowed"
                )
            }
            for arg in args {
                guard !arg.utf8.contains(0),
                      arg.rangeOfCharacter(from: .controlCharacters) == nil,
                      prefixes.contains(where: { arg.hasPrefix($0) }) else {
                    return .failure(
                        entryId: entry.id,
                        durationMs: elapsedMs(since: startNs),
                        code: .policyDenied,
                        detailCode: "arg_prefix_denied"
                    )
                }
            }
        }

        // Verify ALL ancestor directories up to / (root or current UID, no symlinks, no group/world write).
        let currentUID = getuid()
        guard let verifiedAncestors = verifyAncestorDirectories(for: entry.executablePath, currentUID: currentUID) else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                code: .policyDenied,
                detailCode: "unsafe_parent_directory"
            )
        }

        // Open executable ONCE with O_NOFOLLOW | O_NONBLOCK, verify ownership/mode on the fd, and hash directly from that fd.
        let binFD = open(entry.executablePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard binFD >= 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                code: .policyDenied,
                detailCode: errno == ELOOP ? "symlink_forbidden" : "binary_unreadable"
            )
        }
        defer { close(binFD) }

        var binStat = stat()
        guard fstat(binFD, &binStat) == 0, (binStat.st_mode & S_IFMT) == S_IFREG else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                code: .policyDenied,
                detailCode: "binary_not_regular_file"
            )
        }
        guard (binStat.st_uid == 0 || binStat.st_uid == currentUID),
              (binStat.st_mode & 0o022) == 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                code: .policyDenied,
                detailCode: "unsafe_executable_permissions"
            )
        }

        let actualSHA: String
        do {
            actualSHA = try Self.sha256Hex(ofFD: binFD)
        } catch {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                code: .policyDenied,
                detailCode: "binary_unreadable"
            )
        }
        guard AttributionTokenStore.constantTimeEqual(actualSHA, entry.expectedSHA256) else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .policyDenied,
                detailCode: "binary_sha_mismatch"
            )
        }

        // Minimal sanitized environment (only explicitly allowlisted keys).
        var sanitizedEnv: [String] = []
        if let allowedKeys = entry.allowedEnvKeys {
            for key in allowedKeys.sorted() {
                if let value = env[key], !value.utf8.contains(0) {
                    sanitizedEnv.append("\(key)=\(value)")
                }
            }
        }

        var cArgv: [UnsafeMutablePointer<CChar>?] = ([entry.executablePath] + args).map { strdup($0) }
        cArgv.append(nil)
        defer {
            for ptr in cArgv {
                if let ptr { free(ptr) }
            }
        }

        var cEnvp: [UnsafeMutablePointer<CChar>?] = sanitizedEnv.map { strdup($0) }
        cEnvp.append(nil)
        defer {
            for ptr in cEnvp {
                if let ptr { free(ptr) }
            }
        }

        var fileActions: posix_spawn_file_actions_t? = nil
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .spawnFailed,
                detailCode: "file_actions_init_failed"
            )
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        _ = posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        _ = posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        // Re-lstat ALL ancestor directories and executable immediately before posix_spawn to defeat swap races.
        for ancestor in verifiedAncestors {
            var finalDirStat = stat()
            guard lstat(ancestor.path, &finalDirStat) == 0,
                  (finalDirStat.st_mode & S_IFMT) == S_IFDIR,
                  finalDirStat.st_dev == ancestor.dev,
                  finalDirStat.st_ino == ancestor.ino,
                  (finalDirStat.st_uid == 0 || finalDirStat.st_uid == currentUID),
                  (finalDirStat.st_mode & 0o022) == 0 else {
                return .failure(
                    entryId: entry.id,
                    durationMs: elapsedMs(since: startNs),
                    binarySHA256: actualSHA,
                    code: .policyDenied,
                    detailCode: "parent_directory_swapped"
                )
            }
        }

        var finalBinStat = stat()
        guard lstat(entry.executablePath, &finalBinStat) == 0,
              (finalBinStat.st_mode & S_IFMT) == S_IFREG,
              finalBinStat.st_dev == binStat.st_dev,
              finalBinStat.st_ino == binStat.st_ino,
              (finalBinStat.st_uid == 0 || finalBinStat.st_uid == currentUID),
              (finalBinStat.st_mode & 0o022) == 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .policyDenied,
                detailCode: "binary_swapped"
            )
        }

        var spawnAttr: posix_spawnattr_t? = nil
        guard posix_spawnattr_init(&spawnAttr) == 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .spawnFailed,
                detailCode: "spawn_attr_init_failed"
            )
        }
        defer { posix_spawnattr_destroy(&spawnAttr) }
        let setFlagsRC = posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETPGROUP))
        guard setFlagsRC == 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .spawnFailed,
                detailCode: "spawn_attr_setflags_errno_\(setFlagsRC)"
            )
        }
        let setPGroupRC = posix_spawnattr_setpgroup(&spawnAttr, 0)
        guard setPGroupRC == 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .spawnFailed,
                detailCode: "spawn_attr_setpgroup_errno_\(setPGroupRC)"
            )
        }

        var pid: pid_t = 0
        let spawnRC = cArgv.withUnsafeMutableBufferPointer { argvBuf in
            cEnvp.withUnsafeMutableBufferPointer { envpBuf in
                posix_spawn(&pid, entry.executablePath, &fileActions, &spawnAttr, argvBuf.baseAddress, envpBuf.baseAddress)
            }
        }
        guard spawnRC == 0, pid > 0 else {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                code: .spawnFailed,
                detailCode: "posix_spawn_errno_\(spawnRC)"
            )
        }

        var status: Int32 = 0
        var exited = false
        var timedOut = false

        if longRunning {
            while true {
                let w = waitpid(pid, &status, 0)
                if w == pid {
                    exited = true
                    break
                }
                if w < 0 && errno != EINTR {
                    break
                }
            }
        } else {
            let deadlineNs = startNs + UInt64(boundedTimeoutMs) * 1_000_000
            while true {
                let w = waitpid(pid, &status, WNOHANG)
                if w == pid {
                    exited = true
                    break
                }
                if w < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if DispatchTime.now().uptimeNanoseconds >= deadlineNs {
                    timedOut = true
                    break
                }
                usleep(5_000)
            }
        }

        if timedOut && !exited {
            if kill(-pid, SIGTERM) != 0 {
                _ = kill(pid, SIGTERM)
            }
            let graceDeadlineNs = DispatchTime.now().uptimeNanoseconds + UInt64(boundedGraceMs) * 1_000_000
            while DispatchTime.now().uptimeNanoseconds < graceDeadlineNs {
                let w = waitpid(pid, &status, WNOHANG)
                if w == pid {
                    exited = true
                    break
                }
                if w < 0 && errno != EINTR {
                    break
                }
                usleep(5_000)
            }
            if !exited {
                if kill(-pid, SIGKILL) != 0 {
                    _ = kill(pid, SIGKILL)
                }
                while true {
                    let w = waitpid(pid, &status, 0)
                    if w == pid || (w < 0 && errno != EINTR) {
                        exited = (w == pid)
                        break
                    }
                }
            }
        }

        let exitCode = decodeWaitStatus(status)
        if timedOut {
            return .failure(
                entryId: entry.id,
                durationMs: elapsedMs(since: startNs),
                binarySHA256: actualSHA,
                timedOut: true,
                exitCode: exitCode,
                code: .spawnFailed,
                detailCode: "process_timed_out"
            )
        }

        return LauncherResult(
            ok: exitCode == 0,
            entryId: entry.id,
            exitCode: exitCode,
            timedOut: false,
            durationMs: elapsedMs(since: startNs),
            binarySHA256: actualSHA,
            errorCode: exitCode == 0 ? nil : LauncherErrorCode.spawnFailed.rawValue,
            detailCode: exitCode == 0 ? nil : "nonzero_exit",
            version: JanusVersion.current
        )
    }

    private func decodeWaitStatus(_ status: Int32) -> Int32 {
        let wstatus = status & 0x7f
        if wstatus == 0 {
            return (status >> 8) & 0xff
        }
        if wstatus != 0x7f {
            return 128 + wstatus
        }
        return -1
    }

    private func elapsedMs(since startNs: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= startNs else { return 0 }
        return Int((now - startNs) / 1_000_000)
    }

    private func allowlistErrorDetail(_ error: Error) -> String {
        guard let loadErr = error as? LauncherAllowlistLoadError else {
            return "allowlist_error"
        }
        switch loadErr {
        case .invalidPath: return "invalid_path"
        case .openFailed: return "open_failed"
        case .symlinkForbidden: return "symlink_forbidden"
        case .notRegularFile: return "not_regular_file"
        case .wrongOwner: return "wrong_owner"
        case .invalidPermissions: return "invalid_permissions"
        case .fileTooLarge: return "file_too_large"
        case .invalidJSON: return "invalid_json"
        case .unsupportedVersion: return "unsupported_version"
        case .invalidField(let field): return "invalid_\(field)"
        case .duplicateEntryID: return "duplicate_entry_id"
        }
    }
}
