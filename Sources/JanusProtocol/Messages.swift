import Foundation

/// Canonical operation identifiers matching `STATE_ATLAS.md` §1.2.
public enum JanusOperation {
    public static let health = "health"
    public static let capabilitiesList = "capabilities.list"
    public static let testWindowTitle = "test_window.title"
    public static let axTree = "ax.tree"
    public static let capture = "capture"
    public static let appleEventsQuery = "apple_events.query"
    public static let workspaceRead = "workspace.read"
    public static let workspaceWrite = "workspace.write"
    public static let inputSend = "input.send"
    public static let windowsList = "windows.list"
    public static let workspaceList = "workspace.list"
    public static let workspaceStat = "workspace.stat"
    public static let tccInspect = "tcc.inspect"
    public static let tccOrphans = "tcc.orphans"
    public static let tccReset = "tcc.reset"
    public static let elevationGrant = "elevation.grant"
    public static let elevationStatus = "elevation.status"
    public static let elevationRevoke = "elevation.revoke"

    public static let allKnown: Set<String> = [
        health,
        capabilitiesList,
        testWindowTitle,
        axTree,
        capture,
        appleEventsQuery,
        workspaceRead,
        workspaceWrite,
        inputSend,
        windowsList,
        workspaceList,
        workspaceStat,
        tccInspect,
        tccOrphans,
        tccReset,
        elevationGrant,
        elevationStatus,
        elevationRevoke,
    ]

    public static let controlOperations: Set<String> = [
        health,
        capabilitiesList,
    ]

    public static let headlessOperations: Set<String> = [
        workspaceRead,
        workspaceWrite,
        workspaceList,
        workspaceStat,
    ]

    public static let hostScopedOperations: Set<String> = [
        tccInspect,
        tccOrphans,
        tccReset,
        elevationGrant,
        elevationStatus,
        elevationRevoke,
    ]

    public static func opKind(for operation: String) -> UInt64 {
        switch operation {
        case health: return 0
        case capabilitiesList: return 1
        case testWindowTitle: return 2
        case axTree: return 3
        case capture: return 4
        case appleEventsQuery: return 5
        case workspaceRead: return 6
        case workspaceWrite: return 7
        case inputSend: return 8
        case windowsList: return 9
        case workspaceList: return 10
        case workspaceStat: return 11
        case tccInspect: return 12
        case tccOrphans: return 13
        case tccReset: return 14
        case elevationGrant: return 15
        case elevationStatus: return 16
        case elevationRevoke: return 17
        default: return 18
        }
    }
}

public enum JanusProtocolConstants {
    public static let wireVersion = 1
    public static let defaultDeadlineMs = 5_000
    public static let maxDeadlineMs = 5_000
    public static let maxFrameBytes = 1_048_576 // 1 MiB
}

public struct JanusRequest: Codable, Sendable, Equatable {
    public let version: Int
    public let requestId: String
    public let operation: String
    public let deadlineMs: Int
    public let params: [String: String]?
    public let attributionToken: String?

    public init(
        version: Int = JanusProtocolConstants.wireVersion,
        requestId: String = UUID().uuidString,
        operation: String,
        deadlineMs: Int = JanusProtocolConstants.defaultDeadlineMs,
        params: [String: String]? = nil,
        attributionToken: String? = nil
    ) {
        self.version = version
        self.requestId = requestId
        self.operation = operation
        self.deadlineMs = deadlineMs
        self.params = params
        self.attributionToken = attributionToken
    }
}

public struct JanusResponse: Codable, Sendable, Equatable {
    public let version: Int
    public let requestId: String
    public let operation: String
    public let ok: Bool
    public let policyVersion: String
    public let durationMs: Int
    public let payload: JanusPayload?
    public let error: JanusError?

    public init(
        version: Int = JanusProtocolConstants.wireVersion,
        requestId: String,
        operation: String,
        ok: Bool,
        policyVersion: String,
        durationMs: Int,
        payload: JanusPayload? = nil,
        error: JanusError? = nil
    ) {
        self.version = version
        self.requestId = requestId
        self.operation = operation
        self.ok = ok
        self.policyVersion = policyVersion
        self.durationMs = durationMs
        self.payload = payload
        self.error = error
    }

