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
