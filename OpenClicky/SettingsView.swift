//
//  SettingsView.swift
//  OpenClicky
//
//  The settings window's content: a tab bar (General, Shortcut, Voice,
//  Cursor) and
//  the selected tab's rows. Each setting lives only here; the menu bar
//  panel keeps status, the agent and model, permissions, and the way in.
//

import AVFoundation
import OpenClickyCore
import SwiftUI

enum SettingsTab: CaseIterable, Identifiable {
    case general
    case shortcut
    case voice
    case cursor

    var id: Self { self }

    var title: String {
        switch self {
        case .general: return "General"
        case .shortcut: return "Shortcut"
        case .voice: return "Voice"
        case .cursor: return "Cursor"
        }
    }

    var systemImageName: String {
        switch self {
        case .general: return "gearshape"
        case .shortcut: return "keyboard"
        case .voice: return "speaker.wave.2"
        case .cursor: return "cursorarrow"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var companionManager: CompanionManager
    /// The selected tab, kept by SettingsWindowController so it can tell when
    /// the Voice tab (and its microphone level meter) is on screen.
    @ObservedObject var settingsWindowState: SettingsWindowState
    /// Refreshed by SettingsWindowController each time the window opens or
    /// becomes key; this view is created once and kept between openings.
    @ObservedObject var launchAtLoginManager: LaunchAtLoginManager
    @ObservedObject var localSpeechSynthesizer: LocalSpeechSynthesizer
    /// Passed on to the Microphone and Speaker rows, which observe them
    /// themselves so the level meter's updates redraw only that row.
    let audioDeviceCatalog: AudioDeviceCatalog
    let buddyDictationManager: BuddyDictationManager
    @ObservedObject var globalPushToTalkShortcutMonitor: GlobalPushToTalkShortcutMonitor
    /// Owned by SettingsWindowController, which cancels a recording when the
    /// window closes or stops being key.
    @ObservedObject var pushToTalkShortcutRecorder: PushToTalkShortcutRecorder
    /// Replays the onboarding tour; the window controller also closes this
    /// window so the tour isn't hidden behind it.
    let replayOnboarding: () -> Void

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
                    isSelected: settingsTab == settingsWindowState.selectedSettingsTab
                ) {
                    settingsWindowState.selectedSettingsTab = settingsTab
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var selectedSettingsTabContent: some View {
        switch settingsWindowState.selectedSettingsTab {
        case .general:
            generalSettingsTab
        case .shortcut:
            shortcutSettingsTab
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

    // MARK: - Shortcut

    /// The push-to-talk shortcut, a Record button that captures a new one
    /// (Cancel while recording) and Default, which goes back to ⌃⌥. The hint
    /// line says how to record, or why a shortcut was refused or isn't
    /// being listened for.
    private var shortcutSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsRow(
                systemImageName: "keyboard",
                title: "Push to talk",
                hintText: shortcutHintText,
                isHintAFailure: !pushToTalkShortcutRecorder.isRecording
            ) {
                HStack(spacing: 8) {
                    PushToTalkShortcutField(
                        pushToTalkShortcut: globalPushToTalkShortcutMonitor.pushToTalkShortcut,
                        isRecording: pushToTalkShortcutRecorder.isRecording,
                        heldModifierKeysWhileRecording: pushToTalkShortcutRecorder.heldModifierKeysWhileRecording
                    )

                    SettingsSecondaryButton(
                        title: pushToTalkShortcutRecorder.isRecording ? "Cancel" : "Record",
                        isEnabled: true
                    ) {
                        if pushToTalkShortcutRecorder.isRecording {
                            pushToTalkShortcutRecorder.cancelRecording()
                        } else {
                            pushToTalkShortcutRecorder.startRecording()
                        }
                    }
                    .accessibilityLabel(pushToTalkShortcutRecorder.isRecording ? "Cancel recording" : "Record a new push-to-talk shortcut")

                    SettingsSecondaryButton(
                        title: "Default",
                        isEnabled: globalPushToTalkShortcutMonitor.pushToTalkShortcut != .defaultShortcut
                    ) {
                        pushToTalkShortcutRecorder.resetToDefaultShortcut()
                    }
                    .accessibilityLabel("Reset push-to-talk shortcut to default")
                }
            }
        }
        // Leaving the tab ends a recording, so the old shortcut isn't left
        // switched off with nothing on screen saying so.
        .onDisappear {
            pushToTalkShortcutRecorder.cancelRecording()
        }
    }

    private var shortcutHintText: String? {
        if pushToTalkShortcutRecorder.isRecording {
            return "Press a key with modifiers, or hold modifiers and let go. Esc cancels."
        }
        return pushToTalkShortcutRecorder.lastRejectionExplanation
            ?? globalPushToTalkShortcutMonitor.listeningFailureExplanation
    }

    // MARK: - Voice

    /// What hears the user and what answers them: the microphone (with its live
    /// level), the speaker, the voice and its speed, then captions of what it
    /// says. Device rows live here rather than in a tab of their own because
    /// they are about speech in and out, and the tab stays short enough to
    /// need no scrolling.
    private var voiceSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            MicrophoneSettingsRow(
                audioDeviceCatalog: audioDeviceCatalog,
                buddyDictationManager: buddyDictationManager,
                hasMicrophonePermission: companionManager.hasMicrophonePermission
            )

            SpeakerSettingsRow(
                audioDeviceCatalog: audioDeviceCatalog,
                localSpeechSynthesizer: localSpeechSynthesizer
            )

            SettingsRow(systemImageName: "person.wave.2", title: "Voice") {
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

            SettingsToggleRow(
                systemImageName: "captions.bubble",
                title: "Captions",
                isOn: Binding(
                    get: { companionManager.isCaptionsEnabled },
                    set: { companionManager.setCaptionsEnabled($0) }
                )
            )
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

// MARK: - Audio devices

/// The Microphone row: the live level of the chosen microphone beside a menu of
/// "System default (<device>)" and every connected microphone. The hint says
/// why the level isn't showing, or that a saved microphone isn't connected
/// (the system default is used until it comes back or another is picked).
private struct MicrophoneSettingsRow: View {
    @ObservedObject var audioDeviceCatalog: AudioDeviceCatalog
    @ObservedObject var buddyDictationManager: BuddyDictationManager
    let hasMicrophonePermission: Bool

    var body: some View {
        SettingsRow(
            systemImageName: "mic",
            title: "Microphone",
            hintText: hint?.text,
            isHintAFailure: hint?.isFailure ?? false
        ) {
            HStack(spacing: 10) {
                MicrophoneLevelMeter(audioLevel: buddyDictationManager.microphoneLevelMeterAudioLevel)

                AudioDeviceMenu(
                    accessibilityLabel: "Microphone",
                    connectedDevices: audioDeviceCatalog.connectedMicrophones,
                    systemDefaultDevice: audioDeviceCatalog.systemDefaultMicrophone,
                    savedChoice: audioDeviceCatalog.savedMicrophoneChoice,
                    resolution: audioDeviceCatalog.microphoneResolution,
                    chooseDevice: audioDeviceCatalog.chooseMicrophone
                )
            }
        }
    }

    /// The one hint shown, most important first. Missing permission is a
    /// next step rather than a failure, so it keeps the plain hint colour.
    private var hint: (text: String, isFailure: Bool)? {
        if let deviceListFailureExplanation = audioDeviceCatalog.deviceListFailureExplanation {
            return (text: deviceListFailureExplanation, isFailure: true)
        }
        if let disconnectedSavedDeviceName = audioDeviceCatalog.microphoneResolution.disconnectedSavedDeviceName {
            return (text: "\(disconnectedSavedDeviceName) isn't connected", isFailure: true)
        }
        if !hasMicrophonePermission {
            return (text: "Allow the microphone in the menu bar panel to see its level", isFailure: false)
        }
        if let microphoneLevelMeterFailureExplanation = buddyDictationManager.microphoneLevelMeterFailureExplanation {
            return (text: microphoneLevelMeterFailureExplanation, isFailure: true)
        }
        return nil
    }
}

/// The Speaker row: a menu of "System default (<device>)" and every connected
/// speaker. The hint says that a saved speaker isn't connected, or why speech
/// last failed to play.
private struct SpeakerSettingsRow: View {
    @ObservedObject var audioDeviceCatalog: AudioDeviceCatalog
    @ObservedObject var localSpeechSynthesizer: LocalSpeechSynthesizer

    var body: some View {
        SettingsRow(
            systemImageName: "speaker.wave.2",
            title: "Speaker",
            hintText: hintText,
            isHintAFailure: hintText != nil
        ) {
            AudioDeviceMenu(
                accessibilityLabel: "Speaker",
                connectedDevices: audioDeviceCatalog.connectedSpeakers,
                systemDefaultDevice: audioDeviceCatalog.systemDefaultSpeaker,
                savedChoice: audioDeviceCatalog.savedSpeakerChoice,
                resolution: audioDeviceCatalog.speakerResolution,
                chooseDevice: audioDeviceCatalog.chooseSpeaker
            )
        }
    }

    private var hintText: String? {
        if let disconnectedSavedDeviceName = audioDeviceCatalog.speakerResolution.disconnectedSavedDeviceName {
            return "\(disconnectedSavedDeviceName) isn't connected"
        }
        return localSpeechSynthesizer.speechPlaybackFailureExplanation
    }
}

/// A device menu: "System default (<current default>)" first, then each
/// connected device by name. Its label names the device in use, so while a
/// saved device is away it reads "System default (…)", which is what plays or
/// records.
private struct AudioDeviceMenu: View {
    /// About half the settings row (420 pt of content less 16 pt padding each
    /// side): leaves room on the Microphone row for its icon and title, the
    /// level meter and their spacing, so a long device name is cut short
    /// instead of widening the window. The items in the menu show full names.
    private static let maximumWidth: CGFloat = 200

    let accessibilityLabel: String
    let connectedDevices: [AudioDevice]
    let systemDefaultDevice: AudioDevice?
    let savedChoice: SavedAudioDeviceChoice?
    let resolution: AudioDeviceResolution
    let chooseDevice: (AudioDevice?) -> Void

    var body: some View {
        PanelMenu(selectedOptionDisplayName: selectedOptionDisplayName, maximumWidth: Self.maximumWidth) {
            Picker(accessibilityLabel, selection: selectedDeviceUniqueIdentifierBinding) {
                Section {
                    Text(systemDefaultOptionTitle).tag(String?.none)
                }
                Section {
                    ForEach(connectedDevices) { connectedDevice in
                        Text(connectedDevice.name).tag(String?.some(connectedDevice.uniqueIdentifier))
                    }
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(selectedOptionDisplayName)
    }

    private var systemDefaultOptionTitle: String {
        guard let systemDefaultDevice else { return "System default" }
        return "System default (\(systemDefaultDevice.name))"
    }

    private var selectedOptionDisplayName: String {
        guard !resolution.isUsingSystemDefault, let deviceToUse = resolution.deviceToUse else {
            return systemDefaultOptionTitle
        }
        return deviceToUse.name
    }

    /// The saved device's identifier, or nil for System default. A saved device
    /// that isn't connected has no item, so none is ticked until it returns.
    private var selectedDeviceUniqueIdentifierBinding: Binding<String?> {
        Binding(
            get: { savedChoice?.uniqueIdentifier },
            set: { chosenUniqueIdentifier in
                let chosenDevice = connectedDevices.first { $0.uniqueIdentifier == chosenUniqueIdentifier }
                chooseDevice(chosenDevice)
            }
        )
    }
}

/// A small horizontal bar showing the microphone's live level. It only
/// displays, so it keeps the arrow cursor and has no hover state.
private struct MicrophoneLevelMeter: View {
    let audioLevel: CGFloat

    /// Long enough for the level to read at a glance, short enough to leave
    /// the device menu its full width on the row.
    private static let meterWidth: CGFloat = 56
    /// A thin bar that stays inside the row's text height, so showing the
    /// meter doesn't change the row's height.
    private static let meterHeight: CGFloat = 4

    var body: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(DS.Colors.surfaceSelected)
            Capsule()
                .fill(DS.Colors.accent)
                .frame(width: Self.meterWidth * min(max(audioLevel, 0), 1))
        }
        .frame(width: Self.meterWidth, height: Self.meterHeight)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int((min(max(audioLevel, 0), 1) * 100).rounded())) percent")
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

// MARK: - Shortcut field

/// The push-to-talk shortcut as macOS draws it (⌃⌥, ⇧⌘Space). While
/// recording it shows the modifiers held so far, outlined in the accent
/// colour. It only displays: the Record button beside it is the control, so
/// it keeps the arrow cursor and has no hover state.
private struct PushToTalkShortcutField: View {
    let pushToTalkShortcut: PushToTalkShortcut
    let isRecording: Bool
    let heldModifierKeysWhileRecording: Set<PushToTalkModifierKey>

    /// Fits the longest common shortcuts (four modifiers and a key name like
    /// "Space") without the row changing width as keys are pressed.
    private static let fieldMinimumWidth: CGFloat = 96

    var body: some View {
        Text(fieldText)
            .font(.system(size: 12, weight: .semibold))
            .foregroundColor(isShowingPlaceholder ? DS.Colors.textTertiary : DS.Colors.textPrimary)
            .lineLimit(1)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .frame(minWidth: Self.fieldMinimumWidth)
            .background(
                RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                    .fill(DS.Colors.surfaceSelected)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                    .stroke(isRecording ? DS.Colors.accent : DS.Colors.borderSubtle, lineWidth: 1)
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Push-to-talk shortcut")
            .accessibilityValue(accessibilityValueText)
    }

    private var heldModifiersShortcut: PushToTalkShortcut {
        PushToTalkShortcut(modifierKeys: heldModifierKeysWhileRecording, keyCode: nil)
    }

    private var isShowingPlaceholder: Bool {
        isRecording && heldModifierKeysWhileRecording.isEmpty
    }

    private var fieldText: String {
        if isShowingPlaceholder { return "Press keys" }
        if isRecording { return heldModifiersShortcut.displayTextForCurrentKeyboardLayout }
        return pushToTalkShortcut.displayTextForCurrentKeyboardLayout
    }

    private var accessibilityValueText: String {
        if isShowingPlaceholder { return "Recording, press keys" }
        if isRecording { return "Recording, \(heldModifiersShortcut.spokenTextForCurrentKeyboardLayout)" }
        return pushToTalkShortcut.spokenTextForCurrentKeyboardLayout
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
