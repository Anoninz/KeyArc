import AppKit
import ApplicationServices
import Carbon
import Foundation
import IOKit
import Network
import Darwin
import Synchronization
import SystemConfiguration

enum UniversalControl {
    static func matches(_ transport: String?) -> Bool { transport == "UniversalControl" }

    // Read registry properties only. Never open HID devices or monitor input.
    static func active() -> Bool {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOHIDDevice"), &iterator) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        while true {
            let device = IOIteratorNext(iterator)
            guard device != 0 else { return false }
            defer { IOObjectRelease(device) }
            let value = IORegistryEntryCreateCFProperty(device, kIOHIDTransportKey as CFString, kCFAllocatorDefault, 0)
            if matches(value?.takeRetainedValue() as? String) { return true }
        }
    }

    static func isMac(_ record: [String: Any]) -> Bool {
        if let platform = record["platform"] as? String { return platform == "macos" }
        let name = (record["displayName"] ?? record["name"]) as? String ?? ""
        return name.range(of: #"(?i)\b(i?mac(book|mini|pro|studio)?|macos)\b"#, options: .regularExpression) != nil
    }
}

// Mac-only preferences. Keep them out of the strict versioned kvm.json schema.
struct WindowsPointerPreferences {
    let defaults: UserDefaults
    private let key = "kvmWindowsPointerPercentByUUID"

    private static func validPercent(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let percent = Int(exactly: number.doubleValue), (10...400).contains(percent) else { return nil }
        return percent
    }

    var values: [String: Int] {
        (defaults.dictionary(forKey: key) ?? [:]).compactMapValues(Self.validPercent)
    }

    func remove(_ id: UUID) {
        var next = values
        if next.removeValue(forKey: id.uuidString.lowercased()) != nil { defaults.set(next, forKey: key) }
    }

    func save(_ patch: [String: Any], revision: UInt64, config: [String: Any],
              trusted: [String: [String: Any]], states: [String: [String: Any]]) -> String? {
        guard revision == config["revision"] as? UInt64 else { return "设置已变化，请刷新后重试" }
        guard patch.count == 1, let pointer = patch["windowsPointer"] as? [String: Any],
              pointer.count == 2, let id = pointer["id"] as? String, UUID(uuidString: id) != nil,
              let percent = Self.validPercent(pointer["percent"]) else { return "请求参数无效" }
        guard let role = config["role"] as? String, ["controller", "both"].contains(role),
              SharingMenu.deviceEnabled(trusted[id]),
              states[id]?["session"] as? String == "ready",
              states[id]?["platform"] as? String == "windows" else { return "设备离线、忙碌或设置已变化" }
        var next = values
        next[id.lowercased()] = percent == 100 ? nil : percent
        defaults.set(next, forKey: key)
        return nil
    }
}

final class KVMController {
    private let pointerPreferences = WindowsPointerPreferences(defaults: .standard)
    private var universalControlActive = false
    private var nextHIDCheck: UInt64 = 0
    private var knownMacs = Set<String>()
    private var returnOverlay: KVMEdgeOverlay? // main thread
    private let cueToken = Atomic<UInt64>(0)
    private var showingReturnCue = false
    // Main-thread AppKit callbacks. Never wait for the control queue here.
    func consumeCaptureReopen() -> Bool { captureWindow.consumeReopen() }
    func setCaptureEditor(_ editor: NSWindow?, restored: @escaping () -> Void = {}) {
        captureWindow.setEditor(editor, restored: restored)
    }
    func backgrounded() { captureWindow.restoreEditorIfPossible() }
    func frontmostChanged(_ app: NSRunningApplication) { captureWindow.frontmostChanged(app) }
    func returnLateActivation() { captureWindow.returnLateActivation() }

    static let defaultEmergency = InputRouter.Hotkey(mods: ["control", "option", "command"], hid: 0x2c)

    private struct Settings: Decodable {
        struct Keys: Decodable {
            enum CodingKeys: String, CodingKey { case emergency = "return", targets = "switch" }
            let emergency: InputRouter.Hotkey
            let targets: [String: InputRouter.Hotkey]
        }
        struct Device: Decodable {
            let alias: String
            let manualEndpoints: [String]
        }
        var role = "controller"
        var preferredReceiveDisplayId: String?
        var topology: KVMTopology.Layout?
        var controls: Bool { role != "receiver" }
        var receives: Bool { role != "controller" }
        var edge = KVMEdgePressure.Settings()
        var hotkeys = Keys(emergency: KVMController.defaultEmergency, targets: [:])
        var devices: [String: Device] = [:]
        var listenPort: UInt16 = 47823
    }

    private struct Capture {
        let lease: InputRouter.Lease
        let actionID: UInt64
        let token: UInt64
        let switchID: UInt64?
        let afterRequest: UInt64
        let deadline: UInt64
        let target: String
        let entry: CGPoint
        let seam: KVMTopology.Seam?
    }

    private struct Pending {
        let request: KVMIPC.Request
        let connection: KVMIPC.Connection
        let reply: ([String: Any]) -> Void
        let deadline: UInt64
        let targetPeer: String?
        var coreSucceeded = false
    }

    struct Prompt: Decodable {
        let id: UUID
        let peerName: String
        let address: String?
        let peerFingerprint: String
        let localFingerprint: String
        let incoming: Bool

        func details(localize: (String) -> String = L) -> String {
            // Translate the template first. Insert the untrusted display name
            // last so placeholders in it cannot alter the fingerprint lines.
            let identity = localize("{0}（{1}） · 对方指纹 {2} · 本机指纹 {3}")
                .replacingOccurrences(of: " · ", with: "\n")
                .replacingOccurrences(of: "{3}", with: localFingerprint)
                .replacingOccurrences(of: "{2}", with: peerFingerprint)
                .replacingOccurrences(of: "{1}", with: address ?? "—")
                .replacingOccurrences(of: "{0}", with: peerName)
            return identity + "\n\n" + localize("确认指纹并信任设备后，控制方向随双方当前角色和开关变化。")
        }
    }

