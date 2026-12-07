// See THIRD-PARTY-NOTICES.txt for upstream attribution.

import AppKit
import CoreGraphics

enum Modifiers {
    private static let groups: [(name: String, mask: CGEventFlags, sides: [(String, UInt64)])] = [
        ("ctrl", .maskControl, [("leftCtrl", 0x00000001), ("rightCtrl", 0x00002000)]),
        ("shift", .maskShift, [("leftShift", 0x00000002), ("rightShift", 0x00000004)]),
        ("cmd", .maskCommand, [("leftCmd", 0x00000008), ("rightCmd", 0x00000010)]),
        ("alt", .maskAlternate, [("leftAlt", 0x00000020), ("rightAlt", 0x00000040)]),
        ("fn", .maskSecondaryFn, []),
        ("capslock", .maskAlphaShift, []),
    ]
    private static let parent = Dictionary(uniqueKeysWithValues: groups.flatMap { group in
        group.sides.map { ($0.0, group.name) }
    })
    private static let aliases = ["control": "ctrl", "command": "cmd", "option": "alt"]
    private static let mask = groups.reduce(UInt64(0)) { result, group in
        result | group.mask.rawValue | group.sides.reduce(UInt64(0)) { $0 | $1.1 }
    }

    static let fnBit: UInt32 = 1 << 12

    static func bits(for names: Set<String>) -> UInt32 {
        var result: UInt32 = 0
        for (index, group) in groups.enumerated() {
            let offset = index * 3
            if names.contains(group.name) { result |= 1 << offset }
            for (side, item) in group.sides.enumerated() where names.contains(item.0) {
                result |= 1 << (offset + side + 1)
            }
        }
        return result
    }

    static func bits(in flags: CGEventFlags) -> UInt32 {
        var result: UInt32 = 0
        for (index, group) in groups.enumerated() where flags.contains(group.mask) {
            var sides: UInt32 = 0
            for (side, item) in group.sides.enumerated() where flags.rawValue & item.1 != 0 {
                sides |= 1 << (side + 1)
            }
            result |= (sides == 0 ? 1 : sides) << (index * 3)
        }
        return result
    }

    static func replacing(_ flags: CGEventFlags, with bits: UInt32) -> CGEventFlags {
        var raw = flags.rawValue & ~mask
        for (index, group) in groups.enumerated() {
            let held = (bits >> (index * 3)) & 7
            if held != 0 { raw |= group.mask.rawValue }
            for (side, item) in group.sides.enumerated() where held & (2 << side) != 0 {
                raw |= item.1
            }
        }
        return CGEventFlags(rawValue: raw)
    }

    static func normalized(_ name: String) throws -> String {
        let name = aliases[name] ?? name
        guard parent[name] != nil || groups.contains(where: { $0.name == name }) else {
            throw RuleError("未知修饰键「\(name)」。")
        }
        return name
    }

    static func held(in flags: CGEventFlags) -> Set<String> {
        var result = Set<String>()
        for group in groups where flags.contains(group.mask) {
            let sides = group.sides.filter { flags.rawValue & $0.1 != 0 }
            if sides.isEmpty {
                result.insert(group.name)
            } else {
                result.formUnion(sides.map { $0.0 })
            }
        }
        return result
    }

    static func matches(_ held: String, _ required: String) -> Bool {
        held == required || parent[held] == required
    }

    static func remaining(_ held: Set<String>, after removing: Set<String>) -> Set<String> {
        held.filter { flag in !removing.contains { matches(flag, $0) } }
    }

    static func replacing(_ flags: CGEventFlags, with names: Set<String>) -> CGEventFlags {
        var raw = flags.rawValue & ~mask
        for group in groups {
            let sides = group.sides.filter { names.contains($0.0) }
            if !sides.isEmpty || names.contains(group.name) {
                raw |= group.mask.rawValue
                for (_, bit) in sides { raw |= bit }
            }
        }
        return CGEventFlags(rawValue: raw)
    }
}

struct Shortcut: Hashable {
    let key: CGKeyCode
    let modifiers: Set<String>
    let modifierBits: UInt32

    init(_ text: String, keyMap: KeyMap) throws {
        var parts = text.components(separatedBy: "+")
        let name = parts.removeLast()
        guard let key = keyMap.code(for: name) else {
            throw RuleError("未知按键「\(name)」。")
        }
        self.key = key
        modifiers = Set(try parts.map(Modifiers.normalized))
        modifierBits = Modifiers.bits(for: modifiers)
    }

