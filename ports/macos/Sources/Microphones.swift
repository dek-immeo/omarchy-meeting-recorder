import CoreAudio
import Combine
import Foundation

struct Microphone: Identifiable {
    let id: String  // Core Audio UID, stable across launches and reconnects.
    let name: String
    let deviceID: AudioDeviceID

    fileprivate static func systemAddress(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    static func available() -> [Microphone] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = systemAddress(kAudioHardwarePropertyDevices)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var devices = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.stride)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return [] }

        return devices.compactMap { device in
            var inputs = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeInput,
                                                    mElement: kAudioObjectPropertyElementMain)
            var bytes: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(device, &inputs, 0, nil, &bytes) == noErr, bytes > 0,
                  let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: device),
                  let name = stringProperty(kAudioObjectPropertyName, of: device) else { return nil }
            return Microphone(id: uid, name: name, deviceID: device)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private static func stringProperty(_ selector: AudioObjectPropertySelector, of device: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }
}

final class MicrophoneList: ObservableObject {
    @Published private(set) var devices: [Microphone] = []
    @Published private var defaultDeviceID = AudioDeviceID(kAudioObjectUnknown)
    private var observedSelectors: [AudioObjectPropertySelector] = []
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }

    init() {
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice] {
            var address = Microphone.systemAddress(selector)
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener) == noErr {
                observedSelectors.append(selector)
            }
        }
        refresh()
    }

    func name(for uid: String) -> String {
        if uid.isEmpty {
            return devices.first { $0.deviceID == defaultDeviceID }?.name ?? "Systemets standardmikrofon"
        }
        return devices.first { $0.id == uid }?.name ?? "Valgt mikrofon er frakoblet"
    }

    private func refresh() {
        devices = Microphone.available()
        var address = Microphone.systemAddress(kAudioHardwarePropertyDefaultInputDevice)
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout.size(ofValue: deviceID))
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        defaultDeviceID = status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    deinit {
        for selector in observedSelectors {
            var address = Microphone.systemAddress(selector)
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener)
        }
    }
}