    private let router: InputRouter
    private let queue = DispatchQueue(label: "local.keyarc.kvm.control", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private let path = NWPathMonitor()
    private let displayGeneration = Atomic<UInt32>(1)
    private let revocation = Atomic<UInt64>(0)
    private let emergencyCode = Atomic<Int32>(-1)
    private let injector: MacInputInjector
    private var preparedListener: UInt64?
    private let cursor: CursorCoordinator
    private lazy var hotkey = KVMHotKey { [weak self] in self?.emergencyReturn() }
    // WebView state is asynchronous. Serialize the final recording grant
    // against receiver ownership without waiting on either the tap or main.
    final class ReceiverGate {
        private let owner = Atomic<UInt8>(0)
        var recording: Bool { owner.load(ordering: .acquiring) == 1 }
        var receiving: Bool { owner.load(ordering: .acquiring) == 2 }

        private func claim(_ value: UInt8) -> Bool {
            let old = owner.compareExchange(expected: 0, desired: value, ordering: .acquiringAndReleasing)
            return old.exchanged || old.original == value
        }
        func record() -> Bool { claim(1) }
        func receive() -> Bool { claim(2) }
        func endRecording() { _ = owner.compareExchange(expected: 1, desired: 0, ordering: .acquiringAndReleasing) }
        func endReceiving() { _ = owner.compareExchange(expected: 2, desired: 0, ordering: .acquiringAndReleasing) }
    }
    private let receiverGate = ReceiverGate()
    var receivingInput: Bool { receiverGate.receiving || router.receiverReleasePending }
    private var receiverMedia: [Int: MacInputInjector.MediaPair] = [:]
    private var registeredKey: InputRouter.Hotkey?
    private lazy var captureWindow = CaptureWindow()
    private var ipc: KVMIPC.Server?
    private var displayCallbackInstalled = false
    private var observedPath = false
    private var handle: OpaquePointer?
    private var timer: DispatchSourceTimer?
    private var capture: Capture?
    private var requestedSwitch: (intent: InputRouter.SwitchIntent, revocation: UInt64)?
    private var sequence: UInt64 = 0
    private var topology = KVMTopology(displays: [], side: .right, corners: 24)
    private var topologyGeneration: UInt32 = 0
    private var displayNames: [CGDirectDisplayID: String] = [:]
    private var backingScales: [CGDirectDisplayID: CGFloat] = [:]
    private var displayPixelSizes: [CGDirectDisplayID: CGSize] = [:]
    private var topologyRefreshAt: UInt64 = 0
    private var advertisedGeneration: UInt32 = 0
    private var lastReady = false
    private var lastReceiveReady = false
    private var enabled = false
    private var inactive = Set<String>()
    private var stopping = false
    private var nextStatus: UInt64 = 0
    private var nextView: UInt64 = 0
    private var nextReadiness: UInt64 = 0
    private var retryRestore: UInt64 = 0
    private var snapshot: [String: Any] = [:]
    private var devices: [String: Any] = [:]
    private var devicesRequest: UInt64 = 0
    private var settings = Settings()
    private var lastError: String?
    private var identityError: String?
    private var localReturnAt: UInt64 = 0
    private var panel: (id: UUID, window: NSWindow)?
    private var acquiringAction: KeyArcKvmAction?
    // A may still own the cursor while B is refused before Acquire. Keep
    // request diagnostics independent of A's release and late callbacks.
    private final class SwitchReport {
        let start = KVMIPC.now()
        var fields: [String: Any]
        private var restoredBeforeAckResult = false
        init(source: String, target: String, readiness: [String: Any]) {
            fields = ["source": source, "target": target, "activation": "notRequested",
                      "active": NSNull(), "key": NSNull(), "elapsedMs": 0, "rollback": "notNeeded",
                      "readinessChange": readiness, "result": "requested"]
        }

        func reject(_ reason: String) {
            fields["reason"] = reason
            fields["result"] = "rejected"
            fields["elapsedMs"] = KVMIPC.now() &- start
        }

        func restored(waitingForCore: Bool) {
            guard fields["reason"] == nil else { return }
            let reason = fields["endReason"] as? String
            // Rust can enqueue Restore before the command result. Only this
            // provisional cancellation can be refined by a later core error.
            restoredBeforeAckResult = waitingForCore && reason == nil && fields["result"] as? String == "awaitingAck"
            fields["result"] = reason ?? "cancelled"
            if let reason, reason != "cancelled" { fields["reason"] = reason }
            fields["elapsedMs"] = KVMIPC.now() &- start
        }

        func completed(_ result: String) {
            fields["coreResult"] = result
            let phase = fields["result"] as? String
            if phase == "awaitingAck" || restoredBeforeAckResult {
                restoredBeforeAckResult = false
                if result != "ok", result != "cancelled", fields["reason"] == nil, fields["endReason"] == nil {
                    reject(result)
                }
                return
            }
            guard phase == "requested" else { return }
            if result == "ok" || result == "cancelled" {
                fields["result"] = result
                fields["elapsedMs"] = KVMIPC.now() &- start
            } else {
                reject(result)
            }
        }
    }
    private var latestSwitch: SwitchReport?
    private var submittedSwitch: SwitchReport?
    private var captureReport: SwitchReport?
    private var attempt: [String: Any] {
        get { captureReport?.fields ?? [:] }
        set { captureReport?.fields = newValue }
    }
    private var retryTarget: String? {
        guard latestSwitch?.fields["reason"] != nil else { return nil }
        return latestSwitch?.fields["target"] as? String
    }
    private var readinessChange: [String: Any] = [:]

    @discardableResult
    private func beginSwitch(source: String, target: String) -> SwitchReport {
        let report = SwitchReport(source: source, target: target, readiness: readinessChange)
        latestSwitch = report
        return report
    }
    private var pending: [UInt64: Pending] = [:]
    private var replies: [String: (request: KVMIPC.Request, value: [String: Any], until: UInt64)] = [:]
    private let onEnabled: (Bool) -> Void

    static let editorActions: Set<String> = [
        "kvm.state", "kvm.enable", "kvm.disable", "kvm.pair", "kvm.allow", "kvm.deny",
        "kvm.forget", "kvm.switch", "kvm.return", "kvm.saveSettings", "kvm.saveLayout", "kvm.doctor",
        "kvm.recheck", "kvm.setDeviceEnabled",
    ]

    var onViewState: ([String: Any]) -> Void = { _ in }
    var showPairInEditor: () -> Bool = { false }
    private var editorConfig: [String: Any] = [:]
    private var editorPair: [String: Any]?
    private var lastViewData: Data?
    private var editorRequests: [UInt64: (String?) -> Void] = [:]
    private var configRequests: [UInt64: (String?) -> Void] = [:]

    struct DeviceChange {
        let peer: String
        let enabled: Bool
        var request: [String: Any] { ["cmd": "set_device_enabled", "peer": peer, "enabled": enabled] }

        init?(_ body: [String: Any]) {
            guard let target = body["target"] as? String, let id = UUID(uuidString: target),
                  let value = body["enabled"] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
            peer = id.uuidString.lowercased()
            enabled = value.boolValue
        }
    }

    func editorRequest(_ body: [String: Any], source: String = "editor", reply: @escaping (String?) -> Void) {
        guard let action = body["action"] as? String, Self.editorActions.contains(action) else {
            reply("无法识别此操作。")
            return
        }
        let callback: (String?) -> Void = { error in DispatchQueue.main.async { reply(error) } }
        queue.async { [self] in
            guard handle != nil else {
                if action == "kvm.switch", let target = body["target"] as? String {
                    beginSwitch(source: source, target: target).reject("coreUnavailable")
                    publishKVM()
                }
                callback(["kvm.state", "kvm.doctor", "kvm.recheck"].contains(action) ? nil : "设备共享不可用")
                return
            }
            let command = String(action.dropFirst(4))
            switch command {
            case "state", "doctor":
                publishKVM()
                callback(nil)
            case "recheck":
                updateReadiness()
                publishKVM()
                callback(nil)
            case "enable", "disable", "pair", "switch", "return":
                let target = (body["target"] as? String).map { ["target": $0] } ?? [:]
                let request = KVMIPC.Request(v: 1, id: UUID().uuidString, cmd: command, args: target)
                guard request.valid else { callback("请求参数无效"); return }
                let connection = KVMIPC.Connection(deadline: KVMIPC.now() + (command == "pair" ? 65_000 : (command == "switch" ? 3500 : 2_000)))
                self.command(request, connection: connection, source: source) { response in
                    self.publishKVM()
                    callback(Self.editorError(response))
                }
            case "allow", "deny":
                guard let rawID = body["pairId"] as? String, let id = UUID(uuidString: rawID),
                      let current = editorPair?["id"] as? String, UUID(uuidString: current) == id,
                      editorPair?["incoming"] as? Bool == true else {
                    callback("配对请求已结束")
                    return
                }
                submitEditor(["cmd": "approve", "id": id.uuidString, "allow": command == "allow"], callback)
            case "setDeviceEnabled":
                guard let change = DeviceChange(body) else { callback("请求参数无效"); return }
                guard trusted[change.peer] != nil else { callback("设备未授权或配对被拒绝"); return }
                let commandID = sequence &+ 1
                let submitted = submitEditor(change.request) { [weak self] error in
                    guard let self else { return }
                    self.devicesAt = 0
                    let current = self.trusted[change.peer]
                    let confirmed = self.devicesRequest > commandID && current != nil
                        && SharingMenu.deviceEnabled(current) == change.enabled
                    callback(error ?? (confirmed ? nil : "设置已变化，请刷新后重试"))
                }
                if let submitted, !change.enabled { suppressDevice(change.peer, request: submitted) }
            case "forget":
                guard let target = body["target"] as? String, let id = UUID(uuidString: target) else {
                    callback("请求参数无效")
                    return
                }
                submitEditor(["cmd": "forget", "peer": id.uuidString]) { [weak self] error in
                    if error == nil { self?.pointerPreferences.remove(id) }
                    callback(error)
                }
            case "saveLayout":
                guard let revision = body["configRevision"] as? UInt64,
                      let topology = body["topology"] as? [String: Any] else {
                    callback("请求参数无效")
                    return
                }
                submitEditor(["cmd": "save_layout", "config_revision": revision, "topology": topology], callback)
            case "saveSettings":
                guard let revision = body["revision"] as? UInt64, let patch = body["patch"] as? [String: Any] else {
                    callback("请求参数无效")
                    return
                }
                if patch["windowsPointer"] != nil {
                    let states = snapshot["devices"] as? [String: [String: Any]] ?? [:]
                    let error = pointerPreferences.save(patch, revision: revision, config: editorConfig,
                                                        trusted: trusted, states: states)
                    if error == nil { publishKVM() }
                    callback(error)
                    return
                }
                invalidate()
                revoke()
                submitEditor(["cmd": "save_settings", "revision": revision, "patch": patch], callback)
            default:
                callback("当前版本不支持此操作")
            }
        }
    }

    private static func editorError(_ response: [String: Any]) -> String? {
        let code = KVMIPC.exitCode(response)
        if code == 0 { return nil }
        let error = response["error"] as? [String: Any]
        if error?["code"] as? String == "PIN_CHANGED" { return "设备指纹已变化。确认设备身份后，先忘记旧信任再重新配对。" }
        return [2: "请求参数无效", 3: "设备共享不可用", 4: "设备未授权或配对被拒绝",
                5: "设备离线、忙碌或设置已变化", 6: "请求已超时", 7: "当前平台或权限不可用"][code]
            ?? "无法保存设备共享设置"
    }

    @discardableResult
    private func submitEditor(_ request: [String: Any], _ callback: @escaping (String?) -> Void) -> UInt64? {
        guard editorRequests.count < 16, let id = send(request) else { callback("设备共享不可用"); return nil }
        editorRequests[id] = callback
        queue.asyncAfter(deadline: .now() + .seconds(4)) { [weak self] in
            self?.editorRequests.removeValue(forKey: id)?("请求已超时")
        }
        return id
    }

    // Fence snapshots queued before the command. Re-enable only from an
    // authoritative devices reply, including after a failed storage write.
    private func suppressDevice(_ peer: String, request: UInt64) {
        devicesRequest = request
        var records = trusted
        records[peer]?["enabled"] = false
        devices["trusted"] = records
        if requestedSwitch?.intent.target == peer || capture?.target == peer {
            invalidate()
            revoke()
        }
        if snapshot["mode"] as? String == "receiving", snapshot["peer"] as? String == peer,
           let generation = snapshot["generation"] as? UInt64 {
            injector.releaseIfCurrent(generation, canPost: canRelease)
            updateReturnCue()
        }
        nextStatus = 0
        updateSwitching()
        publishKVM()
    }

    private func adoptDevices(_ state: [String: Any], request: UInt64) {
        guard request > devicesRequest else { return }
        devicesRequest = request
        devices = state
        knownMacs.formIntersection(trusted.keys)
        for peer in discovered where UniversalControl.isMac(peer) {
            if let id = peer["id"] as? String, trusted[id] != nil { knownMacs.insert(id) }
        }
        updateSwitching()
        publishKVM()
    }

    private func diagnostics() -> [String: Any] {
        ["ipcAvailable": true, "kvmAvailable": handle != nil,
         "identityError": identityError as Any? ?? NSNull(),
         "eventTap": router.isRunning, "inputMonitoring": CGPreflightListenEventAccess(),
         "accessibility": hasCapturePermission, "secureInput": IsSecureEventInputEnabled(),
         "captureReady": captureReady, "receiveReady": receiveReady,
         "emergencyHotkey": emergencyCode.load(ordering: .acquiring) == 0,
         "emergencyHotkeyOSStatus": emergencyCode.load(ordering: .acquiring),
         "interactive": inactive.isEmpty, "listener": snapshot["listening"] ?? NSNull(),
         "network": path.currentPath.status == .satisfied,
         "nativeCaptureWindow": "required", "lastCapture": latestSwitch?.fields ?? [:],
         "lastError": lastError as Any? ?? NSNull(),
         "readinessChange": readinessChange,
         "captureBlockedBy": captureBlock as Any? ?? NSNull(),
         "receiveBlockedBy": receiveBlock as Any? ?? NSNull(),
         "universalControlActive": universalControlActive,
         "otherMac": !knownMacs.isEmpty || discovered.contains(where: UniversalControl.isMac) || trusted.values.contains(where: UniversalControl.isMac),
         "tlsPins": snapshot["trustError"] as? Bool == true ? "invalid" : "available",
         "cursorOwner": cursor.owner.rawValue, "warpFailed": cursor.warpFailed,
         "discovery": Self.discoveryReady(enabled: enabled && (editorConfig["discovery"] as? [String: Bool])?["mdns"] != false, listening: snapshot["listening"],
                                          discoveryError: snapshot["discoveryError"] as? Bool == true),
         "firewall": "unknown"]
    }

    private func publishKVM() {
        #if KVM_TESTS
        if simulatedPrimary != nil { return } // No AppKit, permissions or physical display queries.
        #endif
        var config = editorConfig
        if !config.isEmpty { config["enabled"] = enabled }
        let live = status()
        let state: [String: Any] = [
            "role": settings.role, "capabilities": ["pair", "return"] + (settings.controls ? ["capture"] : [])
                + (settings.receives ? ["receive"] : []),
            "platform": "macos", "permissionGranted": hasCapturePermission,
            "needsPermission": !hasCapturePermission,
            "inputMonitoring": CGPreflightListenEventAccess(),
            "receiveDisplayId": receiveDisplay?.stableID as Any? ?? NSNull(),
            "localScreen": snapshot["localScreen"] ?? NSNull(), "peerScreen": snapshot["peerScreen"] ?? NSNull(), "available": handle != nil,
            "configRevision": config["revision"] ?? 0, "config": config, "localDevice": config["deviceName"] ?? "KeyArc",
            "inputMode": live["mode"] ?? "local", "cursorOwner": cursor.owner.rawValue,
            "activeDeviceId": live["activeDeviceId"] ?? NSNull(), "phase": snapshot["state"] ?? "offline",
            "transitionPeer": requestedSwitch?.intent.target ?? capture?.target ?? snapshot["peer"] ?? NSNull(),
            "retryTarget": retryTarget as Any? ?? NSNull(),
            "retryReason": latestSwitch?.fields["reason"] ?? NSNull(),
            "reason": live["reason"] ?? NSNull(), "devices": devices, "onlineDeviceId": snapshot["peerId"] ?? NSNull(),
            "pendingPair": editorPair as Any? ?? NSNull(), "diagnostics": diagnostics(),
            "displays": localDisplays(),
            "deviceStates": snapshot["devices"] ?? [:],
            "windowsPointerPercent": pointerPreferences.values.filter { trusted[$0.key] != nil },
            "handoffTarget": snapshot["handoffTarget"] ?? NSNull(),
            "topology": ["ready": topologyReady, "generation": displayGeneration.load(ordering: .acquiring)],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != lastViewData else { return }
        lastViewData = data
        let notify = onViewState
        DispatchQueue.main.async { notify(state) }
    }

    private func adoptConfig(_ value: [String: Any]) {
        guard let config = value["config"] as? [String: Any], let revision = config["revision"] as? UInt64,
              revision >= (editorConfig["revision"] as? UInt64 ?? 0) else { return }
        editorPair = value["pendingPair"] as? [String: Any]
        guard revision != editorConfig["revision"] as? UInt64,
              let json = try? JSONSerialization.data(withJSONObject: config),
              let next = try? JSONDecoder().decode(Settings.self, from: json) else { publishKVM(); return }
        editorConfig = config
        let old = settings.hotkeys.emergency
        if settings.role != next.role || settings.preferredReceiveDisplayId != next.preferredReceiveDisplayId {
            advertisedGeneration = 0
            _ = displayGeneration.wrappingAdd(1, ordering: .acquiringAndReleasing)
        }
        settings = next
        if old.flags != next.hotkeys.emergency.flags || old.hid != next.hotkeys.emergency.hid {
            invalidate()
            emergencyCode.store(-1, ordering: .releasing)
            let key = next.hotkeys.emergency
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                #if KVM_TESTS
                if self.simulatedPrimary != nil { return }
                #endif
                self.registerEmergency(key)
                self.queue.async { self.publishKVM() }
            }
        }
        // Apply editor changes on the control queue before acknowledging the save.
        // A layout edit need not wait for another display or peer notification.
        if topologyGeneration != displayGeneration.load(ordering: .acquiring) {
            readTopology()
        } else {
            topology = KVMTopology(displays: topology.displays, side: next.edge.side, corners: next.edge.cornerDp)
        }
        updateSwitching()
        publishKVM()
    }

    #if KVM_TESTS
    private var simulatingReceiver = false
    private var simulatedPrimary: CGDirectDisplayID?

    func simulateReceiver(display: KVMTopology.Display) {
        simulatingReceiver = true
        simulatedPrimary = display.id
        enabled = true
        settings.role = "receiver"
        settings.preferredReceiveDisplayId = display.stableID
        topology = KVMTopology(displays: [display], side: .left, corners: 24)
        topologyGeneration = displayGeneration.load(ordering: .acquiring)
        emergencyCode.store(0, ordering: .releasing)
    }

    @discardableResult
    func simulateReceiverStep(_ action: KeyArcKvmAction? = nil, sharing: Bool? = nil) -> Bool {
        precondition(simulatingReceiver)
        if let sharing { enabled = sharing }
        if let action {
            if action.tag == 7 { observeReceiver(action.generation) }
            else { receiveAction(action, at: 0) }
        } else {
            retryReceiverRelease()
        }
        return receiveReady
    }

    func simulateAckRollback(result: String, resultFirst: Bool, reason: String? = nil,
                             localCancel: Bool = false, newerTarget: Bool = false)
        -> (report: [String: Any], retry: String?, owner: CursorCoordinator.Owner) {
        let report = beginSwitch(source: "edge", target: "a")
        report.fields["result"] = "awaitingAck"
        captureReport = report
        submittedSwitch = report
        switchRequestID = 42
        let active = Capture(lease: .init(generation: 2, epoch: 3), actionID: 19, token: 0,
                             switchID: 42, afterRequest: 0, deadline: .max, target: "a", entry: .zero, seam: nil)
        capture = active
        activatingAction = active.actionID
        panelAction.store(active.actionID, ordering: .releasing)
        topologyGeneration = displayGeneration.load(ordering: .acquiring)
        precondition(cursor.acquire(display: 7))
        if newerTarget { beginSwitch(source: "menu", target: "b").reject("offline") }
        if resultFirst { completed(42, result: result) }
        let callbackBeforeRestore = resultFirst && result == "timed_out"
        if callbackBeforeRestore { finishActivation(active, ok: true) }
        if localCancel { invalidate() }
        if let reason { attempt["endReason"] = reason }
        _ = restore(position: nil, preservingSwitch: !localCancel)
        if !resultFirst { completed(42, result: result) }
        if !callbackBeforeRestore { finishActivation(active, ok: true) }
        return (report.fields, retryTarget, cursor.owner)
    }

    func simulateEarlyRefusals() -> [[String: Any]] {
        let previous = beginSwitch(source: "edge", target: "a")
        previous.fields["result"] = "remote"
        captureReport = previous
        let next = beginSwitch(source: "hotkey", target: "b")
        next.fields["request"] = UInt64(42)
        submittedSwitch = next
        switchRequestID = 42
        completed(42, result: "offline")
        attempt["rollback"] = "restored"
        let offline = latestSwitch?.fields ?? [:]
        enabled = true
        devices = ["trusted": ["c": [String: Any]()]]
        // No display topology installed. This must fail before sending any command.
        _ = switchTo(.init(target: "c", seam: nil, position: 0, displayGeneration: 1), source: "menu")
        completed(42, result: "ok")
        return [previous.fields, offline, latestSwitch?.fields ?? [:]]
    }

    func simulateHistory(_ error: String) -> [String: Any] {
        lastError = error
        return status()
    }

    func simulateSavedConfig(_ config: [String: Any], display: KVMTopology.Display, snapshot: [String: Any],
                             trusted: [String: [String: Any]]) {
        simulatedPrimary = display.id
        devices = ["trusted": trusted]
        self.snapshot = snapshot
        topology = KVMTopology(displays: [display], side: .left, corners: 24)
        topologyGeneration = displayGeneration.load(ordering: .acquiring)
        enabled = true
        lastReady = true
        adoptConfig(["config": config])
    }

    func simulateDeviceReply(_ records: [String: [String: Any]], request: UInt64) {
        precondition(simulatedPrimary != nil)
        adoptDevices(["trusted": records], request: request)
    }

    func simulateDisable(_ peer: String, request: UInt64, state: [String: Any]? = nil) {
        precondition(simulatedPrimary != nil)
        if let state { snapshot = state }
        suppressDevice(peer, request: request)
    }

    func simulateCaptureTarget(_ peer: String) {
        precondition(cursor.acquire(display: simulatedPrimary!))
        cursor.commit()
        capture = Capture(lease: .init(generation: 1, epoch: 1), actionID: 1, token: 0, switchID: nil,
                          afterRequest: 0, deadline: .max, target: peer, entry: .zero, seam: nil)
    }
    #endif

    init(router: InputRouter, cursorBackend: CursorBackend = QuartzCursor(),
         injector: MacInputInjector = MacInputInjector(), onEnabled: @escaping (Bool) -> Void) {
        self.router = router
        self.injector = injector
        injector.router = router
        injector.overlay = MouseGestureOverlay()
        self.cursor = CursorCoordinator(backend: cursorBackend)
        self.onEnabled = onEnabled
    }

    enum InstanceClaim { case primary, duplicate, localOnly }

    // Called before the GUI starts capturing or opening the network listener.
    func claimInstance(directory: URL = KVMIPC.directory()) -> InstanceClaim {
        do {
            ipc = try KVMIPC.Server(directory: directory) { [weak self] request, connection, reply in
                guard let self else { reply(request.response(3)); return }
                self.queue.async { self.command(request, connection: connection, reply: reply) }
            }
            return .primary
        } catch KVMIPC.Failure.duplicate {
            return .duplicate
        } catch {
            NSLog("KeyArc: device sharing unavailable because IPC could not start (%@).", String(describing: error))
            return .localOnly
        }
    }

    private func registerEmergency(_ key: InputRouter.Hotkey) {
        registeredKey = key
        if !receiverGate.recording {
            emergencyCode.store(hotkey.register(key), ordering: .releasing)
        }
    }

    @discardableResult
    func setShortcutRecording(_ active: Bool) -> Bool {
        guard let key = registeredKey, receiverGate.recording != active else { return true }
        if active {
            guard !router.receiverReleasePending, receiverGate.record() else { return false }
            emergencyCode.store(-1, ordering: .releasing)
            hotkey.stop()
        } else {
            receiverGate.endRecording()
            registerEmergency(key)
        }
        queue.async { [self] in updateReadiness() }
        return true
    }

    func start() {
        guard ipc != nil else { return }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support.appendingPathComponent("KeyArc/KVM", isDirectory: true)
        let config = folder.appendingPathComponent("kvm.json")
        let inputSettings = (try? Data(contentsOf: config)).flatMap {
            try? JSONDecoder().decode(Settings.self, from: $0)
        } ?? Settings()
        registerEmergency(inputSettings.hotkeys.emergency)
        displayCallbackInstalled = CGDisplayRegisterReconfigurationCallback(
            Self.displayChanged, Unmanaged.passUnretained(self).toOpaque()) == .success
        let (scales, names) = Self.readScreenDetails()
        queue.async { [self] in
            guard !stopping, handle == nil, KeyArcCoreBridge.isCompatible else { return }
            settings = inputSettings
            backingScales = scales
            displayNames = names
            rebuildTopology()
            do { try open(folder) }
            catch {
                identityError = (error as? KVMIdentity.Failure)?.rawValue
                lastError = identityError ?? "coreStart"
                publishKVM()
                NSLog("KeyArc: could not start device-sharing core (%@).", lastError ?? "coreStart")
            }
        }
    }

    /// Discovery only runs while sharing is enabled and the listener is bound.
    static func discoveryReady(enabled: Bool, listening: Any?, discoveryError: Bool) -> Bool {
        enabled && listening is String && !discoveryError
    }

    static func defaultDeviceName() -> String {
        func cleaned(_ candidate: String) -> String? {
            var name = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if name.lowercased().hasSuffix(".local") { name.removeLast(6) }
            name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : String(name.prefix(63))
        }
        if let computer = SCDynamicStoreCopyComputerName(nil, nil),
           let name = cleaned(computer as String) { return name }
        var buffer = [CChar](repeating: 0, count: Int(MAXHOSTNAMELEN) + 1)
        guard gethostname(&buffer, buffer.count - 1) == 0 else { return "Mac" }
        return cleaned(String(cString: buffer)) ?? "Mac"
    }

    private func open(_ folder: URL) throws {
        let core = try KVMIdentity.createCore(in: folder, defaultDeviceName: Self.defaultDeviceName())
        guard keyarc_core_start(core) == 0 else {
            _ = keyarc_core_destroy(core)
            throw Error.core
        }
        handle = core
        publishDisplayIDs()
        router.attach(send: { record in
            var input = record
            switch keyarc_core_try_push_input(core, &input) {
            case 0: return .accepted
            case 2: return .stale
            default: return .failed
            }
        }, revoked: { [weak self] in self?.emergencyReturn() })
        path.pathUpdateHandler = { [weak self] _ in
            guard let self else { return }
            if self.observedPath {
                self.invalidate()
                self.revoke(reason: "networkChanged")
                _ = self.send(["cmd": "network_changed"])
            }
            self.observedPath = true
        }
        path.start(queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(5), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.poll() }
        self.timer = timer
        timer.resume()
    }

    private func invalidate() {
        router.invalidateCapture()
        _ = revocation.wrappingAdd(1, ordering: .acquiringAndReleasing)
    }

    func emergencyReturn() {
        invalidate()
        queue.async { [self] in
            revoke()
        }
    }

    func updateReceiverSettings(_ settings: InputRouter.Settings, reverse: Bool) {
        // Create media event templates on main only for configured outputs.
        func prepare(_ target: KeyRule.Target) {
            guard case .media(let code) = target, receiverMedia[code] == nil,
                  let down = MediaKey.makeEvent(code: code, isDown: true),
                  let up = MediaKey.makeEvent(code: code, isDown: false) else { return }
            receiverMedia[code] = MacInputInjector.MediaPair(down: down, up: up)
        }
        if settings.keyboard {
            for group in settings.rules.values { for rule in group { prepare(rule.to) } }
        }
        if let mouse = settings.mouseRules {
            for group in mouse.compiled.values { for rule in group { prepare(rule.target) } }
        }
        if settings.gestures { for action in settings.gestureActions.values { prepare(action.target) } }
        queue.async { [self, receiverMedia] in
            injector.configure(settings, reverse: reverse, media: receiverMedia)
        }
    }

    func setSessionActive(_ active: Bool, source: String) {
        if !active { invalidate() }
        captureWindow.setSessionActive(active, source: source)
        queue.async { [self] in
            let wasActive = inactive.isEmpty
            if !active && wasActive { injector.revoke(canPost: canRelease) }
            if active { inactive.remove(source) } else { inactive.insert(source) }
            guard wasActive != inactive.isEmpty else { return }
            if active {
                rebuildTopology()
                _ = send(["cmd": "resume"])
            } else {
                revoke(reason: source)
                _ = send(["cmd": "suspend"])
            }
            updateReadiness()
        }
    }

    private static let displayChanged: CGDisplayReconfigurationCallBack = { _, flags, context in
        guard let context else { return }
        let controller = Unmanaged<KVMController>.fromOpaque(context).takeUnretainedValue()
        controller.displaysChanged(beginning: flags.contains(.beginConfigurationFlag))
    }

    func screenParametersChanged() {
        if !displayCallbackInstalled { displaysChanged(beginning: false) }
        let (scales, names) = Self.readScreenDetails()
        queue.async { [self] in
            guard backingScales != scales || displayNames != names else { return }
            backingScales = scales
            displayNames = names
            advertisedGeneration = 0
        }
    }

    static func wireName(_ name: String) -> String {
        let clean = name.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        var value = ""
        for character in clean {
            if value.utf8.count + character.utf8.count > 64 { break }
            value.append(character)
        }
        return value
    }

    private static func readScreenDetails() -> ([CGDirectDisplayID: CGFloat], [CGDirectDisplayID: String]) {
        var names: [CGDirectDisplayID: String] = [:]
        var result: [CGDirectDisplayID: CGFloat] = [:]
        for screen in NSScreen.screens {
            if let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                result[displayID.uint32Value] = screen.backingScaleFactor
                names[displayID.uint32Value] = screen.localizedName
            }
        }
        return (result, names)
    }

