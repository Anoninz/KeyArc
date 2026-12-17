import AppKit
import CoreGraphics
import Synchronization

// State and effect staging live on the tap thread. Only deferred effects
// touch AppKit or post new events.
final class MouseGestureController {
    private enum Interaction {
        case idle
        case tracking(CGEvent)
        case cancelled
    }

    private enum Effect {
        case begin(CGPoint)
        case move(CGPoint, GestureSteps)
        case hide(Bool)
        case click(CGEvent, CGEvent, UInt64)
    }

    private var completed: GestureSteps?
    func takeCompletion() -> GestureSteps? {
        defer { completed = nil }
        return completed
    }
    var actions: [String: GestureAction] = [:]
    var bypassFrontmost = false
    var showOverlay = true {
        didSet {
            guard oldValue != showOverlay else { return }
            if showOverlay, case .tracking(let down) = interaction { stage(.begin(down.location)) }
            else { stage(.hide(false)) }
        }
    }

    private let overlay = MouseGestureOverlay()
    private var recognizer = MouseGestureRecognizer()
    private var interaction: Interaction = .idle
    private var effects: [Effect] = []
    private let clicks = DispatchQueue(label: "KeyArc.RightClick", qos: .userInteractive)
    private let capacity = DispatchSemaphore(value: 64)
    private let clickEpoch = Atomic<UInt64>(0)
    private var downEpoch: UInt64 = 0
    #if KVM_TESTS
    var resolveClickForTest: ((CGEvent, CGEvent) -> [CGEvent])?
    var postClickForTest: ((CGEvent) -> Void)?
    func afterClicksForTest(_ done: @escaping () -> Void) {
        clicks.async { DispatchQueue.main.async(execute: done) }
    }
    #endif

    func invalidateClicks() { _ = clickEpoch.wrappingAdd(1, ordering: .releasing) }

    init() { effects.reserveCapacity(64) }

    func route(_ event: CGEvent, type: CGEventType) -> CGEvent? {
        completed = nil
        switch type {
        case .rightMouseDown:
            cancel()
            interaction = .idle
            let escape: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            guard !bypassFrontmost, event.flags.intersection(escape).isEmpty else { return event }
            downEpoch = clickEpoch.load(ordering: .acquiring)
            interaction = .tracking(event)
            recognizer.begin(at: event.location)
            if showOverlay { stage(.begin(event.location)) }
            return nil
        case .rightMouseDragged:
            switch interaction {
            case .idle: return event
            case .cancelled: return nil
            case .tracking:
                recognizer.move(to: event.location)
                if showOverlay { stage(.move(event.location, recognizer.steps)) }
                return nil
            }
        case .rightMouseUp:
            let previous = interaction
            interaction = .idle
            switch previous {
            case .idle: return event
            case .cancelled: return nil
            case .tracking(let down):
                let steps = recognizer.finish(at: event.location)
                completed = steps
                stage(.hide(true))
                if let steps {
                    if steps.count == 0 { stage(.click(down, event, downEpoch)) }
                }
                return nil
            }
        case .leftMouseDown:
            cancel()
            return event
        default: return event
        }
    }

    func cancel() {
        if case .tracking = interaction { interaction = .cancelled }
        recognizer.cancel()
        stage(.hide(false))
    }

    func discardDeferred() {
        invalidateClicks()
        effects.removeAll(keepingCapacity: true)
    }

    var hasDeferred: Bool { !effects.isEmpty }
    var intercepting: Bool {
        if case .idle = interaction { return false }
        return true
    }

    private func stage(_ effect: Effect) {
        if effects.count >= 64 {
            // Prefer click and completion effects to intermediate trail points.
            if case .move = effect { return }
            if let index = effects.firstIndex(where: { if case .move = $0 { return true }; return false }) {
                effects.remove(at: index)
            } else {
                return
            }
        }
        effects.append(effect)
    }

    private func resolveClick(_ down: CGEvent, _ up: CGEvent) -> [CGEvent] {
        #if KVM_TESTS
        if let resolveClickForTest {
            precondition(postClickForTest != nil)
            return resolveClickForTest(down, up)
        }
        #endif
        var pair: [CGEvent] = []
        MouseGestureRecognizer.replayClick(down: down, up: up) { pair.append($0) }
        return pair
    }

    func flush() {
        for effect in effects {
            #if KVM_TESTS
            if resolveClickForTest != nil {
                guard case .click = effect else { continue } // No overlay in replay simulations.
            }
            #endif
            switch effect {
            case .begin(let point):
                DispatchQueue.main.async { [overlay] in overlay.begin(at: point) }
            case .move(let point, let steps):
                let sequence = steps.directions
                let action = actions[sequence.map(\.rawValue).joined()]
                DispatchQueue.main.async { [overlay] in overlay.move(to: point, sequence: sequence, action: action) }
            case .hide(let animated):
                DispatchQueue.main.async { [overlay] in overlay.hide(animated: animated) }
            case .click(let down, let up, let token):
                // Screen Sharing's path check may block. Resolve and rebuild both
                // halves off the event thread, preserving click order and pairing.
                guard capacity.wait(timeout: .now()) == .success else { continue }
                clicks.async { [weak self, capacity] in
                    guard let self, self.clickEpoch.load(ordering: .acquiring) == token else {
                        capacity.signal()
                        return
                    }
                    let pair = self.resolveClick(down, up)
                    // Commit both halves on the same queue as focus and toggle changes.
                    DispatchQueue.main.async { [weak self] in
                        defer { capacity.signal() }
                        guard let self, self.clickEpoch.load(ordering: .acquiring) == token else { return }
                        for event in pair {
                            #if KVM_TESTS
                            if let post = self.postClickForTest { post(event); continue }
                            #endif
                            event.post(tap: .cgSessionEventTap)
                        }
                    }
                }
            }
        }
        effects.removeAll(keepingCapacity: true)
    }
}
