import CoreServices
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol
import OSAKit

/// Strictly bounded set of read-only Apple Events queries (`JAN-W03` forbids arbitrary script execution).
public enum AppleEventsQueryID: String, CaseIterable, Sendable {
    case frontmostWindowCount = "frontmost_window_count"
    case documentCount = "document_count"
    case runningState = "running_state"

    /// Builds a fixed, non-extensible read-only script template bounded by `timeoutSeconds` (`1...4`).
    public func buildTemplate(bundleIdentifier: String, timeoutSeconds: Int) throws -> String {
        guard AllowlistLoader.isSafeToken(bundleIdentifier, maxLength: 128),
              bundleIdentifier.contains(".") else {
            throw CapabilityError(
                code: .invalidRequest,
                service: "Automation",
                detailCode: "invalid_bundle_identifier"
            )
        }
        let boundedTimeout = max(1, min(timeoutSeconds, 4))
        let body: String
        switch self {
        case .frontmostWindowCount:
            body = "tell application id \"\(bundleIdentifier)\" to count of windows"
        case .documentCount:
            body = "tell application id \"\(bundleIdentifier)\" to count of documents"
        case .runningState:
            body = "application id \"\(bundleIdentifier)\" is running"
        }
        return """
        with timeout of \(boundedTimeout) seconds
            \(body)
        end timeout
        """
    }
}

public protocol AppleEventsPermissionChecker: Sendable {
    /// Promptless Automation permission check (`askUserIfNeeded: false`).
    func checkPermission(bundleIdentifier: String?) -> CapabilityPreflight
}

public protocol AppleEventsExecutor: Sendable {
    func execute(
        query: AppleEventsQueryID,
        bundleIdentifier: String,
        timeoutSeconds: Int,
        deadline: DispatchTime
    ) throws -> String
}

/// System promptless Automation TCC checker via `AEDeterminePermissionToAutomateTarget`.
public struct SystemAppleEventsPermissionChecker: AppleEventsPermissionChecker {
    public init() {}

    public func checkPermission(bundleIdentifier: String?) -> CapabilityPreflight {
        guard let bundleIdentifier else {
            // Automation permission on macOS is strictly per-target app; never report global `.granted`.
            return CapabilityPreflight(state: .unknown, service: "Automation", detailCode: "per_target_automation_only")
        }
        guard AllowlistLoader.isSafeToken(bundleIdentifier, maxLength: 128) else {
            return CapabilityPreflight(state: .unknown, service: "Automation", detailCode: "invalid_bundle_identifier")
        }

        var addressDesc = AEAddressDesc()
        let utf8 = Array(bundleIdentifier.utf8)
        let createStatus = utf8.withUnsafeBytes { rawBuf -> OSStatus in
            guard let base = rawBuf.baseAddress else { return OSStatus(paramErr) }
            return OSStatus(AECreateDesc(typeApplicationBundleID, base, rawBuf.count, &addressDesc))
        }
        guard createStatus == noErr else {
            return CapabilityPreflight(state: .unknown, service: "Automation", detailCode: "ae_desc_create_failed")
        }
        defer { AEDisposeDesc(&addressDesc) }

        // STRICTLY promptless: askUserIfNeeded = false.
        let status = AEDeterminePermissionToAutomateTarget(&addressDesc, typeWildCard, typeWildCard, false)
        switch status {
        case noErr:
            return CapabilityPreflight(state: .granted, service: "Automation")
        case OSStatus(errAEEventNotPermitted), OSStatus(errAEEventWouldRequireUserConsent):
            return CapabilityPreflight(state: .required, service: "Automation", detailCode: "automation_not_permitted")
        case OSStatus(procNotFound):
            return CapabilityPreflight(state: .unknown, service: "Automation", detailCode: "proc_not_found")
        default:
            return CapabilityPreflight(state: .unknown, service: "Automation", detailCode: "ae_status_\(status)")
        }
    }
}

/// Executes fixed read-only templates directly via `OSAKit.OSAScript` without spawning any shell CLI.
public struct OSAKitAppleEventsExecutor: AppleEventsExecutor {
    public init() {}

