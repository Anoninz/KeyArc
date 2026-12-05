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

    init(_ text: String, keyMap: KeyMap) throws {
        var parts = text.components(separatedBy: "+")
        let name = parts.removeLast()
        guard let key = keyMap.code(for: name) else {
            throw RuleError("未知按键「\(name)」。")
        }
        self.key = key
        modifiers = Set(try parts.map(Modifiers.normalized))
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
    var isRecordingShortcut: (() -> Bool)?

    private var pressed: [CGKeyCode: KeyRule] = [:]
    private lazy var tap = EventTap(events: [.keyDown, .keyUp], recover: { [weak self] in
        self?.releasePressedKeys(post: true)
    }) { [weak self] _, type, event in
        guard let self else { return event }
        switch self.transform(event, type: type, recording: self.isRecordingShortcut?() == true) {
        case .keyboard(let output):
            return output
        case .media(let output):
            output.post(tap: .cghidEventTap)
            return nil
        }
    }

    var isRunning: Bool { tap.isRunning }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        stop()
        return tap.start()
    }

    func stop(releaseKeys: Bool = true) {
        tap.stop()
        releasePressedKeys(post: releaseKeys)
    }

    private func releasePressedKeys(post releaseKeys: Bool) {
        defer { pressed.removeAll() }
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
                release = MediaKey.makeEvent(code: code, isDown: false)
                if let release { release.flags = Modifiers.replacing(release.flags, with: extra) }
            }
            if let release {
                SyntheticEvent.mark(release)
                release.post(tap: .cghidEventTap)
            }
        }
    }

    private func matchingRule(_ candidates: [KeyRule], held: Set<String>) -> KeyRule? {
        if held.contains("fn"), let existingMatch = candidates.first(where: {
            ($0.allowExtra || $0.from.modifiers.contains("fn")) && $0.from.matches(held, allowExtra: $0.allowExtra)
        }) {
            // Preserve the order of rules that matched before ignoring implicit Fn.
            return existingMatch
        }
        return candidates.first { $0.from.matches(held, allowExtra: $0.allowExtra) }
    }

    // Keep the original mapping until key-up, even if the rules or held modifiers change.
    func transform(_ event: CGEvent, type: CGEventType, recording: Bool = false) -> Result {
        guard !SyntheticEvent.contains(event), type == .keyDown || type == .keyUp else {
            return .keyboard(event)
        }
        let key = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        if recording && pressed[key] == nil { return .keyboard(event) }
        let candidates = rules[key]
        guard candidates != nil || pressed[key] != nil else { return .keyboard(event) }
        let held = Modifiers.held(in: event.flags)
        let isDown = type == .keyDown
        if isDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            pressed[key] = candidates.flatMap { matchingRule($0, held: held) }
        }

        guard let rule = isDown ? pressed[key] : pressed.removeValue(forKey: key) else {
            return .keyboard(event)
        }
        let extra = rule.from.extraModifiers(in: held)
        switch rule.to {
        case .key(let target):
            event.setIntegerValueField(.keyboardEventKeycode, value: Int64(target.key))
            event.flags = Modifiers.replacing(event.flags, with: extra.union(target.modifiers))
            return .keyboard(event)
        case .media(let code):
            guard let output = MediaKey.makeEvent(code: code, isDown: isDown) else { return .keyboard(event) }
            output.flags = Modifiers.replacing(output.flags, with: extra)
            return .media(output)
        }
    }
}
