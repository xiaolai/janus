import AppKit
import CryptoKit
import Darwin
import Foundation
import JanusHostCore
import JanusPolicy
import JanusProtocol

public struct VerifiedTargetProcess: Sendable, Equatable {
    public let pid: pid_t
    public let bundleIdentifier: String
    public let executablePath: String
    public let binarySHA256: String
    public let launchGeneration: String
    public let launchGenerationID: UInt64

    public init(
        pid: pid_t,
        bundleIdentifier: String,
        executablePath: String,
        binarySHA256: String,
        launchGeneration: String,
        launchGenerationID: UInt64
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.executablePath = executablePath
        self.binarySHA256 = binarySHA256
        self.launchGeneration = launchGeneration
        self.launchGenerationID = launchGenerationID
    }
}

private final class BinarySHA256Cache: @unchecked Sendable {
    struct CacheKey: Hashable, Sendable {
        let path: String
        let dev: dev_t
        let ino: ino_t
        let mtimeSec: Int
        let mtimeNsec: Int
        let ctimeSec: Int
        let ctimeNsec: Int
        let size: Int64
    }

    static let shared = BinarySHA256Cache(maxEntries: 128)

    private let lock = NSLock()
    private let maxEntries: Int
    private var entries: [CacheKey: String] = [:]
    private var order: [CacheKey] = []

    init(maxEntries: Int) {
        self.maxEntries = max(1, maxEntries)
    }

    func get(_ key: CacheKey) -> String? {
        lock.withLock {
            guard let digest = entries[key] else { return nil }
            order.removeAll { $0 == key }
            order.append(key)
            return digest
        }
    }

    func set(_ key: CacheKey, digest: String) {
        lock.withLock {
            if entries[key] != nil {
                order.removeAll { $0 == key }
            } else {
                while order.count >= maxEntries {
                    let evicted = order.removeFirst()
                    entries.removeValue(forKey: evicted)
                }
            }
            entries[key] = digest
            order.append(key)
        }
    }
}

/// Computes streaming SHA-256 hex digest of a regular executable file using `O_NOFOLLOW | O_NONBLOCK`,
/// cached by `(path, st_dev, st_ino, st_mtime, st_ctime, st_size)`.
public func binarySHA256(forPath filePath: String) -> String? {
    guard !filePath.isEmpty, !filePath.utf8.contains(0) else {
        return nil
    }
    let fd = open(filePath, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
    guard fd >= 0 else {
        return nil
    }
    defer { close(fd) }

    var st = stat()
    guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
        return nil
    }
    let key = BinarySHA256Cache.CacheKey(
        path: filePath,
        dev: st.st_dev,
        ino: st.st_ino,
        mtimeSec: st.st_mtimespec.tv_sec,
        mtimeNsec: st.st_mtimespec.tv_nsec,
        ctimeSec: st.st_ctimespec.tv_sec,
        ctimeNsec: st.st_ctimespec.tv_nsec,
        size: st.st_size
    )
    if let cached = BinarySHA256Cache.shared.get(key) {
        return cached
    }

    var hasher = SHA256()
    var buffer = [UInt8](repeating: 0, count: 65_536)
    while true {
        let n = read(fd, &buffer, buffer.count)
        if n == 0 { break }
        if n < 0 {
            if errno == EINTR { continue }
            return nil
        }
        hasher.update(data: buffer.prefix(n))
    }
    let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    BinarySHA256Cache.shared.set(key, digest: digest)
    return digest
}

