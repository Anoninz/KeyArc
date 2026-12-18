import AppKit

/// A menu-hosted view sends the original action without ending menu tracking.
final class MenuToggleRow: NSView {
    private weak var item: NSMenuItem?
    private var tracking: NSTrackingArea?
    private var hovered = false
    init(_ item: NSMenuItem) {
        self.item = item
        super.init(frame: CGRect(x: 0, y: 0, width: 230, height: 24))
        autoresizingMask = [.width]
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        refresh()
    }
    required init?(coder: NSCoder) { nil }
    func refresh() {
        guard let item else { return }
        setAccessibilityLabel(item.title)
        setAccessibilityEnabled(item.isEnabled)
        setAccessibilityValue(item.state == .mixed ? 2 : item.state.rawValue)
        let width = ceil((item.title as NSString).size(withAttributes: [.font: NSFont.menuFont(ofSize: 0)]).width) + 52
        if frame.width < width { setFrameSize(NSSize(width: width, height: 24)) }
        needsDisplay = true
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }
    override func viewDidMoveToWindow() { hovered = false; needsDisplay = true }
    override func mouseEntered(with event: NSEvent) { hovered = true; needsDisplay = true }
    override func mouseExited(with event: NSEvent) { hovered = false; needsDisplay = true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { _ = accessibilityPerformPress() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard let item, item.isEnabled, let action = item.action else { return false }
        return NSApp.sendAction(action, to: item.target, from: item)
    }
    override func draw(_ dirtyRect: NSRect) {
        guard let item else { return }
        let active = item.isEnabled && (hovered || item.isHighlighted)
        if active {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 1), xRadius: 5, yRadius: 5).fill()
        }
        let color = active ? NSColor.selectedMenuItemTextColor : (item.isEnabled ? .labelColor : .disabledControlTextColor)
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.menuFont(ofSize: 0), .foregroundColor: color]
        let y = floor((bounds.height - (item.title as NSString).size(withAttributes: attrs).height) / 2)
        if item.state != .off { (item.state == .mixed ? "−" : "✓").draw(at: CGPoint(x: 11, y: y), withAttributes: attrs) }
        item.title.draw(at: CGPoint(x: 30, y: y), withAttributes: attrs)
    }
}

enum SharingMenu {
    // The old direction fields describe pairing-time roles, not live authorization.
    static func deviceEnabled(_ peer: [String: Any]?) -> Bool {
        guard let peer else { return false }
        guard let flag = peer["enabled"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return true }
        return flag.boolValue
    }

    static func returnLabel(_ state: [String: Any]) -> String? {
        if state["handoffTarget"] is String { return "取消切换" }
        switch state["inputMode"] as? String {
        case "transitioning": return "取消切换"
        case "receiving": return "停止被控"
        case "remote": return "拉回本机"
        default: return nil
        }
    }

    static func retryHint(_ reason: String) -> String {
        switch reason {
        case "offline", "transport": return "设备离线"
        case "busy": return "设备忙碌，请稍后重试"
        case "activationTimeout", "keyTimeout", "foregroundTimeout", "lostWhilePreparing": return "未获得前台焦点"
        case "timed_out", "switchDeadline", "leaseDeadline": return "请求已超时"
        case "unauthorized", "pin_changed": return "设备未授权或配对被拒绝"
        case "platform": return "对端未就绪"
        case "secureInput": return "安全输入已开启"
        case "hotkeyUnavailable": return "紧急热键注册失败，请更换组合键。"
        case "coreUnavailable", "disabled": return "设备共享不可用"
        case "accessibility", "tapStalled", "tapStopped", "displayChanged", "recording": return "本机未就绪"
        default: return "切换失败"
        }
    }

    static func targets(_ state: [String: Any], enabled: Bool) -> [(id: String, name: String, ready: Bool)] {
        guard enabled, state["role"] as? String != "receiver",
              let states = state["deviceStates"] as? [String: [String: Any]],
              let devices = state["devices"] as? [String: Any],
              let peers = devices["trusted"] as? [String: [String: Any]] else { return [] }
        let aliases = (state["config"] as? [String: Any])?["devices"] as? [String: [String: Any]]
        return peers.compactMap { id, record -> (id: String, name: String, ready: Bool)? in
            let online = states[id]?["session"] as? String == "ready"
            guard online || state["retryTarget"] as? String == id, deviceEnabled(record),
                  let name = record["displayName"] as? String else { return nil }
            let alias = aliases?[id]?["alias"] as? String ?? ""
            return (id, alias.isEmpty ? name : alias, online && states[id]?["peerReady"] as? Bool == true)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct MenuBarStatus {
    static func opensMenu(for event: NSEvent.EventType?, modifiers: NSEvent.ModifierFlags) -> Bool {
        event == .rightMouseUp || (event == .leftMouseUp && modifiers.contains(.control))
    }

    let keyboardActive: Bool
    let scrollActive: Bool
    let gesturesActive: Bool

    var buttonsActive = false
    var mouseActive: Bool { scrollActive || gesturesActive || buttonsActive }

    func toolTip(localize: (String) -> String = L) -> String {
        var running: [String] = []
        if keyboardActive { running.append(localize("键盘改键")) }
        if buttonsActive { running.append(localize("鼠标按键改键")) }
        if scrollActive { running.append(localize("滚轮反转")) }
        if gesturesActive { running.append(localize("鼠标手势")) }
        let summary = running.isEmpty ? localize("暂无功能运行") : running.joined(separator: " · ")
        return "\(localize("键芒")) · \(summary)"
    }
}