    public func execute(
        query: AppleEventsQueryID,
        bundleIdentifier: String,
        timeoutSeconds: Int,
        deadline: DispatchTime
    ) throws -> String {
        if DispatchTime.now() >= deadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "Automation",
                detailCode: "apple_events_timeout",
                isHangFailure: true
            )
        }
        let source = try query.buildTemplate(bundleIdentifier: bundleIdentifier, timeoutSeconds: timeoutSeconds)
        let script = OSAScript(source: source)
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        if DispatchTime.now() >= deadline {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "Automation",
                detailCode: "apple_events_timeout",
                isHangFailure: true
            )
        }
        if let errorDict {
            let errNum = (errorDict[OSAScriptErrorNumber] as? NSNumber)?.intValue ?? 0
            if errNum == Int(errAETimeout) {
                throw CapabilityError(
                    code: .deadlineExceeded,
                    service: "Automation",
                    detailCode: "apple_events_timeout",
                    isHangFailure: true
                )
            }
            if errNum == Int(errAEEventNotPermitted) || errNum == Int(errAEEventWouldRequireUserConsent) {
                throw CapabilityError(
                    code: .permissionRequired,
                    service: "Automation",
                    detailCode: "automation_not_permitted"
                )
            }
            if errNum == Int(procNotFound) {
                if query == .runningState {
                    return "false"
                }
                throw CapabilityError(
                    code: .targetUnavailable,
                    service: "Automation",
                    detailCode: "proc_not_found"
                )
            }
            throw CapabilityError(
                code: .targetUnavailable,
                service: "Automation",
                detailCode: "apple_events_error_\(errNum)"
            )
        }
        guard let descriptor else {
            throw CapabilityError(
                code: .targetUnavailable,
                service: "Automation",
                detailCode: "apple_events_empty_result"
            )
        }
        if let value = descriptor.stringValue {
            return value
        }
        return String(descriptor.int32Value)
    }
}

/// Thread-safe bounded LRU cache with TTL expiry for read-only Apple Events responses.
public final class AppleEventsLRUCache: @unchecked Sendable {
    public struct CacheKey: Hashable, Sendable {
        public let targetID: String
        public let queryID: AppleEventsQueryID

        public init(targetID: String, queryID: AppleEventsQueryID) {
            self.targetID = targetID
            self.queryID = queryID
        }
    }

    private struct Entry {
        let value: String
        let insertedAt: TimeInterval
    }

    public let maxEntries: Int
    public let ttlSeconds: TimeInterval
    private let clock: @Sendable () -> TimeInterval
    private let lock = NSLock()
    private var entries: [CacheKey: Entry] = [:]
    private var order: [CacheKey] = [] // index 0 = least recently used

    public init(
        maxEntries: Int = 64,
        ttlSeconds: TimeInterval = 5.0,
        clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.maxEntries = max(1, maxEntries)
        self.ttlSeconds = max(0, ttlSeconds)
        self.clock = clock
    }

    public var count: Int {
        lock.withLock { entries.count }
    }

    public func get(targetID: String, queryID: AppleEventsQueryID) -> String? {
        let key = CacheKey(targetID: targetID, queryID: queryID)
        return lock.withLock {
            guard let entry = entries[key] else {
                return nil
            }
            let now = clock()
            if now - entry.insertedAt >= ttlSeconds {
                entries.removeValue(forKey: key)
                order.removeAll { $0 == key }
                return nil
            }
            order.removeAll { $0 == key }
            order.append(key)
            return entry.value
        }
    }

    public func set(targetID: String, queryID: AppleEventsQueryID, value: String) {
        let key = CacheKey(targetID: targetID, queryID: queryID)
        lock.withLock {
            let now = clock()
            // Purge expired entries first so stale items never evict live ones unnecessarily.
            let expiredKeys = entries.compactMap { (k, v) in
                (now - v.insertedAt >= ttlSeconds) ? k : nil
            }
            for expired in expiredKeys {
                entries.removeValue(forKey: expired)
                order.removeAll { $0 == expired }
            }

            if entries[key] != nil {
                order.removeAll { $0 == key }
            } else {
                while order.count >= maxEntries {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
            }
            entries[key] = Entry(value: value, insertedAt: now)
            order.append(key)
        }
    }

    public func remove(targetID: String, queryID: AppleEventsQueryID) {
        let key = CacheKey(targetID: targetID, queryID: queryID)
        lock.withLock {
            entries.removeValue(forKey: key)
            order.removeAll { $0 == key }
        }
    }
}

/// Scoped read-only `apple_events.query` capability provider (`JAN-C02`).
public final class AppleEventsCapabilityProvider: CapabilityProvider {
    public let descriptor = CapabilityDescriptor(
        name: JanusOperation.appleEventsQuery,
        requiredService: "Automation",
        readOnly: true,
        maxDeadlineMs: 4_000
    )

    private let executor: any AppleEventsExecutor
    private let permissionChecker: any AppleEventsPermissionChecker
    private let cache: AppleEventsLRUCache

