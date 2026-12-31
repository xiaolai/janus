import Foundation
import JanusProtocol

/// Thread-safe circuit breaker backed by the proved `CircuitBreakerModel.step`.
/// Exponential backoff schedule: `5s -> 10s -> 30s` (configurable for unit tests).
public final class CircuitBreaker: @unchecked Sendable {
    public struct Snapshot: Sendable, Equatable {
        public let state: CircuitState
        public let failCount: UInt64
        public let backoffSeconds: TimeInterval
        public let openedAt: TimeInterval?
    }

    public static let defaultThreshold: UInt64 = 3
    public static let defaultBackoffSchedule: [TimeInterval] = [5.0, 10.0, 30.0]

    private let lock = NSLock()
    private let threshold: UInt64
    private let backoffSchedule: [TimeInterval]
    private let clock: @Sendable () -> TimeInterval

    private var state: CircuitState
    private var failCount: UInt64 = 0
    private var backoffIndex: Int = 0
    private var openedAt: TimeInterval?

    public init(
        threshold: UInt64 = CircuitBreaker.defaultThreshold,
        backoffSchedule: [TimeInterval] = CircuitBreaker.defaultBackoffSchedule,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.threshold = threshold
        self.backoffSchedule = backoffSchedule.isEmpty ? Self.defaultBackoffSchedule : backoffSchedule
        self.clock = clock
        // Fail closed immediately if configured with threshold == 0.
        self.state = threshold == 0 ? .open : .closed
        self.openedAt = threshold == 0 ? clock() : nil
    }

    public func currentState() -> CircuitState {
        lock.withLock {
            advanceTickLocked(now: clock())
            return state
        }
    }

    public func snapshot() -> Snapshot {
        lock.withLock {
            advanceTickLocked(now: clock())
            return Snapshot(
                state: state,
                failCount: failCount,
                backoffSeconds: currentBackoffLocked(),
                openedAt: openedAt
            )
        }
    }

    public func canAdmit(opKind: UInt64, inFlight: UInt64) -> AdmissionResult {
        lock.withLock {
            advanceTickLocked(now: clock())
            return AdmissionGate.check(opKind: opKind, inFlight: inFlight, cbState: state.rawValue)
        }
    }

    @discardableResult
    public func recordSuccess() -> CircuitStepResult {
        lock.withLock {
            let result = CircuitBreakerModel.step(
                curState: state.rawValue,
                event: CircuitEvent.success.rawValue,
                failCount: failCount,
                threshold: threshold,
                backoffElapsed: 0
            )
            applyLocked(result, now: clock())
            if state == .closed {
                backoffIndex = 0
                openedAt = nil
            }
            return result
        }
    }

    @discardableResult
    public func recordHangFailure() -> CircuitStepResult {
        lock.withLock {
            let previousState = state
            let result = CircuitBreakerModel.step(
                curState: state.rawValue,
                event: CircuitEvent.hangFailure.rawValue,
                failCount: failCount,
                threshold: threshold,
                backoffElapsed: 0
            )
            applyLocked(result, now: clock())
            if state == .open && previousState != .open {
                openedAt = clock()
                if previousState == .halfOpen && backoffIndex + 1 < backoffSchedule.count {
                    backoffIndex += 1
                }
            }
            return result
        }
    }

    @discardableResult
    public func tick() -> CircuitStepResult {
        lock.withLock {
            advanceTickLocked(now: clock())
            return CircuitStepResult(
                valid: true,
                nextState: state.rawValue,
                nextFailCount: failCount,
                rejectCode: state == .open ? JanusErrorCode.targetDegraded.numericCode : JanusErrorCode.okCode
            )
        }
    }

    private func currentBackoffLocked() -> TimeInterval {
        backoffSchedule[min(backoffIndex, backoffSchedule.count - 1)]
    }

    private func advanceTickLocked(now: TimeInterval) {
        guard state == .open else { return }
        let elapsed: UInt64
        if let openedAt, now - openedAt >= currentBackoffLocked() {
            elapsed = 1
        } else {
            elapsed = 0
        }
        let result = CircuitBreakerModel.step(
            curState: state.rawValue,
            event: CircuitEvent.tick.rawValue,
            failCount: failCount,
            threshold: threshold,
            backoffElapsed: elapsed
        )
        applyLocked(result, now: now)
    }

    private func applyLocked(_ result: CircuitStepResult, now: TimeInterval) {
        state = CircuitState(rawValue: result.nextState) ?? .open
        failCount = result.nextFailCount
        if state == .open && openedAt == nil {
            openedAt = now
        }
    }
}

/// Manages one `CircuitBreaker` per `(targetID, operation)` key.
public final class CircuitBreakerRegistry: @unchecked Sendable {
    public static func key(targetID: String, operation: String) -> String {
        "\(targetID)::\(operation)"
    }

    private let lock = NSLock()
    private var breakers: [String: CircuitBreaker] = [:]
    private let threshold: UInt64
    private let backoffSchedule: [TimeInterval]
    private let clock: @Sendable () -> TimeInterval

    public init(
        threshold: UInt64 = CircuitBreaker.defaultThreshold,
        backoffSchedule: [TimeInterval] = CircuitBreaker.defaultBackoffSchedule,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.threshold = threshold
        self.backoffSchedule = backoffSchedule
        self.clock = clock
    }

    public func breaker(for targetID: String, operation: String) -> CircuitBreaker {
        breaker(for: Self.key(targetID: targetID, operation: operation))
    }

    public func breaker(for key: String) -> CircuitBreaker {
        lock.withLock {
            if let existing = breakers[key] {
                return existing
            }
            let created = CircuitBreaker(
                threshold: threshold,
                backoffSchedule: backoffSchedule,
                clock: clock
            )
            breakers[key] = created
            return created
        }
    }

    public func openBreakers() -> [String] {
        let entries = lock.withLock { Array(breakers) }
        return entries
            .filter { $0.value.currentState() == .open }
            .map(\.key)
            .sorted()
    }
}
