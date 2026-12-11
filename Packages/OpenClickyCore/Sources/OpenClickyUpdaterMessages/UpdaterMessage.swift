import Foundation

/// What OpenClicky and OpenClicky Updater (the app in Contents/Helpers that
/// runs Sparkle) say to each other: the updater's launch arguments and the
/// distributed notifications between them. Any process can post a distributed
/// notification, so these only ask for what a user could ask for themselves:
/// a check, or the panel's line that starts one. A library of its own, so the
/// updater links this and nothing else of OpenClicky's.
public enum UpdaterMessage {
    /// OpenClicky's process identifier, which OpenClicky always launches the
    /// updater with. The updater runs only for that process and quits with it.
    public static let hostProcessIdentifierArgument = "--host-process-identifier"
    /// Added when the user asked to check while the updater wasn't running.
    public static let checkForUpdatesArgument = "--check-for-updates"
    /// The updater's place inside OpenClicky.app (scripts/release.sh spells it
    /// too, as UPDATER_PATH_IN_APP).
    public static let updaterPathInApp = "Contents/Helpers/OpenClicky Updater.app"

    public static let checkForUpdatesNotification = Notification.Name("com.openclicky.updater.checkForUpdates")
    /// From the updater, with the version under `waitingUpdateVersionKey`: a
    /// scheduled check found an update, shown behind the user's windows.
    public static let updateWaitingNotification = Notification.Name("com.openclicky.updater.updateWaiting")
    /// From the updater: the user has seen that update, or the session ended.
    public static let updateNoLongerWaitingNotification = Notification.Name("com.openclicky.updater.updateNoLongerWaiting")
    public static let waitingUpdateVersionKey = "version"

    /// The version an `updateWaiting` notification carries, if it looks like a
    /// version: a digit, then at most 31 letters, digits, dots or dashes. Any
    /// local process can post the notification, so anything else is ignored
    /// rather than shown in the panel.
    public static func waitingUpdateVersion(fromUserInfo userInfo: [AnyHashable: Any]?) -> String? {
        guard let version = userInfo?[waitingUpdateVersionKey] as? String,
              version.wholeMatch(of: /[0-9][0-9A-Za-z.\-]{0,31}/) != nil
        else { return nil }
        return version
    }
}

extension UpdaterMessage {
    /// From the updater, once it listens for `checkForUpdatesNotification`,
    /// with its host's pid under `hostProcessIdentifierKey`, so another
    /// OpenClicky's updater is ignored. A check posted before this could reach
    /// no one.
    public static let updaterReadyNotification = Notification.Name("com.openclicky.updater.ready")
    public static let hostProcessIdentifierKey = "hostProcessIdentifier"

    /// The host pid a ready notification names, if any.
    public static func hostProcessIdentifier(fromReadyUserInfo userInfo: [AnyHashable: Any]?) -> Int32? {
        (userInfo?[hostProcessIdentifierKey] as? NSNumber)?.int32Value
    }
}

/// OpenClicky's view of its updater, so a check is never lost and the updater
/// is never opened twice. Events in, what to do out; OpenClicky carries it out.
public struct UpdaterLaunchTracker: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case notRunning
        /// Opened, but not yet listening; a check asked for meanwhile waits.
        case launching(isCheckWaiting: Bool)
        case ready
    }

    public enum Action: Equatable, Sendable {
        case nothing
        case launch(checkingForUpdates: Bool)
        case postCheck
    }

    public private(set) var stage: Stage = .notRunning

    public init() {}

    /// Automatic checks need the updater running (at launch, or the switch
    /// turned on).
    public mutating func updaterNeeded() -> Action {
        guard stage == .notRunning else { return .nothing }
        stage = .launching(isCheckWaiting: false)
        return .launch(checkingForUpdates: false)
    }

    /// The user asked to check now. Opening the updater for it passes
    /// `--check-for-updates`, so that check needn't wait for ready.
    public mutating func checkRequested() -> Action {
        switch stage {
        case .notRunning:
            stage = .launching(isCheckWaiting: false)
            return .launch(checkingForUpdates: true)
        case .launching:
            stage = .launching(isCheckWaiting: true)
            return .nothing
        case .ready:
            return .postCheck
        }
    }

    public mutating func updaterReady() -> Action {
        let wasCheckWaiting = stage == .launching(isCheckWaiting: true)
        stage = .ready
        return wasCheckWaiting ? .postCheck : .nothing
    }

    /// The launch failed, or the updater quit.
    public mutating func updaterGone() {
        stage = .notRunning
    }
}
