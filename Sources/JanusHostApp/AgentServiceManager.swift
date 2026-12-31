import Foundation
import ServiceManagement

/// Manages JanusHost's embedded `SMAppService` LaunchAgent registration.
/// Pure `ServiceManagement` API — zero shell execution or plist tampering.
enum AgentServiceManager {
    static let plistName = "com.lixiaolai.janus.host.plist"

    struct StatusReport: Codable, Equatable, Sendable {
        let plistName: String
        let status: String
        let requiresApproval: Bool
        let supported: Bool
        let error: String?

        init(
            plistName: String = AgentServiceManager.plistName,
            status: String,
            requiresApproval: Bool,
            supported: Bool,
            error: String? = nil
        ) {
            self.plistName = plistName
            self.status = status
            self.requiresApproval = requiresApproval
            self.supported = supported
            self.error = error
        }
    }

    static func statusReport() -> StatusReport {
        let service = SMAppService.agent(plistName: plistName)
        let mapped = mapStatus(service.status)
        return StatusReport(
            status: mapped,
            requiresApproval: service.status == .requiresApproval,
            supported: true
        )
    }

    static func register() -> (report: StatusReport, ok: Bool) {
        let service = SMAppService.agent(plistName: plistName)
        do {
            try service.register()
            let mapped = mapStatus(service.status)
            return (
                StatusReport(
                    status: mapped,
                    requiresApproval: service.status == .requiresApproval,
                    supported: true
                ),
                true
            )
        } catch {
            let mapped = mapStatus(service.status)
            return (
                StatusReport(
                    status: mapped,
                    requiresApproval: service.status == .requiresApproval,
                    supported: true,
                    error: error.localizedDescription
                ),
                false
            )
        }
    }

    static func unregister() -> (report: StatusReport, ok: Bool) {
        let service = SMAppService.agent(plistName: plistName)
        do {
            try service.unregister()
            let mapped = mapStatus(service.status)
            return (
                StatusReport(
                    status: mapped,
                    requiresApproval: service.status == .requiresApproval,
                    supported: true
                ),
                true
            )
        } catch {
            let mapped = mapStatus(service.status)
            return (
                StatusReport(
                    status: mapped,
                    requiresApproval: service.status == .requiresApproval,
                    supported: true,
                    error: error.localizedDescription
                ),
                false
            )
        }
    }

    static func runAndExit(action: AgentAction) -> Never {
        let outcome: (report: StatusReport, ok: Bool)
        switch action {
        case .status:
            outcome = (statusReport(), true)
        case .register:
            outcome = register()
        case .unregister:
            outcome = unregister()
        }
        emitAndExit(report: outcome.report, ok: outcome.ok)
    }

    private static func mapStatus(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: return "not_registered"
        case .enabled: return "enabled"
        case .requiresApproval: return "requires_approval"
        case .notFound: return "not_found"
        @unknown default: return "unknown"
        }
    }

    private static func emitAndExit(report: StatusReport, ok: Bool) -> Never {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(report), let line = String(data: data, encoding: .utf8) {
            print(line)
        } else {
            print("{\"plistName\":\"\(plistName)\",\"requiresApproval\":false,\"status\":\"error\",\"supported\":false}")
        }
        fflush(stdout)
        exit(ok ? 0 : 1)
    }
}