    private func displaysChanged(beginning: Bool) {
        _ = displayGeneration.wrappingAdd(1, ordering: .acquiringAndReleasing)
        invalidate()
        queue.async { [self] in
            topologyRefreshAt = KVMIPC.now() + (beginning ? 500 : 120)
            revoke(reason: "displayChanged")
            updateReadiness()
        }
    }

    func stop() {
        ipc = nil
        hotkey.stop()
        if displayCallbackInstalled {
            CGDisplayRemoveReconfigurationCallback(Self.displayChanged, Unmanaged.passUnretained(self).toOpaque())
            displayCallbackInstalled = false
        }
        invalidate()
        let (core, restored) = queue.sync {
            stopping = true
            injector.revoke(canPost: canRelease)
            router.observeReceiver(0) { _ in }
            router.restoreAsync()
            if capture != nil { _ = restore(position: nil) }
            for _ in 0..<3 where cursor.owner != .local { _ = restore(position: nil) }
            return (handle, cursor.owner == .local)
        }
        returnOverlay?.dismiss()
        if restored, let id = captureWindow.actionID { captureWindow.close(actionID: id) }
        guard let core else { return }
        _ = keyarc_core_stop(core)
        queue.sync {
            timer?.cancel()
            timer = nil
            path.cancel()
            router.attach(send: { _ in .failed }, revoked: {})
            injector.revoke(canPost: canRelease)
            _ = keyarc_core_destroy(core)
            handle = nil
        }
    }

