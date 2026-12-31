import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol

public enum TCCResetPlan: Sendable, Equatable {
    case tccutil(service: TCCServiceInfo, bundleId: String, argv: [String])
    case manualRequired(service: TCCServiceInfo, client: String, settingsPaneURL: String)
}

/// Validates and builds zero-shell `/usr/bin/tccutil` argv invocations strictly for single-target bundle IDs.
/// Refuses `"All"`, unknown services, unscoped resets, wildcards, and path-only clients.
public enum TCCResetCommandBuilder {
    public static let tccutilExecutablePath = "/usr/bin/tccutil"

    /// Strict reverse-DNS-style single-target bundle identifier check.
    public static func isValidBundleIdentifier(_ raw: String) -> Bool {
        guard !raw.hasPrefix("/"),
              !raw.hasSuffix("."),
              raw.contains("."),
              AllowlistLoader.isSafeToken(raw, maxLength: 128) else {
            return false
        }
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count >= 2 && parts.allSatisfy { !$0.isEmpty }
    }

    public static func planReset(service rawService: String, client rawClient: String) throws -> TCCResetPlan {
        guard let serviceInfo = TCCServiceAllowlist.lookup(rawService) else {
            throw CapabilityError(code: .policyDenied, service: "FullDiskAccess", detailCode: "tcc_service_not_allowlisted")
        }
        guard !rawClient.isEmpty, !rawClient.utf8.contains(0) else {
            throw CapabilityError(code: .invalidRequest, service: "FullDiskAccess", detailCode: "missing_tcc_client")
        }
        // Path-only entries cannot be reset by bundle ID via tccutil; return System Settings pane URL cleanly.
        if rawClient.hasPrefix("/") {
            return .manualRequired(
                service: serviceInfo,
                client: rawClient,
                settingsPaneURL: serviceInfo.settingsPaneURL
            )
        }
        guard isValidBundleIdentifier(rawClient) else {
            throw CapabilityError(code: .invalidRequest, service: "FullDiskAccess", detailCode: "invalid_bundle_identifier")
        }
        return .tccutil(
            service: serviceInfo,
            bundleId: rawClient,
            argv: ["reset", serviceInfo.tccutilName, rawClient]
        )
    }

    public static func executeTCCUtil(argv: [String], deadline: DispatchTime) throws -> Int32 {
        guard argv.count == 3, argv[0] == "reset" else {
            throw CapabilityError(code: .policyDenied, service: "FullDiskAccess", detailCode: "invalid_tccutil_argv")
        }
        if DispatchTime.now() >= deadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "FullDiskAccess",
                detailCode: "tccutil_timeout",
                isHangFailure: true
            )
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tccutilExecutablePath)
        process.arguments = argv
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        do {
            try process.run()
        } catch {
            throw CapabilityError(code: .internalError, service: "FullDiskAccess", detailCode: "tccutil_launch_failed")
        }

        while process.isRunning {
            if DispatchTime.now() >= deadline {
                process.terminate()
                throw CapabilityError(
                    code: .deadlineExceeded,
                    service: "FullDiskAccess",
                    detailCode: "tccutil_timeout",
                    isHangFailure: true
                )
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return process.terminationStatus
    }
}

/// Headless-safe read-only `tcc.inspect` capability (opKind 12).
/// Requires Full Disk Access (`Privacy_AllFiles`); works over SSH when `gui_absent`.
public final class TCCInspectCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.tccInspect,
        requiredService: FullDiskAccessProbe.serviceName,
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    public let reader: TCCDatabaseReader
    public let fdaProbe: FullDiskAccessProbe

    public init(
        reader: TCCDatabaseReader = TCCDatabaseReader(),
        fdaProbe: FullDiskAccessProbe = FullDiskAccessProbe()
    ) {
        self.reader = reader
        self.fdaProbe = fdaProbe
    }

    public func preflight() -> CapabilityPreflight {
        fdaProbe.preflight()
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        if DispatchTime.now() >= deadline {
            throw CapabilityError(code: .deadlineExceeded, service: FullDiskAccessProbe.serviceName, detailCode: "tcc_inspect_timeout", isHangFailure: true)
        }
        let result = reader.inspect(fdaGranted: fdaProbe.isGranted(), orphansOnly: false)
        return CapabilityExecutionResult(payload: .tccInspect(result))
    }
}

/// Headless-safe read-only `tcc.orphans` capability (opKind 13).
/// Returns only `orphan`, `signature_drift`, and `adhoc_ephemeral` rows.
public final class TCCOrphansCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.tccOrphans,
        requiredService: FullDiskAccessProbe.serviceName,
        readOnly: true,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    public let reader: TCCDatabaseReader
    public let fdaProbe: FullDiskAccessProbe

    public init(
        reader: TCCDatabaseReader = TCCDatabaseReader(),
        fdaProbe: FullDiskAccessProbe = FullDiskAccessProbe()
    ) {
        self.reader = reader
        self.fdaProbe = fdaProbe
    }

    public func preflight() -> CapabilityPreflight {
        fdaProbe.preflight()
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        if DispatchTime.now() >= deadline {
            throw CapabilityError(code: .deadlineExceeded, service: FullDiskAccessProbe.serviceName, detailCode: "tcc_orphans_timeout", isHangFailure: true)
        }
        let result = reader.inspect(fdaGranted: fdaProbe.isGranted(), orphansOnly: true)
        return CapabilityExecutionResult(payload: .tccInspect(result))
    }
}

/// Single-target `tcc.reset` capability (opKind 14).
/// Enforced by `StepUpGate` in `JanusHostRuntime` before dispatch; executes `/usr/bin/tccutil` with argv only.
public final class TCCResetCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.tccReset,
        requiredService: nil,
        readOnly: false,
        maxDeadlineMs: JanusProtocolConstants.maxDeadlineMs
    )

    public var requiresAquaSession: Bool { false }

    private let runner: @Sendable ([String], DispatchTime) throws -> Int32

    public init(
        runner: @escaping @Sendable ([String], DispatchTime) throws -> Int32 = TCCResetCommandBuilder.executeTCCUtil(argv:deadline:)
    ) {
        self.runner = runner
    }

    public func preflight() -> CapabilityPreflight {
        .granted
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard let rawService = request.params?["service"], !rawService.isEmpty else {
            throw CapabilityError(code: .invalidRequest, detailCode: "missing_tcc_service")
        }
        guard let rawClient = request.params?["bundleId"] ?? request.params?["client"], !rawClient.isEmpty else {
            throw CapabilityError(code: .invalidRequest, detailCode: "missing_tcc_client")
        }

        let plan = try TCCResetCommandBuilder.planReset(service: rawService, client: rawClient)
        switch plan {
        case .manualRequired(let serviceInfo, let client, let paneURL):
            return CapabilityExecutionResult(payload: .tccReset(TCCResetResult(
                service: serviceInfo.service,
                bundleId: client,
                reset: false,
                method: "manual_required",
                exitCode: nil,
                settingsPaneURL: paneURL
            )))
        case .tccutil(let serviceInfo, let bundleId, let argv):
            let status = try runner(argv, deadline)
            return CapabilityExecutionResult(payload: .tccReset(TCCResetResult(
                service: serviceInfo.service,
                bundleId: bundleId,
                reset: status == 0,
                method: "tccutil",
                exitCode: Int(status),
                settingsPaneURL: serviceInfo.settingsPaneURL
            )))
        }
    }
}
