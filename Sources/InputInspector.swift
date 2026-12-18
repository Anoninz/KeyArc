import AppKit
import Carbon
import IOKit.hid

struct RuleTrace: Equatable {
    let index: Int
    let name: String
    let output: String
    let isMedia: Bool

    init(index: Int, name: String?, output: RuleOutput) {
        self.index = index
        self.name = name ?? ""
        self.output = output.keyText ?? output.mediaName ?? ""
        isMedia = output.mediaName != nil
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
            return "#\(rule.index + 1) \(rule.name) ⇒ \(rule.output)" + (held ? " · " + Self.shared.label(english) : "")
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
    let recordedAt = ProcessInfo.processInfo.systemUptime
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

    // Only the lease-checked receiver constructs these, before Quartz injection.
    init(received type: CGEventType, code: Int, flags: CGEventFlags, app: String,
         autorepeat: Bool, decision: InputDecision) {
        self.type = type
        self.code = code
        self.flags = flags
        self.app = app
        self.autorepeat = autorepeat
        self.decision = decision
        source = Source(tag: SyntheticEvent.kvmTag, pid: 0, sender: 0)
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
}

enum InputOrigin {
    case local, injected, sharing, keyboard, mouse, trackpad, unknown

    static func classify(_ source: InputSample.Source, keyboard: Bool,
                         sharing: Bool, acceleration: String?) -> Self {
        if source.tag == SyntheticEvent.tag || source.tag == SyntheticEvent.receiverSyntheticTag { return .local }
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
    private(set) var wheel: InputSample?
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
            var combined = sample
            combined.count += last.count
            rows[rows.count - 1] = combined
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

    mutating func removeRecorded(atOrBefore cutoff: TimeInterval) -> Bool {
        let count = rows.count
        rows.removeAll { $0.recordedAt <= cutoff }
        if let wheel, wheel.recordedAt <= cutoff {
            self.wheel = nil
            return true
        }
        return rows.count != count
    }
}

// Main-thread history. One timer wakes for the oldest visible entry.
final class InspectorHistory {
    private static let lifetime: TimeInterval = 3
    private let now: () -> TimeInterval
    private var buffer = InspectionBuffer()
    private var running = false
    private var deadline: TimeInterval?
    private(set) var timer: Timer?
    private(set) var autoClear = false
    var expired: (() -> Void)?
    var rows: [InputSample] { buffer.rows }
    var wheel: InputSample? { buffer.wheel }

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    deinit { timer?.invalidate() }

    func setRunning(_ running: Bool) {
        self.running = running
        if running && !buffer.active { buffer.reset(active: true) }
        updateExpiry()
    }

    func setAutoClear(_ enabled: Bool) {
        autoClear = enabled
        updateExpiry()
    }

    func append(_ samples: [InputSample]) {
        guard running else { return }
        let time = now()
        let cutoff = time - Self.lifetime
        if autoClear { _ = buffer.removeRecorded(atOrBefore: cutoff) }
        for sample in samples where !autoClear || sample.recordedAt > cutoff {
            buffer.append(sample)
        }
        scheduleExpiry(at: time)
    }

    func clear() {
        cancelExpiry()
        buffer.reset(active: running)
    }

    private func cancelExpiry() {
        timer?.invalidate()
        timer = nil
        deadline = nil
    }

    private func updateExpiry() {
        guard running && autoClear else { cancelExpiry(); return }
        let time = now()
        let changed = buffer.removeRecorded(atOrBefore: time - Self.lifetime)
        scheduleExpiry(at: time)
        if changed { expired?() }
    }

    private func scheduleExpiry(at time: TimeInterval) {
        guard running && autoClear else { return }
        let oldest = (rows.map(\.recordedAt) + (wheel.map { [$0.recordedAt] } ?? [])).min()
        let next = oldest.map { $0 + Self.lifetime }
        guard next != deadline else { return }
        cancelExpiry()
        guard let next else { return }
        deadline = next
        let expiry = Timer(timeInterval: max(0, next - time), repeats: false) { [weak self] timer in
            guard let self, self.timer === timer else { return }
            self.cancelExpiry()
            self.updateExpiry()
        }
        timer = expiry
        RunLoop.main.add(expiry, forMode: .common)
    }
}

// Main-thread lifecycle. Opening a window, requesting a listener and actually
// observing input are separate steps.
final class InspectorSession {
    enum Phase {
        case closed, waitingForVisibility, starting, running, paused, permission, interrupted

        var startingUp: Bool { self == .waitingForVisibility || self == .starting }
        var webState: [String: Bool] {
            ["enabled": self != .closed, "running": self == .running, "starting": startingUp]
        }
        var needsListener: Bool { self == .starting || self == .running }
        var needsWatch: Bool { self != .closed && self != .interrupted }
    }

    private let router: InputRouter
    let history: InspectorHistory
    private(set) var phase = Phase.closed
    private var phaseBeforePermission = Phase.waitingForVisibility
    private(set) var epoch: UInt64 = 0
    private(set) var timer: Timer?
    var tick: (() -> Void)?
    var changed: ((Phase) -> Void)?

    init(router: InputRouter, history: InspectorHistory = InspectorHistory()) {
        self.router = router
        self.history = history
    }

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
        history.setRunning(next == .running)
        if next == .closed { history.clear() }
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

    func permissionLost() {
        guard phase != .closed && phase != .permission else { return }
        phaseBeforePermission = phase
        move(to: .permission)
    }

    func pause() {
        if phase.needsListener || phase == .waitingForVisibility { move(to: .paused) }
    }

    func resume(windowOpen: Bool, permitted: Bool) {
        guard phase == .paused || phase == .interrupted else { return }
        guard permitted else { permissionLost(); return }
        guard windowOpen else { return }
        move(to: .starting)
    }

    func check(windowOpen: Bool, occluded: Bool = false, permitted: Bool, listener: Bool? = nil) {
        guard phase.needsWatch else { return }
        guard permitted else { permissionLost(); return }
        switch phase {
        case .permission:
            let previous = phaseBeforePermission
            if previous == .paused || previous == .interrupted {
                move(to: previous)
            } else {
                move(to: .waitingForVisibility)
                check(windowOpen: windowOpen, occluded: occluded, permitted: true)
            }
        case .waitingForVisibility:
            // AppKit reports initial visibility asynchronously. Later occlusion
            // also happens in Mission Control, across Spaces, or behind a window.
            guard windowOpen && !occluded else { return }
            move(to: .starting)
        case .starting:
            // A short host refresh timeout is not a failed tap installation.
            // AppDelegate retries on the owner and reports the applied result.
            if router.stalled { suspend() }
            else if let listener { move(to: listener && router.healthy ? .running : .interrupted) }
        case .running:
            if listener == false || router.stalled || !router.inspecting(epoch) { suspend() }
        default: break
        }
    }

    func resetBuffer() {
        history.clear()
        guard phase == .running else { return }
        guard router.inspecting(epoch) else { suspend(); return }
        epoch = router.inspect(true)
    }
}

// All coordinates are in points, measured from the top left. The scroll
// document uses the same row geometry whether scroll bars are shown or not.
enum InspectorHUDLayout {
    static let frame = NSRect(x: 0, y: 0, width: 372, height: 440)
    static let title = NSRect(x: 14, y: 11, width: 141, height: 19)
    static let autoClear = NSRect(x: 177, y: 7, width: 87, height: 26)
    static let controls = [272, 302, 332].map { NSRect(x: $0, y: 7, width: 26, height: 26) }
    static let card = NSRect(x: 12, y: 40, width: 348, height: 156)
    static let app = NSRect(x: 22, y: 49, width: 196, height: 20)
    static let status = NSRect(x: 224, y: 49, width: 126, height: 20)
    static let icon = NSRect(x: 23, y: 77, width: 24, height: 24)
    static let headline = NSRect(x: 54, y: 74, width: 229, height: 30)
    static let edge = NSRect(x: 286, y: 81, width: 63, height: 18)
    static let raw = NSRect(x: 22, y: 106, width: 328, height: 16)
    static let modifiers = NSRect(x: 22, y: 122, width: 328, height: 16)
    static let source = NSRect(x: 22, y: 139, width: 328, height: 16)
    static let outcome = NSRect(x: 21, y: 161, width: 330, height: 26)
    static let recent = NSRect(x: 14, y: 202, width: 91, height: 17)
    static let wheel = NSRect(x: 200, y: 202, width: 158, height: 17)
    static let rowHeight: CGFloat = 38
    static let scroll = NSRect(x: 12, y: 222, width: 348, height: 5 * rowHeight)
    static let hint = NSRect(x: 14, y: 418, width: 344, height: 16)
    static let rowKey = NSRect(x: 3, y: 2, width: 149, height: 17)
    static let rowBadge = NSRect(x: 155, y: 2, width: 175, height: 17)
    static let rowSource = NSRect(x: 3, y: 19, width: 207, height: 15)
    static let rowApp = NSRect(x: 215, y: 19, width: 115, height: 15)

    static func documentSize(_ count: Int) -> NSSize {
        NSSize(width: 331, height: max(scroll.height, CGFloat(count) * rowHeight))
    }

    static func clamped(_ rect: NSRect, to screen: NSRect) -> NSRect {
        var result = rect
        result.origin.x = max(screen.minX, min(rect.minX, screen.maxX - rect.width))
        result.origin.y = min(screen.maxY - rect.height, max(rect.minY, screen.minY))
        return result
    }
}

// Derive labels only from the numeric sample and the router's actual decision.
// No keyboard layout translation, text input, event posting or device lookups.
struct InspectorHUDEntry {
    enum Tone { case neutral, green, amber, blue, red }
    let app: String
    let keyboard: Bool
    let headline: String
    let edge: String
    let raw: String
    let modifiers: String
    let source: String
    let badge: String
    let outcome: String
    let tone: Tone
    let rowKey: String
    let rowBadge: String
    let rowSource: String
    let category: String
    var wheelLabel: String { "\(headline) · \(category) · \(app) · \(badge)" }

    private static let symbols = [
        "ctrl": "⌃", "control": "⌃", "alt": "⌥", "option": "⌥", "shift": "⇧", "cmd": "⌘", "command": "⌘",
        "fn": "fn", "capslock": "⇪", "left": "←", "right": "→", "up": "↑", "down": "↓",
        "return": "↩", "tab": "⇥", "escape": "⎋", "delete": "⌫", "forwarddelete": "⌦",
        "pageup": "⇞", "pagedown": "⇟", "home": "↖", "end": "↘", "space": "Space",
    ]

    private static func symbol(_ token: String, english: Bool, sides: Bool = true) -> String {
        let key = token.lowercased()
        if let value = symbols[key] { return value }
        for prefix in ["left", "right"] where key.hasPrefix(prefix) {
            if let base = symbols[String(key.dropFirst(prefix.count))] {
                let side = prefix == "left" ? (english ? "L" : "左") : (english ? "R" : "右")
                return sides ? side + base : base
            }
        }
        return key.count == 1 || key.first == "f" ? key.uppercased() : token
    }

    static func oneLine(_ value: String) -> String {
        value.components(separatedBy: .newlines).joined(separator: " ").replacingOccurrences(of: "\t", with: " ")
    }

    init(_ sample: InputSample, detail: InputOrigin.Detail?, english: Bool) {
        app = Self.oneLine(sample.app)
        keyboard = sample.keyboard
        let origin = detail?.origin ?? .unknown
        let product = detail?.product.map { " · " + Self.oneLine($0) } ?? ""
        source = origin.label(english) + product
        switch origin {
        case .keyboard: category = english ? "Keyboard ≈" : "键盘 ≈"
        case .sharing: category = english ? "Screen Sharing · PID" : "屏幕共享 · PID"
        case .local: category = "KeyArc"
        case .injected: category = english ? "KVM injection" : "KVM 注入"
        default: category = origin.label(english)
        }
        rowSource = category + product
        let held = Modifiers.held(in: sample.flags)
        let names = ["ctrl", "alt", "shift", "cmd", "fn", "capslock"].flatMap { name in
            held.filter { Modifiers.matches($0, name) }.sorted()
        }
        let mods = names.map { Self.symbol($0, english: english) }.joined(separator: " ")
        modifiers = (english ? "Mods=" : "修饰键=") + (mods.isEmpty ? (english ? "none" : "无") : mods)
        let code = sample.code
        let key = keyboard ? KeyMap.position(code) : ""
        let direction: String
        switch sample.type {
        case .keyUp, .leftMouseUp, .rightMouseUp, .otherMouseUp: direction = "↑"
        case .flagsChanged:
            // A group flag alone cannot distinguish two simultaneously held sides.
            let name = key.lowercased()
            let group = name.hasPrefix("left") ? String(name.dropFirst(4))
                : name.hasPrefix("right") ? String(name.dropFirst(5)) : name
            if !["ctrl", "shift", "cmd", "alt", "fn"].contains(group) || (name != group && held.contains(group)) {
                direction = "⇅"
            } else {
                direction = held.contains { $0.lowercased() == name } ? "↓" : "↑"
            }
        case .scrollWheel: direction = ""
        default: direction = "↓"
        }
        switch direction {
        case "↓": edge = english ? "↓ Down" : "↓ 按下"
        case "↑": edge = english ? "↑ Up" : "↑ 抬起"
        case "⇅": edge = english ? "⇅ Flags" : "⇅ 变化"
        default: edge = ""
        }
        // macOS sets Fn on arrow events even without a physical Fn press.
        // Keep the original flag in the metadata.
        let arrow = keyboard && (123...126).contains(code)
        let chord = sample.type == .flagsChanged ? [] : names.filter { !arrow || $0 != "fn" }
            .map { Self.symbol($0, english: english, sides: false) }
        let repeats = sample.count > 1 ? " ×\(sample.count)" : ""
        let base: String
        var metadata: String
        if keyboard {
            base = Self.symbol(key, english: english)
            metadata = "keyCode=\(code)"
        } else if sample.type == .scrollWheel {
            base = english ? "Wheel" : "滚轮"
            metadata = "scrollWheel"
        } else {
            base = "Mouse Button \(code &+ 1)"
            metadata = "buttonNumber=\(code)"
            if (0...2).contains(code) {
                metadata += " · " + (english ? ["Left", "Right", "Middle"] : ["左键", "右键", "中键"])[code]
            }
        }
        raw = metadata + " · flags=0x" + String(sample.flags.rawValue, radix: 16)
        headline = (chord + [base]).joined(separator: " ") + repeats
        rowKey = direction + "  " + headline
        let status: (String, Tone)
        var action = sample.decision.label(english)
        var rowNumber = ""
        var shortAction = ""
        switch sample.decision {
        case .rule(let trace, let shared):
            let output = trace.isMedia ? (english ? trace.output : MediaKey.label(for: trace.output))
                : trace.output.components(separatedBy: "+").map { Self.symbol($0, english: english) }.joined(separator: " ")
            let name = trace.name.isEmpty ? "" : " " + trace.name
            action = "#\(trace.index + 1)\(name) ⇒ \(output)"
            if shared { action += " · " + InputDecision.shared.label(english) }
            let released = sample.type == .keyUp || sample.type == .otherMouseUp
            let label = released ? (english ? "Released" : "配对释放") : (english ? "Remapped" : "已改键")
            status = (label, shared ? .amber : released ? .blue : .green)
            rowNumber = "#\(trace.index + 1)  "
            shortAction = " ⇒ \(output)"
        case .gesture(let path, let target):
            status = target.isEmpty ? (english ? "No match" : "未命中", .neutral) : (english ? "Gesture" : "手势命中", .green)
            shortAction = " · " + path
        case .sharedGesture(let path, _):
            status = (english ? "Already held" : "目标已按住", .amber)
            shortAction = " · " + path
        case .pass:
            status = (english ? "Passed" : "已放行", .neutral)
            action = english ? "Original input passed through" : "原始输入已直接放行"
        case .excluded:
            status = (english ? "Excluded" : "已排除", .amber)
            action = english ? "App excluded · passed through" : "前台应用已排除 · 原样放行"
        case .submitted:
            status = (english ? "Remote" : "已远控", .blue)
        case .failed: status = (english ? "Rejected" : "提交失败", .red)
        case .unsupported: status = (english ? "Unsupported" : "不支持", .red)
        case .isolated: status = (english ? "Blocked" : "已拦截", .amber)
        case .cancelled: status = (english ? "Cancelled" : "已取消", .amber)
        case .shared: status = (english ? "Shared" : "共享目标", .amber)
        case .marked: status = (english ? "Skipped" : "已跳过", .neutral)
        case .recording: status = (english ? "Recorder" : "录制中", .blue)
        case .pending: status = (english ? "Pending" : "待切换", .blue)
        case .tracking: status = (english ? "Tracking" : "识别中", .blue)
        case .hotkey: status = (english ? "Shortcut" : "快捷键", .blue)
        case .scrollDeferred: status = (english ? "Queued" : "待处理", .blue)
        case .replay: status = (english ? "Replayed" : "回放", .neutral)
        case .reversed: status = (english ? "Reversed" : "已反转", .neutral)
        }
        (badge, tone) = status
        outcome = Self.oneLine(action)
        rowBadge = rowNumber + badge + shortAction
    }
}

struct InspectorHUDControls {
    let title: String
    let pauseSymbol: String
    let labels: [String]
    let paused: Bool
    let idle: String
    let prompt: String

    init(phase: InspectorSession.Phase, english: Bool) {
        title = english ? "KeyArc Input Inspector" : "KeyArc 输入检测"
        let permissionMissing = phase == .permission
        paused = phase == .paused || phase == .interrupted || permissionMissing
        pauseSymbol = paused ? "play.fill" : "pause.fill"
        labels = [paused ? (english ? "Resume" : "继续") : (english ? "Pause" : "暂停"),
                  english ? "Clear history" : "清空历史", english ? "Close" : "关闭"]
        if permissionMissing {
            idle = english ? "Permission required" : "缺少辅助功能权限"
            prompt = english ? "Allow Accessibility access in System Settings" : "请在系统设置中授予辅助功能权限"
        } else {
            idle = phase.startingUp ? (english ? "Starting…" : "正在启动…")
                : paused ? (english ? "Paused" : "已暂停") : (english ? "Ready" : "监听中")
            prompt = paused ? (english ? "Resume when input is available" : "输入可用后请手动继续")
                : (english ? "Press a key or click a mouse button" : "按下键盘按键或点击鼠标按钮")
        }
    }
}

private extension InspectorHUDEntry.Tone {
    var color: NSColor {
        switch self {
        case .neutral: return NSColor(srgbRed: 0.82, green: 0.86, blue: 0.91, alpha: 1)
        case .green: return NSColor(srgbRed: 0.53, green: 0.94, blue: 0.67, alpha: 1)
        case .amber: return NSColor(srgbRed: 1, green: 0.84, blue: 0.42, alpha: 1)
        case .blue: return NSColor(srgbRed: 0.49, green: 0.83, blue: 0.99, alpha: 1)
        case .red: return NSColor(srgbRed: 1, green: 0.61, blue: 0.61, alpha: 1)
        }
    }
}

// The view has no panel, tap or device dependencies. It can render a snapshot
// of fictional rows in isolation. Only the controller owns the event buffer.
final class InspectorHUDView: NSVisualEffectView {
    private typealias Layout = InspectorHUDLayout
    private typealias Tone = InspectorHUDEntry.Tone
    private static let muted = NSColor(srgbRed: 0.70, green: 0.75, blue: 0.82, alpha: 1)
    private static let light = NSColor.white.withAlphaComponent(0.065)
    private final class Document: NSView {
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
    }
    private final class Button: NSButton {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override var needsPanelToBecomeKey: Bool { false }
    }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let hit = super.hitTest(point) else { return nil }
        // Text and decorative layers shouldn't eat drags on an inactive panel.
        if hit === scroll || hit.isDescendant(of: scroll) { return hit }
        for button in [pause, clear, closeButton, autoClear] where hit === button || hit.isDescendant(of: button) {
            return button
        }
        return self
    }

    private static func label(_ frame: NSRect, _ size: CGFloat, _ weight: NSFont.Weight = .regular,
                              _ color: NSColor = .white, mono: Bool = false) -> NSTextField {
        let field = NSTextField(labelWithString: "")
        field.frame = frame
        field.font = mono ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        field.textColor = color
        field.maximumNumberOfLines = 1
        field.lineBreakMode = .byTruncatingTail
        return field
    }

    private static func tint(_ view: NSView, _ color: NSColor, radius: CGFloat = 0) {
        view.wantsLayer = true
        view.layer?.backgroundColor = color.cgColor
        view.layer?.cornerRadius = radius
        view.layer?.masksToBounds = true
    }

    private final class Pill: NSView {
        let slot: NSRect
        let text: NSTextField
        init(_ slot: NSRect, size: CGFloat = 11) {
            self.slot = slot
            text = InspectorHUDView.label(.zero, size, .semibold)
            super.init(frame: slot)
            text.alignment = .center
            text.lineBreakMode = .byTruncatingMiddle
            addSubview(text)
        }
        required init?(coder: NSCoder) { nil }

        func show(_ value: String, _ tone: Tone, right: Bool = true) {
            isHidden = value.isEmpty
            text.stringValue = value
            guard !value.isEmpty else { return }
            text.textColor = tone.color
            let fit = text.intrinsicContentSize
            let width = min(slot.width, ceil(fit.width) + 18)
            frame = NSRect(x: right ? slot.maxX - width : slot.minX, y: slot.minY, width: width, height: slot.height)
            text.frame = NSRect(x: 5, y: floor((slot.height - fit.height) / 2), width: width - 10, height: fit.height)
            InspectorHUDView.tint(self, tone.color.withAlphaComponent(tone == .neutral ? 0.10 : 0.15), radius: slot.height / 2)
        }
    }

    private final class Row: NSView {
        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override var needsPanelToBecomeKey: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        private let select: () -> Void
        private var selectable = false
        let key = label(Layout.rowKey, 12, .semibold)
        let badge = Pill(Layout.rowBadge, size: 10.5)
        let origin = label(Layout.rowSource, 10.5, .regular, muted)
        let app = label(Layout.rowApp, 10.5, .medium, muted)
        let line = NSView(frame: NSRect(x: 3, y: Layout.rowHeight - 1, width: 327, height: 1))

        init(index: Int, select: @escaping () -> Void) {
            self.select = select
            super.init(frame: NSRect(x: 0, y: CGFloat(index) * Layout.rowHeight,
                                     width: Layout.documentSize(0).width, height: Layout.rowHeight))
            key.lineBreakMode = .byTruncatingMiddle
            app.alignment = .right
            tint(line, light)
            for view in [key, badge, origin, app, line] { addSubview(view) }
        }

        required init?(coder: NSCoder) { nil }

        override func hitTest(_ point: NSPoint) -> NSView? {
            selectable && super.hitTest(point) != nil ? self : nil
        }

        override func mouseDown(with event: NSEvent) {
            if selectable { select() }
        }

        func show(_ entry: InspectorHUDEntry?, selectable: Bool, selected: Bool) {
            isHidden = entry == nil
            self.selectable = selectable && entry != nil
            tint(self, selected ? Tone.blue.color.withAlphaComponent(0.26) : .clear, radius: 6)
            layer?.borderWidth = selected ? 1 : 0
            layer?.borderColor = Tone.blue.color.withAlphaComponent(0.8).cgColor
            key.stringValue = entry?.rowKey ?? ""
            badge.show(entry?.rowBadge ?? "", entry?.tone ?? .neutral)
            origin.stringValue = entry?.rowSource ?? ""
            app.stringValue = entry?.app ?? ""
            line.isHidden = entry == nil
        }
    }

    let pause: NSButton = Button()
    let clear: NSButton = Button()
    let closeButton: NSButton = Button()
    let autoClear: NSButton = Button()
    private let title = label(Layout.title, 12.5, .semibold)
    private let app = Pill(Layout.app)
    private let status = Pill(Layout.status)
    private let icon = NSImageView(frame: Layout.icon)
    private let headline = label(Layout.headline, 22, .bold)
    private let edge = label(Layout.edge, 12, .medium, Tone.neutral.color)
    private let raw = label(Layout.raw, 11.5, .regular, Tone.neutral.color, mono: true)
    private let mods = label(Layout.modifiers, 11.5, .regular, Tone.neutral.color, mono: true)
    private let source = label(Layout.source, 11.5, .regular, muted)
    private let outcome = label(Layout.outcome.insetBy(dx: 8, dy: 4), 12, .medium)
    private let recent = label(Layout.recent, 11.5, .semibold, muted)
    private let wheel = label(Layout.wheel.insetBy(dx: 5, dy: 1), 10.5, .medium)
    private let wheelBackground = NSView(frame: Layout.wheel)
    private let hint = label(Layout.hint, 10.5, .regular, muted)
    private let scroll = NSScrollView(frame: Layout.scroll)
    private let list = Document()
    private var rows: [Row] = []
    private var selectedRow: Int?
    private var visibleEntries: [InspectorHUDEntry] = []
    private var frontmostApp = ""

    #if KVM_TESTS
    var testCard: [String] {
        [app.text.stringValue, headline.stringValue, edge.stringValue, raw.stringValue,
         mods.stringValue, source.stringValue, outcome.stringValue, status.text.stringValue]
    }
    func testRow(_ index: Int) -> NSView { rows[index] }
    #endif

    init() {
        super.init(frame: Layout.frame)
        appearance = NSAppearance(named: .darkAqua)
        material = .hudWindow
        blendingMode = .behindWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(srgbRed: 0.58, green: 0.64, blue: 0.72, alpha: 0.28).cgColor
        let shade = NSView(frame: bounds)
        Self.tint(shade, NSColor(srgbRed: 0.09, green: 0.105, blue: 0.135, alpha: 0.62))
        let card = NSView(frame: Layout.card)
        Self.tint(card, Self.light, radius: 9)
        let result = NSView(frame: Layout.outcome)
        Self.tint(result, Self.light, radius: 7)
        Self.tint(wheelBackground, Self.light, radius: 8)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.contentTintColor = Tone.blue.color
        edge.alignment = .right
        headline.lineBreakMode = .byTruncatingMiddle
        outcome.lineBreakMode = .byTruncatingMiddle
        wheel.alignment = .center
        wheel.lineBreakMode = .byTruncatingMiddle
        hint.alignment = .center
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.automaticallyAdjustsContentInsets = false
        list.frame.size = Layout.documentSize(0)
        scroll.documentView = list
        rows = (0..<20).map { index in Row(index: index) { [weak self] in self?.selectRow(index) } }
        rows.forEach { list.addSubview($0) }
        for view in [shade, card, result, wheelBackground, title, app, status, icon, headline, edge,
                     raw, mods, source, outcome, recent, wheel, scroll, hint] { addSubview(view) }
        for (button, rect) in zip([pause, clear, closeButton], Layout.controls) {
            button.frame = rect
            button.isBordered = false
            button.setButtonType(.momentaryChange)
            button.imagePosition = .imageOnly
            button.refusesFirstResponder = true
            button.contentTintColor = .white
            Self.tint(button, Self.light, radius: 13)
            addSubview(button)
        }
        autoClear.frame = Layout.autoClear
        autoClear.setButtonType(.switch)
        autoClear.controlSize = .small
        autoClear.font = .systemFont(ofSize: 11)
        autoClear.refusesFirstResponder = true
        addSubview(autoClear)
    }

    required init?(coder: NSCoder) { nil }

    func configure(phase: InspectorSession.Phase, english: Bool) {
        let controls = InspectorHUDControls(phase: phase, english: english)
        title.font = .systemFont(ofSize: english ? 11.5 : 12.5, weight: .semibold)
        title.stringValue = controls.title
        let symbols = [controls.pauseSymbol, "trash", "xmark"]
        for (index, button) in [pause, clear, closeButton].enumerated() {
            let symbol = symbols[index], text = controls.labels[index]
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: text)?
                .withSymbolConfiguration(.init(pointSize: 12, weight: .semibold))
            button.toolTip = text
            button.setAccessibilityLabel(text)
        }
        autoClear.title = english ? "Auto-clear" : "自动清除"
        autoClear.toolTip = english ? "Remove events after 3 seconds" : "输入事件在 3 秒后移除"
        hint.stringValue = english ? "≈ HID inference · PID path · ANSI positions · No input text"
            : "≈ HID 推断 · PID 路径核对 · ANSI 键位 · 不读取输入文本"
    }

    func showApp(_ value: String) {
        frontmostApp = InspectorHUDEntry.oneLine(value)
        if selectedRow == nil { renderApp(frontmostApp) }
    }

    private func renderApp(_ value: String) {
        if app.text.stringValue != value { app.show(value, .neutral, right: false) }
    }

    private func selectRow(_ index: Int) {
        selectedRow = index
        showEntries(phase: .paused, english: english)
    }

    private var english = false

    func show(_ entries: [InspectorHUDEntry], wheelSample: InspectorHUDEntry?,
              phase: InspectorSession.Phase, english: Bool) {
        visibleEntries = phase == .closed ? [] : entries
        self.english = english
        if phase != .paused || selectedRow.map({ !visibleEntries.indices.contains($0) }) == true {
            selectedRow = nil
        }
        showEntries(phase: phase, english: english)
        wheelBackground.isHidden = wheelSample == nil || phase == .closed
        wheel.stringValue = wheelBackground.isHidden ? "" : wheelSample?.wheelLabel ?? ""
        wheel.textColor = wheelSample?.tone.color ?? .white
    }

    private func showEntries(phase: InspectorSession.Phase, english: Bool) {
        let selection = selectedRow.map { visibleEntries[$0] }
        let latest = selection ?? visibleEntries.first
        let controls = InspectorHUDControls(phase: phase, english: english)
        let paused = controls.paused
        let permissionMissing = phase == .permission
        renderApp(selection?.app ?? frontmostApp)
        if permissionMissing {
            status.show(controls.idle, .red)
        } else {
            status.show(latest?.badge ?? controls.idle, latest?.tone ?? (paused ? .amber : .blue))
        }
        icon.image = NSImage(systemSymbolName: latest?.keyboard == false ? "computermouse.fill" : "keyboard",
                             accessibilityDescription: nil)
        icon.frame = Layout.icon.offsetBy(dx: 0, dy: latest == nil ? 22 : 0)
        headline.frame = Layout.headline.offsetBy(dx: 0, dy: latest == nil ? 22 : 0)
        headline.stringValue = latest?.headline ?? (paused ? (english ? "Input paused" : "检测已暂停")
            : (english ? "Waiting for input" : "等待输入"))
        let width = headline.frame.width
        headline.font = .systemFont(ofSize: 22, weight: .bold)
        if headline.intrinsicContentSize.width > width {
            headline.font = .systemFont(ofSize: max(15, floor(22 * width / headline.intrinsicContentSize.width)), weight: .bold)
        }
        edge.stringValue = latest?.edge ?? ""
        raw.stringValue = latest?.raw ?? ""
        mods.stringValue = latest?.modifiers ?? ""
        source.stringValue = latest?.source ?? ""
        outcome.stringValue = latest?.outcome ?? controls.prompt
        outcome.textColor = latest?.tone.color ?? Tone.neutral.color
        recent.stringValue = (paused ? (english ? "Paused" : "已暂停") : (english ? "Recent" : "最近输入")) + "  \(visibleEntries.count)/20"
        list.frame.size = Layout.documentSize(visibleEntries.count)
        for (index, row) in rows.enumerated() {
            let entry = visibleEntries.indices.contains(index) ? visibleEntries[index] : nil
            row.show(entry, selectable: phase == .paused, selected: index == selectedRow)
        }
        if visibleEntries.isEmpty { list.scroll(.zero) }
    }

    func showFailure() { outcome.stringValue = L("监听未启动") }
}

final class InputInspector: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    private let panel = Panel(contentRect: InspectorHUDLayout.frame, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: true)
    private let hud = InspectorHUDView()
    private let router: InputRouter
    private let session: InspectorSession
    private var history: InspectorHistory { session.history }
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

