import AppKit
import ApplicationServices
import Carbon

/// All calls, including release, are serialized by the host control queue.
final class MacInputInjector {
    struct Backend {
        var location: () -> CGPoint? = { CGEvent(source: nil)?.location }
        var post: (CGEvent) -> Bool = { $0.post(tap: .cghidEventTap); return true }
        var keyHeld: (UInt16) -> Bool = { CGEventSource.keyState(.hidSystemState, key: $0) }
        var buttonHeld: (UInt32) -> Bool = { CGEventSource.buttonState(.hidSystemState, button: CGMouseButton(rawValue: $0) ?? .center) }
        var layout: () -> UInt8 = {
            switch KBGetLayoutType(Int16(LMGetKbdType())) {
            case UInt32(kKeyboardISO): return 1
            case UInt32(kKeyboardJIS): return 2
            default: return 0
            }
        }
    }

    private static let sides: [Int32: (CGEventFlags, UInt64)] = [
        0xe0: (.maskControl, 0x1), 0xe4: (.maskControl, 0x2000),
        0xe1: (.maskShift, 0x2), 0xe5: (.maskShift, 0x4),
        0xe2: (.maskAlternate, 0x20), 0xe6: (.maskAlternate, 0x40),
        0xe3: (.maskCommand, 0x8), 0xe7: (.maskCommand, 0x10),
    ]
    private let source = CGEventSource(stateID: .privateState)
    private let backend: Backend
    var systemNaturalScroll = false
    var reverseMouseScroll = false
    private var keys: [Int32: UInt16] = [:]
    private var buttons: Set<Int32> = []
    private var entry: KVMTopology.Seam?
    private var bands: [KVMTopology.Band] = []
    private var pressure = KVMEdgePressure()
    private(set) var returnCue: (seam: KVMTopology.Seam, point: CGPoint, progress: CGFloat)?
    private var lease: InputRouter.Lease?
    private var point: CGPoint?

    init(backend: Backend = Backend()) { self.backend = backend }

    private func emit(_ event: CGEvent?) -> Bool {
        guard let event else { return false }
        event.setIntegerValueField(.eventSourceUserData, value: SyntheticEvent.kvmTag)
        event.flags = keys.keys.reduce(into: CGEventFlags()) { flags, usage in
            if usage == 0x39 { flags.formUnion(.maskAlphaShift) }
            if let (group, side) = Self.sides[usage] {
                flags.formUnion(group)
                flags.formUnion(CGEventFlags(rawValue: side))
            }
        }
        return backend.post(event)
    }

    func prepare(_ ticket: InputRouter.Lease, edge: UInt8, position: UInt16,
                 display: KVMTopology.Display, settings: KVMEdgePressure.Settings) -> Bool {
        guard keys.isEmpty && buttons.isEmpty else { return false }
        lease = nil
        returnCue = nil
        pressure = KVMEdgePressure()
        entry = nil
        bands = []
        point = backend.location()
        guard let side = KVMSide(rawValue: edge == 4 ? 0 : edge), !display.rect.isEmpty else { return false }
        let topology = KVMTopology(displays: [display], side: side, corners: settings.cornerDp)
        entry = topology.seams.first
        if edge != 4 {
            guard let entry else { return false }
            let target = entry.fullEdge.decode(position)
            guard display.rect.contains(target),
                  emit(mouse(.mouseMoved, at: target, button: 0)) else { return false }
            point = target
        }
        lease = ticket
        return true
    }

    func setEdges(_ bands: [KVMTopology.Band], for ticket: InputRouter.Lease) {
        guard lease == ticket else { return }
        self.bands = bands
        returnCue = nil
        pressure = KVMEdgePressure()
    }

