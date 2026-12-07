// See THIRD-PARTY-NOTICES.txt for upstream attribution.

import AppKit
import IOKit.hidsystem

enum MediaKey {
    private static let auxControlButtonsSubtype: Int16 = 8
    private static let keyDownState = 0xA
    private static let keyUpState = 0xB

    static let choices = ["PLAY", "FAST", "REWIND", "NEXT", "PREVIOUS", "SOUND_DOWN", "SOUND_UP", "MUTE"]
    static let codes: [String: Int] = [
        "SOUND_UP": Int(NX_KEYTYPE_SOUND_UP),
        "SOUND_DOWN": Int(NX_KEYTYPE_SOUND_DOWN),
        "MUTE": Int(NX_KEYTYPE_MUTE),
        "BRIGHTNESS_UP": Int(NX_KEYTYPE_BRIGHTNESS_UP),
        "BRIGHTNESS_DOWN": Int(NX_KEYTYPE_BRIGHTNESS_DOWN),
        "CONTRAST_UP": Int(NX_KEYTYPE_CONTRAST_UP),
        "CONTRAST_DOWN": Int(NX_KEYTYPE_CONTRAST_DOWN),
        "POWER": Int(NX_POWER_KEY),
        "LAUNCH_PANEL": Int(NX_KEYTYPE_LAUNCH_PANEL),
        "VIDMIRROR": Int(NX_KEYTYPE_VIDMIRROR),
        "PLAY": Int(NX_KEYTYPE_PLAY),
        "EJECT": Int(NX_KEYTYPE_EJECT),
        "NEXT": Int(NX_KEYTYPE_NEXT),
        "PREVIOUS": Int(NX_KEYTYPE_PREVIOUS),
        "FAST": Int(NX_KEYTYPE_FAST),
        "REWIND": Int(NX_KEYTYPE_REWIND),
        "ILLUMINATION_UP": Int(NX_KEYTYPE_ILLUMINATION_UP),
        "ILLUMINATION_DOWN": Int(NX_KEYTYPE_ILLUMINATION_DOWN),
        "ILLUMINATION_TOGGLE": Int(NX_KEYTYPE_ILLUMINATION_TOGGLE),
        "CAPS_LOCK": Int(NX_KEYTYPE_CAPS_LOCK),
        "HELP": Int(NX_KEYTYPE_HELP),
        "NUM_LOCK": Int(NX_KEYTYPE_NUM_LOCK),
    ]

    static func label(for name: String) -> String {
        let labels = ["PLAY": "播放 / 暂停", "FAST": "快进", "REWIND": "快退", "NEXT": "下一首",
                      "PREVIOUS": "上一首", "SOUND_DOWN": "降低音量", "SOUND_UP": "提高音量", "MUTE": "静音"]
        return labels[name] ?? name
    }

    static func post(code: Int, isDown: Bool, flags: CGEventFlags) {
        DispatchQueue.main.async {
            guard let event = makeEvent(code: code, isDown: isDown, flags: flags) else { return }
            SyntheticEvent.mark(event)
            event.post(tap: .cghidEventTap)
        }
    }

    static func makeEvent(code: Int, isDown: Bool, flags: CGEventFlags = []) -> CGEvent? {
        precondition(Thread.isMainThread, "Media events are created on the main thread")
        let state = isDown ? keyDownState : keyUpState
        let nsEvent = NSEvent.otherEvent(with: .systemDefined,
                                         location: .zero,
                                         modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(state << 8)),
                                         timestamp: 0,
                                         windowNumber: 0,
                                         context: nil,
                                         subtype: auxControlButtonsSubtype,
                                         data1: (code << 16) | (state << 8),
                                         data2: -1)
        guard let event = nsEvent?.cgEvent else { return nil }
        event.flags.formUnion(flags)
        return event
    }
}
