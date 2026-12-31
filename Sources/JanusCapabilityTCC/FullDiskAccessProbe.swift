import Darwin
import Foundation
import JanusHostCore
import JanusPolicy

/// Promptless Full Disk Access (`Privacy_AllFiles`) probe.
/// Never triggers interactive TCC authorization dialogs.
public struct FullDiskAccessProbe: Sendable {
    public static let serviceName = "FullDiskAccess"

    public static var defaultUserTCCPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/com.apple.TCC/TCC.db")
            .path
    }

    public static let defaultSystemTCCPath = "/Library/Application Support/com.apple.TCC/TCC.db"

    private let probeImpl: @Sendable () -> CapabilityPreflight

    public init(probePaths: [String] = [FullDiskAccessProbe.defaultUserTCCPath, FullDiskAccessProbe.defaultSystemTCCPath]) {
        self.probeImpl = {
            var sawMissing = false
            for path in probePaths {
                let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0 {
                    close(fd)
                    return CapabilityPreflight(state: .granted, service: Self.serviceName)
                }
                let err = errno
                if err == EPERM || err == EACCES {
                    return CapabilityPreflight(
                        state: .required,
                        service: Self.serviceName,
                        detailCode: "fda_required"
                    )
                }
                if err == ENOENT {
                    sawMissing = true
                    continue
                }
                return CapabilityPreflight(
                    state: .unknown,
                    service: Self.serviceName,
                    detailCode: "fda_probe_error_\(err)"
                )
            }
            return CapabilityPreflight(
                state: .unknown,
                service: Self.serviceName,
                detailCode: sawMissing ? "tcc_db_not_found" : "fda_probe_unknown"
            )
        }
    }

    public init(checker: @escaping @Sendable () -> CapabilityPreflight) {
        self.probeImpl = checker
    }

    public func preflight() -> CapabilityPreflight {
        probeImpl()
    }

    public func isGranted() -> Bool {
        probeImpl().state == .granted
    }
}
