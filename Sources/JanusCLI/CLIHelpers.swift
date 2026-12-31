import CryptoKit
import Darwin
import Foundation
import JanusPolicy
import JanusProtocol
import JanusTransport

enum CaptureCLI {
    static let maxCaptureBytes = 16 * 1024 * 1024 // 16 MiB
    static let missingOutWarning = "pass --out <path> to save captured PNG"

    static func readAndSavePNG(fd: Int32, outPath: String) throws -> (savedPath: String, bytes: Int, sha256: String) {
        let data = try SocketFDTransfer.readAllAndClose(fd: fd, maxBytes: maxCaptureBytes)
        guard !data.isEmpty else {
            throw JanusError(code: .internalError, detailCode: "empty_capture_payload")
        }
        let savedPath = try AtomicFileWriter.write0600(
            data: data,
            to: outPath,
            createParentDirectories: false
        )
        let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return (savedPath: savedPath, bytes: data.count, sha256: sha)
    }
}

enum AtomicFileWriter {
    static func resolveSafePath(_ rawPath: String) throws -> (absPath: String, parentPath: String, leafName: String) {
        guard !rawPath.isEmpty, !rawPath.utf8.contains(0), !rawPath.hasSuffix("/") else {
            throw JanusError(code: .invalidRequest, detailCode: "invalid_file_path")
        }
        let rawSegments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        if rawSegments.contains("..") {
            throw JanusError(code: .invalidRequest, detailCode: "invalid_file_path")
        }
        let absPath: String
        if rawPath.hasPrefix("/") {
            absPath = rawPath
        } else {
            absPath = (FileManager.default.currentDirectoryPath as NSString).appendingPathComponent(rawPath)
        }
        let absSegments = absPath.split(separator: "/", omittingEmptySubsequences: false)
        if absSegments.contains("..") {
            throw JanusError(code: .invalidRequest, detailCode: "invalid_file_path")
        }
        let parentPath = (absPath as NSString).deletingLastPathComponent
        let leafName = (absPath as NSString).lastPathComponent
        guard !parentPath.isEmpty, !leafName.isEmpty, leafName != ".", leafName != ".." else {
            throw JanusError(code: .invalidRequest, detailCode: "invalid_file_path")
        }
        return (absPath, parentPath, leafName)
    }

