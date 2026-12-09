//
//  SettingsView.swift
//  OpenClicky
//
//  The settings window's content: a tab bar (General, Voice, Cursor) and
//  the selected tab's rows. Each setting lives only here; the menu bar
//  panel keeps status, the agent and model, permissions, and the way in.
//

import AVFoundation
import SwiftUI

enum SettingsTab: CaseIterable, Identifiable {
    case general
    case voice
    case cursor

    var id: Self { self }

    var title: String {
        switch self {
        case .general: return "General"
        case .voice: return "Voice"
        case .cursor: return "Cursor"
        }
    }

    var systemImageName: String {
        switch self {
        case .general: return "gearshape"
        case .voice: return "speaker.wave.2"
        case .cursor: return "cursorarrow"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var companionManager: CompanionManager
    /// Refreshed by SettingsWindowController each time the window opens or
    /// becomes key; this view is created once and kept between openings.
    @ObservedObject var launchAtLoginManager: LaunchAtLoginManager
    @ObservedObject var localSpeechSynthesizer: LocalSpeechSynthesizer
    /// Replays the onboarding tour; the window controller also closes this
    /// window so the tour isn't hidden behind it.
    let replayOnboarding: () -> Void

    @State private var selectedSettingsTab: SettingsTab = .general

    /// Wide enough for the longest row (a voice name with its region) to sit
    /// on one line beside its label.
    private static let settingsContentWidth: CGFloat = 420

    /// Leaves room beside the slider for its Default button within the
    /// content width.
    private static let speechSpeedSliderWidth: CGFloat = 150

    /// System Settings › Accessibility › Spoken Content, where more and
    /// better voices are downloaded.
    private static let spokenContentSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.universalaccess?SpeakableItems")

    var body: some View {
        VStack(spacing: 0) {
            settingsTabBar

            Divider()
                .background(DS.Colors.borderSubtle)

            selectedSettingsTabContent
                .padding(16)
        }
        .frame(width: Self.settingsContentWidth)
        // Report the content's own height, so the window re-fits when the
        // tab changes or a hint line appears.
        .fixedSize(horizontal: false, vertical: true)
        .background(DS.Colors.background)
    }

    // MARK: - Tabs

    private var settingsTabBar: some View {
        HStack(spacing: 4) {
            ForEach(SettingsTab.allCases) { settingsTab in
                SettingsTabButton(
                    settingsTab: settingsTab,
                    isSelected: settingsTab == selectedSettingsTab
                ) {
                    selectedSettingsTab = settingsTab
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var selectedSettingsTabContent: some View {
        switch selectedSettingsTab {
        case .general:
            generalSettingsTab
        case .voice:
            voiceSettingsTab
        case .cursor:
            cursorSettingsTab
        }
    }

    // MARK: - General

    private var generalSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            // The toggle always shows the real system status; when the last
            // change needs approval or failed, one line under it says why.
            SettingsToggleRow(
                systemImageName: "power.circle",
                title: "Launch at login",
                isOn: Binding(
                    get: { launchAtLoginManager.isLaunchAtLoginEnabled },
                    set: { launchAtLoginManager.setLaunchAtLoginEnabled($0) }
                ),
                hintText: launchAtLoginManager.launchAtLoginHintText,
                isHintAFailure: launchAtLoginManager.isLaunchAtLoginHintAFailure
            )

            onboardingTourRow
        }
    }

    /// Replaying needs the cursor, so it waits until the panel's first-run
    /// setup (permissions, then Start) is done.
    private var onboardingTourRow: some View {
        let canReplayOnboarding = companionManager.hasCompletedOnboarding && companionManager.allPermissionsGranted
        return SettingsRow(
            systemImageName: "play.circle",
            title: "Onboarding tour",
            hintText: canReplayOnboarding ? nil : "Finish setup in the menu bar first"
        ) {
            SettingsSecondaryButton(title: "Replay", isEnabled: canReplayOnboarding) {
                replayOnboarding()
            }
            .accessibilityLabel("Replay onboarding tour")
        }
    }

    // MARK: - Voice

    private var voiceSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsRow(systemImageName: "speaker.wave.2", title: "Voice") {
                if let selectedVoiceOption = localSpeechSynthesizer.selectedVoiceOption {
                    PanelMenu(selectedOptionDisplayName: selectedVoiceOption.displayName) {
                        Picker("Voice", selection: selectedVoiceIdentifierBinding) {
                            ForEach(voiceOptionGroupsByQuality, id: \.title) { voiceOptionGroup in
                                Section(voiceOptionGroup.title) {
                                    ForEach(voiceOptionGroup.voiceOptions) { voiceOption in
                                        Text(voiceOption.displayName).tag(voiceOption.id)
                                    }
                                }
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    .accessibilityLabel("Voice")
                    .accessibilityValue(selectedVoiceOption.displayName)
                }
            }

            speechSpeedRow

            PanelLinkButton(title: "Get better voices in Spoken Content", color: DS.Colors.blue400) {
                if let spokenContentSettingsURL = Self.spokenContentSettingsURL {
                    NSWorkspace.shared.open(spokenContentSettingsURL)
                }
            }
            .padding(.leading, SettingsRowLayout.hintLeadingInset)
        }
    }

    /// A slider over the synthesizer's whole supported range, from slowest
    /// to fastest. "Default" goes back to the system speed; it's disabled
    /// while no speed has been chosen.
    private var speechSpeedRow: some View {
        SettingsRow(systemImageName: "gauge.with.dots.needle.50percent", title: "Speech speed") {
            HStack(spacing: 8) {
                Slider(
                    value: speechRateBinding,
                    in: LocalSpeechSynthesizer.selectableSpeechRateRange
                ) {
                    Text("Speech speed")
                } minimumValueLabel: {
                    Image(systemName: "tortoise")
                        .foregroundColor(DS.Colors.textTertiary)
                        .accessibilityHidden(true)
                } maximumValueLabel: {
                    Image(systemName: "hare")
                        .foregroundColor(DS.Colors.textTertiary)
                        .accessibilityHidden(true)
                }
                .labelsHidden()
                .controlSize(.small)
                .tint(DS.Colors.accent)
                .frame(width: Self.speechSpeedSliderWidth)
                .pointerCursor()
                .accessibilityValue(speechSpeedAccessibilityValue)

                SettingsSecondaryButton(
                    title: "Default",
                    isEnabled: localSpeechSynthesizer.userChosenSpeechRate != nil
                ) {
                    localSpeechSynthesizer.resetSpeechRateToSystemDefault()
                }
                .accessibilityLabel("Reset speech speed to default")
            }
        }
    }

    private var speechRateBinding: Binding<Float> {
        Binding(
            get: { localSpeechSynthesizer.speechRate },
            set: { localSpeechSynthesizer.chooseSpeechRate($0) }
        )
    }

    /// VoiceOver reads where the slider sits and how that compares with the
    /// system default, rather than the raw rate number.
    private var speechSpeedAccessibilityValue: String {
        let speechRate = localSpeechSynthesizer.speechRate
        let selectableSpeechRateRange = LocalSpeechSynthesizer.selectableSpeechRateRange
        let sliderPositionPercent = Int((
            (speechRate - selectableSpeechRateRange.lowerBound)
                / (selectableSpeechRateRange.upperBound - selectableSpeechRateRange.lowerBound)
                * 100
        ).rounded())

        let comparisonWithDefault: String
        if speechRate == AVSpeechUtteranceDefaultSpeechRate {
            comparisonWithDefault = "default"
        } else if speechRate < AVSpeechUtteranceDefaultSpeechRate {
            comparisonWithDefault = "slower than default"
        } else {
            comparisonWithDefault = "faster than default"
        }
        return "\(sliderPositionPercent) percent, \(comparisonWithDefault)"
    }

    private var selectedVoiceIdentifierBinding: Binding<String> {
        Binding(
            get: { localSpeechSynthesizer.selectedVoiceOption?.id ?? "" },
            set: { localSpeechSynthesizer.chooseVoice(identifier: $0) }
        )
    }

    /// The installed voices split into Premium, Enhanced and Default, best
    /// first, skipping qualities with no voices installed.
    private var voiceOptionGroupsByQuality: [(title: String, voiceOptions: [LocalSpeechSynthesizer.VoiceOption])] {
        let qualitiesBestFirst: [(quality: AVSpeechSynthesisVoiceQuality, title: String)] = [
            (.premium, "Premium"),
            (.enhanced, "Enhanced"),
            (.default, "Default"),
        ]
        return qualitiesBestFirst.compactMap { qualityAndTitle in
            let voiceOptions = localSpeechSynthesizer.availableVoiceOptions.filter { $0.quality == qualityAndTitle.quality }
            return voiceOptions.isEmpty ? nil : (title: qualityAndTitle.title, voiceOptions: voiceOptions)
        }
    }

    // MARK: - Cursor

    private var cursorSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsToggleRow(
                systemImageName: "cursorarrow",
                title: "Always show cursor",
                isOn: Binding(
                    get: { companionManager.isCursorOverlayEnabled },
                    set: { companionManager.setCursorOverlayEnabled($0) }
                )
            )

            // Covers the menu bar panel too, so a screen share or recording
            // shows none of OpenClicky's floating UI. Not covered: an open
            // pop-up menu (like the agent or model picker) and tooltips are
            // separate system windows that AppKit draws, so they may still
            // appear in a capture while open. Accepted: they're brief and
            // only appear while the user is using them.
            SettingsToggleRow(
                systemImageName: "rectangle.dashed.badge.record",
                title: "Show in screen recordings",
                isOn: Binding(
                    get: { companionManager.isShownInScreenRecordings },
                    set: { companionManager.setShownInScreenRecordings($0) }
                )
            )
        }
    }
}

// MARK: - Tab button

/// One tab in the settings window's tab bar: icon over title. The selected
/// tab has a filled background; others brighten under the pointer.
private struct SettingsTabButton: View {
    let settingsTab: SettingsTab
    let isSelected: Bool
    let selectSettingsTab: () -> Void

    @State private var isHovering = false

    /// Room for the longest tab title at the tab font size.
    private static let tabButtonWidth: CGFloat = 72
    private static let tabButtonHeight: CGFloat = 46

    var body: some View {
        Button(action: selectSettingsTab) {
            VStack(spacing: 3) {
                Image(systemName: settingsTab.systemImageName)
                    .font(.system(size: 15, weight: .medium))
                Text(settingsTab.title)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundColor(tabForegroundColor)
            .frame(width: Self.tabButtonWidth, height: Self.tabButtonHeight)
            .background(
                RoundedRectangle(cornerRadius: DS.CornerRadius.medium, style: .continuous)
                    .fill(tabBackgroundColor)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovering = $0 }
        .pointerCursor()
        .accessibilityLabel(settingsTab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var tabForegroundColor: Color {
        if isSelected { return DS.Colors.textPrimary }
        return isHovering ? DS.Colors.textSecondary : DS.Colors.textTertiary
    }

    private var tabBackgroundColor: Color {
        if isSelected { return DS.Colors.surfaceSelected }
        return isHovering ? DS.Colors.surfaceHover : .clear
    }
}

// MARK: - Rows

private enum SettingsRowLayout {
    /// Lines a hint up with the row title, past the icon column and its
    /// spacing.
    static let hintLeadingInset: CGFloat = 24
}

/// One settings row: icon and title on the left, the control on the right,
/// and an optional one-line hint under it. The icon and title are hidden
/// from VoiceOver because each control carries its own accessibility label,
/// so the row is read once, as the control.
private struct SettingsRow<Control: View>: View {
    let systemImageName: String
    let title: String
    var hintText: String? = nil
    var isHintAFailure = false
    @ViewBuilder let control: () -> Control

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                HStack(spacing: 8) {
                    Image(systemName: systemImageName)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(DS.Colors.textTertiary)
                        .frame(width: 16)

                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                }
                .accessibilityHidden(true)

                Spacer()

                control()
            }

            if let hintText {
                Text(hintText)
                    .font(.system(size: 10))
                    .foregroundColor(isHintAFailure ? DS.Colors.warning : DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, SettingsRowLayout.hintLeadingInset)
            }
        }
        .padding(.vertical, 6)
    }
}

/// A settings row whose control is an on/off switch. The switch keeps the
/// row's title as its (visually hidden) label, so VoiceOver reads it.
private struct SettingsToggleRow: View {
    let systemImageName: String
    let title: String
    let isOn: Binding<Bool>
    var hintText: String? = nil
    var isHintAFailure = false

    var body: some View {
        SettingsRow(
            systemImageName: systemImageName,
            title: title,
            hintText: hintText,
            isHintAFailure: isHintAFailure
        ) {
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .tint(DS.Colors.accent)
                .pointerCursor()
        }
    }
}

/// An outlined capsule button for an action inside a row. The outline
/// brightens under the pointer; when disabled it dims and keeps the arrow
/// cursor, so it doesn't promise a click it won't take.
private struct SettingsSecondaryButton: View {
    let title: String
    let isEnabled: Bool
    let action: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(isEnabled ? DS.Colors.textSecondary : DS.Colors.textTertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .stroke(isEnabled && isHovering ? DS.Colors.textTertiary : DS.Colors.borderSubtle, lineWidth: 0.8)
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .onHover { isHovering = $0 }
        .pointerCursor(isEnabled: isEnabled)
    }
}
