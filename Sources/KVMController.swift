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

final class KVMController {
    private var universalControlActive = false
    private var nextHIDCheck: UInt64 = 0
    private var knownMacs = Set<String>()
    private var returnOverlay: KVMEdgeOverlay? // main thread
    private let cueToken = Atomic<UInt64>(0)
    private var showingReturnCue = false
    var capturePanelOpen: Bool { captureWindow.isOpen } // main thread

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
        var hotkeys = Keys(emergency: .init(mods: ["control", "option", "command"], hid: 0x29), targets: [:])
        var devices: [String: Device] = [:]
        var listenPort: UInt16 = 47823
    }

    private struct Capture {
        let lease: InputRouter.Lease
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

    private struct Prompt: Decodable {
        let id: UUID
        let peerName: String
        let peerFingerprint: String
        let localFingerprint: String
        let direction: String
        let incoming: Bool
    }

    private let router: InputRouter
    private let queue = DispatchQueue(label: "local.keyarc.kvm.control", qos: .userInteractive,
                                      autoreleaseFrequency: .workItem)
    private let path = NWPathMonitor()
    private let displayGeneration = Atomic<UInt32>(1)
    private let revocation = Atomic<UInt64>(0)
    private let emergencyCode = Atomic<Int32>(-1)
    private let injector = MacInputInjector()
    private let cursor = CursorCoordinator(backend: QuartzCursor())
    private lazy var hotkey = KVMHotKey { [weak self] in self?.emergencyReturn() }
    private let recordingShortcut = Atomic<Bool>(false)
    private var registeredKey: InputRouter.Hotkey?
    private lazy var captureWindow = CaptureWindow { [weak self] in self?.emergencyReturn() }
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
    private var settings = Settings()
    private var lastError: String?
    private var identityError: String?
    private var localReturnAt: UInt64 = 0
    private var panel: (id: UUID, window: NSWindow)?
    private var capturePolicy = CapturePolicy.default
    private var usingCaptureWindow = false
    private var pending: [UInt64: Pending] = [:]
    private var replies: [String: (request: KVMIPC.Request, value: [String: Any], until: UInt64)] = [:]
    private let onEnabled: (Bool) -> Void

    static let editorActions: Set<String> = [
        "kvm.state", "kvm.enable", "kvm.disable", "kvm.pair", "kvm.allow", "kvm.deny",
        "kvm.forget", "kvm.switch", "kvm.return", "kvm.saveSettings", "kvm.saveLayout", "kvm.doctor",
        "kvm.recheck",
    ]

    var onViewState: ([String: Any]) -> Void = { _ in }
    var showPairInEditor: () -> Bool = { false }
    private var editorConfig: [String: Any] = [:]
    private var editorPair: [String: Any]?
    private var lastViewData: Data?
    private var editorRequests: [UInt64: (String?) -> Void] = [:]
    private var configRequests: [UInt64: (String?) -> Void] = [:]

    func editorRequest(_ body: [String: Any], reply: @escaping (String?) -> Void) {
        guard let action = body["action"] as? String, Self.editorActions.contains(action) else {
            reply("无法识别此操作。")
            return
        }
        let callback: (String?) -> Void = { error in DispatchQueue.main.async { reply(error) } }
        queue.async { [self] in
            guard handle != nil else {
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
                self.command(request, connection: connection) { response in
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
            case "forget":
                guard let target = body["target"] as? String, let id = UUID(uuidString: target) else {
                    callback("请求参数无效")
                    return
                }
                submitEditor(["cmd": "forget", "peer": id.uuidString], callback)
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

    private func submitEditor(_ request: [String: Any], _ callback: @escaping (String?) -> Void) {
        guard editorRequests.count < 16, let id = send(request) else { callback("设备共享不可用"); return }
        editorRequests[id] = callback
        queue.asyncAfter(deadline: .now() + .seconds(4)) { [weak self] in
            self?.editorRequests.removeValue(forKey: id)?("请求已超时")
        }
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
         "nativeCaptureWindow": capturePolicy.rawValue,
         "universalControlActive": universalControlActive,
         "otherMac": !knownMacs.isEmpty || discovered.contains(where: UniversalControl.isMac) || trusted.values.contains(where: UniversalControl.isMac),
         "tlsPins": snapshot["trustError"] as? Bool == true ? "invalid" : "available",
         "cursorOwner": cursor.owner.rawValue, "warpFailed": cursor.warpFailed,
         "discovery": Self.discoveryReady(enabled: enabled && (editorConfig["discovery"] as? [String: Bool])?["mdns"] != false, listening: snapshot["listening"],
                                          discoveryError: snapshot["discoveryError"] as? Bool == true),
         "firewall": "unknown"]
    }

    private func publishKVM() {
        var config = editorConfig
        if !config.isEmpty { config["enabled"] = enabled }
        let state: [String: Any] = [
            "role": settings.role, "capabilities": ["pair", "return"] + (settings.controls ? ["capture"] : [])
                + (settings.receives ? ["receive"] : []),
            "platform": "macos", "permissionGranted": hasCapturePermission,
            "needsPermission": !hasCapturePermission,
            "inputMonitoring": CGPreflightListenEventAccess(),
            "receiveDisplayId": receiveDisplay?.stableID as Any? ?? NSNull(),
            "localScreen": snapshot["localScreen"] ?? NSNull(), "peerScreen": snapshot["peerScreen"] ?? NSNull(), "available": handle != nil,
            "configRevision": config["revision"] ?? 0, "config": config, "localDevice": config["deviceName"] ?? "KeyArc",
            "inputMode": status()["mode"] ?? "local", "cursorOwner": cursor.owner.rawValue,
            "activeDeviceId": status()["activeDeviceId"] ?? NSNull(), "phase": snapshot["state"] ?? "offline",
            "reason": (identityError ?? lastError) as Any? ?? NSNull(), "devices": devices, "onlineDeviceId": snapshot["peerId"] ?? NSNull(),
            "pendingPair": editorPair as Any? ?? NSNull(), "diagnostics": diagnostics(),
            "displays": localDisplays(),
            "deviceStates": snapshot["devices"] ?? [:],
            "handoffTarget": snapshot["handoffTarget"] ?? NSNull(),
            "topology": ["ready": topologyReady, "generation": displayGeneration.load(ordering: .acquiring)],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]), data != lastViewData else { return }
        lastViewData = data
        let notify = onViewState
        DispatchQueue.main.async { notify(state) }
    }

    private func adoptConfig(_ value: [String: Any]) {
        guard let config = value["config"] as? [String: Any] else { return }
        editorPair = value["pendingPair"] as? [String: Any]
        guard config["revision"] as? UInt64 != editorConfig["revision"] as? UInt64,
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
    func simulateSavedConfig(_ config: [String: Any], display: KVMTopology.Display, snapshot: [String: Any]) {
        self.snapshot = snapshot
        topology = KVMTopology(displays: [display], side: .left, corners: 24)
        topologyGeneration = displayGeneration.load(ordering: .acquiring)
        enabled = true
        lastReady = true
        adoptConfig(["config": config])
    }
    #endif

    init(router: InputRouter, onEnabled: @escaping (Bool) -> Void) {
        self.router = router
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
        if !recordingShortcut.load(ordering: .acquiring) {
            emergencyCode.store(hotkey.register(key), ordering: .releasing)
        }
    }

    func setShortcutRecording(_ active: Bool) {
        guard let key = registeredKey, recordingShortcut.exchange(active, ordering: .acquiringAndReleasing) != active else { return }
        if active {
            emergencyCode.store(-1, ordering: .releasing)
            hotkey.stop()
        } else {
            registerEmergency(key)
        }
        queue.async { [self] in updateReadiness() }
    }

    func start() {
        guard ipc != nil else { return }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let folder = support.appendingPathComponent("KeyArc/KVM", isDirectory: true)
        let config = folder.appendingPathComponent("kvm.json")
        let inputSettings = (try? Data(contentsOf: config)).flatMap {
            try? JSONDecoder().decode(Settings.self, from: $0)
        } ?? Settings()
        capturePolicy = CapturePolicy(UserDefaults.standard.object(forKey: "kvmNativeCaptureWindow") as? Bool)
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
            if settings.receives && canRelease { _ = injector.releaseAll() }
            revoke()
        }
    }

    func updateScrollSettings(natural: Bool, reverse: Bool) {
        queue.async { [self] in
            injector.systemNaturalScroll = natural
            injector.reverseMouseScroll = reverse
        }
    }

    func setSessionActive(_ active: Bool, source: String) {
        if !active { invalidate() }
        queue.async { [self] in
            let wasActive = inactive.isEmpty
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
        let core = queue.sync {
            stopping = true
            router.observeReceiver(0) { _ in }
            router.returnLocal()
            for _ in 0..<3 where cursor.owner != .local { _ = restore(position: nil) }
            return handle
        }
        returnOverlay?.dismiss()
        captureWindow.close()
        guard let core else { return }
        _ = keyarc_core_stop(core)
        queue.sync {
            timer?.cancel()
            timer = nil
            path.cancel()
            router.attach(send: { _ in .failed }, revoked: {})
            _ = injector.releaseAll()
            _ = keyarc_core_destroy(core)
            handle = nil
        }
    }

    private func revoke(reason: String? = nil) {
        updateReturnCue()
        if let reason { lastError = reason }
        _ = restore(position: nil)
        _ = send(["cmd": "return"])
    }

    private func restore(position: UInt16?, preservingSwitch: Bool = false, destination: KVMTopology.Destination? = nil) -> Bool {
        router.restoreAsync()
        if capture != nil { localReturnAt = KVMIPC.now() }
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
            live.returnPoint(entry: state.entry, seam: state.seam, position: position, primary: CGMainDisplayID())
        }
        let ok = cursor.restore(point: point, fallbackDisplay: CGMainDisplayID(), validDisplays: Set(live.displays.map(\.id)))
        if cursor.owner == .local {
            capture = nil
            if !preservingSwitch { requestedSwitch = nil }
            if usingCaptureWindow {
                usingCaptureWindow = false
                DispatchQueue.main.async { [weak self] in self?.captureWindow.close() }
            }
        } else {
            retryRestore = KVMIPC.now() + 100
        }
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
    private var captureReady: Bool {
        settings.controls && inactive.isEmpty && topologyReady && router.healthy && emergencyCode.load(ordering: .acquiring) == 0
            && hasCapturePermission && !IsSecureEventInputEnabled()
    }

    private func rebuildTopology() {
        readTopology()
        updateSwitching()
    }

    private func readTopology() {
        let generation = displayGeneration.load(ordering: .acquiring)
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
        return Set(peers.compactMap { id, peer in peer["peerReady"] as? Bool == true ? id : nil })
    }

    static func targetShortcuts(_ configured: [String: InputRouter.Hotkey], enabled: Bool,
                                coreAvailable: Bool) -> [(String, InputRouter.Hotkey)] {
        guard enabled && coreAvailable else { return [] }
        return configured.map { ($0.key, $0.value) }
    }

    private func updateSwitching() {
        let layout = settings.topology ?? KVMTopology.Layout()
        let legacy = layout.usesLegacyEdge
        let peer = legacy ? snapshot["edgePeerId"] as? String : nil
        let routes = enabled && lastReady && !legacy
            ? topology.routes(layout, primary: CGMainDisplayID(), corners: settings.edge.cornerDp,
                              ready: readyPeers(snapshot)) : []
        let switchingTopology = legacy ? topology : KVMTopology(displays: topology.displays, seams: routes.map(\.seam))
        let config = InputRouter.Switching(emergency: settings.hotkeys.emergency,
            shortcuts: Self.targetShortcuts(settings.hotkeys.targets, enabled: enabled && settings.controls, coreAvailable: handle != nil),
            edge: settings.edge, topology: switchingTopology, edgePeer: enabled && lastReady ? peer : nil, routes: routes,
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
                    _ = self.switchTo(intent)
                }
            }
        }
    }

    private var receiveDisplay: KVMTopology.Display? {
        topology.displays.first(where: { $0.stableID == settings.preferredReceiveDisplayId || String($0.id) == settings.preferredReceiveDisplayId })
            ?? topology.displays.first(where: { $0.id == CGMainDisplayID() })
            ?? topology.displays.first
    }

    private var canRelease: Bool {
        inactive.isEmpty && hasCapturePermission && !IsSecureEventInputEnabled()
    }

    private var receiveReady: Bool {
        settings.receives && topologyReady && receiveDisplay != nil && canRelease
            && emergencyCode.load(ordering: .acquiring) == 0
    }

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

    private func updateReadiness() {
        guard let handle else { return }
        let secure = IsSecureEventInputEnabled()
        let ready = captureReady
        let receiver = receiveReady
        let generation = displayGeneration.load(ordering: .acquiring)
        guard ready != lastReady || receiver != lastReceiveReady || advertisedGeneration != generation else { return }
        if (lastReady && !ready) || (lastReceiveReady && !receiver) {
            invalidate()
            let recording = recordingShortcut.load(ordering: .acquiring)
            revoke(reason: secure ? "secureInput" : recording ? nil : "platformUnavailable")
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
        if canRelease { injector.releaseIfCurrent(generation) }
        nextStatus = 0
    }

    private func receiveAction(_ action: KeyArcKvmAction, at now: UInt64) {
        let ticket = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
        if action.tag == 1 {
            guard receiveReady, settings.receives, enabled, !stopping, let display = receiveDisplay,
                  let edge = UInt8(exactly: action.a), let position = UInt16(exactly: action.b),
                  UInt32(bitPattern: action.c) == topologyGeneration else {
                acknowledge(action, false)
                return
            }
            acknowledge(action, injector.prepare(ticket, edge: edge, position: position,
                                                  display: display, settings: settings.edge))
            return
        }
        guard action.tag == 5 ? canRelease : (receiveReady && settings.receives && enabled && !stopping) else {
            advertisedGeneration = 0
            acknowledge(action, false)
            return
        }
        let (ok, returned) = injector.apply(action, topology: topology, settings: settings.edge, at: now)
        if !ok || action.tag == 5 || action.c == 2 || action.c == 3 {
            updateReturnCue(show: ok && action.tag == 4 && action.c == 3 && returned == nil)
        }
        acknowledge(action, ok)
        if !ok { advertisedGeneration = 0 }
        if let (side, position) = returned {
            send(["cmd": "platform_edge", "generation": action.generation, "epoch": action.epoch,
                  "edge": side.rawValue, "position": position])
        }
    }

    private func switchTo(_ intent: InputRouter.SwitchIntent) -> UInt64? {
        guard captureReady, enabled, cursor.owner != .restoring,
              intent.displayGeneration == topologyGeneration else { return nil }
        guard switchRequestID == 0, cursor.owner != .acquiring else { return nil }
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
        if let id {
            switchRequestID = id
            switchDeadline = KVMIPC.now() + 3150
            requestedSwitch = (target, revocation.load(ordering: .acquiring))
        }
        return id
    }

    private func command(_ request: KVMIPC.Request, connection: KVMIPC.Connection,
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
        guard handle != nil, !stopping else { finish(3); return }

        let command: String = request.cmd == "switch" && request.target == "local" ? "return" : request.cmd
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
            guard !settings.controls || emergencyCode.load(ordering: .acquiring) == 0 else { finish(7); return }
            coreID = send(["cmd": "enable"])
        case "pair", "switch":
            guard enabled, inactive.isEmpty else { finish(7); return }
            guard let target = request.target else { finish(2); return }
            let matches = KVMIPC.matchingDevices(target, aliases: settings.devices.mapValues(\.alias),
                                                trusted: trusted, discovered: discovered)
            if matches.count > 1 { finish(2); return }
            let match = matches.first
            if command == "switch" {
                guard captureReady else { finish(7); return }
                guard let match else { finish(2); return }
                guard trusted[match] != nil else { finish(4); return }
                targetPeer = match
                coreID = switchTo(.init(target: match, seam: nil, position: 0, displayGeneration: topologyGeneration))
            } else {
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
            : (cursor.owner == .acquiring ? "transitioning" : "local")
        if cursor.owner == .remote, let capture { value["activeDeviceId"] = capture.target }
        else { value["activeDeviceId"] = receiving ? (snapshot["peer"] ?? NSNull()) : NSNull() }
        value["displays"] = localDisplays()
        value["topologyReady"] = topologyReady
        value["displayGeneration"] = displayGeneration.load(ordering: .acquiring)
        value["available"] = (captureReady || receiveReady) && enabled
        value["permissions"] = ["capture": hasCapturePermission, "secureInput": IsSecureEventInputEnabled()]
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
            if now >= nextReadiness {
                nextReadiness = now + (capture == nil && snapshot["mode"] as? String != "receiving" ? 100 : 20)
                updateReadiness()
            }
            if cursor.owner == .restoring && now >= retryRestore { _ = restore(position: nil, preservingSwitch: true) }
            if switchRequestID != 0 && now >= switchDeadline {
                let expired = switchRequestID
                switchRequestID = 0
                requestedSwitch = nil
                send(["cmd": "cancel", "request": expired])
                if cursor.owner == .acquiring { invalidate(); revoke(reason: "switchDeadline") }
            }
            if now >= nextStatus {
                nextStatus = now + (cursor.owner == .acquiring || switchRequestID != 0 ? 5 : 100)
                _ = send(["cmd": "status"])
            }
            if now >= devicesAt {
                devicesAt = now + 500
                _ = send(["cmd": "devices"])
                _ = send(["cmd": "settings"])
            }
            for (id, entry) in pending where now >= entry.deadline || !entry.connection.active {
                _ = send(["cmd": "cancel", "request": id])
                if entry.request.cmd == "switch" && entry.request.target != "local" && cursor.owner != .remote {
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
                updateReturnCue()
                router.observeReceiver(action.generation) { [weak self] generation in
                    self?.queue.async { [weak self] in self?.localYield(generation) }
                }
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
                        updateSnapshot(state)
                        if now >= nextView { nextView = now + 100; publishKVM() }
                    }
                    else if state["config"] != nil {
                        adoptConfig(state)
                        configRequests.removeValue(forKey: action.request_id)?(nil)
                    } else if state["trusted"] != nil {
                        devices = state
                        knownMacs.formIntersection(trusted.keys)
                        for peer in discovered where UniversalControl.isMac(peer) {
                            if let id = peer["id"] as? String, trusted[id] != nil { knownMacs.insert(id) }
                        }
                        updateSwitching()
                        publishKVM()
                        if pending[action.request_id] != nil {
                            var data = state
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
            if result == "ok" {
                _ = send(["cmd": "devices"])
                guard let refresh = send(["cmd": "settings"]) else { callback("设备共享不可用"); return }
                configRequests[refresh] = callback
                queue.asyncAfter(deadline: .now() + .seconds(2)) { [weak self] in
                    self?.configRequests.removeValue(forKey: refresh)?("请求已超时")
                }
            } else {
                callback(result == "invalid" ? "设置冲突或配对请求已结束" :
                    (result == "busy" ? "设置已变化，请刷新后重试" : "无法保存设备共享设置"))
            }
            return
        }
        if id == switchRequestID {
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
            pending[id]?.coreSucceeded = true
            if cursor.owner != .remote || capture?.target != entry.targetPeer { nextStatus = 0; return }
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
    private var activating: InputRouter.Lease?

    private func setSharingEnabled(_ value: Bool) {
        guard enabled != value else { return }
        enabled = value
        updateSwitching()
        if !value { invalidate(); revoke() }
        let notify = onEnabled
        DispatchQueue.main.async { notify(value) }
    }

    private func updateSnapshot(_ state: [String: Any]) {
        let previousPeer = snapshot["edgePeerId"] as? String
        let previousReady = readyPeers(snapshot)
        snapshot = state
        if state["mode"] as? String != "receiving" { updateReturnCue() }
        if let value = state["enabled"] as? Bool, enabled != value {
            setSharingEnabled(value)
        } else if previousPeer != state["edgePeerId"] as? String || previousReady != readyPeers(state) {
            updateSwitching()
        }
        if state["mode"] as? String == "remote", let capture,
           capture.lease.generation == state["generation"] as? UInt64,
           capture.lease.epoch == state["epoch"] as? UInt32,
           let id = state["peer"] as? String, let peer = UUID(uuidString: id) {
            guard cursor.owner == .acquiring, activating != capture.lease else { return }
            let lease = capture.lease
            guard captureReady else { invalidate(); revoke(reason: "captureRevoked"); return }
            activating = lease
            let token = revocation.load(ordering: .acquiring)
            router.activateAsync(lease, peer: peer) { [weak self] ok in
                guard let self else { return }
                self.queue.async {
                    if self.activating == lease { self.activating = nil }
                    guard self.capture?.lease == lease else { return }
                    if ok && self.captureReady && token == self.revocation.load(ordering: .acquiring) {
                        self.cursor.commit()
                        for (id, entry) in self.pending where entry.coreSucceeded && entry.targetPeer == capture.target {
                            self.complete(id, 0, data: self.status())
                        }
                    } else {
                        self.invalidate()
                        self.revoke(reason: "captureRevoked")
                        for (id, entry) in self.pending where entry.coreSucceeded && entry.targetPeer == capture.target {
                            self.complete(id, 7)
                        }
                    }
                }
            }
        }
    }

    private func acquire(_ action: KeyArcKvmAction, adjacent: String?) {
        let rev = revocation.load(ordering: .acquiring)
        let target = adjacent ?? requestedSwitch?.intent.target
        let seam = adjacent == nil ? requestedSwitch?.intent.seam : nil
        guard !stopping, let target, captureReady,
              adjacent != nil || requestedSwitch?.revocation == rev,
              let point = CGEvent(source: nil)?.location,
              let display = topology.displays.first(where: { $0.rect.contains(point) }) ?? topology.displays.first,
              cursor.owner == .local else { acknowledge(action, false); return }
        let lease = InputRouter.Lease(generation: action.generation, epoch: action.epoch)
        capture = Capture(lease: lease, target: target, entry: point, seam: seam)
        let token = rev
        router.prepareAsync(lease, ifCurrent: { [weak self] in
            self?.revocation.load(ordering: .acquiring) == token
        }, result: { [weak self] ok in
            self?.queue.async { [weak self] in
                guard let self, self.capture?.lease == lease else { return }
                guard ok, self.captureReady, token == self.revocation.load(ordering: .acquiring) else {
                    _ = self.restore(position: nil)
                    self.acknowledge(action, false)
                    return
                }
                self.acquireCursor(action, lease: lease, token: token, display: display.id)
            }
        })
    }

    enum CapturePolicy: String {
        case `default`, enabled, disabled

        init(_ override: Bool?) {
            self = override.map { $0 ? .enabled : .disabled } ?? .default
        }

        func prepare(open: (@escaping (Bool) -> Void) -> Void, finish: @escaping (Bool) -> Void) {
            if self == .disabled { finish(true) }
            else { open(finish) }
        }
    }

    private func acquireCursor(_ action: KeyArcKvmAction, lease: InputRouter.Lease, token: UInt64,
                               display: CGDirectDisplayID) {
        let policy = capturePolicy
        usingCaptureWindow = policy != .disabled
        DispatchQueue.main.async { [weak self] in
            guard let self, token == self.revocation.load(ordering: .acquiring) else { return }
            let finish: (Bool) -> Void = { [weak self] front in
                guard let self else { return }
                self.queue.sync {
                    guard self.capture?.lease == lease else { return }
                    let eligible = Thread.isMainThread && front && !self.stopping && self.captureReady &&
                        token == self.revocation.load(ordering: .acquiring)
                    let acquired = eligible && self.cursor.acquire(display: display)
                    if !acquired || token != self.revocation.load(ordering: .acquiring) {
                        _ = self.restore(position: nil)
                        self.acknowledge(action, false)
                    } else {
                        self.acknowledge(action, true)
                    }
                }
            }
            policy.prepare(open: self.captureWindow.open, finish: finish)
        }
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
            alert.messageText = "允许 \(prompt.peerName) 配对？"
            let direction = ["both": "双方均可控制对方", "inbound": "对方可以控制本机",
                             "outbound": "本机可以控制对方"][prompt.direction] ?? ""
            alert.informativeText = "\(direction)\n对方指纹：\(prompt.peerFingerprint)\n本机指纹：\(prompt.localFingerprint)"
            alert.addButton(withTitle: "允许")
            alert.addButton(withTitle: "拒绝")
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

private final class CaptureWindow: NSObject, NSWindowDelegate {
    private final class Panel: NSPanel { override var canBecomeKey: Bool { true } }
    private let lost: () -> Void
    private var window: Panel?
    var isOpen: Bool { window != nil }
    private var prior: NSRunningApplication?
    private var ready: ((Bool) -> Void)?

    init(lost: @escaping () -> Void) { self.lost = lost }

    func open(_ completion: @escaping (Bool) -> Void) {
        guard window == nil else { completion(NSApp.isActive && window?.isKeyWindow == true); return }
        ready = completion
        prior = NSWorkspace.shared.frontmostApplication
        let window = Panel(contentRect: CGRect(x: 0, y: 0, width: 2, height: 2),
                           styleMask: [.borderless], backing: .buffered, defer: false)
        window.level = .floating
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self
        self.window = window
        NotificationCenter.default.addObserver(self, selector: #selector(checkActivation(_:)),
                                               name: NSApplication.didBecomeActiveNotification, object: NSApp)
        // Designate only the invisible panel before activating the accessory.
        window.isExcludedFromWindowsMenu = true
        window.makeKeyAndOrderFront(nil)
        NSRunningApplication.current.activate(options: [])
        window.makeKey()
        checkActivation()
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(250)) { [weak self, weak window] in
            guard let self, let window, self.window === window else { return }
            self.finish(NSApp.isActive && window.isKeyWindow)
        }
    }

    private func finish(_ front: Bool) {
        let result = ready
        ready = nil
        result?(front)
    }

    @objc private func checkActivation(_ notification: Notification? = nil) {
        if NSApp.isActive && window?.isKeyWindow == true { finish(true) }
    }

    func windowDidBecomeKey(_ notification: Notification) { checkActivation(notification) }

    func close() {
        NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
        finish(false)
        let wasActive = NSApp.isActive
        window?.delegate = nil
        window?.orderOut(nil)
        window = nil
        if wasActive, prior?.processIdentifier != NSRunningApplication.current.processIdentifier {
            prior?.activate(options: [])
        }
        prior = nil
    }

    func windowDidResignKey(_ notification: Notification) { lost() }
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
