//
//  MicrophoneUseMonitor.swift
//  OpenClicky
//
//  Which other apps are capturing audio right now (a FaceTime, Zoom or Meet
//  call, a voice memo), so OpenClicky can stay quiet during calls. Only the
//  fact that a process is recording and the app's name are read, never audio.
//

import AppKit
import Combine
import CoreAudio
import Darwin
import OpenClickyCore
import os

/// Created once by CompanionManager: the single source of truth for whether
/// another app is using a microphone.
///
/// Core Audio lists every process connected to it as a process object with
/// `kAudioProcessPropertyIsRunningInput`, but listeners on that property
/// never fire (measured on macOS 27.2). So this listens to what does fire:
/// - `kAudioDevicePropertyDeviceIsRunningSomewhere` on every microphone,
///   about 0.1 s after any process starts or stops capturing on it (measured;
///   it also fired for another process starting while OpenClicky's own
///   engine ran). Re-registered whenever the microphone list changes.
/// - `kAudioHardwarePropertyProcessObjectList`, when a process connects to
///   Core Audio or exits.
/// - OpenClicky's own capture engine stopping (`ownMicrophoneCaptureStopped`).
///   Another app stopping while OpenClicky's engine runs leaves the device
///   running, so nothing fires (measured); the re-read when OpenClicky's
///   engine stops catches it. Quiet mode may therefore end late, by at most
///   one push-to-talk press, but never ends wrongly.
/// Each event re-reads `IsRunningInput` for every process and rebuilds a
/// `MicrophoneUseState` (OpenClickyCore), which leaves out OpenClicky's own
/// process. No polling.
///
/// Process objects are documented without an OS version, and this was only
/// measured on macOS 27. If Core Audio can't list or watch them (an older
/// macOS, or an error), it fails soft: nobody counts as using the
/// microphone, so OpenClicky keeps speaking, and the setting's row says why.
///
/// App-lifetime: the system listener is never removed, because this object
/// lives until OpenClicky quits.
@MainActor
final class MicrophoneUseMonitor: ObservableObject {
    private static let logger = Logger(subsystem: "com.openclicky.OpenClicky", category: "MicrophoneUseMonitor")

    /// How many parents to walk up from a recording process looking for its
    /// app. A browser or Electron helper is one or two levels below its app;
    /// a command-line recorder is a few shells below its terminal (six in the
    /// spike). The walk stops earlier at launchd, so this only bounds it.
    private static let maximumParentProcessesToWalk = 10

    /// The other processes capturing audio right now.
    @Published private(set) var microphoneUseState = MicrophoneUseState.nobodyElseIsUsingTheMicrophone
    /// The names of the apps behind `microphoneUseState`'s processes, in the
    /// same order (see `MicrophoneUserDisplayName`).
    @Published private(set) var microphoneUserNames: [String] = []

    /// Set once if a listener couldn't be added: changes may then go unseen.
    @Published private var listenerFailureExplanation: String?
    /// Set while the process list can't be read; cleared by the next good read.
    @Published private var processListReadFailureExplanation: String?

    /// Why OpenClicky can't tell whether another app is using the
    /// microphone, or nil. Shown under the "Stay quiet during calls" toggle.
    var monitoringFailureExplanation: String? {
        processListReadFailureExplanation ?? listenerFailureExplanation
    }

