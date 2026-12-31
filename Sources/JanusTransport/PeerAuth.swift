import Darwin
import Foundation
import JanusProtocol
import Security

public struct PeerIdentity: Sendable, Equatable {
    public let uid: uid_t
    public let pid: pid_t
    public let pidVersion: Int32
    public let bundleIdentifier: String?
    public let teamIdentifier: String?
    public let requirementMatched: Bool

    public init(
        uid: uid_t,
        pid: pid_t,
        pidVersion: Int32,
        bundleIdentifier: String?,
        teamIdentifier: String?,
        requirementMatched: Bool
    ) {
        self.uid = uid
        self.pid = pid
        self.pidVersion = pidVersion
        self.bundleIdentifier = bundleIdentifier
        self.teamIdentifier = teamIdentifier
        self.requirementMatched = requirementMatched
    }

    public var auditPrincipal: String {
        if let bundleIdentifier, !bundleIdentifier.isEmpty {
            return bundleIdentifier
        }
        return "unsigned"
    }
}

public protocol PeerAuthenticator: Sendable {
    func authenticate(socketFD: Int32) throws -> PeerIdentity
}

public enum PeerAuthMode: Sendable, Equatable {
    /// Explicit SecRequirement string (validated via `SecRequirementCreateWithString`).
    case designatedRequirement(String)
    /// Derives the running host's own Apple Team ID dynamically via `SecCodeCopySelf`.
    /// Fails closed if the host has no Team ID.
    case sameTeam(allowedBundleIDs: Set<String>?)
    /// Explicit Team ID + allowed Bundle ID set (no hardcoded Team IDs in Janus).
    case teamAndBundles(teamID: String, allowedBundleIDs: Set<String>)
    /// Explicit development/test mode ONLY — never default. Still enforces same-UID via `LOCAL_PEERTOKEN`.
    case allowAdhocDev(allowedUID: uid_t)
}

/// Builds `SecRequirement` values without hardcoding any Team ID in source.
public enum SelfTeamRequirementBuilder {
    public static func currentHostTeamIdentifier() -> String? {
        var selfCode: SecCode?
        guard SecCodeCopySelf([], &selfCode) == errSecSuccess, let selfCode else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(selfCode, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any],
              let teamID = info[kSecCodeInfoTeamIdentifier as String] as? String,
              isValidTeamID(teamID) else {
            return nil
        }
        return teamID
    }

    public static func buildRequirementString(teamID: String, bundleIDs: Set<String>?) throws -> String {
        guard isValidTeamID(teamID) else {
            throw JanusError(code: .peerRejected, detailCode: "invalid_team_id")
        }
        var clauses = [
            "anchor apple generic",
            "certificate 1[field.1.2.840.113635.100.6.2.6] /* exists */",
            "certificate leaf[field.1.2.840.113635.100.6.1.13] /* exists */",
            "certificate leaf[subject.OU] = \"\(teamID)\"",
        ]
        if let bundleIDs {
            guard !bundleIDs.isEmpty else {
                throw JanusError(code: .peerRejected, detailCode: "empty_bundle_allowlist")
            }
            let sorted = bundleIDs.sorted()
            for bid in sorted {
                guard isValidBundleID(bid) else {
                    throw JanusError(code: .peerRejected, detailCode: "invalid_bundle_id")
                }
            }
            let idExpr = sorted.map { "identifier \"\($0)\"" }.joined(separator: " or ")
            clauses.append("(\(idExpr))")
        }
        return clauses.joined(separator: " and ")
    }

    public static func buildRequirement(teamID: String, bundleIDs: Set<String>?) throws -> SecRequirement {
        let requirementString = try buildRequirementString(teamID: teamID, bundleIDs: bundleIDs)
        return try compileRequirement(requirementString)
    }

    public static func compileRequirement(_ requirementString: String) throws -> SecRequirement {
        var requirement: SecRequirement?
        let status = SecRequirementCreateWithString(requirementString as CFString, [], &requirement)
        guard status == errSecSuccess, let requirement else {
            throw JanusError(code: .peerRejected, detailCode: "invalid_requirement")
        }
        return requirement
    }

    public static func isValidTeamID(_ value: String) -> Bool {
        guard value.utf8.count == 10 else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A)
        }
    }

    public static func isValidBundleID(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf8.count <= 128, !value.contains("..") else { return false }
        return value.utf8.allSatisfy { b in
            (b >= 0x30 && b <= 0x39)
                || (b >= 0x41 && b <= 0x5A)
                || (b >= 0x61 && b <= 0x7A)
                || b == 0x2E || b == 0x2D
        }
    }
}

/// Production macOS peer authenticator using `LOCAL_PEERTOKEN` + `SecCodeCopyGuestWithAttributes`.
public final class DarwinPeerAuthenticator: PeerAuthenticator, Sendable {
    public let mode: PeerAuthMode
    public let expectedUID: uid_t

