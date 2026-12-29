import Foundation
import Security

/// Persists a non-backed-up install identity in Keychain (`ThisDeviceOnly`) so
/// restoring an iCloud/Finder backup onto another or wiped device mints a fresh
/// Sync v2 `deviceId` instead of colliding with compacted `originSeq` values.
enum DeviceInstallIdentity {
    private static let service = "me.egigoka.pomodorough.install-identity"
    private static let account = "sync-v2-device-id"

    static func currentInstallDeviceID() -> String {
        if let existing = readKeychainID(), !existing.isEmpty {
            return existing
        }
        let generated = "apple-\(UUID().uuidString.lowercased())"
        saveKeychainID(generated)
        return generated
    }

    /// Detects a backup restore (persisted `deviceId` differs from this device's
    /// non-backed-up Keychain identity) and rotates the event log's device ID
    /// cleanly via Core, rebasing unsent pending events.
    @discardableResult
    static func reconcileBackupRestore(
        state: inout PersistedTimerState,
        coreCall: @escaping EventLogSyncEngine.CoreCall,
        installDeviceID: String = currentInstallDeviceID()
    ) throws -> Bool {
        guard state.deviceId != installDeviceID else { return false }
        state.deviceId = installDeviceID
        guard let persisted = state.eventLogState else { return true }
        let engine = try EventLogSyncEngine(persisted: persisted, coreCall: coreCall)
        try engine.rotateDeviceID(installDeviceID)
        state.eventLogState = try engine.persistedState(
            ownerID: persisted.ownerID,
            active: persisted.active,
            cutoverRevision: persisted.cutoverRevision,
            divergenceHealing: persisted.divergenceHealing ?? false
        )
        return true
    }

    private static func readKeychainID() -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8) else {
            return nil
        }
        return value
    }

    private static func saveKeychainID(_ value: String) {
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
        if SecItemUpdate(query as CFDictionary, attributes as CFDictionary) != errSecSuccess {
            var add = query
            for (k, v) in attributes { add[k] = v }
            _ = SecItemAdd(add as CFDictionary, nil)
        }
    }
}
