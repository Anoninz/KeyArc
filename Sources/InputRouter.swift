import Carbon
import Synchronization
import CoreGraphics
import Foundation

final class InputRouter {
    struct Lease: Equatable {
        let generation: UInt64
        let epoch: UInt32
    }

    enum Mode: Equatable {
        case local
        case pending(Lease)
        case remote(peer: UUID, lease: Lease)

        var lease: Lease? {
            switch self {
            case .local: return nil
            case .pending(let lease), .remote(_, let lease): return lease
            }
        }
    }

    struct Settings {
        var rules: [CGKeyCode: [KeyRule]] = [:]
        var gestureActions: [String: GestureAction] = [:]
        var keyboard = false
        var reverseScroll = false
        var gestures = false
        var showOverlay = true
        var excludedFrontmostApp = false
        var recordingShortcut = false
        var naturalScroll: Bool?
    }

    private struct Presses {
        var bits = SIMD8<UInt64>(repeating: 0)
        subscript(index: Int) -> Bool {
            get { bits[index / 64] & (1 << (index % 64)) != 0 }
            set {
                let mask: UInt64 = 1 << (index % 64)
                if newValue { bits[index / 64] |= mask }
                else { bits[index / 64] &= ~mask }
            }
        }
        mutating func include(_ other: Self) {
            for part in 0..<8 { bits[part] |= other.bits[part] }
        }
    }

    private struct Edge {
        let index: Int
        let state: UInt16 // up, down, repeat
    }

    private static let mouseOffset = 256
    private static let modifiers: [Int: (CGEventFlags, UInt64, UInt64)] = [
        0x3B: (.maskControl, 0x0001, 0x2001), 0x3E: (.maskControl, 0x2000, 0x2001),
        0x38: (.maskShift, 0x0002, 0x0006), 0x3C: (.maskShift, 0x0004, 0x0006),
        0x37: (.maskCommand, 0x0008, 0x0018), 0x36: (.maskCommand, 0x0010, 0x0018),
        0x3A: (.maskAlternate, 0x0020, 0x0060), 0x3D: (.maskAlternate, 0x0040, 0x0060),
        0x3F: (.maskSecondaryFn, 0, 0),
    ]
    private static let supportedEvents: [CGEventType] = [
        .keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
        .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel,
    ]
    private static let keyboardLayouts: [Int] = (0..<256).map { type in
        switch KBGetLayoutType(Int16(type)) {
        case UInt32(kKeyboardISO): return 1
        case UInt32(kKeyboardJIS): return 2
        default: return 0
        }
    }
    private static let hidTable: [[UInt16]] = (0..<3).map { layout in
        (0..<256).map { keyarc_core_mac_hid(UInt16($0), UInt8(layout)) }
    }

    struct Hotkey: Decodable {
        let mods: [String]
        let hid: UInt16

        var flags: CGEventFlags {
            mods.reduce(into: []) { result, mod in
                switch mod {
                case "control": result.insert(.maskControl)
                case "option": result.insert(.maskAlternate)
                case "command": result.insert(.maskCommand)
                case "shift": result.insert(.maskShift)
                default: break
                }
            }
        }
        var macKey: Int? { InputRouter.hidTable[0].firstIndex(of: hid) }
    }

    struct Switching {
        var emergency: Hotkey?
        var shortcuts: [(String, Hotkey)] = []
        var edge = KVMEdgePressure.Settings()
        var topology = KVMTopology(displays: [], side: .right, corners: 24)
        var edgePeer: String?
        var routes: [KVMTopology.Route] = []
        var names: [String: String] = [:]
        var generation: UInt32 = 0
        var revision: UInt64 = 0
    }

    struct SwitchIntent {
        let target: String
        let seam: KVMTopology.Seam?
        let position: UInt16
        let displayGeneration: UInt32
    }

    // Integral CG mouse deltas contribute at least one point each. At most
    // 23 nonzero samples can remain below threshold, even on high-rate mice.
    private struct LocalMotion {
        var samples = [(time: UInt64, length: Double)](repeating: (0, 0), count: 24)
        var head = 0
        var count = 0
        var total = 0.0

