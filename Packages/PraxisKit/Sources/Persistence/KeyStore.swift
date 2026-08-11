import Foundation
import CryptoKit
import LearningCore
import OSLog

/// Where the backup encryption key lives.
///
/// Keychain first, always (`NFR-SEC-01`). But a sandboxed app that is **ad-hoc signed** —
/// no Apple Development certificate on the machine — has no `application-identifier`
/// entitlement, so every keychain access group is unavailable and `SecItemAdd` returns
/// `errSecMissingEntitlement (-34018)`.
///
/// The wrong response is to fail the backup silently, which is what happened the first time
/// this ran. The response here is to fall back to a 0600 key file inside the sandbox
/// container, and to **say so loudly** in Diagnostics rather than quietly downgrade.
public actor KeyStore {
    public enum Storage: String, Sendable {
        case keychain
        /// Degraded. Works, and is weaker: the key sits in the same container as the data.
        case containerFile

        public var isSecure: Bool { self == .keychain }
    }

    public struct Status: Sendable, Equatable {
        public let storage: Storage
        public let reason: String?
    }

    private let paths: StoragePaths
    private let account: String
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "keystore")

    private var cached: SymmetricKey?
    public private(set) var status: Status?

    public init(paths: StoragePaths, account: String) {
        self.paths = paths
        self.account = account
    }

    public func key() throws -> SymmetricKey {
        if let cached { return cached }

        let key: SymmetricKey
        do {
            key = try keychainKey()
            status = Status(storage: .keychain, reason: nil)
        } catch let error as Keychain.Failure {
            // -34018 is the ad-hoc-signing case specifically. Anything else is a real
            // keychain problem and should not be papered over.
            guard case .unexpectedStatus(let code) = error, code == -34018 else { throw error }

            logger.warning("""
                keychain unavailable (errSecMissingEntitlement) — falling back to a container \
                key file. Install an Apple Development certificate to restore keychain storage.
                """)
            key = try fileKey()
            status = Status(
                storage: .containerFile,
                reason: "This build is ad-hoc signed, so macOS denies it keychain access. "
                      + "Add an Apple ID in Xcode › Settings › Accounts and rebuild to fix it."
            )
        }

        cached = key
        return key
    }

    // MARK: - Backends

    private func keychainKey() throws -> SymmetricKey {
        if let existing = try Keychain.data(service: .backup, account: account) {
            return SymmetricKey(data: existing)
        }
        let key = SymmetricKey(size: .bits256)
        try Keychain.set(key.rawBytes, service: .backup, account: account)
        logger.info("generated a new backup key in the keychain")
        return key
    }

    private func fileKey() throws -> SymmetricKey {
        let url = paths.root.appending(path: ".backup-key")

        if let data = try? Data(contentsOf: url), data.count == 32 {
            return SymmetricKey(data: data)
        }

        let key = SymmetricKey(size: .bits256)
        try key.rawBytes.write(to: url, options: [.atomic, .completeFileProtection])
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )
        logger.info("generated a new backup key in the container")
        return key
    }
}

extension SymmetricKey {
    var rawBytes: Data { withUnsafeBytes { Data($0) } }
}
