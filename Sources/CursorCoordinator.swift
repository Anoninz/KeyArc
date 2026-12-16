import CoreGraphics

protocol CursorBackend {
    func associate(_ enabled: Bool) -> CGError
    func hide(_ display: CGDirectDisplayID) -> CGError
    func show(_ display: CGDirectDisplayID) -> CGError
    func warp(_ point: CGPoint) -> CGError
}

struct QuartzCursor: CursorBackend {
    func associate(_ enabled: Bool) -> CGError { CGAssociateMouseAndMouseCursorPosition(boolean_t(enabled ? 1 : 0)) }
    func hide(_ display: CGDirectDisplayID) -> CGError { CGDisplayHideCursor(display) }
    func show(_ display: CGDirectDisplayID) -> CGError { CGDisplayShowCursor(display) }
    func warp(_ point: CGPoint) -> CGError { CGWarpMouseCursorPosition(point) }
}

// Owned by the host control queue. The router is revoked before restore.
final class CursorCoordinator {
    enum Owner: String { case local, acquiring, remote, restoring }

    private let backend: CursorBackend
    private var detached = false
    private var hidden: CGDirectDisplayID?
    private var exitWarpAttempted = false
    private(set) var owner = Owner.local
    private(set) var warpFailed = false

    init(backend: CursorBackend) { self.backend = backend }

    // Revoke input immediately, but keep foreground until Quartz has repaid
    // both association and visibility. Retries consume the same ticket once.
    private var closingPanel: UInt64?

    func panelToClose(revoked: UInt64) -> UInt64? {
        if revoked != 0 { closingPanel = revoked }
        guard owner == .local else { return nil }
        defer { closingPanel = nil }
        return closingPanel
    }

    private(set) var results: [String: Int32] = [:]

    private func succeeded(_ operation: String, _ code: CGError) -> Bool {
        results[operation] = code.rawValue
        if code != .success { results[operation + "Error"] = code.rawValue }
        return code == .success
    }

    func acquire(display: CGDirectDisplayID) -> Bool {
        guard owner == .local else { return false }
        results.removeAll()
        owner = .acquiring
        warpFailed = false
        exitWarpAttempted = false
        guard succeeded("detach", backend.associate(false)) else {
            owner = .local
            return false
        }
        detached = true
        guard succeeded("hide", backend.hide(display)) else {
            _ = restore(point: nil, fallbackDisplay: display)
            return false
        }
        hidden = display
        return true
    }

    func commit() {
        if owner == .acquiring { owner = .remote }
    }

    @discardableResult
    func restore(point: CGPoint?, fallbackDisplay: CGDirectDisplayID,
                 validDisplays: Set<CGDirectDisplayID>? = nil) -> Bool {
        guard owner != .local else {
            warpFailed = false
            return true
        }
        owner = .restoring
        var failedWarp = false
        if detached, !exitWarpAttempted, let point {
            exitWarpAttempted = true
            failedWarp = !succeeded("warp", backend.warp(point))
            warpFailed = failedWarp
        }
        if detached, succeeded("associate", backend.associate(true)) { detached = false }
        if let hidden {
            let display = validDisplays?.contains(hidden) == false ? fallbackDisplay : hidden
            if succeeded("show", backend.show(display)) { self.hidden = nil }
        }
        guard !detached && hidden == nil else { return false }
        owner = .local
        warpFailed = failedWarp
        return !failedWarp
    }
}
