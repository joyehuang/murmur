import Foundation
import Security
import os

/// Stores production credentials in the Data Protection Keychain.
///
/// Local builds (`make local`, self-signed, no Team ID) store credentials in a user-private file instead,
/// `~/Library/Application Support/Murmur/.secrets.json` (mode 0600). Without a Team ID the login Keychain
/// pins each item's partition list to the binary's CDHash, so every rebuild triggered a Keychain password
/// prompt. The file store never touches the Keychain on save/read/exists/delete. The only Keychain access
/// left is a one-time migration per key: a silent read first, then at most one interactive read, after
/// which the key lives in the file and the Keychain is never queried for it again.
final class KeychainService {
    static let shared = KeychainService()

    enum Accessibility {
        case afterFirstUnlockThisDeviceOnly

        fileprivate var value: CFString {
            switch self {
            case .afterFirstUnlockThisDeviceOnly:
                return kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            }
        }
    }

    enum ReadResult<Value> {
        case value(Value)
        case notFound
        case unavailable(OSStatus)
    }

    private let logger = Logger(subsystem: "app.murmur", category: "KeychainService")
    #if LOCAL_BUILD
        private let service = AppIdentity.keychainService + ".Local"
        private let defaults = UserDefaults.standard
        private let legacyLocalPrefix = "LocalKeychain_"
        private let fileStore = LocalSecretsFileStore()
    #else
        private let service = AppIdentity.keychainService
    #endif

