import CoreGraphics
import Foundation
import IOKit
import IOKit.hid
import Synchronization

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

    #if KVM_TESTS
    // Simulate just the deferred path without creating a HID device or posting events.
    var lookupForTest: ((UInt64) -> Bool?)?
    var replayForTest: ((CGEvent, Bool) -> Void)?
    func enqueueForTest(_ event: CGEvent, sender: UInt64) {
        precondition(lookupForTest != nil && replayForTest != nil)
        deferred.append((event, event, sender))
    }
    #endif

    private var resolving = false
    private let epoch = Atomic<UInt64>(0)
    private let posting = Atomic<Int>(0)
    private var generation: UInt64 = 0

    // May run on main before the owner can apply a pending configuration.
    func invalidateReplay() { _ = epoch.wrappingAdd(1, ordering: .acquiringAndReleasing) }
    private var mouseSenders: [UInt64: Bool] = [:]
    private var deferred: [(CGEvent, CFTypeRef, UInt64)] = []

    init() {
        deferred.reserveCapacity(64)
        _ = Self.hid
    }

    var available: Bool { Self.hid != nil }
    var hasDeferred: Bool { !deferred.isEmpty }

    static func senderID(_ event: CGEvent) -> UInt64 {
        guard let hid, let value = hid.copyEvent(event)?.takeRetainedValue() else { return 0 }
        return hid.senderID(value)
    }

    func isKnownMouse(_ event: CGEvent) -> Bool {
        guard let hid = Self.hid, let scroll = hid.copyEvent(event)?.takeRetainedValue() else { return false }
        return mouseSenders[hid.senderID(scroll)] == true
    }

    func route(_ event: CGEvent) -> CGEvent? {
        guard let hid = Self.hid, let scroll = hid.copyEvent(event)?.takeRetainedValue() else { return event }
        let sender = hid.senderID(scroll)
        if deferred.isEmpty, posting.load(ordering: .acquiring) == 0, let mouse = mouseSenders[sender] {
            if mouse { reverse(event, scroll: scroll, hid: hid) }
            return event
        }
        guard deferred.count + posting.load(ordering: .acquiring) < 64 else { return event }
        // Registry calls run after the tap callback. Retain the original event
        // so an unknown mouse's first scroll is still reversed.
        deferred.append((event, scroll, sender))
        return nil
    }

    // Only IDs go to the worker. Keep the pending FIFO on the owner so a
    // known sender cannot overtake the first event of a new sender.
    func flush(schedule: @escaping (@escaping () -> Void) -> Void) {
        guard !resolving, let hid = Self.hid, generation == epoch.load(ordering: .acquiring) else { return }
        let token = generation
        while let (event, scroll, sender) = deferred.first, let mouse = mouseSenders[sender] {
            deferred.removeFirst()
            #if KVM_TESTS
            if mouse && replayForTest == nil { reverse(event, scroll: scroll, hid: hid) }
            #else
            if mouse { reverse(event, scroll: scroll, hid: hid) }
            #endif
            SyntheticEvent.mark(event)
            // Keep subsequent wheels queued until this commit. Main serializes
            // the final validity check and post with foreground/toggle changes.
            _ = posting.wrappingAdd(1, ordering: .acquiringAndReleasing)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                defer { _ = self.posting.wrappingSubtract(1, ordering: .acquiringAndReleasing) }
                guard self.epoch.load(ordering: .acquiring) == token else { return }
                #if KVM_TESTS
                if let replay = self.replayForTest { replay(event, mouse); return }
                #endif
                event.post(tap: .cgSessionEventTap)
            }
        }
        guard !deferred.isEmpty else { return }
        let missing = Set(deferred.map { $0.2 }).filter { mouseSenders[$0] == nil }
        resolving = true
        #if KVM_TESTS
        let lookup = lookupForTest ?? Self.isMouse(sender:)
        #else
        let lookup = Self.isMouse(sender:)
        #endif
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let results = missing.map { ($0, lookup($0)) }
            schedule { [weak self] in
                guard let self, self.generation == token, self.epoch.load(ordering: .acquiring) == token else { return }
                self.resolving = false
                for (sender, mouse) in results { self.mouseSenders[sender] = mouse ?? false }
                self.flush(schedule: schedule)
                // A transient registry miss only affects the queued batch.
                for (sender, mouse) in results where mouse == nil { self.mouseSenders.removeValue(forKey: sender) }
            }
        }
    }

    func discardDeferred() {
        generation = epoch.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        resolving = false
        deferred.removeAll(keepingCapacity: true)
    }

    func forgetSenders() { mouseSenders.removeAll(keepingCapacity: true) }

    func reconcileReplay() {
        if generation != epoch.load(ordering: .acquiring) { discardDeferred() }
    }

    private static func isMouse(sender: UInt64) -> Bool? {
        guard sender != 0, let matching = IORegistryEntryIDMatching(sender) else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        let acceleration = IORegistryEntryCreateCFProperty(
            service, kIOHIDScrollAccelerationTypeKey as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String
        // A device being reported as a pointer is not sufficient: trackpads can do that too.
        return acceleration == kIOHIDMouseScrollAccelerationKey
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
