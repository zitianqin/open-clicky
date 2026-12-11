//
//  BrowserSettings.swift
//  OpenClicky
//
//  Settings › Browser, apart from the Read pages switch (which is the
//  browser group of `MacAppsConnectorSettings`, the one store for the Mac
//  apps helper's groups): the sites jobs may never read, which browsers have
//  OpenClicky's native-messaging host set up, and the copy of the extension
//  the user loads unpacked.
//

import AppKit
import Combine
import Foundation
import OpenClickyCore
import os

/// One supported browser found on this Mac, as the Browser tab lists it.
struct DetectedBrowser: Identifiable, Equatable {
    let browserFamily: BrowserFamily
    /// Nil when the manifest's state couldn't be read; `stateReadFailureDescription`
    /// then says why.
    let hostManifestState: BrowserHostManifestState?
    let stateReadFailureDescription: String?

    var id: BrowserFamily { browserFamily }
}

/// Created once by CompanionManager and shared with the settings window. The
/// blocked sites are saved in UserDefaults, read again by the broker at every
/// browser call (`readBlockedSites()`), so a change applies to the next one.
/// Browsers and the extension copy are read from disk off the main actor when
/// the settings window opens or becomes key (`refresh()`), and fixed up at
/// launch: a manifest naming another copy of the app's bridge, and an
/// extension copy older than the app's, are rewritten.
@MainActor
final class BrowserSettings: ObservableObject {
    nonisolated static let blockedSitesUserDefaultsKey = "browserBlockedSites"

    @Published private(set) var blockedSites: [BrowserSitePattern]
    /// Why the last typed site wasn't added, until the next try.
    @Published private(set) var blockedSiteEntryProblem: String?
    @Published private(set) var detectedBrowsers: [DetectedBrowser] = []
    /// Why the last Set up or Remove of a browser failed, kept apart from the
    /// state read from disk so a refresh can't wipe it; cleared at that browser's
    /// next attempt.
    @Published private(set) var setupFailureDescriptionsByBrowser: [BrowserFamily: String] = [:]
    @Published private(set) var isExtensionCopied = false
    /// Why the last copy didn't work, until the next one.
    @Published private(set) var extensionCopyFailureDescription: String?
    /// The bridge isn't in this copy of OpenClicky (a build without the
    /// target): no browser can be set up, and the tab says so.
    let isBridgeMissing: Bool

    private let hostManifestInstallation: BrowserHostManifestInstallation?
    private let extensionCopy: BrowserExtensionCopy
    /// Each Set up or Remove of a browser is numbered, so only the latest may
    /// write its failure.
    private var latestSetupAttemptNumberByBrowser: [BrowserFamily: Int] = [:]
    /// Each read of the disk is numbered so a newer one wins over an older
    /// one finishing late.
    private var latestRefreshNumber = 0

