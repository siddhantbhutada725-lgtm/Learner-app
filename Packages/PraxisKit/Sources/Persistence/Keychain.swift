import Foundation
import Security
import LearningCore

/// The only place secrets live (`docs/14-security.md §2`).
///
/// Never `UserDefaults`, never a file, never the database, never a log, never a backup.
/// Values come back wrapped in `Redacted` so the common accident — interpolating one into a
/// log line while chasing a provider bug — is impossible rather than merely discouraged.
public enum Keychain {

    public enum Service: String {
        case provider = "com.sidhant.praxis.provider"
        case backup   = "com.sidhant.praxis.backup"
    }

    public enum Failure: Error, Equatable {
        case unexpectedStatus(OSStatus)
        case malformedData
    }

    // MARK: - Data

    public static func set(_ data: Data, service: Service, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service.rawValue,
            kSecAttrAccount as String: account,
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data,
            // ThisDeviceOnly: the secret is excluded from every backup and never syncs to
            // another device. Losing it costs re-pasting a key, which is the cheaper failure.
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]

        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var insert = query
            insert.merge(attributes) { _, new in new }
            let addStatus = SecItemAdd(insert as CFDictionary, nil)
            guard addStatus == errSecSuccess else { throw Failure.unexpectedStatus(addStatus) }
        default:
            throw Failure.unexpectedStatus(status)
        }
    }

    public static func data(service: Service, account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service.rawValue,
            kSecAttrAccount as String: account,
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne,
        ]

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            guard let data = result as? Data else { throw Failure.malformedData }
            return data
        case errSecItemNotFound:
            return nil
        default:
            throw Failure.unexpectedStatus(status)
        }
    }

    public static func delete(service: Service, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service.rawValue,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw Failure.unexpectedStatus(status)
        }
    }

    // MARK: - Strings

    public static func setString(_ value: String, service: Service, account: String) throws {
        try set(Data(value.utf8), service: service, account: account)
    }

    /// Wrapped so it cannot be logged by accident.
    public static func string(service: Service, account: String) throws -> Redacted<String>? {
        guard let data = try data(service: service, account: account) else { return nil }
        guard let string = String(data: data, encoding: .utf8) else { throw Failure.malformedData }
        return Redacted(string)
    }
}