    #if KVM_TESTS
    var testHUD: InspectorHUDView { hud }
    var testSession: InspectorSession { session }
    var testAutoClearEnabled: Bool { history.autoClear }
    #endif

    init(router: InputRouter) {
        self.router = router
        session = InspectorSession(router: router)
        super.init()
        session.tick = { [weak self] in self?.tick() }
        session.changed = { [weak self] previous in self?.phaseChanged(from: previous) }
        history.expired = { [weak self] in self?.render() }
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
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = hud
        for button in [hud.pause, hud.clear, hud.closeButton, hud.autoClear] { button.target = self }
        hud.pause.action = #selector(togglePause)
        hud.clear.action = #selector(clearRows)
        hud.closeButton.action = #selector(close)
        hud.autoClear.action = #selector(toggleAutoClear)
        panel.center()
    }

    func relocate() {
        guard enabled, let frame = (panel.screen ?? NSScreen.main)?.visibleFrame else { return }
        panel.setFrame(InspectorHUDLayout.clamped(panel.frame, to: frame), display: true)
    }

    private var windowOpen: Bool {
        panel.isVisible && !panel.isMiniaturized && panel.alphaValue > 0 && !NSApp.isHidden
    }

    func open() {
        guard !enabled else { return }
        session.open()
        relocate()
        panel.orderFrontRegardless()
        checkVisibility()
    }

