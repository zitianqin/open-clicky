import Testing
@testable import OpenClickyCore

struct MicrophoneUseStateTests {
    private static let ownProcessIdentifier: Int32 = 500

    @Test func ownProcessNeverCounts() {
        let state = MicrophoneUseState(
            processReadings: [AudioClientProcessReading(processIdentifier: Self.ownProcessIdentifier, bundleIdentifier: "app.openclicky", isRunningInput: true)],
            ownProcessIdentifier: Self.ownProcessIdentifier
        )
        #expect(state == .nobodyElseIsUsingTheMicrophone)
        #expect(!state.isAnotherProcessUsingMicrophone)
    }

    // Someone else's text is hidden from a call whenever another app may hear it, and
    // also while the monitor can't tell, though speaking at all fails open then.
    @Test func anotherAppMayHearWhileItUsesTheMicrophoneOrTheMonitorFails() {
        let callInProgress = MicrophoneUseState(
            processReadings: [AudioClientProcessReading(processIdentifier: 10, bundleIdentifier: "com.example.call", isRunningInput: true)],
            ownProcessIdentifier: Self.ownProcessIdentifier
        )
        #expect(callInProgress.mayAnotherAppHear(isMonitoringFailing: false))
        #expect(MicrophoneUseState.nobodyElseIsUsingTheMicrophone.mayAnotherAppHear(isMonitoringFailing: true))
        #expect(!MicrophoneUseState.nobodyElseIsUsingTheMicrophone.isAnotherProcessUsingMicrophone)
        #expect(!MicrophoneUseState.nobodyElseIsUsingTheMicrophone.mayAnotherAppHear(isMonitoringFailing: false))
    }

    @Test func onlyProcessesRunningInputCount() {
        let state = MicrophoneUseState(
            processReadings: [
                AudioClientProcessReading(processIdentifier: 10, bundleIdentifier: "us.zoom.xos", isRunningInput: true),
                AudioClientProcessReading(processIdentifier: 11, bundleIdentifier: "com.apple.Music", isRunningInput: false),
                AudioClientProcessReading(processIdentifier: Self.ownProcessIdentifier, bundleIdentifier: nil, isRunningInput: true),
            ],
            ownProcessIdentifier: Self.ownProcessIdentifier
        )
        #expect(state.otherProcessesUsingMicrophone == [MicrophoneUsingProcess(processIdentifier: 10, bundleIdentifier: "us.zoom.xos")])
    }

    // A process that exited between listing and reading can't be read; it
    // must not keep OpenClicky quiet.
    @Test func unreadableProcessDoesNotCount() {
        let state = MicrophoneUseState(
            processReadings: [AudioClientProcessReading(processIdentifier: 10, bundleIdentifier: nil, isRunningInput: nil)],
            ownProcessIdentifier: Self.ownProcessIdentifier
        )
        #expect(!state.isAnotherProcessUsingMicrophone)
    }

    @Test func processStoppingOrVanishingEndsIt() {
        let recording = MicrophoneUseState(
            processReadings: [AudioClientProcessReading(processIdentifier: 10, bundleIdentifier: nil, isRunningInput: true)],
            ownProcessIdentifier: Self.ownProcessIdentifier
        )
        let stopped = MicrophoneUseState(
            processReadings: [AudioClientProcessReading(processIdentifier: 10, bundleIdentifier: nil, isRunningInput: false)],
            ownProcessIdentifier: Self.ownProcessIdentifier
        )
        let vanished = MicrophoneUseState(processReadings: [], ownProcessIdentifier: Self.ownProcessIdentifier)
        #expect(recording.isAnotherProcessUsingMicrophone)
        #expect(stopped == .nobodyElseIsUsingTheMicrophone)
        #expect(vanished == .nobodyElseIsUsingTheMicrophone)
    }

    // Equal reads compare equal whatever order Core Audio lists processes in,
    // so an unchanged state isn't republished.
    @Test func orderOfListingDoesNotMatter() {
        let zoom = AudioClientProcessReading(processIdentifier: 30, bundleIdentifier: "us.zoom.xos", isRunningInput: true)
        let voiceMemos = AudioClientProcessReading(processIdentifier: 20, bundleIdentifier: "com.apple.VoiceMemos", isRunningInput: true)
        #expect(
            MicrophoneUseState(processReadings: [zoom, voiceMemos], ownProcessIdentifier: Self.ownProcessIdentifier)
                == MicrophoneUseState(processReadings: [voiceMemos, zoom], ownProcessIdentifier: Self.ownProcessIdentifier)
        )
    }
}

struct MicrophoneUserDisplayNameTests {
    @Test func webKitMediaProcessIsAWebPage() {
        let displayName = MicrophoneUserDisplayName.displayName(
            bundleIdentifier: MicrophoneUserDisplayName.webKitMediaProcessBundleIdentifier,
            runningAppsFromProcessUpward: [.init(localizedName: "Safari Graphics and Media", isRegularApp: false)],
            installedAppNameForBundleIdentifier: nil
        )
        #expect(displayName == MicrophoneUserDisplayName.webPageDisplayName)
    }

    // A browser's helper is a running app itself, but its regular parent is
    // the one the user knows.
    @Test func helperIsNamedAfterItsRegularParentApp() {
        let displayName = MicrophoneUserDisplayName.displayName(
            bundleIdentifier: "com.google.Chrome.helper",
            runningAppsFromProcessUpward: [
                .init(localizedName: "Google Chrome Helper", isRegularApp: false),
                .init(localizedName: "Google Chrome", isRegularApp: true),
            ],
            installedAppNameForBundleIdentifier: nil
        )
        #expect(displayName == "Google Chrome")
    }

    @Test func fallsBackToAnyRunningAppThenTheInstalledAppThenAGenericName() {
        #expect(MicrophoneUserDisplayName.displayName(
            bundleIdentifier: nil,
            runningAppsFromProcessUpward: [.init(localizedName: "Menu Bar Recorder", isRegularApp: false)],
            installedAppNameForBundleIdentifier: "Ignored"
        ) == "Menu Bar Recorder")
        #expect(MicrophoneUserDisplayName.displayName(
            bundleIdentifier: "com.example.recorder",
            runningAppsFromProcessUpward: [],
            installedAppNameForBundleIdentifier: "Recorder"
        ) == "Recorder")
        #expect(MicrophoneUserDisplayName.displayName(
            bundleIdentifier: nil,
            runningAppsFromProcessUpward: [],
            installedAppNameForBundleIdentifier: nil
        ) == MicrophoneUserDisplayName.unknownAppDisplayName)
    }

    @Test func statusLineNamesEachAppOnce() {
        #expect(MicrophoneUserDisplayName.quietStatusLine(forMicrophoneUserNames: []) == nil)
        #expect(MicrophoneUserDisplayName.quietStatusLine(forMicrophoneUserNames: ["Zoom", "Zoom"]) == "Quiet while Zoom uses the microphone")
        let twoAppsLine = MicrophoneUserDisplayName.quietStatusLine(forMicrophoneUserNames: ["Zoom", "FaceTime"])
        #expect(twoAppsLine?.hasPrefix("Quiet while Zoom") == true)
        #expect(twoAppsLine?.hasSuffix("FaceTime use the microphone") == true)
    }
}