    func apply(_ action: KeyArcKvmAction, topology: KVMTopology, settings: KVMEdgePressure.Settings,
               at now: UInt64) -> (Bool, (KVMSide, UInt16)?) {
        let ticket = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
        guard lease == ticket else { return (action.tag == 5, nil) }
        if action.tag == 5 || action.c == 2 { pressure.cancel(); returnCue = nil }
        if action.tag == 5 || action.c == 1 {
            if action.c == 1 {
                return (action.a != 7 || key(action.b, state: action.tag == 5 ? 0 : action.flags), nil)
            }
            return (action.c == 2 && button(action.a, down: false), nil)
        }
        switch action.c {
        case 2: return (button(action.a, down: action.flags == 1), nil)
        case 3: return move(x: action.a, y: action.b, topology: topology, settings: settings, at: now)
        case 4:
            let horizontal = -Int64(action.a)
            var vertical = Int64(action.b)
            if vertical != 0 && vertical % 120 == 0 && systemNaturalScroll != reverseMouseScroll {
                vertical = -vertical
            }
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                wheel1: Int32(vertical / 120), wheel2: Int32(horizontal / 120), wheel3: 0)
            event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(vertical) / 120)
            event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(horizontal) / 120)
            return (emit(event), nil)
        default: return (false, nil)
        }
    }

    func releaseIfCurrent(_ generation: UInt64) {
        if lease?.generation == generation { _ = releaseAll() }
    }

    @discardableResult
    func releaseAll() -> Bool {
        pressure.cancel()
        returnCue = nil
        for button in Array(buttons) { _ = self.button(button, down: false) }
        // Preserve modifiers on non-modifier ups, then drop each modifier independently.
        for usage in keys.keys.sorted() { _ = key(usage, state: 0) }
        if keys.isEmpty && buttons.isEmpty { lease = nil; entry = nil; return true }
        return false
    }

    private func key(_ usage: Int32, state: UInt16) -> Bool {
        guard let hid = UInt16(exactly: usage), state <= 2 else { return false }
        let before = keys[usage]
        if state == 0 && before == nil { return true }
        let code = before ?? keyarc_core_hid_mac(hid, backend.layout())
        // Skipped downs never enter the ledger, so their repeats and ups are no-ops.
        guard code != UInt16.max else { return true }
        if before == nil && (state == 2 || backend.keyHeld(code)) { return true }
        if state == 0 { keys.removeValue(forKey: usage) } else { keys[usage] = code }
        let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: state != 0)
        if Self.sides[usage] != nil || usage == 0x39 { event?.type = .flagsChanged }
        event?.setIntegerValueField(.keyboardEventAutorepeat, value: state == 2 ? 1 : 0)
        guard emit(event) else { keys[usage] = before; return false }
        return true
    }

    private func mouse(_ type: CGEventType, at location: CGPoint, button: UInt32) -> CGEvent? {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                            mouseButton: CGMouseButton(rawValue: button) ?? .center)
        event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        return event
    }

    private func button(_ id: Int32, down: Bool) -> Bool {
        guard (1...5).contains(id) else { return false }
        if buttons.contains(id) == down { return true }
        let number = UInt32(id - 1)
        if down && backend.buttonHeld(number) { return true }
        guard let point = point ?? backend.location() else { return false }
        let type: CGEventType = switch id {
        case 1: down ? .leftMouseDown : .leftMouseUp
        case 2: down ? .rightMouseDown : .rightMouseUp
        default: down ? .otherMouseDown : .otherMouseUp
        }
        guard emit(mouse(type, at: point, button: number)) else { return false }
        if down { buttons.insert(id) } else { buttons.remove(id) }
        return true
    }

    private func move(x: Int32, y: Int32, topology: KVMTopology, settings: KVMEdgePressure.Settings,
                      at now: UInt64) -> (Bool, (KVMSide, UInt16)?) {
        guard let previous = point ?? backend.location() else { return (false, nil) }
        let delta = CGPoint(x: CGFloat(x), y: CGFloat(y))
        let requested = CGPoint(x: previous.x + delta.x, y: previous.y + delta.y)
        guard let next = topology.displays.contains(where: { $0.rect.contains(requested) }) ? requested
                : topology.project(requested) else { return (false, nil) }
        let held = buttons.min()
        let type: CGEventType = switch held {
        case 1: .leftMouseDragged
        case 2: .rightMouseDragged
        case nil: .mouseMoved
        default: .otherMouseDragged
        }
        let event = mouse(type, at: next, button: UInt32((held ?? 1) - 1))
        event?.setIntegerValueField(.mouseEventDeltaX, value: Int64(next.x - previous.x))
        event?.setIntegerValueField(.mouseEventDeltaY, value: Int64(next.y - previous.y))
        guard emit(event) else { return (false, nil) }
        point = next
        guard let entry else { return (true, nil) }
        let seams: [KVMTopology.Seam] = bands.isEmpty
            ? [entry]
            : bands.compactMap { band in
                guard let side = KVMSide(rawValue: band.edge) else { return nil }
                return KVMTopology(displays: [entry.display], side: side, corners: settings.cornerDp)
                    .seams.first?.clipped(to: band.span)
            }
        let edgeTopology = KVMTopology(displays: [entry.display], seams: seams)
        var sample = next
        for seam in seams where seam.span.contains(seam.side.axis(next)) {
            let side = seam.side
            let border = side.fixed(entry.display.rect)
            let outside = (side.normal(next) - border) * (side.low ? 1 : -1) < 0
            if outside && side.outward(delta) > 0 {
                if side.vertical { sample.x = border } else { sample.y = border }
                break
            }
        }
        let seam = pressure.move(point: sample, delta: delta, dragging: held != nil,
                                 at: now, topology: edgeTopology, settings: settings)
        returnCue = pressure.activeSeam.map { ($0, sample, pressure.progress) }
        return (true, seam.map { ($0.side, (bands.isEmpty ? $0 : $0.fullEdge).encode(sample)) })
    }
}
