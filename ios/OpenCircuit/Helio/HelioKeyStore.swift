import Foundation
import OpenCircuitKit
import Security
import SwiftData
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
         runsMigration: Bool = false, migrationEvidence: MigrationEvidence = .live) {
        self.service = service
        self.account = account
        self.defaults = defaults
        trustStore = HelioKeyTrustStore(defaults: defaults)
        migrationPending = runsMigration
        self.migrationEvidence = migrationEvidence
    }

    /// What the one-time migration reads besides the strap wake stamp (122a, 122e, 122m). Live: this
    /// phone's saved strap and the store the app already opened. A test passes its own.
    struct MigrationEvidence {
        /// The phone has been unlocked since boot: before that, UserDefaults reads as empty.
        var afterFirstUnlock: @MainActor () -> Bool
        /// The saved strap's timeline (`zeppos:<id>`), nil when no strap was ever saved.
        var savedTimeline: @MainActor () -> SyncDeviceID?
        /// The open store, nil when none is open yet. Never opened here: launch doesn't wait for it.
        var container: @MainActor () -> ModelContainer?

        static let live = MigrationEvidence(afterFirstUnlock: { FirstUnlockGate.verdict(for: FirstUnlockSentinel().probe()) == .proceed },
                                            savedTimeline: { HelioConnection.savedTimeline },
                                            container: { OpenCircuitApp.sharedContainer })
    }

    private let trustStore: HelioKeyTrustStore
    private let migrationEvidence: MigrationEvidence
    /// The one-time migration (122e) hasn't run in this process yet: not looked at, or deferred
    /// because the store wasn't open.
    private var migrationPending: Bool

    var trust: HelioKeyTrustStore? { migratedTrust }

    /// Every read and write of the key's state goes through here: the migration runs first, once per
    /// install, and never before the phone's first unlock since boot, when UserDefaults reads as empty
    /// (`FirstUnlockGate`): then it waits for a later read.
    private var migratedTrust: HelioKeyTrustStore {
        if migrationPending, migrationEvidence.afterFirstUnlock() {
            // 122a, 122m: an existing install's key counts as proven with a saved strap and a completed
            // sync, shown by the wake stamp or by history that strap already synced to this phone.
            let timeline = migrationEvidence.savedTimeline()
            let container = migrationEvidence.container
            let migration = trustStore.migrateOnce(
                hasSavedStrap: timeline != nil, lastCompletedSync: HelioWakeState(defaults).lastCompletedSync, now: Date(),
                strapHistorySynced: {
                    guard let timeline else { return false }
                    return Self.strapHistorySynced(timeline: timeline, in: container())   // nil: no store open, wait
                })
            // Deferred (no store open yet): nothing was written; the next read tries again.
            migrationPending = !trustStore.hasMigrated
            if let migration, migration.clearedOldMark {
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
        // A new key starts unproven (122a). Cleared BEFORE the new key is written: a kill between the
        // two can't leave the new key with the old one's proof (the old key is already deleted).
        migratedTrust.clear()
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw HelioKeyStoreError.keychain(status) }
        return true
    }

    func forget() {
        SecItemDelete(query as CFDictionary)
        migratedTrust.clear()
    }

    var isRejected: Bool { migratedTrust.isRejected }

    func markRejected() { migratedTrust.markRejected() }

    /// 122m: the strap on `timeline` has synced history to this phone: a fetch watermark of its own
    /// is in the store. A watermark moves only after a round fetched under an accepted key was
    /// stored, and "Reset sync state" never deletes one. Only `timeline`'s rows count (never the
    /// ring's `ringconn` rows, never another strap's `zeppos:<other id>`). nil: no store is open, or
    /// it can't be read now; the migration then waits rather than guess.
    static func strapHistorySynced(timeline: SyncDeviceID, in container: ModelContainer?) -> Bool? {
        guard let container else { return nil }
        let deviceID = timeline.rawValue
        let descriptor = FetchDescriptor<StoredCursor>(predicate: #Predicate { $0.deviceID == deviceID })
        guard let rows = try? container.mainContext.fetch(descriptor) else { return nil }
        return rows.contains { row in
            SyncCursorKey.name(fromKey: row.kindRaw, device: timeline).flatMap(HelioFetchPlan.type(forCursorName:)) != nil
        }
    }
}
