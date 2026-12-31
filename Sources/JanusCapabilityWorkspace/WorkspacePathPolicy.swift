import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol

/// Enforces canonicalized workspace root containment and symlink-free `openat(..., O_NOFOLLOW)` traversal.
public enum WorkspacePathPolicy {
    public static let maxRelativePathBytes = 1_024

    public struct ValidatedRelativePath: Sendable, Equatable {
        public let normalized: String
        public let components: [String]
    }

    private static let deniedSensitiveSegments: Set<String> = [
        ".ssh",
        ".gnupg",
        ".aws",
        "com.apple.tcc",
    ]

    public static func selectRoot(requestedRoot: String?, target: AllowlistTarget) throws -> String {
        guard let roots = target.workspaceRoots, !roots.isEmpty else {
            throw CapabilityError(code: .policyDenied, detailCode: "workspace_roots_not_configured")
        }
        let chosen: String
        if let requestedRoot, !requestedRoot.isEmpty {
            guard roots.contains(requestedRoot) else {
                throw CapabilityError(code: .policyDenied, detailCode: "workspace_root_not_allowed")
            }
            chosen = requestedRoot
        } else {
            chosen = roots[0]
        }
        guard AllowlistLoader.isAllowedWorkspaceRoot(chosen) else {
            throw CapabilityError(code: .policyDenied, detailCode: "workspace_root_denied")
        }
        return chosen
    }

    public static func validateRelativePath(_ rawPath: String) throws -> ValidatedRelativePath {
        guard !rawPath.isEmpty,
              rawPath.utf8.count <= maxRelativePathBytes,
              !rawPath.utf8.contains(0),
              rawPath.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CapabilityError(code: .invalidRequest, detailCode: "invalid_relative_path")
        }
        guard !rawPath.hasPrefix("/"), !rawPath.hasPrefix("~") else {
            throw CapabilityError(code: .policyDenied, detailCode: "path_must_be_relative")
        }
        let components = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw CapabilityError(code: .invalidRequest, detailCode: "invalid_relative_path")
        }
        for idx in 0..<components.count {
            let comp = components[idx]
            let lowered = comp.lowercased()
            if comp.isEmpty || comp == "." {
                throw CapabilityError(code: .invalidRequest, detailCode: "invalid_relative_path")
            }
            if comp == ".." {
                throw CapabilityError(code: .policyDenied, detailCode: "path_traversal_forbidden")
            }
            if deniedSensitiveSegments.contains(lowered) {
                throw CapabilityError(code: .policyDenied, detailCode: "sensitive_path_forbidden")
            }
            if lowered == "library", idx + 1 < components.count, components[idx + 1].lowercased() == "keychains" {
                throw CapabilityError(code: .policyDenied, detailCode: "sensitive_path_forbidden")
            }
        }
        return ValidatedRelativePath(normalized: components.joined(separator: "/"), components: components)
    }

    /// Canonicalizes an allowlisted root via `realpath`, re-checks system/credential denials,
    /// and opens the directory with `O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`.
    public static func openCanonicalRootFD(configuredRoot: String) throws -> Int32 {
        guard AllowlistLoader.isAllowedWorkspaceRoot(configuredRoot) else {
            throw CapabilityError(code: .policyDenied, detailCode: "workspace_root_denied")
        }
        guard let resolvedPtr = realpath(configuredRoot, nil) else {
            if errno == ENOENT {
                throw CapabilityError(code: .targetUnavailable, detailCode: "workspace_root_missing")
            }
            throw CapabilityError(code: .policyDenied, detailCode: "workspace_root_unresolvable")
        }
        defer { free(resolvedPtr) }
        let canonical = String(cString: resolvedPtr)
        guard AllowlistLoader.isAllowedWorkspaceRoot(canonical) else {
            throw CapabilityError(code: .policyDenied, detailCode: "workspace_root_denied")
        }

        let fd = open(canonical, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ELOOP {
                throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
            }
            if errno == ENOENT {
                throw CapabilityError(code: .targetUnavailable, detailCode: "workspace_root_missing")
            }
            throw CapabilityError(code: .internalError, detailCode: "workspace_root_open_failed")
        }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            close(fd)
            throw CapabilityError(code: .policyDenied, detailCode: "workspace_root_not_directory")
        }
        return fd
    }

    /// Walks every directory component strictly via `openat(dirfd, comp, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`.
    /// Returns the open parent directory FD and the leaf filename. Caller must `close(parentFD)`.
    public static func openParentDirectoryFD(
        rootFD: Int32,
        components: [String]
    ) throws -> (parentFD: Int32, leafName: String) {
        guard let leafName = components.last else {
            throw CapabilityError(code: .invalidRequest, detailCode: "invalid_relative_path")
        }
        var currentFD = rootFD
        var ownsCurrentFD = false
        for component in components.dropLast() {
            let nextFD = openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let err = errno
                var st = stat()
                let isSymlink = (fstatat(currentFD, component, &st, AT_SYMLINK_NOFOLLOW) == 0)
                    && ((st.st_mode & S_IFMT) == S_IFLNK)
                if ownsCurrentFD { close(currentFD) }
                if err == ELOOP || isSymlink {
                    throw CapabilityError(code: .policyDenied, detailCode: "symlink_forbidden")
                }
                if err == ENOTDIR {
                    throw CapabilityError(code: .invalidRequest, detailCode: "parent_not_directory")
                }
                if err == ENOENT {
                    throw CapabilityError(code: .targetUnavailable, detailCode: "parent_directory_missing")
                }
                throw CapabilityError(code: .internalError, detailCode: "parent_open_failed")
            }
            if ownsCurrentFD { close(currentFD) }
            currentFD = nextFD
            ownsCurrentFD = true
        }
        if !ownsCurrentFD {
            let dupFD = dup(rootFD)
            guard dupFD >= 0 else {
                throw CapabilityError(code: .internalError, detailCode: "dup_failed")
            }
            currentFD = dupFD
        }
        return (currentFD, leafName)
    }
}
