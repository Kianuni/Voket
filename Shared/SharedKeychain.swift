import Foundation
import Security

/// Shared Keychain wrapper accessible to both the host App and the Keyboard Extension.
public final class SharedKeychain: @unchecked Sendable {
    public static let shared = SharedKeychain()

    public static var defaultService: String {
        if let hostID = BundleEntitlements.hostBundleIdentifier(from: Bundle.main.bundleIdentifier) {
            return "\(hostID).apikeys"
        }
        if let raw = Bundle.main.object(forInfoDictionaryKey: "VoketKeychainService") as? String,
           !raw.isEmpty,
           !raw.contains("$(") {
            return raw
        }
        return "dev.voket.Voket.apikeys"
    }

    public static var defaultAccessGroup: String? {
        if let provisioned = BundleEntitlements.current?.keychainAccessGroup,
           !provisioned.isEmpty {
            return provisioned
        }
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "VoketKeychainAccessGroup") as? String else {
            return nil
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("$(") else {
            return nil
        }
        return trimmed
    }

    private let service: String
    private let accessGroup: String?

    public init(
        service: String = SharedKeychain.defaultService,
        accessGroup: String? = SharedKeychain.defaultAccessGroup
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    @discardableResult
    public func save(_ value: String, for account: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delete(account: account)
        }
        guard let data = trimmed.data(using: .utf8) else { return false }

        if upsert(data: data, account: account, useAccessGroup: true) {
            return true
        }
        // Fallback for unsigned unit-test targets where Keychain Access Group entitlement is absent.
        return upsert(data: data, account: account, useAccessGroup: false)
    }

    public func load(account: String) -> String {
        if let value = query(account: account, useAccessGroup: true) {
            return value
        }
        return query(account: account, useAccessGroup: false) ?? ""
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        let statusShared = SecItemDelete(baseQuery(account: account, useAccessGroup: true) as CFDictionary)
        let statusLocal = SecItemDelete(baseQuery(account: account, useAccessGroup: false) as CFDictionary)
        return statusShared == errSecSuccess || statusShared == errSecItemNotFound
            || statusLocal == errSecSuccess || statusLocal == errSecItemNotFound
    }

    private func upsert(data: Data, account: String, useAccessGroup: Bool) -> Bool {
        var addQuery = baseQuery(account: account, useAccessGroup: useAccessGroup)
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecSuccess {
            return true
        }
        if addStatus == errSecDuplicateItem {
            let matchQuery = baseQuery(account: account, useAccessGroup: useAccessGroup)
            let updateAttrs: [String: Any] = [
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            return SecItemUpdate(matchQuery as CFDictionary, updateAttrs as CFDictionary) == errSecSuccess
        }
        return false
    }

    private func query(account: String, useAccessGroup: Bool) -> String? {
        var q = baseQuery(account: account, useAccessGroup: useAccessGroup)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    private func baseQuery(account: String, useAccessGroup: Bool) -> [String: Any] {
        var q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        if useAccessGroup, let accessGroup, !accessGroup.isEmpty {
            q[kSecAttrAccessGroup as String] = accessGroup
        }
        return q
    }
}
