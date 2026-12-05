import AppKit
import CoreGraphics

final class PermissionGuide: NSWindowController {
    private enum Content { case instructions, recovery, retry }

    private let appURL: URL
    private let onCheck: () -> Void
    private var content: Content = .instructions
    private var placement: (target: NSRect, bounds: NSRect, alignToList: Bool)?
    private var presentation: Task<Void, Never>?

    init(appURL: URL, onCheck: @escaping () -> Void) {
        self.appURL = appURL
        self.onCheck = onCheck
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 328, height: 140),
            styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init(window: panel)

        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        updateContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func updateContent() {
        guard let panel = window else { return }
        let container = NSView()
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        panel.contentView = container
        panel.title = content == .retry ? L("重新检查监听") : L("授权键芒")
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -16),
            stack.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -10),
        ])

        func addMessage(_ text: String, font: NSFont) {
            let label = NSTextField(wrappingLabelWithString: text)
            label.font = font
            stack.addArrangedSubview(label)
            label.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        let firstControl: NSButton
        if content == .retry {
            addMessage(L("已授权，部分监听尚未启动"), font: .systemFont(ofSize: 14, weight: .semibold))
            firstControl = NSButton(title: L("重试"), target: self, action: #selector(checkPermission))
            stack.addArrangedSubview(firstControl)
        } else {
            addMessage(L("把下面的「键芒」拖到「辅助功能」的 App 列表，再打开它的开关。"), font: .systemFont(ofSize: 13))
            let appItem = DraggableAppView(appURL: appURL)
            stack.addArrangedSubview(appItem)
            NSLayoutConstraint.activate([
                appItem.widthAnchor.constraint(equalTo: stack.widthAnchor),
                appItem.heightAnchor.constraint(equalToConstant: 48),
            ])

            let reveal = NSButton(title: L("在 Finder 中显示"), target: self, action: #selector(revealApp))
            reveal.setAccessibilityHelp(L("选中当前运行的「键芒」App。"))
            let recovery = NSButton(title: content == .recovery ? L("收起说明") : L("开关已打开？"),
                                    target: self, action: #selector(toggleRecovery))
            for button in [reveal, recovery] {
                button.isBordered = false
                button.attributedTitle = NSAttributedString(
                    string: button.title,
                    attributes: [.foregroundColor: NSColor.linkColor, .font: NSFont.systemFont(ofSize: 13)]
                )
            }
            let actions = NSStackView(views: [reveal, recovery])
            actions.alignment = .centerY
            actions.spacing = 14
            stack.addArrangedSubview(actions)
            firstControl = recovery

            if content == .recovery {
                addMessage(L("1. 选中旧版 App，点「−」移除。\n2. 拖入上方的「键芒」并打开开关。\n3. 点「重新检查」。"), font: .systemFont(ofSize: 13))
                stack.addArrangedSubview(NSButton(title: L("重新检查"), target: self, action: #selector(checkPermission)))
            }
        }
        panel.initialFirstResponder = firstControl
        if panel.isKeyWindow { panel.makeFirstResponder(firstControl) }
    }

    func refreshLanguage() {
        updateContent()
        positionGuide()
    }

    func present(from editor: NSWindow?) {
        let editorFrame = editor?.frame
        let editorScreen = editor?.screen
        presentation?.cancel()
        if content != .instructions {
            content = .instructions
            updateContent()
        }
        presentation = Task { @MainActor [weak self] in
            let workspace = NSWorkspace.shared
            let page = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility")!
            var settings = try? await workspace.open(page, configuration: NSWorkspace.OpenConfiguration())
            guard !Task.isCancelled else { return }
            if settings == nil {
                let app = URL(fileURLWithPath: "/System/Applications/System Settings.app")
                settings = try? await workspace.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
            }

            var settingsFrame: NSRect?
            if let settings {
                for _ in 0..<20 {
                    guard !Task.isCancelled else { return }
                    if let frame = Self.settingsFrame(pid: settings.processIdentifier) {
                        if frame == settingsFrame { break }
                        settingsFrame = frame
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            guard !Task.isCancelled, let self, let window = self.window else { return }
            let target = settingsFrame ?? editorFrame
            let screen = target.flatMap { Self.screen(containing: $0) } ?? editorScreen ?? NSScreen.main
            self.placement = nil
            if let target, let screen {
                if #available(macOS 27.2, *), settingsFrame != nil {
                    self.placement = (target, screen.visibleFrame, true)
                } else {
                    self.placement = (target, screen.visibleFrame, false)
                }
            }
            self.positionGuide()
            self.presentation = nil
            window.orderFrontRegardless()
        }
    }

    private func positionGuide() {
        guard let window else { return }
        let english = AppText.selection.resolved() == .en
        let height: CGFloat
        switch content {
        case .retry: height = 86
        case .instructions: height = english ? 152 : 140
        case .recovery: height = english ? 246 : 224
        }
        window.setContentSize(NSSize(width: english ? 354 : 328, height: height))
        if let placement, placement.alignToList {
            window.setFrame(Self.guideFrame(alignedToListIn: placement.target, height: window.frame.height,
                                           in: placement.bounds), display: true)
        } else if let placement {
            window.setFrameOrigin(Self.origin(beside: placement.target, size: window.frame.size, in: placement.bounds))
        } else {
            window.center()
        }
    }

    func showListenerFailure() {
        guard let window, window.isVisible, content != .retry else { return }
        content = .retry
        updateContent()
        var frame = window.frame
        let height = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: frame.width, height: 86)).height
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        window.setFrame(frame, display: true)
    }

    func showPermissionInstructionsIfRetrying() {
        guard window?.isVisible == true, content == .retry else { return }
        content = .instructions
        updateContent()
        positionGuide()
    }

    func dismiss() {
        presentation?.cancel()
        presentation = nil
        if let window, window.isVisible { window.orderOut(nil) }
    }

    static func showSuccess(near anchor: NSWindow?) {
        let message = L("键芒已获得授权")
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 224, height: 52),
            styleMask: [.titled, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = message
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.level = .floating
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .medium))
        icon.contentTintColor = .systemGreen
        let label = NSTextField(labelWithString: message)
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        let row = NSStackView(views: [icon, label])
        row.spacing = 8
        row.alignment = .centerY
        row.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        panel.contentView = content
        content.addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])

        if let anchor, let screen = anchor.screen {
            let bounds = screen.visibleFrame.insetBy(dx: 12, dy: 12)
            let x = min(max(anchor.frame.midX - panel.frame.width / 2, bounds.minX), bounds.maxX - panel.frame.width)
            let y = min(max(anchor.frame.midY - panel.frame.height / 2, bounds.minY), bounds.maxY - panel.frame.height)
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        } else {
            panel.center()
        }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = reduceMotion ? 1 : 0
        panel.orderFrontRegardless()
        if !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.15
                panel.animator().alphaValue = 1
            }
        }
        NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested, userInfo: [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.medium.rawValue,
        ])
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                panel.close()
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                panel.animator().alphaValue = 0
            } completionHandler: {
                panel.close()
            }
        }
    }

    private static func settingsFrame(pid: pid_t) -> NSRect? {
        guard let screenTop = NSScreen.screens.first?.frame.maxY,
              let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let frames = windows.compactMap { info -> CGRect? in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  info[kCGWindowLayer as String] as? Int == 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  !frame.isEmpty else { return nil }
            return frame
        }
        guard let frame = frames.max(by: { $0.width * $0.height < $1.width * $1.height }) else { return nil }
        // Core Graphics measures down from the top of the primary display.
        return NSRect(x: frame.minX, y: screenTop - frame.maxY, width: frame.width, height: frame.height)
    }

    private static func screen(containing frame: NSRect) -> NSScreen? {
        func visibleArea(on screen: NSScreen) -> CGFloat {
            let intersection = screen.frame.intersection(frame)
            return intersection.isNull ? 0 : intersection.width * intersection.height
        }
        return NSScreen.screens.filter { visibleArea(on: $0) > 0 }.max { visibleArea(on: $0) < visibleArea(on: $1) }
    }

    private static func guideFrame(alignedToListIn settings: NSRect, height: CGFloat, in visibleFrame: NSRect) -> NSRect {
        // macOS 27.2 Accessibility has a 232-point sidebar and 20-point page margins.
        let listLeft = settings.minX + 252
        let listWidth = settings.width - 272
        let gap: CGFloat = 12
        let bounds = visibleFrame.insetBy(dx: gap, dy: gap)
        guard listWidth >= 280 else {
            let size = NSSize(width: 328, height: height)
            return NSRect(origin: origin(beside: settings, size: size, in: visibleFrame), size: size)
        }
        let size = NSSize(width: min(listWidth, bounds.width), height: height)
        let x = min(max(listLeft, bounds.minX), bounds.maxX - size.width)

        // The list and its add/remove row end within 757 points of the window's top at full list height.
        let belowList = NSRect(x: x, y: settings.maxY - 757 - gap - height, width: size.width, height: height)
        if settings.contains(belowList) && bounds.contains(belowList) { return belowList }

        for y in [settings.minY - gap - height, settings.maxY + gap] {
            let candidate = NSRect(x: x, y: y, width: size.width, height: height)
            if bounds.contains(candidate) { return candidate }
        }
        return NSRect(origin: origin(beside: settings, size: size, in: visibleFrame), size: size)
    }

    private static func origin(beside target: NSRect, size: NSSize, in visibleFrame: NSRect) -> NSPoint {
        let gap: CGFloat = 12
        let bounds = visibleFrame.insetBy(dx: gap, dy: gap)
        let maxX = max(bounds.minX, bounds.maxX - size.width)
        let maxY = max(bounds.minY, bounds.maxY - size.height)
        let top = min(max(target.maxY - size.height, bounds.minY), maxY)
        let right = target.maxX + gap
        let left = target.minX - size.width - gap
        if (bounds.minX...maxX).contains(right) { return NSPoint(x: right, y: top) }
        if (bounds.minX...maxX).contains(left) { return NSPoint(x: left, y: top) }

        let aligned = min(max(target.maxX - size.width, bounds.minX), maxX)
        let above = target.maxY + gap
        if (bounds.minY...maxY).contains(above) { return NSPoint(x: aligned, y: above) }
        let below = target.minY - size.height - gap
        if (bounds.minY...maxY).contains(below) { return NSPoint(x: aligned, y: below) }
        return NSPoint(x: bounds.minX, y: top)
    }

    @objc private func revealApp() {
        NSWorkspace.shared.activateFileViewerSelecting([appURL])
    }

    @objc private func toggleRecovery() {
        content = content == .recovery ? .instructions : .recovery
        updateContent()
        positionGuide()
    }

    @objc private func checkPermission() { onCheck() }
}

