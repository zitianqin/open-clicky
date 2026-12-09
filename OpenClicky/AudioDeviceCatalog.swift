//
//  AudioDeviceCatalog.swift
//  OpenClicky
//
//  The Mac's microphones and speakers, live from Core Audio, and the ones the
//  user picked in Settings › Voice. Dictation, the microphone level meter and
//  speech playback all bind their audio engines through this one place.
//

import AudioToolbox
import Combine
import CoreAudio
import Foundation
import OpenClickyCore

/// Why an audio engine couldn't be switched to the chosen device. Shown in the
/// device's settings row and, for dictation, spoken as a capture failure.
enum AudioDeviceBindingError: LocalizedError {
    case audioUnitUnavailable(deviceName: String)
    case coreAudioRefusedDevice(deviceName: String, osStatus: OSStatus)

    var errorDescription: String? {
        switch self {
        case .audioUnitUnavailable(let deviceName):
            return "Couldn't switch to \(deviceName): the audio engine has no device unit"
        case .coreAudioRefusedDevice(let deviceName, let osStatus):
            return "Couldn't switch to \(deviceName) (Core Audio error \(osStatus))"
        }
    }
}

/// A Core Audio property read that failed, with what was being read.
private struct CoreAudioPropertyReadError: LocalizedError {
    let propertyDescription: String
    let osStatus: OSStatus

    var errorDescription: String? {
        "Couldn't read \(propertyDescription) (Core Audio error \(osStatus))"
    }
}

/// Created once by CompanionManager and shared with dictation, speech playback
/// and the settings window: the single source of truth for which microphone and
/// speaker OpenClicky uses.
///
/// The device lists and system defaults are read from Core Audio at launch and
/// again whenever Core Audio reports that a device was connected or removed, or
/// that a system default changed (property listeners, no polling). A pick is
/// saved by the device's unique identifier, which survives reconnects; nothing
/// saved means "System default". The resolutions say which device each consumer
/// should bind to right now, and are only republished when they change.
///
/// App-lifetime: the Core Audio listeners are never removed, because this object
/// lives until OpenClicky quits.
@MainActor
final class AudioDeviceCatalog: ObservableObject {
    private static let savedMicrophoneUniqueIdentifierUserDefaultsKey = "selectedMicrophoneDeviceUID"
    private static let savedMicrophoneNameUserDefaultsKey = "selectedMicrophoneDeviceName"
    private static let savedSpeakerUniqueIdentifierUserDefaultsKey = "selectedSpeakerDeviceUID"
    private static let savedSpeakerNameUserDefaultsKey = "selectedSpeakerDeviceName"

    /// Devices with at least one input channel, in Core Audio's order.
    @Published private(set) var connectedMicrophones: [AudioDevice] = []
    /// Devices with at least one output channel, in Core Audio's order.
    @Published private(set) var connectedSpeakers: [AudioDevice] = []
    @Published private(set) var systemDefaultMicrophone: AudioDevice?
    @Published private(set) var systemDefaultSpeaker: AudioDevice?

    /// What dictation and the level meter record from.
    @Published private(set) var microphoneResolution = AudioDeviceResolution(deviceToUse: nil, isUsingSystemDefault: true, disconnectedSavedDeviceName: nil)
    /// What speech plays on.
    @Published private(set) var speakerResolution = AudioDeviceResolution(deviceToUse: nil, isUsingSystemDefault: true, disconnectedSavedDeviceName: nil)

    /// Why the device lists couldn't be read or watched, or nil. Shown in the
    /// settings window so a broken list isn't mistaken for "no devices".
    @Published private(set) var deviceListFailureExplanation: String?

    @Published private(set) var savedMicrophoneChoice: SavedAudioDeviceChoice? = AudioDeviceCatalog.loadSavedChoice(
        uniqueIdentifierKey: savedMicrophoneUniqueIdentifierUserDefaultsKey,
        nameKey: savedMicrophoneNameUserDefaultsKey
    )
    @Published private(set) var savedSpeakerChoice: SavedAudioDeviceChoice? = AudioDeviceCatalog.loadSavedChoice(
        uniqueIdentifierKey: savedSpeakerUniqueIdentifierUserDefaultsKey,
        nameKey: savedSpeakerNameUserDefaultsKey
    )

    init() {
        reloadDevicesFromCoreAudio()
        startListeningForDeviceChanges()
    }

    /// Saves the microphone to record from, or nil to follow the system default.
    func chooseMicrophone(_ microphone: AudioDevice?) {
        savedMicrophoneChoice = microphone.map { SavedAudioDeviceChoice(uniqueIdentifier: $0.uniqueIdentifier, name: $0.name) }
        Self.save(
            savedMicrophoneChoice,
            uniqueIdentifierKey: Self.savedMicrophoneUniqueIdentifierUserDefaultsKey,
            nameKey: Self.savedMicrophoneNameUserDefaultsKey
        )
        updateResolutions()
    }

