import Foundation
import Security

/// Abstraction for TOTP seed storage enabling clean in-memory unit testing.
public protocol TOTPSeedStoring: Sendable {
    func loadSeed() throws -> Data?
    func saveSeed(_ seed: Data) throws
    func deleteSeed() throws
    func hasSeed() -> Bool
}

public enum KeychainTOTPError: Error, Sendable, Equatable {
    case invalidSeedLength(Int)
    case accessControlFailed(Int32)
    case osStatus(Int32)
    case invalidSeedData
}

/// Thread-safe in-memory double for `TOTPSeedStoring` used in headless tests.
public final class InMemoryTOTPSeedStore: TOTPSeedStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var seed: Data?

    public init(initialSeed: Data? = nil) {
        self.seed = initialSeed
    }

    public func loadSeed() throws -> Data? {
        lock.withLock { seed }
    }

    public func saveSeed(_ seed: Data) throws {
        guard seed.count >= 16 && seed.count <= 64 else {
            throw KeychainTOTPError.invalidSeedLength(seed.count)
        }
        lock.withLock {
            self.seed = seed
        }
    }

    public func deleteSeed() throws {
        lock.withLock {
            self.seed = nil
        }
    }

    public func hasSeed() -> Bool {
        lock.withLock { seed != nil }
    }
}

/// ACL-locked macOS Keychain store for the host TOTP secret (`com.lixiaolai.janus.totp`).
/// Defaults to the login Keychain with `SecAccessCreate` restricting access to the owning signed binary
/// and `kSecAttrSynchronizable: false` so Developer ID builds do not require provisioning-profile entitlements.
public final class KeychainTOTPStore: TOTPSeedStoring, @unchecked Sendable {
    public static let defaultService = "com.lixiaolai.janus.totp"
    public static let defaultAccount = "host-step-up-seed"

    public let service: String
    public let account: String
    public let useDataProtectionKeychain: Bool

    public init(
        service: String = KeychainTOTPStore.defaultService,
        account: String = KeychainTOTPStore.defaultAccount,
        useDataProtectionKeychain: Bool = false
    ) {
        self.service = service
        self.account = account
        self.useDataProtectionKeychain = useDataProtectionKeychain
    }

    public func hasSeed() -> Bool {
        var query = baseQuery()
        query[kSecReturnAttributes as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return status == errSecSuccess
    }

    public func loadSeed() throws -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainTOTPError.osStatus(status)
        }
        guard let data = result as? Data, data.count >= 16, data.count <= 64 else {
            throw KeychainTOTPError.invalidSeedData
        }
        return data
    }

    public func saveSeed(_ seed: Data) throws {
        guard seed.count >= 16 && seed.count <= 64 else {
            throw KeychainTOTPError.invalidSeedLength(seed.count)
        }

        // Build access control / ACL before touching Keychain so failures never disturb an existing seed.
        var attrs = baseQuery()
        attrs[kSecValueData as String] = seed
        attrs[kSecAttrLabel as String] = "Janus Host Step-Up TOTP"

        if useDataProtectionKeychain {
            var cfError: Unmanaged<CFError>?
            guard let accessControl = SecAccessControlCreateWithFlags(
                nil,
                kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                [],
                &cfError
            ) else {
                let code = (cfError?.takeRetainedValue()).map { Int32(CFErrorGetCode($0)) } ?? errSecParam
                throw KeychainTOTPError.accessControlFailed(code)
            }
            attrs[kSecAttrAccessControl as String] = accessControl
        } else {
            attrs[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            // Restrict login-keychain ACL strictly to the creating signed binary (`nil` trusted list = self only).
            var secAccess: SecAccess?
            let accessStatus = SecAccessCreate("Janus Host Step-Up TOTP" as CFString, nil, &secAccess)
            guard accessStatus == errSecSuccess, let secAccess else {
                throw KeychainTOTPError.accessControlFailed(accessStatus)
            }
            attrs[kSecAttrAccess as String] = secAccess
        }

        let updateAttrs: [String: Any] = [
            kSecValueData as String: seed,
            kSecAttrLabel as String: "Janus Host Step-Up TOTP",
        ]
        let updateStatus = SecItemUpdate(baseQuery() as CFDictionary, updateAttrs as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        guard updateStatus == errSecItemNotFound else {
            throw KeychainTOTPError.osStatus(updateStatus)
        }

        let addStatus = SecItemAdd(attrs as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainTOTPError.osStatus(addStatus)
        }
    }

    public func deleteSeed() throws {
        let query = baseQuery()
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainTOTPError.osStatus(status)
        }
    }

    private func baseQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: false,
        ]
        if useDataProtectionKeychain {
            query[kSecUseDataProtectionKeychain as String] = true
        }
        return query
    }
}
