import CoreGraphics
import Foundation
import IOKit
import IOKit.hid

final class MouseScrollReverser {
    private typealias CopyEvent = @convention(c) (CGEvent) -> Unmanaged<CFTypeRef>?
    private typealias SenderID = @convention(c) (CFTypeRef) -> UInt64
    private typealias GetFloat = @convention(c) (CFTypeRef, UInt32) -> Double
    private typealias SetFloat = @convention(c) (CFTypeRef, UInt32, Double) -> Void

    private static let hid: (copyEvent: CopyEvent, senderID: SenderID, getFloat: GetFloat, setFloat: SetFloat)? = {
        guard let process = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(process) }
        guard let copy = dlsym(process, "CGEventCopyIOHIDEvent"),
              let sender = dlsym(process, "IOHIDEventGetSenderID"),
              let get = dlsym(process, "IOHIDEventGetFloatValue"),
              let set = dlsym(process, "IOHIDEventSetFloatValue") else { return nil }
        return (unsafeBitCast(copy, to: CopyEvent.self), unsafeBitCast(sender, to: SenderID.self),
                unsafeBitCast(get, to: GetFloat.self), unsafeBitCast(set, to: SetFloat.self))
    }()
    // IOHID scroll event type (6), vertical field (1).
    private static let hidVerticalField: UInt32 = (6 << 16) | 1

    private var mouseSenders: [UInt64: Bool] = [:]
    private var deferred: [(CGEvent, CFTypeRef, UInt64)] = []

    init() {
        deferred.reserveCapacity(64)
        _ = Self.hid
    }

    var available: Bool { Self.hid != nil }
    var hasDeferred: Bool { !deferred.isEmpty }

    func isKnownMouse(_ event: CGEvent) -> Bool {
        guard let hid = Self.hid, let scroll = hid.copyEvent(event)?.takeRetainedValue() else { return false }
        return mouseSenders[hid.senderID(scroll)] == true
    }

    func route(_ event: CGEvent) -> CGEvent? {
        guard let hid = Self.hid, let scroll = hid.copyEvent(event)?.takeRetainedValue() else { return event }
        let sender = hid.senderID(scroll)
        if deferred.isEmpty, let mouse = mouseSenders[sender] {
            if mouse { reverse(event, scroll: scroll, hid: hid) }
            return event
        }
        guard deferred.count < 64 else { return event }
        // Registry calls run after the tap callback. Retain the original event
        // so an unknown mouse's first scroll is still reversed.
        deferred.append((event, scroll, sender))
        return nil
    }

    func flush() {
        guard let hid = Self.hid else { return }
        for (event, scroll, sender) in deferred {
            if isMouse(sender: sender) { reverse(event, scroll: scroll, hid: hid) }
            SyntheticEvent.mark(event)
            event.post(tap: .cgSessionEventTap)
        }
        deferred.removeAll(keepingCapacity: true)
    }

    func discardDeferred() { deferred.removeAll(keepingCapacity: true) }

    func forgetSenders() { mouseSenders.removeAll(keepingCapacity: true) }

    private func isMouse(sender: UInt64) -> Bool {
        if let cached = mouseSenders[sender] { return cached }
        guard sender != 0, let matching = IORegistryEntryIDMatching(sender) else { return false }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }

        let acceleration = IORegistryEntryCreateCFProperty(
            service, kIOHIDScrollAccelerationTypeKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String
        // A device being reported as a pointer is not sufficient: trackpads can do that too.
        let mouse = acceleration == kIOHIDMouseScrollAccelerationKey
        mouseSenders[sender] = mouse
        return mouse
    }

    private func reverse(_ event: CGEvent, scroll: CFTypeRef,
                         hid: (copyEvent: CopyEvent, senderID: SenderID, getFloat: GetFloat, setFloat: SetFloat)) {
        let line = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
        let points = event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1)
        let fixed = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
        let vertical = hid.getFloat(scroll, Self.hidVerticalField)
        guard line != 0 || points != 0 || fixed != 0 || vertical != 0 else { return }

        // Setting the line delta also changes the other Quartz deltas; write it first.
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: -line)
        event.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: -fixed)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: -points)
        hid.setFloat(scroll, Self.hidVerticalField, -vertical)
    }
}
