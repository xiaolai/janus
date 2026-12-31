import Foundation
import JanusProtocol

public enum ElevationLeaseError: Error, Sendable, Equatable {
    case invalidScope(String)
    case invalidDuration(Int)
}

/// Thread-safe in-memory store for short-lived scoped elevation leases (`60..900s`).
/// Never persists secrets or raw TOTP codes.
public final class ElevationLeaseStore: @unchecked Sendable {
    public static let minDurationSeconds = 60
    public static let maxDurationSeconds = 900
    public static let defaultDurationSeconds = 300

    public static let allowedScopes: Set<String> = [
        JanusOperation.tccReset,
    ]

    private struct StoredLease {
        let leaseId: String
        let scope: String
        let issuedAt: Date
        let expiresAt: Date
        let expiresAtUptimeNs: UInt64
    }

    private let minDuration: Int
    private let maxDuration: Int
    private let clock: @Sendable () -> Date
    private let monotonicClock: @Sendable () -> UInt64
    private let lock = NSLock()
    private var leases: [String: StoredLease] = [:]

    public init(
        minDurationSeconds: Int = ElevationLeaseStore.minDurationSeconds,
        maxDurationSeconds: Int = ElevationLeaseStore.maxDurationSeconds,
        clock: @escaping @Sendable () -> Date = { Date() },
        monotonicClock: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    ) {
        self.minDuration = max(1, minDurationSeconds)
        self.maxDuration = max(self.minDuration, maxDurationSeconds)
        self.clock = clock
        self.monotonicClock = monotonicClock
    }

    public func grant(
        scope: String,
        durationSeconds: Int = ElevationLeaseStore.defaultDurationSeconds
    ) throws -> ElevationLeaseSummary {
        guard Self.allowedScopes.contains(scope) else {
            throw ElevationLeaseError.invalidScope(scope)
        }
        guard durationSeconds >= minDuration && durationSeconds <= maxDuration else {
            throw ElevationLeaseError.invalidDuration(durationSeconds)
        }

        return lock.withLock {
            let now = clock()
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            let leaseId = "lease-\(UUID().uuidString.lowercased())"
            let expiresAt = now.addingTimeInterval(TimeInterval(durationSeconds))
            let (durationNs, mulOverflow) = UInt64(durationSeconds).multipliedReportingOverflow(by: 1_000_000_000)
            let expiresAtUptimeNs: UInt64
            if mulOverflow {
                expiresAtUptimeNs = UInt64.max
            } else {
                let (sum, addOverflow) = nowUptimeNs.addingReportingOverflow(durationNs)
                expiresAtUptimeNs = addOverflow ? UInt64.max : sum
            }
            let stored = StoredLease(
                leaseId: leaseId,
                scope: scope,
                issuedAt: now,
                expiresAt: expiresAt,
                expiresAtUptimeNs: expiresAtUptimeNs
            )
            leases[leaseId] = stored
            return Self.summarize(stored, atUptimeNs: nowUptimeNs)
        }
    }

    public func hasActiveLease(for scope: String) -> Bool {
        lock.withLock {
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            return leases.values.contains { $0.scope == scope && $0.expiresAtUptimeNs > nowUptimeNs }
        }
    }

    /// Returns the longest-remaining active lease matching `scope`, or the specific `leaseId` when supplied.
    public func activeLease(id leaseId: String? = nil, for scope: String) -> ElevationLeaseSummary? {
        lock.withLock {
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            if let leaseId {
                guard let stored = leases[leaseId], stored.scope == scope, stored.expiresAtUptimeNs > nowUptimeNs else {
                    return nil
                }
                return Self.summarize(stored, atUptimeNs: nowUptimeNs)
            }
            let matching = leases.values
                .filter { $0.scope == scope && $0.expiresAtUptimeNs > nowUptimeNs }
                .sorted { $0.expiresAtUptimeNs > $1.expiresAtUptimeNs }
            return matching.first.map { Self.summarize($0, atUptimeNs: nowUptimeNs) }
        }
    }

    public func activeLeases() -> [ElevationLeaseSummary] {
        lock.withLock {
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            return leases.values
                .sorted {
                    if $0.expiresAtUptimeNs != $1.expiresAtUptimeNs {
                        return $0.expiresAtUptimeNs < $1.expiresAtUptimeNs
                    }
                    return $0.leaseId < $1.leaseId
                }
                .map { Self.summarize($0, atUptimeNs: nowUptimeNs) }
        }
    }

    public func activeCount() -> Int {
        lock.withLock {
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            return leases.count
        }
    }

    @discardableResult
    public func revoke(leaseId: String) -> Bool {
        lock.withLock {
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            return leases.removeValue(forKey: leaseId) != nil
        }
    }

    @discardableResult
    public func revokeAll() -> Int {
        lock.withLock {
            let nowUptimeNs = monotonicClock()
            pruneExpiredLocked(atUptimeNs: nowUptimeNs)
            let count = leases.count
            leases.removeAll()
            return count
        }
    }

    public func statusSnapshot(
        totpEnrolled: Bool,
        lockedOut: Bool,
        lockoutRemainingSeconds: Int
    ) -> ElevationStatusResult {
        let active = activeLeases()
        return ElevationStatusResult(
            totpEnrolled: totpEnrolled,
            lockedOut: lockedOut,
            lockoutRemainingSeconds: max(0, lockoutRemainingSeconds),
            activeLeases: active
        )
    }

    private func pruneExpiredLocked(atUptimeNs nowUptimeNs: UInt64) {
        leases = leases.filter { $0.value.expiresAtUptimeNs > nowUptimeNs }
    }

    private static func summarize(_ stored: StoredLease, atUptimeNs nowUptimeNs: UInt64) -> ElevationLeaseSummary {
        let remaining: Int
        if stored.expiresAtUptimeNs > nowUptimeNs {
            let remainingNs = stored.expiresAtUptimeNs - nowUptimeNs
            let wholeSeconds = remainingNs / 1_000_000_000
            let remainderNs = remainingNs % 1_000_000_000
            let ceilSeconds = (remainderNs > 0 && wholeSeconds < UInt64.max) ? wholeSeconds + 1 : wholeSeconds
            remaining = Int(min(ceilSeconds, UInt64(Int.max)))
        } else {
            remaining = 0
        }
        return ElevationLeaseSummary(
            leaseId: stored.leaseId,
            scope: stored.scope,
            issuedAt: isoString(stored.issuedAt),
            expiresAt: isoString(stored.expiresAt),
            remainingSeconds: remaining
        )
    }

    private static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }
}
