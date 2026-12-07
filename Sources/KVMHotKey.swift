import Carbon

final class KVMHotKey {
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private let invoke: () -> Void

    init(invoke: @escaping () -> Void) { self.invoke = invoke }

    func register(_ hotkey: InputRouter.Hotkey) -> OSStatus {
        stop()
        guard let key = hotkey.macKey else { return OSStatus(eventHotKeyInvalidErr) }
        var mods: UInt32 = 0
        if hotkey.flags.contains(.maskControl) { mods |= UInt32(controlKey) }
        if hotkey.flags.contains(.maskAlternate) { mods |= UInt32(optionKey) }
        if hotkey.flags.contains(.maskCommand) { mods |= UInt32(cmdKey) }
        if hotkey.flags.contains(.maskShift) { mods |= UInt32(shiftKey) }
        var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, OSType(kEventParamDirectObject), OSType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == 0x4B415243, id.id == 1 else { return OSStatus(eventNotHandledErr) }
            Unmanaged<KVMHotKey>.fromOpaque(context).takeUnretainedValue().invoke()
            return noErr
        }, 1, &event, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return status }
        let registered = RegisterEventHotKey(UInt32(key), mods, EventHotKeyID(signature: 0x4B415243, id: 1),
                                             target, 0, &registration)
        if registered != noErr { stop() }
        return registered
    }

    func stop() {
        if let registration { UnregisterEventHotKey(registration); self.registration = nil }
        if let handler { RemoveEventHandler(handler); self.handler = nil }
    }

    deinit { stop() }
}