    /// Whether `monitoringFailureExplanation` is set, now and as it changes:
    /// what must fail closed (`mayAnotherAppHearPublisher`) can't trust
    /// `microphoneUseState` while it is.
    private var isMonitoringFailingPublisher: AnyPublisher<Bool, Never> {
        $processListReadFailureExplanation
            .combineLatest($listenerFailureExplanation)
            .map { processListReadFailureExplanation, listenerFailureExplanation in
                processListReadFailureExplanation != nil || listenerFailureExplanation != nil
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    /// Whether another app may hear what OpenClicky says or shows
    /// (`MicrophoneUseState.mayAnotherAppHear`: using the microphone, or
    /// this monitor failing), now and as it changes. The one source for
    /// hiding someone else's text from a call: the meeting heads-up's spoken
    /// line, its caption and VoiceOver, and the shelf card's details.
    var mayAnotherAppHearPublisher: AnyPublisher<Bool, Never> {
        $microphoneUseState
            .combineLatest(isMonitoringFailingPublisher)
            .map { microphoneUseState, isMonitoringFailing in
                microphoneUseState.mayAnotherAppHear(isMonitoringFailing: isMonitoringFailing)
            }
            .removeDuplicates()
            .eraseToAnyPublisher()
    }

    private let ownProcessIdentifier = getpid()
    /// The listener block added to each microphone, kept so it can be removed
    /// with the same block when the microphone goes away.
    private var deviceRunningListenerBlocksByDeviceID: [AudioObjectID: AudioObjectPropertyListenerBlock] = [:]
    private var connectedMicrophonesCancellable: AnyCancellable?
    private var ownMicrophoneCaptureStoppedCancellable: AnyCancellable?

    init(audioDeviceCatalog: AudioDeviceCatalog, ownMicrophoneCaptureStopped: AnyPublisher<Void, Never>) {
        startListeningForProcessListChanges()
        // The catalog is the one reader of the device list. Its current
        // value comes first, which registers the initial listeners and does
        // the first read; the sink
        // receives each new value before the catalog's property holds it, so
        // the value is used rather than read back.
        connectedMicrophonesCancellable = audioDeviceCatalog.$connectedMicrophones
            .removeDuplicates()
            .sink { [weak self] connectedMicrophones in
                self?.watchRunningState(of: connectedMicrophones)
            }
        ownMicrophoneCaptureStoppedCancellable = ownMicrophoneCaptureStopped
            .sink { [weak self] in
                self?.rereadMicrophoneUse()
            }
    }

    // MARK: - Listening

    private func startListeningForProcessListChanges() {
        var propertyAddress = Self.globalPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &propertyAddress,
            DispatchQueue.main
        ) { [weak self] _, _ in
            MainActor.assumeIsolated {
                self?.rereadMicrophoneUse()
            }
        }
        if status != noErr {
            print("❌ MicrophoneUseMonitor: couldn't watch the list of audio processes: OSStatus \(status)")
            listenerFailureExplanation = "OpenClicky may not notice apps starting to use the microphone (Core Audio error \(status))."
        }
    }

    /// Adds the running-state listener to microphones that don't have one and
    /// removes it from those that are gone. Every change is followed by a
    /// re-read, since a microphone plugged in mid-call may already be running.
    private func watchRunningState(of connectedMicrophones: [AudioDevice]) {
        let connectedDeviceIDs = Set(connectedMicrophones.map { AudioObjectID($0.audioObjectID) })

        for (watchedDeviceID, listenerBlock) in deviceRunningListenerBlocksByDeviceID where !connectedDeviceIDs.contains(watchedDeviceID) {
            var propertyAddress = Self.globalPropertyAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
            let status = AudioObjectRemovePropertyListenerBlock(watchedDeviceID, &propertyAddress, DispatchQueue.main, listenerBlock)
            if status != noErr {
                // Expected when the device was unplugged: Core Audio already
                // dropped the object and its listeners with it.
                print("🎙️ MicrophoneUseMonitor: a removed microphone's listener was already gone (OSStatus \(status))")
            }
            deviceRunningListenerBlocksByDeviceID[watchedDeviceID] = nil
        }

        for deviceID in connectedDeviceIDs where deviceRunningListenerBlocksByDeviceID[deviceID] == nil {
            let listenerBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                MainActor.assumeIsolated {
                    self?.rereadMicrophoneUse()
                }
            }
            var propertyAddress = Self.globalPropertyAddress(kAudioDevicePropertyDeviceIsRunningSomewhere)
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &propertyAddress, DispatchQueue.main, listenerBlock)
            if status == noErr {
                deviceRunningListenerBlocksByDeviceID[deviceID] = listenerBlock
            } else {
                print("❌ MicrophoneUseMonitor: couldn't watch a microphone's running state: OSStatus \(status)")
                listenerFailureExplanation = "OpenClicky may not notice apps starting to use a microphone (Core Audio error \(status))."
            }
        }

