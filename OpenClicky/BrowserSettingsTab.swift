//
//  BrowserSettingsTab.swift
//  OpenClicky
//
//  Settings › Browser: Read pages (the Mac apps helper's browser group),
//  the sites jobs may never read, the browsers OpenClicky is set up in, and
//  the extension to load unpacked, with its steps.
//

import AppKit
import OpenClickyCore
import SwiftUI

/// Its own view so it re-renders when the browser state, the switch or the
/// autonomy level change.
struct BrowserSettingsTab: View {
    @ObservedObject var browserSettings: BrowserSettings
    @ObservedObject var macAppsConnectorSettings: MacAppsConnectorSettings
    @ObservedObject var browserBrokerController: BrowserBrokerController
    @ObservedObject var jobsModel: JobsModel

    @State private var newBlockedSiteText = ""

    /// Room for a typical host name beside the row's title.
    private static let newBlockedSiteFieldWidth: CGFloat = 170
    /// About six sites before the list scrolls.
    private static let blockedSiteListMaximumHeight: CGFloat = 150

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if !jobsModel.autonomyLevelForNewJobs.canHaveConnectors {
                Text(ConnectorsSettingsTab.connectorsNeedAskingLine)
                    .font(.system(size: 10))
                    .foregroundColor(DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 6)
            }

            SettingsToggleRow(
                systemImageName: MacToolGroup.browserRead.settingsSystemImageName,
                title: "Read pages",
                isOn: Binding(
                    get: { macAppsConnectorSettings.enabledGroups.contains(.browserRead) },
                    set: { macAppsConnectorSettings.setGroup(.browserRead, enabled: $0) }
                ),
                hintText: readPagesHintText,
                isHintAFailure: readPagesFailureText != nil
            )

            blockedSitesSection

            Divider()
                .background(DS.Colors.borderSubtle)
                .padding(.vertical, 4)

            browsersSection

            Divider()
                .background(DS.Colors.borderSubtle)
                .padding(.vertical, 4)

            extensionSection