private final class DraggableAppView: NSView, NSDraggingSource {
    private let appURL: URL
    private let iconView: NSImageView
    private var dragStart: NSPoint?
    private var hoverTracking: NSTrackingArea?
    private var isHovered = false

    init(appURL: URL) {
        self.appURL = appURL
        iconView = NSImageView(image: NSWorkspace.shared.icon(forFile: appURL.path))
        super.init(frame: .zero)

        let name = NSTextField(labelWithString: L("键芒"))
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        let destination = NSTextField(labelWithString: L("拖到列表 →"))
        destination.font = .systemFont(ofSize: 12, weight: .medium)
        destination.textColor = .secondaryLabelColor
        destination.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let spacer = NSView()
        iconView.imageScaling = .scaleProportionallyDown
        let row = NSStackView(views: [iconView, name, spacer, destination])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 10
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            iconView.widthAnchor.constraint(equalToConstant: 34),
            iconView.heightAnchor.constraint(equalTo: iconView.widthAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(L("键芒"))
        setAccessibilityHelp(L("把这个 App 拖到辅助功能列表，也可以用下方的 Finder 按钮定位。"))
        setAccessibilityChildren([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 9, yRadius: 9)
        NSColor.controlBackgroundColor.setFill()
        outline.fill()
        (isHovered ? NSColor.controlAccentColor.withAlphaComponent(0.65) : .separatorColor).setStroke()
        outline.stroke()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited],
                                      owner: self, userInfo: nil)
        hoverTracking = tracking
        addTrackingArea(tracking)
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        needsDisplay = true
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        dragStart = event.locationInWindow
    }

    override func mouseUp(with event: NSEvent) {
        dragStart = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStart, let icon = iconView.image else { return }
        let point = event.locationInWindow
        guard hypot(point.x - dragStart.x, point.y - dragStart.y) >= 4 else { return }
        self.dragStart = nil
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        item.setDraggingFrame(convert(iconView.bounds, from: iconView), contents: icon)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}