    nonisolated private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "BrowserSettings")

    init() {
        blockedSites = Self.readBlockedSites()
        let applicationSupportFolderURL = URL.applicationSupportDirectory
        let bridgeExecutableURL = Bundle.main.url(forAuxiliaryExecutable: BrowserHostManifestInstallation.bridgeExecutableName)
        isBridgeMissing = bridgeExecutableURL == nil
        hostManifestInstallation = bridgeExecutableURL.flatMap { BrowserHostManifestInstallation(bridgeExecutableURL: $0, applicationSupportFolderURL: applicationSupportFolderURL) }
        extensionCopy = BrowserExtensionCopy(
            bundledFolderURL: Bundle.main.resourceURL?.appending(path: BrowserExtensionCopy.extensionFolderName, directoryHint: .isDirectory),
            applicationSupportFolderURL: applicationSupportFolderURL
        )
    }

    // MARK: - Blocked sites

    /// The saved list, each entry checked again; one that no longer reads as
    /// a site (edited by hand) is logged and left out.
    nonisolated static func readBlockedSites() -> [BrowserSitePattern] {
        let savedHostNames = UserDefaults.standard.stringArray(forKey: blockedSitesUserDefaultsKey) ?? []
        return savedHostNames.compactMap { savedHostName in
            do throws(BrowserSitePatternError) {
                return try BrowserSitePattern(validating: savedHostName)
            } catch {
                logger.error("A saved blocked site can't be read and is left out: \(error.description, privacy: .public)")
                return nil
            }
        }
    }

    /// Clears the field's text when it was added or already listed.
    func addBlockedSite(_ typedSite: String) -> Bool {
        let sitePattern: BrowserSitePattern
        do throws(BrowserSitePatternError) {
            sitePattern = try BrowserSitePattern(validating: typedSite)
        } catch {
            blockedSiteEntryProblem = error.description
            return false
        }
        blockedSiteEntryProblem = nil
        if !blockedSites.contains(sitePattern) {
            blockedSites.append(sitePattern)
            saveBlockedSites()
        }
        return true
    }

    func removeBlockedSite(_ sitePattern: BrowserSitePattern) {
        blockedSites.removeAll { $0 == sitePattern }
        saveBlockedSites()
    }

    private func saveBlockedSites() {
        UserDefaults.standard.set(blockedSites.map(\.hostName), forKey: Self.blockedSitesUserDefaultsKey)
    }

    // MARK: - Browsers and the extension

    /// At launch: rewrites manifests that name another copy of the bridge (the
    /// app moved or was updated) and refreshes a copied extension, then reads
    /// the state. Browsers the user never set up are left alone.
    func refreshAtLaunch() {
        let hostManifestInstallation = hostManifestInstallation
        let extensionCopy = extensionCopy
        Task {
            await Task.detached(priority: .utility) {
                for (browserFamily, failure) in hostManifestInstallation?.refreshOutdatedManifests() ?? [:] {
                    Self.logger.error("Couldn't update OpenClicky's manifest for \(browserFamily.displayName, privacy: .public): \(failure.description, privacy: .public)")
                }
                do throws(BrowserExtensionCopyError) {
                    try extensionCopy.refreshIfCopied()
                } catch {
                    Self.logger.error("Couldn't update the copied browser extension: \(error.description, privacy: .public)")
                }
            }.value
            refresh()
        }
    }

    /// Reads which browsers are here and set up, and whether the extension is
    /// copied. Called when the settings window opens or becomes key.
    func refresh() {
        latestRefreshNumber += 1
        let refreshNumber = latestRefreshNumber
        let hostManifestInstallation = hostManifestInstallation
        let extensionCopy = extensionCopy
        Task {
            let (detectedBrowsers, isExtensionCopied) = await Task.detached(priority: .userInitiated) {
                (Self.readDetectedBrowsers(with: hostManifestInstallation), extensionCopy.isCopied())
            }.value
            guard refreshNumber == latestRefreshNumber else { return }
            self.detectedBrowsers = detectedBrowsers
            self.isExtensionCopied = isExtensionCopied
        }
    }

    nonisolated private static func readDetectedBrowsers(with hostManifestInstallation: BrowserHostManifestInstallation?) -> [DetectedBrowser] {
        guard let hostManifestInstallation else { return [] }
        return hostManifestInstallation.installedBrowsers().map { browserFamily in
            do throws(NoFollowFolderFilesError) {
                return DetectedBrowser(browserFamily: browserFamily, hostManifestState: try hostManifestInstallation.state(for: browserFamily), stateReadFailureDescription: nil)
            } catch {
                return DetectedBrowser(browserFamily: browserFamily, hostManifestState: nil, stateReadFailureDescription: error.description)
            }
        }
    }

    /// Writes OpenClicky's manifest into the browser's NativeMessagingHosts
    /// folder; the browser starts the bridge the next time the extension
    /// connects.
    func setUp(_ browserFamily: BrowserFamily) {
        changeManifest(of: browserFamily) { hostManifestInstallation throws(NoFollowFolderFilesError) in
            try hostManifestInstallation.setUp(browserFamily)
        }
    }

    func remove(from browserFamily: BrowserFamily) {
        changeManifest(of: browserFamily) { hostManifestInstallation throws(NoFollowFolderFilesError) in
            try hostManifestInstallation.remove(from: browserFamily)
        }
    }

    private func changeManifest(of browserFamily: BrowserFamily, _ change: @escaping @Sendable (BrowserHostManifestInstallation) throws(NoFollowFolderFilesError) -> Void) {
        guard let hostManifestInstallation else { return }
        setupFailureDescriptionsByBrowser[browserFamily] = nil
        let attemptNumber = (latestSetupAttemptNumberByBrowser[browserFamily] ?? 0) + 1
        latestSetupAttemptNumberByBrowser[browserFamily] = attemptNumber
        Task {
            let failure = await Task.detached(priority: .userInitiated) { () -> NoFollowFolderFilesError? in
                do throws(NoFollowFolderFilesError) {
                    try change(hostManifestInstallation)
                    return nil
                } catch {
                    return error
                }
            }.value
            if let failure {
                Self.logger.error("Changing OpenClicky's manifest for \(browserFamily.displayName, privacy: .public) failed: \(failure.description, privacy: .public)")
                // Only the latest attempt for the browser may show its failure: an
                // earlier, slower one finishing now is out of date.
                if latestSetupAttemptNumberByBrowser[browserFamily] == attemptNumber {
                    setupFailureDescriptionsByBrowser[browserFamily] = failure.description
                }
            }
            refresh()
        }
    }

    /// Copies the extension into Application Support (replacing an older
    /// copy) and shows it in Finder, ready for Load unpacked.
    func copyExtensionAndReveal() {
        let extensionCopy = extensionCopy
        Task {
            let failure = await Task.detached(priority: .userInitiated) { () -> BrowserExtensionCopyError? in
                do throws(BrowserExtensionCopyError) {
                    try extensionCopy.copy()
                    return nil
                } catch {
                    return error
                }
            }.value
            extensionCopyFailureDescription = failure?.description
            if let failure {
                Self.logger.error("Copying the browser extension failed: \(failure.description, privacy: .public)")
            } else {
                revealCopiedExtension()
            }
            refresh()
        }
    }

    func revealCopiedExtension() {
        NSWorkspace.shared.activateFileViewerSelecting([extensionCopy.copiedFolderURL])
    }
}
