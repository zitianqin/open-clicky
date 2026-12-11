import Testing
import OpenClickyUpdaterMessages

struct UpdaterMessageTests {
    @Test(arguments: ["0.8.1", "1.0.0-beta.2", "12"])
    func acceptsAVersion(version: String) {
        #expect(UpdaterMessage.waitingUpdateVersion(fromUserInfo: ["version": version]) == version)
    }

    // Any local process can post the notification, so the panel must never
    // show its text unless it is shaped like a version.
    @Test(arguments: ["", "v0.8.1", "0.8.1 is free, click here", "0.8.1\n", "1" + String(repeating: "0", count: 32)])
    func ignoresAnythingElse(text: String) {
        #expect(UpdaterMessage.waitingUpdateVersion(fromUserInfo: ["version": text]) == nil)
    }

    @Test func ignoresAMissingOrNonStringVersion() {
        #expect(UpdaterMessage.waitingUpdateVersion(fromUserInfo: nil) == nil)
        #expect(UpdaterMessage.waitingUpdateVersion(fromUserInfo: ["version": 81]) == nil)
    }
}

struct UpdaterLaunchTrackerTests {
    // Regression: a check asked for while the updater was still starting was
    // posted before it listened, and lost.
    @Test func aCheckDuringTheLaunchWaitsForReady() {
        var tracker = UpdaterLaunchTracker()
        #expect(tracker.updaterNeeded() == .launch(checkingForUpdates: false))
        #expect(tracker.checkRequested() == .nothing)
        #expect(tracker.updaterReady() == .postCheck)
        #expect(tracker.checkRequested() == .postCheck)
    }

    @Test func neverOpensASecondUpdater() {
        var tracker = UpdaterLaunchTracker()
        #expect(tracker.checkRequested() == .launch(checkingForUpdates: true))
        #expect(tracker.updaterNeeded() == .nothing)
        #expect(tracker.checkRequested() == .nothing)
    }

    @Test func aCheckThatOpenedTheUpdaterIsNotSentAgain() {
        var tracker = UpdaterLaunchTracker()
        _ = tracker.checkRequested()
        #expect(tracker.updaterReady() == .nothing)
    }

    @Test func opensAgainAfterTheUpdaterIsGone() {
        var tracker = UpdaterLaunchTracker()
        _ = tracker.updaterNeeded()
        _ = tracker.checkRequested()
        tracker.updaterGone()
        #expect(tracker.checkRequested() == .launch(checkingForUpdates: true))
    }
}
