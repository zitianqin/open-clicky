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