    /// Saves the speaker to play speech on, or nil to follow the system default.
    func chooseSpeaker(_ speaker: AudioDevice?) {
        savedSpeakerChoice = speaker.map { SavedAudioDeviceChoice(uniqueIdentifier: $0.uniqueIdentifier, name: $0.name) }
        Self.save(
            savedSpeakerChoice,
            uniqueIdentifierKey: Self.savedSpeakerUniqueIdentifierUserDefaultsKey,
            nameKey: Self.savedSpeakerNameUserDefaultsKey
        )
        updateResolutions()
    }

    /// Points an audio engine's I/O unit (`inputNode.audioUnit` or
    /// `outputNode.audioUnit`) at `device`. Call it on a stopped engine, before
    /// reading the node's format, which changes with the device.
    ///
    /// Binding posts an `AVAudioEngineConfigurationChange` while the engine keeps
    /// running (measured), so observers only treat a change that left the engine
    /// stopped as the hardware really going away.
    static func bindAudioUnit(_ audioUnit: AudioUnit?, to device: AudioDevice) throws {
        guard let audioUnit else {
            throw AudioDeviceBindingError.audioUnitUnavailable(deviceName: device.name)
        }
        var audioObjectID = AudioObjectID(device.audioObjectID)
        let status = AudioUnitSetProperty(
            audioUnit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &audioObjectID,
            UInt32(MemoryLayout<AudioObjectID>.size)
        )
        guard status == noErr else {
            throw AudioDeviceBindingError.coreAudioRefusedDevice(deviceName: device.name, osStatus: status)
        }
    }

    // MARK: - Reading Core Audio

    private func reloadDevicesFromCoreAudio() {
        do {
            let allDeviceIDs = try Self.readAllDeviceIDs()
            var microphones: [AudioDevice] = []
            var speakers: [AudioDevice] = []
            for deviceID in allDeviceIDs {
                // A device can disappear between listing it and reading it; it
                // is left out, and the listener reports the removal next.
                do {
                    let inputChannelCount = try Self.readChannelCount(of: deviceID, scope: kAudioObjectPropertyScopeInput)
                    let outputChannelCount = try Self.readChannelCount(of: deviceID, scope: kAudioObjectPropertyScopeOutput)
                    guard inputChannelCount > 0 || outputChannelCount > 0 else { continue }
                    let device = AudioDevice(
                        audioObjectID: deviceID,
                        uniqueIdentifier: try Self.readStringProperty(kAudioDevicePropertyDeviceUID, of: deviceID, propertyDescription: "a device's identifier"),
                        name: try Self.readStringProperty(kAudioObjectPropertyName, of: deviceID, propertyDescription: "a device's name")
                    )
                    if inputChannelCount > 0 { microphones.append(device) }
                    if outputChannelCount > 0 { speakers.append(device) }
                } catch {
                    print("⚠️ AudioDeviceCatalog: skipped audio device \(deviceID): \(error.localizedDescription)")
                }
            }

            let defaultMicrophoneID = try Self.readDefaultDeviceID(kAudioHardwarePropertyDefaultInputDevice, propertyDescription: "the default microphone")
            let defaultSpeakerID = try Self.readDefaultDeviceID(kAudioHardwarePropertyDefaultOutputDevice, propertyDescription: "the default speaker")

            if connectedMicrophones != microphones { connectedMicrophones = microphones }
            if connectedSpeakers != speakers { connectedSpeakers = speakers }
            let newDefaultMicrophone = microphones.first { $0.audioObjectID == defaultMicrophoneID }
            let newDefaultSpeaker = speakers.first { $0.audioObjectID == defaultSpeakerID }
            if systemDefaultMicrophone != newDefaultMicrophone { systemDefaultMicrophone = newDefaultMicrophone }
            if systemDefaultSpeaker != newDefaultSpeaker { systemDefaultSpeaker = newDefaultSpeaker }
            if deviceListFailureExplanation != nil { deviceListFailureExplanation = nil }
        } catch {
            // The previous lists are kept: they are the best known state.
            print("❌ AudioDeviceCatalog: couldn't read audio devices: \(error.localizedDescription)")
            deviceListFailureExplanation = "\(error.localizedDescription)."
        }
        updateResolutions()
    }

    private func updateResolutions() {
        let newMicrophoneResolution = AudioDeviceResolution.resolve(
            savedChoice: savedMicrophoneChoice,
            connectedDevices: connectedMicrophones,
            systemDefaultDeviceUniqueIdentifier: systemDefaultMicrophone?.uniqueIdentifier
        )
        let newSpeakerResolution = AudioDeviceResolution.resolve(
            savedChoice: savedSpeakerChoice,
            connectedDevices: connectedSpeakers,
            systemDefaultDeviceUniqueIdentifier: systemDefaultSpeaker?.uniqueIdentifier
        )
        if microphoneResolution != newMicrophoneResolution { microphoneResolution = newMicrophoneResolution }
        if speakerResolution != newSpeakerResolution { speakerResolution = newSpeakerResolution }
    }

