import CryptoKit
import Foundation
import JanusPolicy

public enum TOTPVerificationOutcome: Sendable, Equatable {
    case valid(matchedStep: Int64)
    case invalidCode(remainingAttempts: Int)
    case replayed
    case lockedOut(retryAfterSeconds: Int)
}

public enum TOTPError: Error, Sendable, Equatable {
    case invalidBase32
    case emptySecret
    case invalidDigits(Int)
    case invalidPeriod(Double)
}

/// Pure Foundation + CryptoKit RFC 6238 (SHA-1) TOTP engine.
/// Never logs or embeds raw codes or Base32 seeds in errors.
public enum TOTPEngine {
    public static let defaultDigits = 6
    public static let defaultPeriodSeconds: TimeInterval = 30
    public static let defaultSkewSteps = 1
    public static let defaultSecretByteCount = 20 // 160-bit RFC 6238 SHA-1 secret
    public static let maxFailuresBeforeLockout = 5
    public static let lockoutDurationSeconds: TimeInterval = 300

    private static let base32Alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567".utf8)
    private static let base32Lookup: [UInt8: UInt8] = {
        var table: [UInt8: UInt8] = [:]
        for (idx, byte) in base32Alphabet.enumerated() {
            table[byte] = UInt8(idx)
            if byte >= 0x41 && byte <= 0x5A {
                table[byte + 32] = UInt8(idx) // accept lowercase on decode
            }
        }
        return table
    }()

    /// Generates a cryptographically secure random secret using the system CSPRNG.
    public static func generateSecret(byteCount: Int = defaultSecretByteCount) -> Data {
        let count = max(16, min(byteCount, 64))
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        for idx in 0..<count {
            bytes[idx] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
    }

    /// Encodes raw bytes to unpadded RFC 4648 uppercase Base32.
    public static func base32Encode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var output: [UInt8] = []
        output.reserveCapacity(((data.count * 8) + 4) / 5)

        var buffer: UInt32 = 0
        var bitsLeft = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bitsLeft += 8
            while bitsLeft >= 5 {
                bitsLeft -= 5
                let index = Int((buffer >> bitsLeft) & 0x1F)
                output.append(base32Alphabet[index])
            }
        }
        if bitsLeft > 0 {
            let index = Int((buffer << (5 - bitsLeft)) & 0x1F)
            output.append(base32Alphabet[index])
        }
        return String(bytes: output, encoding: .ascii) ?? ""
    }

    /// Decodes RFC 4648 Base32 (accepting optional whitespace, hyphens, lowercase, and `=` padding).
    public static func base32Decode(_ encoded: String) throws -> Data {
        var buffer: UInt32 = 0
        var bitsLeft = 0
        var output: [UInt8] = []
        var sawPadding = false
        var symbolCount = 0

        for byte in encoded.utf8 {
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D || byte == 0x2D {
                continue
            }
            if byte == 0x3D { // '='
                sawPadding = true
                continue
            }
            if sawPadding {
                throw TOTPError.invalidBase32
            }
            guard let value = base32Lookup[byte] else {
                throw TOTPError.invalidBase32
            }
            symbolCount += 1
            buffer = (buffer << 5) | UInt32(value)
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                output.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }

        guard symbolCount > 0 else {
            throw TOTPError.invalidBase32
        }
        // RFC 4648 tail lengths: 0, 2, 4, 5, 7 symbols mod 8 are valid; 1, 3, 6 are impossible.
        switch symbolCount % 8 {
        case 1, 3, 6:
            throw TOTPError.invalidBase32
        default:
            break
        }
        // Ensure any leftover padding bits are zero.
        if bitsLeft > 0 {
            let mask = UInt32((1 << bitsLeft) - 1)
            if (buffer & mask) != 0 {
                throw TOTPError.invalidBase32
            }
        }
        return Data(output)
    }

    /// Builds a standards-compliant `otpauth://totp/...` URI for authenticator apps.
    public static func otpauthURI(
        secretBase32: String,
        account: String = "host",
        issuer: String = "Janus",
        digits: Int = defaultDigits,
        period: Int = Int(defaultPeriodSeconds)
    ) -> String {
        let encodedIssuer = percentEncodeURIValue(issuer)
        let encodedAccount = percentEncodeURIValue(account)
        let encodedSecret = percentEncodeURIValue(secretBase32)
        return "otpauth://totp/\(encodedIssuer):\(encodedAccount)?secret=\(encodedSecret)&issuer=\(encodedIssuer)&algorithm=SHA1&digits=\(digits)&period=\(period)"
    }

    /// Computes the integer time step for `date` and `period`.
    public static func timeStep(for date: Date, period: TimeInterval = defaultPeriodSeconds) -> Int64 {
        guard period > 0 else { return 0 }
        let raw = floor(date.timeIntervalSince1970 / period)
        if !raw.isFinite || raw < 0 { return 0 }
        if raw > Double(Int64.max) { return Int64.max }
        return Int64(raw)
    }

    /// Generates an RFC 4226 / RFC 6238 HMAC-SHA1 OTP code for `counter`.
    public static func code(
        secret: Data,
        forCounter counter: UInt64,
        digits: Int = defaultDigits
    ) -> String {
        let safeDigits = max(6, min(digits, 8))
        var beCounter = counter.bigEndian
        let counterData = withUnsafeBytes(of: &beCounter) { Data($0) }
        let key = SymmetricKey(data: secret)
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: counterData, using: key)
        let bytes = Array(mac)
        let offset = Int(bytes[bytes.count - 1] & 0x0F)
        let binary = (UInt32(bytes[offset] & 0x7F) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])

        var modulus: UInt32 = 1
        for _ in 0..<safeDigits {
            modulus &*= 10
        }
        let otp = binary % modulus
        let raw = String(otp)
        if raw.count >= safeDigits {
            return raw
        }
        return String(repeating: "0", count: safeDigits - raw.count) + raw
    }

    /// Generates an RFC 6238 HMAC-SHA1 TOTP code for `date`.
    public static func code(
        secret: Data,
        forDate date: Date,
        digits: Int = defaultDigits,
        period: TimeInterval = defaultPeriodSeconds
    ) -> String {
        let step = timeStep(for: date, period: period)
        return code(secret: secret, forCounter: UInt64(max(0, step)), digits: digits)
    }

    public static func isValidCodeFormat(_ code: String, digits: Int = defaultDigits) -> Bool {
        guard code.utf8.count == digits else { return false }
        return code.utf8.allSatisfy { $0 >= 0x30 && $0 <= 0x39 }
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        AttributionTokenStore.constantTimeEqual(lhs, rhs)
    }

    private static func percentEncodeURIValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

