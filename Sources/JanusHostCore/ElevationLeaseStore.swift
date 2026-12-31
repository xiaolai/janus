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
    }

    private let minDuration: Int
    private let maxDuration: Int
    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var leases: [String: StoredLease] = [:]

    public init(
        minDurationSeconds: Int = ElevationLeaseStore.minDurationSeconds,
        maxDurationSeconds: Int = ElevationLeaseStore.maxDurationSeconds,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.minDuration = max(1, minDurationSeconds)
        self.maxDuration = max(self.minDuration, maxDurationSeconds)
        self.clock = clock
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
            pruneExpiredLocked(at: now)
            let leaseId = "lease-\(UUID().uuidString.lowercased())"
            let expiresAt = now.addingTimeInterval(TimeInterval(durationSeconds))
            let stored = StoredLease(
                leaseId: leaseId,
                scope: scope,
                issuedAt: now,
                expiresAt: expiresAt
            )
            leases[leaseId] = stored
            return Self.summarize(stored, at: now)
        }
    }

    public func hasActiveLease(for scope: String) -> Bool {
        lock.withLock {
            let now = clock()
            pruneExpiredLocked(at: now)
            return leases.values.contains { $0.scope == scope && $0.expiresAt > now }
        }
    }

    /// Returns the longest-remaining active lease matching `scope`, or the specific `leaseId` when supplied.
    public func activeLease(id leaseId: String? = nil, for scope: String) -> ElevationLeaseSummary? {
        lock.withLock {
            let now = clock()
            pruneExpiredLocked(at: now)
            if let leaseId {
                guard let stored = leases[leaseId], stored.scope == scope, stored.expiresAt > now else {
                    return nil
                }
                return Self.summarize(stored, at: now)
            }
            let matching = leases.values
                .filter { $0.scope == scope && $0.expiresAt > now }
                .sorted { $0.expiresAt > $1.expiresAt }
            return matching.first.map { Self.summarize($0, at: now) }
        }
    }

    public func activeLeases() -> [ElevationLeaseSummary] {
        lock.withLock {
            let now = clock()
            pruneExpiredLocked(at: now)
            return leases.values
                .sorted {
                    if $0.expiresAt != $1.expiresAt {
                        return $0.expiresAt < $1.expiresAt
                    }
                    return $0.leaseId < $1.leaseId
                }
                .map { Self.summarize($0, at: now) }
        }
    }

    public func activeCount() -> Int {
        lock.withLock {
            let now = clock()
            pruneExpiredLocked(at: now)
            return leases.count
        }
    }

    @discardableResult
    public func revoke(leaseId: String) -> Bool {
        lock.withLock {
            let now = clock()
            pruneExpiredLocked(at: now)
            return leases.removeValue(forKey: leaseId) != nil
        }
    }

    @discardableResult
    public func revokeAll() -> Int {
        lock.withLock {
            let now = clock()
            pruneExpiredLocked(at: now)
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

    private func pruneExpiredLocked(at now: Date) {
        leases = leases.filter { $0.value.expiresAt > now }
    }

    private static func summarize(_ stored: StoredLease, at now: Date) -> ElevationLeaseSummary {
        let remaining = max(0, Int(ceil(stored.expiresAt.timeIntervalSince(now))))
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
