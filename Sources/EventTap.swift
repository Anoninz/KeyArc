import CoreGraphics
import Foundation

// Event taps and their handlers are used from the main run loop.
final class EventTap {
    typealias Handler = (CGEventTapProxy, CGEventType, CGEvent) -> CGEvent?

    private let mask: CGEventMask
    private let handle: Handler
    private let recover: (() -> Void)?
    private var port: CFMachPort?
    private var source: CFRunLoopSource?

    init(events: [CGEventType], recover: (() -> Void)? = nil, handle: @escaping Handler) {
        mask = events.reduce(0) { $0 | (1 << $1.rawValue) }
        self.handle = handle
        self.recover = recover
    }

    deinit { stop() }

    var isRunning: Bool {
        guard let port, CFMachPortIsValid(port) else { return false }
        return CGEvent.tapIsEnabled(tap: port)
    }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        stop()
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: Self.callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        self.port = port
        guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0) else {
            stop()
            return false
        }
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        if isRunning { return true }
        stop()
        return false
    }

    func stop() {
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        if let port {
            if CFMachPortIsValid(port) { CGEvent.tapEnable(tap: port, enable: false) }
            CFMachPortInvalidate(port)
        }
        source = nil
        port = nil
    }

    private static let callback: CGEventTapCallBack = { proxy, type, event, context in
        guard let context else { return Unmanaged.passUnretained(event) }
        let tap = Unmanaged<EventTap>.fromOpaque(context).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            tap.recover?()
            if let port = tap.port, CFMachPortIsValid(port) { CGEvent.tapEnable(tap: port, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        guard let output = tap.handle(proxy, type, event) else { return nil }
        return output === event ? Unmanaged.passUnretained(event) : Unmanaged.passRetained(output)
    }
}

enum SyntheticEvent {
    static let tag: Int64 = 0x4B52_4D47

    static func mark(_ event: CGEvent) {
        event.setIntegerValueField(.eventSourceUserData, value: tag)
    }

    static func contains(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == tag
    }
}