/// Stateful thread-safe RFC 6238 TOTP verifier with constant-time ±skew window matching,
/// strict replay-counter monotonicity, and 5-failure 300-second lockout.
public final class TOTPVerifier: @unchecked Sendable {
    public let digits: Int
    public let period: TimeInterval
    public let skewSteps: Int
    public let maxFailures: Int
    public let lockoutDuration: TimeInterval

    private let clock: @Sendable () -> Date
    private let lock = NSLock()
    private var lastAcceptedStep: Int64?
    private var consecutiveFailures: Int = 0
    private var lockedOutUntil: Date?

    public init(
        digits: Int = TOTPEngine.defaultDigits,
        period: TimeInterval = TOTPEngine.defaultPeriodSeconds,
        skewSteps: Int = TOTPEngine.defaultSkewSteps,
        maxFailures: Int = TOTPEngine.maxFailuresBeforeLockout,
        lockoutDuration: TimeInterval = TOTPEngine.lockoutDurationSeconds,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.digits = max(6, min(digits, 8))
        self.period = period > 0 ? period : TOTPEngine.defaultPeriodSeconds
        self.skewSteps = max(0, min(skewSteps, 2))
        self.maxFailures = max(1, maxFailures)
        self.lockoutDuration = max(1, lockoutDuration)
        self.clock = clock
    }

    public func isLockedOut(at now: Date? = nil) -> Bool {
        lock.withLock {
            let current = now ?? clock()
            refreshLockoutLocked(at: current)
            return lockedOutUntil != nil
        }
    }