    public static func failure(
        requestId: String,
        operation: String,
        policyVersion: String = "v1",
        durationMs: Int = 0,
        error: JanusError
    ) -> JanusResponse {
        JanusResponse(
            version: JanusProtocolConstants.wireVersion,
            requestId: requestId,
            operation: operation,
            ok: false,
            policyVersion: policyVersion,
            durationMs: durationMs,
            payload: nil,
            error: error
        )
    }

    public static func success(
        requestId: String,
        operation: String,
        policyVersion: String,
        durationMs: Int,
        payload: JanusPayload
    ) -> JanusResponse {
        JanusResponse(
            version: JanusProtocolConstants.wireVersion,
            requestId: requestId,
            operation: operation,
            ok: true,
            policyVersion: policyVersion,
            durationMs: durationMs,
            payload: payload,
            error: nil
        )
    }
}

public struct CapabilityDescriptor: Codable, Sendable, Equatable {
    public let name: String
    public let requiredService: String?
    public let readOnly: Bool
    public let maxDeadlineMs: Int

    public init(
        name: String,
        requiredService: String?,
        readOnly: Bool,
        maxDeadlineMs: Int
    ) {
        self.name = name
        self.requiredService = requiredService
        self.readOnly = readOnly
        self.maxDeadlineMs = maxDeadlineMs
    }
}

public struct CapabilityStatus: Codable, Sendable, Equatable {
    public let name: String
    public let status: String // "ready" | "permission_required" | "expiring" | "degraded" | "unavailable"
    public let requiredService: String?
    public let readOnly: Bool

    public init(name: String, status: String, requiredService: String?, readOnly: Bool) {
        self.name = name
        self.status = status
        self.requiredService = requiredService
        self.readOnly = readOnly
    }
}

public struct ReadinessReport: Codable, Sendable, Equatable {
    public let sessionState: String // "unlocked_aqua" | "locked_aqua" | "gui_absent"
    public let permissions: [String: String] // service -> "granted" | "required" | "expiring" | "picker_stalled" | "unknown"
    public let capabilities: [CapabilityStatus]

    public init(
        sessionState: String,
        permissions: [String: String],
        capabilities: [CapabilityStatus]
    ) {
        self.sessionState = sessionState
        self.permissions = permissions
        self.capabilities = capabilities
    }
}

public struct HealthReport: Codable, Sendable, Equatable {
    public let status: String // "ok" | "degraded"
    public let hostVersion: String
    public let policyVersion: String
    public let uptimeMs: Int64
    public let openBreakers: [String]
    public let readiness: ReadinessReport?
    public let targetIds: [String]
    public let totpEnrolled: Bool
    public let activeElevationLeases: Int

    public init(
        status: String,
        hostVersion: String,
        policyVersion: String,
        uptimeMs: Int64,
        openBreakers: [String],
        readiness: ReadinessReport? = nil,
        targetIds: [String] = [],
        totpEnrolled: Bool = false,
        activeElevationLeases: Int = 0
    ) {
        self.status = status
        self.hostVersion = hostVersion
        self.policyVersion = policyVersion
        self.uptimeMs = uptimeMs
        self.openBreakers = openBreakers
        self.readiness = readiness
        self.targetIds = targetIds
        self.totpEnrolled = totpEnrolled
        self.activeElevationLeases = activeElevationLeases
    }

    private enum CodingKeys: String, CodingKey {
        case status
        case hostVersion
        case policyVersion
        case uptimeMs
        case openBreakers
        case readiness
        case targetIds
        case totpEnrolled
        case activeElevationLeases
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.status = try container.decode(String.self, forKey: .status)
        self.hostVersion = try container.decode(String.self, forKey: .hostVersion)
        self.policyVersion = try container.decode(String.self, forKey: .policyVersion)
        self.uptimeMs = try container.decode(Int64.self, forKey: .uptimeMs)
        self.openBreakers = try container.decode([String].self, forKey: .openBreakers)
        self.readiness = try container.decodeIfPresent(ReadinessReport.self, forKey: .readiness)
        self.targetIds = try container.decodeIfPresent([String].self, forKey: .targetIds) ?? []
        self.totpEnrolled = try container.decodeIfPresent(Bool.self, forKey: .totpEnrolled) ?? false
        self.activeElevationLeases = try container.decodeIfPresent(Int.self, forKey: .activeElevationLeases) ?? 0
    }
}