            Text("Jobs read pages as you, signed in to your sites, and a page's text goes to your agent's model provider.")
                .font(.system(size: 10))
                .foregroundColor(DS.Colors.textTertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 8)
        }
    }

    // MARK: - Read pages

    private var readPagesFailureText: String? {
        if macAppsConnectorSettings.isHelperMissing {
            return "This copy of OpenClicky is missing the Mac apps helper, so jobs can't read pages."
        }
        return browserBrokerController.listeningFailureDescription
    }

    private var readPagesHintText: String {
        readPagesFailureText ?? MacToolGroup.browserRead.whatJobsCanDo
    }

    // MARK: - Blocked sites

    private var blockedSitesSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                systemImageName: "hand.raised",
                title: "Blocked sites",
                hintText: browserSettings.blockedSiteEntryProblem ?? "Jobs can never read these sites or their subdomains.",
                isHintAFailure: browserSettings.blockedSiteEntryProblem != nil
            ) {
                HStack(spacing: 8) {
                    TextField("example.com", text: $newBlockedSiteText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: Self.newBlockedSiteFieldWidth)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                                .fill(DS.Colors.surfaceSelected)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                                .stroke(DS.Colors.borderSubtle, lineWidth: 1)
                        )
                        .onSubmit(addTypedBlockedSite)
                        .accessibilityLabel("New blocked site")

                    SettingsSecondaryButton(
                        title: "Add",
                        isEnabled: !newBlockedSiteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) {
                        addTypedBlockedSite()
                    }
                    .accessibilityLabel("Add blocked site")
                }
            }

            if !browserSettings.blockedSites.isEmpty {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(browserSettings.blockedSites, id: \.self) { blockedSite in
                            HStack {
                                Text(blockedSite.hostName)
                                    .font(.system(size: 12))
                                    .foregroundColor(DS.Colors.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                SettingsSecondaryButton(title: "Remove", isEnabled: true) {
                                    browserSettings.removeBlockedSite(blockedSite)
                                }
                                .accessibilityLabel("Remove \(blockedSite.hostName)")
                            }
                            .padding(.vertical, 3)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: Self.blockedSiteListMaximumHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, SettingsRowLayout.hintLeadingInset)
                .padding(.bottom, 4)
            }
        }
    }

    private func addTypedBlockedSite() {
        if browserSettings.addBlockedSite(newBlockedSiteText) {
            newBlockedSiteText = ""
        }
    }

    // MARK: - Browsers

    private var browsersSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Browsers")
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .padding(.vertical, 4)
                .accessibilityAddTraits(.isHeader)

            if browserSettings.isBridgeMissing {
                SettingsHintText(text: "This copy of OpenClicky is missing its browser bridge, so no browser can be set up.", isFailure: true)
            } else if browserSettings.detectedBrowsers.isEmpty {
                SettingsHintText(text: "No supported browser found. OpenClicky works with \(Self.supportedBrowserNames).", isFailure: false)
            }

            ForEach(browserSettings.detectedBrowsers) { detectedBrowser in
                SettingsRow(
                    systemImageName: "globe",
                    title: detectedBrowser.browserFamily.displayName,
                    hintText: browserSettings.setupFailureDescriptionsByBrowser[detectedBrowser.browserFamily] ?? Self.hintText(for: detectedBrowser),
                    isHintAFailure: browserSettings.setupFailureDescriptionsByBrowser[detectedBrowser.browserFamily] != nil || detectedBrowser.stateReadFailureDescription != nil
                ) {
                    HStack(spacing: 8) {
                        if detectedBrowser.hostManifestState != .setUp {
                            let setUpButtonTitle = detectedBrowser.hostManifestState == .needsUpdate ? "Update" : "Set up"
                            SettingsSecondaryButton(title: setUpButtonTitle, isEnabled: true) {
                                browserSettings.setUp(detectedBrowser.browserFamily)
                            }
                            .accessibilityLabel("\(setUpButtonTitle) \(detectedBrowser.browserFamily.displayName)")
                        }
                        if detectedBrowser.hostManifestState != .notSetUp {
                            SettingsSecondaryButton(title: "Remove", isEnabled: true) {
                                browserSettings.remove(from: detectedBrowser.browserFamily)
                            }
                            .accessibilityLabel("Remove OpenClicky from \(detectedBrowser.browserFamily.displayName)")
                        }
                    }
                }
            }
        }
    }

    /// "Google Chrome, Microsoft Edge and Brave": each browser once, by its
    /// stable channel's name, in `BrowserFamily` order.
    private static var supportedBrowserNames: String {
        let stableChannelNames = BrowserFamily.allCases.filter { $0.stableChannel == $0 }.map(\.displayName)
        return ListFormatter.localizedString(byJoining: stableChannelNames)
    }

    private static func hintText(for detectedBrowser: DetectedBrowser) -> String {
        if let stateReadFailureDescription = detectedBrowser.stateReadFailureDescription {
            return stateReadFailureDescription
        }
        switch detectedBrowser.hostManifestState {
        case .setUp: return "Set up. The extension can reach OpenClicky."
        case .needsUpdate: return "Set up for another copy of OpenClicky."
        case .notSetUp, nil: return "Not set up."
        }
    }

    // MARK: - Extension

    private var extensionSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                systemImageName: "puzzlepiece.extension",
                title: "Extension",
                hintText: browserSettings.extensionCopyFailureDescription,
                isHintAFailure: browserSettings.extensionCopyFailureDescription != nil
            ) {
                if browserSettings.isExtensionCopied {
                    SettingsSecondaryButton(title: "Show in Finder", isEnabled: true) {
                        browserSettings.revealCopiedExtension()
                    }
                    .accessibilityLabel("Show the extension in Finder")
                } else {
                    SettingsSecondaryButton(title: "Copy to a folder", isEnabled: true) {
                        browserSettings.copyExtensionAndReveal()
                    }
                    .accessibilityLabel("Copy the extension to a folder")
                }
            }

            // Shown once, here: the steps a browser needs to load it.
            SettingsHintText(
                text: "In your browser's Extensions page, turn on Developer mode, click Load unpacked and choose the BrowserExtension folder. Then set up that browser above, and click Share in the extension's toolbar button on each tab a job may read.",
                isFailure: false
            )
        }
    }
}
