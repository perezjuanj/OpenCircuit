import Foundation
import Security
import ZeppKit

/// Where the strap's 16-byte auth key lives (decisions 4, 5, 7).
@MainActor
protocol HelioKeyStoring: AnyObject {
    /// The saved key, or nil. Never logged, printed, exported or shown: `ZeppAuthKey` redacts itself.
    func load() -> ZeppAuthKey?
    /// Parse pasted text (`HelioKeyText`) and save it, replacing any saved key and clearing a
    /// "rejected" mark. Returns false, saving nothing, when the text is not a key.
    func save(pasted text: String) throws -> Bool
    func forget()
    /// The key is marked rejected (decision 7, revised by decision 122: a proven key only after 4
    /// refusals in a row). Kept until the key is replaced or forgotten, or the strap accepts it.
    var isRejected: Bool { get }
    func markRejected()
    /// Decision 122's record of what the strap said about this key (`HelioKeyTrustStore`). nil: no
    /// record is kept, and every refusal marks the key rejected at once, as decision 7 did.
    var trust: HelioKeyTrustStore? { get }
}

extension HelioKeyStoring {
    var hasKey: Bool { load() != nil }
    var trust: HelioKeyTrustStore? { nil }
}

enum HelioKeyStoreError: Error, Equatable {
    case keychain(OSStatus)
}

/// The Keychain-backed key store (decision 5): a generic password readable after the first unlock
/// on this device only (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), so a background sync
/// can use it, and it never leaves the phone in a backup. The key is stored as its 32 normalised hex
/// digits, the only form `ZeppAuthKey` can be rebuilt from.
@MainActor
final class HelioKeyStore: HelioKeyStoring {
    /// Decision 122e: the shared store runs the one-time migration before its key state is first read.
    static let shared = HelioKeyStore(runsMigration: true)

    nonisolated static let defaultService = "com.standardsoftwaresolutions.opencircuit.helio.authkey"

    private let service: String
    private let account: String
    private let defaults: UserDefaults

    init(service: String = defaultService, account: String = "helio-strap", defaults: UserDefaults = .standard,
         runsMigration: Bool = false) {
        self.service = service
        self.account = account
        self.defaults = defaults
        trustStore = HelioKeyTrustStore(defaults: defaults)
        migrationPending = runsMigration
    }

    private let trustStore: HelioKeyTrustStore
    /// The one-time migration (122e) hasn't been looked at in this process yet.
    private var migrationPending: Bool

    var trust: HelioKeyTrustStore? { migratedTrust }

    /// Every read and write of the key's state goes through here: the migration runs first, once per
    /// install, and never before the phone's first unlock since boot, when UserDefaults reads as empty
    /// (`FirstUnlockGate`): then it waits for a later read.
    private var migratedTrust: HelioKeyTrustStore {
        if migrationPending, FirstUnlockGate.verdict(for: FirstUnlockSentinel().probe()) == .proceed {
            migrationPending = false
            // 122a: an existing install's key counts as proven with a saved strap and a completed sync.
            if let migration = trustStore.migrateOnce(hasSavedStrap: HelioConnection.hasSavedStrap,
                                                      lastCompletedSync: HelioWakeState(defaults).lastCompletedSync, now: Date()),
               migration.clearedOldMark {
                HelioBreadcrumbs.shared.keyMarkMigrated(proven: migration.proven)
            }
        }
        return trustStore
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    func load() -> ZeppAuthKey? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data, let text = String(data: data, encoding: .utf8) else { return nil }
        return HelioKeyText.parse(text)
    }

    func save(pasted text: String) throws -> Bool {
        guard let normalized = HelioKeyText.normalized(text) else { return false }
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = Data(normalized.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw HelioKeyStoreError.keychain(status) }
        migratedTrust.clear()   // a new key starts unproven (122a)
        return true
    }

    func forget() {
        SecItemDelete(query as CFDictionary)
        migratedTrust.clear()
    }

    var isRejected: Bool { migratedTrust.isRejected }

    func markRejected() { migratedTrust.markRejected() }
}
