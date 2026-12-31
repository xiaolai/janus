import Foundation
import JanusProtocol

// MARK: - Canonical State Enumerations (`STATE_ATLAS.md` §1.2)

public enum SessionState: UInt64, Sendable, Equatable {
    case unlockedAqua = 0
    case lockedAqua = 1
    case guiAbsent = 2

    public var wireName: String {
        switch self {
        case .unlockedAqua: return "unlocked_aqua"
        case .lockedAqua: return "locked_aqua"
        case .guiAbsent: return "gui_absent"
        }
    }
}

public enum TCCState: UInt64, Sendable, Equatable {
    case granted = 0
    case required = 1
    case expiring = 2
    case pickerStalled = 3
    case unknown = 4

    public var wireName: String {
        switch self {
        case .granted: return "granted"
        case .required: return "required"
        case .expiring: return "expiring"
        case .pickerStalled: return "picker_stalled"
        case .unknown: return "unknown"
        }
    }
}

public enum CircuitState: UInt64, Sendable, Equatable {
    case closed = 0
    case open = 1
    case halfOpen = 2

    public var wireName: String {
        switch self {
        case .closed: return "closed"
        case .open: return "open"
        case .halfOpen: return "half_open"
        }
    }
}

public enum CircuitEvent: UInt64, Sendable, Equatable {
    case success = 0
    case hangFailure = 1
    case tick = 2
}

public enum ReadinessState: UInt64, Sendable, Equatable {
    case guiAbsent = 0
    case sessionLocked = 1
    case permissionRequired = 2
    case ready = 3
    case approvalExpiring = 4
    case degraded = 5

    public var wireName: String {
        switch self {
        case .guiAbsent: return "gui_absent"
        case .sessionLocked: return "session_locked"
        case .permissionRequired: return "permission_required"
        case .ready: return "ready"
        case .approvalExpiring: return "approval_expiring"
        case .degraded: return "degraded"
        }
    }
}

public enum PolicyDecision: Sendable, Equatable {
    case allow(targetID: String)
    case deny(code: JanusErrorCode, detailCode: String)
}

// MARK: - 6 Proved Total Model Functions (0-divergence parity with `verification/policy/vectors.json`)

public struct PolicyEvalResult: Sendable, Equatable {
    public let allowed: Bool
    public let errorCode: UInt64
    public let controlLane: Bool

    public init(allowed: Bool, errorCode: UInt64, controlLane: Bool) {
        self.allowed = allowed
        self.errorCode = errorCode
        self.controlLane = controlLane
    }

    public var janusErrorCode: JanusErrorCode? {
        JanusErrorCode(numericCode: errorCode)
    }
}

public enum PolicyEngine {
    public static func evaluate(
        peerOK: UInt64,
        reqValid: UInt64,
        opKind: UInt64,
        targetAllowed: UInt64,
        sessionState: UInt64,
        tccState: UInt64
    ) -> PolicyEvalResult {
        if peerOK != 1 {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.peerRejected.numericCode, controlLane: false)
        }
        if reqValid != 1 {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.invalidRequest.numericCode, controlLane: false)
        }
        if opKind >= 18 {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode, controlLane: false)
        }
        if opKind <= 1 {
            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: true)
        }
        if targetAllowed != 1 {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode, controlLane: false)
        }
        if sessionState > SessionState.guiAbsent.rawValue {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.invalidRequest.numericCode, controlLane: false)
        }
        if opKind == 6 || opKind == 7 || opKind == 10 || opKind == 11
            || opKind == 14 || opKind == 15 || opKind == 16 || opKind == 17 {
            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)
        }
        if opKind == 12 || opKind == 13 {
            if tccState == TCCState.granted.rawValue {
                return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)
            }
            if tccState == TCCState.required.rawValue {
                return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.permissionRequired.numericCode, controlLane: false)
            }
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.permissionUnknown.numericCode, controlLane: false)
        }
        if sessionState == SessionState.guiAbsent.rawValue {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.guiAbsent.numericCode, controlLane: false)
        }
        if sessionState == SessionState.lockedAqua.rawValue {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.sessionLocked.numericCode, controlLane: false)
        }
        if tccState == TCCState.required.rawValue {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.permissionRequired.numericCode, controlLane: false)
        }
        if tccState == TCCState.pickerStalled.rawValue {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.pickerStalled.numericCode, controlLane: false)
        }
        if tccState >= TCCState.unknown.rawValue {
            return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.permissionUnknown.numericCode, controlLane: false)
        }
        if tccState == TCCState.expiring.rawValue {
            if opKind == JanusOperation.opKind(for: JanusOperation.capture) {
                return PolicyEvalResult(allowed: false, errorCode: JanusErrorCode.approvalExpiring.numericCode, controlLane: false)
            }
            return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)
        }
        return PolicyEvalResult(allowed: true, errorCode: JanusErrorCode.okCode, controlLane: false)
    }
}