    func matches(_ held: UInt32, allowExtra: Bool) -> Bool {
        for shift in stride(from: 0, to: 18, by: 3) {
            let required = (modifierBits >> shift) & 7
            let present = (held >> shift) & 7
            if required & 1 != 0 && present == 0 { return false }
            if present & (required & 6) != (required & 6) { return false }
        }
        return allowExtra || extraBits(in: held) == 0
    }

    func extraBits(in held: UInt32) -> UInt32 {
        var extra = held & ~Modifiers.fnBit
        for shift in stride(from: 0, to: 18, by: 3) {
            let required = (modifierBits >> shift) & 7
            let remove: UInt32 = required & 1 != 0 ? 7 : required
            extra &= ~(remove << shift)
        }
        return extra
    }

    func matches(_ held: Set<String>, allowExtra: Bool) -> Bool {
        modifiers.allSatisfy { required in held.contains { Modifiers.matches($0, required) } }
            && (allowExtra || extraModifiers(in: held).isEmpty)
    }

    func extraModifiers(in held: Set<String>) -> Set<String> {
        // macOS can set Fn for function and navigation keys without Fn being held.
        Modifiers.remaining(held, after: modifiers).subtracting(["fn"])
    }
}

struct KeyRule {
    enum Target {
        case key(Shortcut)
        case media(Int)
    }

    let from: Shortcut
    let to: Target
    let allowExtra: Bool
}

final class KeyboardRemapper {
    enum Result {
        case keyboard(CGEvent)
        case media(CGEvent)
    }

    var rules: [CGKeyCode: [KeyRule]] = [:]
    private var pressed: [CGKeyCode: KeyRule] = [:]

    init() {
        pressed.reserveCapacity(256)
        _ = Modifiers.replacing([], with: UInt32(0))
    }

    enum Route {
        case keyboard(CGEvent)
        case media(code: Int, down: Bool, flags: CGEventFlags)
    }

    func releasePressedKeys(post releaseKeys: Bool) {
        defer { pressed.removeAll(keepingCapacity: true) }
        guard releaseKeys, !pressed.isEmpty else { return }
        let held = Modifiers.held(in: CGEventSource.flagsState(.combinedSessionState))
        for rule in pressed.values {
            let extra = rule.from.extraModifiers(in: held)
            let release: CGEvent?
            switch rule.to {
            case .key(let target):
                release = CGEvent(keyboardEventSource: nil, virtualKey: target.key, keyDown: false)
                if let release {
                    release.flags = Modifiers.replacing(release.flags, with: extra.union(target.modifiers))
                }
            case .media(let code):
                MediaKey.post(code: code, isDown: false, flags: Modifiers.replacing([], with: extra))
                continue
            }
            if let release {
                SyntheticEvent.mark(release)
                release.post(tap: .cghidEventTap)
            }
        }
    }

    // Keep the original mapping until key-up, even if the rules or modifiers change.
    func route(_ event: CGEvent, type: CGEventType, recording: Bool = false) -> Route {
        guard !SyntheticEvent.contains(event), type == .keyDown || type == .keyUp else {
            return .keyboard(event)
        }
        let key = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if recording && pressed[key] == nil { return .keyboard(event) }
        let candidates = rules[key]
        guard candidates != nil || pressed[key] != nil else { return .keyboard(event) }
        let held = Modifiers.bits(in: event.flags)
        let isDown = type == .keyDown
        if isDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            let fn = Modifiers.fnBit
            let existing = held & fn != 0 ? candidates?.first {
                ($0.allowExtra || $0.from.modifierBits & fn != 0) && $0.from.matches(held, allowExtra: $0.allowExtra)
            } : nil
            pressed[key] = existing ?? candidates?.first { $0.from.matches(held, allowExtra: $0.allowExtra) }
        }
        guard let rule = isDown ? pressed[key] : pressed.removeValue(forKey: key) else {
            return .keyboard(event)
        }
        switch rule.to {
        case .key(let target):
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(target.key))
            event.flags = Modifiers.replacing(event.flags, with: rule.from.extraBits(in: held) | target.modifierBits)
            return .keyboard(event)
        case .media(let code):
            let flags = Modifiers.replacing([], with: rule.from.extraBits(in: held))
            return .media(code: code, down: isDown, flags: flags)
        }
    }

    func transform(_ event: CGEvent, type: CGEventType, recording: Bool = false) -> Result {
        switch route(event, type: type, recording: recording) {
        case .keyboard(let output): return .keyboard(output)
        case .media(let code, let down, let flags):
            return MediaKey.makeEvent(code: code, isDown: down, flags: flags).map(Result.media) ?? .keyboard(event)
        }
    }
}