    @discardableResult
    static func write0600(data: Data, to rawPath: String, createParentDirectories: Bool) throws -> String {
        let resolved = try resolveSafePath(rawPath)

        if createParentDirectories {
            do {
                try FileManager.default.createDirectory(
                    atPath: resolved.parentPath,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw JanusError(code: .internalError, detailCode: "parent_directory_create_failed")
            }
        }

        let parentFD = open(resolved.parentPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parentFD >= 0 else {
            throw JanusError(code: .invalidRequest, detailCode: "parent_directory_unavailable")
        }
        defer { close(parentFD) }

        var parentStat = stat()
        guard fstat(parentFD, &parentStat) == 0 else {
            throw JanusError(code: .internalError, detailCode: "parent_stat_failed")
        }

        try verifyLeafTarget(parentFD: parentFD, leafName: resolved.leafName, parentDev: parentStat.st_dev)

        let tmpName = ".janus-tmp-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
        let tmpFD = openat(parentFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tmpFD >= 0 else {
            if errno == ELOOP {
                throw JanusError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            throw JanusError(code: .internalError, detailCode: "temp_file_create_failed")
        }

        var tmpNeedsUnlink = true
        defer {
            if tmpNeedsUnlink {
                _ = unlinkat(parentFD, tmpName, 0)
            }
        }

        var tmpStat = stat()
        guard fstat(tmpFD, &tmpStat) == 0, tmpStat.st_dev == parentStat.st_dev else {
            close(tmpFD)
            throw JanusError(code: .policyDenied, detailCode: "cross_device_forbidden")
        }
        _ = fchmod(tmpFD, 0o600)

        do {
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                var written = 0
                while written < raw.count {
                    let n = write(tmpFD, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw JanusError(code: .internalError, detailCode: "file_write_failed")
                    }
                    written += n
                }
            }
            guard fsync(tmpFD) == 0 else {
                throw JanusError(code: .internalError, detailCode: "file_fsync_failed")
            }
        } catch {
            close(tmpFD)
            throw error
        }
        close(tmpFD)

        try verifyLeafTarget(parentFD: parentFD, leafName: resolved.leafName, parentDev: parentStat.st_dev)

        guard renameat(parentFD, tmpName, parentFD, resolved.leafName) == 0 else {
            throw JanusError(code: .internalError, detailCode: "atomic_rename_failed")
        }
        tmpNeedsUnlink = false
        _ = fsync(parentFD)

        return resolved.absPath
    }

    private static func verifyLeafTarget(parentFD: Int32, leafName: String, parentDev: dev_t) throws {
        var st = stat()
        if fstatat(parentFD, leafName, &st, AT_SYMLINK_NOFOLLOW) == 0 {
            let modeType = st.st_mode & S_IFMT
            if modeType == S_IFLNK {
                throw JanusError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if modeType != S_IFREG {
                throw JanusError(code: .invalidRequest, detailCode: "not_regular_file")
            }
            if st.st_dev != parentDev {
                throw JanusError(code: .policyDenied, detailCode: "cross_device_forbidden")
            }
            if st.st_nlink > 1 {
                throw JanusError(code: .policyDenied, detailCode: "hardlink_forbidden")
            }
        } else if errno != ENOENT {
            throw JanusError(code: .internalError, detailCode: "target_stat_failed")
        }
    }
}

struct AllowlistInspection: Sendable {
    let path: String
    let exists: Bool
    let isRegularFile: Bool
    let isSymlink: Bool
    let mode: String?
    let valid: Bool
    let policyVersion: String?
    let targetCount: Int
    let targetIds: [String]
    let error: JanusError?

    func toJSONObject() -> [String: Any] {
        var dict: [String: Any] = [
            "path": path,
            "exists": exists,
            "isRegularFile": isRegularFile,
            "isSymlink": isSymlink,
            "valid": valid,
            "targetCount": targetCount,
            "targetIds": targetIds,
        ]
        if let mode {
            dict["mode"] = mode
        }
        if let policyVersion {
            dict["policyVersion"] = policyVersion
        }
        if let error {
            dict["error"] = [
                "code": error.code.rawValue,
                "detailCode": error.detailCode ?? "unknown",
            ]
        }
        return dict
    }
}

enum AllowlistCLI {
    static func inspect(path rawPath: String) -> AllowlistInspection {
        let absPath: String
        do {
            absPath = try AtomicFileWriter.resolveSafePath(rawPath).absPath
        } catch let janusErr as JanusError {
            return AllowlistInspection(
                path: rawPath,
                exists: false,
                isRegularFile: false,
                isSymlink: false,
                mode: nil,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: janusErr
            )
        } catch {
            return AllowlistInspection(
                path: rawPath,
                exists: false,
                isRegularFile: false,
                isSymlink: false,
                mode: nil,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: JanusError(code: .invalidRequest, detailCode: "invalid_allowlist_path")
            )
        }

        var st = stat()
        guard lstat(absPath, &st) == 0 else {
            let errCode: JanusErrorCode = (errno == ENOENT) ? .targetUnavailable : .internalError
            let detail = (errno == ENOENT) ? "allowlist_not_found" : "allowlist_stat_failed"
            return AllowlistInspection(
                path: absPath,
                exists: false,
                isRegularFile: false,
                isSymlink: false,
                mode: nil,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: JanusError(code: errCode, detailCode: detail)
            )
        }

        let modeType = st.st_mode & S_IFMT
        let isSymlink = modeType == S_IFLNK
        let isRegular = modeType == S_IFREG
        let rawMode = st.st_mode & 0o777
        let modeString = String(format: "%04o", rawMode)

        if isSymlink {
            return AllowlistInspection(
                path: absPath,
                exists: true,
                isRegularFile: false,
                isSymlink: true,
                mode: modeString,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: JanusError(code: .policyDenied, detailCode: "symlink_forbidden")
            )
        }
        if !isRegular {
            return AllowlistInspection(
                path: absPath,
                exists: true,
                isRegularFile: false,
                isSymlink: false,
                mode: modeString,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: JanusError(code: .invalidRequest, detailCode: "allowlist_not_regular_file")
            )
        }

        do {
            let config = try AllowlistLoader.load(from: absPath)
            guard rawMode == 0o600 else {
                return AllowlistInspection(
                    path: absPath,
                    exists: true,
                    isRegularFile: true,
                    isSymlink: false,
                    mode: modeString,
                    valid: false,
                    policyVersion: config.policyVersion,
                    targetCount: config.targets.count,
                    targetIds: config.targets.map(\.id).sorted(),
                    error: JanusError(code: .policyDenied, detailCode: "allowlist_invalid_permissions")
                )
            }
            return AllowlistInspection(
                path: absPath,
                exists: true,
                isRegularFile: true,
                isSymlink: false,
                mode: modeString,
                valid: true,
                policyVersion: config.policyVersion,
                targetCount: config.targets.count,
                targetIds: config.targets.map(\.id).sorted(),
                error: nil
            )
        } catch let loadErr as AllowlistLoadError {
            return AllowlistInspection(
                path: absPath,
                exists: true,
                isRegularFile: isRegular,
                isSymlink: isSymlink,
                mode: modeString,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: mapAllowlistError(loadErr)
            )
        } catch {
            return AllowlistInspection(
                path: absPath,
                exists: true,
                isRegularFile: isRegular,
                isSymlink: isSymlink,
                mode: modeString,
                valid: false,
                policyVersion: nil,
                targetCount: 0,
                targetIds: [],
                error: JanusError(code: .internalError, detailCode: "allowlist_load_failed")
            )
        }
    }

    static func initStarter(path rawPath: String, force: Bool) throws -> (path: String, config: AllowlistConfig) {
        let absPath = try AtomicFileWriter.resolveSafePath(rawPath).absPath
        var st = stat()
        if lstat(absPath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw JanusError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if !force {
                throw JanusError(code: .invalidRequest, detailCode: "allowlist_already_exists")
            }
        } else if errno != ENOENT {
            throw JanusError(code: .internalError, detailCode: "allowlist_stat_failed")
        }

        let starter = AllowlistConfig(
            version: AllowlistConfig.supportedVersion,
            policyVersion: "v1",
            targets: []
        )
        try validateConfig(starter)
        let data = try encodeAllowlist(starter)
        let savedPath = try AtomicFileWriter.write0600(data: data, to: absPath, createParentDirectories: true)
        let reloaded = try loadVerified(from: savedPath)
        return (savedPath, reloaded)
    }

    static func addTarget(
        path rawPath: String,
        id: String,
        bundleIdentifier: String,
        ops: [String]?,
        workspaceRoots: [String]?,
        allowSyntheticInput: Bool
    ) throws -> (path: String, config: AllowlistConfig, target: AllowlistTarget) {
        let absPath = try AtomicFileWriter.resolveSafePath(rawPath).absPath
        var st = stat()
        let existing: AllowlistConfig
        if lstat(absPath, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw JanusError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            guard (st.st_mode & 0o777) == 0o600 else {
                throw JanusError(code: .policyDenied, detailCode: "allowlist_invalid_permissions")
            }
            existing = try loadVerified(from: absPath)
        } else if errno == ENOENT {
            existing = AllowlistConfig(
                version: AllowlistConfig.supportedVersion,
                policyVersion: "v1",
                targets: []
            )
        } else {
            throw JanusError(code: .internalError, detailCode: "allowlist_stat_failed")
        }

        let resolvedOps = ops ?? [
            JanusOperation.testWindowTitle,
            JanusOperation.axTree,
            JanusOperation.capture,
        ]
        let newTarget = AllowlistTarget(
            id: id,
            bundleIdentifier: bundleIdentifier,
            allowedOperations: resolvedOps,
            workspaceRoots: (workspaceRoots?.isEmpty == false) ? workspaceRoots : nil,
            allowSyntheticInput: allowSyntheticInput ? true : nil
        )
        let updated = AllowlistConfig(
            version: existing.version,
            policyVersion: existing.policyVersion,
            targets: existing.targets + [newTarget],
            attributionTokens: existing.attributionTokens
        )
        try validateConfig(updated)
        let data = try encodeAllowlist(updated)
        let savedPath = try AtomicFileWriter.write0600(data: data, to: absPath, createParentDirectories: true)
        let reloaded = try loadVerified(from: savedPath)
        return (savedPath, reloaded, newTarget)
    }

    static func remediationHints(for inspection: AllowlistInspection) -> [String] {
        if !inspection.exists {
            return ["Run 'janus allowlist init --path \"\(inspection.path)\"' to create a 0600 allowlist."]
        }
        if inspection.isSymlink {
            return ["Remove the symlink at \"\(inspection.path)\" and run 'janus allowlist init --path \"\(inspection.path)\"'."]
        }
        if !inspection.isRegularFile {
            return ["Replace non-regular file at \"\(inspection.path)\" and run 'janus allowlist init --path \"\(inspection.path)\"'."]
        }
        if inspection.mode != "0600" {
            return ["Run 'chmod 600 \"\(inspection.path)\"' to restrict allowlist permissions to 0600."]
        }
        if !inspection.valid {
            return ["Fix invalid JSON/schema in \"\(inspection.path)\" (\(inspection.error?.detailCode ?? "invalid")) or recreate it with 'janus allowlist init --force'."]
        }
        if inspection.targetCount == 0 {
            return ["Allowlist is valid but empty (fail-closed). Add a target with 'janus allowlist add --id <id> --bundle <bundle-id>'."]
        }
        return []
    }

    private static func validateConfig(_ config: AllowlistConfig) throws {
        do {
            try AllowlistLoader.validate(config)
        } catch let err as AllowlistLoadError {
            throw mapAllowlistError(err)
        }
    }

    private static func loadVerified(from path: String) throws -> AllowlistConfig {
        do {
            return try AllowlistLoader.load(from: path)
        } catch let err as AllowlistLoadError {
            throw mapAllowlistError(err)
        }
    }

    private static func encodeAllowlist(_ config: AllowlistConfig) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var data = try encoder.encode(config)
        data.append(0x0A)
        return data
    }

    static func mapAllowlistError(_ error: AllowlistLoadError) -> JanusError {
        switch error {
        case .invalidPath:
            return JanusError(code: .invalidRequest, detailCode: "invalid_allowlist_path")
        case .openFailed(let err):
            if err == ENOENT {
                return JanusError(code: .targetUnavailable, detailCode: "allowlist_not_found")
            }
            return JanusError(code: .internalError, detailCode: "allowlist_open_failed")
        case .notRegularFile:
            return JanusError(code: .invalidRequest, detailCode: "allowlist_not_regular_file")
        case .symlinkForbidden:
            return JanusError(code: .policyDenied, detailCode: "symlink_forbidden")
        case .wrongOwner:
            return JanusError(code: .policyDenied, detailCode: "allowlist_wrong_owner")
        case .invalidPermissions:
            return JanusError(code: .policyDenied, detailCode: "allowlist_invalid_permissions")
        case .fileTooLarge:
            return JanusError(code: .invalidRequest, detailCode: "allowlist_too_large")
        case .invalidJSON:
            return JanusError(code: .invalidRequest, detailCode: "allowlist_invalid_json")
        case .unsupportedVersion:
            return JanusError(code: .invalidRequest, detailCode: "allowlist_unsupported_version")
        case .invalidField(let name, _):
            let sanitized = name.replacingOccurrences(of: ".", with: "_")
            return JanusError(code: .invalidRequest, detailCode: "allowlist_invalid_\(sanitized)")
        case .duplicateTargetID:
            return JanusError(code: .invalidRequest, detailCode: "allowlist_duplicate_target_id")
        case .unknownOperation:
            return JanusError(code: .invalidRequest, detailCode: "allowlist_unknown_operation")
        }
    }
}

struct CLIValidationError: Error, Sendable {
    let error: JanusError
    let message: String?

    init(error: JanusError, message: String? = nil) {
        self.error = error
        self.message = message
    }
}

enum StepUpCLI {
    static let bareTOTPMessage = "Refusing bare --totp flag; pass --totp-env <VAR> instead so codes never appear in process arguments or shell history."
    static let minElevationDurationSeconds = 60
    static let maxElevationDurationSeconds = 900

    static func rejectBareTOTPFlag(in args: [String], valueFlags: Set<String>) throws {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if arg == "--totp" || arg.hasPrefix("--totp=") {
                throw CLIValidationError(
                    error: JanusError(code: .invalidRequest, detailCode: "bare_totp_flag_forbidden"),
                    message: bareTOTPMessage
                )
            }
            if valueFlags.contains(arg) {
                i += 2
                continue
            }
            i += 1
        }
    }

    static func readTOTPEnvVar(
        named envVarName: String,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> String {
        guard !envVarName.isEmpty,
              let raw = environment[envVarName]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            throw CLIValidationError(
                error: JanusError(code: .invalidRequest, detailCode: "missing_totp_env"),
                message: "Environment variable specified by --totp-env is missing or empty."
            )
        }
        return raw
    }

    static func validateKnownFlags(
        in args: [String],
        valueFlags: Set<String>,
        boolFlags: Set<String>
    ) throws {
        var i = 0
        while i < args.count {
            let arg = args[i]
            if valueFlags.contains(arg) {
                guard i + 1 < args.count else {
                    throw CLIValidationError(error: JanusError(code: .invalidRequest, detailCode: "missing_flag_value"))
                }
                i += 2
                continue
            }
            if boolFlags.contains(arg) {
                i += 1
                continue
            }
            if arg.hasPrefix("-") {
                throw CLIValidationError(error: JanusError(code: .invalidRequest, detailCode: "unknown_flag"))
            }
            throw CLIValidationError(error: JanusError(code: .invalidRequest, detailCode: "unexpected_argument"))
        }
    }

    static func parseElevationDuration(_ raw: String) throws -> Int {
        guard let parsed = Int(raw),
              parsed >= minElevationDurationSeconds,
              parsed <= maxElevationDurationSeconds else {
            throw CLIValidationError(
                error: JanusError(code: .invalidRequest, detailCode: "invalid_elevation_duration"),
                message: "Duration must be an integer between 60 and 900 seconds."
            )
        }
        return parsed
    }
}
