import AudioToolbox
import CoreAudio
import Foundation

struct OutputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
}

/// System output devices and their master volume / mute.
enum AudioDevices {
    static func defaultOutput() -> AudioDeviceID {
        CA.get(CA.system, kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID(kAudioObjectUnknown))
            ?? AudioDeviceID(kAudioObjectUnknown)
    }

    static func setDefaultOutput(_ id: AudioDeviceID) {
        CA.set(CA.system, kAudioHardwarePropertyDefaultOutputDevice, value: id)
        // Keep alerts/UI sounds on the same device, like the system sound menu does.
        CA.set(CA.system, kAudioHardwarePropertyDefaultSystemOutputDevice, value: id)
    }

    static func uid(_ id: AudioDeviceID) -> String? {
        CA.getString(id, kAudioDevicePropertyDeviceUID)
    }

    static func name(_ id: AudioDeviceID) -> String {
        CA.getString(id, kAudioObjectPropertyName) ?? "Устройство \(id)"
    }

    static func streamCount(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        CA.getArray(id, kAudioDevicePropertyStreams, scope: scope, of: AudioStreamID.self).count
    }

    static func outputDevices() -> [OutputDevice] {
        let ids = CA.getArray(CA.system, kAudioHardwarePropertyDevices, of: AudioDeviceID.self)
        return ids.compactMap { id in
            guard streamCount(id, scope: kAudioObjectPropertyScopeOutput) > 0 else { return nil }
            if let hidden = CA.get(id, kAudioDevicePropertyIsHidden, initial: UInt32(0)), hidden != 0 { return nil }
            guard let uid = uid(id) else { return nil }
            return OutputDevice(id: id, uid: uid, name: name(id))
        }
    }

    // MARK: Master volume

    static func volume(_ id: AudioDeviceID) -> Float? {
        CA.get(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
               scope: kAudioObjectPropertyScopeOutput, initial: Float32(0))
    }

    static func canSetVolume(_ id: AudioDeviceID) -> Bool {
        CA.isSettable(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: kAudioObjectPropertyScopeOutput)
    }

    static func setVolume(_ id: AudioDeviceID, _ value: Float) {
        CA.set(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
               scope: kAudioObjectPropertyScopeOutput, value: Float32(max(0, min(1, value))))
    }

    static func isMuted(_ id: AudioDeviceID) -> Bool {
        (CA.get(id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, initial: UInt32(0)) ?? 0) != 0
    }

    static func canMute(_ id: AudioDeviceID) -> Bool {
        CA.isSettable(id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput)
    }

    static func setMuted(_ id: AudioDeviceID, _ muted: Bool) {
        CA.set(id, kAudioDevicePropertyMute, scope: kAudioObjectPropertyScopeOutput, value: UInt32(muted ? 1 : 0))
    }
}