public struct CircuitStepResult: Sendable, Equatable {
    public let valid: Bool
    public let nextState: UInt64
    public let nextFailCount: UInt64
    public let rejectCode: UInt64

    public init(valid: Bool, nextState: UInt64, nextFailCount: UInt64, rejectCode: UInt64) {
        self.valid = valid
        self.nextState = nextState
        self.nextFailCount = nextFailCount
        self.rejectCode = rejectCode
    }
}

public enum CircuitBreakerModel {
    public static func step(
        curState: UInt64,
        event: UInt64,
        failCount: UInt64,
        threshold: UInt64,
        backoffElapsed: UInt64
    ) -> CircuitStepResult {
        if curState > CircuitState.halfOpen.rawValue
            || event > CircuitEvent.tick.rawValue
            || backoffElapsed > 1
            || threshold == 0 {
            return CircuitStepResult(
                valid: false,
                nextState: CircuitState.open.rawValue,
                nextFailCount: failCount,
                rejectCode: JanusErrorCode.targetDegraded.numericCode
            )
        }
        if curState == CircuitState.closed.rawValue {
            if event == CircuitEvent.success.rawValue {
                return CircuitStepResult(valid: true, nextState: CircuitState.closed.rawValue, nextFailCount: 0, rejectCode: JanusErrorCode.okCode)
            }
            if event == CircuitEvent.hangFailure.rawValue {
                if failCount < threshold - 1 {
                    return CircuitStepResult(valid: true, nextState: CircuitState.closed.rawValue, nextFailCount: failCount + 1, rejectCode: JanusErrorCode.okCode)
                }
                if failCount < threshold {
                    return CircuitStepResult(valid: true, nextState: CircuitState.open.rawValue, nextFailCount: failCount + 1, rejectCode: JanusErrorCode.okCode)
                }
                return CircuitStepResult(valid: true, nextState: CircuitState.open.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.okCode)
            }
            return CircuitStepResult(valid: true, nextState: CircuitState.closed.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.okCode)
        }
        if curState == CircuitState.open.rawValue {
            if event == CircuitEvent.tick.rawValue {
                if backoffElapsed == 1 {
                    return CircuitStepResult(valid: true, nextState: CircuitState.halfOpen.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.okCode)
                }
                return CircuitStepResult(valid: true, nextState: CircuitState.open.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.targetDegraded.numericCode)
            }
            return CircuitStepResult(valid: false, nextState: CircuitState.open.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.targetDegraded.numericCode)
        }
        // halfOpen
        if event == CircuitEvent.success.rawValue {
            return CircuitStepResult(valid: true, nextState: CircuitState.closed.rawValue, nextFailCount: 0, rejectCode: JanusErrorCode.okCode)
        }
        if event == CircuitEvent.hangFailure.rawValue {
            let nextCount = failCount < threshold ? failCount + 1 : failCount
            return CircuitStepResult(valid: true, nextState: CircuitState.open.rawValue, nextFailCount: nextCount, rejectCode: JanusErrorCode.okCode)
        }
        return CircuitStepResult(valid: true, nextState: CircuitState.halfOpen.rawValue, nextFailCount: failCount, rejectCode: JanusErrorCode.okCode)
    }
}

public struct AdmissionResult: Sendable, Equatable {
    public let allowed: Bool
    public let errorCode: UInt64

    public init(allowed: Bool, errorCode: UInt64) {
        self.allowed = allowed
        self.errorCode = errorCode
    }

    public var janusErrorCode: JanusErrorCode? {
        JanusErrorCode(numericCode: errorCode)
    }
}

public enum AdmissionGate {
    public static func check(opKind: UInt64, inFlight: UInt64, cbState: UInt64) -> AdmissionResult {
        if opKind <= 1 {
            return AdmissionResult(allowed: true, errorCode: JanusErrorCode.okCode)
        }
        if opKind >= 18 {
            return AdmissionResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode)
        }
        if cbState == CircuitState.open.rawValue || cbState >= 3 {
            return AdmissionResult(allowed: false, errorCode: JanusErrorCode.targetDegraded.numericCode)
        }
        if inFlight >= 1 {
            return AdmissionResult(allowed: false, errorCode: JanusErrorCode.targetBusy.numericCode)
        }
        return AdmissionResult(allowed: true, errorCode: JanusErrorCode.okCode)
    }
}

