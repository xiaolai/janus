import Darwin
import Foundation
import JanusProtocol

/// Dedicated non-cooperative serial `DispatchQueue` pool (`maxInFlight = 1` per target ID)
/// with deadline timers and atomic generation-token late-result discarding.
public final class PerPIDWorkerPool: @unchecked Sendable {
    public enum WorkOutcome: Sendable {
        case success(CapabilityExecutionResult)
        case failure(CapabilityError)
        case deadlineExceeded
    }

    private final class TargetSlot {
        let queue: DispatchQueue
        var inFlight = false
        var generation: UInt64 = 0

        init(targetID: String) {
            self.queue = DispatchQueue(label: "com.lixiaolai.janus.worker.\(targetID)", qos: .userInitiated)
        }
    }

    private final class DispatchToken: @unchecked Sendable {
        private let lock = NSLock()
        private var resolved = false
        private var timer: DispatchSourceTimer?

        func attachTimer(_ timer: DispatchSourceTimer) {
            let cancelImmediately = lock.withLock { () -> Bool in
                if resolved { return true }
                self.timer = timer
                return false
            }
            if cancelImmediately {
                timer.cancel()
            } else {
                timer.resume()
            }
        }

        func claim() -> Bool {
            var timerToCancel: DispatchSourceTimer?
            let won = lock.withLock { () -> Bool in
                guard !resolved else { return false }
                resolved = true
                timerToCancel = timer
                timer = nil
                return true
            }
            timerToCancel?.cancel()
            return won
        }
    }

    private let lock = NSLock()
    private var slots: [String: TargetSlot] = [:]
    private var lateDiscards: Int = 0
    private let timerQueue = DispatchQueue(label: "com.lixiaolai.janus.worker.timers", qos: .userInteractive)
    private let replyQueue = DispatchQueue(
        label: "com.lixiaolai.janus.worker.replies",
        qos: .userInteractive,
        attributes: .concurrent
    )
    private let onLateDiscard: (@Sendable (String) -> Void)?

    public init(onLateDiscard: (@Sendable (String) -> Void)? = nil) {
        self.onLateDiscard = onLateDiscard
    }

    public static func slotKey(targetID: String, operation: String) -> String {
        "\(targetID)::\(operation)"
    }

    public func isInFlight(targetID: String) -> Bool {
        lock.withLock { slots[targetID]?.inFlight ?? false }
    }

    public func isInFlight(targetID: String, operation: String) -> Bool {
        isInFlight(targetID: Self.slotKey(targetID: targetID, operation: operation))
    }

    public func activeInFlightCount() -> Int {
        lock.withLock { slots.values.filter(\.inFlight).count }
    }

    public func lateDiscardCount() -> Int {
        lock.withLock { lateDiscards }
    }

    public func trackedTargetCount() -> Int {
        lock.withLock { slots.count }
    }

    /// Attempts to claim the single slot for `(targetID, operationName)` and dispatch `operation`.
    /// Returns `false` immediately if that `(targetID, operationName)` slot already has a request in flight.
    @discardableResult
    public func submit(
        targetID: String,
        operationName: String,
        deadlineMs: Int,
        operation: @escaping @Sendable (DispatchTime) throws -> CapabilityExecutionResult,
        completion: @escaping @Sendable (WorkOutcome) -> Void
    ) -> Bool {
        submit(
            targetID: Self.slotKey(targetID: targetID, operation: operationName),
            deadlineMs: deadlineMs,
            operation: operation,
            completion: completion
        )
    }

    /// Attempts to claim the single slot for `targetID` (or precomposed `"\(targetID)::\(op)"` key) and dispatch `operation`.
    /// Returns `false` immediately if that slot already has a request in flight.
    @discardableResult
    public func submit(
        targetID: String,
        deadlineMs: Int,
        operation: @escaping @Sendable (DispatchTime) throws -> CapabilityExecutionResult,
        completion: @escaping @Sendable (WorkOutcome) -> Void
    ) -> Bool {
        let clampedMs = max(1, min(deadlineMs, JanusProtocolConstants.maxDeadlineMs))
        let deadline = DispatchTime.now() + .milliseconds(clampedMs)

        let acquired: (slot: TargetSlot, generation: UInt64)? = lock.withLock {
            let slot: TargetSlot
            if let existing = slots[targetID] {
                slot = existing
            } else {
                let created = TargetSlot(targetID: targetID)
                slots[targetID] = created
                slot = created
            }
            guard !slot.inFlight else { return nil }
            slot.inFlight = true
            slot.generation &+= 1
            return (slot, slot.generation)
        }

        guard let acquired else {
            return false
        }

        let acquiredSlot = acquired.slot
        let acquiredGeneration = acquired.generation

        let token = DispatchToken()
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: deadline, leeway: .milliseconds(1))
        timer.setEventHandler { [replyQueue] in
            if token.claim() {
                replyQueue.async {
                    completion(.deadlineExceeded)
                }
            }
        }
        token.attachTimer(timer)

        acquiredSlot.queue.async { [weak self] in
            let outcome: WorkOutcome
            do {
                let result = try operation(deadline)
                outcome = .success(result)
            } catch let capErr as CapabilityError {
                outcome = .failure(capErr)
            } catch let janusErr as JanusError {
                outcome = .failure(CapabilityError(error: janusErr, isHangFailure: false))
            } catch {
                outcome = .failure(CapabilityError(code: .internalError, detailCode: "worker_exception"))
            }

            // Release the slot only once the blocked call has actually returned.
            self?.lock.withLock {
                if let slot = self?.slots[targetID], slot.generation == acquiredGeneration {
                    slot.inFlight = false
                }
            }

            if token.claim() {
                completion(outcome)
            } else {
                // Deadline already fired: close any attached FD and discard silently.
                if case .success(let lateResult) = outcome, let fd = lateResult.attachedFD, fd >= 0 {
                    close(fd)
                }
                self?.lock.withLock {
                    self?.lateDiscards += 1
                }
                self?.onLateDiscard?(targetID)
            }
        }

        return true
    }
}