        rereadMicrophoneUse()
    }

    // MARK: - Reading

    /// Reads every Core Audio process and republishes only on change. The
    /// names are looked up only then too, so most events cost one cheap pass
    /// over a few dozen process objects.
    private func rereadMicrophoneUse() {
        let processObjectIDs: [AudioObjectID]
        do {
            processObjectIDs = try Self.readProcessObjectIDs()
        } catch {
            print("❌ MicrophoneUseMonitor: \(error.localizedDescription)")
            processListReadFailureExplanation = "OpenClicky can't tell when other apps use the microphone: \(error.localizedDescription)."
            publish(.nobodyElseIsUsingTheMicrophone)
            return
        }
        if processListReadFailureExplanation != nil {
            processListReadFailureExplanation = nil
        }
        let processReadings = processObjectIDs.compactMap(Self.readProcess)
        publish(MicrophoneUseState(processReadings: processReadings, ownProcessIdentifier: ownProcessIdentifier))
    }

    private func publish(_ newMicrophoneUseState: MicrophoneUseState) {
        guard newMicrophoneUseState != microphoneUseState else { return }
        let bundleIdentifiers = newMicrophoneUseState.otherProcessesUsingMicrophone.map { $0.bundleIdentifier ?? "no bundle ID" }
        Self.logger.info("Other processes using the microphone: \(bundleIdentifiers.count, privacy: .public) (\(bundleIdentifiers.joined(separator: ", "), privacy: .private))")
        microphoneUserNames = newMicrophoneUseState.otherProcessesUsingMicrophone.map(Self.displayName(of:))
        microphoneUseState = newMicrophoneUseState
    }

    private static func readProcessObjectIDs() throws -> [AudioObjectID] {
        var propertyAddress = globalPropertyAddress(kAudioHardwarePropertyProcessObjectList)
        var dataSize: UInt32 = 0
        var status = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize)
        guard status == noErr else {
            throw MicrophoneUseReadError(osStatus: status)
        }
        var processObjectIDs = [AudioObjectID](repeating: 0, count: Int(dataSize) / MemoryLayout<AudioObjectID>.size)
        status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &processObjectIDs)
        guard status == noErr else {
            throw MicrophoneUseReadError(osStatus: status)
        }
        // The list can shrink between the size and the data reads.
        return Array(processObjectIDs.prefix(Int(dataSize) / MemoryLayout<AudioObjectID>.size))
    }

    /// One process's identifier, bundle identifier and input state, or nil
    /// when even its identifier can't be read: it exited after the list was
    /// read, and the list change that follows triggers another re-read.
    private static func readProcess(_ processObjectID: AudioObjectID) -> AudioClientProcessReading? {
        guard let processIdentifier: pid_t = readScalarProperty(kAudioProcessPropertyPID, of: processObjectID) else {
            return nil
        }
        let isRunningInput: UInt32? = readScalarProperty(kAudioProcessPropertyIsRunningInput, of: processObjectID)
        return AudioClientProcessReading(
            processIdentifier: processIdentifier,
            bundleIdentifier: readBundleIdentifier(of: processObjectID),
            isRunningInput: isRunningInput.map { $0 != 0 }
        )
    }

    private static func readScalarProperty<Value: BinaryInteger & BitwiseCopyable>(_ selector: AudioObjectPropertySelector, of processObjectID: AudioObjectID) -> Value? {
        var propertyAddress = globalPropertyAddress(selector)
        var value: Value = 0
        var dataSize = UInt32(MemoryLayout<Value>.size)
        let status = AudioObjectGetPropertyData(processObjectID, &propertyAddress, 0, nil, &dataSize, &value)
        return status == noErr ? value : nil
    }

    /// Core Audio returns the bundle identifier retained, so ownership is
    /// taken here. An empty one (a command-line tool) counts as none.
    private static func readBundleIdentifier(of processObjectID: AudioObjectID) -> String? {
        var propertyAddress = globalPropertyAddress(kAudioProcessPropertyBundleID)
        var propertyValue: Unmanaged<CFString>?
        var dataSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(processObjectID, &propertyAddress, 0, nil, &dataSize, &propertyValue)
        guard status == noErr, let propertyValue else { return nil }
        let bundleIdentifier = propertyValue.takeRetainedValue() as String
        return bundleIdentifier.isEmpty ? nil : bundleIdentifier
    }

    private static func globalPropertyAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    // MARK: - Naming

    /// Gathers the running apps from the process up its parents, and the
    /// installed app for its bundle identifier, for
    /// `MicrophoneUserDisplayName` to choose from. There is no public API for
    /// the app responsible for a helper process, so parents stand in for it.
    private static func displayName(of microphoneUsingProcess: MicrophoneUsingProcess) -> String {
        var runningAppsFromProcessUpward: [MicrophoneUserDisplayName.RunningAppCandidate] = []
        var processIdentifier = microphoneUsingProcess.processIdentifier
        for _ in 0..<maximumParentProcessesToWalk {
            // launchd (1) and the kernel (0) are where the walk ends.
            guard processIdentifier > 1 else { break }
            if let runningApplication = NSRunningApplication(processIdentifier: processIdentifier),
               let localizedName = runningApplication.localizedName {
                runningAppsFromProcessUpward.append(.init(
                    localizedName: localizedName,
                    isRegularApp: runningApplication.activationPolicy == .regular
                ))
            }
            guard let parentProcessIdentifier = parentProcessIdentifier(of: processIdentifier) else { break }
            processIdentifier = parentProcessIdentifier
        }

        // The name Finder shows (localized, the bundle's display name), not
        // the bundle's file name, which can differ (VoiceMemos.app is
        // "Voice Memos").
        let installedAppName = microphoneUsingProcess.bundleIdentifier
            .flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
            .map { FileManager.default.displayName(atPath: $0.path) }

        return MicrophoneUserDisplayName.displayName(
            bundleIdentifier: microphoneUsingProcess.bundleIdentifier,
            runningAppsFromProcessUpward: runningAppsFromProcessUpward,
            installedAppNameForBundleIdentifier: installedAppName
        )
    }

    /// The parent's process identifier from the kernel, or nil when the
    /// process has exited (the walk then ends with what it found).
    private static func parentProcessIdentifier(of processIdentifier: pid_t) -> pid_t? {
        var processInformation = kinfo_proc()
        var processInformationSize = MemoryLayout<kinfo_proc>.size
        var managementInformationBase: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, processIdentifier]
        let result = sysctl(&managementInformationBase, UInt32(managementInformationBase.count), &processInformation, &processInformationSize, nil, 0)
        guard result == 0, processInformationSize > 0 else { return nil }
        return processInformation.kp_eproc.e_ppid
    }
}

/// The process list couldn't be read from Core Audio.
private struct MicrophoneUseReadError: LocalizedError {
    let osStatus: OSStatus

    var errorDescription: String? {
        "Couldn't read the list of audio processes (Core Audio error \(osStatus))"
    }
}