    private func revoke(reason: String? = nil) {
        injector.revoke(canPost: canRelease)
        updateReturnCue()
        if let reason { lastError = reason }
        if capture != nil, let reason { attempt["endReason"] = reason }
        _ = restore(position: nil)
        _ = send(["cmd": "return"])
    }

    private func restore(position: UInt16?, preservingSwitch: Bool = false, destination: KVMTopology.Destination? = nil) -> Bool {
        let revokedPanel = panelAction.exchange(0, ordering: .acquiringAndReleasing)
        activatingAction = nil
        router.restoreAsync()
        let endedSwitch = capture?.switchID
        let cancelled = acquiringAction
        acquiringAction = nil
        if let capture {
            localReturnAt = KVMIPC.now()
            if cancelled != nil || cursor.owner == .acquiring {
                captureReport?.restored(waitingForCore: preservingSwitch && captureReport === submittedSwitch &&
                    capture.switchID == switchRequestID && capture.token == revocation.load(ordering: .acquiring))
            }
        }
        let live = topologyGeneration == displayGeneration.load(ordering: .acquiring)
            ? topology : KVMTopology.read(side: settings.edge.side, corners: settings.edge.cornerDp)
        let target = destination.flatMap { target in
            live.displays.first(where: { $0.node == target.node }).map { display in
                let rect = display.rect
                let span = target.side.vertical ? rect.minY...rect.maxY : rect.minX...rect.maxX
                return KVMTopology.Seam(display: display, side: target.side, span: span).decode(target.position)
            }
        }
        let point = target.flatMap { live.project($0) } ?? capture.flatMap { state -> CGPoint? in
            live.returnPoint(entry: state.entry, seam: state.seam, position: position, primary: primaryDisplay)
        }
        let ok = cursor.restore(point: point, fallbackDisplay: primaryDisplay, validDisplays: Set(live.displays.map(\.id)))
        if capture != nil {
            attempt["rollback"] = ok ? "restored" : cursor.owner == .local ? "warpFailed" : "retrying"
            if attempt["quartz"] != nil { attempt["quartz"] = cursor.results }
        }
        if let id = cursor.panelToClose(revoked: revokedPanel) {
            DispatchQueue.main.async { [weak self] in self?.captureWindow.close(actionID: id) }
        }
        if cursor.owner == .local {
            capture = nil
            if !preservingSwitch { requestedSwitch = nil }
        } else {
            retryRestore = KVMIPC.now() + 100
        }
        if let cancelled { acknowledge(cancelled, false) }
        if let endedSwitch, pending[endedSwitch]?.coreSucceeded == true { complete(endedSwitch, 7) }
        if !ok { lastError = "cursorRestore" }
        return ok
    }

    @discardableResult
    private func send(_ command: [String: Any]) -> UInt64? {
        guard let handle, !stopping, let bytes = try? JSONSerialization.data(withJSONObject: command) else { return nil }
        sequence &+= 1
        let code = bytes.withUnsafeBytes {
            keyarc_core_command(handle, sequence, $0.bindMemory(to: UInt8.self).baseAddress, $0.count)
        }
        return code == 0 ? sequence : nil
    }

    private var topologyReady: Bool {
        !topology.displays.isEmpty && topologyGeneration == displayGeneration.load(ordering: .acquiring)
    }
    static func hasInputPermission() -> Bool {
        if CGPreflightPostEventAccess() { return true }
        if #available(macOS 27.3, *) { return false }
        return AXIsProcessTrusted()
    }
    private var hasCapturePermission: Bool { Self.hasInputPermission() }
    private var captureBlock: String? {
        if !settings.controls { return "receiverOnly" }
        if injector.needsRelease { return "busy" }
        if let source = inactive.sorted().first { return source }
        if !topologyReady { return "displayChanged" }
        if receiverGate.recording { return "recording" }
        if emergencyCode.load(ordering: .acquiring) != 0 { return "hotkeyUnavailable" }
        if !router.healthy { return router.isRunning ? "tapStalled" : "tapStopped" }
        if !hasCapturePermission { return "accessibility" }
        if IsSecureEventInputEnabled() { return "secureInput" }
        return nil
    }

    private var captureReady: Bool { captureBlock == nil }

    private var currentReason: String? {
        if let identityError { return identityError }
        if cursor.owner == .restoring { return "cursorRestore" }
        guard enabled, !receiverGate.recording else { return nil }
        if let source = inactive.sorted().first { return source }
        if !topologyReady { return "displayChanged" }
        if IsSecureEventInputEnabled() { return "secureInput" }
        if settings.controls ? !captureReady : !receiveReady { return "platformUnavailable" }
        return nil
    }

    private func rebuildTopology() {
        readTopology()
        updateSwitching()
    }

    private var primaryDisplay: CGDirectDisplayID {
        #if KVM_TESTS
        if let simulatedPrimary { return simulatedPrimary }
        #endif
        return CGMainDisplayID()
    }

    private func readTopology() {
        let generation = displayGeneration.load(ordering: .acquiring)
        #if KVM_TESTS
        if simulatedPrimary != nil { topologyGeneration = generation; return }
        #endif
        topology = KVMTopology.read(side: settings.edge.side, corners: settings.edge.cornerDp)
        topologyGeneration = generation
        displayPixelSizes = Dictionary(uniqueKeysWithValues: topology.displays.map { display in
            (display.id, Self.panelPixels(display.id))
        })
        publishDisplayIDs()
    }

    private func publishDisplayIDs() {
        let primary = topology.displays.first { $0.id == CGMainDisplayID() }
        send(["cmd": "platform_displays", "ids": topology.displays.map(\.node),
              "primary": primary.map { $0.node } as Any? ?? NSNull()])
    }

    private func readyPeers(_ state: [String: Any]) -> Set<String> {
        let peers = state["devices"] as? [String: [String: Any]] ?? [:]
        let records = trusted
        return Set(peers.compactMap { id, peer in
            peer["peerReady"] as? Bool == true && SharingMenu.deviceEnabled(records[id]) ? id : nil
        })
    }

    static func targetShortcuts(_ configured: [String: InputRouter.Hotkey], enabled: Bool,
                                coreAvailable: Bool, trusted: [String: [String: Any]]) -> [(String, InputRouter.Hotkey)] {
        guard enabled && coreAvailable else { return [] }
        return configured.compactMap { id, key in
            let peer = id.lowercased()
            return peer == "local" || SharingMenu.deviceEnabled(trusted[peer]) ? (peer, key) : nil
        }
    }

    private func updateSwitching() {
        let layout = settings.topology ?? KVMTopology.Layout()
        let legacy = layout.usesLegacyEdge
        let canSwitch = enabled && lastReady && settings.controls
        let peer = (snapshot["edgePeerId"] as? String).flatMap {
            legacy && canSwitch && SharingMenu.deviceEnabled(trusted[$0]) ? $0 : nil
        }
        let routes = canSwitch && !legacy
            ? topology.routes(layout, primary: primaryDisplay, corners: settings.edge.cornerDp,
                              ready: readyPeers(snapshot)) : []
        let switchingTopology = legacy ? topology : KVMTopology(displays: topology.displays, seams: routes.map(\.seam))
        let config = InputRouter.Switching(emergency: settings.hotkeys.emergency,
            shortcuts: Self.targetShortcuts(settings.hotkeys.targets, enabled: enabled && settings.controls,
                                            coreAvailable: handle != nil, trusted: trusted),
            edge: settings.edge, topology: switchingTopology, edgePeer: peer, routes: routes,
            names: trusted.mapValues { $0["displayName"] as? String ?? "" }.merging(
                settings.devices.mapValues(\.alias).filter { !$0.value.isEmpty }, uniquingKeysWith: { _, alias in alias }),
            generation: topologyGeneration, revision: editorConfig["revision"] as? UInt64 ?? 0)
        let revision = config.revision
        router.setSwitching(config) { [weak self] intent in
            guard let self else { return }
            self.queue.async { [self] in
                if intent.target == "local" {
                    self.invalidate()
                    self.revoke()
                } else if intent.seam == nil || revision == (self.editorConfig["revision"] as? UInt64 ?? 0) {
                    _ = self.switchTo(intent, source: intent.seam == nil ? "hotkey" : "edge")
                }
            }
        }
    }

    private var receiveDisplay: KVMTopology.Display? {
        topology.displays.first(where: { $0.stableID == settings.preferredReceiveDisplayId || String($0.id) == settings.preferredReceiveDisplayId })
            ?? topology.displays.first(where: { $0.id == primaryDisplay })
            ?? topology.displays.first
    }

    private var receiverAccessBlock: String? {
        #if KVM_TESTS
        if simulatedPrimary != nil { return nil }
        #endif
        if !hasCapturePermission { return "accessibility" }
        if IsSecureEventInputEnabled() { return "secureInput" }
        return nil
    }

    private var canRelease: Bool {
        // A duplicate core cleanup with no remaining lease posts nothing.
        inactive.isEmpty && receiverAccessBlock == nil && (!injector.hasLease || router.receiverOwnersReady)
    }

    private var receiveBlock: String? {
        if !settings.receives { return "controllerOnly" }
        if injector.needsRelease { return "busy" }
        if let source = inactive.sorted().first { return source }
        if !topologyReady || receiveDisplay == nil { return "displayChanged" }
        if receiverGate.recording { return "recording" }
        if emergencyCode.load(ordering: .acquiring) != 0 { return "hotkeyUnavailable" }
        if let blocker = receiverAccessBlock { return blocker }
        guard let listener = router.receiverListener else { return router.isRunning ? "tapStalled" : "tapStopped" }
        if injector.hasLease && preparedListener != listener { return "tapStopped" }
        return nil
    }

    private var receiveReady: Bool { receiveBlock == nil }

