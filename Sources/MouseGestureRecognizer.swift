import CoreGraphics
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

struct MouseGestureRecognizer {
    static let startThreshold: CGFloat = 18
    static let turnThreshold: CGFloat = 28
    static let maxSteps = 4

    enum Outcome: Equatable {
        case passthroughClick
        case completed([GestureDirection])
    }

    private var anchor: CGPoint?
    private(set) var sequence: [GestureDirection] = []

    mutating func begin(at point: CGPoint) {
        cancel()
        anchor = point
    }

    mutating func move(to point: CGPoint) {
        guard let anchor, sequence.count < Self.maxSteps else { return }
        let dx = point.x - anchor.x
        let dy = point.y - anchor.y
        guard dx != 0 || dy != 0 else { return }
        // Quartz screen coordinates grow downward.
        let direction: GestureDirection = abs(dx) >= abs(dy)
            ? (dx < 0 ? .left : .right)
            : (dy < 0 ? .up : .down)
        if direction == sequence.last {
            self.anchor = point
            return
        }
        let threshold = sequence.isEmpty ? Self.startThreshold : Self.turnThreshold
        guard dx * dx + dy * dy >= threshold * threshold else { return }
        sequence.append(direction)
        self.anchor = point
    }

    mutating func end(at point: CGPoint) -> Outcome? {
        guard anchor != nil else { return nil }
        move(to: point)
        defer { cancel() }
        return sequence.isEmpty ? .passthroughClick : .completed(sequence)
    }

    mutating func cancel() {
        anchor = nil
        sequence.removeAll()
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
