import Combine
import CoreAudio
import Foundation

/// Mutes **every** input device at the HAL level, so every app hears silence.
///
/// Deliberately never opens a capture session: writing CoreAudio device properties is
/// not gated by TCC, so the app triggers no microphone permission prompt and lights no
/// orange indicator of its own.
///
/// **Why all devices and not the default one.** `kAudioHardwarePropertyDefaultInputDevice`
/// is a *system* preference. An app is free to ignore it and open a specific device by
/// UID — Zoom, Meet, Teams and Discord all remember a device across launches and keep
/// using it after macOS switches the default (plugging in a headset does exactly that).
/// Muting only the default therefore silences a device nobody is recording from while
/// the call keeps hearing you, and the pill names that same wrong device. There is no API
/// for "the device this other process is capturing from", so the only correct answer is
/// to mute all of them.
final class MicController: ObservableObject {

    /// How one device can be silenced. Decided per device when we bind to it.
    private enum Strategy {
        case mute                  // kAudioDevicePropertyMute — preferred
        case volume([UInt32])      // per-channel volume scalar — fallback
        case unsupported           // neither: the toggle must say so rather than lie
    }

    /// One input device's observable state, reduced to what the UI decisions need.
    /// Pure value type so the aggregation rules below can be tested without hardware.
    struct DeviceState: Equatable {
        let name: String
        let controllable: Bool
        let muted: Bool
        let running: Bool
        let isDefault: Bool
    }

    @Published private(set) var isMuted = false
    /// True when *some* process holds a capture stream on *any* input device.
    @Published private(set) var isInUse = false
    @Published private(set) var isSupported = true
    /// Short label for the pill: the device actually capturing, if any.
    @Published private(set) var deviceName = "—"
    /// Multi-line breakdown for the tooltip — every device, and which one is live.
    @Published private(set) var deviceReport = ""

    private struct Managed {
        let id: AudioObjectID
        let name: String
        let strategy: Strategy
        var savedVolumes: [UInt32: Float32] = [:]
    }

    private var devices: [Managed] = []

    /// What the *user* last asked for, as opposed to what the hardware currently reports.
    /// Kept so that a device appearing mid-call — a headset connecting, a virtual device
    /// spawned by the meeting app — is muted on arrival instead of silently re-opening
    /// the mic on someone who believes they are muted.
    private var desiredMuted = false

    private var deviceListeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var systemListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []

    init() {
        observeHardwareChanges()
        rebind(adoptHardwareState: true)
    }

    deinit {
        removeDeviceListeners()
        removeSystemListeners()
    }

    // MARK: - Public

    func toggle() { setMuted(!isMuted) }

    func setMuted(_ muted: Bool) {
        desiredMuted = muted
        for index in devices.indices { apply(muted, to: index) }
        refresh()
    }

    // MARK: - Applying

    private func apply(_ muted: Bool, to index: Int) {
        let device = devices[index]
        switch device.strategy {
        case .mute:
            var addr = Self.muteAddress
            var value: UInt32 = muted ? 1 : 0
            _ = AudioObjectSetPropertyData(device.id, &addr, 0, nil,
                                           UInt32(MemoryLayout<UInt32>.size), &value)

        case .volume(let channels):
            // Capture the pre-mute levels once per mute, not on every re-application:
            // re-muting an already-muted device would otherwise save zeroes and lose
            // the levels the user had.
            if muted, devices[index].savedVolumes.isEmpty {
                devices[index].savedVolumes = channels.reduce(into: [:]) {
                    $0[$1] = volume(device.id, channel: $1)
                }
            }
            for channel in channels {
                let target: Float32 = muted ? 0 : (devices[index].savedVolumes[channel] ?? 1)
                _ = setVolume(target, device.id, channel: channel)
            }
            if !muted { devices[index].savedVolumes = [:] }

        case .unsupported:
            break
        }
    }

    // MARK: - Device binding