    private static func panelPixels(_ id: CGDirectDisplayID) -> CGSize {
        let modes = CGDisplayCopyAllDisplayModes(id, nil) as? [CGDisplayMode] ?? []
        let native = modes.first { mode in
            mode.ioFlags & UInt32(kDisplayModeNativeFlag) != 0
                && mode.width == mode.pixelWidth && mode.height == mode.pixelHeight
        }
        let active = CGDisplayCopyDisplayMode(id)
        let width = native?.pixelWidth ?? active?.pixelWidth ?? CGDisplayPixelsWide(id)
        let height = native?.pixelHeight ?? active?.pixelHeight ?? CGDisplayPixelsHigh(id)
        let rotated = Int(CGDisplayRotation(id).rounded()) % 180 != 0
        return rotated ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    private func localDisplays() -> [[String: Any]] {
        topology.displays.map { display in
            let physical = displayPixelSizes[display.id] ?? .zero
            let rect = display.rect
            return ["id": display.stableID, "displayName": displayNames[display.id] ?? "", "rect": [rect.minX, rect.minY, rect.width, rect.height],
                    "physicalSize": [Int(physical.width), Int(physical.height)],
                    "scalePercent": Int(((backingScales[display.id] ?? 1) * 100).rounded()),
                    "primary": display.id == CGMainDisplayID(), "rotation": CGDisplayRotation(display.id)]
        }
    }

    private func screenMetadata(_ display: KVMTopology.Display, generation: UInt32) -> [String: Any] {
        let physical = displayPixelSizes[display.id] ?? Self.panelPixels(display.id)
        let scale = backingScales[display.id] ?? CGDisplayCopyDisplayMode(display.id).map {
            CGFloat($0.pixelWidth) / CGFloat(max(1, $0.width))
        } ?? 1
        var displayCount: UInt32 = 0
        _ = CGGetOnlineDisplayList(0, nil, &displayCount)
        var info: [String: Any] = ["screenGen": generation, "logicalWidth": Int(display.rect.width.rounded()),
                "logicalHeight": Int(display.rect.height.rounded()), "scalePercent": Int((scale * 100).rounded()),
                "physicalWidth": Int(physical.width), "physicalHeight": Int(physical.height),
                "displayCount": max(displayCount, 1)]
        let name = Self.wireName(displayNames[display.id] ?? "")
        if !name.isEmpty { info["displayName"] = name }
        return info
    }

    private func retryReceiverRelease() {
        if injector.needsRelease && canRelease { injector.releaseAll() }
    }

    private func updateReadiness() {
        guard let handle else { return }
        retryReceiverRelease()
        let blocker = captureBlock
        let ready = blocker == nil
        let receiver = receiveReady
        let generation = displayGeneration.load(ordering: .acquiring)
        guard ready != lastReady || receiver != lastReceiveReady || advertisedGeneration != generation else { return }
        let reason = settings.controls && !ready ? (blocker ?? "captureUnavailable")
            : settings.receives && !receiver ? (receiveBlock ?? "receiveUnavailable") : "ready"
        readinessChange = ["capture": ready, "receive": receiver, "reason": reason,
                           "previousCapture": lastReady, "previousReceive": lastReceiveReady]
        if capture != nil { attempt["readinessChange"] = readinessChange }
        if (lastReady && !ready) || (lastReceiveReady && !receiver) {
            invalidate()
            revoke(reason: reason)
        }
        let flags: UInt16 = (ready ? 2 : 0) | (receiver ? 1 : 0)
        var result = KeyArcKvmPlatformResult(generation: 0, action_id: 0, epoch: 0,
                                            screen_gen: generation, flags: flags, tag: 1, reserved: 0)
        if keyarc_core_platform_result(handle, &result) == 0 {
            lastReady = ready
            lastReceiveReady = receiver
            advertisedGeneration = generation
            if topologyReady, let display = receiveDisplay {
                send(["cmd": "platform_screen", "info": screenMetadata(display, generation: generation)])
            }
            updateSwitching()
        }
    }

    private func updateReturnCue(show: Bool = false) {
        let cue = show ? injector.returnCue : nil
        guard cue != nil || showingReturnCue else { return }
        showingReturnCue = cue != nil
        let token = cueToken.wrappingAdd(1, ordering: .acquiringAndReleasing).newValue
        let peer = snapshot["peer"] as? String ?? ""
        let alias = settings.devices[peer]?.alias ?? ""
        let name = alias.isEmpty ? trusted[peer]?["displayName"] as? String ?? "" : alias
        DispatchQueue.main.async { [weak self] in
            guard let self, self.cueToken.load(ordering: .acquiring) == token else { return }
            guard let cue else { self.returnOverlay?.dismiss(); return }
            if self.returnOverlay == nil { self.returnOverlay = KVMEdgeOverlay() }
            self.returnOverlay?.show(cue.seam, point: cue.point, progress: cue.progress, name: name)
        }
    }

    private func localYield(_ generation: UInt64) {
        guard let handle, !stopping else { return }
        var signal = KeyArcKvmPlatformResult(generation: generation, action_id: 0, epoch: 0,
                                             screen_gen: 0, flags: 0, tag: 2, reserved: 0)
        guard keyarc_core_platform_result(handle, &signal) == 0 else { return }
        updateReturnCue()
        injector.releaseIfCurrent(generation, canPost: canRelease)
        nextStatus = 0
    }

    private func observeReceiver(_ generation: UInt64) {
        updateReturnCue()
        if generation == 0 {
            injector.revoke(canPost: canRelease)
            receiverGate.endReceiving()
        } else if !receiveReady || !receiverGate.receive() {
            localYield(generation)
            return
        }
        router.observeReceiver(generation) { [weak self] generation in
            self?.queue.async { [weak self] in self?.localYield(generation) }
        }
    }

    private func receiveAction(_ action: KeyArcKvmAction, at now: UInt64) {
        let ticket = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
        if action.tag == 1 {
            guard receiveReady, enabled, !stopping, let listener = router.receiverListener, let display = receiveDisplay,
                  let edge = UInt8(exactly: action.a), let position = UInt16(exactly: action.b),
                  UInt32(bitPattern: action.c) == topologyGeneration else {
                acknowledge(action, false)
                return
            }
            let prepared = injector.prepare(ticket, edge: edge, position: position,
                                            display: display, settings: settings.edge)
            if prepared { preparedListener = listener }
            acknowledge(action, prepared)
            return
        }
        guard action.tag == 5 ? canRelease : (receiverGate.receiving && enabled && !stopping && receiveReady) else {
            injector.releaseIfCurrent(action.generation, canPost: canRelease)
            advertisedGeneration = 0
            acknowledge(action, false)
            return
        }
        injector.emergency = settings.hotkeys.emergency
        let (ok, returned) = injector.apply(action, topology: topology, settings: settings.edge, at: now)
        if !ok || action.tag == 5 || action.c == 2 || action.c == 3 {
            updateReturnCue(show: ok && action.tag == 4 && action.c == 3 && returned == nil)
        }
        acknowledge(action, ok)
        if !ok {
            injector.releaseIfCurrent(action.generation, canPost: canRelease)
            advertisedGeneration = 0
        }
        if let (side, position) = returned {
            send(["cmd": "platform_edge", "generation": action.generation, "epoch": action.epoch,
                  "edge": side.rawValue, "position": position])
        }
    }

    private func switchTo(_ intent: InputRouter.SwitchIntent, source: String) -> UInt64? {
        let report = beginSwitch(source: source, target: intent.target)
        guard SharingMenu.deviceEnabled(trusted[intent.target]) else { report.reject("unauthorized"); return nil }
        if let pendingTarget = requestedSwitch?.intent.target ?? (cursor.owner == .remote ? nil : capture?.target),
           pendingTarget != intent.target {
            report.reject("targetChanged")
            invalidate()
            revoke(reason: "targetChanged")
            return nil
        }
        guard switchRequestID == 0, cursor.owner != .acquiring, cursor.owner != .restoring else {
            report.reject("busy")
            return nil
        }
        guard enabled else { report.reject("disabled"); return nil }
        if let blocker = captureBlock { report.reject(blocker); return nil }
        guard intent.displayGeneration == topologyGeneration else { report.reject("displayChanged"); return nil }
        var target = intent
        if intent.seam == nil, settings.topology?.usesLegacyEdge != false, settings.edge.enabled,
           let point = CGEvent(source: nil)?.location,
           let seam = topology.seams.first(where: { $0.display.rect.contains(point) && $0.span.contains($0.side.axis(point)) })
               ?? topology.seams.first(where: { $0.display.rect.contains(point) }) {
            target = .init(target: intent.target, seam: seam, position: seam.encode(point),
                           displayGeneration: intent.displayGeneration)
        }
        let side = target.seam.map { Int($0.side.opposite.rawValue) } ?? 4
        let id = send(["cmd": "switch", "target": target.target, "edge": side, "position": Int(target.position)])
        guard let id else { report.reject("submissionFailed"); return nil }
        switchRequestID = id
        report.fields["request"] = id
        submittedSwitch = report
        switchDeadline = report.start + 3150
        requestedSwitch = (target, revocation.load(ordering: .acquiring))
        return id
    }

    private func command(_ request: KVMIPC.Request, connection: KVMIPC.Connection, source: String = "cli",
                         reply: @escaping ([String: Any]) -> Void) {
        guard connection.active else { return }
        let now = KVMIPC.now()
        replies = replies.filter { $0.value.until > now }
        if let existing = replies[request.id] {
            reply(existing.request.cmd == request.cmd && existing.request.args == request.args
                ? existing.value : request.response(2))
            return
        }
        guard !pending.values.contains(where: { $0.request.id == request.id }) else { reply(request.response(5)); return }
        func finish(_ code: Int = 0, _ data: [String: Any] = [:]) { reply(request.response(code, data: data)) }
        if request.cmd == "status" { finish(0, status()); return }
        if request.cmd == "doctor" {
            finish(0, ["checks": diagnostics()])
            return
        }
        let command: String = request.cmd == "switch" && request.target == "local" ? "return" : request.cmd
        func reject(_ code: Int, _ reason: String) {
            if command == "switch" {
                beginSwitch(source: source, target: request.target ?? "").reject(reason)
            }
            finish(code)
        }
        guard handle != nil, !stopping else { reject(3, "coreUnavailable"); return }
        var coreID: UInt64?
        var targetPeer: String?
        switch command {
        case "devices": coreID = send(["cmd": "devices"])
        case "return", "disable":
            invalidate()
            let restored = restore(position: nil)
            coreID = send(["cmd": command])
            if !restored && command == "return" {
                finish(7, ["localInputRestored": true, "remoteRelease": "pending"])
                return
            }
        case "enable":
            guard emergencyCode.load(ordering: .acquiring) == 0 else { finish(7); return }
            coreID = send(["cmd": "enable"])
        case "pair", "switch":
            guard enabled, inactive.isEmpty else { reject(7, inactive.sorted().first ?? "disabled"); return }
            guard let target = request.target else { reject(2, "invalid"); return }
            let matches = KVMIPC.matchingDevices(target, aliases: settings.devices.mapValues(\.alias),
                                                trusted: trusted, discovered: discovered)
            if matches.count > 1 { reject(2, "ambiguousTarget"); return }
            let match = matches.first
            if command == "switch" {
                if let blocker = captureBlock { reject(7, blocker); return }
                guard let match else { reject(2, "unknownTarget"); return }
                guard SharingMenu.deviceEnabled(trusted[match]) else { reject(4, "unauthorized"); return }
                targetPeer = match
                coreID = switchTo(.init(target: match, seam: nil, position: 0, displayGeneration: topologyGeneration), source: source)
            } else {
                if let match, let record = trusted[match], !SharingMenu.deviceEnabled(record) {
                    reject(4, "unauthorized")
                    return
                }
                let configured = match.flatMap { settings.devices[$0]?.manualEndpoints.first }
                let address = match.flatMap { id in
                    discovered.first { ($0["id"] as? String)?.lowercased() == id }?["addresses"] as? [String]
                }?.first
                if let match, trusted[match] != nil, configured == nil && address == nil { finish(); return }
                guard let endpoint = configured ?? address ?? (match == nil ? target : nil) else { finish(5); return }
                var pair: [String: Any] = ["cmd": "pair", "endpoint": endpoint]
                if let match { pair["expected"] = match }
                coreID = send(pair)
            }
        default: finish(2); return
        }
        guard let coreID else { finish(5); return }
        pending[coreID] = Pending(request: request, connection: connection, reply: reply,
                                  deadline: min(connection.deadline, now + (command == "pair" ? 64_500 : (command == "switch" ? 3150 : 1500))), targetPeer: targetPeer)
    }

    private var discovered: [[String: Any]] { devices["discovered"] as? [[String: Any]] ?? [] }
    private var trusted: [String: [String: Any]] { devices["trusted"] as? [String: [String: Any]] ?? [:] }

    private func status() -> [String: Any] {
        var value = snapshot
        value["session"] = snapshot["state"] ?? "offline"
        value["role"] = settings.role
        value["enabled"] = enabled
        value["owner"] = cursor.owner.rawValue
        let receiving = snapshot["mode"] as? String == "receiving"
        value["mode"] = receiving ? "receiving" : cursor.owner == .remote ? "remote"
            : (capture != nil || snapshot["mode"] as? String == "transitioning" || requestedSwitch != nil ? "transitioning" : "local")
        if cursor.owner == .remote, let capture { value["activeDeviceId"] = capture.target }
        else { value["activeDeviceId"] = receiving ? (snapshot["peer"] ?? NSNull()) : NSNull() }
        value["displays"] = localDisplays()
        value["topologyReady"] = topologyReady
        value["displayGeneration"] = displayGeneration.load(ordering: .acquiring)
        value["available"] = (captureReady || receiveReady) && enabled
        value["permissions"] = ["capture": hasCapturePermission, "secureInput": IsSecureEventInputEnabled()]
        value["reason"] = currentReason as Any? ?? NSNull()
        value["lastError"] = (identityError ?? lastError) as Any? ?? NSNull()
        return value
    }

    private func complete(_ id: UInt64, _ code: Int, data: [String: Any] = [:], pinChanged: Bool = false) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        let result = entry.request.response(code, data: data,
            detail: pinChanged ? "对方证书与已保存的指纹不一致" : nil, machineCode: pinChanged ? "PIN_CHANGED" : nil)
        if replies.count < 64 { replies[entry.request.id] = (entry.request, result, KVMIPC.now() + 5_000) }
        entry.reply(result)
    }

