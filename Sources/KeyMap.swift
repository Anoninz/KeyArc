// See THIRD-PARTY-NOTICES.txt for upstream attribution.

import Carbon
import CoreGraphics
import Foundation

struct KeyMap {
    private let namesToCodes: [String: Int]
    let names: [String]
    let namesByANSIPosition: [String: String]

    init(characters: [(Int, String)] = []) {
        let layout = characters.isEmpty ? Self.ansiUSCharacters.map { ($0.1, $0.0) } : characters
        let fixedCodes = Set(Self.namedKeys.map { $0.1 })
        var byName = Dictionary(uniqueKeysWithValues: Self.ansiUSCharacters)
        var seen = Set<String>()
        for (code, character) in layout where seen.insert(character).inserted {
            byName[character] = code
        }
        for (name, code) in Self.namedKeys {
            byName[name] = code
        }
        for (alias, character) in Self.characterAliases {
            byName[alias] = byName[character]
        }
        namesToCodes = byName

        let modifierKeys: Set<String> = [
            "capslock", "ctrl", "rightctrl", "cmd", "rightcmd",
            "alt", "rightalt", "shift", "rightshift", "fn",
        ]
        let fixed = Self.namedKeys.map { $0.0 }
        let characters = layout.filter { !fixedCodes.contains($0.0) }.map { $0.1 }
        names = Array(Set(fixed + characters)).filter {
            !modifierKeys.contains($0) && !$0.contains("+")
        }.sorted()
        let selectable = Set(names)
        var nameByCode: [Int: String] = [:]
        for (code, name) in layout where selectable.contains(name) && byName[name] == code {
            nameByCode[code] = name
        }
        namesByANSIPosition = Dictionary(uniqueKeysWithValues: Self.ansiUSCharacters.compactMap { position, code in
            guard let name = nameByCode[code] else { return nil }
            return (position, name)
        })
    }

    static func position(_ key: Int) -> String {
        switch key {
        case kVK_Command: return "leftCmd"
        case kVK_Control: return "leftCtrl"
        case kVK_Shift: return "leftShift"
        case kVK_Option: return "leftAlt"
        default: return namedKeys.first { $0.1 == key }?.0 ?? ansiUSCharacters.first { $0.1 == key }?.0 ?? "?"
        }
    }

    func code(for name: String) -> CGKeyCode? {
        namesToCodes[name.lowercased()].map(CGKeyCode.init)
    }