    /// Rebuilds the managed set from the current hardware. Called at launch and whenever
    /// the device list or the default input changes.
    private func rebind(adoptHardwareState: Bool) {
        removeDeviceListeners()

        devices = Self.inputDevices().map { id in
            Managed(id: id,
                    name: Self.name(of: id) ?? "input device",
                    strategy: resolveStrategy(id))
        }

        if adoptHardwareState {
            // At launch, believe the hardware: forcing a state would surprise you when a
            // device you had already muted elsewhere flipped back on.
            desiredMuted = Self.aggregateMuted(states())
        } else if desiredMuted {
            // A device arrived while muted. Mute it too, or connecting a headset
            // mid-call quietly un-mutes you while the pill still says "Muted".
            for index in devices.indices { apply(true, to: index) }
        }

        for device in devices {
            addDeviceListener(device.id, Self.muteAddress) { [weak self] _, _ in self?.refresh() }
            addDeviceListener(device.id, Self.runningSomewhereAddress) { [weak self] _, _ in self?.refresh() }
            for channel in Self.volumeChannels(of: device.strategy) {
                addDeviceListener(device.id, Self.volumeAddress(channel: channel)) {
                    [weak self] _, _ in self?.refresh()
                }
            }
        }

        refresh()
    }

    private func resolveStrategy(_ id: AudioObjectID) -> Strategy {
        var muteAddr = Self.muteAddress
        if AudioObjectHasProperty(id, &muteAddr) {
            var settable = DarwinBoolean(false)
            if AudioObjectIsPropertySettable(id, &muteAddr, &settable) == noErr, settable.boolValue {
                return .mute
            }
        }
        let channels = Self.inputChannels(of: id).filter { channel in
            var addr = Self.volumeAddress(channel: channel)
            guard AudioObjectHasProperty(id, &addr) else { return false }
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(id, &addr, &settable) == noErr && settable.boolValue
        }
        return channels.isEmpty ? .unsupported : .volume(channels)
    }

    private static func volumeChannels(of strategy: Strategy) -> [UInt32] {
        if case .volume(let channels) = strategy { return channels }
        return []
    }

    // MARK: - Reads

    private func states() -> [DeviceState] {
        let def = Self.defaultInputDevice()
        return devices.map { device in
            DeviceState(name: device.name,
                        controllable: !Self.isUnsupported(device.strategy),
                        muted: muted(device),
                        running: running(device.id),
                        isDefault: device.id == def)
        }
    }

    private func refresh() {
        let states = states()
        let muted = Self.aggregateMuted(states)
        let inUse = Self.aggregateInUse(states)
        let supported = Self.anyControllable(states)
        let name = Self.summaryName(states)
        let report = Self.report(states)

        // Assign only on change: each of these is @Published, and a listener storm from
        // several devices at once would otherwise redraw the panel for nothing.
        if muted != isMuted { isMuted = muted }
        if inUse != isInUse { isInUse = inUse }
        if supported != isSupported { isSupported = supported }
        if name != deviceName { deviceName = name }
        if report != deviceReport { deviceReport = report }
    }

    private func muted(_ device: Managed) -> Bool {
        switch device.strategy {
        case .mute:
            var addr = Self.muteAddress
            return (Self.read(UInt32.self, device.id, &addr) ?? 0) != 0
        case .volume(let channels):
            return channels.allSatisfy { (volume(device.id, channel: $0) ?? 1) < 0.001 }
        case .unsupported:
            return false
        }
    }

    private func running(_ id: AudioObjectID) -> Bool {
        var addr = Self.runningSomewhereAddress
        return (Self.read(UInt32.self, id, &addr) ?? 0) != 0
    }

    private static func isUnsupported(_ strategy: Strategy) -> Bool {
        if case .unsupported = strategy { return true }
        return false
    }

    private func volume(_ id: AudioObjectID, channel: UInt32) -> Float32? {
        var addr = Self.volumeAddress(channel: channel)
        return Self.read(Float32.self, id, &addr)
    }

    private func setVolume(_ value: Float32, _ id: AudioObjectID, channel: UInt32) -> Bool {
        var addr = Self.volumeAddress(channel: channel)
        var v = value
        return AudioObjectSetPropertyData(id, &addr, 0, nil,
                                          UInt32(MemoryLayout<Float32>.size), &v) == noErr
    }

    // MARK: - Aggregation
    //
    // Pure functions over DeviceState, in the same spirit as `TimerModel.blinkPhase` and
    // `DiskMonitor`'s statics: the interesting rules stay measurable without hardware.

