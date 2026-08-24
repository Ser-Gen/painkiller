import Carbon.HIToolbox
import Foundation

/// Global hotkey via Carbon `RegisterEventHotKey`.
///
/// Deprecated API, but it is the only way to get a system-wide hotkey without an
/// Accessibility permission grant: `NSEvent.addGlobalMonitorForEvents` and
/// `CGEventTap` both require one. Key-down only — which is why the app offers a
/// toggle rather than push-to-talk.
final class HotKey {
    /// C callbacks cannot capture context, so handlers live here keyed by hotkey id.
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var eventHandler: EventHandlerRef?
    private static var nextID: UInt32 = 1

    private var ref: EventHotKeyRef?
    private let id: UInt32

    /// - Returns: nil if the combination is already claimed by another app.
    init?(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        HotKey.installDispatcherIfNeeded()

        id = HotKey.nextID
        HotKey.nextID += 1

        let hotKeyID = EventHotKeyID(signature: OSType(0x4F564C59), id: id) // 'OVLY'
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID,
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, ref != nil else {
            // eventHotKeyExistsErr (-9878) means something else owns the combo.
            FileHandle.standardError.write(
                "Painkiller: failed to register hotkey (OSStatus \(status)) — combination likely in use\n"
                    .data(using: .utf8)!)
            return nil
        }
        HotKey.handlers[id] = handler
    }

    deinit {
        if let ref { UnregisterEventHotKey(ref) }
        HotKey.handlers[id] = nil
    }

    private static func installDispatcherIfNeeded() {
        guard eventHandler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var hkID = EventHotKeyID()
            let st = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                                       EventParamType(typeEventHotKeyID), nil,
                                       MemoryLayout<EventHotKeyID>.size, nil, &hkID)
            guard st == noErr else { return st }
            DispatchQueue.main.async { HotKey.handlers[hkID.id]?() }
            return noErr
        }, 1, &spec, nil, &eventHandler)
    }
}

extension HotKey {
    /// ⌥⌘M — hardcoded by design decision; changing it is a one-line edit plus rebuild.
    static func micToggle(handler: @escaping () -> Void) -> HotKey? {
        HotKey(keyCode: UInt32(kVK_ANSI_M),
               modifiers: UInt32(cmdKey | optionKey),
               handler: handler)
    }
}
