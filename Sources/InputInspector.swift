import AppKit
import Carbon
import IOKit.hid

struct RuleTrace: Equatable {
    let index: Int
    let name: String
    let output: String

    init(index: Int, name: String?, output: RuleOutput) {
        self.index = index
        self.name = name ?? ""
        self.output = output.keyText ?? output.mediaName ?? ""
    }
}

enum InputDecision: Equatable {
    case pass, excluded, recording, marked, isolated, hotkey, pending, submitted, failed, unsupported
    case tracking, replay, cancelled, scrollDeferred, reversed, shared
    case rule(RuleTrace, shared: Bool)
    case gesture(String, String), sharedGesture(String, String)

    func label(_ english: Bool) -> String {
        switch self {
        case .pass: return english ? "Passed through" : "直通"
        case .excluded: return english ? "App excluded" : "应用已排除"
        case .recording: return english ? "Recording" : "录制"
        case .marked: return english ? "Tagged · skipped" : "带标记 · 跳过处理"
        case .isolated: return english ? "Isolated" : "已隔离"
        case .hotkey: return english ? "Sharing shortcut" : "共享快捷键"
        case .pending: return english ? "Switching" : "切换中"
        case .submitted: return english ? "KVM submitted" : "已提交远控"
        case .failed: return english ? "KVM rejected" : "远控提交失败"
        case .unsupported: return english ? "Unsupported by KVM" : "远控不支持"
        case .tracking: return english ? "Gesture started" : "开始手势"
        case .replay: return english ? "Replay right click" : "回放右键"
        case .cancelled: return english ? "Cancelled" : "已取消"
        case .scrollDeferred: return english ? "Wheel queued" : "滚轮待处理"
        case .reversed: return english ? "Wheel reversed" : "滚轮已反转"
        case .shared: return english ? "Already held" : "目标已按住"
        case .rule(let rule, let held):
            return "#\(rule.index + 1) \(rule.name) → \(rule.output)" + (held ? " · " + Self.shared.label(english) : "")
        case .sharedGesture(let steps, let action): return steps + " " + action + " · " + Self.shared.label(english)
        case .gesture(let steps, let action):
            return steps + " " + (action.isEmpty ? (english ? "No match" : "未命中") : action)
        }
    }
}

// Only numeric fields are copied from the original event. No CGEvent, text,
// layout translation or web-facing representation survives the callback.
struct InputSample {
    struct Source: Hashable {
        let tag: Int64
        let pid: Int64
        let sender: UInt64
    }
    let app: String
    let type: CGEventType
    let code: Int
    let flags: CGEventFlags
    let source: Source
    let autorepeat: Bool
    var decision = InputDecision.pass
    var count = 1
    private var startsWheelGroup = false

    // Preserve a group boundary even if A → B → A all arrive in one tick.
    mutating func combineWheel(after previous: InputSample?) {
        guard let previous else { return }
        if !startsWheelGroup, app == previous.app, source == previous.source,
           decision == previous.decision, flags == previous.flags {
            count += previous.count
            startsWheelGroup = previous.startsWheelGroup
        } else {
            startsWheelGroup = true
        }
    }

    init?(_ event: CGEvent, type: CGEventType, app: String) {
        switch type {
        case .keyDown, .keyUp, .flagsChanged: code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        case .leftMouseDown, .leftMouseUp: code = 0
        case .rightMouseDown, .rightMouseUp: code = 1
        case .otherMouseDown, .otherMouseUp: code = Int(event.getIntegerValueField(.mouseEventButtonNumber))
        case .scrollWheel: code = 0
        default: return nil
        }
        autorepeat = type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        self.app = app
        self.type = type
        flags = event.flags
        source = Source(tag: SyntheticEvent.contains(event) ? event.getIntegerValueField(.eventSourceUserData) : 0,
                        pid: event.getIntegerValueField(.eventSourceUnixProcessID),
                        sender: MouseScrollReverser.senderID(event))
    }

    var keyboard: Bool { type == .keyDown || type == .keyUp || type == .flagsChanged }