public struct IdentityFenceResult: Sendable, Equatable {
    public let allowed: Bool
    public let errorCode: UInt64

    public init(allowed: Bool, errorCode: UInt64) {
        self.allowed = allowed
        self.errorCode = errorCode
    }

    public var janusErrorCode: JanusErrorCode? {
        JanusErrorCode(numericCode: errorCode)
    }
}

public enum IdentityFence {
    public static func check(
        pidCount: UInt64,
        shaMatch: UInt64,
        genCurrent: UInt64,
        genExpected: UInt64
    ) -> IdentityFenceResult {
        if pidCount == 0 {
            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.targetUnavailable.numericCode)
        }
        if pidCount > 1 {
            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode)
        }
        if shaMatch != 1 {
            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.targetUnavailable.numericCode)
        }
        if genCurrent != genExpected {
            return IdentityFenceResult(allowed: false, errorCode: JanusErrorCode.targetUnavailable.numericCode)
        }
        return IdentityFenceResult(allowed: true, errorCode: JanusErrorCode.okCode)
    }
}

public struct ReadinessEvalResult: Sendable, Equatable {
    public let state: UInt64
    public let readyForAX: Bool
    public let readyForCapture: Bool

    public init(state: UInt64, readyForAX: Bool, readyForCapture: Bool) {
        self.state = state
        self.readyForAX = readyForAX
        self.readyForCapture = readyForCapture
    }
}

public enum ReadinessEvaluator {
    public static func evaluate(
        sessionState: UInt64,
        axTrust: UInt64,
        sckState: UInt64,
        openBreakers: UInt64
    ) -> ReadinessEvalResult {
        if sessionState >= SessionState.guiAbsent.rawValue {
            return ReadinessEvalResult(state: ReadinessState.guiAbsent.rawValue, readyForAX: false, readyForCapture: false)
        }
        if sessionState == SessionState.lockedAqua.rawValue {
            return ReadinessEvalResult(state: ReadinessState.sessionLocked.rawValue, readyForAX: false, readyForCapture: false)
        }
        if axTrust != 0 {
            return ReadinessEvalResult(state: ReadinessState.permissionRequired.rawValue, readyForAX: false, readyForCapture: false)
        }
        if openBreakers > 0 {
            return ReadinessEvalResult(state: ReadinessState.degraded.rawValue, readyForAX: false, readyForCapture: false)
        }
        if sckState == TCCState.expiring.rawValue || sckState == TCCState.pickerStalled.rawValue {
            return ReadinessEvalResult(state: ReadinessState.approvalExpiring.rawValue, readyForAX: true, readyForCapture: false)
        }
        if sckState == TCCState.granted.rawValue {
            return ReadinessEvalResult(state: ReadinessState.ready.rawValue, readyForAX: true, readyForCapture: true)
        }
        return ReadinessEvalResult(state: ReadinessState.ready.rawValue, readyForAX: true, readyForCapture: false)
    }
}

public struct StepUpResult: Sendable, Equatable {
    public let allowed: Bool
    public let errorCode: UInt64

    public init(allowed: Bool, errorCode: UInt64) {
        self.allowed = allowed
        self.errorCode = errorCode
    }

    public var janusErrorCode: JanusErrorCode? {
        JanusErrorCode(numericCode: errorCode)
    }
}

public enum StepUpGate {
    public static func evaluate(
        requiresStepUp: UInt64,
        totpEnrolled: UInt64,
        lockedOut: UInt64,
        leaseValid: UInt64,
        totpValid: UInt64
    ) -> StepUpResult {
        if requiresStepUp == 0 {
            return StepUpResult(allowed: true, errorCode: JanusErrorCode.okCode)
        }
        if requiresStepUp >= 2 {
            return StepUpResult(allowed: false, errorCode: JanusErrorCode.invalidRequest.numericCode)
        }
        if totpEnrolled != 1 {
            return StepUpResult(allowed: false, errorCode: JanusErrorCode.permissionRequired.numericCode)
        }
        if lockedOut != 0 {
            return StepUpResult(allowed: false, errorCode: JanusErrorCode.targetDegraded.numericCode)
        }
        if leaseValid >= 2 || totpValid >= 2 {
            return StepUpResult(allowed: false, errorCode: JanusErrorCode.invalidRequest.numericCode)
        }
        if leaseValid == 1 || totpValid == 1 {
            return StepUpResult(allowed: true, errorCode: JanusErrorCode.okCode)
        }
        return StepUpResult(allowed: false, errorCode: JanusErrorCode.policyDenied.numericCode)
    }
}
