import CoreGraphics
import Darwin
import Foundation

enum GestureDirection: String, CaseIterable, Codable {
    case up = "U", down = "D", left = "L", right = "R"

    var arrow: String {
        switch self {
        case .up: return "↑"
        case .down: return "↓"
        case .left: return "←"
        case .right: return "→"
        }
    }
}

struct GestureSteps {
    private var packed: UInt8 = 0
    private(set) var count = 0

    var last: GestureDirection? { count == 0 ? nil : direction(at: count - 1) }
    var directions: [GestureDirection] { (0..<count).map(direction(at:)) }

    mutating func append(_ direction: GestureDirection) {
        let value: UInt8
        switch direction {
        case .up: value = 0
        case .down: value = 1
        case .left: value = 2
        case .right: value = 3
        }
        packed |= value << (2 * count)
        count += 1
    }

    private func direction(at index: Int) -> GestureDirection {
        switch (packed >> (2 * index)) & 3 {
        case 0: return .up
        case 1: return .down
        case 2: return .left
        default: return .right
        }
    }
}

struct MouseGestureRecognizer {
    static let startThreshold: CGFloat = 18
    static let turnThreshold: CGFloat = 28
    static let maxSteps = 4

    enum Outcome: Equatable {
        case passthroughClick
        case completed([GestureDirection])
    }

    private var anchor: CGPoint?
    private(set) var steps = GestureSteps()
    var sequence: [GestureDirection] { steps.directions }

    mutating func begin(at point: CGPoint) {
        cancel()
        anchor = point
    }

    mutating func move(to point: CGPoint) {
        guard let anchor, steps.count < Self.maxSteps else { return }
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        guard dx != 0 || dy != 0 else { return }
        // Quartz screen coordinates grow downward.
        let direction: GestureDirection = abs(dx) >= abs(dy)
            ? (dx < 0 ? .left : .right)
            : (dy < 0 ? .up : .down)
        if direction == steps.last {
            self.anchor = point
            return
        }
        let threshold = steps.count == 0 ? Self.startThreshold : Self.turnThreshold
        guard dx * dx + dy * dy >= threshold * threshold else { return }
        steps.append(direction)
        self.anchor = point
    }

    mutating func end(at point: CGPoint) -> Outcome? {
        guard let result = finish(at: point) else { return nil }
        return result.count == 0 ? .passthroughClick : .completed(result.directions)
    }

    mutating func finish(at point: CGPoint) -> GestureSteps? {
        guard anchor != nil else { return nil }
        move(to: point)
        defer { cancel() }
        return steps
    }

    mutating func cancel() {
        anchor = nil
        steps = GestureSteps()
    }

    static func replayClick(
        down: CGEvent,
        up: CGEvent,
        executablePath: (pid_t) -> String? = processExecutablePath,
        mark: (CGEvent) -> Void = SyntheticEvent.mark,
        post: (CGEvent) -> Void
    ) {
        func postIfMarked(_ down: CGEvent, _ up: CGEvent) -> Bool {
            mark(down)
            mark(up)
            let downTag = down.getIntegerValueField(.eventSourceUserData)
            let upTag = up.getIntegerValueField(.eventSourceUserData)
            guard downTag == SyntheticEvent.tag, upTag == SyntheticEvent.tag else { return false }
            post(down)
            post(up)
            return true
        }

        func rebuild(_ original: CGEvent, as type: CGEventType) -> CGEvent? {
            guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                      mouseCursorPosition: original.location, mouseButton: .right) else { return nil }
            event.flags = original.flags
            event.setIntegerValueField(.mouseEventClickState,
                                       value: original.getIntegerValueField(.mouseEventClickState))
            return event
        }

        let downPID = down.getIntegerValueField(.eventSourceUnixProcessID)
        let upPID = up.getIntegerValueField(.eventSourceUnixProcessID)
        let isScreenSharing = isScreenSharingSource(downPID, executablePath: executablePath)
            || (upPID != downPID && isScreenSharingSource(upPID, executablePath: executablePath))
        if !isScreenSharing, postIfMarked(down, up) { return }

        // Screen Sharing events can reject the tag. Rebuild both halves with a fresh source.
        guard let newDown = rebuild(down, as: .rightMouseDown),
              let newUp = rebuild(up, as: .rightMouseUp) else { return }
        _ = postIfMarked(newDown, newUp)
    }

    static func isScreenSharingSource(_ sourcePID: Int64, executablePath: (pid_t) -> String? = processExecutablePath) -> Bool {
        guard sourcePID > 0, let pid = pid_t(exactly: sourcePID) else { return false }
        return executablePath(pid) == "/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
    }

    private static func processExecutablePath(_ pid: pid_t) -> String? {
        // The SDK defines PROC_PIDPATHINFO_MAXSIZE as 4 * MAXPATHLEN, but Swift cannot import it.
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        return buffer.withUnsafeMutableBufferPointer { path in
            guard let baseAddress = path.baseAddress,
                  Darwin.proc_pidpath(pid, baseAddress, UInt32(path.count)) > 0 else { return nil }
            return String(validatingCString: baseAddress)
        }
    }

    static func shouldBypass(flags: CGEventFlags, frontmostBundleID: String?, excludedBundleIDs: Set<String>) -> Bool {
        let escapeModifiers: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
        if !flags.intersection(escapeModifiers).isEmpty { return true }
        if let bundleID = frontmostBundleID?.lowercased(), !bundleID.isEmpty, excludedBundleIDs.contains(bundleID) {
            return true
        }
        return false
    }
}