    private init() {
        #if LOCAL_BUILD
            // Copy anything older local builds left in the login Keychain, off the main thread,
            // so a one-time macOS approval prompt can never freeze the UI.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) { [weak self] in
                self?.migrateRemainingLegacyKeychainItems()
            }
        #endif
    }

    // MARK: - Public API

    /// Saves a string value to secure storage.
    @discardableResult
    func save(
        _ value: String,
        forKey key: String,
        syncable: Bool = true,
        accessibility: Accessibility? = nil
    ) -> Bool {
        guard let data = value.data(using: .utf8) else {
            logger.error("Failed to convert value to data for key: \(key, privacy: .public)")
            return false
        }
        return save(data: data, forKey: key, syncable: syncable, accessibility: accessibility)
    }

    /// Saves data to secure storage.
    @discardableResult
    func save(
        data: Data,
        forKey key: String,
        syncable: Bool = true,
        accessibility: Accessibility? = nil
    ) -> Bool {
        #if LOCAL_BUILD
            let saved = fileStore.set(data, forKey: key)
            if saved {
                logger.info("Saved local secret for key: \(key, privacy: .public)")
                removeLegacyLocalFallback(forKey: key)
            } else {
                logger.error("Failed to save local secret for key: \(key, privacy: .public)")
            }
            return saved
        #else
            return saveToKeychain(data: data, forKey: key, syncable: syncable, accessibility: accessibility)
        #endif
    }

    /// Retrieves a string value.
    func getString(forKey key: String, syncable: Bool = true) -> String? {
        guard let data = getData(forKey: key, syncable: syncable) else {
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    /// Retrieves a string while distinguishing missing data from unavailable storage.
    func readString(forKey key: String, syncable: Bool = true) -> ReadResult<String> {
        switch readData(forKey: key, syncable: syncable) {
        case .value(let data):
            guard let value = String(data: data, encoding: .utf8) else {
                logger.error("Failed to decode stored string for key: \(key, privacy: .public)")
                return .unavailable(errSecDecode)
            }
            return .value(value)
        case .notFound:
            return .notFound
        case .unavailable(let status):
            return .unavailable(status)
        }
    }

    /// Retrieves data.
    func getData(forKey key: String, syncable: Bool = true) -> Data? {
        guard case .value(let data) = readData(forKey: key, syncable: syncable) else {
            return nil
        }
        return data
    }

    /// Retrieves data while preserving the storage status.
    func readData(forKey key: String, syncable: Bool = true) -> ReadResult<Data> {
        #if LOCAL_BUILD
            switch fileStore.lookup(key) {
            case .value(let data):
                return .value(data)
            case .unreadable:
                return .unavailable(errSecIO)
            case .missing(let keychainMigrationDone):
                if let legacyData = defaults.data(forKey: legacyLocalPrefix + key) {
                    if fileStore.set(legacyData, forKey: key) {
                        removeLegacyLocalFallback(forKey: key)
                    }
                    return .value(legacyData)
                }
                guard !keychainMigrationDone else { return .notFound }
                return migrateFromKeychainOnce(forKey: key)
            }
        #else
            return readFromKeychain(forKey: key, syncable: syncable)
        #endif
    }

    /// Deletes an item.
    @discardableResult
    func delete(forKey key: String, syncable: Bool = true) -> Bool {
        #if LOCAL_BUILD
            // Also marks the key as migrated, so a stale Keychain copy is never resurrected.
            let deleted = fileStore.remove(key)
            if deleted {
                removeLegacyLocalFallback(forKey: key)
            } else {
                logger.error("Failed to delete local secret for key: \(key, privacy: .public)")
            }
            return deleted
        #else
            let query = baseQuery(forKey: key, syncable: syncable)
            let status = SecItemDelete(query as CFDictionary)

            if status == errSecSuccess || status == errSecItemNotFound {
                if status == errSecSuccess {
                    logger.info("Successfully deleted keychain item for key: \(key, privacy: .public)")
                }
                return true
            }
            logger.error(
                "Failed to delete keychain item for key: \(key, privacy: .public), status: \(status, privacy: .public)"
            )
            return false
        #endif
    }

    /// Checks if a key exists. Returns nil when storage can't answer,
    /// so callers can tell that apart from a missing key.
    func exists(forKey key: String, syncable: Bool = true) -> Bool? {
        #if LOCAL_BUILD
            switch readData(forKey: key, syncable: syncable) {
            case .value:
                return true
            case .notFound:
                return false
            case .unavailable:
                return nil
            }
        #else
            var query = baseQuery(forKey: key, syncable: syncable)
            query[kSecReturnData as String] = kCFBooleanFalse

            let status = SecItemCopyMatching(query as CFDictionary, nil)
            switch status {
            case errSecSuccess:
                return true
            case errSecItemNotFound:
                return false
            default:
                logger.error(
                    "Failed to check keychain item for key: \(key, privacy: .public), status: \(status, privacy: .public)"
                )
                return nil
            }
        #endif
    }

    // MARK: - Local build: one-time Keychain migration

    #if LOCAL_BUILD
        /// On-demand path (may run on the main thread): only ever a silent Keychain read.
        /// If macOS wants approval, the background migration handles it; until then the key reads as missing.
        private func migrateFromKeychainOnce(forKey key: String) -> ReadResult<Data> {
            switch copyKeychainData(forKey: key, allowUI: false) {
            case .success(let data):
                if fileStore.set(data, forKey: key) {
                    logger.info("Migrated \(key, privacy: .public) from Keychain to the local secrets file")
                }
                return .value(data)
            case .failure(let code) where code == errSecItemNotFound:
                fileStore.markKeychainMigrationDone(for: key)
                return .notFound
            case .failure(let code):
                logger.notice(
                    "Keychain copy of \(key, privacy: .public) needs approval (status \(code, privacy: .public)); deferring to background migration"
                )
                return .notFound
            }
        }

        /// Background, once per key: lists legacy items (attributes only, no prompt), then reads each
        /// unmigrated one, allowing at most one macOS approval per item. Afterwards the Keychain is never queried again.
        private func migrateRemainingLegacyKeychainItems() {
            let listQuery: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecReturnAttributes as String: kCFBooleanTrue as Any,
                kSecMatchLimit as String: kSecMatchLimitAll,
            ]
            var result: AnyObject?
            let status = SecItemCopyMatching(listQuery as CFDictionary, &result)
            guard status == errSecSuccess, let items = result as? [[String: Any]] else { return }
            let accounts = Set(items.compactMap { $0[kSecAttrAccount as String] as? String })

            for key in accounts.sorted() {
                guard case .missing(let done) = fileStore.lookup(key), !done else { continue }
                switch copyKeychainData(forKey: key, allowUI: true) {
                case .success(let data):
                    if fileStore.set(data, forKey: key) {
                        logger.info("Migrated \(key, privacy: .public) from Keychain in the background")
                    }
                case .failure(let code):
                    logger.error(
                        "Background Keychain migration for \(key, privacy: .public) failed, status: \(code, privacy: .public); re-enter it in Murmur"
                    )
                    fileStore.markKeychainMigrationDone(for: key)
                }
            }
        }

        private enum KeychainCopyResult {
            case success(Data)
            case failure(OSStatus)
        }

        private func copyKeychainData(forKey key: String, allowUI: Bool) -> KeychainCopyResult {
            var query = baseQuery(forKey: key, syncable: false)
            query[kSecReturnData as String] = kCFBooleanTrue
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            if !allowUI {
                query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            }
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess else { return .failure(status) }
            guard let data = result as? Data else { return .failure(errSecDecode) }
            return .success(data)
        }
    #endif

    // MARK: - Production Keychain

    #if !LOCAL_BUILD
        private func saveToKeychain(
            data: Data,
            forKey key: String,
            syncable: Bool,
            accessibility: Accessibility?
        ) -> Bool {
            let query = baseQuery(forKey: key, syncable: syncable)
            var attributes: [String: Any] = [kSecValueData as String: data]
            applyAccessibility(accessibility, to: &attributes)
            let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)

            if updateStatus == errSecSuccess {
                logger.info("Successfully updated keychain item for key: \(key, privacy: .public)")
                return true
            }

            guard updateStatus == errSecItemNotFound else {
                logger.error(
                    "Failed to update keychain item for key: \(key, privacy: .public), status: \(updateStatus, privacy: .public)"
                )
                return false
            }

            var addQuery = query
            addQuery[kSecValueData as String] = data
            applyAccessibility(accessibility, to: &addQuery)
            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)

            if addStatus == errSecSuccess {
                logger.info("Successfully saved keychain item for key: \(key, privacy: .public)")
                return true
            }

            if addStatus == errSecDuplicateItem {
                let retryStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
                if retryStatus == errSecSuccess {
                    logger.info("Successfully updated concurrently created keychain item for key: \(key, privacy: .public)")
                    return true
                }

                logger.error(
                    "Failed to update concurrently created keychain item for key: \(key, privacy: .public), status: \(retryStatus, privacy: .public)"
                )
                return false
            }

            logger.error(
                "Failed to save keychain item for key: \(key, privacy: .public), status: \(addStatus, privacy: .public)"
            )
            return false
        }

        private func readFromKeychain(forKey key: String, syncable: Bool) -> ReadResult<Data> {
            var query = baseQuery(forKey: key, syncable: syncable)
            query[kSecReturnData as String] = kCFBooleanTrue
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)

            if status == errSecSuccess {
                guard let data = result as? Data else {
                    logger.error("Keychain returned invalid data for key: \(key, privacy: .public)")
                    return .unavailable(errSecDecode)
                }
                return .value(data)
            }

            if status == errSecItemNotFound {
                return .notFound
            }

            logger.error(
                "Failed to retrieve keychain item for key: \(key, privacy: .public), status: \(status, privacy: .public)"
            )
            return .unavailable(status)
        }

        private func applyAccessibility(_ accessibility: Accessibility?, to attributes: inout [String: Any]) {
            if let accessibility {
                attributes[kSecAttrAccessible as String] = accessibility.value
            }
        }
    #endif

    // MARK: - Private Helpers

    /// Creates a base Keychain query.
    private func baseQuery(forKey key: String, syncable: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]

        #if !LOCAL_BUILD
            query[kSecUseDataProtectionKeychain as String] = true

            if syncable {
                query[kSecAttrSynchronizable as String] = kCFBooleanTrue
            }
        #endif

        return query
    }

    #if LOCAL_BUILD
        // Removes the old local UserDefaults copy after the file store succeeds or the credential is deleted.
        private func removeLegacyLocalFallback(forKey key: String) {
            defaults.removeObject(forKey: legacyLocalPrefix + key)
        }
    #endif
}