    /// Core Audio calls these on the main queue whenever a device is connected or
    /// removed, or a system default changes; each re-reads everything, which is
    /// cheap next to how rarely it happens.
    private func startListeningForDeviceChanges() {
        let watchedSystemProperties: [(selector: AudioObjectPropertySelector, description: String)] = [
            (kAudioHardwarePropertyDevices, "the device list"),
            (kAudioHardwarePropertyDefaultInputDevice, "the default microphone"),
            (kAudioHardwarePropertyDefaultOutputDevice, "the default speaker"),
        ]
        for watchedSystemProperty in watchedSystemProperties {
            var propertyAddress = Self.globalPropertyAddress(watchedSystemProperty.selector)
            let status = AudioObjectAddPropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &propertyAddress,
                DispatchQueue.main
            ) { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.reloadDevicesFromCoreAudio()
                }
            }
            if status != noErr {
                print("❌ AudioDeviceCatalog: couldn't watch \(watchedSystemProperty.description): OSStatus \(status)")
                deviceListFailureExplanation = "OpenClicky won't notice changes to \(watchedSystemProperty.description) until it restarts (Core Audio error \(status))."
            }
        }
    }

    private static func globalPropertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private static func readAllDeviceIDs() throws -> [AudioObjectID] {
        var propertyAddress = globalPropertyAddress(kAudioHardwarePropertyDevices)
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize)
        guard status == noErr else {
            throw CoreAudioPropertyReadError(propertyDescription: "the device list", osStatus: status)
        }
        var deviceIDs = [AudioObjectID](repeating: 0, count: Int(dataSize) / MemoryLayout<AudioObjectID>.size)
        status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceIDs)
        guard status == noErr else {
            throw CoreAudioPropertyReadError(propertyDescription: "the device list", osStatus: status)
        }
        // The list can shrink between the size and the data reads.
        return Array(deviceIDs.prefix(Int(dataSize) / MemoryLayout<AudioObjectID>.size))
    }

    /// The default device's ID, or nil when Core Audio reports none.
    private static func readDefaultDeviceID(_ selector: AudioObjectPropertySelector, propertyDescription: String) throws -> AudioObjectID? {
        var propertyAddress = globalPropertyAddress(selector)
        var deviceID = AudioObjectID(kAudioObjectUnknown)
        var dataSize = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &deviceID)
        guard status == noErr else {
            throw CoreAudioPropertyReadError(propertyDescription: propertyDescription, osStatus: status)
        }
        return deviceID == kAudioObjectUnknown ? nil : deviceID
    }

    /// The device's channel count in one direction, from its stream
    /// configuration (a variable-length `AudioBufferList`).
    private static func readChannelCount(of deviceID: AudioObjectID, scope: AudioObjectPropertyScope) throws -> Int {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(deviceID, &propertyAddress, 0, nil, &dataSize)
        guard status == noErr else {
            throw CoreAudioPropertyReadError(propertyDescription: "a device's channels", osStatus: status)
        }
        guard dataSize > 0 else { return 0 }

        let bufferListStorage = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { bufferListStorage.deallocate() }
        status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &dataSize, bufferListStorage)
        guard status == noErr else {
            throw CoreAudioPropertyReadError(propertyDescription: "a device's channels", osStatus: status)
        }
        let audioBufferList = UnsafeMutableAudioBufferListPointer(bufferListStorage.assumingMemoryBound(to: AudioBufferList.self))
        return audioBufferList.reduce(0) { channelCount, audioBuffer in channelCount + Int(audioBuffer.mNumberChannels) }
    }

    /// A CFString property such as the name or unique identifier. Core Audio
    /// returns it retained, so ownership is taken here.
    private static func readStringProperty(
        _ selector: AudioObjectPropertySelector,
        of deviceID: AudioObjectID,
        propertyDescription: String
    ) throws -> String {
        var propertyAddress = globalPropertyAddress(selector)
        var propertyValue: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &propertyAddress, 0, nil, &dataSize, &propertyValue)
        guard status == noErr, let propertyValue else {
            throw CoreAudioPropertyReadError(propertyDescription: propertyDescription, osStatus: status)
        }
        return propertyValue.takeRetainedValue() as String
    }

    // MARK: - Saved choices

    private static func loadSavedChoice(uniqueIdentifierKey: String, nameKey: String) -> SavedAudioDeviceChoice? {
        guard let uniqueIdentifier = UserDefaults.standard.string(forKey: uniqueIdentifierKey) else { return nil }
        // The name is only for the "isn't connected" line, so a missing one
        // falls back to the identifier rather than losing the choice.
        let name = UserDefaults.standard.string(forKey: nameKey) ?? uniqueIdentifier
        return SavedAudioDeviceChoice(uniqueIdentifier: uniqueIdentifier, name: name)
    }

    private static func save(_ savedChoice: SavedAudioDeviceChoice?, uniqueIdentifierKey: String, nameKey: String) {
        if let savedChoice {
            UserDefaults.standard.set(savedChoice.uniqueIdentifier, forKey: uniqueIdentifierKey)
            UserDefaults.standard.set(savedChoice.name, forKey: nameKey)
        } else {
            UserDefaults.standard.removeObject(forKey: uniqueIdentifierKey)
            UserDefaults.standard.removeObject(forKey: nameKey)
        }
    }
}