    private var pollBuffer = [UInt8](repeating: 0, count: 4096)
    private var devicesAt: UInt64 = 0

    private func poll() {
        guard let handle else { return }
        let now = KVMIPC.now()
        if !stopping {
            if now >= nextHIDCheck {
                nextHIDCheck = now + 5000
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    let active = UniversalControl.active()
                    self?.queue.async { [weak self] in
                        guard let self, !self.stopping, self.universalControlActive != active else { return }
                        self.universalControlActive = active
                        self.publishKVM()
                    }
                }
            }
            if topologyRefreshAt != 0 && now >= topologyRefreshAt {
                topologyRefreshAt = 0
                rebuildTopology()
            }
            if let capture, acquiringAction != nil {
                if capture.token != revocation.load(ordering: .acquiring) {
                    revoke(reason: "cancelled")
                } else if now >= capture.deadline {
                    revoke(reason: "foregroundTimeout")
                }
            }
            if now >= nextReadiness {
                nextReadiness = now + (capture == nil && snapshot["mode"] as? String != "receiving" ? 100 : 20)
                updateReadiness()
            }
            if cursor.owner == .restoring && now >= retryRestore { _ = restore(position: nil, preservingSwitch: true) }
            if switchRequestID != 0 && now >= switchDeadline {
                let expired = switchRequestID
                submittedSwitch?.reject("switchDeadline")
                submittedSwitch = nil
                switchRequestID = 0
                requestedSwitch = nil
                send(["cmd": "cancel", "request": expired])
                if cursor.owner == .acquiring { invalidate(); revoke(reason: "switchDeadline") }
            }
            if now >= nextStatus {
                nextStatus = now + (acquiringAction != nil || cursor.owner == .acquiring || switchRequestID != 0 ? 5 : 100)
                _ = send(["cmd": "status"])
            }
            if now >= devicesAt {
                devicesAt = now + 500
                _ = send(["cmd": "devices"])
                _ = send(["cmd": "settings"])
            }
            for (id, entry) in pending where now >= entry.deadline || !entry.connection.active {
                _ = send(["cmd": "cancel", "request": id])
                if entry.request.cmd == "switch", entry.request.target != "local", cursor.owner != .remote,
                   id == switchRequestID || capture?.switchID == id {
                    invalidate()
                    revoke(reason: "switchDeadline")
                }
                complete(id, 6)
            }
        }
        for _ in 0..<32 {
            var action = KeyArcKvmAction()
            var required = 0
            let code = pollBuffer.withUnsafeMutableBufferPointer {
                keyarc_core_poll(handle, &action, $0.baseAddress, $0.count, &required)
            }
            if code == 5, required <= 256 * 1024 {
                pollBuffer = [UInt8](repeating: 0, count: required)
                continue
            }
            guard code == 0 else { return }
            switch action.tag {
            case 2:
                let peer = try? JSONDecoder().decode(UUID.self, from: Data(pollBuffer.prefix(required)))
                acquire(action, adjacent: peer?.uuidString.lowercased())
            case 7:
                observeReceiver(action.generation)
            case 6:
                if let bands = try? JSONDecoder().decode([KVMTopology.Band].self, from: Data(pollBuffer.prefix(required))) {
                    injector.setEdges(bands, for: .init(generation: action.generation, epoch: action.epoch))
                }
            case 3:
                let lease = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
                let valid = capture?.lease == lease
                let destination = try? JSONDecoder().decode(KVMTopology.Destination.self, from: Data(pollBuffer.prefix(required)))
                let restored = !valid || restore(position: UInt16(exactly: action.a), preservingSwitch: true,
                                                 destination: destination)
                // Once association and visibility are balanced the core may
                // end rollback even if Quartz refused the single warp.
                acknowledge(action, !valid || cursor.owner == .local)
                if !restored { lastError = "cursorRestore" }
            case 1, 4, 5: receiveAction(action, at: now)
            case 100 where !stopping:
                let json = Data(pollBuffer.prefix(required))
                if let prompt = try? JSONDecoder().decode(Prompt.self, from: json), prompt.incoming {
                    editorPair = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any]
                    ask(prompt)
                    publishKVM()
                }
            case 101:
                if let id = try? JSONDecoder().decode(UUID.self, from: Data(pollBuffer.prefix(required))) {
                    editorPair = nil
                    publishKVM()
                    DispatchQueue.main.async { [weak self] in self?.closePrompt(id) }
                }
            case 102 where !stopping:
                if let result = try? JSONDecoder().decode(String.self, from: Data(pollBuffer.prefix(required))) {
                    completed(action.request_id, result: result)
                }
            case 103 where !stopping:
                if let state = try? JSONSerialization.jsonObject(with: Data(pollBuffer.prefix(required))) as? [String: Any] {
                    if state["mode"] != nil {
                        updateSnapshot(state, request: action.request_id)
                        if now >= nextView { nextView = now + 100; publishKVM() }
                    }
                    else if state["config"] != nil {
                        adoptConfig(state)
                        configRequests.removeValue(forKey: action.request_id)?(nil)
                    } else if state["trusted"] != nil {
                        adoptDevices(state, request: action.request_id)
                        if pending[action.request_id] != nil {
                            var data = devices
                            data["aliases"] = settings.devices.mapValues(\.alias)
                            data["onlineDeviceId"] = snapshot["peerId"] ?? NSNull()
                            complete(action.request_id, 0, data: data)
                        }
                    }
                }
            default: break
            }
        }
    }

    private func completed(_ id: UInt64, result: String) {
        if let callback = editorRequests.removeValue(forKey: id) {
            if result == "ok" || result == "busy" {
                // Deliver the latest revision before WebKit retries a conflicting layout.
                _ = send(["cmd": "devices"])
                guard let refresh = send(["cmd": "settings"]) else { callback("设备共享不可用"); return }
                configRequests[refresh] = { error in
                    callback(error ?? (result == "busy" ? "设置已变化，请刷新后重试" : nil))
                }
                queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    self?.configRequests.removeValue(forKey: refresh)?("请求已超时")
                }
            } else {
                callback(result == "invalid" ? "设置冲突或配对请求已结束" :
                    (result == "unauthorized" ? "设备未授权或配对被拒绝" : "无法保存设备共享设置"))
            }
            return
        }
        if id == switchRequestID {
            submittedSwitch?.completed(result)
            submittedSwitch = nil
            if result != "ok", acquiringAction != nil, capture?.target == requestedSwitch?.intent.target {
                attempt["endReason"] = result
                _ = restore(position: nil)
            }
            switchRequestID = 0
            requestedSwitch = nil
        }
        guard let entry = pending[id] else { return }
        let codes = ["ok": 0, "invalid": 2, "unauthorized": 4, "pin_changed": 4, "offline": 5, "busy": 5,
                     "transport": 5, "timed_out": 6, "cancelled": 6, "platform": 7, "storage": 1]
        let code = codes[result] ?? 1
        if code == 0 && (entry.request.cmd == "enable" || entry.request.cmd == "disable") {
            setSharingEnabled(entry.request.cmd == "enable")
        }
        if code == 0, entry.request.cmd == "switch", entry.request.target != "local" {
            guard let capture, capture.target == entry.targetPeer else { complete(id, 7); return }
            if cursor.owner != .remote {
                guard cursor.owner == .acquiring, capture.switchID == id else { complete(id, 7); return }
                pending[id]?.coreSucceeded = true
                nextStatus = 0
                return
            }
        }
        if entry.request.cmd == "return" || entry.request.target == "local" || entry.request.cmd == "disable" {
            let release = KVMIPC.now() &- localReturnAt < 150 &&
                snapshot["mode"] as? String != "local" ? "pending" : (snapshot["remoteRelease"] as? String ?? "n/a")
            complete(id, cursor.owner == .local && !cursor.warpFailed ? code : 7,
                     data: ["localInputRestored": true, "remoteRelease": release])
        } else {
            complete(id, code, data: entry.request.cmd == "switch" ? status() : [:], pinChanged: result == "pin_changed")
        }
    }

    private var switchRequestID: UInt64 = 0
    private var switchDeadline: UInt64 = 0
    private var activatingAction: UInt64?

    private func setSharingEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        updateSwitching()
        if !value { invalidate(); revoke() }
        let notify = onEnabled
        DispatchQueue.main.async { notify(value) }
    }

    private func updateSnapshot(_ state: [String: Any], request: UInt64) {
        let previousPeer = snapshot["edgePeerId"] as? String
        let previousReady = readyPeers(snapshot)
        snapshot = state
        if state["mode"] as? String != "receiving" { updateReturnCue() }
        if let value = state["enabled"] as? Bool, enabled != value {
            setSharingEnabled(value)
        } else if previousPeer != state["edgePeerId"] as? String || previousReady != readyPeers(state) {
            updateSwitching()
        }
        // Status replies already queued before Acquire may still describe the old lease.
        if let capture, request > capture.afterRequest, cursor.owner != .restoring, cursor.owner != .remote,
           !Self.matches(state, lease: capture.lease, target: capture.target) {
            attempt["endReason"] = "leaseChanged"
            _ = restore(position: nil, preservingSwitch: true)
            return
        }
        if state["mode"] as? String == "remote", let capture, request > capture.afterRequest,
           let peer = UUID(uuidString: capture.target) {
            let id = capture.target
            guard cursor.owner == .acquiring, activatingAction != capture.actionID else { return }
            let lease = capture.lease
            guard captureReady, capture.token == revocation.load(ordering: .acquiring) else {
                invalidate()
                revoke(reason: "captureRevoked")
                return
            }
            activatingAction = capture.actionID
            let peers = state["devices"] as? [String: [String: Any]]
            let motion = InputRouter.PointerMotion(percent: pointerPreferences.values[id],
                                                   platform: peers?[id]?["platform"] as? String)
            router.activateAsync(lease, peer: peer, pointer: motion) { [weak self] ok in
                self?.queue.async { [weak self] in self?.finishActivation(capture, ok: ok) }
            }
        }
    }

    private func finishActivation(_ expected: Capture, ok: Bool) {
        // A failed Quartz restore retains capture solely to retry cleanup.
        // Its late router callback must not commit or revoke a newer action.
        guard cursor.owner == .acquiring, expected.actionID != 0, activatingAction == expected.actionID,
              panelAction.load(ordering: .acquiring) == expected.actionID,
              let capture, capture.actionID == expected.actionID, capture.token == expected.token,
              capture.lease == expected.lease, capture.target == expected.target,
              attempt["result"] as? String == "awaitingAck" else { return }
        activatingAction = nil
        guard ok, captureReady, expected.token == revocation.load(ordering: .acquiring) else {
            invalidate()
            revoke(reason: "captureRevoked")
            return
        }
        cursor.commit()
        attempt["result"] = "remote"
        attempt["elapsedMs"] = KVMIPC.now() &- attemptStart
        if let id = capture.switchID, pending[id]?.coreSucceeded == true {
            complete(id, 0, data: status())
        }
    }

    static func matches(_ state: [String: Any], lease: InputRouter.Lease, target: String) -> Bool {
        let mode = state["mode"] as? String
        return (mode == "transitioning" || mode == "remote") &&
            state["peer"] as? String == target && state["generation"] as? UInt64 == lease.generation &&
            state["epoch"] as? UInt32 == lease.epoch
    }

    static func activationBudget(_ remaining: Int32) -> UInt64 {
        // Leave time for the platform result, Activate and Ack on this same lease.
        UInt64(max(0, Int(remaining) - 200))
    }

    private let panelAction = Atomic<UInt64>(0)
    private var attemptStart: UInt64 = 0

    private func acquire(_ action: KeyArcKvmAction, adjacent: String?) {
        let now = KVMIPC.now()
        let rev = revocation.load(ordering: .acquiring)
        let target = adjacent ?? requestedSwitch?.intent.target
        let seam = adjacent == nil ? requestedSwitch?.intent.seam : nil
        guard capture == nil, cursor.owner == .local else { acknowledge(action, false); return }
        let report = adjacent.map { beginSwitch(source: "adjacent", target: $0) } ?? submittedSwitch
        guard let report else { acknowledge(action, false); return }
        captureReport = report
        attemptStart = report.start
        let budget = Self.activationBudget(action.a)
        report.fields.merge(["action": action.action_id, "generation": action.generation, "epoch": action.epoch,
                             "remainingMs": action.a, "budgetMs": budget, "result": "preparing",
                             "elapsedMs": now &- attemptStart]) { _, new in new }
        guard !stopping, enabled, let target, SharingMenu.deviceEnabled(trusted[target]), captureReady, budget > 0,
              adjacent != nil || requestedSwitch?.revocation == rev,
              let point = CGEvent(source: nil)?.location,
              let display = topology.displays.first(where: { $0.rect.contains(point) }) ?? topology.displays.first else {
            if let blocker = captureBlock { report.reject(blocker) }
            else if budget == 0 { report.reject("leaseDeadline") }
            else { report.fields["result"] = "cancelled" }
            acknowledge(action, false)
            return
        }
        let lease = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
        let deadline = now + budget
        capture = Capture(lease: lease, actionID: action.action_id, token: rev, switchID: adjacent == nil ? switchRequestID : nil,
                          afterRequest: sequence, deadline: deadline,
                          target: target, entry: point, seam: seam)
        acquiringAction = action
        panelAction.store(action.action_id, ordering: .releasing)
        let current: () -> Bool = { [weak self] in
            self?.revocation.load(ordering: .acquiring) == rev &&
                self?.panelAction.load(ordering: .acquiring) == action.action_id
        }
        router.prepareAsync(lease, ifCurrent: current) { [weak self] ok in
            self?.queue.async { [weak self] in
                guard let self, self.acquiringAction?.action_id == action.action_id else { return }
                guard ok, current(), self.captureReady else {
                    self.revoke(reason: self.captureBlock ?? "routerCancelled")
                    return
                }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.captureWindow.open(actionID: action.action_id, until: deadline, current: current, lost: { [weak self] in
                        guard let self, current() else { return }
                        self.invalidate()
                        self.queue.async {
                            guard self.capture?.actionID == action.action_id, self.capture?.lease == lease,
                                  self.capture?.target == target else { return }
                            let remote = self.cursor.owner == .remote
                            self.revoke(reason: remote ? "lostAfterCapture" : "lostWhilePreparing")
                        }
                    }, report: { [weak self] report in
                        self?.queue.async { [weak self] in
                            self?.finishCapture(action, display: display.id, report: report, current: current)
                        }
                    })
                }
            }
        }
    }

    private func finishCapture(_ action: KeyArcKvmAction, display: CGDirectDisplayID,
                               report: CaptureWindow.Report, current: () -> Bool) {
        guard attempt["action"] as? UInt64 == action.action_id else { return }
        attempt["activation"] = report.activation
        attempt["workspaceResult"] = report.workspaceResult
        attempt["frontmost"] = report.frontmost
        attempt["active"] = report.active
        attempt["key"] = report.key
        attempt["foreground"] = report.result
        // The control queue watchdog may have already initiated rollback.
        if attempt["reason"] as? String == "foregroundTimeout",
           ["workspaceTimeout", "activationTimeout", "keyTimeout"].contains(report.result) {
            attempt["reason"] = report.result
        }
        guard acquiringAction?.action_id == action.action_id, let capture,
              capture.actionID == action.action_id, capture.target == attempt["target"] as? String,
              capture.lease == .init(generation: action.generation, epoch: action.epoch) else { return }
        guard report.result == "confirmed", report.active, report.key, report.frontmost, current(), !stopping,
              captureReady, KVMIPC.now() < capture.deadline else {
            revoke(reason: captureBlock ?? (report.result == "confirmed" ? "captureRevoked" : report.result))
            return
        }
        let acquired = cursor.acquire(display: display)
        attempt["quartz"] = cursor.results
        attempt["elapsedMs"] = KVMIPC.now() &- attemptStart
        guard acquired, current(), captureReady, KVMIPC.now() < capture.deadline else {
            revoke(reason: acquired ? "captureRevoked" : "quartzFailed")
            return
        }
        acquiringAction = nil
        attempt["result"] = "awaitingAck"
        acknowledge(action, true)
    }

    private func acknowledge(_ action: KeyArcKvmAction, _ ok: Bool) {
        guard let handle else { return }
        var result = KeyArcKvmPlatformResult(generation: action.generation, action_id: action.action_id,
                                            epoch: action.epoch, screen_gen: 0, flags: ok ? 1 : 0, tag: 0, reserved: 0)
        if keyarc_core_platform_result(handle, &result) != 0 { invalidate(); revoke() }
    }

    private func ask(_ prompt: Prompt) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.showPairInEditor() else { return }
            let alert = NSAlert()
            alert.messageText = L("配对请求")
            alert.informativeText = prompt.details()
            alert.addButton(withTitle: L("允许"))
            alert.addButton(withTitle: L("拒绝"))
            self.panel = (prompt.id, alert.window)
            let response = alert.runModal()
            guard self.panel?.id == prompt.id else { return }
            self.panel = nil
            self.queue.async {
                _ = self.send(["cmd": "approve", "id": prompt.id.uuidString, "allow": response == .alertFirstButtonReturn])
            }
        }
    }

    private func closePrompt(_ id: UUID) {
        guard let panel, panel.id == id else { return }
        self.panel = nil
        NSApp.abortModal()
        panel.window.orderOut(nil)
    }

    private enum Error: Swift.Error { case core }
}

