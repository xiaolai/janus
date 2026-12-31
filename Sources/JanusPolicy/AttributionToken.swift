import CryptoKit
import Foundation
import JanusProtocol

/// Out-of-band scoped attribution bearer token entry stored in the `0600` allowlist JSON.
/// Stores ONLY the lower-hex SHA-256 digest of the token — never the raw token value.
public struct AttributionTokenEntry: Codable, Sendable, Equatable {
    public let tokenId: String
    public let sha256: String
    public let label: String
    public let allowedOperations: [String]?

    public init(
        tokenId: String,
        sha256: String,
        label: String,
        allowedOperations: [String]? = nil
    ) {
        self.tokenId = tokenId
        self.sha256 = sha256
        self.label = label
        self.allowedOperations = allowedOperations
    }
}

/// Constant-time SHA-256 verifier for out-of-band attribution tokens.
///
/// SECURITY BOUNDARY: Attribution tokens provide **audit correlation only**, NOT adversarial
/// same-UID security. Any process executing under the same UID can inspect environment variables,
/// peer memory, or local `0600` configuration files.
public enum AttributionTokenStore {
    public static let maxRawTokenBytes = 512

    public static func sha256Hex(of rawToken: String) -> String {
        SHA256.hash(data: Data(rawToken.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for idx in 0..<a.count {
            diff |= a[idx] ^ b[idx]
        }
        return diff == 0
    }

    /// Verifies `rawToken` against `entries` in constant time without early exit on hash match.
    /// Never stores or logs `rawToken`. Returns `nil` when denied or operation is out of scope.
    public static func verify(
        rawToken: String,
        operation: String,
        entries: [AttributionTokenEntry]?
    ) -> AttributionTokenEntry? {
        guard !rawToken.isEmpty,
              rawToken.utf8.count <= maxRawTokenBytes,
              let entries,
              !entries.isEmpty else {
            return nil
        }

        let candidateDigest = sha256Hex(of: rawToken)
        var matchedEntry: AttributionTokenEntry?
        for entry in entries {
            if constantTimeEqual(candidateDigest, entry.sha256) {
                matchedEntry = entry
            }
        }
        guard let matched = matchedEntry else {
            return nil
        }
        guard AllowlistLoader.isSafeToken(matched.tokenId, maxLength: 64) else {
            return nil
        }
        if let allowedOps = matched.allowedOperations, !allowedOps.contains(operation) {
            return nil
        }
        return matched
    }
}