    func description(_ english: Bool) -> String {
        let direction: String
        switch type {
        case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp: direction = "↑"
        case .flagsChanged: direction = "⇅"
        default: direction = "↓"
        }
        let name: String
        if keyboard { name = "\(KeyMap.position(code)) \(direction)  keyCode \(code)" }
        else if type == .scrollWheel { name = (english ? "Wheel" : "滚轮") + " ×\(count)" }
        else { name = (english ? "Button " : "按钮 ") + "\(code &+ 1) \(direction)  buttonNumber \(code)" }
        return name + (keyboard && count > 1 ? " ×\(count)" : "") + "  " + Modifiers.held(in: flags).sorted().joined(separator: "+")
            + "  flags 0x" + String(flags.rawValue, radix: 16)
    }
}

enum InputOrigin {
    case local, injected, sharing, keyboard, mouse, trackpad, unknown

    static func classify(_ source: InputSample.Source, keyboard: Bool,
                         sharing: Bool, acceleration: String?) -> Self {
        if source.tag == SyntheticEvent.tag { return .local }
        if source.tag == SyntheticEvent.kvmTag { return .injected }
        if sharing { return .sharing }
        guard source.sender != 0 else { return .unknown }
        if keyboard { return .keyboard }
        if acceleration == kIOHIDMouseScrollAccelerationKey { return .mouse }
        if acceleration == "HIDTrackpadScrollAcceleration" { return .trackpad }
        return .unknown
    }

    struct Detail {
        let origin: InputOrigin
        let product: String?
    }

    static func safeProduct(_ value: String?) -> String? {
        guard let value, !value.isEmpty, value.count <= 64,
              value.rangeOfCharacter(from: .controlCharacters) == nil,
              value.rangeOfCharacter(from: .illegalCharacters) == nil else { return nil }
        return value
    }

    static func resolve(_ source: InputSample.Source, keyboard: Bool) -> Detail {
        let sharing = source.tag == 0 && MouseGestureRecognizer.isScreenSharingSource(source.pid)
        var acceleration: String?
        var product: String?
        if !sharing, source.tag == 0, source.sender != 0,
           let matching = IORegistryEntryIDMatching(source.sender) {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if service != 0 {
                defer { IOObjectRelease(service) }
                product = safeProduct(IORegistryEntryCreateCFProperty(service, "Product" as CFString,
                                                                       kCFAllocatorDefault, 0)?.takeRetainedValue() as? String)
                acceleration = IORegistryEntryCreateCFProperty(service, kIOHIDScrollAccelerationTypeKey as CFString,
                                                               kCFAllocatorDefault, 0)?.takeRetainedValue() as? String
            }
        }
        return Detail(origin: classify(source, keyboard: keyboard, sharing: sharing, acceleration: acceleration), product: product)
    }

    func label(_ english: Bool) -> String {
        switch self {
        case .local: return english ? "KeyArc local · tag" : "KeyArc 本地合成 · 标记"
        case .injected: return english ? "KVM injection · tag" : "KVM 注入 · 标记"
        case .sharing: return english ? "macOS Screen Sharing · PID" : "macOS 屏幕共享 · PID"
        case .keyboard: return english ? "Local keyboard ≈" : "本机键盘 ≈"
        case .mouse: return english ? "Mouse ≈" : "鼠标 ≈"
        case .trackpad: return english ? "Trackpad ≈" : "触控板 ≈"
        case .unknown: return english ? "Unknown" : "未知"
        }
    }
}

// Owned by the tap thread. Main drains at most one bounded batch per tick.
struct InspectionBuffer {
    private(set) var active = false
    private(set) var rows: [InputSample] = []
    private var wheel: InputSample?
    mutating func reset(active: Bool) {
        self.active = active
        wheel = nil
        rows = []
    }
    mutating func append(_ sample: InputSample) {
        guard active else { return }
        if sample.type == .scrollWheel {
            var latest = sample
            latest.combineWheel(after: wheel)
            wheel = latest
            return
        }
        if sample.autorepeat, let last = rows.last, last.type == sample.type, last.code == sample.code,
           last.app == sample.app, last.source == sample.source, last.flags == sample.flags,
           last.decision == sample.decision {
            rows[rows.count - 1].count += sample.count
            return
        }
        if rows.count == 20 { rows.removeFirst() }
        rows.append(sample)
    }
    mutating func drain() -> [InputSample] {
        defer { rows = []; wheel = nil }
        if let wheel { rows.append(wheel) }
        return rows
    }
}