/// Resolves executable path of a running PID using `proc_pidpath`.
public func resolveProcPIDPath(_ pid: pid_t) -> String? {
    guard pid > 0 else { return nil }
    var buffer = [CChar](repeating: 0, count: 4096)
    let len = proc_pidpath(pid, &buffer, UInt32(buffer.count))
    guard len > 0 else { return nil }
    let bytes = buffer.prefix(Int(len)).map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

/// Builds a stable string token encoding PID and microsecond launch timestamp.
public func launchGenerationToken(for app: NSRunningApplication) -> String {
    let micros: Int64 = app.launchDate.map { Int64(($0.timeIntervalSince1970 * 1_000_000).rounded()) } ?? 0
    return "\(app.processIdentifier)-\(micros)"
}

/// Deterministic FNV-1a 64-bit ID for feeding `IdentityFence.check(genCurrent:genExpected:)`.
public func launchGenerationNumericID(for token: String) -> UInt64 {
    var hash: UInt64 = 14_695_981_039_346_656_037
    for byte in token.utf8 {
        hash ^= UInt64(byte)
        hash = hash &* 1_099_511_628_211
    }
    return hash
}

/// Thread-safe tracker recording the observed launch generation per target ID.
public final class LaunchGenerationTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var expectedTokens: [String: String] = [:]

    public init() {}

    public func pin(targetID: String, generationToken: String) {
        lock.withLock {
            expectedTokens[targetID] = generationToken
        }
    }

    public func expectedToken(for targetID: String) -> String? {
        lock.withLock {
            expectedTokens[targetID]
        }
    }

    public func clear(targetID: String) {
        _ = lock.withLock {
            expectedTokens.removeValue(forKey: targetID)
        }
    }
}

/// Unambiguous target process resolver wired strictly through the proved `IdentityFence.check`.
/// Refuses 0 PIDs (`TARGET_UNAVAILABLE`), >1 PIDs (`POLICY_DENIED`), SHA mismatch, and generation mismatch.
public enum TargetProcessResolver {
    public static func activeRunningApps(bundleIdentifier: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .filter { !$0.isTerminated && $0.processIdentifier > 0 }
    }

    public static func resolve(
        target: AllowlistTarget,
        expectedGenerationToken: String? = nil,
        tracker: LaunchGenerationTracker? = nil
    ) throws -> VerifiedTargetProcess {
        let apps = activeRunningApps(bundleIdentifier: target.bundleIdentifier)

        if apps.isEmpty {
            let fenced = IdentityFence.check(pidCount: 0, shaMatch: 0, genCurrent: 0, genExpected: 0)
            throw CapabilityError(
                code: fenced.janusErrorCode ?? .targetUnavailable,
                detailCode: "target_not_running"
            )
        }
        if apps.count > 1 {
            let fenced = IdentityFence.check(pidCount: UInt64(apps.count), shaMatch: 0, genCurrent: 0, genExpected: 0)
            throw CapabilityError(
                code: fenced.janusErrorCode ?? .policyDenied,
                detailCode: "ambiguous_pid"
            )
        }

        let app = apps[0]
        let pid = app.processIdentifier
        let executablePath = resolveProcPIDPath(pid) ?? app.executableURL?.standardizedFileURL.path ?? ""
        let sha = executablePath.isEmpty ? "" : (binarySHA256(forPath: executablePath) ?? "")
        let shaMatch: UInt64
        if let expectedSHA = target.expectedSHA256 {
            shaMatch = sha.lowercased() == expectedSHA.lowercased() ? 1 : 0
        } else {
            shaMatch = executablePath.isEmpty ? 0 : 1
        }

        let currentToken = launchGenerationToken(for: app)
        let currentGenID = launchGenerationNumericID(for: currentToken)
        let expectedToken = expectedGenerationToken ?? tracker?.expectedToken(for: target.id) ?? currentToken
        let expectedGenID = launchGenerationNumericID(for: expectedToken)

        let fenced = IdentityFence.check(
            pidCount: 1,
            shaMatch: shaMatch,
            genCurrent: currentGenID,
            genExpected: expectedGenID
        )
        guard fenced.allowed else {
            let detail: String
            if shaMatch != 1 {
                detail = "binary_sha_mismatch"
            } else {
                detail = "launch_generation_mismatch"
            }
            throw CapabilityError(
                code: fenced.janusErrorCode ?? .targetUnavailable,
                detailCode: detail
            )
        }

        return VerifiedTargetProcess(
            pid: pid,
            bundleIdentifier: app.bundleIdentifier ?? target.bundleIdentifier,
            executablePath: executablePath,
            binarySHA256: sha,
            launchGeneration: currentToken,
            launchGenerationID: currentGenID
        )
    }
}