public struct AXBounds: Codable, Sendable, Equatable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct AXTreeNode: Codable, Sendable, Equatable {
    public let ref: String?
    public let identifier: String
    public let title: String
    public let role: String
    public let subrole: String
    public let bounds: AXBounds
    public let isEnabled: Bool
    public let hasKeyboardFocus: Bool
    public let toggleState: String? // "on" | "off" | "unknown" for toggle controls
    public let hasActiveSheet: Bool
    public let children: [AXTreeNode]

    public init(
        ref: String? = nil,
        identifier: String,
        title: String,
        role: String,
        subrole: String = "",
        bounds: AXBounds,
        isEnabled: Bool,
        hasKeyboardFocus: Bool,
        toggleState: String? = nil,
        hasActiveSheet: Bool = false,
        children: [AXTreeNode] = []
    ) {
        self.ref = ref
        self.identifier = identifier
        self.title = title
        self.role = role
        self.subrole = subrole
        self.bounds = bounds
        self.isEnabled = isEnabled
        self.hasKeyboardFocus = hasKeyboardFocus
        self.toggleState = toggleState
        self.hasActiveSheet = hasActiveSheet
        self.children = children
    }
}

public struct WindowTitleResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let pid: Int32
    public let launchGeneration: String
    public let title: String
    public let hasActiveSheet: Bool

    public init(
        targetId: String,
        pid: Int32,
        launchGeneration: String,
        title: String,
        hasActiveSheet: Bool
    ) {
        self.targetId = targetId
        self.pid = pid
        self.launchGeneration = launchGeneration
        self.title = title
        self.hasActiveSheet = hasActiveSheet
    }
}

public struct CaptureResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let mimeType: String
    public let width: Int
    public let height: Int
    public let byteCount: Int
    public let hasFD: Bool
    public let sha256: String

    public init(
        targetId: String,
        mimeType: String = "image/png",
        width: Int,
        height: Int,
        byteCount: Int,
        hasFD: Bool,
        sha256: String
    ) {
        self.targetId = targetId
        self.mimeType = mimeType
        self.width = width
        self.height = height
        self.byteCount = byteCount
        self.hasFD = hasFD
        self.sha256 = sha256
    }
}

public struct AppleEventsQueryResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let queryId: String
    public let value: String
    public let cached: Bool

    public init(
        targetId: String,
        queryId: String,
        value: String,
        cached: Bool
    ) {
        self.targetId = targetId
        self.queryId = queryId
        self.value = value
        self.cached = cached
    }
}

public struct WorkspaceReadResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let relativePath: String
    public let bytes: Int
    public let sha256: String
    public let contentBase64: String

    public init(
        targetId: String,
        relativePath: String,
        bytes: Int,
        sha256: String,
        contentBase64: String
    ) {
        self.targetId = targetId
        self.relativePath = relativePath
        self.bytes = bytes
        self.sha256 = sha256
        self.contentBase64 = contentBase64
    }
}

public struct WorkspaceWriteResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let relativePath: String
    public let bytes: Int
    public let sha256: String

    public init(
        targetId: String,
        relativePath: String,
        bytes: Int,
        sha256: String
    ) {
        self.targetId = targetId
        self.relativePath = relativePath
        self.bytes = bytes
        self.sha256 = sha256
    }
}

public struct InputSendResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let action: String
    public let eventsSent: Int

    public init(
        targetId: String,
        action: String,
        eventsSent: Int
    ) {
        self.targetId = targetId
        self.action = action
        self.eventsSent = eventsSent
    }
}

public struct WindowListEntry: Codable, Sendable, Equatable {
    public let windowId: UInt32
    public let title: String
    public let bounds: AXBounds
    public let isOnScreen: Bool

    public init(
        windowId: UInt32,
        title: String,
        bounds: AXBounds,
        isOnScreen: Bool
    ) {
        self.windowId = windowId
        self.title = title
        self.bounds = bounds
        self.isOnScreen = isOnScreen
    }
}

