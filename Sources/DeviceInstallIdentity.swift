import Foundation
import Security

/// Persists a non-backed-up install identity in Keychain (`ThisDeviceOnly`) so
/// restoring an iCloud/Finder backup onto another or wiped device mints a fresh
/// Sync v2 `deviceId` instead of colliding with compacted `originSeq` values.
enum DeviceInstallIdentity {
    private static let service = "me.egigoka.pomodorough.install-identity"
    private static let account = "sync-v2-device-id"

    enum KeychainLookup {
        case found(String)
        case missing
        case unavailable(OSStatus)
    }

    static func currentInstallDeviceID(seedDeviceID: String? = nil) -> String? {
        switch readKeychainID() {
        case .found(let existing) where !existing.isEmpty:
            return existing
        case .unavailable:
            // Fail closed when Keychain is temporarily locked (e.g. before first unlock).
            return nil
        case .missing, .found:
            let candidate = seedDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let chosen = (candidate?.isEmpty == false) ? candidate! : "apple-\(UUID().uuidString.lowercased())"
            return saveKeychainID(chosen) ? chosen : nil
        }
    }

    /// Detects a backup restore (persisted `deviceId` differs from this device's
    /// non-backed-up Keychain identity) and rotates the event log's device ID
    /// cleanly via Core, rebasing unsent pending events. On the one-time upgrade
    /// before `installIdentitySeeded` is recorded, seeds Keychain with the existing
    /// `state.deviceId` so authenticated installs keep their server-bound device
    /// identity; once seeded, a missing Keychain entry indicates a restored backup
    /// and mints a fresh install ID.
    @discardableResult
    static func reconcileBackupRestore(
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        installDeviceID: String? = nil
    ) throws -> Bool {
        let alreadySeeded = state.installIdentitySeeded == true
        let seed = alreadySeeded ? nil : state.deviceId
        guard let targetID = installDeviceID ?? currentInstallDeviceID(seedDeviceID: seed) else {
            return false
        }
        if state.deviceId == targetID {
            if !alreadySeeded {
                state.installIdentitySeeded = true
                return true
            }
            return false
        }
        let rotatedEventLog = try prepareRotatedEventLog(
            persisted: state.eventLogState,
            targetID: targetID,
            coreCall: coreCall
        )
        state.deviceId = targetID
        state.eventLogState = rotatedEventLog
        state.installIdentitySeeded = true
        return true
    }

    private static func prepareRotatedEventLog(
        persisted: PersistedEventLogState?,
        targetID: String,
        coreCall: @escaping EventLogSyncEngine.CoreCall
    ) throws -> PersistedEventLogState? {
        guard let persisted else { return nil }
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        try engine.rotateDeviceID(targetID)
        return try engine.persistedState(
            ownerID: persisted.ownerID,
            active: persisted.active,
            cutoverRevision: persisted.cutoverRevision,
            divergenceHealing: persisted.divergenceHealing ?? false,
            healingStagingJSON: persisted.healingStagingJSON
        )
    }

    private static func readKeychainID() -> KeychainLookup {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .missing }
        guard status == errSecSuccess else { return .unavailable(status) }
        guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
            return .missing
        }
        return .found(value)
    }

    private static func saveKeychainID(_ value: String) -> Bool {
        let data = Data(value.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess { return true }
        guard updateStatus == errSecItemNotFound else { return false }
        var add = query
        for (k, v) in attributes { add[k] = v }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
}
