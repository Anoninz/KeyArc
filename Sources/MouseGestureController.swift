import AppKit
import CoreGraphics

final class MouseGestureController {
    private enum Interaction {
        case idle
        case tracking(CGEvent)
        case cancelled
    }

    var actions: [String: GestureAction] = [:]
    var excludedBundleIDs: Set<String> = []
    var showOverlay = true {
        didSet {
            guard oldValue != showOverlay else { return }
            if showOverlay, case .tracking(let down) = interaction {
                overlay.begin(at: down.location)
            } else {
                overlay.hide()
            }
        }
    }

    private let overlay = MouseGestureOverlay()
    private var recognizer = MouseGestureRecognizer()
    private var interaction: Interaction = .idle
    private var frontmostBundleID: String?
    private var activationObserver: NSObjectProtocol?
    private lazy var tap = EventTap(
        events: [.rightMouseDown, .rightMouseDragged, .rightMouseUp, .leftMouseDown],
        recover: { [weak self] in self?.cancel() }
    ) { [weak self] proxy, type, event in
        guard let self else { return event }
        return self.handle(event, type: type, proxy: proxy)
    }

    deinit {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
    }

    var isRunning: Bool { tap.isRunning }

    @discardableResult
    func start() -> Bool {
        if isRunning { return true }
        stop()
        guard tap.start() else { return false }
        frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self.frontmostBundleID = (app ?? NSWorkspace.shared.frontmostApplication)?.bundleIdentifier?.lowercased()
            self.cancel()
        }
        return true
    }

    func stop() {
        tap.stop()
        if let activationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activationObserver)
            self.activationObserver = nil
        }
        frontmostBundleID = nil
        cancel()
        interaction = .idle
    }

    private func handle(_ event: CGEvent, type: CGEventType, proxy: CGEventTapProxy) -> CGEvent? {
        if SyntheticEvent.contains(event) { return event }

        switch type {
        case .rightMouseDown:
            cancel()
            interaction = .idle
            let activeBundleID = frontmostBundleID ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased()
            guard !MouseGestureRecognizer.shouldBypass(flags: event.flags, frontmostBundleID: activeBundleID,
                                                       excludedBundleIDs: excludedBundleIDs),
                  let down = event.copy() else { return event }
            interaction = .tracking(down)
            recognizer.begin(at: down.location)
            if showOverlay { overlay.begin(at: down.location) }
            return nil
        case .rightMouseDragged:
            switch interaction {
            case .idle: return event
            case .cancelled: return nil
            case .tracking:
                recognizer.move(to: event.location)
                if showOverlay {
                    let sequence = recognizer.sequence
                    overlay.move(to: event.location, sequence: sequence, action: action(for: sequence))
                }
                return nil
            }
        case .rightMouseUp:
            let previous = interaction
            interaction = .idle
            switch previous {
            case .idle: return event
            case .cancelled: return nil
            case .tracking(let down):
                let outcome = recognizer.end(at: event.location)
                overlay.hide(animated: true)
                switch outcome {
                case .passthroughClick:
                    // Copies preserve both click states, positions, flags, and mouse event numbers.
                    SyntheticEvent.mark(down)
                    SyntheticEvent.mark(event)
                    down.tapPostEvent(proxy)
                    event.tapPostEvent(proxy)
                case .completed(let sequence):
                    if let action = action(for: sequence) { dispatch(action.target) }
                case nil: break
                }
                return nil
            }
        case .leftMouseDown:
            cancel()
            return event
        default:
            return event
        }
    }

    func cancel() {
        if case .tracking = interaction { interaction = .cancelled }
        recognizer.cancel()
        overlay.hide()
    }

    private func action(for sequence: [GestureDirection]) -> GestureAction? {
        actions[sequence.map(\.rawValue).joined()]
    }

    private func dispatch(_ target: KeyRule.Target) {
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