// Main-thread lifecycle. Opening a window, requesting a listener and actually
// observing input are separate steps. Only an explicit open/resume can arm it.
final class InspectorSession {
    enum Phase {
        case closed, waitingForVisibility, starting, running, paused, interrupted

        var startingUp: Bool { self == .waitingForVisibility || self == .starting }
        var webState: [String: Bool] {
            ["enabled": self != .closed, "running": self == .running, "starting": startingUp]
        }
        var needsListener: Bool { self == .starting || self == .running }
        var needsWatch: Bool { self != .closed && self != .interrupted }
    }

    private let router: InputRouter
    private(set) var phase = Phase.closed
    private(set) var epoch: UInt64 = 0
    private(set) var timer: Timer?
    var tick: (() -> Void)?
    var changed: ((Phase) -> Void)?

    init(router: InputRouter) { self.router = router }

    deinit {
        timer?.invalidate()
        if router.inspecting(epoch) { router.inspect(false) }
    }

    private func move(to next: Phase) {
        guard phase != next else { return }
        let previous = phase
        phase = next
        if previous == .running || next == .running {
            epoch = router.inspect(next == .running)
        }
        if phase.needsWatch {
            if timer == nil {
                let heartbeat = Timer(timeInterval: 0.08, repeats: true) { [weak self] timer in
                    guard let self, self.timer === timer else { return }
                    self.tick?()
                }
                timer = heartbeat
                RunLoop.main.add(heartbeat, forMode: .common)
            }
        } else {
            timer?.invalidate()
            timer = nil
        }
        changed?(previous)
    }

    func open() {
        if phase == .closed { move(to: .waitingForVisibility) }
    }

    func close() { move(to: .closed) }

    func suspend() {
        if phase != .closed { move(to: .interrupted) }
    }

    func pause() {
        if phase.needsListener || phase == .waitingForVisibility { move(to: .paused) }
    }

    func resume(visible: Bool, permitted: Bool) {
        guard phase == .paused || phase == .interrupted else { return }
        guard visible && permitted else { suspend(); return }
        move(to: .starting)
    }

    func check(visible: Bool, permitted: Bool, listener: Bool? = nil) {
        guard phase.needsWatch else { return }
        guard permitted else { suspend(); return }
        guard visible else {
            // Initial occlusion is asynchronous. After capture has started,
            // losing visibility clears everything and requires manual resume.
            if phase != .waitingForVisibility { suspend() }
            return
        }
        switch phase {
        case .waitingForVisibility:
            move(to: .starting)
        case .starting:
            // A short host refresh timeout is not a failed tap installation.
            // AppDelegate retries on the owner and reports the applied result.
            if router.stalled { suspend() }
            else if let listener { move(to: listener && router.healthy ? .running : .interrupted) }
        case .running:
            if listener == false || !router.healthy || !router.inspecting(epoch) { suspend() }
        default: break
        }
    }

    func resetBuffer() {
        guard phase == .running else { return }
        guard router.inspecting(epoch) else { suspend(); return }
        epoch = router.inspect(true)
    }
}

