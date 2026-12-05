import AppKit
import QuartzCore

final class MouseGestureOverlay {
    private final class Surface {
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        let trail = CAShapeLayer()
        let hud = NSVisualEffectView()
        let label = NSTextField(labelWithString: "")

        init() {
            panel.ignoresMouseEvents = true
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none

            let content = NSView()
            content.wantsLayer = true
            panel.contentView = content

            trail.fillColor = nil
            trail.lineWidth = 3.5
            trail.lineCap = .round
            trail.lineJoin = .round
            trail.shadowColor = NSColor.black.cgColor
            trail.shadowOpacity = 0.3
            trail.shadowRadius = 2
            trail.shadowOffset = .zero
            content.layer?.addSublayer(trail)

            hud.material = .hudWindow
            hud.blendingMode = .behindWindow
            hud.state = .active
            hud.wantsLayer = true
            hud.layer?.cornerRadius = 15
            hud.layer?.masksToBounds = true
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.lineBreakMode = .byTruncatingTail
            label.usesSingleLineMode = true
            hud.addSubview(label)
            content.addSubview(hud)
        }

        func draw(_ path: CGPath, on screen: NSScreen, cursor: CGPoint, text: String?) {
            if panel.frame != screen.frame { panel.setFrame(screen.frame, display: false) }
            let bounds = CGRect(origin: .zero, size: screen.frame.size)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            trail.frame = bounds
            trail.strokeColor = NSColor.controlAccentColor.withAlphaComponent(0.8).cgColor
            trail.path = path
            hud.isHidden = text == nil
            if let text {
                label.stringValue = text
                let visible = screen.visibleFrame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
                let width = min(label.intrinsicContentSize.width + 24, max(0, visible.width - 16))
                let height: CGFloat = 30
                let x = min(max(cursor.x - width / 2, visible.minX + 8), visible.maxX - width - 8)
                let y = cursor.y - height - 19
                hud.frame = CGRect(x: x, y: y >= visible.minY + 8 ? y : min(cursor.y + 19, visible.maxY - height - 8),
                                   width: width, height: height)
                let labelHeight = label.intrinsicContentSize.height
                label.frame = CGRect(x: 12, y: (height - labelHeight) / 2,
                                     width: max(0, width - 24), height: labelHeight)
            }
            CATransaction.commit()
            panel.alphaValue = 1
            if !panel.isVisible { panel.orderFrontRegardless() }
        }
    }

    private static let arrows: [GestureDirection: String] = [.up: "↑", .down: "↓", .left: "←", .right: "→"]
    private var surfaces: [NSNumber: Surface] = [:]
    private var points: [CGPoint] = []
    private var text: String?
    private var pendingDraw = false
    private var generation = 0

    func begin(at point: CGPoint) {
        generation += 1
        points = [point]
        text = nil
    }

    func move(to point: CGPoint, sequence: [GestureDirection], action: GestureAction?) {
        guard let last = points.last else { return }
        if hypot(point.x - last.x, point.y - last.y) >= 2 {
            if points.count >= 512 {
                // Decimate the oldest half and keep the most recent part of the trail intact.
                points = points.prefix(256).enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
                    + points.dropFirst(256)
            }
            points.append(point)
        }
        guard !sequence.isEmpty else { return }
        let arrows = sequence.compactMap { Self.arrows[$0] }.joined(separator: " ")
        text = arrows + "   " + (action?.title ?? L("未匹配"))
        guard !pendingDraw else { return }
        pendingDraw = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingDraw = false
            self.draw()
        }
    }

    private func draw() {
        let screens = NSScreen.screens
        guard let primary = screens.first, let text, let last = points.last else { return }
        // Screen frames share a global origin on the primary display. Quartz measures Y downward from its top.
        let pathPoints = points.map { CGPoint(x: $0.x, y: primary.frame.maxY - $0.y) }
        let path = CGMutablePath()
        path.move(to: pathPoints[0])
        for (previous, point) in zip(pathPoints, pathPoints.dropFirst()) {
            let midpoint = CGPoint(x: (previous.x + point.x) / 2, y: (previous.y + point.y) / 2)
            path.addQuadCurve(to: midpoint, control: previous)
        }
        let cursor = CGPoint(x: last.x, y: primary.frame.maxY - last.y)
        path.addLine(to: cursor)

        let activeScreen = screens.first { $0.frame.contains(cursor) }
            ?? screens.max { $0.frame.intersection(path.boundingBox).area < $1.frame.intersection(path.boundingBox).area }
        var visible = Set<NSNumber>()
        for screen in screens {
            guard screen === activeScreen || screen.frame.intersects(path.boundingBox.insetBy(dx: -4, dy: -4)),
                  let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            let surface = surfaces[id] ?? Surface()
            surfaces[id] = surface
            visible.insert(id)
            var transform = CGAffineTransform(translationX: -screen.frame.minX, y: -screen.frame.minY)
            guard let localPath = path.copy(using: &transform) else { continue }
            surface.draw(localPath, on: screen, cursor: cursor.applying(transform), text: screen === activeScreen ? text : nil)
        }
        for (id, surface) in surfaces where !visible.contains(id) { surface.panel.orderOut(nil) }
    }

    func hide(animated: Bool = false) {
        points.removeAll(keepingCapacity: true)
        text = nil
        generation += 1
        let openPanels = surfaces.values.map(\.panel).filter(\.isVisible)
        guard !openPanels.isEmpty else { return }
        if animated {
            let generation = generation
            NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.08 : 0.16
                openPanels.forEach { $0.animator().alphaValue = 0 }
            } completionHandler: { [weak self] in
                guard let self, self.generation == generation else { return }
                openPanels.forEach { panel in
                    panel.orderOut(nil)
                    panel.alphaValue = 1
                }
            }
        } else {
            openPanels.forEach { panel in
                panel.orderOut(nil)
                panel.alphaValue = 1
            }
        }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
