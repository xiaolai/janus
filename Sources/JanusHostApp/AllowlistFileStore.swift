import Darwin
import Foundation
import JanusPolicy
import JanusProtocol

enum AllowlistFileStoreError: LocalizedError {
    case invalidPath
    case symlinkForbidden
    case duplicateTargetID(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidPath:
            return "Invalid allowlist file path."
        case .symlinkForbidden:
            return "Refusing to read or write through a symbolic link."
        case .duplicateTargetID(let id):
            return "A target with ID \"\(id)\" already exists in the allowlist."
        case .writeFailed(let detail):
            return "Failed to write allowlist: \(detail)"
        }
    }
}

enum AllowlistFileStore {
    struct FileStatus: Equatable, Sendable {
        let exists: Bool
        let isSymlink: Bool
        let modeString: String?
        let isModeValid: Bool
        let loadError: String?
        let config: AllowlistConfig?
    }

    static func inspect(at path: String) -> FileStatus {
        guard !path.isEmpty, path.hasPrefix("/") else {
            return FileStatus(
                exists: false,
                isSymlink: false,
                modeString: nil,
                isModeValid: false,
                loadError: "Invalid allowlist path.",
                config: nil
            )
        }

        var st = stat()
        if lstat(path, &st) != 0 {
            if errno == ENOENT {
                return FileStatus(
                    exists: false,
                    isSymlink: false,
                    modeString: nil,
                    isModeValid: false,
                    loadError: nil,
                    config: nil
                )
            }
            return FileStatus(
                exists: false,
                isSymlink: false,
                modeString: nil,
                isModeValid: false,
                loadError: String(cString: strerror(errno)),
                config: nil
            )
        }

        let isSymlink = (st.st_mode & S_IFMT) == S_IFLNK
        let perms = st.st_mode & 0o777
        let modeString = String(format: "%04o", perms)
        let isModeValid = !isSymlink && ((st.st_mode & S_IFMT) == S_IFREG) && ((st.st_mode & 0o077) == 0)

        do {
            let loaded = try AllowlistLoader.load(from: path)
            return FileStatus(
                exists: true,
                isSymlink: isSymlink,
                modeString: modeString,
                isModeValid: isModeValid,
                loadError: nil,
                config: loaded
            )
        } catch {
            return FileStatus(
                exists: true,
                isSymlink: isSymlink,
                modeString: modeString,
                isModeValid: isModeValid,
                loadError: describeError(error),
                config: nil
            )
        }
    }

    static func writeStarterAllowlist(to path: String, policyVersion: String = "v1") throws -> AllowlistConfig {
        let starter = AllowlistConfig(
            version: AllowlistConfig.supportedVersion,
            policyVersion: policyVersion,
            targets: []
        )
        try writeAtomically(starter, to: path)
        return try AllowlistLoader.load(from: path)
    }

    static func addTarget(_ target: AllowlistTarget, to path: String) throws -> AllowlistConfig {
        var existingTargets: [AllowlistTarget] = []
        var policyVersion = "v1"
        var attributionTokens: [AttributionTokenEntry]? = nil

        var st = stat()
        if lstat(path, &st) == 0 {
            if (st.st_mode & S_IFMT) == S_IFLNK {
                throw AllowlistFileStoreError.symlinkForbidden
            }
            let current = try AllowlistLoader.load(from: path)
            if current.target(id: target.id) != nil {
                throw AllowlistFileStoreError.duplicateTargetID(target.id)
            }
            existingTargets = current.targets
            policyVersion = current.policyVersion
            attributionTokens = current.attributionTokens
        } else if errno != ENOENT {
            throw AllowlistFileStoreError.writeFailed(String(cString: strerror(errno)))
        }

        existingTargets.append(target)
        let updated = AllowlistConfig(
            version: AllowlistConfig.supportedVersion,
            policyVersion: policyVersion,
            targets: existingTargets,
            attributionTokens: attributionTokens
        )
        try writeAtomically(updated, to: path)
        return try AllowlistLoader.load(from: path)
    }

    static func writeAtomically(_ config: AllowlistConfig, to path: String) throws {
        guard !path.isEmpty, path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw AllowlistFileStoreError.invalidPath
        }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        if segments.contains("..") {
            throw AllowlistFileStoreError.invalidPath
        }

        try AllowlistLoader.validate(config)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(config) + Data("\n".utf8)
        _ = try AllowlistLoader.parseAndValidate(data: encoded)

        let url = URL(fileURLWithPath: path)
        let parentURL = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        chmod(parentURL.path, 0o700)

        var existingStat = stat()
        if lstat(path, &existingStat) == 0 && (existingStat.st_mode & S_IFMT) == S_IFLNK {
            throw AllowlistFileStoreError.symlinkForbidden
        }

        let tempPath = parentURL
            .appendingPathComponent(".allowlist.tmp.\(UUID().uuidString)")
            .path
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw AllowlistFileStoreError.writeFailed(String(cString: strerror(errno)))
        }

        var moved = false
        defer {
            if !moved {
                unlink(tempPath)
            }
        }

        if fchmod(fd, 0o600) != 0 {
            let err = errno
            close(fd)
            throw AllowlistFileStoreError.writeFailed(String(cString: strerror(err)))
        }

        try encoded.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var offset = 0
            while offset < rawBuf.count {
                let written = Darwin.write(fd, base.advanced(by: offset), rawBuf.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = errno
                    close(fd)
                    throw AllowlistFileStoreError.writeFailed(String(cString: strerror(err)))
                }
                offset += written
            }
        }

        _ = fsync(fd)
        if close(fd) != 0 {
            throw AllowlistFileStoreError.writeFailed(String(cString: strerror(errno)))
        }

        if rename(tempPath, path) != 0 {
            throw AllowlistFileStoreError.writeFailed(String(cString: strerror(errno)))
        }
        moved = true
    }

    static func describeError(_ error: Error) -> String {
        if let storeErr = error as? AllowlistFileStoreError {
            return storeErr.localizedDescription
        }
        if let loadErr = error as? AllowlistLoadError {
            switch loadErr {
            case .invalidPath:
                return "Allowlist path must be an absolute path without '..'."
            case .openFailed(let code):
                return "Unable to open allowlist (\(String(cString: strerror(code))))."
            case .notRegularFile:
                return "Allowlist path is not a regular file."
            case .symlinkForbidden:
                return "Allowlist path cannot be a symbolic link."
            case .wrongOwner(let actual, let expected):
                return "Allowlist owner mismatch (uid \(actual), expected \(expected))."
            case .invalidPermissions(let mode):
                return "Allowlist permissions must be 0600 (found \(String(format: "%04o", mode)))."
            case .fileTooLarge(let actual):
                return "Allowlist exceeds 1 MiB size limit (\(actual) bytes)."
            case .invalidJSON(let detail):
                return "Invalid allowlist JSON: \(detail)"
            case .unsupportedVersion(let ver):
                return "Unsupported allowlist version \(ver)."
            case .invalidField(let name, let value):
                return "Invalid field \(name): \(value)"
            case .duplicateTargetID(let id):
                return "Duplicate target ID: \(id)"
            case .unknownOperation(let op):
                return "Operation not allowed in target policy: \(op)"
            }
        }
        return error.localizedDescription
    }
}