public struct WindowsListResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let pid: Int32
    public let launchGeneration: String
    public let windows: [WindowListEntry]

    public init(
        targetId: String,
        pid: Int32,
        launchGeneration: String,
        windows: [WindowListEntry]
    ) {
        self.targetId = targetId
        self.pid = pid
        self.launchGeneration = launchGeneration
        self.windows = windows
    }
}

public struct WorkspaceListEntry: Codable, Sendable, Equatable {
    public let name: String
    public let isDirectory: Bool
    public let isSymlink: Bool
    public let size: Int64

    public init(
        name: String,
        isDirectory: Bool,
        isSymlink: Bool,
        size: Int64
    ) {
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
    }
}

public struct WorkspaceListResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let relativePath: String
    public let entries: [WorkspaceListEntry]
    public let truncated: Bool

    public init(
        targetId: String,
        relativePath: String,
        entries: [WorkspaceListEntry],
        truncated: Bool
    ) {
        self.targetId = targetId
        self.relativePath = relativePath
        self.entries = entries
        self.truncated = truncated
    }
}

public struct WorkspaceStatResult: Codable, Sendable, Equatable {
    public let targetId: String
    public let relativePath: String
    public let size: Int64
    public let sha256: String?
    public let isRegularFile: Bool
    public let mtime: Double

    public init(
        targetId: String,
        relativePath: String,
        size: Int64,
        sha256: String?,
        isRegularFile: Bool,
        mtime: Double
    ) {
        self.targetId = targetId
        self.relativePath = relativePath
        self.size = size
        self.sha256 = sha256
        self.isRegularFile = isRegularFile
        self.mtime = mtime
    }
}

public struct TCCEntry: Codable, Sendable, Equatable {
    public let scope: String // "user" | "system"
    public let service: String
    public let client: String
    public let clientType: Int // 0 = bundle ID, 1 = absolute path
    public let authValue: Int
    public let authReason: Int?
    public let lastModified: Int64?
    public let classification: String // "active" | "orphan" | "signature_drift" | "adhoc_ephemeral"
    public let reason: String
    public let resolvedPath: String?
    public let requirement: String?
    public let resetSupported: Bool
    public let settingsPaneURL: String?

    public init(
        scope: String,
        service: String,
        client: String,
        clientType: Int,
        authValue: Int,
        authReason: Int? = nil,
        lastModified: Int64? = nil,
        classification: String,
        reason: String,
        resolvedPath: String? = nil,
        requirement: String? = nil,
        resetSupported: Bool,
        settingsPaneURL: String? = nil
    ) {
        self.scope = scope
        self.service = service
        self.client = client
        self.clientType = clientType
        self.authValue = authValue
        self.authReason = authReason
        self.lastModified = lastModified
        self.classification = classification
        self.reason = reason
        self.resolvedPath = resolvedPath
        self.requirement = requirement
        self.resetSupported = resetSupported
        self.settingsPaneURL = settingsPaneURL
    }
}

public struct TCCInspectResult: Codable, Sendable, Equatable {
    public let fdaGranted: Bool
    public let databasesRead: [String]
    public let skippedDatabases: [String]
    public let totalEntries: Int
    public let entries: [TCCEntry]
    public let counts: [String: Int]
    public let readOnly: Bool

    public init(
        fdaGranted: Bool,
        databasesRead: [String],
        skippedDatabases: [String] = [],
        totalEntries: Int,
        entries: [TCCEntry],
        counts: [String: Int],
        readOnly: Bool = true
    ) {
        self.fdaGranted = fdaGranted
        self.databasesRead = databasesRead
        self.skippedDatabases = skippedDatabases
        self.totalEntries = totalEntries
        self.entries = entries
        self.counts = counts
        self.readOnly = readOnly
    }
}

public struct TCCResetResult: Codable, Sendable, Equatable {
    public let service: String
    public let bundleId: String
    public let reset: Bool
    public let method: String // "tccutil" | "manual_required"
    public let exitCode: Int?
    public let settingsPaneURL: String?
    public let usedLeaseId: String?