    @objc func close() {
        guard enabled else { return }
        session.close()
        panel.close()
    }

    func windowWillClose(_ notification: Notification) { session.close() }

    func windowDidChangeOcclusionState(_ notification: Notification) { checkVisibility() }

    func suspend() { session.suspend() }

    func permissionLost() { session.permissionLost() }

    func listenerUpdated(_ running: Bool) {
        guard needsListener else { return }
        checkVisibility(listener: running)
        if !running && session.phase == .interrupted { hud.showFailure() }
    }

    private func checkVisibility(listener: Bool? = nil) {
        guard session.phase.needsWatch else { return }
        session.check(windowOpen: windowOpen, occluded: !panel.occlusionState.contains(.visible),
                      permitted: permitted(), listener: listener)
    }

    private func phaseChanged(from previous: InspectorSession.Phase) {
        let phase = session.phase
        reading = false
        resolving = false
        if enabled { refreshLanguage() }
        else {
            clearDetails()
            render()
        }
        // The host can synchronously report the listener result here.
        changed?(previous.needsListener != phase.needsListener, previous.webState != phase.webState)
    }

    func refreshLanguage() {
        english = AppText.selection.resolved() == .en
        panel.title = L("输入检测")
        hud.configure(phase: session.phase, english: english)
        render()
    }

