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

    // The control queue owns one independent set of rules and presses per
    // receiver. Nothing is routed by inspecting a returning event's marker.
    weak var router: InputRouter?
    var emergency: InputRouter.Hotkey?
    var overlay: MouseGestureOverlay?
    private var rules = InputRouter.Settings()
    private var recognizer = MouseGestureRecognizer()
    private var rightStart: (CGPoint, CGEventFlags)?
    private var nativeButtons = Set<Int32>()
    private var replayingRight = false
    private var excludedButtons = Set<Int32>()
    private var decision = InputDecision.pass
    private var draining = false
    var needsRelease: Bool { draining }
    var hasLease: Bool { lease != nil }

    // AppKit constructs immutable templates on main. Copy and post both
    // edges on this queue, so revocation can never be overtaken by a late Down.
    struct MediaPair {
        let down: CGEvent
        let up: CGEvent
    }
    private var media: [Int: MediaPair] = [:]

    func configure(_ settings: InputRouter.Settings, reverse: Bool, media: [Int: MediaPair] = [:]) {
        if rules.frontmostPID != settings.frontmostPID || rules.frontmost != settings.frontmost
            || !settings.gestures || settings.excludedFrontmostApp || settings.mouseExcluded {
            cancelGesture()
        } else if rules.showOverlay && !settings.showOverlay, rightStart != nil, let overlay {
            DispatchQueue.main.async { overlay.hide() }
        }
        rules = settings
        rules.mouseRecording = nil
        rules.shortcutSession = nil
        systemNaturalScroll = settings.naturalScroll == true
        reverseMouseScroll = reverse
        self.media = media
    }

    private enum Press: Hashable { case key(Int32), button(Int32), gesture }
    private enum Destination: Hashable { case key(UInt16), media(Int) }
    private struct Output {
        let destination: Destination
        let flags: CGEventFlags? // nil follows the remote modifiers for raw keys
        var trace: RuleTrace?
        var pair: MediaPair?
    }
    private var held: [Press: Output] = [:]
    // Keep the actual first Down even if another owner outlives it.
    private var delivered: [Destination: Output] = [:]

    private var flags: CGEventFlags {
        keys.keys.reduce(into: CGEventFlags()) { flags, usage in
            if usage == 0x39 { flags.formUnion(.maskAlphaShift) }
            if let (group, side) = Self.sides[usage] {
                flags.formUnion(group)
                flags.formUnion(CGEventFlags(rawValue: side))
            }
        }
    }

    private func emit(_ event: CGEvent?, flags: CGEventFlags? = nil, synthetic: Bool = false) -> Bool {
        guard let event else { return false }
        let marker = synthetic ? SyntheticEvent.receiverSyntheticTag : SyntheticEvent.kvmTag
        event.flags = flags ?? self.flags
        event.setIntegerValueField(.eventSourceUserData, value: marker)
        guard event.getIntegerValueField(.eventSourceUserData) == marker else { return false }
        return backend.post(event)
    }

    func prepare(_ ticket: InputRouter.Lease, edge: UInt8, position: UInt16,
                 display: KVMTopology.Display, settings: KVMEdgePressure.Settings) -> Bool {
        guard !draining, keys.isEmpty, buttons.isEmpty, held.isEmpty, delivered.isEmpty else { return false }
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
        // Core Release is teardown, never a normal click or gesture finish.
        if action.tag == 5 { return (releaseAll(), nil) }
        guard action.tag == 4, !draining else { return (false, nil) }
        if action.c == 3 { return move(x: action.a, y: action.b, topology: topology, settings: settings, at: now) }
        let epoch = router?.receiverInspection
        decision = .pass
        defer { decision = .pass }
        let type: CGEventType
        let code: Int
        let ok: Bool
        switch action.c {
        case 1:
            guard action.a == 7, let usage = UInt16(exactly: action.b), action.flags <= 2 else {
                return (action.a != 7, nil)
            }
            let keyCode = keys[action.b] ?? keyarc_core_hid_mac(usage, backend.layout())
            guard keyCode != UInt16.max else { return (true, nil) }
            code = Int(keyCode)
            type = Self.sides[action.b] != nil || action.b == 0x39 ? .flagsChanged
                : (action.flags == 0 ? .keyUp : .keyDown)
            ok = key(action.b, code: keyCode, state: action.flags, modifier: type == .flagsChanged)
        case 2:
            guard (1...5).contains(action.a), action.flags <= 1 else { return (false, nil) }
            pressure.cancel()
            returnCue = nil
            code = Int(action.a - 1)
            let down = action.flags == 1
            type = Self.buttonType(action.a, down: down)
            ok = button(action.a, down: down)
        case 4:
            code = 0
            type = .scrollWheel
            let horizontal = -Int64(action.a)
            var vertical = Int64(action.b)
            if vertical != 0 && action.flags == 1 {
                if systemNaturalScroll != reverseMouseScroll { vertical = -vertical }
                if reverseMouseScroll { decision = .reversed }
            }
            let event = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 2,
                                wheel1: Int32(vertical / 120), wheel2: Int32(horizontal / 120), wheel3: 0)
            event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: Double(vertical) / 120)
            event?.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2, value: Double(horizontal) / 120)
            ok = emit(event, synthetic: decision == .reversed)
        default: return (false, nil)
        }
        if let epoch {
            router?.observeInjection(InputSample(received: type, code: code, flags: flags, app: rules.frontmost,
                                                 autorepeat: action.flags == 2, decision: ok ? decision : .failed),
                                     epoch: epoch)
        }
        return (ok, nil)
    }

    func releaseIfCurrent(_ generation: UInt64, canPost: Bool = true) {
        if lease?.generation == generation { revoke(canPost: canPost) }
    }

    func revoke(canPost: Bool) {
        guard lease != nil else { return }
        // A pending gesture or skipped Down owns no OS output. Cancel it
        // immediately, even when posting is forbidden, without keeping a tap.
        let hasModifiers = keys.keys.contains { Self.sides[$0] != nil || $0 == 0x39 }
        if canPost || (delivered.isEmpty && nativeButtons.isEmpty && !hasModifiers) {
            releaseAll()
        } else {
            beginRelease()
            router?.setReceiverReleasePending(true)
        }
    }

    private func beginRelease() {
        draining = true
        pressure.cancel()
        returnCue = nil
        cancelGesture()
    }

    @discardableResult
    func releaseAll() -> Bool {
        guard lease != nil else { return true }
        beginRelease()
        defer { router?.setReceiverReleasePending(draining) }
        // A failed Up stays owned. Subsequent cleanup can retry it, but no
        // new input or lease can run against partially released state.
        for id in Array(buttons) { _ = button(id, down: false) }
        _ = release(.gesture)
        for usage in keys.keys.sorted() {
            if let code = keys[usage] {
                _ = key(usage, code: code, state: 0, modifier: Self.sides[usage] != nil || usage == 0x39)
            }
        }
        guard keys.isEmpty, buttons.isEmpty, held.isEmpty, delivered.isEmpty else { return false }
        lease = nil
        entry = nil
        decision = .pass
        draining = false
        return true
    }

    private func output(_ target: KeyRule.Target, extra: UInt32 = 0, trace: RuleTrace? = nil) -> Output {
        switch target {
        case .key(let key):
            return Output(destination: .key(key.key), flags: Modifiers.replacing([], with: extra | key.modifierBits),
                          trace: trace)
        case .media(let code):
            return Output(destination: .media(code), flags: Modifiers.replacing([], with: extra),
                          trace: trace, pair: media[code])
        }
    }

    private func post(_ output: Output, down: Bool, repeating: Bool = false) -> Bool {
        let modifiers = output.flags ?? flags
        switch output.destination {
        case .key(let code):
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.setIntegerValueField(.keyboardEventAutorepeat, value: repeating ? 1 : 0)
            return emit(event, flags: Modifiers.outputFlags(modifiers, for: code), synthetic: output.flags != nil)
        case .media:
            guard let pair = output.pair, let event = (down ? pair.down : pair.up).copy() else { return false }
            event.timestamp = DispatchTime.now().uptimeNanoseconds
            return emit(event, flags: event.flags.union(modifiers), synthetic: true)
        }
    }

    private func reserved(_ output: Output) -> Bool {
        guard case .key(let code) = output.destination, let emergency, emergency.macKey == Int(code) else { return false }
        let mask: CGEventFlags = [.maskControl, .maskAlternate, .maskCommand, .maskShift]
        return (output.flags ?? flags).intersection(mask) == emergency.flags
    }

    private func ownedLocally(_ target: Destination) -> Bool {
        switch target {
        case .key(let code): return router?.ownsKey(code) == true
        case .media(let code): return router?.ownsMedia(code) == true
        }
    }

    private func press(_ source: Press, _ output: Output) -> Bool {
        let target = output.destination
        if reserved(output) { decision = .isolated; return true }
        let shared = delivered[target] != nil
        if !shared {
            if ownedLocally(target) { decision = .shared; return true }
            if case .key(let code) = target, backend.keyHeld(code) { decision = .shared; return true }
            guard post(output, down: true) else { return false }
            delivered[target] = output
        }
        held[source] = output
        decision = output.trace.map { .rule($0, shared: shared) } ?? (shared ? .shared : .pass)
        return true
    }

    private func release(_ source: Press) -> Bool {
        guard let output = held.removeValue(forKey: source) else { decision = .isolated; return true }
        let target = output.destination
        let shared = held.values.contains { $0.destination == target }
        decision = output.trace.map { .rule($0, shared: shared) } ?? (shared ? .shared : .pass)
        if !shared, let original = delivered[target] {
            if ownedLocally(target) {
                decision = output.trace.map { .rule($0, shared: true) } ?? .shared
            } else if !post(original, down: false) {
                held[source] = output
                return false
            }
            delivered.removeValue(forKey: target)
        }
        return true
    }

    private func key(_ usage: Int32, code: UInt16, state: UInt16, modifier: Bool) -> Bool {
        let sourceKey = Press.key(usage)
        if state == 2 {
            guard let output = held[sourceKey], !reserved(output) else { decision = .isolated; return true }
            decision = output.trace.map { .rule($0, shared: false) } ?? .pass
            return post(output, down: true, repeating: true)
        }
        let down = state == 1
        guard (keys[usage] == nil) == down else { decision = .isolated; return true }
        if down {
            if delivered[.key(code)] == nil && backend.keyHeld(code) { decision = .shared; return true }
            keys[usage] = code
        } else {
            keys.removeValue(forKey: usage)
        }
        let ok: Bool
        if modifier {
            if !down && router?.ownsKey(code) == true { decision = .shared; return true }
            let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            event?.type = .flagsChanged
            ok = emit(event)
        } else if !down {
            ok = release(sourceKey)
        } else {
            let bits = Modifiers.bits(in: flags)
            if rules.keyboard, let rule = KeyboardRemapper.match(rules.rules[code], held: bits) {
                ok = press(sourceKey, output(rule.to, extra: rule.from.extraBits(in: bits), trace: rule.trace))
            } else {
                ok = press(sourceKey, Output(destination: .key(code), flags: nil))
            }
        }
        if !ok { keys[usage] = down ? nil : code }
        return ok
    }

    private func mouse(_ type: CGEventType, at location: CGPoint, button: UInt32) -> CGEvent? {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: location,
                            mouseButton: CGMouseButton(rawValue: button) ?? .center)
        event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
        return event
    }

    private static func buttonType(_ id: Int32, down: Bool) -> CGEventType {
        switch id {
        case 1: down ? .leftMouseDown : .leftMouseUp
        case 2: down ? .rightMouseDown : .rightMouseUp
        default: down ? .otherMouseDown : .otherMouseUp
        }
    }

    private func button(_ id: Int32, down: Bool) -> Bool {
        guard buttons.contains(id) != down else { decision = .isolated; return true }
        let number = UInt32(id - 1)
        if !down {
            if nativeButtons.contains(id) {
                if router?.ownsButton(number) == true {
                    decision = .shared
                } else {
                    guard let point = point ?? backend.location(),
                          emit(mouse(Self.buttonType(id, down: false), at: point, button: number),
                               synthetic: id == 2 && replayingRight) else { return false }
                }
                if id == 2 { replayingRight = false }
                nativeButtons.remove(id)
                if excludedButtons.remove(id) != nil { decision = .excluded }
            } else if id == 2 {
                guard finishGesture() else { return false }
            } else if !release(.button(id)) { return false }
            buttons.remove(id)
            return true
        }
        if router?.ownsButton(number) == true || backend.buttonHeld(number) { decision = .shared; return true }
        guard let point = point ?? backend.location() else { return false }
        if id == 1 { cancelGesture() }
        if id == 2 && rules.gestures {
            if rules.excludedFrontmostApp || rules.mouseExcluded {
                decision = .excluded
            } else if flags.intersection([.maskControl, .maskCommand, .maskShift, .maskAlternate]).isEmpty {
                rightStart = (point, flags)
                recognizer.begin(at: point)
                if rules.showOverlay, let overlay { DispatchQueue.main.async { overlay.begin(at: point) } }
                decision = .tracking
                buttons.insert(id)
                return true
            }
        }
        if id >= 3, let document = rules.mouseRules {
            let modifiers = Modifiers.held(in: flags)
            if rules.mouseExcluded {
                decision = .excluded
            } else if let rule = document.match(buttonNumber: Int(number), held: modifiers) {
                let extra = Modifiers.bits(for: rule.extraModifiers(in: modifiers))
                guard press(.button(id), output(rule.target, extra: extra, trace: rule.trace)) else { return false }
                buttons.insert(id)
                return true
            }
        }
        guard emit(mouse(Self.buttonType(id, down: true), at: point, button: number)) else { return false }
        if decision == .excluded { excludedButtons.insert(id) }
        nativeButtons.insert(id)
        buttons.insert(id)
        return true
    }

    private func cancelGesture() {
        guard rightStart != nil else { return }
        recognizer.cancel()
        rightStart = nil
        if let overlay { DispatchQueue.main.async { overlay.hide() } }
    }

    private func finishGesture() -> Bool {
        guard !draining, let (start, startFlags) = rightStart, let point = point ?? backend.location(),
              let steps = recognizer.finish(at: point) else { decision = .cancelled; return true }
        rightStart = nil
        if let overlay { DispatchQueue.main.async { overlay.hide(animated: true) } }
        if steps.count == 0 {
            decision = .replay
            guard emit(mouse(.rightMouseDown, at: start, button: 1), flags: startFlags, synthetic: true) else { return false }
            // If the Up fails, cleanup owns a real right button, not a second replay.
            replayingRight = true
            nativeButtons.insert(2)
            guard emit(mouse(.rightMouseUp, at: point, button: 1), synthetic: true) else { return false }
            replayingRight = false
            nativeButtons.remove(2)
            return true
        }
        let directions = steps.directions
        let arrows = directions.map(\.arrow).joined()
        guard let action = rules.gestureActions[directions.map(\.rawValue).joined()] else {
            decision = .gesture(arrows, "")
            return true
        }
        let label = "#\(action.index + 1) \(action.name) → \(action.output ?? action.label)"
        guard press(.gesture, output(action.target)) else { return false }
        let result = decision
        if held[.gesture] != nil && !release(.gesture) { return false }
        if result != .isolated { decision = result == .shared ? .sharedGesture(arrows, label) : .gesture(arrows, label) }
        return true
    }

    private func move(x: Int32, y: Int32, topology: KVMTopology, settings: KVMEdgePressure.Settings,
                      at now: UInt64) -> (Bool, (KVMSide, UInt16)?) {
        guard let previous = point ?? backend.location() else { return (false, nil) }
        let delta = CGPoint(x: CGFloat(x), y: CGFloat(y))
        let requested = CGPoint(x: previous.x + delta.x, y: previous.y + delta.y)
        guard let next = topology.displays.contains(where: { $0.rect.contains(requested) }) ? requested
                : topology.project(requested) else { return (false, nil) }
        let held = nativeButtons.min()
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
        if rightStart != nil {
            recognizer.move(to: next)
            if rules.showOverlay, let overlay {
                let sequence = recognizer.sequence
                let action = rules.gestureActions[sequence.map(\.rawValue).joined()]
                DispatchQueue.main.async { overlay.move(to: next, sequence: sequence, action: action) }
            }
        }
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
        let seam = pressure.move(point: sample, delta: delta, dragging: !buttons.isEmpty,
                                 at: now, topology: edgeTopology, settings: settings)
        returnCue = pressure.activeSeam.map { ($0, sample, pressure.progress) }
        return (true, seam.map { ($0.side, (bands.isEmpty ? $0 : $0.fullEdge).encode(sample)) })
    }
}
