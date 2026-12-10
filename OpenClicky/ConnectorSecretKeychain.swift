import Foundation
import OpenClickyCore
import Security

/// Connector secrets in the user's login keychain: one generic password per secret
/// variable, under one service per connector (`serviceName(for:)`) with the variable's
/// name as the account. Items are created by OpenClicky, so their access list trusts
/// only OpenClicky (an ad-hoc build is a new app to the Keychain after each update, which
/// then asks; FINDINGS M2 §25). Not synchronised to iCloud and only on this Mac.
///
/// Jobs read a secret at the start of each turn through `JobConnectorSecretReading`.
struct ConnectorSecretKeychain: JobConnectorSecretReading {
    // Named after the app so the items are recognisable in Keychain Access; the
    // connector's id keeps each connector's secrets apart from every other's.
    static let serviceNamePrefix = "com.openclicky.connector-secret."

    static func serviceName(for connectorID: JobConnectorID) -> String {
        serviceNamePrefix + connectorID.uuid.uuidString
    }

    // A Keychain read can wait on a permission prompt for as long as the user takes, so
    // it runs on its own queue, never on the cooperative pool.
    private static let keychainQueue = DispatchQueue(label: "com.openclicky.connector-secret-keychain")

    func secretValue(ofVariableNamed variableName: String, inConnector connectorID: JobConnectorID) async throws(JobConnectorSecretReadError) -> String {
        let readResult = await withCheckedContinuation { (continuation: CheckedContinuation<Result<String, JobConnectorSecretReadError>, Never>) in
            Self.keychainQueue.async {
                continuation.resume(returning: Self.readSecretValue(ofVariableNamed: variableName, inConnector: connectorID))
            }
        }
        return try readResult.get()
    }

    private static func readSecretValue(ofVariableNamed variableName: String, inConnector connectorID: JobConnectorID) -> Result<String, JobConnectorSecretReadError> {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: serviceName(for: connectorID),
            kSecAttrAccount: variableName,
            kSecMatchLimit: kSecMatchLimitOne,
            kSecReturnData: true,
        ]
        var copiedItem: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &copiedItem)
        switch status {
        case errSecSuccess:
            guard let secretData = copiedItem as? Data, let secretValue = String(data: secretData, encoding: .utf8) else {
                return .failure(.keychainFailed(detail: "the saved value isn't text"))
            }
            return .success(secretValue)
        case errSecItemNotFound:
            return .failure(.notFound)
        default:
            return .failure(.keychainFailed(detail: describe(status)))
        }
    }

    // MARK: - Saving and removing (Settings › Connectors)

    /// Saves (or replaces) one secret. Not synchronised, and only usable once this Mac
    /// has been unlocked after starting up, since jobs run in the background.
    static func saveSecret(_ secretValue: String, ofVariableNamed variableName: String, inConnector connectorID: JobConnectorID) async throws(ConnectorSecretKeychainWriteError) {
        try await onKeychainQueue {
            let itemQuery: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: serviceName(for: connectorID),
                kSecAttrAccount: variableName,
            ]
            let secretData = Data(secretValue.utf8)
            let updateStatus = SecItemUpdate(itemQuery as CFDictionary, [kSecValueData: secretData] as CFDictionary)
            if updateStatus == errSecSuccess { return nil }
            guard updateStatus == errSecItemNotFound else { return describe(updateStatus) }
            var newItemAttributes = itemQuery
            newItemAttributes[kSecValueData] = secretData
            newItemAttributes[kSecAttrSynchronizable] = false
            newItemAttributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            newItemAttributes[kSecAttrLabel] = "OpenClicky connector secret \(variableName)"
            let addStatus = SecItemAdd(newItemAttributes as CFDictionary, nil)
            return addStatus == errSecSuccess ? nil : describe(addStatus)
        }
    }

    /// Removes one secret, or every secret of the connector when `variableName` is nil.
    /// Nothing saved is not an error.
    static func deleteSecrets(ofVariableNamed variableName: String?, inConnector connectorID: JobConnectorID) async throws(ConnectorSecretKeychainWriteError) {
        try await onKeychainQueue {
            var itemQuery: [CFString: Any] = [
                kSecClass: kSecClassGenericPassword,
                kSecAttrService: serviceName(for: connectorID),
            ]
            if let variableName {
                itemQuery[kSecAttrAccount] = variableName
            }
            // Measured on macOS 27.2 (login keychain): without a limit SecItemDelete
            // removed one of a service's three items per call; with `kSecMatchLimitAll`
            // it removed all three.
            itemQuery[kSecMatchLimit] = kSecMatchLimitAll
            let deleteStatus = SecItemDelete(itemQuery as CFDictionary)
            return deleteStatus == errSecSuccess || deleteStatus == errSecItemNotFound ? nil : describe(deleteStatus)
        }
    }

    // Runs a Keychain write on the Keychain's queue; `keychainWrite` returns the failure's
    // description, or nil.
    private static func onKeychainQueue(_ keychainWrite: @escaping @Sendable () -> String?) async throws(ConnectorSecretKeychainWriteError) {
        let failureDescription = await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            keychainQueue.async {
                continuation.resume(returning: keychainWrite())
            }
        }
        if let failureDescription {
            throw ConnectorSecretKeychainWriteError(detail: failureDescription)
        }
    }

    static func describe(_ status: OSStatus) -> String {
        (SecCopyErrorMessageString(status, nil) as String?) ?? "Keychain error \(status)"
    }
}

/// A Keychain save or delete that failed, in the Keychain's own words.
struct ConnectorSecretKeychainWriteError: Error, CustomStringConvertible {
    let detail: String

    var description: String { detail }
}
