import CryptoKit
import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol

public enum WorkspaceConstants {
    public static let maxReadBytes = 262_144  // 256 KiB
    public static let maxWriteBytes = 262_144 // 256 KiB
    public static let maxListEntries = 256
    public static let maxListScanEntries = 4_096
}

private func workspaceSHA256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

/// Scoped headless-safe `workspace.read` capability (`JAN-C03`).
/// Never follows symlinks, refuses non-regular files, and enforces a 256 KiB byte cap.
public final class WorkspaceReadCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.workspaceRead,
        requiredService: nil,
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    public init() {}

    public func preflight() -> CapabilityPreflight {
        .granted
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard let rawPath = request.params?["path"] else {
            throw CapabilityError(code: .invalidRequest, detailCode: "missing_path")
        }
        let configuredRoot = try WorkspacePathPolicy.selectRoot(
            requestedRoot: request.params?["root"],
            target: target
        )
        let rel = try WorkspacePathPolicy.validateRelativePath(rawPath)

        let rootFD = try WorkspacePathPolicy.openCanonicalRootFD(configuredRoot: configuredRoot)
        defer { close(rootFD) }

        let (parentFD, leafName) = try WorkspacePathPolicy.openParentDirectoryFD(
            rootFD: rootFD,
            components: rel.components
        )
        defer { close(parentFD) }

        let fileFD = openat(parentFD, leafName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fileFD >= 0 else {
            if errno == ELOOP {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if errno == ENOENT {
                throw CapabilityError(code: .targetUnavailable, detailCode: "file_not_found")
            }
            throw CapabilityError(code: .internalError, detailCode: "file_open_failed")
        }
        defer { close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0 else {
            throw CapabilityError(code: .internalError, detailCode: "file_stat_failed")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw CapabilityError(code: .invalidRequest, detailCode: "not_regular_file")
        }
        guard st.st_size >= 0 && st.st_size <= Int64(WorkspaceConstants.maxReadBytes) else {
            throw CapabilityError(code: .invalidRequest, detailCode: "file_too_large")
        }

        var data = Data()
        data.reserveCapacity(Int(st.st_size))
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            if DispatchTime.now() >= deadline {
                throw CapabilityError(
                    code: .deadlineExceeded,
                    detailCode: "workspace_read_timeout",
                    isHangFailure: true
                )
            }
            let n = read(fileFD, &buffer, buffer.count)
            if n == 0 { break }
            if n < 0 {
                if errno == EINTR { continue }
                throw CapabilityError(code: .internalError, detailCode: "file_read_failed")
            }
            if data.count + n > WorkspaceConstants.maxReadBytes {
                throw CapabilityError(code: .invalidRequest, detailCode: "file_too_large")
            }
            data.append(contentsOf: buffer.prefix(n))
        }

        return CapabilityExecutionResult(payload: .workspaceRead(WorkspaceReadResult(
            targetId: target.id,
            relativePath: rel.normalized,
            bytes: data.count,
            sha256: workspaceSHA256Hex(data),
            contentBase64: data.base64EncodedString()
        )))
    }
}

/// Scoped headless-safe atomic `workspace.write` capability (`JAN-C03`).
/// Writes to a `0600` temp file created inside the verified parent `dirfd`, calls `fsync`, and atomically `renameat`s.
public final class WorkspaceWriteCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.workspaceWrite,
        requiredService: nil,
        readOnly: false,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    public init() {}

    public func preflight() -> CapabilityPreflight {
        .granted
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard let rawPath = request.params?["path"] else {
            throw CapabilityError(code: .invalidRequest, detailCode: "missing_path")
        }
        guard let contentBase64 = request.params?["contentBase64"],
              let payload = Data(base64Encoded: contentBase64) else {
            throw CapabilityError(code: .invalidRequest, detailCode: "invalid_content_base64")
        }
        guard payload.count <= WorkspaceConstants.maxWriteBytes else {
            throw CapabilityError(code: .invalidRequest, detailCode: "payload_too_large")
        }

        let configuredRoot = try WorkspacePathPolicy.selectRoot(
            requestedRoot: request.params?["root"],
            target: target
        )
        let rel = try WorkspacePathPolicy.validateRelativePath(rawPath)

        let rootFD = try WorkspacePathPolicy.openCanonicalRootFD(configuredRoot: configuredRoot)
        defer { close(rootFD) }

        let (parentFD, leafName) = try WorkspacePathPolicy.openParentDirectoryFD(
            rootFD: rootFD,
            components: rel.components
        )
        defer { close(parentFD) }

        var parentStat = stat()
        guard fstat(parentFD, &parentStat) == 0 else {
            throw CapabilityError(code: .internalError, detailCode: "parent_stat_failed")
        }

        // Refuse overwriting symlinks, non-regular files, hardlinks (st_nlink > 1), or cross-device targets.
        var existingStat = stat()
        if fstatat(parentFD, leafName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let modeType = existingStat.st_mode & S_IFMT
            if modeType == S_IFLNK {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if modeType != S_IFREG {
                throw CapabilityError(code: .invalidRequest, detailCode: "not_regular_file")
            }
            if existingStat.st_dev != parentStat.st_dev {
                throw CapabilityError(code: .policyDenied, detailCode: "cross_device_forbidden")
            }
            if existingStat.st_nlink > 1 {
                throw CapabilityError(code: .policyDenied, detailCode: "hardlink_forbidden")
            }
        } else if errno != ENOENT {
            throw CapabilityError(code: .internalError, detailCode: "file_stat_failed")
        }

        let tmpName = ".janus-tmp-\(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(16))"
        let tmpFD = openat(parentFD, tmpName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard tmpFD >= 0 else {
            if errno == ELOOP {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            throw CapabilityError(code: .internalError, detailCode: "temp_file_create_failed")
        }

        var tmpStat = stat()
        guard fstat(tmpFD, &tmpStat) == 0, tmpStat.st_dev == parentStat.st_dev else {
            close(tmpFD)
            _ = unlinkat(parentFD, tmpName, 0)
            throw CapabilityError(code: .policyDenied, detailCode: "cross_device_forbidden")
        }

        var tempNeedsUnlink = true
        defer {
            if tempNeedsUnlink {
                _ = unlinkat(parentFD, tmpName, 0)
            }
        }

        do {
            try payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                var written = 0
                while written < raw.count {
                    if DispatchTime.now() >= deadline {
                        throw CapabilityError(
                            code: .deadlineExceeded,
                            detailCode: "workspace_write_timeout",
                            isHangFailure: true
                        )
                    }
                    let n = write(tmpFD, base.advanced(by: written), raw.count - written)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw CapabilityError(code: .internalError, detailCode: "file_write_failed")
                    }
                    written += n
                }
            }
            if fsync(tmpFD) != 0 {
                throw CapabilityError(code: .internalError, detailCode: "file_fsync_failed")
            }
        } catch {
            close(tmpFD)
            throw error
        }
        close(tmpFD)

        // Re-check leaf immediately before rename to avoid racing onto a directory/symlink/hardlink/foreign device.
        var preRenameStat = stat()
        if fstatat(parentFD, leafName, &preRenameStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let modeType = preRenameStat.st_mode & S_IFMT
            if modeType == S_IFLNK {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if modeType != S_IFREG {
                throw CapabilityError(code: .invalidRequest, detailCode: "not_regular_file")
            }
            if preRenameStat.st_dev != parentStat.st_dev {
                throw CapabilityError(code: .policyDenied, detailCode: "cross_device_forbidden")
            }
            if preRenameStat.st_nlink > 1 {
                throw CapabilityError(code: .policyDenied, detailCode: "hardlink_forbidden")
            }
        } else if errno != ENOENT {
            throw CapabilityError(code: .internalError, detailCode: "file_stat_failed")
        }

        guard renameat(parentFD, tmpName, parentFD, leafName) == 0 else {
            throw CapabilityError(code: .internalError, detailCode: "atomic_rename_failed")
        }
        tempNeedsUnlink = false
        _ = fsync(parentFD)

        return CapabilityExecutionResult(payload: .workspaceWrite(WorkspaceWriteResult(
            targetId: target.id,
            relativePath: rel.normalized,
            bytes: payload.count,
            sha256: workspaceSHA256Hex(payload)
        )))
    }
}

/// Scoped headless-safe `workspace.list` capability (`<= 256` entries, `O_NOFOLLOW`, deterministic sort).
public final class WorkspaceListCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.workspaceList,
        requiredService: nil,
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    public init() {}

    public func preflight() -> CapabilityPreflight {
        .granted
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        let configuredRoot = try WorkspacePathPolicy.selectRoot(
            requestedRoot: request.params?["root"],
            target: target
        )
        let rootFD = try WorkspacePathPolicy.openCanonicalRootFD(configuredRoot: configuredRoot)
        defer { close(rootFD) }

        let dirFD: Int32
        let normalizedPath: String
        let rawPath = request.params?["path"]
        if let rawPath, !rawPath.isEmpty, rawPath != "." {
            let rel = try WorkspacePathPolicy.validateRelativePath(rawPath)
            let (parentFD, leafName) = try WorkspacePathPolicy.openParentDirectoryFD(
                rootFD: rootFD,
                components: rel.components
            )
            defer { close(parentFD) }

            let subFD = openat(parentFD, leafName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if subFD < 0 {
                let err = errno
                var st = stat()
                let isSymlink = (fstatat(parentFD, leafName, &st, AT_SYMLINK_NOFOLLOW) == 0)
                    && ((st.st_mode & S_IFMT) == S_IFLNK)
                if err == ELOOP || isSymlink {
                    throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
                }
                if err == ENOTDIR {
                    throw CapabilityError(code: .invalidRequest, detailCode: "not_directory")
                }
                if err == ENOENT {
                    throw CapabilityError(code: .targetUnavailable, detailCode: "directory_not_found")
                }
                throw CapabilityError(code: .internalError, detailCode: "directory_open_failed")
            }
            dirFD = subFD
            normalizedPath = rel.normalized
        } else {
            let dupFD = dup(rootFD)
            guard dupFD >= 0 else {
                throw CapabilityError(code: .internalError, detailCode: "dup_failed")
            }
            dirFD = dupFD
            normalizedPath = "."
        }

        // `fdopendir` takes ownership of `dirFD` on success; `closedir` closes it.
        guard let dirStream = fdopendir(dirFD) else {
            close(dirFD)
            throw CapabilityError(code: .internalError, detailCode: "directory_open_failed")
        }
        defer { closedir(dirStream) }

        var collected: [WorkspaceListEntry] = []
        var hitScanCap = false
        while let entryPtr = readdir(dirStream) {
            if DispatchTime.now() >= deadline {
                throw CapabilityError(
                    code: .deadlineExceeded,
                    detailCode: "workspace_list_timeout",
                    isHangFailure: true
                )
            }
            let name: String = withUnsafePointer(to: &entryPtr.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(entryPtr.pointee.d_namlen) + 1) { cStr in
                    String(cString: cStr)
                }
            }
            if name == "." || name == ".." {
                continue
            }
            if collected.count >= WorkspaceConstants.maxListScanEntries {
                hitScanCap = true
                break
            }
            var st = stat()
            guard fstatat(dirFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
                continue
            }
            let modeType = st.st_mode & S_IFMT
            collected.append(WorkspaceListEntry(
                name: name,
                isDirectory: modeType == S_IFDIR,
                isSymlink: modeType == S_IFLNK,
                size: st.st_size
            ))
        }

        collected.sort { $0.name < $1.name }
        let truncated = hitScanCap || collected.count > WorkspaceConstants.maxListEntries
        let bounded = truncated ? Array(collected.prefix(WorkspaceConstants.maxListEntries)) : collected

        return CapabilityExecutionResult(payload: .workspaceList(WorkspaceListResult(
            targetId: target.id,
            relativePath: normalizedPath,
            entries: bounded,
            truncated: truncated
        )))
    }
}

/// Scoped headless-safe `workspace.stat` capability (refuses symlinks; hashes regular files within read cap).
public final class WorkspaceStatCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.workspaceStat,
        requiredService: nil,
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    public init() {}

    public func preflight() -> CapabilityPreflight {
        .granted
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard let rawPath = request.params?["path"] else {
            throw CapabilityError(code: .invalidRequest, detailCode: "missing_path")
        }
        let configuredRoot = try WorkspacePathPolicy.selectRoot(
            requestedRoot: request.params?["root"],
            target: target
        )
        let rel = try WorkspacePathPolicy.validateRelativePath(rawPath)

        let rootFD = try WorkspacePathPolicy.openCanonicalRootFD(configuredRoot: configuredRoot)
        defer { close(rootFD) }

        let (parentFD, leafName) = try WorkspacePathPolicy.openParentDirectoryFD(
            rootFD: rootFD,
            components: rel.components
        )
        defer { close(parentFD) }

        var st = stat()
        guard fstatat(parentFD, leafName, &st, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT {
                throw CapabilityError(code: .targetUnavailable, detailCode: "file_not_found")
            }
            throw CapabilityError(code: .internalError, detailCode: "file_stat_failed")
        }
        let modeType = st.st_mode & S_IFMT
        if modeType == S_IFLNK {
            throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
        }
        let isRegular = modeType == S_IFREG
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000.0

        var digest: String? = nil
        if isRegular && st.st_size >= 0 && st.st_size <= Int64(WorkspaceConstants.maxReadBytes) {
            let fileFD = openat(parentFD, leafName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard fileFD >= 0 else {
                if errno == ELOOP {
                    throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
                }
                throw CapabilityError(code: .internalError, detailCode: "file_open_failed")
            }
            defer { close(fileFD) }

            var openedStat = stat()
            guard fstat(fileFD, &openedStat) == 0,
                  (openedStat.st_mode & S_IFMT) == S_IFREG,
                  openedStat.st_dev == st.st_dev,
                  openedStat.st_ino == st.st_ino,
                  openedStat.st_size >= 0,
                  openedStat.st_size <= Int64(WorkspaceConstants.maxReadBytes) else {
                throw CapabilityError(code: .invalidRequest, detailCode: "file_changed_during_stat")
            }

            var hasher = SHA256()
            var total = 0
            var buffer = [UInt8](repeating: 0, count: 16_384)
            while true {
                if DispatchTime.now() >= deadline {
                    throw CapabilityError(
                        code: .deadlineExceeded,
                        detailCode: "workspace_stat_timeout",
                        isHangFailure: true
                    )
                }
                let n = read(fileFD, &buffer, buffer.count)
                if n == 0 { break }
                if n < 0 {
                    if errno == EINTR { continue }
                    throw CapabilityError(code: .internalError, detailCode: "file_read_failed")
                }
                total += n
                if total > WorkspaceConstants.maxReadBytes {
                    throw CapabilityError(code: .invalidRequest, detailCode: "file_too_large")
                }
                hasher.update(data: buffer.prefix(n))
            }
            digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }

        return CapabilityExecutionResult(payload: .workspaceStat(WorkspaceStatResult(
            targetId: target.id,
            relativePath: rel.normalized,
            size: st.st_size,
            sha256: digest,
            isRegularFile: isRegular,
            mtime: mtime
        )))
    }
}