        mutating func add(_ event: CGEvent) -> Bool {
            let now = event.timestamp
            let length = hypot(Double(event.getIntegerValueField(.mouseEventDeltaX)),
                               Double(event.getIntegerValueField(.mouseEventDeltaY)))
            guard length > 0 else { return false }
            while count > 0 && now &- samples[head].time > 400_000_000 {
                total -= samples[head].length
                head = (head + 1) % samples.count
                count -= 1
            }
            if count == 0 { total = 0 }
            samples[(head + count) % samples.count] = (now, length)
            count += 1
            total += length
            return total >= 24 || count == samples.count
        }
    }

    private var receiving: UInt64 = 0
    private var motion = LocalMotion()
    private var pendingYield: UInt64?
    private var yieldSent = false
    private var didYield: (UInt64) -> Void = { _ in }

    func observeReceiver(_ generation: UInt64, onYield: @escaping (UInt64) -> Void) {
        onOwnerAsync {
            self.receiving = generation
            self.motion = LocalMotion()
            if generation != 0 { self.pressure = KVMEdgePressure() }
            self.didYield = onYield
            self.pendingYield = nil
            self.yieldSent = false
            self.cancelCue()
        }
    }

    private func observePhysical(_ event: CGEvent, type: CGEventType, edge: Edge?) {
        guard !yieldSent && pendingYield == nil else { return }
        let movement = type == .mouseMoved || draggedButton(event, type: type) != nil
        guard edge?.state == 1 || (movement && motion.add(event)) else { return }
        pendingYield = receiving
        if testing { flushYield() } else { tap.signalWork() }
    }

    private let captureAllowed = Atomic(false)
    private let targetShortcutsEnabled = Atomic(false)
    private var switching = Switching()
    #if KVM_TESTS
    var installedSwitching: Switching { switching }
    #endif
    private var switchKeys = Presses()
    private var emergencyKeys = Presses()
    private var pressure = KVMEdgePressure()
    private let cueCancelled = Atomic(false)
    private let cueGeneration = Atomic<UInt64>(0)
    private var cuePoint: CGPoint?
    private var cueVisible = false
    private var overlay: KVMEdgeOverlay? // main queue only

    private func cancelCue() {
        pressure.cancel()
        cuePoint = nil
        guard cueVisible else { return }
        cueVisible = false
        _ = cueGeneration.wrappingAdd(1, ordering: .acquiringAndReleasing)
        DispatchQueue.main.async { [weak self] in self?.overlay?.dismiss() }
    }

