import Combine
import CoreAudio
import Foundation

/// Mutes the *default input device* at the HAL level, so every app hears silence.
///
/// Deliberately never opens a capture session: writing CoreAudio device properties is
/// not gated by TCC, so the app triggers no microphone permission prompt and lights no
/// orange indicator of its own.
final class MicController: ObservableObject {

    /// How this device can be silenced. Decided per device when we bind to it.
    private enum Strategy {
        case mute                  // kAudioDevicePropertyMute — preferred
        case volume([UInt32])      // per-channel volume scalar — fallback
        case unsupported           // neither: the toggle must say so rather than lie
    }

    @Published private(set) var isMuted = false
    /// True when *some* process holds a capture stream on this device.
    @Published private(set) var isInUse = false
    @Published private(set) var isSupported = true
    @Published private(set) var deviceName = "—"

    private var device = AudioObjectID(kAudioObjectUnknown)
    private var strategy = Strategy.unsupported
    private var savedVolumes: [UInt32: Float32] = [:]
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init() {
        observeDefaultDeviceChanges()
        bindToDefaultInput()
    }

    deinit { removeDeviceListeners() }

    // MARK: - Public

    func toggle() { setMuted(!isMuted) }

    func setMuted(_ muted: Bool) {
        guard device != kAudioObjectUnknown else { return }
        switch strategy {
        case .mute:
            var addr = Self.muteAddress
            var value: UInt32 = muted ? 1 : 0
            let st = AudioObjectSetPropertyData(device, &addr, 0, nil,
                                                UInt32(MemoryLayout<UInt32>.size), &value)
            if st == noErr { isMuted = muted }

        case .volume(let channels):
            if muted { savedVolumes = channels.reduce(into: [:]) { $0[$1] = volume(channel: $1) } }
            var ok = false
            for ch in channels {
                let target: Float32 = muted ? 0 : (savedVolumes[ch] ?? 1)
                if setVolume(target, channel: ch) { ok = true }
            }
            if ok { isMuted = muted }

        case .unsupported:
            break
        }
    }

    // MARK: - Device binding

    private func bindToDefaultInput() {
        removeDeviceListeners()

        device = Self.defaultInputDevice()
        guard device != kAudioObjectUnknown else {
            strategy = .unsupported
            isSupported = false
            deviceName = "no input device"
            isMuted = false
            isInUse = false
            return
        }

        deviceName = Self.name(of: device) ?? "input device"
        strategy = resolveStrategy()
        isSupported = !isUnsupported

        // Adopt the new device's *actual* state rather than forcing the previous one:
        // forcing surprises you when the device you just plugged in was already muted.
        refreshMuted()
        refreshInUse()

        // React to mutes performed elsewhere (Control Center, another utility).
        addListener(device, Self.muteAddress) { [weak self] _, _ in self?.refreshMuted() }
        // React to any process starting/stopping capture on this device.
        addListener(device, Self.runningSomewhereAddress) { [weak self] _, _ in self?.refreshInUse() }
    }

    private var isUnsupported: Bool {
        if case .unsupported = strategy { return true }
        return false
    }

    private func resolveStrategy() -> Strategy {
        var muteAddr = Self.muteAddress
        if AudioObjectHasProperty(device, &muteAddr) {
            var settable = DarwinBoolean(false)
            if AudioObjectIsPropertySettable(device, &muteAddr, &settable) == noErr, settable.boolValue {
                return .mute
            }
        }
        let channels = inputChannels().filter { ch in
            var addr = Self.volumeAddress(channel: ch)
            guard AudioObjectHasProperty(device, &addr) else { return false }
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(device, &addr, &settable) == noErr && settable.boolValue
        }
        return channels.isEmpty ? .unsupported : .volume(channels)
    }

    // MARK: - Reads

    private func refreshMuted() {
        switch strategy {
        case .mute:
            var addr = Self.muteAddress
            isMuted = (Self.read(UInt32.self, device, &addr) ?? 0) != 0
        case .volume(let channels):
            isMuted = channels.allSatisfy { (volume(channel: $0) ?? 1) < 0.001 }
        case .unsupported:
            isMuted = false
        }
    }

    private func refreshInUse() {
        var addr = Self.runningSomewhereAddress
        isInUse = (Self.read(UInt32.self, device, &addr) ?? 0) != 0
    }

    private func volume(channel: UInt32) -> Float32? {
        var addr = Self.volumeAddress(channel: channel)
        return Self.read(Float32.self, device, &addr)
    }

    private func setVolume(_ value: Float32, channel: UInt32) -> Bool {
        var addr = Self.volumeAddress(channel: channel)
        var v = value
        return AudioObjectSetPropertyData(device, &addr, 0, nil,
                                          UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    /// Channel elements are 1-based; element 0 is the master control.
    private func inputChannels() -> [UInt32] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &addr, 0, nil, &size) == noErr, size > 0
        else { return [] }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &addr, 0, nil, &size, raw) == noErr else { return [] }

        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let total = list.reduce(UInt32(0)) { $0 + $1.mNumberChannels }
        return total > 0 ? Array(1...total) : []
    }

    // MARK: - Listeners

    private func observeDefaultDeviceChanges() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.bindToDefaultInput()
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                            &addr, DispatchQueue.main, block)
    }

    private func addListener(_ object: AudioObjectID,
                             _ address: AudioObjectPropertyAddress,
                             _ block: @escaping AudioObjectPropertyListenerBlock) {
        var addr = address
        if AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block) == noErr {
            listeners.append((object, address, block))
        }
    }

    private func removeDeviceListeners() {
        for (object, address, block) in listeners {
            var addr = address
            AudioObjectRemovePropertyListenerBlock(object, &addr, DispatchQueue.main, block)
        }
        listeners.removeAll()
    }

    // MARK: - CoreAudio helpers

    private static let muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioObjectPropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain)

    private static let runningSomewhereAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static func volumeAddress(channel: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                   mScope: kAudioObjectPropertyScopeInput,
                                   mElement: channel)
    }

    private static func read<T>(_ type: T.Type, _ object: AudioObjectID,
                                _ addr: inout AudioObjectPropertyAddress) -> T? {
        guard AudioObjectHasProperty(object, &addr) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let out = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { out.deallocate() }
        guard AudioObjectGetPropertyData(object, &addr, 0, nil, &size, out) == noErr else { return nil }
        return out.pointee
    }

    private static func defaultInputDevice() -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        return read(AudioObjectID.self, AudioObjectID(kAudioObjectSystemObject), &addr)
            ?? AudioObjectID(kAudioObjectUnknown)
    }

    private static func name(of device: AudioObjectID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(device, &addr) else { return nil }
        var size = UInt32(MemoryLayout<CFString?>.size)
        var cfName: CFString?
        let st = withUnsafeMutablePointer(to: &cfName) { ptr in
            AudioObjectGetPropertyData(device, &addr, 0, nil, &size, ptr)
        }
        guard st == noErr else { return nil }
        return cfName as String?
    }
}
