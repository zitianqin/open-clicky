//
//  BrowserBrokerController.swift
//  OpenClicky
//
//  Runs OpenClickyCore's `BrowserBroker`, the app's end of the browser
//  connection, only while Settings › Browser › Read pages is on, and gives
//  job turns its token issuer while it runs.
//

import Combine
import Foundation
import OpenClickyCore
import os

/// Created once by CompanionManager. Follows the Read pages switch
/// (`MacToolGroup.browserRead` in `MacAppsConnectorSettings`): on starts a
/// broker listening on its socket, off shuts it down, which disconnects
/// every browser and job helper. Quitting shuts it down with the jobs.
@MainActor
final class BrowserBrokerController: ObservableObject {
    /// Why the broker couldn't listen (a socket path too long for macOS, a
    /// folder that can't be used), until the switch is turned on again.
    @Published private(set) var listeningFailureDescription: String?

    private var runningBroker: BrowserBroker?
    /// The running broker for job turns, read off the main actor by the
    /// resolver that builds each job's configuration.
    nonisolated private let brokerForJobTurns = OSAllocatedUnfairLock<BrowserBroker?>(initialState: nil)
    private var readPagesSwitchCancellable: AnyCancellable?

    nonisolated private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "BrowserBrokerController")

    init(macAppsConnectorSettings: MacAppsConnectorSettings) {
        readPagesSwitchCancellable = macAppsConnectorSettings.$enabledGroups
            .map { $0.contains(.browserRead) }
            .removeDuplicates()
            .sink { [weak self] isReadPagesOn in
                self?.setListening(isReadPagesOn)
            }
    }

    /// What a job turn gets browser tokens from: nil while the broker is off,
    /// so a turn then starts its helper without one.
    nonisolated func currentTurnTokenIssuer() -> (any BrowserTurnTokenIssuing)? {
        brokerForJobTurns.withLock { $0 }
    }

    /// On quit, after the jobs.
    func shutDown() async {
        await stopListening()
    }

    private func setListening(_ isListening: Bool) {
        if isListening {
            startListening()
        } else {
            // Forgotten at once, so turning the switch back on starts a new broker
            // while this one is still shutting down.
            if let broker = takeRunningBroker() {
                Task { await broker.shutDown() }
            }
        }
    }

    private func startListening() {
        guard runningBroker == nil else { return }
        let broker = BrowserBroker(
            expectedBridgeExecutableURL: Bundle.main.url(forAuxiliaryExecutable: BrowserHostManifestInstallation.bridgeExecutableName),
            expectedHelperExecutableURL: MacAppsConnectorSettings.helperExecutableURL,
            blockedSitesProvider: { BrowserSettings.readBlockedSites() }
        )
        runningBroker = broker
        brokerForJobTurns.withLock { $0 = broker }
        listeningFailureDescription = nil
        Task {
            do throws(BrowserBrokerSocketError) {
                try await broker.startListening()
            } catch {
                Self.logger.error("The browser broker couldn't listen: \(error.description, privacy: .public)")
                guard runningBroker === broker else { return }
                listeningFailureDescription = error.description
                await stopListening()
            }
        }
    }

    /// Takes the running broker out of use synchronously (on the main actor),
    /// then waits for it to shut down.
    private func stopListening() async {
        guard let broker = takeRunningBroker() else { return }
        await broker.shutDown()
    }

    private func takeRunningBroker() -> BrowserBroker? {
        guard let broker = runningBroker else { return nil }
        runningBroker = nil
        brokerForJobTurns.withLock { $0 = nil }
        return broker
    }
}