    public init(
        service: String,
        bundleId: String,
        reset: Bool,
        method: String,
        exitCode: Int? = nil,
        settingsPaneURL: String? = nil,
        usedLeaseId: String? = nil
    ) {
        self.service = service
        self.bundleId = bundleId
        self.reset = reset
        self.method = method
        self.exitCode = exitCode
        self.settingsPaneURL = settingsPaneURL
        self.usedLeaseId = usedLeaseId
    }
}

public struct ElevationLeaseSummary: Codable, Sendable, Equatable, Identifiable {
    public var id: String { leaseId }
    public let leaseId: String
    public let scope: String
    public let issuedAt: String
    public let expiresAt: String
    public let remainingSeconds: Int

    public init(
        leaseId: String,
        scope: String,
        issuedAt: String,
        expiresAt: String,
        remainingSeconds: Int
    ) {
        self.leaseId = leaseId
        self.scope = scope
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.remainingSeconds = remainingSeconds
    }
}

public struct ElevationGrantResult: Codable, Sendable, Equatable {
    public let granted: Bool
    public let lease: ElevationLeaseSummary

    public init(granted: Bool, lease: ElevationLeaseSummary) {
        self.granted = granted
        self.lease = lease
    }
}

public struct ElevationStatusResult: Codable, Sendable, Equatable {
    public let totpEnrolled: Bool
    public let lockedOut: Bool
    public let lockoutRemainingSeconds: Int
    public let activeLeases: [ElevationLeaseSummary]

    public init(
        totpEnrolled: Bool,
        lockedOut: Bool,
        lockoutRemainingSeconds: Int,
        activeLeases: [ElevationLeaseSummary]
    ) {
        self.totpEnrolled = totpEnrolled
        self.lockedOut = lockedOut
        self.lockoutRemainingSeconds = lockoutRemainingSeconds
        self.activeLeases = activeLeases
    }
}

public struct ElevationRevokeResult: Codable, Sendable, Equatable {
    public let revokedCount: Int
    public let leaseId: String?
    public let activeLeaseCount: Int

    public init(
        revokedCount: Int,
        leaseId: String? = nil,
        activeLeaseCount: Int
    ) {
        self.revokedCount = revokedCount
        self.leaseId = leaseId
        self.activeLeaseCount = activeLeaseCount
    }
}

public enum JanusPayload: Codable, Sendable, Equatable {
    case health(HealthReport)
    case capabilities([CapabilityDescriptor])
    case readiness(ReadinessReport)
    case windowTitle(WindowTitleResult)
    case axTree(AXTreeNode)
    case capture(CaptureResult)
    case appleEventsQuery(AppleEventsQueryResult)
    case workspaceRead(WorkspaceReadResult)
    case workspaceWrite(WorkspaceWriteResult)
    case inputSend(InputSendResult)
    case windowsList(WindowsListResult)
    case workspaceList(WorkspaceListResult)
    case workspaceStat(WorkspaceStatResult)
    case tccInspect(TCCInspectResult)
    case tccReset(TCCResetResult)
    case elevationGrant(ElevationGrantResult)
    case elevationStatus(ElevationStatusResult)
    case elevationRevoke(ElevationRevokeResult)

    private enum CodingKeys: String, CodingKey {
        case type
        case value
    }

