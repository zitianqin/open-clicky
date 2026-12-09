import Testing
@testable import OpenClickyCore

struct AudioDeviceResolutionTests {
    private static let builtInMicrophone = AudioDevice(audioObjectID: 81, uniqueIdentifier: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone")
    private static let airPods = AudioDevice(audioObjectID: 120, uniqueIdentifier: "AC-90-85:input", name: "AirPods")

    @Test func savedDeviceIsUsedWhileConnected() {
        let resolution = AudioDeviceResolution.resolve(
            savedChoice: SavedAudioDeviceChoice(uniqueIdentifier: Self.airPods.uniqueIdentifier, name: "AirPods"),
            connectedDevices: [Self.builtInMicrophone, Self.airPods],
            systemDefaultDeviceUniqueIdentifier: Self.builtInMicrophone.uniqueIdentifier
        )
        #expect(resolution == AudioDeviceResolution(deviceToUse: Self.airPods, isUsingSystemDefault: false, disconnectedSavedDeviceName: nil))
    }

    // A reconnected device gets a new AudioObjectID but keeps its unique identifier.
    @Test func savedDeviceMatchesByUniqueIdentifierAfterReconnecting() {
        let reconnectedAirPods = AudioDevice(audioObjectID: 133, uniqueIdentifier: Self.airPods.uniqueIdentifier, name: "AirPods")
        let resolution = AudioDeviceResolution.resolve(
            savedChoice: SavedAudioDeviceChoice(uniqueIdentifier: Self.airPods.uniqueIdentifier, name: "AirPods"),
            connectedDevices: [Self.builtInMicrophone, reconnectedAirPods],
            systemDefaultDeviceUniqueIdentifier: Self.builtInMicrophone.uniqueIdentifier
        )
        #expect(resolution.deviceToUse == reconnectedAirPods)
    }

    @Test func missingSavedDeviceFallsBackToTheDefaultAndNamesTheMissingDevice() {
        let resolution = AudioDeviceResolution.resolve(
            savedChoice: SavedAudioDeviceChoice(uniqueIdentifier: Self.airPods.uniqueIdentifier, name: "AirPods"),
            connectedDevices: [Self.builtInMicrophone],
            systemDefaultDeviceUniqueIdentifier: Self.builtInMicrophone.uniqueIdentifier
        )
        #expect(resolution == AudioDeviceResolution(deviceToUse: Self.builtInMicrophone, isUsingSystemDefault: true, disconnectedSavedDeviceName: "AirPods"))
    }

    // A device with the same name but another identifier is a different device.
    @Test func doesNotMatchByName() {
        let otherAirPods = AudioDevice(audioObjectID: 140, uniqueIdentifier: "11-22-33:input", name: "AirPods")
        let resolution = AudioDeviceResolution.resolve(
            savedChoice: SavedAudioDeviceChoice(uniqueIdentifier: Self.airPods.uniqueIdentifier, name: "AirPods"),
            connectedDevices: [Self.builtInMicrophone, otherAirPods],
            systemDefaultDeviceUniqueIdentifier: Self.builtInMicrophone.uniqueIdentifier
        )
        #expect(resolution.deviceToUse == Self.builtInMicrophone)
        #expect(resolution.disconnectedSavedDeviceName == "AirPods")
    }

    @Test func noSavedChoiceFollowsTheSystemDefault() {
        let resolution = AudioDeviceResolution.resolve(
            savedChoice: nil,
            connectedDevices: [Self.builtInMicrophone, Self.airPods],
            systemDefaultDeviceUniqueIdentifier: Self.airPods.uniqueIdentifier
        )
        #expect(resolution == AudioDeviceResolution(deviceToUse: Self.airPods, isUsingSystemDefault: true, disconnectedSavedDeviceName: nil))
    }

    @Test func noDeviceWhenCoreAudioReportsNoDefaultAndNothingSavedIsConnected() {
        let resolution = AudioDeviceResolution.resolve(
            savedChoice: nil,
            connectedDevices: [],
            systemDefaultDeviceUniqueIdentifier: nil
        )
        #expect(resolution.deviceToUse == nil)
        #expect(resolution.isUsingSystemDefault)
    }
}
