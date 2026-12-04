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
    private lazy var tap = EventTap(events: [.scrollWheel]) { [weak self] _, _, event in
        self?.reverseMouseScroll(event)
        return event
    }

    var isRunning: Bool { tap.isRunning }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        stop()
        return Self.hid != nil && tap.start()
    }

    func stop() {
        tap.stop()
        mouseSenders.removeAll()
    }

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

    private func reverseMouseScroll(_ event: CGEvent) {
        guard let hid = Self.hid, let scroll = hid.copyEvent(event)?.takeRetainedValue(),
              isMouse(sender: hid.senderID(scroll)) else { return }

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
