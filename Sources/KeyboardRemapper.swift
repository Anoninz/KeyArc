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
            throw RuleError("未知键位「\(name)」。")
        }
        self.key = key
        modifiers = Set(try parts.map(Modifiers.normalized))
    }

    func matches(_ held: Set<String>, allowExtra: Bool) -> Bool {
        modifiers.allSatisfy { required in held.contains { Modifiers.matches($0, required) } }
            && (allowExtra || Modifiers.remaining(held, after: modifiers).isEmpty)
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
    private var port: CFMachPort?
    private var source: CFRunLoopSource?
    var isRunning: Bool {
        guard let port, CFMachPortIsValid(port) else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    private static let callback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let remapper = Unmanaged<KeyboardRemapper>.fromOpaque(userInfo).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = remapper.port { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        switch remapper.transform(event, type: type) {
        case .keyboard(let output):
            return Unmanaged.passUnretained(output)
        case .media(let output):
            output.post(tap: .cghidEventTap)
            return nil
        }
    }

    func start() -> Bool {
        if isRunning { return true }
        stop()
        let events: CGEventMask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: events, callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            return false
        }
        self.port = port
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        guard isRunning else {
            stop(releaseKeys: false)
            return false
        }
        return true
    }

    func stop(releaseKeys: Bool = true) {
        guard let port else { return }
        if CFMachPortIsValid(port) { CGEvent.tapEnable(tap: port, enable: false) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(port)
        self.port = nil
        source = nil

        defer { pressed.removeAll() }
        guard releaseKeys, !pressed.isEmpty else { return }
        let held = Modifiers.held(in: CGEventSource.flagsState(.combinedSessionState))
        for rule in pressed.values {
            let extra = Modifiers.remaining(held, after: rule.from.modifiers)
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
            release?.post(tap: .cghidEventTap)
        }
    }

    // Keep the original mapping until key-up, even if the rules or held modifiers change.
    func transform(_ event: CGEvent, type: CGEventType) -> Result {
        guard type == .keyDown || type == .keyUp else { return .keyboard(event) }
        let key = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        let candidates = rules[key]
        guard candidates != nil || pressed[key] != nil else { return .keyboard(event) }
        let held = Modifiers.held(in: event.flags)
        let isDown = type == .keyDown
        if isDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            pressed[key] = candidates?.first { $0.from.matches(held, allowExtra: $0.allowExtra) }
        }

        guard let rule = isDown ? pressed[key] : pressed.removeValue(forKey: key) else {
            return .keyboard(event)
        }
        let extra = Modifiers.remaining(held, after: rule.from.modifiers)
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
