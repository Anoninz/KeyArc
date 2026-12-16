import AppKit
import CoreGraphics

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
        case click(CGEvent, CGEvent)
        case gesture(GestureSteps)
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

    init() { effects.reserveCapacity(64) }

    func route(_ event: CGEvent, type: CGEventType) -> CGEvent? {
        switch type {
        case .rightMouseDown:
            cancel()
            interaction = .idle
            if MouseGestureRecognizer.isScreenSharingSource(event.getIntegerValueField(.eventSourceUnixProcessID)) {
                return event
            }
            let escape: CGEventFlags = [.maskCommand, .maskAlternate, .maskControl, .maskShift]
            guard !bypassFrontmost, event.flags.intersection(escape).isEmpty else { return event }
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
                stage(.hide(true))
                if let steps {
                    if steps.count == 0 { stage(.click(down, event)) }
                    else { stage(.gesture(steps)) }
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

    func discardDeferred() { effects.removeAll(keepingCapacity: true) }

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

    func flush() {
        for effect in effects {
            switch effect {
            case .begin(let point):
                DispatchQueue.main.async { [overlay] in overlay.begin(at: point) }
            case .move(let point, let steps):
                let sequence = steps.directions
                let action = actions[sequence.map(\.rawValue).joined()]
                DispatchQueue.main.async { [overlay] in overlay.move(to: point, sequence: sequence, action: action) }
            case .hide(let animated):
                DispatchQueue.main.async { [overlay] in overlay.hide(animated: animated) }
            case .click(let down, let up):
                for event in [down, up] {
                    SyntheticEvent.mark(event)
                    event.post(tap: .cgSessionEventTap)
                }
            case .gesture(let steps):
                if let action = actions[steps.directions.map(\.rawValue).joined()] {
                    DispatchQueue.main.async { Self.dispatch(action.target) }
                }
            }
        }
        effects.removeAll(keepingCapacity: true)
    }

    private static func dispatch(_ target: KeyRule.Target) {
        func makeEvent(isDown: Bool) -> CGEvent? {
            switch target {
            case .key(let shortcut):
                guard let event = CGEvent(keyboardEventSource: nil, virtualKey: shortcut.key, keyDown: isDown) else { return nil }
                event.flags = Modifiers.replacing(event.flags, with: shortcut.modifiers)
                return event
            case .media(let code):
                return MediaKey.makeEvent(code: code, isDown: isDown)
            }
        }
        guard let down = makeEvent(isDown: true), let up = makeEvent(isDown: false) else { return }
        for event in [down, up] {
            SyntheticEvent.mark(event)
            event.post(tap: .cghidEventTap)
        }
    }
}