    public init(
        executor: any AppleEventsExecutor = OSAKitAppleEventsExecutor(),
        permissionChecker: any AppleEventsPermissionChecker = SystemAppleEventsPermissionChecker(),
        cache: AppleEventsLRUCache = AppleEventsLRUCache()
    ) {
        self.executor = executor
        self.permissionChecker = permissionChecker
        self.cache = cache
    }

    public func preflight() -> CapabilityPreflight {
        permissionChecker.checkPermission(bundleIdentifier: nil)
    }

    public func preflight(for target: AllowlistTarget) -> CapabilityPreflight {
        let pre = permissionChecker.checkPermission(bundleIdentifier: target.bundleIdentifier)
        // Closed target apps return procNotFound (-600); delegate to execute(), which re-checks
        // checkPermission before serving running_state=false or TARGET_UNAVAILABLE without calling OSAKit.
        if Self.isProcNotFound(pre) {
            return CapabilityPreflight(state: .granted, service: pre.service, detailCode: pre.detailCode)
        }
        return pre
    }

    public func execute(
        request: JanusRequest,
        target: AllowlistTarget,
        deadline: DispatchTime
    ) throws -> CapabilityExecutionResult {
        guard let rawQueryID = request.params?["queryId"],
              let queryID = AppleEventsQueryID(rawValue: rawQueryID) else {
            throw CapabilityError(
                code: .invalidRequest,
                service: "Automation",
                detailCode: "invalid_query_id"
            )
        }
        guard AllowlistLoader.isSafeToken(target.bundleIdentifier, maxLength: 128),
              target.bundleIdentifier.contains(".") else {
            throw CapabilityError(
                code: .invalidRequest,
                service: "Automation",
                detailCode: "invalid_bundle_identifier"
            )
        }

        // Always verify per-target Automation TCC promptlessly before serving even cached results.
        let pre = permissionChecker.checkPermission(bundleIdentifier: target.bundleIdentifier)
        switch pre.state {
        case .granted:
            break
        case .required, .expiring:
            throw CapabilityError(
                code: .permissionRequired,
                service: "Automation",
                detailCode: pre.detailCode ?? "automation_not_permitted"
            )
        case .pickerStalled:
            throw CapabilityError(
                code: .pickerStalled,
                service: "Automation",
                detailCode: pre.detailCode ?? "automation_picker_stalled"
            )
        case .unknown:
            if Self.isProcNotFound(pre) {
                if queryID == .runningState {
                    cache.remove(targetID: target.id, queryID: queryID)
                    return CapabilityExecutionResult(payload: .appleEventsQuery(AppleEventsQueryResult(
                        targetId: target.id,
                        queryId: queryID.rawValue,
                        value: "false",
                        cached: false
                    )))
                }
                throw CapabilityError(
                    code: .targetUnavailable,
                    service: "Automation",
                    detailCode: "proc_not_found"
                )
            }
            throw CapabilityError(
                code: .permissionUnknown,
                service: "Automation",
                detailCode: pre.detailCode ?? "automation_permission_unknown"
            )
        }

        if let cached = cache.get(targetID: target.id, queryID: queryID) {
            return CapabilityExecutionResult(payload: .appleEventsQuery(AppleEventsQueryResult(
                targetId: target.id,
                queryId: queryID.rawValue,
                value: cached,
                cached: true
            )))
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let deadlineNs = deadline.uptimeNanoseconds
        guard deadlineNs > nowNs else {
            throw CapabilityError(
                code: .deadlineExceeded,
                service: "Automation",
                detailCode: "apple_events_timeout",
                isHangFailure: true
            )
        }
        let remainingSec = Int(ceil(Double(deadlineNs - nowNs) / 1_000_000_000.0))
        let timeoutSeconds = max(1, min(remainingSec, 4))

        let value = try executor.execute(
            query: queryID,
            bundleIdentifier: target.bundleIdentifier,
            timeoutSeconds: timeoutSeconds,
            deadline: deadline
        )
        cache.set(targetID: target.id, queryID: queryID, value: value)

        return CapabilityExecutionResult(payload: .appleEventsQuery(AppleEventsQueryResult(
            targetId: target.id,
            queryId: queryID.rawValue,
            value: value,
            cached: false
        )))
    }

    private static func isProcNotFound(_ preflight: CapabilityPreflight) -> Bool {
        preflight.detailCode == "proc_not_found" || preflight.detailCode == "ae_status_\(procNotFound)"
    }
}