#if LOCAL_BUILD
    /// Thread-safe, user-private (0600) JSON file of base64 secrets for local builds.
    /// Never logs secret values.
    final class LocalSecretsFileStore {
        enum Lookup {
            case value(Data)
            /// `keychainMigrationDone` is true once the Keychain has been checked (or the key deleted).
            case missing(keychainMigrationDone: Bool)
            case unreadable
        }

        private struct Contents: Codable {
            var version = 1
            var secrets: [String: String] = [:]
            var keychainMigrated: [String] = []
        }

        private let logger = Logger(subsystem: "app.murmur", category: "LocalSecretsFileStore")
        private let lock = NSLock()
        private let fileURL: URL
        private var cache: Contents?

        init(fileURL: URL? = nil) {
            if let fileURL {
                self.fileURL = fileURL
            } else {
                self.fileURL = AppDirectories.support
                    .appendingPathComponent(".secrets.json", isDirectory: false)
            }
        }

        func lookup(_ key: String) -> Lookup {
            lock.lock()
            defer { lock.unlock() }
            guard let contents = loadLocked() else { return .unreadable }
            if let encoded = contents.secrets[key] {
                guard let data = Data(base64Encoded: encoded) else { return .unreadable }
                return .value(data)
            }
            return .missing(keychainMigrationDone: contents.keychainMigrated.contains(key))
        }

        @discardableResult
        func set(_ data: Data, forKey key: String) -> Bool {
            mutate { contents in
                contents.secrets[key] = data.base64EncodedString()
                if !contents.keychainMigrated.contains(key) { contents.keychainMigrated.append(key) }
            }
        }

        @discardableResult
        func remove(_ key: String) -> Bool {
            mutate { contents in
                contents.secrets.removeValue(forKey: key)
                if !contents.keychainMigrated.contains(key) { contents.keychainMigrated.append(key) }
            }
        }

        @discardableResult
        func markKeychainMigrationDone(for key: String) -> Bool {
            mutate { contents in
                if !contents.keychainMigrated.contains(key) { contents.keychainMigrated.append(key) }
            }
        }

        private func mutate(_ change: (inout Contents) -> Void) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard var contents = loadLocked() else { return false }
            change(&contents)
            guard writeLocked(contents) else { return false }
            cache = contents
            return true
        }

        /// Returns nil only when the file exists but can't be read or parsed, so it is never overwritten blindly.
        private func loadLocked() -> Contents? {
            if let cache { return cache }
            let path = fileURL.path
            guard FileManager.default.fileExists(atPath: path) else {
                cache = Contents()
                return cache
            }
            tightenPermissions(path)
            do {
                let data = try Data(contentsOf: fileURL)
                let decoded = try JSONDecoder().decode(Contents.self, from: data)
                cache = decoded
                return decoded
            } catch {
                logger.error("Local secrets file is unreadable; leaving it untouched")
                return nil
            }
        }

        private func writeLocked(_ contents: Contents) -> Bool {
            let directory = fileURL.deletingLastPathComponent()
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(contents)

                // Create the temp file as 0600 from the start, then atomically rename over the real file.
                let tempPath = directory.appendingPathComponent(".secrets.json.\(UUID().uuidString).tmp").path
                let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
                guard fd >= 0 else {
                    logger.error("Could not create temp secrets file, errno: \(errno, privacy: .public)")
                    return false
                }
                let written = data.withUnsafeBytes { buffer -> Int in
                    guard let base = buffer.baseAddress else { return 0 }
                    return write(fd, base, buffer.count)
                }
                let synced = fsync(fd) == 0
                close(fd)
                guard written == data.count, synced else {
                    unlink(tempPath)
                    logger.error("Could not write temp secrets file")
                    return false
                }
                guard rename(tempPath, fileURL.path) == 0 else {
                    unlink(tempPath)
                    logger.error("Could not move secrets file into place, errno: \(errno, privacy: .public)")
                    return false
                }
                tightenPermissions(fileURL.path)
                return true
            } catch {
                logger.error("Could not write secrets file: \(error.localizedDescription, privacy: .public)")
                return false
            }
        }

        private func tightenPermissions(_ path: String) {
            chmod(path, 0o600)
        }
    }
#endif
