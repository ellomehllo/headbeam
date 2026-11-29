import Carbon.HIToolbox
import Foundation

/// System-wide shortcuts via Carbon's RegisterEventHotKey, which (unlike a
/// global NSEvent monitor) needs no Accessibility permission.
enum HotKeys {
    private static var handlers: [UInt32: () -> Void] = [:]
    private static var installed = false
    private static var refs: [EventHotKeyRef?] = []

    static func register(keyCode: Int, id: UInt32, _ handler: @escaping () -> Void) {
        installIfNeeded()
        handlers[id] = handler
        var ref: EventHotKeyRef?
        let hotKeyID = EventHotKeyID(signature: OSType(0x4850_5452), id: id) // 'HPTR'
        let err = RegisterEventHotKey(UInt32(keyCode), UInt32(controlKey | optionKey), hotKeyID,
                                      GetApplicationEventTarget(), 0, &ref)
        if err != noErr { NSLog("HeadPointer: hotkey %u failed to register (%d), another app may own it", id, err) }
        refs.append(ref)
    }

    private static func installIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
            DispatchQueue.main.async { HotKeys.handlers[hk.id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }
}