// Main-thread state machine. Neither activation nor a key notification alone grants capture.
struct ForegroundGate {
    enum Phase { case idle, activating, keying, verifying, confirmed, finished }
    enum Effect: Equatable { case none, activate, makeKey, verify, confirmed, failed(String), lost }
    enum Event: Equatable {
        case start, active, key, nextTurn, resign, cancel, timeout, blocked(String)
        case opened(pid: pid_t?, error: Int?)
    }
    private(set) var phase = Phase.idle
    private(set) var workspaceResult = "notRequested"

    static func sessionBlock(inactive: String?, secure: Bool, session: [String: Any]?, loginWindow: Bool) -> String? {
        if let inactive { return inactive }
        if secure { return "secureInput" }
        guard !loginWindow, let session,
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true,
              session[kCGSessionUserIDKey as String] as? uid_t == getuid()
        else { return "inactiveSession" }
        return nil
    }

    mutating func step(_ event: Event, active: Bool, key: Bool, current: Bool = true,
                       frontmost: Bool = true) -> Effect {
        guard phase != .finished else { return .none }
        if phase == .confirmed {
            guard event == .resign || event == .cancel else { return .none }
            phase = .finished
            return event == .resign && current ? .lost : .none
        }
        if event == .timeout {
            phase = .finished
            if workspaceResult == "pending" { return .failed("workspaceTimeout") }
            return .failed(!active ? "activationTimeout" : !key ? "keyTimeout" : "foregroundTimeout")
        }
        guard current, event != .cancel else { phase = .finished; return .failed("cancelled") }
        if event == .resign { phase = .finished; return .failed("lostWhilePreparing") }
        if case .blocked(let reason) = event { phase = .finished; return .failed(reason) }
        if case .opened(let pid, let error) = event {
            guard workspaceResult == "pending" else { return .none }
            if let error {
                workspaceResult = "error(\(error))"
                phase = .finished
                return .failed("workspaceError")
            }
            guard pid == getpid() else {
                workspaceResult = pid == nil ? "missingProcess" : "differentProcess"
                phase = .finished
                return .failed("workspacePIDMismatch")
            }
            workspaceResult = "sameProcess"
            // Completion may follow both AppKit notifications. Always verify
            // on a fresh turn after the last prerequisite has arrived.
            guard phase == .keying, active, key else { return .none }
            phase = .verifying
            return .verify
        }
        switch (phase, event) {
        case (.idle, .start):
            phase = active ? .keying : .activating
            if !active { workspaceResult = "pending" }
            return active ? .makeKey : .activate
        case (.activating, .active) where active:
            phase = .keying
            return .makeKey
        case (.keying, .key) where active && key && workspaceResult != "pending":
            phase = .verifying
            return .verify
        case (.verifying, .nextTurn):
            guard active && key else { phase = .finished; return .failed("lostWhilePreparing") }
            guard frontmost else { phase = .finished; return .failed("notFrontmost") }
            phase = .confirmed
            return .confirmed
        default: return .none
        }
    }
}

// LaunchServices can deliver the reopen and activation after cancellation.
// Only a background open needs to return focus. A newer panel supersedes the old
// return, but each outstanding reopen still has its own one-shot guard.
struct CaptureFocus {
    // Only the verified sender can settle a self-open. An anonymous event
    // may be unrelated, so it can spend only a short-lived fallback.
    private var pendingSelf = 0
    private var anonymousDeadlines: [UInt64] = []
    private static let fallbackLimit = 32
    private(set) var returnAction: UInt64?
    private(set) var until: UInt64 = 0
    private var becameActive = false

    mutating func begin(_ id: UInt64, deadline: UInt64, now: UInt64) {
        returnAction = id
        becameActive = false
        // Grace only for cleanup, never for admitting a capture.
        until = deadline + 1500
        if pendingSelf < Int.max { pendingSelf += 1 }
        anonymousDeadlines.removeAll { $0 <= now }
        if anonymousDeadlines.count == Self.fallbackLimit { anonymousDeadlines.removeFirst() }
        anonymousDeadlines.append(until)
    }

    mutating func consumeReopen(now: UInt64, panelOpen: Bool, senderPID: pid_t?, tagged: Bool = false) -> Bool {
        anonymousDeadlines.removeAll { $0 <= now }
        if tagged || (senderPID ?? 0) > 0 {
            if (tagged || senderPID == getpid()), pendingSelf > 0 {
                pendingSelf -= 1
                // Attribute to the oldest open first. Its fallback may have
                // expired or been used already. Keep newer fallbacks intact.
                if anonymousDeadlines.count > pendingSelf { anonymousDeadlines.removeFirst() }
                return true
            }
        } else if !anonymousDeadlines.isEmpty {
            anonymousDeadlines.removeFirst()
            return true
        }
        if tagged || panelOpen { return true }
        returnAction = nil
        return false
    }

    // Keep the original editor out of AppKit's activation order until
    // the capture and any late foreground return have both settled.
    static func shouldParkEditor(visible: Bool, miniaturized: Bool, active: Bool) -> Bool {
        visible && !miniaturized && !active
    }

    func canRestoreEditor(panelOpen: Bool, active: Bool, frontmost: Bool) -> Bool {
        !panelOpen && returnAction == nil && !active && !frontmost
    }

    mutating func activated() { becameActive = true }
    mutating func relinquish() { returnAction = nil }

    mutating func shouldReturn(_ id: UInt64, now: UInt64, ownsFocus: Bool, late: Bool) -> Bool {
        guard returnAction == id else { return false }
        if late && now >= until { returnAction = nil; return false }
        if ownsFocus { returnAction = nil; return true }
        if becameActive || late || now >= until { returnAction = nil }
        return false
    }
}