    public init(mode: PeerAuthMode = .sameTeam(allowedBundleIDs: nil), expectedUID: uid_t = getuid()) {
        self.mode = mode
        self.expectedUID = expectedUID
    }

    public func authenticate(socketFD: Int32) throws -> PeerIdentity {
        let token = try readPeerAuditToken(socketFD: socketFD)
        // XNU audit_token_t.val layout: (auid, euid, egid, ruid, rgid, pid, asid, pidversion)
        let euid = uid_t(token.val.1)
        let pid = pid_t(bitPattern: token.val.5)
        let pidVersion = Int32(bitPattern: token.val.7)

        guard euid == expectedUID else {
            throw JanusError(code: .peerRejected, detailCode: "peer_uid_mismatch")
        }
        guard pid > 0 else {
            throw JanusError(code: .peerRejected, detailCode: "peer_pid_invalid")
        }

        switch mode {
        case .allowAdhocDev(let allowedUID):
            guard euid == allowedUID else {
                throw JanusError(code: .peerRejected, detailCode: "adhoc_uid_mismatch")
            }
            let info = inspectGuestSigningInfo(auditToken: token)
            return PeerIdentity(
                uid: euid,
                pid: pid,
                pidVersion: pidVersion,
                bundleIdentifier: info.bundleID ?? "adhoc-dev",
                teamIdentifier: info.teamID,
                requirementMatched: true
            )

        case .designatedRequirement(let requirementString):
            let requirement = try SelfTeamRequirementBuilder.compileRequirement(requirementString)
            return try verifyGuest(token: token, euid: euid, pid: pid, pidVersion: pidVersion, requirement: requirement)

        case .sameTeam(let allowedBundleIDs):
            guard let hostTeamID = SelfTeamRequirementBuilder.currentHostTeamIdentifier() else {
                throw JanusError(code: .peerRejected, detailCode: "host_unsigned")
            }
            let requirement = try SelfTeamRequirementBuilder.buildRequirement(teamID: hostTeamID, bundleIDs: allowedBundleIDs)
            return try verifyGuest(token: token, euid: euid, pid: pid, pidVersion: pidVersion, requirement: requirement)

        case .teamAndBundles(let teamID, let allowedBundleIDs):
            let requirement = try SelfTeamRequirementBuilder.buildRequirement(teamID: teamID, bundleIDs: allowedBundleIDs)
            return try verifyGuest(token: token, euid: euid, pid: pid, pidVersion: pidVersion, requirement: requirement)
        }
    }

    private func readPeerAuditToken(socketFD: Int32) throws -> audit_token_t {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let rc = withUnsafeMutablePointer(to: &token) { ptr in
            getsockopt(socketFD, SOL_LOCAL, LOCAL_PEERTOKEN, ptr, &length)
        }
        guard rc == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else {
            throw JanusError(code: .peerRejected, detailCode: "peer_token_unavailable")
        }
        return token
    }

    private func copyGuestCode(auditToken: audit_token_t) -> SecCode? {
        var mutableToken = auditToken
        let tokenData = withUnsafeBytes(of: &mutableToken) { Data($0) }
        let attrs: CFDictionary = [kSecGuestAttributeAudit as String: tokenData] as CFDictionary
        var guestCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &guestCode) == errSecSuccess else {
            return nil
        }
        return guestCode
    }

    private func inspectGuestSigningInfo(auditToken: audit_token_t) -> (bundleID: String?, teamID: String?) {
        guard let guestCode = copyGuestCode(auditToken: auditToken) else {
            return (nil, nil)
        }
        return extractSigningInfo(from: guestCode)
    }

    private func extractSigningInfo(from guestCode: SecCode) -> (bundleID: String?, teamID: String?) {
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(guestCode, [], &staticCode) == errSecSuccess, let staticCode else {
            return (nil, nil)
        }
        var infoRef: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecCodeCopySigningInformation(staticCode, flags, &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any] else {
            return (nil, nil)
        }
        let bid = info[kSecCodeInfoIdentifier as String] as? String
        let tid = info[kSecCodeInfoTeamIdentifier as String] as? String
        return (bid, tid)
    }

    private func verifyGuest(
        token: audit_token_t,
        euid: uid_t,
        pid: pid_t,
        pidVersion: Int32,
        requirement: SecRequirement
    ) throws -> PeerIdentity {
        guard let guestCode = copyGuestCode(auditToken: token) else {
            throw JanusError(code: .peerRejected, detailCode: "peer_seccode_unavailable")
        }
        let validity = SecCodeCheckValidity(guestCode, [], requirement)
        guard validity == errSecSuccess else {
            throw JanusError(code: .peerRejected, detailCode: "peer_requirement_failed")
        }
        let info = extractSigningInfo(from: guestCode)
        return PeerIdentity(
            uid: euid,
            pid: pid,
            pidVersion: pidVersion,
            bundleIdentifier: info.bundleID,
            teamIdentifier: info.teamID,
            requirementMatched: true
        )
    }
}