    /// Muted only when *every* controllable device is muted. Anything weaker would show
    /// "Muted" while a device somewhere is still listening — the exact lie this class
    /// exists to prevent. Devices with no mute or volume control cannot be counted; they
    /// surface through `isSupported` instead.
    static func aggregateMuted(_ states: [DeviceState]) -> Bool {
        let controllable = states.filter(\.controllable)
        guard !controllable.isEmpty else { return false }
        return controllable.allSatisfy(\.muted)
    }

    /// In use if *any* device is capturing, including one we cannot mute — being heard
    /// through a device we do not control is precisely when you need to know.
    static func aggregateInUse(_ states: [DeviceState]) -> Bool {
        states.contains(where: \.running)
    }

    static func anyControllable(_ states: [DeviceState]) -> Bool {
        states.contains(where: \.controllable)
    }

    /// The name worth showing in one line. A device that is actually capturing beats the
    /// system default, because the capturing one is what the call can hear.
    static func summaryName(_ states: [DeviceState]) -> String {
        guard !states.isEmpty else { return "no input device" }
        let focus = states.first(where: \.running) ?? states.first(where: \.isDefault) ?? states[0]
        let others = states.count - 1
        return others > 0 ? "\(focus.name) +\(others)" : focus.name
    }

    static func report(_ states: [DeviceState]) -> String {
        guard !states.isEmpty else { return "No input device" }
        return states.map { state -> String in
            var flags: [String] = [state.muted ? "muted" : "open"]
            if state.running { flags.append("capturing") }
            if !state.controllable { flags = ["no mute or volume control"] }
            if state.isDefault { flags.append("default") }
            return "• \(state.name) — \(flags.joined(separator: ", "))"
        }.joined(separator: "\n")
    }

    // MARK: - Listeners

    private func observeHardwareChanges() {
        // The device list itself: a headset connecting or a virtual device appearing has
        // to pull the new device into the managed set, not just change the default.
        addSystemListener(Self.devicesAddress) { [weak self] _, _ in
            self?.rebind(adoptHardwareState: false)
        }
        addSystemListener(Self.defaultInputAddress) { [weak self] _, _ in self?.refresh() }
    }

    private func addSystemListener(_ address: AudioObjectPropertyAddress,
                                   _ block: @escaping AudioObjectPropertyListenerBlock) {
        var addr = address
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                               &addr, DispatchQueue.main, block) == noErr {
            systemListeners.append((address, block))
        }
    }

    private func addDeviceListener(_ object: AudioObjectID,
                                   _ address: AudioObjectPropertyAddress,
                                   _ block: @escaping AudioObjectPropertyListenerBlock) {
        var addr = address
        if AudioObjectAddPropertyListenerBlock(object, &addr, DispatchQueue.main, block) == noErr {
            deviceListeners.append((object, address, block))
        }
    }

    private func removeDeviceListeners() {
        for (object, address, block) in deviceListeners {
            var addr = address
            AudioObjectRemovePropertyListenerBlock(object, &addr, DispatchQueue.main, block)
        }
        deviceListeners.removeAll()
    }

    private func removeSystemListeners() {
        for (address, block) in systemListeners {
            var addr = address
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject),
                                                   &addr, DispatchQueue.main, block)
        }
        systemListeners.removeAll()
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

    private static let devicesAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)

    private static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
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
        var addr = defaultInputAddress
        return read(AudioObjectID.self, AudioObjectID(kAudioObjectSystemObject), &addr)
            ?? AudioObjectID(kAudioObjectUnknown)
    }

    /// Every device with at least one input channel, default or not.
    static func inputDevices() -> [AudioObjectID] {
        var addr = devicesAddress
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &addr, 0, nil, &size) == noErr, size > 0
        else { return [] }
        var ids = [AudioObjectID](repeating: AudioObjectID(kAudioObjectUnknown),
                                  count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size, &ids) == noErr
        else { return [] }
        return ids.filter { !inputChannels(of: $0).isEmpty }
    }

    /// Channel elements are 1-based; element 0 is the master control.
    private static func inputChannels(of id: AudioObjectID) -> [UInt32] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0
        else { return [] }

        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size),
                                                   alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return [] }

        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let total = list.reduce(UInt32(0)) { $0 + $1.mNumberChannels }
        return total > 0 ? Array(1...total) : []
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
