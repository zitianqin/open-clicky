import Foundation
@testable import OpenClickyCore

// Secrets keyed by connector and variable name; anything else isn't found, like a
// Keychain item that was never saved.
struct FakeConnectorSecretReader: JobConnectorSecretReading {
    struct SecretKey: Hashable {
        let connectorID: JobConnectorID
        let variableName: String
    }

    var secretValuesByKey: [SecretKey: String] = [:]

    func secretValue(ofVariableNamed variableName: String, inConnector connectorID: JobConnectorID) async throws(JobConnectorSecretReadError) -> String {
        guard let secretValue = secretValuesByKey[SecretKey(connectorID: connectorID, variableName: variableName)] else {
            throw .notFound
        }
        return secretValue
    }
}

// Connectors as Settings would have them; one taken out is "removed or switched off".
actor FakeConnectorLookup: JobConnectorLookup {
    private var connectorsByID: [JobConnectorID: JobConnector]

    init(connectors: [JobConnector] = []) {
        connectorsByID = Dictionary(uniqueKeysWithValues: connectors.map { ($0.id, $0) })
    }

    func remove(_ connectorID: JobConnectorID) {
        connectorsByID[connectorID] = nil
    }

    func currentDefinition(of connectorID: JobConnectorID) async -> JobConnector? {
        connectorsByID[connectorID]
    }
}
