import AppKit

// All AppKit objects are created lazily on the main queue, never on the tap thread.
final class KVMEdgeOverlay: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    private let pill = NSVisualEffectView()
    private let label = NSTextField(labelWithString: "")
    private let rail = NSView()
    private var expiry: Timer?

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: true)
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        level = .statusBar
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        pill.material = .hudWindow
        pill.blendingMode = .behindWindow
        pill.state = .active
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 14
        pill.layer?.masksToBounds = true
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.alignment = .center
        pill.addSubview(label)
        rail.wantsLayer = true
        rail.layer?.cornerRadius = 2
        rail.layer?.shadowOffset = .zero
        rail.layer?.shadowRadius = 6
        rail.layer?.shadowOpacity = 0.8
        contentView?.addSubview(pill)
        contentView?.addSubview(rail)
    }

    func dismiss() {
        expiry?.invalidate()
        expiry = nil
        orderOut(nil)
    }

    func show(_ seam: KVMTopology.Seam, point: CGPoint, progress: CGFloat, name: String) {
        let side = seam.side
        let screen = seam.display.rect
        let size = CGSize(width: min(200, screen.width), height: min(124, screen.height))
        let x = side.vertical ? (side.low ? screen.minX : screen.maxX - size.width)
            : max(screen.minX, min(point.x - size.width / 2, screen.maxX - size.width))
        let y = !side.vertical ? (side.low ? screen.minY : screen.maxY - size.height)
            : max(screen.minY, min(point.y - size.height / 2, screen.maxY - size.height))
        let origin = CGPoint(x: x, y: CGDisplayBounds(CGMainDisplayID()).height - y - size.height)
        setFrame(CGRect(origin: origin, size: size), display: false)
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let length = reduce ? 64 : 28 + 76 * progress
        let centerX = min(size.width - length / 2, max(length / 2, point.x - x))
        let centerY = min(size.height - length / 2, max(length / 2, size.height - (point.y - y)))
        let frame = side.vertical
            ? CGRect(x: side.low ? 1 : size.width - 5, y: centerY - length / 2, width: 4, height: length)
            : CGRect(x: centerX - length / 2, y: side.low ? size.height - 5 : 1, width: length, height: 4)
        label.stringValue = name
        let width = min(size.width - 32, label.intrinsicContentSize.width + 24)
        pill.isHidden = name.isEmpty
        pill.frame = CGRect(x: side.vertical ? (side.low ? 16 : size.width - width - 16) : (size.width - width) / 2,
                            y: side.vertical ? centerY - 14 : (side.low ? size.height - 44 : 16), width: width, height: 28)
        label.frame = pill.bounds.insetBy(dx: 10, dy: 6)
        rail.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        rail.layer?.shadowColor = NSColor.controlAccentColor.cgColor
        NSAnimationContext.runAnimationGroup { context in
            context.duration = reduce || !isVisible ? 0 : 0.065
            rail.animator().frame = frame
            rail.animator().alphaValue = 0.45 + progress * 0.55
        }
        if !isVisible { orderFrontRegardless() }
        expiry?.invalidate()
        let timer = Timer(timeInterval: 0.30, repeats: false) { [weak self] _ in self?.dismiss() }
        expiry = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}
