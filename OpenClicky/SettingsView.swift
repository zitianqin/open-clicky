//
//  SettingsView.swift
//  OpenClicky
//
//  The settings window's content: a tab bar (General, Shortcut, Voice,
//  Cursor, Context, Jobs, Routines, Skills, Connectors, Browser) and the
//  selected tab's rows. Each setting lives only here; the menu bar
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
    case context
    case jobs
    case routines
    case skills
    case connectors
    case browser

    var id: Self { self }

    var title: String {
        switch self {
        case .general: return "General"
        case .shortcut: return "Shortcut"
        case .voice: return "Voice"
        case .cursor: return "Cursor"
        case .context: return "Context"
        case .jobs: return "Jobs"
        case .routines: return "Routines"
        case .skills: return "Skills"
        case .connectors: return "Connectors"
        case .browser: return "Browser"
        }
    }

    var systemImageName: String {
        switch self {
        case .general: return "gearshape"
        case .shortcut: return "keyboard"
        case .voice: return "speaker.wave.2"
        case .cursor: return "cursorarrow"
        case .context: return "text.viewfinder"
        case .jobs: return "briefcase"
        case .routines: return "clock.arrow.circlepath"
        case .skills: return "puzzlepiece.extension"
        case .connectors: return "point.3.connected.trianglepath.dotted"
        case .browser: return "globe"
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
    /// Sparkle's updater: the automatic-checks switch reads and writes
    /// Sparkle's own setting.
    @ObservedObject var appUpdater: AppUpdater
    @ObservedObject var localSpeechSynthesizer: LocalSpeechSynthesizer
    /// Passed on to the Microphone and Speaker rows, which observe them
    /// themselves so the level meter's updates redraw only that row.
    let audioDeviceCatalog: AudioDeviceCatalog
    /// Passed on to the Language and Custom words rows, which observe it
    /// themselves.
    let speechRecognitionSettings: SpeechRecognitionSettings
    let buddyDictationManager: BuddyDictationManager
    @ObservedObject var globalShortcutMonitor: GlobalShortcutMonitor
    /// Owned by SettingsWindowController, which cancels a recording when the
    /// window closes or stops being key.
    @ObservedObject var shortcutRecorder: ShortcutRecorder
    /// Passed on to the Skills tab, which observes it itself.
    let skillsSettings: SkillsSettings
    /// Passed on to the Connectors tab, which observes it itself.
    let connectorsSettings: ConnectorsSettings
    /// Replays the onboarding tour; the window controller also closes this
    /// window so the tour isn't hidden behind it.
    let replayOnboarding: () -> Void

    /// The narrowest the tab content gets, enough for the longest row (a voice
    /// name with its region) to sit on one line beside its label. The window is
    /// wider when the tab bar is: the bar is laid out at its own width and
    /// measured, so a new or longer tab never overflows.
    private static let minimumTabContentWidth: CGFloat = 420
    /// Space around the tab content, and on either side of the tab bar so the
    /// bar lines up with it.
    private static let settingsContentPadding: CGFloat = 16

    /// The tab bar's own width, as last laid out; nil until the first layout.
    @State private var measuredTabBarWidth: CGFloat?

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
                .padding(Self.settingsContentPadding)
        }
        .frame(width: max(measuredTabBarWidth ?? 0, Self.minimumTabContentWidth) + 2 * Self.settingsContentPadding)
        // Report the content's own height, so the window re-fits when the
        // tab changes or a hint line appears.
        .fixedSize(horizontal: false, vertical: true)
        .background(DS.Colors.background)
    }

    // MARK: - Tabs

    private var settingsTabBar: some View {
        HStack(spacing: SettingsTabButton.tabButtonSpacing) {
            ForEach(SettingsTab.allCases) { settingsTab in
                SettingsTabButton(
                    settingsTab: settingsTab,
                    isSelected: settingsTab == settingsWindowState.selectedSettingsTab
                ) {
                    settingsWindowState.selectedSettingsTab = settingsTab
                }
            }
        }
        // Laid out at its own width whatever the window offers, and measured, so
        // the window's width follows the tabs.
        .fixedSize()
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.size.width
        } action: { tabBarWidth in
            measuredTabBarWidth = tabBarWidth
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Self.settingsContentPadding)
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
        case .context:
            ContextSettingsTab(
                calendarAccessState: companionManager.calendarAccessState,
                calendarInChatSettings: companionManager.calendarInChatSettings,
                meetingHeadsUpSettings: companionManager.meetingHeadsUpSettings
            )
        case .jobs:
            jobsSettingsTab
        case .routines:
            RoutinesSettingsTab(
                jobsModel: companionManager.jobsModel,
                settingsWindowState: settingsWindowState,
                runRoutineNow: { routineID in companionManager.runRoutineNow(routineID) }
            )
        case .skills:
            SkillsSettingsTab(skillsSettings: skillsSettings)
        case .connectors:
            ConnectorsSettingsTab(connectorsSettings: connectorsSettings, macAppsConnectorSettings: companionManager.macAppsConnectorSettings, jobsModel: companionManager.jobsModel)
        case .browser:
            BrowserSettingsTab(
                browserSettings: companionManager.browserSettings,
                macAppsConnectorSettings: companionManager.macAppsConnectorSettings,
                browserBrokerController: companionManager.browserBrokerController,
                jobsModel: companionManager.jobsModel
            )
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

            if AppUpdater.canUpdateThisBuild {
                SettingsToggleRow(
                    systemImageName: "arrow.triangle.2.circlepath",
                    title: "Check for updates automatically",
                    isOn: Binding(
                        get: { appUpdater.automaticallyChecksForUpdates },
                        set: { appUpdater.setAutomaticallyChecksForUpdates($0) }
                    )
                )

                checkForUpdatesRow
            } else {
                updatesOffInDevelopmentBuildsRow
            }

            onboardingTourRow
        }
    }

    /// Instead of the switch and Check for Updates in a build that can't
    /// update itself (see AppUpdater).
    private var updatesOffInDevelopmentBuildsRow: some View {
        let updatesOffText = "Updates are off in development builds."
        return SettingsRow(
            systemImageName: "arrow.triangle.2.circlepath",
            title: updatesOffText
        ) {
            EmptyView()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(updatesOffText)
    }

    /// The installed version, with the way to check for a newer one now.
    private var checkForUpdatesRow: some View {
        let installedVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        return SettingsRow(
            systemImageName: "info.circle",
            title: "Version \(installedVersion)"
        ) {
            SettingsSecondaryButton(title: "Check for Updates…", isEnabled: true) {
                appUpdater.checkForUpdates()
            }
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

    /// One row per shortcut purpose: push to talk, dictation, then Open
    /// Message. Each has its shortcut, a Record button that captures a new
    /// one (Cancel while recording) and a reset button: Default goes back to
    /// ⌃⌥ for push to talk, Clear turns dictation or Open Message off. The hint line says how to record, or
    /// why a shortcut was refused or isn't being listened for.
    private var shortcutSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(ShortcutPurpose.allCases, id: \.self) { shortcutPurpose in
                shortcutSettingsRow(for: shortcutPurpose)
            }
        }
        // Leaving the tab ends a recording, so the old shortcuts aren't left
        // switched off with nothing on screen saying so.
        .onDisappear {
            shortcutRecorder.cancelRecording()
        }
    }

    private func shortcutSettingsRow(for shortcutPurpose: ShortcutPurpose) -> some View {
        let isRecordingThisPurpose = shortcutRecorder.recordingPurpose == shortcutPurpose
        let boundShortcut = globalShortcutMonitor.shortcutsByPurpose[shortcutPurpose]
        let hintText = shortcutHintText(for: shortcutPurpose)
        return SettingsRow(
            systemImageName: shortcutPurpose.settingsSystemImageName,
            title: shortcutPurpose.settingsTitle,
            hintText: hintText.text,
            isHintAFailure: hintText.isFailure
        ) {
            HStack(spacing: 8) {
                ShortcutField(
                    shortcut: boundShortcut,
                    shortcutPurpose: shortcutPurpose,
                    isRecording: isRecordingThisPurpose,
                    heldModifierKeysWhileRecording: shortcutRecorder.heldModifierKeysWhileRecording
                )

                SettingsSecondaryButton(
                    title: isRecordingThisPurpose ? "Cancel" : "Record",
                    isEnabled: true
                ) {
                    if isRecordingThisPurpose {
                        shortcutRecorder.cancelRecording()
                    } else {
                        shortcutRecorder.startRecording(for: shortcutPurpose)
                    }
                }
                .accessibilityLabel(isRecordingThisPurpose ? "Cancel recording" : "Record a new \(shortcutPurpose.displayName) shortcut")

                SettingsSecondaryButton(
                    title: shortcutPurpose.defaultShortcut == nil ? "Clear" : "Default",
                    isEnabled: boundShortcut != shortcutPurpose.defaultShortcut
                ) {
                    shortcutRecorder.resetShortcutToDefault(for: shortcutPurpose)
                }
                .accessibilityLabel(
                    shortcutPurpose.defaultShortcut == nil
                        ? "Turn off the \(shortcutPurpose.displayName) shortcut"
                        : "Reset the \(shortcutPurpose.displayName) shortcut to default"
                )
            }
        }
    }

    /// How to record while recording; otherwise why the last change was
    /// refused or the shortcut isn't being listened for; otherwise, for
    /// dictation, what its shortcut does, since "Dictate" alone doesn't say
    /// where the words go.
    private func shortcutHintText(for shortcutPurpose: ShortcutPurpose) -> (text: String?, isFailure: Bool) {
        if shortcutRecorder.recordingPurpose == shortcutPurpose {
            return ("Press a key with modifiers, or hold modifiers and let go. Esc cancels.", false)
        }
        if let failureExplanation = shortcutRecorder.lastRejectionExplanationsByPurpose[shortcutPurpose]
            ?? globalShortcutMonitor.listeningFailureExplanationsByPurpose[shortcutPurpose] {
            return (failureExplanation, true)
        }
        switch shortcutPurpose {
        case .pushToTalk, .openMessage:
            return (nil, false)
        case .dictation:
            return ("Hold it and speak to type into the focused field.", false)
        }
    }

    // MARK: - Voice

    /// What hears the user and what answers them: the microphone (with its live
    /// level), the language it listens in and the custom words it listens
    /// for, then the speaker, the voice (offered for that language) and its
    /// speed, then captions of what it says, staying quiet during calls, and
    /// job sounds and spoken job updates. Device rows live here rather
    /// than in a tab of their own because they are about speech in and out.
    /// The Language row sits above Voice because the voice list follows it.
    private var voiceSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            MicrophoneSettingsRow(
                audioDeviceCatalog: audioDeviceCatalog,
                buddyDictationManager: buddyDictationManager,
                hasMicrophonePermission: companionManager.hasMicrophonePermission
            )

            ListeningLanguageSettingsRow(speechRecognitionSettings: speechRecognitionSettings)

            CustomWordsSettingsRow(speechRecognitionSettings: speechRecognitionSettings)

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

            QuietDuringCallsSettingsRow(
                answerSpeechRouter: companionManager.answerSpeechRouter,
                microphoneUseMonitor: companionManager.microphoneUseMonitor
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

    // MARK: - Jobs

    /// Background jobs: what a new job may do without asking, and what
    /// OpenClicky plays and says as jobs change.
    private var jobsSettingsTab: some View {
        VStack(alignment: .leading, spacing: 2) {
            JobAutonomySettingsRow(jobsModel: companionManager.jobsModel)

            JobAnnouncementSettingsRows(jobAnnouncer: companionManager.jobAnnouncer)
        }
    }
}

/// The Autonomy row: how a new job treats what its agent must ask the user
/// for (web searches and fetches); a job keeps the level it started with.
/// Its own view so it re-renders when the
/// jobs model changes (SettingsView observes CompanionManager, which doesn't
/// republish it).
private struct JobAutonomySettingsRow: View {
    @ObservedObject var jobsModel: JobsModel

    var body: some View {
        let selectedAutonomyLevel = jobsModel.autonomyLevelForNewJobs
        SettingsRow(
            systemImageName: "hand.raised",
            title: "Autonomy",
            // "For new jobs": a running job keeps the level it started with.
            hintText: "For new jobs. \(selectedAutonomyLevel.settingsMeaning)"
        ) {
            PanelMenu(selectedOptionDisplayName: selectedAutonomyLevel.settingsDisplayName) {
                Picker("Autonomy", selection: Binding(
                    get: { jobsModel.autonomyLevelForNewJobs },
                    set: { jobsModel.setAutonomyLevelForNewJobs($0) }
                )) {
                    ForEach(JobAutonomyLevel.levelsForChatJobs, id: \.self) { autonomyLevel in
                        Text(autonomyLevel.settingsDisplayName).tag(autonomyLevel)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }
            .accessibilityLabel("Autonomy")
            .accessibilityValue(selectedAutonomyLevel.settingsDisplayName)
            .accessibilityHint(selectedAutonomyLevel.settingsMeaning)
        }
    }
}

extension JobAutonomyLevel {
    /// The level's name in Settings › Jobs › Autonomy and in Settings ›
    /// Routines (row and editor), one name per level wherever it's shown.
    var settingsDisplayName: String {
        switch self {
        case .askEachTime: return "Ask me each time"
        case .denyAndCarryOn: return "Deny and carry on"
        // Routines only: never offered in the Jobs tab (`levelsForChatJobs`).
        case .searchWithoutAsking: return "Search without asking"
        }
    }

    /// What a job at the level may do on the web, under its name in both
    /// tabs: the names don't say which requests they cover. One verb for
    /// pages throughout: fetch.
    var settingsMeaning: String {
        switch self {
        case .askEachTime: return "Asks you before each web search or fetch."
        case .denyAndCarryOn: return "Can't search or fetch the web, and carries on without it."
        case .searchWithoutAsking: return "Searches the web without asking, and can't fetch pages."
        }
    }
}

// MARK: - Skills

/// Settings › Skills: the skills folder, then every skill in the library,
/// each with its source, description and an on/off switch (off until the
/// user turns it on), then the folders that can't be used, each with why.
/// New jobs get a copy of the skills that are on. Its own view so it
/// re-renders when the skills change (SettingsView observes
/// CompanionManager, which doesn't republish them).
private struct SkillsSettingsTab: View {
    @ObservedObject var skillsSettings: SkillsSettings

    /// About six skill rows before the list scrolls, so a large library
    /// can't grow the window past the bottom of a 13" screen.
    private static let skillListMaximumHeight: CGFloat = 380

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            SettingsRow(
                systemImageName: "folder",
                title: "Your skills folder",
                hintText: skillsSettings.openSkillsFolderFailureDescription,
                isHintAFailure: true
            ) {
                SettingsSecondaryButton(title: "Open", isEnabled: true) {
                    skillsSettings.openUserSkillsFolder()
                }
                .accessibilityLabel("Open skills folder")
            }

            if let skillLibrary = skillsSettings.skillLibrary, !(skillLibrary.skills.isEmpty && skillLibrary.problems.isEmpty) {
                Divider()
                    .background(DS.Colors.borderSubtle)
                    .padding(.vertical, 4)

                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(skillLibrary.skills, id: \.folderURL) { librarySkill in
                            SkillSettingsRow(
                                title: librarySkill.name,
                                sourceText: Self.sourceText(for: librarySkill.source),
                                detailText: librarySkill.manifest.description,
                                isDetailAProblem: false,
                                isOn: Binding(
                                    get: { skillsSettings.isSkillEnabled(librarySkill) },
                                    set: { skillsSettings.setSkill(librarySkill, enabled: $0) }
                                )
                            )
                        }
                        // A folder's name and the reason (which can quote a
                        // name from SKILL.md) are the user's text, not checked
                        // like a usable skill's: hidden characters are shown
                        // as \u{…} the way an approval card shows them.
                        ForEach(skillLibrary.problems, id: \.folderURL) { skillLibraryProblem in
                            SkillSettingsRow(
                                title: JobApprovalCardText.showingInvisibleScalars(in: skillLibraryProblem.folderURL.lastPathComponent),
                                sourceText: Self.sourceText(forProblemFolderURL: skillLibraryProblem.folderURL),
                                detailText: JobApprovalCardText.showingInvisibleScalars(in: skillLibraryProblem.reason.description),
                                isDetailAProblem: true,
                                isOn: nil
                            )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                // As tall as the rows, up to the cap, from the first layout
                // pass (the same order as the custom words' chips).
                .frame(maxHeight: Self.skillListMaximumHeight)
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// "Hermes Agent · MIT" for a bundled skill, "Yours" for one in the
    /// user's folder.
    private static func sourceText(for skillSource: SkillSource) -> String {
        switch skillSource {
        case .bundled(let skillProvider):
            return "\(skillProvider.displayName) · \(skillProvider.license)"
        case .user:
            return "Yours"
        }
    }

    /// A folder that can't be used has no source of its own, so it's named
    /// by where it is: inside the user's skills folder, or shipped with the
    /// app.
    private static func sourceText(forProblemFolderURL problemFolderURL: URL) -> String {
        let userSkillsFolderPathComponents = SkillLibrary.userSkillsFolderURL.standardizedFileURL.pathComponents
        let isInUserSkillsFolder = problemFolderURL.standardizedFileURL.pathComponents.starts(with: userSkillsFolderPathComponents)
        return isInUserSkillsFolder ? "Yours" : "Bundled"
    }
}

/// One skill (or folder that can't be used) in the Skills tab: its name and
/// source over its description (or why it can't be used, in the warning
/// colour), and a switch. A folder that can't be used has no switch to
/// press: it shows a disabled one, off, so the row still lines up and reads
/// as something that can't be turned on.
private struct SkillSettingsRow: View {
    let title: String
    let sourceText: String
    let detailText: String
    let isDetailAProblem: Bool
    /// Nil for a folder that can't be used.
    let isOn: Binding<Bool>?

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(DS.Colors.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(sourceText)
                        .font(.system(size: 10))
                        .foregroundColor(DS.Colors.textTertiary)
                        .lineLimit(1)
                }
                Text(detailText)
                    .font(.system(size: 11))
                    .foregroundColor(isDetailAProblem ? DS.Colors.warning : DS.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)

            Spacer(minLength: 0)

            Toggle(title, isOn: isOn ?? .constant(false))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
                .tint(DS.Colors.accent)
                .disabled(isOn == nil)
                .pointerCursor(isEnabled: isOn != nil)
                .accessibilityHint(isOn == nil ? detailText : "")
        }
        .padding(.vertical, 6)
    }
}

// MARK: - Listening

/// The Language row: a menu of "System default (<system language>)" and every
/// language this Mac can recognise on-device. Under it, a reason when a saved
/// language isn't on-device any more, and one link to System Settings ›
/// Keyboard: a warning when push-to-talk can't transcribe at all, otherwise
/// where to add languages (the menu lists only downloaded ones, which it
/// can't say itself).
private struct ListeningLanguageSettingsRow: View {
    @ObservedObject var speechRecognitionSettings: SpeechRecognitionSettings

    /// The same cap as the device menus, so a long language name is cut short
    /// instead of widening the window.
    private static let maximumWidth: CGFloat = 200

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                systemImageName: "globe",
                title: "Language",
                hintText: unavailableSavedLanguageHintText,
                isHintAFailure: true
            ) {
                PanelMenu(selectedOptionDisplayName: selectedOptionDisplayName, maximumWidth: Self.maximumWidth) {
                    Picker("Language", selection: savedListeningLocaleIdentifierBinding) {
                        Section {
                            Text(systemDefaultOptionTitle).tag(String?.none)
                        }
                        Section {
                            ForEach(speechRecognitionSettings.onDeviceListeningLanguageOptions) { listeningLanguageOption in
                                Text(listeningLanguageOption.displayName).tag(String?.some(listeningLanguageOption.localeIdentifier))
                            }
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .accessibilityLabel("Language")
                .accessibilityValue(selectedOptionDisplayName)
            }

            PanelLinkButton(
                title: speechRecognitionSettings.isOnDeviceRecognitionAvailable
                    ? "Add languages in Dictation settings"
                    : "Turn on Dictation and download your language in System Settings",
                color: speechRecognitionSettings.isOnDeviceRecognitionAvailable ? DS.Colors.blue400 : DS.Colors.warning
            ) {
                if let dictationSystemSettingsURL = SpeechRecognitionSettings.dictationSystemSettingsURL {
                    NSWorkspace.shared.open(dictationSystemSettingsURL)
                }
            }
            .padding(.leading, SettingsRowLayout.hintLeadingInset)
            .padding(.bottom, 4)
        }
    }

    private var systemDefaultOptionTitle: String {
        guard let systemLanguageDisplayName = speechRecognitionSettings.systemLanguageDisplayName else { return "System default" }
        return "System default (\(systemLanguageDisplayName))"
    }

    private var selectedOptionDisplayName: String {
        guard let chosenLocaleIdentifierToUse = speechRecognitionSettings.listeningLocaleResolution.chosenLocaleIdentifierToUse else {
            return systemDefaultOptionTitle
        }
        return Locale.current.localizedString(forIdentifier: chosenLocaleIdentifierToUse) ?? chosenLocaleIdentifierToUse
    }

    private var unavailableSavedLanguageHintText: String? {
        guard let unavailableSavedListeningLanguageDisplayName = speechRecognitionSettings.unavailableSavedListeningLanguageDisplayName else { return nil }
        return "\(unavailableSavedListeningLanguageDisplayName) isn't downloaded for Dictation, so System default is used"
    }

    /// The saved language's identifier, or nil for System default. A saved
    /// language that isn't on-device has no item, so none is ticked until it
    /// is downloaded again or another is picked.
    private var savedListeningLocaleIdentifierBinding: Binding<String?> {
        Binding(
            get: { speechRecognitionSettings.savedListeningLocaleIdentifier },
            set: { speechRecognitionSettings.chooseListeningLocale(identifier: $0) }
        )
    }
}

/// The Custom words row: a field and Add button, then the words as removable
/// chips. Return in the field adds too. The hint appears only when the list is
/// full, to say why Add is disabled.
private struct CustomWordsSettingsRow: View {
    @ObservedObject var speechRecognitionSettings: SpeechRecognitionSettings

    @State private var newCustomWordText = ""

    /// Room for a typical name or term without crowding the row's title.
    private static let newCustomWordFieldWidth: CGFloat = 150

    private static let customWordChipSpacing: CGFloat = 6

    /// Lines of chips shown before they scroll. Up to 92 words would
    /// otherwise grow the window past the bottom of a 13" screen.
    private static let visibleCustomWordChipLineCount = 4

    private static let customWordChipsMaximumHeight = CGFloat(visibleCustomWordChipLineCount) * CustomWordChip.chipHeight
        + CGFloat(visibleCustomWordChipLineCount - 1) * customWordChipSpacing

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingsRow(
                systemImageName: "character.book.closed",
                title: "Custom words",
                hintText: isCustomWordListFull ? "Up to \(SpeechRecognitionVocabulary.maximumCustomWordCount) words" : nil
            ) {
                HStack(spacing: 8) {
                    TextField("Add a name or term", text: $newCustomWordText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundColor(DS.Colors.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .frame(width: Self.newCustomWordFieldWidth)
                        .background(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                                .fill(DS.Colors.surfaceSelected)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: DS.CornerRadius.small, style: .continuous)
                                .stroke(DS.Colors.borderSubtle, lineWidth: 1)
                        )
                        .onSubmit(addTypedCustomWord)
                        .disabled(isCustomWordListFull)
                        .accessibilityLabel("New custom word")

                    SettingsSecondaryButton(
                        title: "Add",
                        isEnabled: speechRecognitionSettings.canAddCustomWord(newCustomWordText)
                    ) {
                        addTypedCustomWord()
                    }
                    .accessibilityLabel("Add custom word")
                }
            }

            if !speechRecognitionSettings.customWords.isEmpty {
                ScrollView(.vertical) {
                    WrappingHorizontalLayout(
                        horizontalSpacing: Self.customWordChipSpacing,
                        verticalSpacing: Self.customWordChipSpacing
                    ) {
                        ForEach(speechRecognitionSettings.customWords, id: \.self) { customWord in
                            CustomWordChip(customWord: customWord) {
                                speechRecognitionSettings.removeCustomWord(customWord)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)
                // The scroll view's ideal height is its content's, so asking
                // for that ideal (fixedSize) under the cap makes it exactly
                // as tall as the chips, up to four lines, from the first
                // layout pass: no measuring, no resize. The other order
                // (fixedSize inside the cap) was measured to overflow the
                // cap instead of scrolling.
                .frame(maxHeight: Self.customWordChipsMaximumHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, SettingsRowLayout.hintLeadingInset)
                .padding(.bottom, 6)
            }
        }
    }

    private var isCustomWordListFull: Bool {
        speechRecognitionSettings.customWords.count >= SpeechRecognitionVocabulary.maximumCustomWordCount
    }

    /// A word already in the list (in any case) is ignored but still clears
    /// the field: its chip is right there, so there's nothing more to say.
    private func addTypedCustomWord() {
        speechRecognitionSettings.addCustomWord(newCustomWordText)
        newCustomWordText = ""
    }
}

/// One custom word with a remove button. Only the button is interactive: it
/// brightens under the pointer and shows the pointer cursor.
private struct CustomWordChip: View {
    let customWord: String
    let removeCustomWord: () -> Void

    @State private var isHoveringRemoveButton = false

    /// The remove button's clickable square: the chip's full height, so the
    /// small x is easy to hit. Its glyph stays small and the trailing padding
    /// shrinks to match, so the chip looks as it did with a 12-point button.
    private static let removeButtonHitTargetSideLength: CGFloat = 20

    /// Every chip is exactly this tall, so the chip list's scroll cap can be
    /// a whole number of lines.
    static let chipHeight = removeButtonHitTargetSideLength

    var body: some View {
        HStack(spacing: 0) {
            Text(customWord)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(DS.Colors.textSecondary)
                .lineLimit(1)

            Button(action: removeCustomWord) {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundColor(isHoveringRemoveButton ? DS.Colors.textPrimary : DS.Colors.textTertiary)
                    .frame(width: Self.removeButtonHitTargetSideLength, height: Self.removeButtonHitTargetSideLength)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHoveringRemoveButton = $0 }
            .pointerCursor()
            .accessibilityLabel("Remove \(customWord)")
        }
        .padding(.leading, 8)
        .padding(.trailing, 1)
        .frame(height: Self.chipHeight)
        .background(
            Capsule()
                .fill(DS.Colors.surfaceSelected)
        )
    }
}

/// Lays its children out left to right, wrapping onto a new line when the
/// next one wouldn't fit the proposed width, so the custom words take as
/// many lines as they need and no more.
private struct WrappingHorizontalLayout: Layout {
    let horizontalSpacing: CGFloat
    let verticalSpacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrangement(fittingWidth: proposal.width ?? .infinity, subviews: subviews).totalSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let subviewOrigins = arrangement(fittingWidth: bounds.width, subviews: subviews).subviewOrigins
        for (subview, subviewOrigin) in zip(subviews, subviewOrigins) {
            subview.place(
                at: CGPoint(x: bounds.minX + subviewOrigin.x, y: bounds.minY + subviewOrigin.y),
                proposal: .unspecified
            )
        }
    }

    /// Where each child goes, and the size of the whole, when lines may be
    /// at most `fittingWidth` wide. A child wider than that gets a line of
    /// its own.
    private func arrangement(fittingWidth: CGFloat, subviews: Subviews) -> (subviewOrigins: [CGPoint], totalSize: CGSize) {
        var subviewOrigins: [CGPoint] = []
        var currentLineOriginX: CGFloat = 0
        var currentLineOriginY: CGFloat = 0
        var currentLineHeight: CGFloat = 0
        var widestLineWidth: CGFloat = 0

        for subview in subviews {
            let subviewSize = subview.sizeThatFits(.unspecified)
            if currentLineOriginX > 0 && currentLineOriginX + subviewSize.width > fittingWidth {
                currentLineOriginY += currentLineHeight + verticalSpacing
                currentLineOriginX = 0
                currentLineHeight = 0
            }
            subviewOrigins.append(CGPoint(x: currentLineOriginX, y: currentLineOriginY))
            widestLineWidth = max(widestLineWidth, currentLineOriginX + subviewSize.width)
            currentLineOriginX += subviewSize.width + horizontalSpacing
            currentLineHeight = max(currentLineHeight, subviewSize.height)
        }

        return (subviewOrigins: subviewOrigins, totalSize: CGSize(width: widestLineWidth, height: currentLineOriginY + currentLineHeight))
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

/// "Stay quiet during calls": while another app uses the microphone, answers
/// show on screen instead of being spoken. Its own view so it re-renders when
/// the router or the monitor changes (SettingsView observes CompanionManager,
/// which doesn't republish them). The hint says why calls can't be noticed,
/// when Core Audio refuses.
private struct QuietDuringCallsSettingsRow: View {
    @ObservedObject var answerSpeechRouter: AnswerSpeechRouter
    @ObservedObject var microphoneUseMonitor: MicrophoneUseMonitor

    var body: some View {
        let monitoringFailureExplanation = answerSpeechRouter.isQuietDuringCallsEnabled
            ? microphoneUseMonitor.monitoringFailureExplanation
            : nil
        SettingsToggleRow(
            systemImageName: "phone.down",
            title: "Stay quiet during calls",
            isOn: Binding(
                get: { answerSpeechRouter.isQuietDuringCallsEnabled },
                set: { answerSpeechRouter.setQuietDuringCallsEnabled($0) }
            ),
            hintText: monitoringFailureExplanation,
            isHintAFailure: monitoringFailureExplanation != nil
        )
    }
}

/// "Job sounds" and "Speak job updates": what OpenClicky plays and says when
/// a background job starts, finishes, fails, waits for approval or is cancelled.
/// Their own view so they re-render when the announcer changes (SettingsView
/// observes CompanionManager, which doesn't republish it).
private struct JobAnnouncementSettingsRows: View {
    @ObservedObject var jobAnnouncer: JobAnnouncer

    var body: some View {
        SettingsToggleRow(
            systemImageName: "bell",
            title: "Job sounds",
            isOn: Binding(
                get: { jobAnnouncer.isJobSoundsEnabled },
                set: { jobAnnouncer.setJobSoundsEnabled($0) }
            )
        )

        SettingsToggleRow(
            systemImageName: "text.bubble",
            title: "Speak job updates",
            isOn: Binding(
                get: { jobAnnouncer.isJobSpeechEnabled },
                set: { jobAnnouncer.setJobSpeechEnabled($0) }
            )
        )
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
    /// Under half the settings row (480 pt of content less 16 pt padding each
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

    /// Room for most tab titles at the tab font size ("Routines" and "Shortcut",
    /// 47 pt at 11 pt medium, measured) with 4 pt either side. A longer title
    /// widens only its own tab, the way the system's settings toolbars do, and
    /// the window widens with the bar (`SettingsView.settingsTabBar`).
    private static let minimumTabButtonWidth: CGFloat = 56
    private static let tabTitleHorizontalPadding: CGFloat = 4
    static let tabButtonSpacing: CGFloat = 2
    private static let tabButtonHeight: CGFloat = 46

    var body: some View {
        Button(action: selectSettingsTab) {
            VStack(spacing: 3) {
                Image(systemName: settingsTab.systemImageName)
                    .font(.system(size: 15, weight: .medium))
                Text(settingsTab.title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize()
            }
            .padding(.horizontal, Self.tabTitleHorizontalPadding)
            .foregroundColor(tabForegroundColor)
            .frame(minWidth: Self.minimumTabButtonWidth, minHeight: Self.tabButtonHeight, maxHeight: Self.tabButtonHeight)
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

private extension ShortcutPurpose {
    var settingsTitle: String {
        switch self {
        case .pushToTalk: return "Push to talk"
        case .dictation: return "Dictate"
        case .openMessage: return "Open Message"
        }
    }

    var settingsSystemImageName: String {
        switch self {
        case .pushToTalk: return "keyboard"
        case .dictation: return "text.cursor"
        case .openMessage: return "text.bubble"
        }
    }
}

/// A purpose's shortcut as macOS draws it (⌃⌥, ⇧⌘Space), or "Off" for an
/// unbound one. While recording it shows the modifiers held so far, outlined
/// in the accent colour. It only displays: the Record button beside it is
/// the control, so it keeps the arrow cursor and has no hover state.
private struct ShortcutField: View {
    let shortcut: PushToTalkShortcut?
    let shortcutPurpose: ShortcutPurpose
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
            .accessibilityLabel("\(shortcutPurpose.settingsTitle) shortcut")
            .accessibilityValue(accessibilityValueText)
    }

    private var heldModifiersShortcut: PushToTalkShortcut {
        PushToTalkShortcut(modifierKeys: heldModifierKeysWhileRecording, keyCode: nil)
    }

    private var isShowingPlaceholder: Bool {
        isRecording ? heldModifierKeysWhileRecording.isEmpty : shortcut == nil
    }

    private var fieldText: String {
        if isRecording {
            return heldModifierKeysWhileRecording.isEmpty ? "Press keys" : heldModifiersShortcut.displayTextForCurrentKeyboardLayout
        }
        return shortcut?.displayTextForCurrentKeyboardLayout ?? "Off"
    }

    private var accessibilityValueText: String {
        if isRecording {
            return heldModifierKeysWhileRecording.isEmpty
                ? "Recording, press keys"
                : "Recording, \(heldModifiersShortcut.spokenTextForCurrentKeyboardLayout)"
        }
        return shortcut?.spokenTextForCurrentKeyboardLayout ?? "Off"
    }
}

// MARK: - Rows

enum SettingsRowLayout {
    /// Lines a hint up with the row title, past the icon column and its
    /// spacing.
    static let hintLeadingInset: CGFloat = 24
}

/// One settings row: icon and title on the left, the control on the right,
/// and an optional one-line hint under it. The icon and title are hidden
/// from VoiceOver because each control carries its own accessibility label,
/// so the row is read once, as the control.
struct SettingsRow<Control: View>: View {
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
                SettingsHintText(text: hintText, isFailure: isHintAFailure)
            }
        }
        .padding(.vertical, 6)
    }
}

/// The one-line hint under a settings row, in the warning colour when it
/// reports a failure. Used by `SettingsRow` and by lines that sit under
/// several rows at once.
struct SettingsHintText: View {
    let text: String
    let isFailure: Bool

    var body: some View {
        Text(text)
            .font(.system(size: 10))
            .foregroundColor(isFailure ? DS.Colors.warning : DS.Colors.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, SettingsRowLayout.hintLeadingInset)
    }
}

/// A settings row whose control is an on/off switch. The switch keeps the
/// row's title as its (visually hidden) label, so VoiceOver reads it.
struct SettingsToggleRow: View {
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
struct SettingsSecondaryButton: View {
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