    static func current() -> KeyMap {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return KeyMap()
        }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard let bytes = CFDataGetBytePtr(data) else { return KeyMap() }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let keyboardType = UInt32(LMGetKbdType())
        let characters: [(Int, String)] = layoutDependentKeyCodes.compactMap { code in
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layout, UInt16(code), UInt16(kUCKeyActionDown), 0, keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState,
                chars.count, &length, &chars
            )
            guard status == noErr, length > 0 else { return nil }
            let character = String(decoding: chars.prefix(length), as: UTF16.self).lowercased()
            guard character.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7f }) else {
                return nil
            }
            return (code, character)
        }
        return KeyMap(characters: characters)
    }

    static let layoutDependentKeyCodes: [Int] = [
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
        kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
        kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z, kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3,
        kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
        kVK_ANSI_Grave, kVK_ANSI_Equal, kVK_ANSI_Minus, kVK_ANSI_RightBracket,
        kVK_ANSI_LeftBracket, kVK_ANSI_Quote, kVK_ANSI_Semicolon, kVK_ANSI_Backslash,
        kVK_ANSI_Comma, kVK_ANSI_Slash, kVK_ANSI_Period, kVK_ISO_Section,
    ]

    /// Keys with a fixed name, whatever the layout.
    static let namedKeys: [(String, Int)] = [

        // Control / editing
        ("return",        kVK_Return),
        ("tab",           kVK_Tab),
        ("space",         kVK_Space),
        ("delete",        kVK_Delete),
        ("escape",        kVK_Escape),
        ("forwarddelete", kVK_ForwardDelete),
        ("help",          kVK_Help),
        ("capslock",      kVK_CapsLock),

        // Navigation
        ("home",     kVK_Home),
        ("end",      kVK_End),
        ("pageup",   kVK_PageUp),
        ("pagedown", kVK_PageDown),
        ("left",     kVK_LeftArrow),
        ("right",    kVK_RightArrow),
        ("down",     kVK_DownArrow),
        ("up",       kVK_UpArrow),

        // Function keys
        ("f1",  kVK_F1),
        ("f2",  kVK_F2),
        ("f3",  kVK_F3),
        ("f4",  kVK_F4),
        ("f5",  kVK_F5),
        ("f6",  kVK_F6),
        ("f7",  kVK_F7),
        ("f8",  kVK_F8),
        ("f9",  kVK_F9),
        ("f10", kVK_F10),
        ("f11", kVK_F11),
        ("f12", kVK_F12),
        ("f13", kVK_F13),
        ("f14", kVK_F14),
        ("f15", kVK_F15),
        ("f16", kVK_F16),
        ("f17", kVK_F17),
        ("f18", kVK_F18),
        ("f19", kVK_F19),
        ("f20", kVK_F20),

        // Media / volume
        ("volup",   kVK_VolumeUp),
        ("voldown", kVK_VolumeDown),
        ("mute",    kVK_Mute),

        // Modifier keys
        ("cmd",        kVK_Command),
        ("rightcmd",   kVK_RightCommand),
        ("shift",      kVK_Shift),
        ("alt",        kVK_Option),
        ("ctrl",       kVK_Control),
        ("rightshift", kVK_RightShift),
        ("rightalt",   kVK_RightOption),
        ("rightctrl",  kVK_RightControl),
        ("fn",         kVK_Function),

        // Numpad
        ("pad.",     kVK_ANSI_KeypadDecimal),
        ("pad*",     kVK_ANSI_KeypadMultiply),
        ("pad+",     kVK_ANSI_KeypadPlus),
        ("padclear", kVK_ANSI_KeypadClear),
        ("pad/",     kVK_ANSI_KeypadDivide),
        ("padenter", kVK_ANSI_KeypadEnter),
        ("pad-",     kVK_ANSI_KeypadMinus),
        ("pad=",     kVK_ANSI_KeypadEquals),
        ("pad0",     kVK_ANSI_Keypad0),
        ("pad1",     kVK_ANSI_Keypad1),
        ("pad2",     kVK_ANSI_Keypad2),
        ("pad3",     kVK_ANSI_Keypad3),
        ("pad4",     kVK_ANSI_Keypad4),
        ("pad5",     kVK_ANSI_Keypad5),
        ("pad6",     kVK_ANSI_Keypad6),
        ("pad7",     kVK_ANSI_Keypad7),
        ("pad8",     kVK_ANSI_Keypad8),
        ("pad9",     kVK_ANSI_Keypad9),

        // JIS keyboards
        ("yen",        kVK_JIS_Yen),
        ("underscore", kVK_JIS_Underscore),
        ("pad,",       kVK_JIS_KeypadComma),
        ("eisu",       kVK_JIS_Eisu),
        ("kana",       kVK_JIS_Kana),

    ]

    /// Word names for punctuation. Each means the character, wherever the layout puts it.
    static let characterAliases: [String: String] = [

        "minus":        "-",
        "equal":        "=",
        "leftbracket":  "[",
        "rightbracket": "]",
        "backslash":    "\\",
        "semicolon":    ";",
        "quote":        "'",
        "comma":        ",",
        "period":       ".",
        "slash":        "/",
        "grave":        "`",

    ]

    /// US-ANSI key positions, used for characters the current layout doesn't type.
    /// Based on Carbon.framework Events.h for the standard ANSI US layout.
    static let ansiUSCharacters: [(String, Int)] = [
        ("a", kVK_ANSI_A), ("b", kVK_ANSI_B), ("c", kVK_ANSI_C), ("d", kVK_ANSI_D),
        ("e", kVK_ANSI_E), ("f", kVK_ANSI_F), ("g", kVK_ANSI_G), ("h", kVK_ANSI_H),
        ("i", kVK_ANSI_I), ("j", kVK_ANSI_J), ("k", kVK_ANSI_K), ("l", kVK_ANSI_L),
        ("m", kVK_ANSI_M), ("n", kVK_ANSI_N), ("o", kVK_ANSI_O), ("p", kVK_ANSI_P),
        ("q", kVK_ANSI_Q), ("r", kVK_ANSI_R), ("s", kVK_ANSI_S), ("t", kVK_ANSI_T),
        ("u", kVK_ANSI_U), ("v", kVK_ANSI_V), ("w", kVK_ANSI_W), ("x", kVK_ANSI_X),
        ("y", kVK_ANSI_Y), ("z", kVK_ANSI_Z),
        ("0", kVK_ANSI_0), ("1", kVK_ANSI_1), ("2", kVK_ANSI_2), ("3", kVK_ANSI_3),
        ("4", kVK_ANSI_4), ("5", kVK_ANSI_5), ("6", kVK_ANSI_6), ("7", kVK_ANSI_7),
        ("8", kVK_ANSI_8), ("9", kVK_ANSI_9),
        ("`", kVK_ANSI_Grave), ("=", kVK_ANSI_Equal), ("-", kVK_ANSI_Minus),
        ("]", kVK_ANSI_RightBracket), ("[", kVK_ANSI_LeftBracket), ("'", kVK_ANSI_Quote),
        (";", kVK_ANSI_Semicolon), ("\\", kVK_ANSI_Backslash), (",", kVK_ANSI_Comma),
        ("/", kVK_ANSI_Slash), (".", kVK_ANSI_Period), ("§", kVK_ISO_Section),
    ]
}
