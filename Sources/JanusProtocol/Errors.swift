import Foundation

/// Canonical Janus error codes matching `STATE_ATLAS.md` §1.1 (`0` = OK, `1..15` = errors).
public enum JanusErrorCode: String, Codable, Sendable, CaseIterable {
    case policyDenied = "POLICY_DENIED"
    case permissionRequired = "PERMISSION_REQUIRED"
    case permissionUnknown = "PERMISSION_UNKNOWN"
    case sessionLocked = "SESSION_LOCKED"
    case guiAbsent = "GUI_ABSENT"
    case hostUnavailable = "HOST_UNAVAILABLE"
    case targetUnavailable = "TARGET_UNAVAILABLE"
    case targetBusy = "TARGET_BUSY"
    case targetDegraded = "TARGET_DEGRADED"
    case deadlineExceeded = "DEADLINE_EXCEEDED"
    case approvalExpiring = "APPROVAL_EXPIRING"
    case pickerStalled = "PICKER_STALLED"
    case invalidRequest = "INVALID_REQUEST"
    case peerRejected = "PEER_REJECTED"
    case internalError = "INTERNAL_ERROR"

    /// Canonical OK integer code from the formal policy model.
    public static let okCode: UInt64 = 0

    /// Exact integer code matching `STATE_ATLAS.md` §1.1 (`1..15`).
    public var numericCode: UInt64 {
        switch self {
        case .policyDenied: return 1
        case .permissionRequired: return 2
        case .permissionUnknown: return 3
        case .sessionLocked: return 4
        case .guiAbsent: return 5
        case .hostUnavailable: return 6
        case .targetUnavailable: return 7
        case .targetBusy: return 8
        case .targetDegraded: return 9
        case .deadlineExceeded: return 10
        case .approvalExpiring: return 11
        case .pickerStalled: return 12
        case .invalidRequest: return 13
        case .peerRejected: return 14
        case .internalError: return 15
        }
    }

    /// Maps integer codes `1..15` back to `JanusErrorCode`; returns `nil` for `0` or out-of-range values.
    public init?(numericCode: UInt64) {
        switch numericCode {
        case 1: self = .policyDenied
        case 2: self = .permissionRequired
        case 3: self = .permissionUnknown
        case 4: self = .sessionLocked
        case 5: self = .guiAbsent
        case 6: self = .hostUnavailable
        case 7: self = .targetUnavailable
        case 8: self = .targetBusy
        case 9: self = .targetDegraded
        case 10: self = .deadlineExceeded
        case 11: self = .approvalExpiring
        case 12: self = .pickerStalled
        case 13: self = .invalidRequest
        case 14: self = .peerRejected
        case 15: self = .internalError
        default: return nil
        }
    }

    /// Canonical CLI exit code mapping matching `JANUS_MODULAR_ARCHITECTURE_V01.md` §4.
    public var cliExitCode: Int32 {
        switch self {
        case .invalidRequest: return 2
        case .policyDenied: return 10
        case .permissionRequired, .permissionUnknown: return 11
        case .sessionLocked, .guiAbsent, .hostUnavailable: return 12
        case .targetUnavailable: return 13
        case .targetBusy, .targetDegraded: return 14
        case .deadlineExceeded: return 15
        case .approvalExpiring, .pickerStalled: return 16
        case .peerRejected: return 77
        case .internalError: return 1
        }
    }

    public var defaultRetryable: Bool {
        switch self {
        case .targetBusy, .targetDegraded:
            return true
        case .policyDenied, .permissionRequired, .permissionUnknown,
             .sessionLocked, .guiAbsent, .hostUnavailable,
             .targetUnavailable, .deadlineExceeded, .approvalExpiring,
             .pickerStalled, .invalidRequest, .peerRejected, .internalError:
            return false
        }
    }
}

/// Structured machine-readable error payload returned over the wire.
/// Never carries raw window titles, screenshots, arguments, or environment values.
public struct JanusError: Codable, Sendable, Equatable, Error {
    public let code: JanusErrorCode
    public let service: String?
    public let retryable: Bool
    public let detailCode: String?

    public init(
        code: JanusErrorCode,
        service: String? = nil,
        retryable: Bool? = nil,
        detailCode: String? = nil
    ) {
        self.code = code
        self.service = service
        self.retryable = retryable ?? code.defaultRetryable
        self.detailCode = detailCode
    }
}
