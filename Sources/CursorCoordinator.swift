import CoreGraphics

protocol CursorBackend {
    func associate(_ enabled: Bool) -> Bool
    func hide(_ display: CGDirectDisplayID) -> Bool
    func show(_ display: CGDirectDisplayID) -> Bool
    func warp(_ point: CGPoint) -> Bool
}

struct QuartzCursor: CursorBackend {
    func associate(_ enabled: Bool) -> Bool { CGAssociateMouseAndMouseCursorPosition(boolean_t(enabled ? 1 : 0)) == .success }
    func hide(_ display: CGDirectDisplayID) -> Bool { CGDisplayHideCursor(display) == .success }
    func show(_ display: CGDirectDisplayID) -> Bool { CGDisplayShowCursor(display) == .success }
    func warp(_ point: CGPoint) -> Bool { CGWarpMouseCursorPosition(point) == .success }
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

    func acquire(display: CGDirectDisplayID) -> Bool {
        guard owner == .local else { return false }
        owner = .acquiring
        warpFailed = false
        exitWarpAttempted = false
        guard backend.associate(false) else {
            owner = .local
            return false
        }
        detached = true
        guard backend.hide(display) else {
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
            failedWarp = !backend.warp(point)
            warpFailed = failedWarp
        }
        if detached, backend.associate(true) { detached = false }
        if let hidden {
            let display = validDisplays?.contains(hidden) == false ? fallbackDisplay : hidden
            if backend.show(display) { self.hidden = nil }
        }
        guard !detached && hidden == nil else { return false }
        owner = .local
        warpFailed = failedWarp
        return !failedWarp
    }
}
