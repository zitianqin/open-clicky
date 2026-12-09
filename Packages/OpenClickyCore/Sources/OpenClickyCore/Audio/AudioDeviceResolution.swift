import Foundation

/// One microphone or speaker the Mac has right now, as Core Audio reports it.
/// The app reads these (it owns the Core Audio calls); this package only decides
/// which one to use.
public struct AudioDevice: Equatable, Hashable, Identifiable, Sendable {
    /// Core Audio's `AudioObjectID` for the device. Only valid while the device
    /// stays connected: a device that is unplugged and plugged back in can come
    /// back with a different one, so it is never saved.
    public let audioObjectID: UInt32
    /// `kAudioDevicePropertyDeviceUID`: stays the same across reconnects and
    /// restarts, so it is what a saved choice matches on.
    public let uniqueIdentifier: String
    public let name: String

    public var id: String { uniqueIdentifier }

    public init(audioObjectID: UInt32, uniqueIdentifier: String, name: String) {
        self.audioObjectID = audioObjectID
        self.uniqueIdentifier = uniqueIdentifier
        self.name = name
    }
}

/// The device the user picked in Settings. The name is kept only so the row can
/// say which device isn't connected while it is away.
public struct SavedAudioDeviceChoice: Equatable, Sendable {
    public let uniqueIdentifier: String
    public let name: String

    public init(uniqueIdentifier: String, name: String) {
        self.uniqueIdentifier = uniqueIdentifier
        self.name = name
    }
}

/// Which device to record from or play to, given what the user saved and what
/// is connected. Recomputed whenever either changes; a consumer compares the
/// new value with the device it is bound to and rebinds only when it differs.
public struct AudioDeviceResolution: Equatable, Sendable {
    /// The device to bind to, or nil when Core Audio reports no usable device
    /// at all (the audio engine is then left on its own default).
    public let deviceToUse: AudioDevice?
    /// True when `deviceToUse` is the system default rather than a saved pick:
    /// either nothing was saved, or the saved device isn't connected.
    public let isUsingSystemDefault: Bool
    /// The saved device's name while it isn't connected, so the row can say so
    /// until it comes back or the user picks again. Nil otherwise.
    public let disconnectedSavedDeviceName: String?

    public init(deviceToUse: AudioDevice?, isUsingSystemDefault: Bool, disconnectedSavedDeviceName: String?) {
        self.deviceToUse = deviceToUse
        self.isUsingSystemDefault = isUsingSystemDefault
        self.disconnectedSavedDeviceName = disconnectedSavedDeviceName
    }

    /// The saved device if it is connected (matched by unique identifier, never
    /// by name or `AudioObjectID`), otherwise the system default.
    /// - Parameters:
    ///   - savedChoice: what the user picked, or nil for "System default".
    ///   - connectedDevices: the devices for this direction (input or output).
    ///   - systemDefaultDeviceUniqueIdentifier: the system's current default
    ///     for this direction, or nil when Core Audio reports none.
    public static func resolve(
        savedChoice: SavedAudioDeviceChoice?,
        connectedDevices: [AudioDevice],
        systemDefaultDeviceUniqueIdentifier: String?
    ) -> AudioDeviceResolution {
        if let savedChoice,
           let savedDevice = connectedDevices.first(where: { $0.uniqueIdentifier == savedChoice.uniqueIdentifier }) {
            return AudioDeviceResolution(
                deviceToUse: savedDevice,
                isUsingSystemDefault: false,
                disconnectedSavedDeviceName: nil
            )
        }

        let systemDefaultDevice = connectedDevices.first { $0.uniqueIdentifier == systemDefaultDeviceUniqueIdentifier }
        return AudioDeviceResolution(
            deviceToUse: systemDefaultDevice,
            isUsingSystemDefault: true,
            disconnectedSavedDeviceName: savedChoice?.name
        )
    }
}
