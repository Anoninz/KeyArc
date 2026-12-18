import CoreFoundation
import CoreGraphics
import Foundation
import Synchronization

// One thread owns the Mach port, its sources, and all mutable routing state.
final class EventTap {
    typealias Handler = (CGEventType, CGEvent) -> CGEvent?

    private final class LoopState {
        let ready = DispatchSemaphore(value: 0)
        let exited = DispatchSemaphore(value: 0)
        var loop: CFRunLoop!
        let pulse = Atomic<UInt64>(0)
    }

    private let state = LoopState()
    private let mask: CGEventMask
    private let handle: Handler
    private let recover: () -> Void
    private let restored: (Bool) -> Void
    private let pendingWork: () -> Void
    private let running = Atomic(false)
    private var port: CFMachPort?
    private var eventSource: CFRunLoopSource?
    private var workSource: CFRunLoopSource!
    private var wanted = false
    private var lost = false

    init(events: [CGEventType], recover: @escaping () -> Void, restored: @escaping (Bool) -> Void = { _ in },
         work: @escaping () -> Void,
         handle: @escaping Handler) {
        mask = events.reduce(0) { $0 | (1 << $1.rawValue) }
        self.handle = handle
        self.recover = recover
        self.restored = restored
        pendingWork = work
        var context = CFRunLoopSourceContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        context.perform = { info in
            guard let info else { return }
            Unmanaged<EventTap>.fromOpaque(info).takeUnretainedValue().drainWork()
        }
        workSource = CFRunLoopSourceCreate(nil, 0, &context)
        let source = workSource!
        let thread = Thread { [state] in
            state.loop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(state.loop, source, .defaultMode)
            let watchdog = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent(), 0.025, 0, 0) { [state] _ in
                state.pulse.store(DispatchTime.now().uptimeNanoseconds, ordering: .releasing)
            }
            CFRunLoopAddTimer(state.loop, watchdog, .defaultMode)
            state.ready.signal()
            CFRunLoopRun()
            CFRunLoopRemoveTimer(state.loop, watchdog, .defaultMode)
            CFRunLoopRemoveSource(state.loop, source, .defaultMode)
            state.exited.signal()
        }
        thread.name = "KeyArc Input"
        thread.qualityOfService = .userInteractive
        thread.start()
        state.ready.wait()
    }

    deinit {
        let onOwner = CFRunLoopGetCurrent() === state.loop
        sync {
            self.uninstall()
            CFRunLoopStop(self.state.loop)
        }
        if !onOwner { state.exited.wait() }
    }

    var isRunning: Bool { running.load(ordering: .acquiring) }

    var healthy: Bool { isRunning && !stalled }

    var stalled: Bool {
        // Sample the pulse first so a concurrent tick cannot look like unsigned underflow.
        let pulse = state.pulse.load(ordering: .acquiring)
        return pulse != 0 && DispatchTime.now().uptimeNanoseconds &- pulse >= 120_000_000
    }

    func perform(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(state.loop, CFRunLoopMode.defaultMode.rawValue, work)
        CFRunLoopWakeUp(state.loop)
    }

    // UI refreshes can race a stalled callback even immediately after a healthy
    // pulse. Bound the wait and skip work which hasn't started by the deadline.
    func syncIfReady<T>(_ work: @escaping () -> T) -> T? {
        if CFRunLoopGetCurrent() === state.loop { return work() }
        guard !stalled else { return nil }
        let deadline = DispatchTime.now() + .milliseconds(16)
        let finished = DispatchSemaphore(value: 0)
        var result: T?
        perform {
            defer { finished.signal() }
            guard DispatchTime.now() < deadline else { return }
            result = work()
        }
        guard finished.wait(timeout: deadline) == .success else { return nil }
        return result
    }

    // Only for non-UI control paths, teardown or work already on the owner.
    func sync<T>(_ work: @escaping () -> T) -> T {
        if CFRunLoopGetCurrent() === state.loop { return work() }
        let finished = DispatchSemaphore(value: 0)
        var result: T!
        CFRunLoopPerformBlock(state.loop, CFRunLoopMode.defaultMode.rawValue) {
            result = work()
            finished.signal()
        }
        CFRunLoopWakeUp(state.loop)
        finished.wait()
        return result
    }

    func signalWork() {
        CFRunLoopSourceSignal(workSource)
        CFRunLoopWakeUp(state.loop)
    }

    func setEnabled(_ enabled: Bool) -> Bool {
        sync {
            self.wanted = enabled
            if !enabled { self.uninstall(); return false }
            if self.isRunning { return true }
            // A queued loss owns the next recovery and installation.
            guard !self.lost else { return false }
            return self.install()
        }
    }

    private func install() -> Bool {
        uninstall()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.port = port
        guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            uninstall()
            return false
        }
        eventSource = source
        CFRunLoopAddSource(state.loop, source, .defaultMode)
        CGEvent.tapEnable(tap: port, enable: true)
        let enabled = CGEvent.tapIsEnabled(tap: port)
        running.store(enabled, ordering: .releasing)
        if !enabled { uninstall() }
        return enabled
    }

    private func uninstall() {
        running.store(false, ordering: .releasing)
        if let eventSource { CFRunLoopRemoveSource(state.loop, eventSource, .defaultMode) }
        if let port { CFMachPortInvalidate(port) }
        eventSource = nil
        port = nil
    }

    private func drainWork() {
        if lost {
            lost = false
            uninstall()
            recover()
            restored(wanted && install())
        }
        pendingWork()
    }

    private static let callback: CGEventTapCallBack = { _, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tap.running.store(false, ordering: .releasing)
            tap.lost = true
            tap.signalWork()
            return Unmanaged.passUnretained(event)
        }
        guard tap.isRunning else { return Unmanaged.passUnretained(event) }
        guard let output = tap.handle(type, event) else { return nil }
        return output === event ? Unmanaged.passUnretained(event) : Unmanaged.passRetained(output)
    }
}

enum SyntheticEvent {
    static let tag: Int64 = 0x4B52_4D47
    static let kvmTag: Int64 = 0x4B41_4B56
    // Local rule output whose original KVM decision is already in the HUD.
    static let receiverSyntheticTag: Int64 = 0x4B41_5253

    static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: tag)
    }

    enum Kind { case localSynthetic, kvmInjected }

    static func kind(_ event: CGEvent) -> Kind? {
        switch event.getIntegerValueField(.eventSourceUserData) {
        case tag, receiverSyntheticTag: return .localSynthetic
        case kvmTag: return .kvmInjected
        default: return nil
        }
    }

    static func contains(_ event: CGEvent) -> Bool { kind(event) != nil }
}
