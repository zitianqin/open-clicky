import Foundation

/// One Core Audio client process, as read during a microphone-use check. The
/// app reads these from Core Audio's process objects; this package only
/// decides what they mean, so the rules can be tested without audio.
public struct AudioClientProcessReading: Equatable, Sendable {
    /// `kAudioProcessPropertyPID`.
    public let processIdentifier: Int32
    /// `kAudioProcessPropertyBundleID`, or nil when the process has none (a
    /// command-line tool) or it couldn't be read.
    public let bundleIdentifier: String?
    /// `kAudioProcessPropertyIsRunningInput`, or nil when it couldn't be read,
    /// which usually means the process exited between listing and reading.
    public let isRunningInput: Bool?

    public init(processIdentifier: Int32, bundleIdentifier: String?, isRunningInput: Bool?) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
        self.isRunningInput = isRunningInput
    }
}

/// A process other than OpenClicky that is capturing audio right now.
public struct MicrophoneUsingProcess: Equatable, Hashable, Sendable {
    public let processIdentifier: Int32
    public let bundleIdentifier: String?

    public init(processIdentifier: Int32, bundleIdentifier: String?) {
        self.processIdentifier = processIdentifier
        self.bundleIdentifier = bundleIdentifier
    }
}

/// Which other processes are using a microphone, from one re-read of every
/// Core Audio client process. Rebuilt from scratch on every check rather
/// than updated from individual events, because Core Audio doesn't report a
/// process's input starting or stopping (its per-process listeners never
/// fire, measured on macOS 27.2): the app re-reads everything whenever an
/// input device starts or stops running, or a process connects or exits.
public struct MicrophoneUseState: Equatable, Sendable {
    /// Ordered by process identifier, so two reads of the same processes are
    /// equal whatever order Core Audio listed them in.
    public let otherProcessesUsingMicrophone: [MicrophoneUsingProcess]

    public static let nobodyElseIsUsingTheMicrophone = MicrophoneUseState(otherProcessesUsingMicrophone: [])

    public var isAnotherProcessUsingMicrophone: Bool {
        !otherProcessesUsingMicrophone.isEmpty
    }

    /// Whether another app may hear what OpenClicky says or shows: another
    /// process is using the microphone, or the monitor can't tell
    /// (`isMonitoringFailing`; it then reports nobody, so this fails
    /// closed). The one rule for hiding someone else's text, such as a
    /// meeting's title, from a call; whether to speak at all fails open
    /// instead and reads `isAnotherProcessUsingMicrophone`.
    public func mayAnotherAppHear(isMonitoringFailing: Bool) -> Bool {
        isAnotherProcessUsingMicrophone || isMonitoringFailing
    }

    private init(otherProcessesUsingMicrophone: [MicrophoneUsingProcess]) {
        self.otherProcessesUsingMicrophone = otherProcessesUsingMicrophone
    }

    /// OpenClicky's own process never counts: push to talk and dictation are
    /// the user talking to OpenClicky, not a call. A process whose input
    /// state couldn't be read is treated as not recording, so a failed read
    /// can only leave OpenClicky speaking, never silence it wrongly.
    public init(processReadings: [AudioClientProcessReading], ownProcessIdentifier: Int32) {
        var processesUsingMicrophoneByIdentifier: [Int32: MicrophoneUsingProcess] = [:]
        for processReading in processReadings {
            guard processReading.processIdentifier != ownProcessIdentifier else { continue }
            guard processReading.isRunningInput == true else { continue }
            // Core Audio has one process object per process; should it ever
            // list a process twice, it is still one app using the microphone.
            if processesUsingMicrophoneByIdentifier[processReading.processIdentifier] == nil {
                processesUsingMicrophoneByIdentifier[processReading.processIdentifier] = MicrophoneUsingProcess(
                    processIdentifier: processReading.processIdentifier,
                    bundleIdentifier: processReading.bundleIdentifier
                )
            }
        }
        self.otherProcessesUsingMicrophone = processesUsingMicrophoneByIdentifier.values
            .sorted { $0.processIdentifier < $1.processIdentifier }
    }
}

/// The name shown for a process that is using the microphone, in "Quiet
/// while <name> uses the microphone". There is no public API for the app
/// responsible for a helper process, so the app gathers what it can and this
/// picks, in order:
/// 1. Web content (WebKit's media process): "a web page", because Safari's
///    and other WebKit apps' media process is shared by their pages and
///    can't be traced back to one app through public APIs.
/// 2. The first regular app (one with a Dock icon) found walking from the
///    process up its parents: a browser or Electron helper names its app.
/// 3. The first running app of any kind found on that walk.
/// 4. The installed app with the process's bundle identifier.
/// 5. "another app".
public enum MicrophoneUserDisplayName {
    /// The bundle identifier of WebKit's GPU and media process, which captures
    /// audio for every WebKit page (Safari, Mail, apps embedding web views).
    public static let webKitMediaProcessBundleIdentifier = "com.apple.WebKit.GPU"
    public static let webPageDisplayName = "a web page"
    public static let unknownAppDisplayName = "another app"

    /// A running app found while walking from the process up its parents.
    public struct RunningAppCandidate: Equatable, Sendable {
        public let localizedName: String
        /// True for an app with a Dock icon (`NSApplication.ActivationPolicy.regular`).
        public let isRegularApp: Bool

        public init(localizedName: String, isRegularApp: Bool) {
            self.localizedName = localizedName
            self.isRegularApp = isRegularApp
        }
    }

    /// `runningAppsFromProcessUpward` starts with the process itself (when it
    /// is a running app), then each parent that is one.
    public static func displayName(
        bundleIdentifier: String?,
        runningAppsFromProcessUpward: [RunningAppCandidate],
        installedAppNameForBundleIdentifier: String?
    ) -> String {
        if bundleIdentifier == webKitMediaProcessBundleIdentifier {
            return webPageDisplayName
        }
        if let regularApp = runningAppsFromProcessUpward.first(where: \.isRegularApp) {
            return regularApp.localizedName
        }
        if let anyRunningApp = runningAppsFromProcessUpward.first {
            return anyRunningApp.localizedName
        }
        if let installedAppNameForBundleIdentifier {
            return installedAppNameForBundleIdentifier
        }
        return unknownAppDisplayName
    }

    /// "Quiet while Zoom uses the microphone", "Quiet while Zoom and FaceTime
    /// use the microphone", or nil when no one is named. Repeated names (two
    /// processes of one app) are named once, in first-seen order.
    public static func quietStatusLine(forMicrophoneUserNames microphoneUserNames: [String]) -> String? {
        var distinctNames: [String] = []
        for microphoneUserName in microphoneUserNames where !distinctNames.contains(microphoneUserName) {
            distinctNames.append(microphoneUserName)
        }
        guard !distinctNames.isEmpty else { return nil }
        let joinedNames = ListFormatter.localizedString(byJoining: distinctNames)
        let verb = distinctNames.count == 1 ? "uses" : "use"
        return "Quiet while \(joinedNames) \(verb) the microphone"
    }
}
