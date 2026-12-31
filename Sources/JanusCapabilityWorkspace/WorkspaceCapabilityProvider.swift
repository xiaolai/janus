import CryptoKit
import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol

public enum WorkspaceConstants {
    public static let maxReadBytes = 262_144  // 256 KiB
    public static let maxWriteBytes = 262_144 // 256 KiB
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

        // Refuse overwriting symlinks or non-regular files.
        var existingStat = stat()
        if fstatat(parentFD, leafName, &existingStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let modeType = existingStat.st_mode & S_IFMT
            if modeType == S_IFLNK {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if modeType != S_IFREG {
                throw CapabilityError(code: .invalidRequest, detailCode: "not_regular_file")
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

        // Re-check leaf immediately before rename to avoid racing onto a directory/symlink.
        var preRenameStat = stat()
        if fstatat(parentFD, leafName, &preRenameStat, AT_SYMLINK_NOFOLLOW) == 0 {
            let modeType = preRenameStat.st_mode & S_IFMT
            if modeType == S_IFLNK {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if modeType != S_IFREG {
                throw CapabilityError(code: .invalidRequest, detailCode: "not_regular_file")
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