final class InputInspector: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 458),
                              styleMask: [.titled, .closable, .nonactivatingPanel],
                              backing: .buffered, defer: true)
    private let router: InputRouter
    private let current = NSTextField(labelWithString: "")
    private let key = NSTextField(labelWithString: "")
    private let pointer = NSTextField(labelWithString: "")
    private let wheel = NSTextField(labelWithString: "")
    private var wheelSample: InputSample?
    private let hint = NSTextField(labelWithString: "")
    private let pause = NSButton()
    private let clear = NSButton()
    private let scroll = NSScrollView()
    // Flipped coordinates keep the newest five complete rows in the viewport
    // as the document grows. Independent lines prevent long names or flags
    // from wrapping over the actual routing decision.
    private final class HistoryList: NSView {
        override var isFlipped: Bool { true }
    }
    private let list = HistoryList()
    private var labels: [[NSTextField]] = []
    private var history = InspectionBuffer()
    private let session: InspectorSession
    private var reading = false
    private var resolving = false
    private struct Lookup: Hashable {
        let source: InputSample.Source
        let keyboard: Bool
    }
    private var origins: [Lookup: InputOrigin.Detail] = [:]
    private var english = false
    private var running: Bool { session.phase == .running }
    var webState: [String: Bool] { session.phase.webState }
    var enabled: Bool { session.phase != .closed }
    var needsListener: Bool { session.phase.needsListener }
    var changed: ((_ listenerChanged: Bool, _ stateChanged: Bool) -> Void)?
    var permitted: () -> Bool = { false }

    init(router: InputRouter) {
        self.router = router
        session = InspectorSession(router: router)
        super.init()
        session.tick = { [weak self] in self?.tick() }
        session.changed = { [weak self] previous in self?.phaseChanged(from: previous) }
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.isRestorable = false
        panel.sharingType = .none
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        let content = panel.contentView!
        for (view, y) in [(current, 432), (key, 407), (pointer, 387), (hint, 10)] {
            view.frame = NSRect(x: 14, y: y, width: view === current ? 330 : 532, height: 21)
            view.lineBreakMode = .byTruncatingTail
            view.font = .systemFont(ofSize: view === hint ? 11 : 13, weight: view === current ? .semibold : .regular)
            content.addSubview(view)
        }
        wheel.frame = NSRect(x: 14, y: 368, width: 532, height: 17)
        wheel.font = .systemFont(ofSize: 11)
        wheel.lineBreakMode = .byTruncatingTail
        content.addSubview(wheel)
        hint.textColor = .secondaryLabelColor
        for (button, x) in [(pause, 346), (clear, 448)] {
            button.frame = NSRect(x: x, y: 419, width: 99, height: 30)
            button.bezelStyle = .rounded
            button.target = self
            button.action = button === clear ? #selector(clearRows) : #selector(togglePause)
            content.addSubview(button)
        }
        scroll.frame = NSRect(x: 10, y: 39, width: 540, height: 326)
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = list
        content.addSubview(scroll)
        for index in 0..<20 {
            let row = (0..<3).map { line -> NSTextField in
                let label = NSTextField(labelWithString: "")
                label.frame = NSRect(x: 7, y: index * 64 + 3 + line * 19, width: 506, height: 19)
                label.font = .monospacedSystemFont(ofSize: 12, weight: line == 1 ? .medium : .regular)
                label.textColor = line == 0 ? .secondaryLabelColor : .labelColor
                label.lineBreakMode = line == 0 ? .byTruncatingTail : .byTruncatingMiddle
                list.addSubview(label)
                return label
            }
            labels.append(row)
        }
        panel.center()
    }

    func relocate() {
        guard enabled, let frame = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        var rect = panel.frame
        rect.origin.x = max(frame.minX, min(rect.minX, frame.maxX - rect.width))
        rect.origin.y = max(frame.minY, min(rect.minY, frame.maxY - rect.height))
        panel.setFrame(rect, display: true)
    }

    private var visible: Bool {
        panel.isVisible && !panel.isMiniaturized && panel.alphaValue > 0
            && panel.occlusionState.contains(.visible) && !NSApp.isHidden
    }

    func open() {
        guard !enabled else { return }
        session.open()
        relocate()
        panel.orderFrontRegardless()
        checkVisibility()
    }

    func close() {
        if enabled { panel.close() }
    }

    func windowWillClose(_ notification: Notification) { session.close() }

    func windowDidChangeOcclusionState(_ notification: Notification) { checkVisibility() }

    func suspend() { session.suspend() }

    func listenerUpdated(_ running: Bool) {
        guard needsListener else { return }
        checkVisibility(listener: running)
        if !running && session.phase == .interrupted { current.stringValue = L("监听未启动") }
    }

    private func checkVisibility(listener: Bool? = nil) {
        guard session.phase.needsWatch else { return }
        session.check(visible: visible, permitted: permitted(), listener: listener)
    }

    private func phaseChanged(from previous: InspectorSession.Phase) {
        let phase = session.phase
        reading = false
        resolving = false
        if !phase.needsWatch {
            eraseHistory()
        }
        if running && !history.active { history.reset(active: true) }
        if enabled { refreshLanguage() }
        // The host can synchronously report the listener result here.
        changed?(previous.needsListener != phase.needsListener, previous.webState != phase.webState)
    }

    func refreshLanguage() {
        english = AppText.selection.resolved() == .en
        panel.title = L("输入检测")
        pause.title = (running || session.phase.startingUp) ? (english ? "Pause" : "暂停") : (english ? "Resume" : "继续")
        clear.title = english ? "Clear" : "清空"
        hint.stringValue = english ? "≈ inferred from HID · PID verified by path · ANSI key positions · no input text"
            : "≈ 根据 HID 推断 · PID 按进程路径核对 · 仅显示 ANSI 键位，不读取输入文本"
        render()
    }

    @objc private func togglePause() {
        if session.phase == .paused || session.phase == .interrupted {
            session.resume(visible: visible, permitted: permitted())
        } else {
            checkVisibility()
            session.pause()
        }
    }

    @objc private func clearRows() {
        checkVisibility()
        session.resetBuffer()
        reading = false
        resolving = false
        eraseHistory()
    }

    private func eraseHistory() {
        origins.removeAll()
        history.reset(active: running)
        for row in labels { for label in row { label.stringValue = "" } }
        list.scroll(.zero)
        key.stringValue = ""
        pointer.stringValue = ""
        wheel.stringValue = ""
        wheelSample = nil
        current.stringValue = ""
        render()
    }

    private func tick() {
        checkVisibility()
        guard running, !reading else { return }
        reading = true
        let token = session.epoch
        router.readSamples(token) { [weak self] batch in
            guard let self, self.session.epoch == token, self.running else { return }
            self.reading = false
            self.checkVisibility()
            guard self.running, let batch else { self.suspend(); return }
            self.display(batch)
        }
    }

    private func display(_ batch: [InputSample]) {
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "—"
        if current.stringValue != app { current.stringValue = app }
        guard !batch.isEmpty else { return }
        for var sample in batch {
            if sample.type == .scrollWheel {
                sample.combineWheel(after: wheelSample)
                wheelSample = sample
                continue
            }
            history.append(sample)
            (sample.keyboard ? key : pointer).stringValue = sample.description(english)
        }
        render()
        resolveOrigins()
    }

    // Only source identifiers leave main. No events, key codes or history
    // are captured by the asynchronous resolver. Discard stale generations.
    private func resolveOrigins() {
        guard !resolving, running else { return }
        let all = history.rows + (wheelSample.map { [$0] } ?? [])
        let missing = Set(all.map { Lookup(source: $0.source, keyboard: $0.keyboard) })
            .filter { origins[$0] == nil }
        guard !missing.isEmpty else { return }
        let token = session.epoch
        resolving = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let found = missing.map { ($0, InputOrigin.resolve($0.source, keyboard: $0.keyboard)) }
            DispatchQueue.main.async {
                guard let self, self.session.epoch == token, self.running else { return }
                self.checkVisibility()
                guard self.running else { return }
                self.resolving = false
                if self.origins.count + found.count > 64 { self.origins.removeAll() }
                for (key, value) in found { self.origins[key] = value }
                self.render()
                self.resolveOrigins()
            }
        }
    }

    private func render() {
        if !enabled { return }
        if session.phase.startingUp {
            current.stringValue = english ? "Waiting for input…" : "正在等待输入监听…"
        } else if !running {
            current.stringValue = english ? "Paused · Resume when input is available" : "已暂停 · 输入可用后请手动继续"
        }
        list.frame.size = NSSize(width: 518, height: max(326, history.rows.count * 64))
        func source(_ sample: InputSample) -> String {
            let detail = origins[Lookup(source: sample.source, keyboard: sample.keyboard)]
            let product = detail?.product.map { " · " + $0.prefix(18) } ?? ""
            return (detail?.origin ?? .unknown).label(english) + product
        }
        if let sample = wheelSample {
            wheel.stringValue = (english ? "Wheel ×" : "滚轮 ×") + String(sample.count)
                + "  ·  " + source(sample) + "  ·  " + sample.app + "  ·  " + sample.decision.label(english)
        }
        for (index, sample) in history.rows.reversed().enumerated() {
            let app = sample.app.prefix(20)
            let outcome = sample.decision.label(english).components(separatedBy: .newlines).joined(separator: " ")
            let row = labels[index]
            row[0].stringValue = "\(app)  ·  \(source(sample))"
            row[1].stringValue = sample.description(english)
            row[2].stringValue = outcome
        }
    }
}