    public func lockoutRemainingSeconds(at now: Date? = nil) -> Int {
        lock.withLock {
            let current = now ?? clock()
            refreshLockoutLocked(at: current)
            guard let until = lockedOutUntil else { return 0 }
            let remaining = until.timeIntervalSince(current)
            return remaining > 0 ? Int(ceil(remaining)) : 0
        }
    }

    public func failureCount() -> Int {
        lock.withLock { consecutiveFailures }
    }

    public func lastStep() -> Int64? {
        lock.withLock { lastAcceptedStep }
    }

    /// Clears replay counter, failure counter, and lockout state (used on enrollment/unenrollment).
    public func reset() {
        reset(lastAcceptedStep: nil)
    }

    /// Clears failure counter and lockout state, optionally seeding the replay floor
    /// (for example, to the time step returned by `verifyEnrollmentCode`).
    public func reset(lastAcceptedStep: UInt64?) {
        lock.withLock {
            if let step = lastAcceptedStep {
                self.lastAcceptedStep = step <= UInt64(Int64.max) ? Int64(step) : Int64.max
            } else {
                self.lastAcceptedStep = nil
            }
            consecutiveFailures = 0
            lockedOutUntil = nil
        }
    }

    /// Statelessly verifies an enrollment confirmation code against `secret` using constant-time
    /// skew-window matching and returns the matched time step without mutating verifier state.
    public func verifyEnrollmentCode(code candidate: String, secret: Data, now: Date? = nil) -> UInt64? {
        guard !secret.isEmpty, TOTPEngine.isValidCodeFormat(candidate, digits: digits) else {
            return nil
        }
        let current = now ?? clock()
        guard let step = matchedTimeStep(code: candidate, secret: secret, at: current), step >= 0 else {
            return nil
        }
        return UInt64(step)
    }

    public func verify(code candidate: String, secret: Data, now: Date? = nil) -> TOTPVerificationOutcome {
        lock.withLock {
            let current = now ?? clock()
            refreshLockoutLocked(at: current)
            if let until = lockedOutUntil {
                let remaining = max(1, Int(ceil(until.timeIntervalSince(current))))
                return .lockedOut(retryAfterSeconds: remaining)
            }

            guard !secret.isEmpty else {
                return recordFailureLocked(at: current)
            }
            guard TOTPEngine.isValidCodeFormat(candidate, digits: digits) else {
                return recordFailureLocked(at: current)
            }

            guard let step = matchedTimeStep(code: candidate, secret: secret, at: current) else {
                return recordFailureLocked(at: current)
            }

            // Replay guard: strictly reject reused or older time steps.
            if let last = lastAcceptedStep, step <= last {
                return .replayed
            }

            lastAcceptedStep = step
            consecutiveFailures = 0
            lockedOutUntil = nil
            return .valid(matchedStep: step)
        }
    }

    private func matchedTimeStep(code candidate: String, secret: Data, at current: Date) -> Int64? {
        let centerStep = TOTPEngine.timeStep(for: current, period: period)
        let startStep = max(Int64(0), centerStep - Int64(skewSteps))
        let endStep = centerStep + Int64(skewSteps)

        // Constant-time evaluation over the full skew window (no early exit).
        var matchedStep: Int64?
        for step in startStep...endStep {
            let expected = TOTPEngine.code(secret: secret, forCounter: UInt64(step), digits: digits)
            if TOTPEngine.constantTimeEqual(candidate, expected) {
                matchedStep = step
            }
        }
        return matchedStep
    }

    private func refreshLockoutLocked(at current: Date) {
        if let until = lockedOutUntil, current >= until {
            lockedOutUntil = nil
            consecutiveFailures = 0
        }
    }

    private func recordFailureLocked(at current: Date) -> TOTPVerificationOutcome {
        consecutiveFailures += 1
        if consecutiveFailures >= maxFailures {
            lockedOutUntil = current.addingTimeInterval(lockoutDuration)
            return .lockedOut(retryAfterSeconds: Int(ceil(lockoutDuration)))
        }
        return .invalidCode(remainingAttempts: maxFailures - consecutiveFailures)
    }
}