    @objc private func togglePause() {
        if session.phase == .permission {
            checkVisibility()
        } else if session.phase == .paused || session.phase == .interrupted {
            session.resume(windowOpen: windowOpen, permitted: permitted())
        } else {
            checkVisibility()
            session.pause()
        }
    }

    @objc private func toggleAutoClear() {
        checkVisibility()
        history.setAutoClear(hud.autoClear.state == .on)
    }

    @objc private func clearRows() {
        checkVisibility()
        session.resetBuffer()
        reading = false
        resolving = false
        clearDetails()
        render()
    }

    private func clearDetails() {
        origins.removeAll()
        hud.showApp("")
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
            guard self.running else { return }
            guard let batch else { self.suspend(); return }
            self.display(batch)
        }
    }

    private func display(_ batch: [InputSample]) {
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "—"
        hud.showApp(app)
        guard !batch.isEmpty else { return }
        history.append(batch)
        render()
        resolveOrigins()
    }

    // Only source identifiers leave main. No events, key codes or history
    // are captured by the asynchronous resolver. Discard stale generations.
    private func resolveOrigins() {
        guard !resolving, running else { return }
        let all = history.rows + (history.wheel.map { [$0] } ?? [])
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
        func entry(_ sample: InputSample) -> InspectorHUDEntry {
            let lookup = Lookup(source: sample.source, keyboard: sample.keyboard)
            return InspectorHUDEntry(sample, detail: origins[lookup], english: english)
        }
        hud.show(history.rows.reversed().map(entry), wheelSample: history.wheel.map(entry),
                 phase: session.phase, english: english)
    }
}