private final class CaptureWindow: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel { override var canBecomeKey: Bool { true } }
    struct Report {
        let result: String
        let activation: String
        let workspaceResult: String
        let active: Bool
        let key: Bool
        let frontmost: Bool
    }
    private var window: Panel?
    private(set) var actionID: UInt64?
    private var prior: NSRunningApplication?
    private var focus = CaptureFocus()
    private static let captureKeyword: AEKeyword = 0x4B414350 // KACP
    private weak var editor: NSWindow?
    private weak var parkedEditor: NSWindow?
    private var editorRestored: () -> Void = {}
    private var inactive = Set<String>()
    private var gate = ForegroundGate()
    private var activation = "notRequested"
    private var deadline: UInt64 = 0
    private var current: (() -> Bool)?
    private var report: ((Report) -> Void)?
    private var lost: (() -> Void)?

    private var frontmost: Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() }

    func setSessionActive(_ active: Bool, source: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        if active {
            inactive.remove(source)
            restoreEditorIfPossible()
        } else { inactive.insert(source); focus.relinquish(); prior = nil }
    }

    private var sessionBlock: String? {
        return ForegroundGate.sessionBlock(inactive: inactive.first, secure: IsSecureEventInputEnabled(),
            session: CGSessionCopyCurrentDictionary() as? [String: Any],
            loginWindow: NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.loginwindow")
    }

    func setEditor(_ editor: NSWindow?, restored: @escaping () -> Void) {
        // A user request to show or close settings supersedes deferred work.
        parkedEditor = nil
        self.editor = editor
        editorRestored = restored
        if editor != nil { focus.relinquish(); prior = nil }
    }

    func restoreEditorIfPossible() {
        guard inactive.isEmpty, let parkedEditor, editor === parkedEditor,
              focus.canRestoreEditor(panelOpen: window != nil, active: NSApp.isActive, frontmost: frontmost) else { return }
        self.parkedEditor = nil
        guard !parkedEditor.isVisible, !parkedEditor.isMiniaturized else { return }
        parkedEditor.order(.below, relativeTo: 0)
        editorRestored()
    }

    func consumeReopen() -> Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let sender = event?.attributeDescriptor(forKeyword: keySenderPIDAttr)
        let tagged = event?.paramDescriptor(forKeyword: Self.captureKeyword)?.booleanValue == true
        return focus.consumeReopen(now: KVMIPC.now(), panelOpen: window != nil, senderPID: sender?.int32Value, tagged: tagged)
    }

    func frontmostChanged(_ app: NSRunningApplication) {
        defer { restoreEditorIfPossible() }
        guard focus.returnAction != nil, app.processIdentifier != getpid(),
              NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier,
              app.processIdentifier != prior?.processIdentifier else { return }
        // The user selected another app while LaunchServices was pending.
        // If a delayed activation displaces it, return there, not to the old app.
        prior = app
        if window != nil { handle(.resign) }
    }

    func returnLateActivation() {
        guard window == nil, let id = focus.returnAction else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window == nil, self.focus.returnAction == id else { return }
            self.restoreFocus(id, late: true)
        }
    }

    private func restoreFocus(_ id: UInt64, late: Bool) {
        defer { restoreEditorIfPossible() }
        guard focus.returnAction == id else { return }
        let owns = NSApp.isActive && frontmost && (!late || NSApp.keyWindow == nil) && sessionBlock == nil
        if focus.shouldReturn(id, now: KVMIPC.now(), ownsFocus: owns, late: late),
           let prior, !prior.isTerminated, prior.processIdentifier != getpid() {
            prior.activate(options: [])
        }
        if focus.returnAction == nil { prior = nil }
    }

    func open(actionID: UInt64, until deadline: UInt64, current: @escaping () -> Bool,
              lost: @escaping () -> Void, report: @escaping (Report) -> Void) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard window == nil, current(), KVMIPC.now() < deadline else {
            report(Report(result: current() && KVMIPC.now() >= deadline ? "foregroundTimeout" : "cancelled",
                          activation: "notRequested", workspaceResult: "notRequested", active: NSApp.isActive,
                          key: false, frontmost: frontmost))
            return
        }
        self.actionID = actionID
        self.deadline = deadline
        self.current = current
        self.lost = lost
        self.report = report
        gate = ForegroundGate()
        activation = "notRequested"
        focus.relinquish()
        prior = nil
        if let reason = sessionBlock {
            self.actionID = nil
            finish(reason, active: NSApp.isActive, key: false)
            self.current = nil
            self.lost = nil
            restoreEditorIfPossible()
            return
        }
        let panel = Panel(contentRect: CGRect(x: 0, y: 0, width: 2, height: 2),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        panel.level = .floating
        panel.hasShadow = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isExcludedFromWindowsMenu = true
        panel.delegate = self
        window = panel
        NotificationCenter.default.addObserver(self, selector: #selector(activated),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        NotificationCenter.default.addObserver(self, selector: #selector(resigned),
                                               name: NSApplication.didResignActiveNotification, object: NSApp)
        panel.orderFront(nil)
        if NSApp.isActive { activation = "alreadyActive" }
        handle(.start)
        let remaining = deadline - min(deadline, KVMIPC.now())
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(remaining))) {
            [weak self, weak panel] in
            guard let self, let panel, self.window === panel else { return }
            self.handle(.timeout)
        }
    }

    private func requestActivation(_ panel: Panel) {
        let workspace = NSWorkspace.shared
        guard KVMController.hasInputPermission() else { handle(.blocked("accessibility")); return }
        guard let actionID, let app = workspace.frontmostApplication,
              app.processIdentifier != getpid(), !app.isTerminated,
              let url = NSRunningApplication.current.bundleURL,
              url.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL,
              url.pathExtension == "app" else { handle(.blocked("activationUnavailable")); return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        cfg.createsNewApplicationInstance = false
        cfg.allowsRunningApplicationSubstitution = false
        cfg.promptsUserIfNeeded = false
        cfg.addsToRecentItems = false
        // LaunchServices may proxy the sender PID. Identify our own reopen
        // even if it arrives after cancellation or the anonymous grace period.
        let reopen = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEReopenApplication,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: getpid()),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        reopen.setParam(NSAppleEventDescriptor(boolean: true), forKeyword: Self.captureKeyword)
        cfg.appleEvent = reopen
        guard current?() == true, KVMIPC.now() < deadline else { handle(.cancel); return }
        // Reopen suppression alone cannot prevent AppKit from raising an
        // already ordered settings window during a background activation.
        if let editor, CaptureFocus.shouldParkEditor(visible: editor.isVisible, miniaturized: editor.isMiniaturized,
                                                     active: NSApp.isActive) {
            parkedEditor = editor
            editor.orderOut(nil)
        }
        prior = app
        focus.begin(actionID, deadline: deadline, now: KVMIPC.now())
        activation = "NSWorkspace.openApplication"
        workspace.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { [weak self, weak panel] app, error in
            DispatchQueue.main.async {
                guard let self, let panel, self.window === panel, self.actionID == actionID else { return }
                self.handle(.opened(pid: app?.processIdentifier, error: (error as NSError?)?.code))
            }
        }
    }

    private func handle(_ event: ForegroundGate.Event) {
        guard let panel = window else { return }
        let active = NSApp.isActive
        let key = panel.isKeyWindow
        let expired = gate.phase != .confirmed && KVMIPC.now() >= deadline
        var input = expired ? ForegroundGate.Event.timeout : event
        if !expired, event == .start || event == .active || event == .nextTurn,
           let blocker = sessionBlock { input = .blocked(blocker) }
        switch gate.step(input, active: active, key: key, current: current?() == true, frontmost: frontmost) {
        case .activate: requestActivation(panel)
        case .makeKey:
            panel.makeKey()
            handle(.key)
        case .verify:
            DispatchQueue.main.async { [weak self, weak panel] in
                guard let self, let panel, self.window === panel else { return }
                self.handle(.nextTurn)
            }
        case .confirmed: finish("confirmed", active: active, key: key)
        case .failed(let reason): finish(reason, active: active, key: key)
        case .lost: lost?()
        case .none: break
        }
    }

    private func finish(_ result: String, active: Bool, key: Bool) {
        let callback = report
        report = nil
        let workspaceResult = activation == "notRequested" ? "notRequested" : gate.workspaceResult
        callback?(Report(result: result, activation: activation, workspaceResult: workspaceResult,
                         active: active, key: key, frontmost: frontmost))
    }

    @objc private func activated() { focus.activated(); handle(.active) }
    @objc private func resigned() { handle(.resign) }
    func windowDidBecomeKey(_ notification: Notification) {
        if notification.object as? Panel === window { handle(.key) }
    }
    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? Panel === window { handle(.resign) }
    }

    func close(actionID: UInt64) {
        guard self.actionID == actionID, let panel = window else { return }
        self.actionID = nil
        NotificationCenter.default.removeObserver(self)
        handle(.cancel)
        if let key = NSApp.keyWindow, key !== panel { focus.relinquish() }
        panel.delegate = nil
        panel.orderOut(nil)
        window = nil
        current = nil
        lost = nil
        restoreFocus(actionID, late: false)
        if focus.returnAction == actionID {
            let remaining = focus.until - min(focus.until, KVMIPC.now())
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(Int(remaining))) { [weak self] in
                guard let self, self.window == nil, self.focus.returnAction == actionID else { return }
                self.focus.relinquish()
                self.prior = nil
                self.restoreEditorIfPossible()
            }
        }
    }
}

enum KVMIdentity {
    enum Failure: String, Error {
        case identityUnsafe, identityStorage, identityCorrupt
    }

    private static let filename = "identity.json"
    private static let limit = 4096

    static func createCore(in folder: URL, defaultDeviceName: String) throws -> OpaquePointer {
        guard let parent = KVMIPC.openPrivateDirectory(folder.deletingLastPathComponent().path, create: true)
        else { throw Failure.identityUnsafe }
        defer { close(parent) }
        guard let directory = KVMIPC.openPrivateDirectory(folder.lastPathComponent, relativeTo: parent, create: true)
        else { throw Failure.identityUnsafe }
        defer { close(directory) }

        var data = try loadOrCreate(directory)
        defer { data.resetBytes(in: data.indices) }
        guard var options = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(options.keys) == ["certificateDer", "privateKeyPkcs8"] else { throw Failure.identityCorrupt }
        options["configPath"] = folder.appendingPathComponent("kvm.json").path
        options["trustPath"] = folder.appendingPathComponent("trust.json").path
        options["defaultDeviceName"] = defaultDeviceName
        var json = try JSONSerialization.data(withJSONObject: options)
        defer { json.resetBytes(in: json.indices) }
        var core: OpaquePointer?
        let status = json.withUnsafeBytes {
            keyarc_core_create($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &core)
        }
        guard status == 0, let core else { throw Failure.identityCorrupt }
        return core
    }

    private static func loadOrCreate(_ directory: Int32, allowCreation: Bool = true) throws -> Data {
        let file = openat(directory, filename, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        if file >= 0 {
            defer { close(file) }
            var info = stat()
            guard fstat(file, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  info.st_uid == getuid(), info.st_nlink == 1, info.st_mode & 0o7777 == 0o600
            else { throw Failure.identityUnsafe }
            guard info.st_size > 0, info.st_size <= limit else { throw Failure.identityCorrupt }
            var data = Data(count: Int(info.st_size))
            try data.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                var offset = 0
                while offset < bytes.count {
                    let count = read(file, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    guard count > 0 else { throw Failure.identityStorage }
                    offset += count
                }
            }
            return data
        }
        guard errno == ENOENT, allowCreation else { throw Failure.identityUnsafe }

        var data = Data(count: limit)
        var length = 0
        let generated = data.withUnsafeMutableBytes {
            keyarc_core_generate_identity($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &length)
        }
        guard generated == 0, length > 0, length <= limit else { throw Failure.identityStorage }
        data.count = length
        let temporary = ".identity-\(UUID().uuidString).tmp"
        let output = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw Failure.identityStorage }
        defer { close(output) }
        var published = false
        defer { if !published { unlinkat(directory, temporary, 0) } }
        guard fchmod(output, 0o600) == 0 else { throw Failure.identityStorage }
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            var offset = 0
            while offset < bytes.count {
                let count = write(output, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw Failure.identityStorage }
                offset += count
            }
        }
        guard fsync(output) == 0 else { throw Failure.identityStorage }
        guard renameatx_np(directory, temporary, directory, filename, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { return try loadOrCreate(directory, allowCreation: false) }
            throw Failure.identityStorage
        }
        published = true
        return data
    }
}