    private enum Kind: String, Codable {
        case health
        case capabilities
        case readiness
        case windowTitle = "window_title"
        case axTree = "ax_tree"
        case capture
        case appleEventsQuery = "apple_events_query"
        case workspaceRead = "workspace_read"
        case workspaceWrite = "workspace_write"
        case inputSend = "input_send"
        case windowsList = "windows_list"
        case workspaceList = "workspace_list"
        case workspaceStat = "workspace_stat"
        case tccInspect = "tcc_inspect"
        case tccReset = "tcc_reset"
        case elevationGrant = "elevation_grant"
        case elevationStatus = "elevation_status"
        case elevationRevoke = "elevation_revoke"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(Kind.self, forKey: .type)
        switch kind {
        case .health:
            self = .health(try container.decode(HealthReport.self, forKey: .value))
        case .capabilities:
            self = .capabilities(try container.decode([CapabilityDescriptor].self, forKey: .value))
        case .readiness:
            self = .readiness(try container.decode(ReadinessReport.self, forKey: .value))
        case .windowTitle:
            self = .windowTitle(try container.decode(WindowTitleResult.self, forKey: .value))
        case .axTree:
            self = .axTree(try container.decode(AXTreeNode.self, forKey: .value))
        case .capture:
            self = .capture(try container.decode(CaptureResult.self, forKey: .value))
        case .appleEventsQuery:
            self = .appleEventsQuery(try container.decode(AppleEventsQueryResult.self, forKey: .value))
        case .workspaceRead:
            self = .workspaceRead(try container.decode(WorkspaceReadResult.self, forKey: .value))
        case .workspaceWrite:
            self = .workspaceWrite(try container.decode(WorkspaceWriteResult.self, forKey: .value))
        case .inputSend:
            self = .inputSend(try container.decode(InputSendResult.self, forKey: .value))
        case .windowsList:
            self = .windowsList(try container.decode(WindowsListResult.self, forKey: .value))
        case .workspaceList:
            self = .workspaceList(try container.decode(WorkspaceListResult.self, forKey: .value))
        case .workspaceStat:
            self = .workspaceStat(try container.decode(WorkspaceStatResult.self, forKey: .value))
        case .tccInspect:
            self = .tccInspect(try container.decode(TCCInspectResult.self, forKey: .value))
        case .tccReset:
            self = .tccReset(try container.decode(TCCResetResult.self, forKey: .value))
        case .elevationGrant:
            self = .elevationGrant(try container.decode(ElevationGrantResult.self, forKey: .value))
        case .elevationStatus:
            self = .elevationStatus(try container.decode(ElevationStatusResult.self, forKey: .value))
        case .elevationRevoke:
            self = .elevationRevoke(try container.decode(ElevationRevokeResult.self, forKey: .value))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .health(let report):
            try container.encode(Kind.health, forKey: .type)
            try container.encode(report, forKey: .value)
        case .capabilities(let descriptors):
            try container.encode(Kind.capabilities, forKey: .type)
            try container.encode(descriptors, forKey: .value)
        case .readiness(let report):
            try container.encode(Kind.readiness, forKey: .type)
            try container.encode(report, forKey: .value)
        case .windowTitle(let result):
            try container.encode(Kind.windowTitle, forKey: .type)
            try container.encode(result, forKey: .value)
        case .axTree(let node):
            try container.encode(Kind.axTree, forKey: .type)
            try container.encode(node, forKey: .value)
        case .capture(let result):
            try container.encode(Kind.capture, forKey: .type)
            try container.encode(result, forKey: .value)
        case .appleEventsQuery(let result):
            try container.encode(Kind.appleEventsQuery, forKey: .type)
            try container.encode(result, forKey: .value)
        case .workspaceRead(let result):
            try container.encode(Kind.workspaceRead, forKey: .type)
            try container.encode(result, forKey: .value)
        case .workspaceWrite(let result):
            try container.encode(Kind.workspaceWrite, forKey: .type)
            try container.encode(result, forKey: .value)
        case .inputSend(let result):
            try container.encode(Kind.inputSend, forKey: .type)
            try container.encode(result, forKey: .value)
        case .windowsList(let result):
            try container.encode(Kind.windowsList, forKey: .type)
            try container.encode(result, forKey: .value)
        case .workspaceList(let result):
            try container.encode(Kind.workspaceList, forKey: .type)
            try container.encode(result, forKey: .value)
        case .workspaceStat(let result):
            try container.encode(Kind.workspaceStat, forKey: .type)
            try container.encode(result, forKey: .value)
        case .tccInspect(let result):
            try container.encode(Kind.tccInspect, forKey: .type)
            try container.encode(result, forKey: .value)
        case .tccReset(let result):
            try container.encode(Kind.tccReset, forKey: .type)
            try container.encode(result, forKey: .value)
        case .elevationGrant(let result):
            try container.encode(Kind.elevationGrant, forKey: .type)
            try container.encode(result, forKey: .value)
        case .elevationStatus(let result):
            try container.encode(Kind.elevationStatus, forKey: .type)
            try container.encode(result, forKey: .value)
        case .elevationRevoke(let result):
            try container.encode(Kind.elevationRevoke, forKey: .type)
            try container.encode(result, forKey: .value)
        }
    }
}
