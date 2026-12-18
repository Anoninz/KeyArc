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

    // A timed-out refresh may already be executing on the owner. Revocation
    // must also reach that snapshot without waiting for another refresh.
    final class ShortcutRecording {
        private let valid = Atomic(true)
        var active: Bool { valid.load(ordering: .acquiring) }
        func cancel() { valid.store(false, ordering: .releasing) }

        func confirm(_ result: ListenerResult?) -> Bool {
            guard result?.shortcutSession === self else { cancel(); return false }
            return active
        }
    }

    struct Settings {
        var rules: [CGKeyCode: [KeyRule]] = [:]
        var gestureActions: [String: GestureAction] = [:]
        var mouseRules: MouseRuleDocument?
        var mouseExcluded = false
        var frontmost = ""
        var frontmostPID: Int32 = 0
        var mouseRecording: MouseRecording?
        var keyboard = false
        var reverseScroll = false
        var gestures = false
        var showOverlay = true
        var excludedFrontmostApp = false
        var shortcutSession: ShortcutRecording?
        var recordingShortcut: Bool { shortcutSession?.active == true }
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
    // A physical takeover can land on a target the receiver has already
    // pressed. Publish only the currently delivered owners before yielding.
    // The control queue never waits on the tap or trusts an injected echo.
    private let localLow = Atomic<UInt64>(0)
    private let localHigh = Atomic<UInt64>(0)
    private let localAux = Atomic<UInt64>(0)

    // Core can end reception before the injector is allowed to post its
    // final Ups. Keep publishing *local* owners without reviving that lease.
    private let pendingRelease = Atomic(false)
    // Only the owner changes this epoch. Odd means this installation's
    // physical snapshot has been published. Reinstall fences old leases.
    private let ownerEpoch = Atomic<UInt64>(0)
    var receiverReleasePending: Bool { pendingRelease.load(ordering: .acquiring) }
    var receiverListener: UInt64? {
        let epoch = ownerEpoch.load(ordering: .acquiring)
        guard epoch & 1 == 1, isRunning, !stalled else { return nil }
        return ownerEpoch.load(ordering: .acquiring) == epoch ? epoch : nil
    }
    var receiverOwnersReady: Bool { receiverListener != nil }
    private func invalidateOwners() {
        ownerEpoch.store(ownerEpoch.load(ordering: .relaxed) & ~1, ordering: .releasing)
    }
    // The control queue can consume the first packet before observeReceiver
    // reaches this loop. Publish for the entire sharing interval, including
    // between leases, and only then advertise this installation as ready.
    private var sharingOwners = false
    private var trackingOwners: Bool { sharingOwners || receiving != 0 || receiverReleasePending }

    private func markOwnersReady() {
        ownerEpoch.store((ownerEpoch.load(ordering: .relaxed) &+ 2) | 1, ordering: .releasing)
    }

    var receiverReleaseChanged: (() -> Void)?

    func setReceiverReleasePending(_ value: Bool) {
        guard pendingRelease.exchange(value, ordering: .acquiringAndReleasing) != value else { return }
        onOwnerAsync {
            self.publishOwners()
            self.receiverReleaseChanged?()
        }
    }

    private func publishOwners(clear: Bool = false) {
        let tracking = !clear && trackingOwners
        var active = tracking ? delivered : Presses()
        if tracking {
            for destination in owners.keys {
                switch destination {
                case .key(let code) where (0..<128).contains(code): active[code] = true
                case .media(let code) where (0..<32).contains(code): active[288 + code] = true
                default: break
                }
            }
        }
        localLow.store(active.bits[0], ordering: .releasing)
        localHigh.store(active.bits[1], ordering: .releasing)
        localAux.store(active.bits[4], ordering: .releasing)
    }

    func ownsKey(_ code: UInt16) -> Bool {
        guard code < 128 else { return false }
        let bank = code < 64 ? localLow.load(ordering: .acquiring) : localHigh.load(ordering: .acquiring)
        return bank & (1 << (code % 64)) != 0
    }

    func ownsButton(_ number: UInt32) -> Bool {
        number < 5 && localAux.load(ordering: .acquiring) & (1 << number) != 0
    }

    func ownsMedia(_ code: Int) -> Bool {
        (0..<32).contains(code) && localAux.load(ordering: .acquiring) & (1 << (32 + code)) != 0
    }
    private var motion = LocalMotion()
    private var pendingYield: UInt64?
    private var yieldSent = false
    private var didYield: (UInt64) -> Void = { _ in }

    func observeReceiver(_ generation: UInt64, onYield: @escaping (UInt64) -> Void) {
        onOwnerAsync {
            if generation != 0 {
                self.settings.mouseRecording?.finish()
                self.releaseMappings(mouse: true, keys: false, post: true)
                if !self.testing { self.flushMedia() }
            }
            self.receiving = generation
            self.publishOwners()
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
        if !testing { tap.signalWork() }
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
    private var inspection = InspectionBuffer()
    // Odd epochs allow capture. Closing the gate never waits for the owner.
    private let inspectionEpoch = Atomic<UInt64>(0)
    private var bufferEpoch: UInt64 = 0
    private var decision = InputDecision.pass
    private var owners: [Destination: Int] = [:]
    private var gesturePulses: [Hold] = []
    private var mouseHeld: [Int: Hold] = [:]
    private var keyHeld: [Int: Hold] = [:]
    private var swallowed = Set<Int>()
    // The five-button protocol cannot carry these. Retain locally delivered
    // downs separately so a lease transition can release and fence them.
    private var extraDelivered = Set<Int>()
    private var draining = false
    private var drainCheckPending = false
    private var isolatedHigh = Set<Int>()
    private var cancellingEscape = false
    var drained: (() -> Void)?
    var interrupted: (() -> Void)?

    @discardableResult
    func inspect(_ enabled: Bool) -> UInt64 {
        var old = inspectionEpoch.load(ordering: .acquiring)
        while true {
            let next = (old &+ 2) & ~1 | (enabled ? 1 : 0)
            let result = inspectionEpoch.compareExchange(expected: old, desired: next, ordering: .acquiringAndReleasing)
            if result.exchanged {
                onOwnerAsync {
                    guard self.inspectionEpoch.load(ordering: .acquiring) == next else { return }
                    self.bufferEpoch = next
                    self.inspection.reset(active: enabled)
                }
                return next
            }
            old = result.original
        }
    }

    func inspecting(_ epoch: UInt64) -> Bool {
        epoch & 1 == 1 && inspectionEpoch.load(ordering: .acquiring) == epoch
    }

    // Bound outstanding cross-queue observations independently of the history.
    // A pause, clear, or reopen fences both queued and in-progress decisions.
    private let receiverSlots = DispatchSemaphore(value: 32)
    var receiverInspection: UInt64? {
        let epoch = inspectionEpoch.load(ordering: .acquiring)
        return epoch & 1 == 1 ? epoch : nil
    }

    func observeInjection(_ sample: InputSample, epoch: UInt64) {
        guard inspecting(epoch), receiverSlots.wait(timeout: .now()) == .success else { return }
        onOwnerAsync {
            defer { self.receiverSlots.signal() }
            guard self.bufferEpoch == epoch, self.inspecting(epoch) else { return }
            if !self.testing && IsSecureEventInputEnabled() { self.interrupt(); return }
            self.inspection.append(sample)
        }
    }

    func afterOwner(_ work: @escaping () -> Void) {
        onOwnerAsync { DispatchQueue.main.async(execute: work) }
    }

    func readSamples(_ epoch: UInt64, completion: @escaping ([InputSample]?) -> Void) {
        onOwnerAsync {
            let batch = self.bufferEpoch == epoch && self.inspecting(epoch) ? self.inspection.drain() : nil
            DispatchQueue.main.async { completion(self.inspecting(epoch) ? batch : nil) }
        }
    }

    func samples() -> [InputSample]? {
        precondition(testing)
        return inspecting(bufferEpoch) ? inspection.drain() : nil
    }

    private func interrupt() {
        settings.mouseRecording?.finish()
        inspect(false)
        interrupted?()
    }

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
        }, restored: { installed in
            callbacks.router?.restorePhysicalState(installed: installed)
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

    var isRunning: Bool {
        #if KVM_TESTS
        if testing { return simulatedTapRunning }
        #endif
        return !testing && tap.isRunning
    }
    var healthy: Bool { testing || tap.healthy }
    var stalled: Bool {
        #if KVM_TESTS
        if testing { return simulatedStall }
        #endif
        return !testing && tap.stalled
    }
    var scrollAvailable: Bool { scroll.available }

    private func onOwner<T>(_ work: @escaping () -> T) -> T {
        testing ? work() : tap.sync(work)
    }

    private func onOwnerAsync(_ work: @escaping () -> Void) {
        #if KVM_TESTS
        if testing && simulateAsyncOwner { tap.perform(work); return }
        #endif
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

    private var requestedFrontmost: Int32? // host only
    // Only the owner advances this state. A missed host deadline must not
    // discard the obligation to balance downs from the last applied settings.
    private var appliedCanPost = false

    struct ListenerResult {
        let running: Bool
        let recordingReady: Bool
        let shortcutSession: ShortcutRecording?
    }

    func needsSharingListener(enabled: Bool) -> Bool { enabled || receiverReleasePending }

    // Both periodic and explicit refreshes go through this host policy.
    // Local-only builds retain their existing manual retry behavior.
    func refreshFromHost(_ next: Settings, localListener: Bool, sharingEnabled: Bool, permission: Bool,
                         listenerFailed: Bool, retry: Bool = false) -> ListenerResult? {
        let sharing = needsSharingListener(enabled: sharingEnabled)
        return configureFromHost(next, listen: permission && (localListener || sharing), canPost: permission,
                                 retry: sharing || retry || !listenerFailed || isRunning, sharing: sharing)
    }

    // Only the input owner records attempts, including failed immediate
    // recovery after tap loss. A skipped host request cannot consume a retry.
    private var nextSharingInstall: UInt64 = 0
    private var installClock: UInt64 {
        #if KVM_TESTS
        if let simulatedTime { return simulatedTime }
        #endif
        return DispatchTime.now().uptimeNanoseconds
    }

    private func installationFailed() {
        nextSharingInstall = installClock &+ 1_000_000_000
        abandonDrain()
    }

    // Main-thread requests are serialized by the input owner. An expired
    // request never acknowledges a session just because another feature
    // already has the tap running.
    func configureFromHost(_ next: Settings, listen: Bool, canPost: Bool, retry: Bool,
                           sharing: Bool = false) -> ListenerResult? {
        // Fence in-flight queries on main even if the input loop is already
        // stalled. The owner discards its staged work before flushing below.
        let changedApp = requestedFrontmost != next.frontmostPID
        requestedFrontmost = next.frontmostPID
        if changedApp || !listen || !next.gestures || next.excludedFrontmostApp { gestures.invalidateClicks() }
        if changedApp || !listen || !next.reverseScroll { scroll.invalidateReplay() }
        return tap.syncIfReady {
            let running = self.configure(next, listen: listen, canPost: canPost, retry: retry, sharing: sharing)
            let ready: Bool
            if let session = next.mouseRecording {
                ready = running && listen && canPost && self.settings.mouseRecording === session
                    && !session.finished && DispatchTime.now().uptimeNanoseconds < session.deadline
            } else {
                ready = false
            }
            // Web key capture also works without an installed tap.
            let shortcut = self.mode == .local && self.receiving == 0 && self.settings.recordingShortcut
                ? self.settings.shortcutSession : nil
            return ListenerResult(running: running, recordingReady: ready, shortcutSession: shortcut)
        }
    }

    @discardableResult
    func configure(_ settings: Settings, listen: Bool, canPost: Bool, retry: Bool = true,
                   sharing: Bool = false) -> Bool {
        onOwner {
            let publishForSharing = listen && canPost && (sharing || self.receiverReleasePending)
            let sharingChanged = self.sharingOwners != publishForSharing
            if sharingChanged {
                self.invalidateOwners()
                self.sharingOwners = publishForSharing
            }
            let changedApp = self.settings.frontmostPID != settings.frontmostPID
            if self.settings.gestures && (changedApp || !listen || !settings.gestures
                || self.settings.excludedFrontmostApp != settings.excludedFrontmostApp) {
                self.discardGestureWork()
            }
            if changedApp || !listen || self.settings.reverseScroll && !settings.reverseScroll {
                self.scroll.discardDeferred()
            } else {
                self.scroll.reconcileReplay()
            }
            if !self.testing { self.flush() }
            let resetMouse = changedApp
                || self.settings.mouseExcluded != settings.mouseExcluded
                || self.settings.mouseRules?.revision != settings.mouseRules?.revision
                || settings.mouseRecording !== self.settings.mouseRecording
            self.releaseMappings(mouse: resetMouse || !listen, keys: self.settings.keyboard && !settings.keyboard,
                                 post: canPost || self.appliedCanPost)
            if sharingChanged || self.trackingOwners { self.publishOwners() }
            self.appliedCanPost = canPost
            if self.settings.mouseRecording !== settings.mouseRecording { self.settings.mouseRecording?.finish() }
            if self.mode != .local || self.receiving != 0 || settings.recordingShortcut { settings.mouseRecording?.finish() }
            if !canPost && !self.testing { self.abandonDrain() }
            self.draining = !listen && canPost && self.needsDrain
            if self.draining { self.scheduleDrainCheck() }
            if self.settings.reverseScroll && !settings.reverseScroll { self.scroll.forgetSenders() }
            if !listen || !canPost || settings.recordingShortcut || settings.mouseRecording != nil { self.cancelCue() }
            self.settings = settings
            self.keyboard.rules = settings.rules
            self.gestures.actions = settings.gestureActions
            self.gestures.bypassFrontmost = settings.excludedFrontmostApp
            self.gestures.showOverlay = settings.showOverlay
            if !self.testing { self.flush() }
            #if KVM_TESTS
            if self.testing && self.simulatedInstall == nil { return listen && self.simulatedTapRunning }
            #else
            guard !self.testing else { return false }
            #endif
            if !listen && !self.draining {
                self.invalidateOwners()
                if !canPost { self.nextSharingInstall = 0 }
                self.returnLocal()
                self.delivered = Presses()
                self.extraDelivered.removeAll()
                #if KVM_TESTS
                if self.testing { self.simulatedTapRunning = false; return false }
                #endif
                return self.tap.setEnabled(false)
            }
            if self.isRunning {
                // A local rule may already own an output on this running tap.
                if sharingChanged && publishForSharing { self.markOwnersReady() }
                return true
            }
            guard retry, !sharing || self.installClock >= self.nextSharingInstall else { return false }
            self.invalidateOwners()
            #if KVM_TESTS
            if self.testing {
                guard let snapshot = self.simulatedInstall?() else { self.installationFailed(); return false }
                self.simulatedTapRunning = true
                self.resync(recovering: false, key: snapshot.keys.contains, button: snapshot.buttons.contains)
                return true
            }
            #endif
            guard self.tap.setEnabled(true) else { self.installationFailed(); return false }
            self.resync(recovering: false)
            return true
        }
    }

    private func discardGestureWork() {
        gestures.discardDeferred()
        gesturePulses.removeAll(keepingCapacity: true)
        gestures.cancel()
    }

    func cancelGesture(frontmostChanged: Bool = false) {
        gestures.invalidateClicks()
        if frontmostChanged { scroll.invalidateReplay() }
        onOwnerAsync {
            self.discardGestureWork()
            if frontmostChanged { self.scroll.discardDeferred() }
            if !self.testing { self.flush() }
        }
    }

    func prepare(_ lease: Lease) -> Bool {
        onOwner {
            guard self.mode == .local, !self.receiverReleasePending, self.testing || self.tap.isRunning else { return false }
            self.cancelCue()
            if !self.testing { self.flush() }
            self.settings.mouseRecording?.finish()
            self.gestures.invalidateClicks()
            self.scroll.discardDeferred()
            self.releaseMappings(mouse: true, keys: true, post: true)
            self.gestures.cancel()
            self.releaseDelivered()
            if self.trackingOwners { self.publishOwners() }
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
            self.invalidateOwners()
            self.cancelCue()
            if !self.testing { self.flush() }
            self.returnLocal()
            self.interrupt()
            self.gestures.invalidateClicks()
            self.scroll.discardDeferred()
            self.releaseMappings(mouse: true, keys: true, post: canPost || self.appliedCanPost)
            self.appliedCanPost = false
            if self.trackingOwners { self.publishOwners(clear: true) }
            self.sharingOwners = false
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
        let epoch = bufferEpoch
        if !testing && (inspecting(epoch) || settings.mouseRecording?.finished == false) && IsSecureEventInputEnabled() {
            interrupt()
        }
        // A marker can only bypass routing. It never authorizes a receiver
        // action, records a draft, or replaces the original KVM decision.
        let synthetic = SyntheticEvent.kind(event)
        if synthetic == .kvmInjected || (synthetic == .localSynthetic &&
            event.getIntegerValueField(.eventSourceUserData) == SyntheticEvent.receiverSyntheticTag) { return event }
        let sample = inspecting(epoch) ? InputSample(event, type: type, app: settings.frontmost) : nil
        decision = .pass
        defer {
            if var sample, inspecting(epoch) {
                sample.decision = decision
                inspection.append(sample)
            }
            decision = .pass
        }
        if synthetic == .localSynthetic { decision = .marked; return event }
        if let session = settings.mouseRecording, !session.finished,
           DispatchTime.now().uptimeNanoseconds >= session.deadline {
            session.finish()
        }
        lastFlags = event.flags
        let edge = physicalEdge(event, type: type)
        if mode.lease != nil && !captureAllowed.load(ordering: .acquiring) { returnLocal() }
        if let edge, edge.state != 2 { physical[edge.index] = edge.state == 1 }
        defer {
            // Higher buttons have no protocol edge but can own mapped outputs.
            let ownershipEdge = edge.map { $0.state != 2 } ?? (type == .otherMouseDown || type == .otherMouseUp)
            if ownershipEdge && trackingOwners { publishOwners() }
            if testing && receiving != 0 { flushYield() }
        }
        if receiving != 0 && mode == .local { observePhysical(event, type: type, edge: edge) }
        if let pass = reservedRoute(event, type: type, edge: edge) {
            if type == .keyDown && edge?.index == 53 { settings.mouseRecording?.finish() }
            decision = .hotkey
            if let edge, edge.state == 0 { quarantine[edge.index] = false }
            return pass ? event : nil
        }
        if let edge, edge.index == 53, type == .keyDown || type == .keyUp {
            if edge.state == 1, let session = settings.mouseRecording, !session.finished {
                cancellingEscape = true
                session.finish()
            }
            if cancellingEscape {
                if edge.state == 0 { finishEscape() }
                decision = .cancelled
                return nil
            }
        }
        if type == .otherMouseDown || type == .otherMouseUp || type == .otherMouseDragged {
            let number = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            if number >= 5 && receiving != 0 && type == .otherMouseDown && mode == .local {
                observePhysical(event, type: type, edge: Edge(index: 0, state: 1))
            }
            if mode != .local && !(2...4).contains(number) {
                if type == .otherMouseDown, (5...Int(UInt32.max)).contains(number) { swallowed.insert(number) }
                if type == .otherMouseUp { finishButton(number) }
                decision = .unsupported
                return nil
            }
        }
        if let button = draggedButton(event, type: type), quarantine[Self.mouseOffset + button] {
            decision = .isolated
            return nil
        }
        if let edge {
            if quarantine[edge.index] {
                decision = .isolated
                if edge.state == 0 {
                    quarantine[edge.index] = false
                    if edge.index >= Self.mouseOffset { finishButton(edge.index - Self.mouseOffset) }
                }
                return nil
            }
        }
        switch mode {
        case .remote(_, let lease):
            decision = .unsupported
            forward(event, type: type, edge: edge, lease: lease)
            return nil
        case .pending:
            decision = .pending
            if edge != nil || type == .flagsChanged || type == .keyDown || type == .keyUp {
                // The newly arrived key was never sent to the receiver.
                mode = .local
                decision = .pass
                revoke()
            } else {
                return nil
            }
        case .local: break
        }

        if receiving == 0 && !settings.recordingShortcut && settings.mouseRecording?.finished != false &&
            (switching.edgePeer != nil || !switching.routes.isEmpty) &&
            (type == .mouseMoved || draggedButton(event, type: type) != nil) {
            let delta = CGPoint(x: event.getDoubleValueField(.mouseEventDeltaX),
                                y: event.getDoubleValueField(.mouseEventDeltaY))
            let dragging = type == .otherMouseDragged || !extraDelivered.isEmpty || !mouseHeld.isEmpty || (0..<5).contains { physical[Self.mouseOffset + $0] }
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
            result = routeKey(event, type: type)
        case .otherMouseDown, .otherMouseUp, .otherMouseDragged:
            result = routeButton(event, type: type, button: Int(event.getIntegerValueField(.mouseEventButtonNumber)))
        case .scrollWheel where settings.reverseScroll:
            let delta = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
            result = scroll.route(event)
            if result == nil { decision = .scrollDeferred }
            else if delta != event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) { decision = .reversed }
        case .rightMouseDown, .leftMouseDown:
            if settings.gestures {
                result = gestures.route(event, type: type)
                if result == nil { decision = .tracking }
                else if type == .rightMouseDown && settings.excludedFrontmostApp { decision = .excluded }
            }
        case .rightMouseDragged, .rightMouseUp:
            if settings.gestures || gestures.intercepting {
                result = gestures.route(event, type: type)
                let completion = gestures.takeCompletion()
                if result == nil && type == .rightMouseUp {
                    if let steps = completion {
                        let directions = steps.directions
                        let action = gestures.actions[directions.map(\.rawValue).joined()]
                        let shared = action.map { stageGesture($0.target) } == false
                        if sample != nil {
                            let label = action.map { "#\($0.index + 1) \($0.name) → \($0.output ?? $0.label)" } ?? ""
                            let arrows = directions.map(\.arrow).joined()
                            decision = steps.count == 0 ? .replay : (shared ? .sharedGesture(arrows, label) : .gesture(arrows, label))
                        }
                    } else { decision = .cancelled }
                }
            }
        default: break
        }
        if type == .otherMouseDown || type == .otherMouseUp {
            let number = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            if (5...Int(UInt32.max)).contains(number) {
                if type == .otherMouseDown && result === event { extraDelivered.insert(number) }
                if type == .otherMouseUp { extraDelivered.remove(number) }
            }
        }
        if let edge, edge.state != 2, type != .keyDown && type != .keyUp {
            if edge.state == 0 { delivered[edge.index] = false }
            else if result === event {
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
            decision = result == .accepted ? .submitted : .failed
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
            let mouse = !continuous || scroll.isKnownMouse(event)
            let flip = settings.naturalScroll == true && mouse
            let y = wheel(.scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1,
                          sign: flip ? -1 : 1, remainder: &wheelY)
            if x != 0 || y != 0 { _ = enqueue(4, mouse ? 1 : 0, x, y) }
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

    private var needsDrain: Bool { cancellingEscape || !swallowed.isEmpty }

    private func finishDrainIfNeeded() {
        guard draining && !needsDrain else { return }
        draining = false
        drained?()
    }

    private func finishEscape() {
        cancellingEscape = false
        quarantine[53] = false
        finishDrainIfNeeded()
    }

    private func finishButton(_ button: Int) {
        swallowed.remove(button)
        isolatedHigh.remove(button)
        if (0...4).contains(button) { quarantine[Self.mouseOffset + button] = false }
        finishDrainIfNeeded()
    }

    private func abandonDrain() {
        for button in swallowed { finishButton(button) }
        if cancellingEscape { finishEscape() }
    }

    // While the last listener is waiting solely for releases, a missing up
    // (e.g. during tap downtime) must not keep the tap alive indefinitely.
    private func scheduleDrainCheck() {
        guard !testing, !drainCheckPending, draining else { return }
        drainCheckPending = true
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.tap.perform { [weak self] in
                guard let self else { return }
                self.drainCheckPending = false
                guard self.draining else { return }
                self.checkReleases(key: Self.keyDown, button: Self.buttonDown)
                self.scheduleDrainCheck()
            }
        }
    }

    private static func keyDown(_ number: Int) -> Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(number))
    }

    private static func buttonDown(_ number: Int) -> Bool {
        guard let code = CGMouseButton(rawValue: UInt32(number)) else { return false }
        return CGEventSource.buttonState(.hidSystemState, button: code)
    }

    private func checkReleases(key: (Int) -> Bool, button: (Int) -> Bool) {
        for number in swallowed where !button(number) { finishButton(number) }
        if cancellingEscape && !key(53) { finishEscape() }
    }

    private func restorePhysicalState(installed: Bool) {
        if installed { resync(recovering: true) }
        else { installationFailed() }
    }

    private func resync(recovering: Bool, key: (Int) -> Bool = InputRouter.keyDown,
                        button: (Int) -> Bool = InputRouter.buttonDown) {
        var held = Presses()
        for index in 0..<256 { held[index] = key(index) }
        for index in 0..<5 { held[Self.mouseOffset + index] = button(index) }
        let beforeLoss = physical
        physical = held
        checkReleases(key: key, button: button)
        if recovering {
            // Only pre-loss presses were intercepted or balanced by recover().
            // Anything newly held went to macOS while the tap was unavailable.
            for index in 0..<(Self.mouseOffset + 5) {
                quarantine[index] = held[index] && beforeLoss[index]
                delivered[index] = held[index] && !beforeLoss[index]
            }
            isolatedHigh = swallowed.filter { $0 >= 5 }
        } else {
            // Before first install the OS already owns these physical keys.
            delivered = held
            quarantine = Presses()
        }
        // A release may have become pending during recovery. Keep its snapshot
        // live until the host retires this listener, just as on initial install.
        sharingOwners = sharingOwners || receiverReleasePending
        if trackingOwners { publishOwners() }
        nextSharingInstall = 0
        if sharingOwners { markOwnersReady() }
    }

    #if KVM_TESTS
    var testScroll: MouseScrollReverser { precondition(testing); return scroll }
    var testGestures: MouseGestureController { precondition(testing); return gestures }
    var simulateAsyncOwner = false
    var simulatedTapRunning = false
    var simulatedStall = false
    var simulatedTime: UInt64?
    var simulatedInstall: (() -> (keys: Set<Int>, buttons: Set<Int>)?)?
    var simulatedSender: UInt64?
    func simulateOwnerWork(_ work: @escaping () -> Void) { tap.perform(work) }

    func simulateGestureFlush() {
        precondition(testing)
        flushGesturePulses()
    }

    func simulateInstall(keys: Set<Int>, buttons: Set<Int> = []) {
        precondition(testing)
        simulatedTapRunning = true
        resync(recovering: false, key: keys.contains, button: buttons.contains)
    }

    func simulateLoss(keys: Set<Int> = [], buttons: Set<Int>, restored: Bool = true) {
        precondition(testing)
        simulatedTapRunning = false
        recover()
        simulatedTapRunning = restored
        if restored { resync(recovering: true, key: keys.contains, button: buttons.contains) }
        else { restorePhysicalState(installed: false) }
    }
    #endif

    private func recover() {
        invalidateOwners()
        // Drop unposted effects from the invalid tap generation. The mapped
        // keys already delivered are balanced by the following release.
        // Pending ups may balance downs posted in an earlier flush.
        for (code, down, flags) in media where !down && !testing {
            MediaKey.post(code: code, isDown: false, flags: flags)
        }
        media.removeAll(keepingCapacity: true)
        scroll.discardDeferred()
        gestures.discardDeferred()
        gesturePulses.removeAll()
        returnLocal()
        interrupt()
        releaseMappings(mouse: true, keys: true, post: true)
        gestures.cancel()
        releaseDelivered()
        if trackingOwners { publishOwners() }
        revoke()
    }

    private func releaseDelivered() {
        for number in extraDelivered {
            swallowed.insert(number)
            if testing { testRelease?(Self.mouseOffset + number); continue }
            guard let point = CGEvent(source: nil)?.location,
                  let up = CGEvent(mouseEventSource: nil, mouseType: .otherMouseUp,
                                   mouseCursorPosition: point, mouseButton: .center) else { continue }
            up.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
            SyntheticEvent.mark(up)
            up.post(tap: .cgSessionEventTap)
        }
        extraDelivered.removeAll()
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
        flushGesturePulses()
        flushMedia()
        scroll.flush { [weak self] work in self?.onOwnerAsync(work) }
        gestures.flush()
    }
}

// A recording object is never reused, including after a WebView reload where
// the document's session counter may start at one again.
final class MouseRecording {
    let id: Int
    let deadline: UInt64
    private let ended = Atomic(false)
    var finished: Bool { ended.load(ordering: .acquiring) }

    // Main can cancel a queued installation without waiting for the tap.
    func invalidate() { ended.store(true, ordering: .releasing) }
    var completion: ((Int?, [String]) -> Void)?

    init(id: Int, now: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        self.id = id
        deadline = now + 30_000_000_000
    }

    func finish(_ button: Int? = nil, flags: CGEventFlags = []) {
        guard !ended.exchange(true, ordering: .acquiringAndReleasing) else { return }
        completion?(button, button == nil ? [] : Modifiers.held(in: flags).sorted())
    }
}

private extension InputRouter {
    enum Destination: Hashable {
        case key(Int), media(Int)
    }

    struct Hold {
        let destination: Destination
        let flags: CGEventFlags
        let trace: RuleTrace?
    }

    func stageGesture(_ target: KeyRule.Target) -> Bool {
        let hold: Hold
        switch target {
        case .key(let shortcut):
            hold = Hold(destination: .key(Int(shortcut.key)), flags: Modifiers.replacing([], with: shortcut.modifiers), trace: nil)
        case .media(let code):
            hold = Hold(destination: .media(code), flags: [], trace: nil)
        }
        guard owners[hold.destination] == nil, !physicallyDelivered(hold.destination), gesturePulses.count < 64 else {
            return false
        }
        gesturePulses.append(hold)
        return true
    }

    // Pulse both edges together on the owner. Recheck ownership in case a
    // physical or remapped down arrived between recognition and flush.
    func flushGesturePulses() {
        for hold in gesturePulses {
            let down = change(hold, down: true)
            let up = change(hold, down: false)
            guard down && up else { continue }
            if testing {
                if case .key(let code) = hold.destination { testRelease?(code) }
                continue
            }
            switch hold.destination {
            case .key:
                guard let press = emit(hold, down: true), let release = emit(hold, down: false) else { continue }
                press.post(tap: .cgSessionEventTap)
                release.post(tap: .cgSessionEventTap)
            case .media:
                _ = emit(hold, down: true)
                _ = emit(hold, down: false)
            }
        }
        gesturePulses.removeAll(keepingCapacity: true)
    }

    func physicallyDelivered(_ destination: Destination) -> Bool {
        if case .key(let code) = destination, (0..<256).contains(code) { return delivered[code] }
        return false
    }

    // Mapped sources share ownership with any unmodified key delivered to
    // macOS. A physical key arriving second becomes the final owner too.
    func change(_ hold: Hold, down: Bool) -> Bool {
        let target = hold.destination
        let count = owners[target] ?? 0
        if down { owners[target] = count + 1 }
        else if count > 1 { owners[target] = count - 1 }
        else { owners.removeValue(forKey: target) }
        return (down ? count == 0 : count == 1) && !physicallyDelivered(target)
    }

    func emit(_ hold: Hold, down: Bool) -> CGEvent? {
        switch hold.destination {
        case .key(let code):
            let key = CGKeyCode(code)
            let event = CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
            event?.flags = Modifiers.outputFlags(hold.flags, for: key)
            if let event { SyntheticEvent.mark(event) }
            return event
        case .media(let code):
            if media.count >= 256 && !testing { flushMedia() }
            if media.count < 256 { media.append((code, down, hold.flags)) }
            return nil
        }
    }

    func flushMedia() {
        if !testing {
            for (code, down, flags) in media {
                MediaKey.post(code: code, isDown: down, flags: flags)
            }
        }
        media.removeAll(keepingCapacity: true)
    }

    func releaseMappings(mouse: Bool, keys: Bool, post: Bool) {
        func release(_ hold: Hold) {
            guard change(hold, down: false), post else { return }
            if testing {
                if case .key(let code) = hold.destination { testRelease?(code) }
            } else {
                emit(hold, down: false)?.post(tap: .cgSessionEventTap)
            }
        }
        if mouse {
            for (button, hold) in mouseHeld {
                swallowed.insert(button)
                release(hold)
            }
            mouseHeld.removeAll()
        }
        if keys {
            for (code, hold) in keyHeld {
                if (0..<256).contains(code) { quarantine[code] = true }
                release(hold)
            }
            keyHeld.removeAll()
            keyboard.reset()
        }
    }

    func routeKey(_ event: CGEvent, type: CGEventType) -> CGEvent? {
        let code = keycode(event)
        let down = type == .keyDown
        let repeating = down && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let recording = settings.recordingShortcut || settings.mouseRecording?.finished == false
        if recording { decision = .recording }
        if settings.keyboard {
            if down && !repeating && keyHeld[code] != nil { decision = .shared; return nil }
            var matched: KeyRule?
            let routed = keyboard.route(event, type: type, recording: recording) { matched = $0 }
            if let rule = matched {
                let hold: Hold
                switch routed {
                case .keyboard(let output):
                    hold = Hold(destination: .key(keycode(output)), flags: output.flags, trace: rule.trace)
                case .media(let code, _, let flags):
                    hold = Hold(destination: .media(code), flags: flags, trace: rule.trace)
                }
                let deliver: Bool
                if down && keyHeld[code] != nil {
                    deliver = repeating
                } else if down {
                    keyHeld[code] = hold
                    deliver = change(hold, down: true)
                } else {
                    guard let previous = keyHeld.removeValue(forKey: code) else { return nil }
                    deliver = change(previous, down: false)
                }
                if let trace = rule.trace { decision = .rule(trace, shared: !deliver) }
                guard deliver else { return nil }
                if case .keyboard(let output) = routed { return output }
                return emit(hold, down: down)
            }
        }
        guard (0..<256).contains(code) else { return event }
        if !repeating { delivered[code] = down }
        if owners[.key(code)] != nil && !repeating {
            decision = .shared
            return nil
        }
        return event
    }

    func trustedButton(_ event: CGEvent) -> Bool {
        if event.getIntegerValueField(.eventSourceUnixProcessID) == 0 { return true }
        #if KVM_TESTS
        if testing, let simulatedSender { return simulatedSender != 0 }
        #endif
        return MouseScrollReverser.senderID(event) != 0
    }

    func routeButton(_ event: CGEvent, type: CGEventType, button: Int) -> CGEvent? {
        guard (2...Int(UInt32.max)).contains(button) else { return event }
        if type == .otherMouseDragged {
            if isolatedHigh.contains(button) { decision = .isolated; return nil }
            // Preserve cursor deltas without exposing a drag whose down was consumed.
            if mouseHeld[button] != nil || swallowed.contains(button) { event.type = .mouseMoved }
            return event
        }
        if swallowed.contains(button) {
            if type == .otherMouseUp { finishButton(button) }
            decision = .isolated
            return nil
        }
        if let hold = mouseHeld[button] {
            let deliver = type == .otherMouseUp && change(hold, down: false)
            if type == .otherMouseUp { mouseHeld.removeValue(forKey: button) }
            if let trace = hold.trace { decision = .rule(trace, shared: !deliver) }
            return deliver ? emit(hold, down: false) : nil
        }
        guard type == .otherMouseDown else { return event }
        if let recording = settings.mouseRecording, !recording.finished {
            swallowed.insert(button)
            guard trustedButton(event) else {
                decision = .isolated
                return nil
            }
            recording.finish(button, flags: event.flags)
            decision = .recording
            return nil
        }
        guard receiving == 0, let document = settings.mouseRules, !settings.recordingShortcut else { return event }
        if settings.mouseExcluded {
            decision = .excluded
            return event
        }
        let held = Modifiers.held(in: event.flags)
        guard let rule = document.match(buttonNumber: button, held: held) else { return event }
        let extra = rule.extraModifiers(in: held)
        let hold: Hold
        switch rule.target {
        case .key(let key):
            hold = Hold(destination: .key(Int(key.key)), flags: Modifiers.replacing([], with: extra.union(key.modifiers)),
                        trace: rule.trace)
        case .media(let code):
            hold = Hold(destination: .media(code), flags: Modifiers.replacing([], with: extra), trace: rule.trace)
        }
        mouseHeld[button] = hold
        let deliver = change(hold, down: true)
        decision = .rule(rule.trace, shared: !deliver)
        return deliver ? emit(hold, down: true) : nil
    }
}