    private func flushCue() {
        guard let point = cuePoint, let seam = pressure.activeSeam else { return }
        cuePoint = nil
        guard let peer = switching.routes.first(where: { $0.seam == seam })?.target ?? switching.edgePeer else {
            cancelCue()
            return
        }
        let name = switching.names[peer] ?? ""
        let progress = pressure.progress
        let token = cueGeneration.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        let timestamp = DispatchTime.now().uptimeNanoseconds
        cueVisible = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.cueGeneration.load(ordering: .acquiring) == token,
                  DispatchTime.now().uptimeNanoseconds &- timestamp < 300_000_000 else { return }
            if self.overlay == nil { self.overlay = KVMEdgeOverlay() }
            self.overlay?.show(seam, point: point, progress: progress, name: name)
        }
    }
    private var intent: SwitchIntent?
    private var didRequestSwitch: (SwitchIntent) -> Void = { _ in }

    func setSwitching(_ value: Switching, onSwitch: @escaping (SwitchIntent) -> Void) {
        targetShortcutsEnabled.store(!value.shortcuts.isEmpty, ordering: .releasing)
        onOwnerAsync {
            if self.switching.revision != value.revision || self.switching.generation != value.generation || !value.edge.enabled ||
                self.switching.edgePeer != value.edgePeer || self.switching.routes != value.routes {
                self.cancelCue()
                if self.intent?.seam != nil { self.intent = nil }
            }
            if self.switching.generation != value.generation { self.pressure = KVMEdgePressure() }
            self.switching = value
            self.didRequestSwitch = onSwitch
        }
    }

    func invalidateCapture() {
        captureAllowed.store(false, ordering: .releasing)
        if !testing { cueCancelled.store(true, ordering: .releasing); tap.signalWork() }
    }

    private func requestSwitch(_ target: String, seam: KVMTopology.Seam? = nil, position: UInt16 = 0) {
        if target == "local" { invalidateCapture() }
        let request = SwitchIntent(target: target, seam: seam, position: position,
                                   displayGeneration: switching.generation)
        if testing { didRequestSwitch(request) }
        else {
            intent = request
            tap.signalWork()
        }
    }

    private func reservedRoute(_ event: CGEvent, type: CGEventType, edge: Edge?) -> Bool? {
        guard (type == .keyDown || type == .keyUp), let edge else { return nil }
        let key = edge.index
        if emergencyKeys[key] {
            if edge.state == 0 { emergencyKeys[key] = false }
            return true
        }
        if switchKeys[key] {
            if edge.state == 0 { switchKeys[key] = false }
            return false
        }
        guard edge.state == 1, !settings.recordingShortcut || mode.lease != nil else { return nil }
        let kind = Int(event.getIntegerValueField(.keyboardEventKeyboardType))
        let layout = (0..<256).contains(kind) ? Self.keyboardLayouts[kind] : 0
        let hid = Self.hidTable[layout][key]
        let flags = event.flags.intersection([.maskControl, .maskAlternate, .maskCommand, .maskShift])
        if let emergency = switching.emergency, emergency.hid == hid && emergency.flags == flags {
            emergencyKeys[key] = true
            // The system may not see modifier downs swallowed by remote capture.
            if mode.lease != nil { returnLocal() }
            revoke()
            return true
        }
        if receiving == 0, targetShortcutsEnabled.load(ordering: .acquiring),
           let (target, _) = switching.shortcuts.first(where: { $0.1.hid == hid && $0.1.flags == flags }) {
            switchKeys[key] = true
            requestSwitch(target)
            return false
        }
        return nil
    }

    private let keyboard = KeyboardRemapper()
    private let scroll = MouseScrollReverser()
    private let gestures = MouseGestureController()
    private var settings = Settings()
    private(set) var mode = Mode.local
    private var physical = Presses()
    private var delivered = Presses()
    private var quarantine = Presses()
    private var lastFlags: CGEventFlags = []
    // Integer hundredths retain subpixel motion exactly, including direction changes.
    struct PointerMotion {
        private let percent: Int64
        private var x: Int64 = 0
        private var y: Int64 = 0

        init(percent: Int? = nil, platform: String? = nil) {
            if platform == "windows", let percent, (10...400).contains(percent) {
                self.percent = Int64(percent)
            } else {
                self.percent = 100
            }
        }

        mutating func move(_ dx: Int64, _ dy: Int64) -> (Int32, Int32) {
            func axis(_ delta: Int64, _ remainder: inout Int64) -> Int32 {
                let total = Int64(Int32(clamping: delta)) * percent + remainder
                remainder = total % 100
                return Int32(clamping: total / 100)
            }
            return (axis(dx, &x), axis(dy, &y))
        }
    }

    private var pointer = PointerMotion()
    private var wheelX = 0.0
    private var wheelY = 0.0
    private var revoked = false
    private var media: [(Int, Bool, CGEventFlags)] = []
    enum Submission { case accepted, stale, failed }
    private var send: (KeyArcKvmInput) -> Submission = { _ in .failed }
    private var didRevoke: () -> Void = {}
    private let testing: Bool
    private let testRelease: ((Int) -> Void)?
    private let tap: EventTap

    private final class TapCallbacks {
        weak var router: InputRouter?
    }

    init(testing: Bool = false, testRelease: ((Int) -> Void)? = nil) {
        self.testing = testing
        self.testRelease = testRelease
        let callbacks = TapCallbacks()
        tap = EventTap(events: Self.supportedEvents, recover: {
            callbacks.router?.recover()
        }, work: {
            callbacks.router?.flush()
        }, handle: { type, event in
            guard let router = callbacks.router else { return event }
            return router.route(event, type: type)
        })
        // No tap is installed until configure, after the router is published.
        callbacks.router = self
        media.reserveCapacity(256)
        _ = Self.keyboardLayouts
        _ = Self.hidTable
        _ = Self.modifiers
    }

    var isRunning: Bool { !testing && tap.isRunning }
    var healthy: Bool { testing || tap.healthy }
    var scrollAvailable: Bool { scroll.available }

    private func onOwner<T>(_ work: @escaping () -> T) -> T {
        testing ? work() : tap.sync(work)
    }

    private func onOwnerAsync(_ work: @escaping () -> Void) {
        if testing { work() } else { tap.perform(work) }
    }

    func prepareAsync(_ lease: Lease, ifCurrent: @escaping () -> Bool, result: @escaping (Bool) -> Void) {
        onOwnerAsync { result(ifCurrent() && self.prepare(lease)) }
    }

    func activateAsync(_ lease: Lease, peer: UUID, pointer: PointerMotion, result: @escaping (Bool) -> Void) {
        onOwnerAsync { result(self.activate(lease, peer: peer, pointer: pointer)) }
    }

    func restoreAsync() {
        invalidateCapture()
        onOwnerAsync { self.returnLocal() }
    }

    func attach(send: @escaping (KeyArcKvmInput) -> Submission, revoked: @escaping () -> Void) {
        onOwner {
            self.send = send
            self.didRevoke = revoked
        }
    }

    @discardableResult
    func configure(_ settings: Settings, listen: Bool, canPost: Bool, retry: Bool = true) -> Bool {
        onOwner {
            if !self.testing { self.flush() }
            if self.settings.keyboard && !settings.keyboard {
                self.keyboard.releasePressedKeys(post: canPost && !self.testing)
            }
            if self.settings.gestures && (!settings.gestures
                || self.settings.excludedFrontmostApp != settings.excludedFrontmostApp) {
                self.gestures.cancel()
            }
            if self.settings.reverseScroll && !settings.reverseScroll { self.scroll.forgetSenders() }
            if !listen || !canPost || settings.recordingShortcut { self.cancelCue() }
            self.settings = settings
            self.keyboard.rules = settings.rules
            self.gestures.actions = settings.gestureActions
            self.gestures.bypassFrontmost = settings.excludedFrontmostApp
            self.gestures.showOverlay = settings.showOverlay
            if !self.testing { self.flush() }
            guard !self.testing else { return false }
            if !listen {
                self.returnLocal()
                self.delivered = Presses()
                return self.tap.setEnabled(false)
            }
            if self.tap.isRunning { return true }
            guard retry else { return false }
            self.resync()
            return self.tap.setEnabled(true)
        }
    }

    func cancelGesture() {
        onOwner {
            self.gestures.cancel()
            if !self.testing { self.flush() }
        }
    }

    func prepare(_ lease: Lease) -> Bool {
        onOwner {
            guard self.mode == .local, self.testing || self.tap.isRunning else { return false }
            self.cancelCue()
            if !self.testing { self.flush() }
            self.keyboard.releasePressedKeys(post: !self.testing)
            self.gestures.cancel()
            self.releaseDelivered()
            self.quarantine.include(self.physical)
            self.wheelX = 0
            self.wheelY = 0
            self.captureAllowed.store(true, ordering: .releasing)
            self.mode = .pending(lease)
            if !self.testing { self.flush() }
            return true
        }
    }

    @discardableResult
    func activate(_ lease: Lease, peer: UUID, pointer: PointerMotion = .init()) -> Bool {
        onOwner {
            guard self.captureAllowed.load(ordering: .acquiring) else { return false }
            guard self.mode == .pending(lease) else {
                return self.mode == .remote(peer: peer, lease: lease)
            }
            self.pointer = pointer
            self.mode = .remote(peer: peer, lease: lease)
            return true
        }
    }

    func returnLocal(lease: Lease? = nil) {
        onOwner {
            guard let current = self.mode.lease, lease == nil || lease == current else { return }
            self.invalidateCapture()
            self.quarantine.include(self.physical)
            self.pointer = PointerMotion()
            self.mode = .local
            self.pressure.switched(at: DispatchTime.now().uptimeNanoseconds / 1_000_000)
            self.wheelX = 0
            self.wheelY = 0
        }
    }

    func stop(canPost: Bool) {
        onOwner {
            self.cancelCue()
            if !self.testing { self.flush() }
            self.returnLocal()
            self.keyboard.releasePressedKeys(post: canPost && !self.testing)
            self.gestures.cancel()
            if !self.testing {
                self.flush()
                _ = self.tap.setEnabled(false)
            }
        }
    }

    // All event decisions, including the physical-key ledger, execute on the
    // capture thread. Tests feed constructed events without installing a tap.
    func route(_ event: CGEvent, type: CGEventType) -> CGEvent? {
        if SyntheticEvent.contains(event) { return event }
        lastFlags = event.flags
        let edge = physicalEdge(event, type: type)
        if mode.lease != nil && !captureAllowed.load(ordering: .acquiring) { returnLocal() }
        if let edge, edge.state != 2 { physical[edge.index] = edge.state == 1 }
        if receiving != 0 && mode == .local { observePhysical(event, type: type, edge: edge) }
        if let pass = reservedRoute(event, type: type, edge: edge) {
            if let edge, edge.state == 0 { quarantine[edge.index] = false }
            return pass ? event : nil
        }
        if let button = draggedButton(event, type: type), quarantine[Self.mouseOffset + button] {
            return nil
        }
        if let edge {
            if quarantine[edge.index] {
                if edge.state == 0 { quarantine[edge.index] = false }
                return nil
            }
        }
        switch mode {
        case .remote(_, let lease):
            forward(event, type: type, edge: edge, lease: lease)
            return nil
        case .pending:
            if edge != nil || type == .flagsChanged || type == .keyDown || type == .keyUp {
                // The newly arrived key was never sent to the receiver.
                mode = .local
                revoke()
            } else {
                return nil
            }
        case .local: break
        }

        if receiving == 0 && !settings.recordingShortcut && (switching.edgePeer != nil || !switching.routes.isEmpty) &&
            (type == .mouseMoved || draggedButton(event, type: type) != nil) {
            let delta = CGPoint(x: event.getDoubleValueField(.mouseEventDeltaX),
                                y: event.getDoubleValueField(.mouseEventDeltaY))
            let dragging = (0..<5).contains { physical[Self.mouseOffset + $0] }
            let seam = pressure.move(point: event.location, delta: delta, dragging: dragging,
                    at: event.timestamp / 1_000_000, topology: switching.topology, settings: switching.edge)
            if let seam {
                if let route = switching.routes.first(where: { $0.seam == seam }) {
                    requestSwitch(route.target, seam: seam, position: route.position(event.location))
                } else if let peer = switching.edgePeer {
                    requestSwitch(peer, seam: seam, position: seam.encode(event.location))
                }
            }
            if !testing && (pressure.activeSeam != nil || cueVisible || cuePoint != nil) {
                cuePoint = event.location
                tap.signalWork()
            }
        }

        var result: CGEvent? = event
        switch type {
        case .keyDown, .keyUp:
            guard settings.keyboard else { break }
            switch keyboard.route(event, type: type, recording: settings.recordingShortcut) {
            case .keyboard(let output): result = output
            case .media(let code, let down, let flags):
                if media.count < 256 { media.append((code, down, flags)) }
                result = nil
            }
        case .scrollWheel where settings.reverseScroll:
            result = scroll.route(event)
        case .rightMouseDown, .leftMouseDown:
            if settings.gestures { result = gestures.route(event, type: type) }
        case .rightMouseDragged, .rightMouseUp:
            if settings.gestures || gestures.intercepting { result = gestures.route(event, type: type) }
        default: break
        }
        if let edge, edge.state != 2 {
            if edge.state == 0 { delivered[edge.index] = false }
            else if result != nil, edge.index >= Self.mouseOffset || keycode(event) == edge.index {
                delivered[edge.index] = true
            }
        }
        if !testing && (!media.isEmpty || gestures.hasDeferred || scroll.hasDeferred) { tap.signalWork() }
        return result
    }

    private func keycode(_ event: CGEvent) -> Int {
        Int(event.getIntegerValueField(.keyboardEventKeycode))
    }

    private func draggedButton(_ event: CGEvent, type: CGEventType) -> Int? {
        switch type {
        case .leftMouseDragged: return 0
        case .rightMouseDragged: return 1
        case .otherMouseDragged:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return (2...4).contains(button) ? button : nil
        default: return nil
        }
    }

    private func physicalEdge(_ event: CGEvent, type: CGEventType) -> Edge? {
        let key = keycode(event)
        switch type {
        case .keyDown, .keyUp:
            guard (0..<256).contains(key) else { return nil }
            let action: UInt16 = type == .keyUp ? 0 : event.getIntegerValueField(.keyboardEventAutorepeat) != 0 ? 2 : 1
            return Edge(index: key, state: action)
        case .flagsChanged:
            guard let (group, side, sides) = Self.modifiers[key] else { return nil }
            let raw = event.flags.rawValue
            let down = event.flags.contains(group) && (side == 0
                || (raw & sides == 0 ? !physical[key] : raw & side != 0))
            return Edge(index: key, state: down ? 1 : 0)
        case .leftMouseDown, .leftMouseUp:
            return Edge(index: Self.mouseOffset, state: type == .leftMouseDown ? 1 : 0)
        case .rightMouseDown, .rightMouseUp:
            return Edge(index: Self.mouseOffset + 1, state: type == .rightMouseDown ? 1 : 0)
        case .otherMouseDown, .otherMouseUp:
            let button = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            guard (2...4).contains(button) else { return nil }
            return Edge(index: Self.mouseOffset + button, state: type == .otherMouseDown ? 1 : 0)
        default: return nil
        }
    }

    private func forward(_ event: CGEvent, type: CGEventType, edge: Edge?, lease: Lease) {
        func enqueue(_ tag: UInt16, _ flags: UInt16, _ a: Int32, _ b: Int32) -> Bool {
            let record = KeyArcKvmInput(generation: lease.generation, epoch: lease.epoch,
                                       tag: tag, flags: flags, a: a, b: b)
            let result = send(record)
            guard result != .accepted else { return true }
            quarantine.include(physical)
            pointer = PointerMotion()
            mode = .local
            invalidateCapture()
            // During a handoff the old generation can be stale before the
            // restore action reaches Swift. The core has already revoked it.
            if result == .failed { revoke() }
            return false
        }

        if let edge {
            if edge.index >= Self.mouseOffset {
                _ = enqueue(2, edge.state, Int32(edge.index - Self.mouseOffset + 1), 0)
                return
            }
            let kind = Int(event.getIntegerValueField(.keyboardEventKeyboardType))
            let layout = (0..<256).contains(kind) ? Self.keyboardLayouts[kind] : 0
            let hid = Self.hidTable[layout][edge.index]
            if hid != 0 { _ = enqueue(1, edge.state, 7, Int32(hid)) }
            return
        }
        switch type {
        case .flagsChanged where keycode(event) == 0x39:
            // Quartz exposes only the lock-state change. Transmit a complete
            // Caps Lock press for each transition without holding a remote key.
            if enqueue(1, 1, 7, 0x39) { _ = enqueue(1, 0, 7, 0x39) }
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let (x, y) = pointer.move(event.getIntegerValueField(.mouseEventDeltaX),
                                      event.getIntegerValueField(.mouseEventDeltaY))
            if x != 0 || y != 0 { _ = enqueue(3, 0, x, y) }
        case .scrollWheel:
            let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            func wheel(_ line: CGEventField, _ fixed: CGEventField, sign: Double = 1,
                       remainder: inout Double) -> Int32 {
                let units = continuous ? event.getDoubleValueField(fixed) : Double(event.getIntegerValueField(line))
                guard units.isFinite else { return 0 }
                let total = units * (120 * sign) + remainder
                if total >= Double(Int32.max) { remainder = 0; return .max }
                if total <= Double(Int32.min) { remainder = 0; return .min }
                let whole = Int32(total)
                remainder = total - Double(whole)
                return whole
            }
            // Quartz horizontal deltas are left-positive; the wire is right-positive.
            let x = wheel(.scrollWheelEventDeltaAxis2, .scrollWheelEventFixedPtDeltaAxis2, sign: -1, remainder: &wheelX)
            let flip = settings.naturalScroll == true && (!continuous || scroll.isKnownMouse(event))
            let y = wheel(.scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1,
                          sign: flip ? -1 : 1, remainder: &wheelY)
            if x != 0 || y != 0 { _ = enqueue(4, 0, x, y) }
        default: break
        }
    }

    private func revoke() {
        invalidateCapture()
        intent = nil
        if testing { didRevoke() }
        else {
            revoked = true
            tap.signalWork()
        }
    }

    private func resync() {
        var held = Presses()
        for key in 0..<256 { held[key] = CGEventSource.keyState(.hidSystemState, key: CGKeyCode(key)) }
        for button in 0..<5 {
            if let code = CGMouseButton(rawValue: UInt32(button)) {
                held[Self.mouseOffset + button] = CGEventSource.buttonState(.hidSystemState, button: code)
            }
        }
        physical = held
        for index in 0..<(Self.mouseOffset + 5) where !held[index] { quarantine[index] = false }
    }

    private func recover() {
        // Drop unposted effects from the invalid tap generation. The mapped
        // keys already delivered are balanced by the following release.
        media.removeAll(keepingCapacity: true)
        scroll.discardDeferred()
        gestures.discardDeferred()
        returnLocal()
        keyboard.releasePressedKeys(post: true)
        gestures.cancel()
        releaseDelivered()
        resync()
        quarantine.include(physical)
        revoke()
    }

    private func releaseDelivered() {
        for index in 0..<(Self.mouseOffset + 5) where delivered[index] {
            if testing {
                testRelease?(index)
                continue
            }
            let event: CGEvent?
            if index < Self.mouseOffset {
                event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(index), keyDown: false)
                if let (group, side, sides) = Self.modifiers[index] {
                    var raw = lastFlags.rawValue & ~side
                    if raw & sides == 0 { raw &= ~group.rawValue }
                    lastFlags = CGEventFlags(rawValue: raw)
                    event?.type = .flagsChanged
                    event?.flags = lastFlags
                }
            } else {
                let button = index - Self.mouseOffset
                guard let code = CGMouseButton(rawValue: UInt32(button)),
                      let point = CGEvent(source: nil)?.location else { continue }
                let type: CGEventType = button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp
                event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: code)
            }
            if let event {
                SyntheticEvent.mark(event)
                event.post(tap: .cgSessionEventTap)
            }
        }
        delivered = Presses()
    }

    private func flushYield() {
        if let generation = pendingYield {
            pendingYield = nil
            if generation == receiving {
                yieldSent = true
                didYield(generation)
            }
        }
    }

    private func flush() {
        flushYield()
        if cueCancelled.exchange(false, ordering: .acquiringAndReleasing) { cancelCue() }
        if cuePoint != nil {
            if pressure.activeSeam == nil { cancelCue() } else { flushCue() }
        }
        if let intent {
            self.intent = nil
            didRequestSwitch(intent)
        }
        if revoked {
            revoked = false
            didRevoke()
        }
        for (code, down, flags) in media {
            MediaKey.post(code: code, isDown: down, flags: flags)
        }
        media.removeAll(keepingCapacity: true)
        scroll.flush()
        gestures.flush()
    }
}
