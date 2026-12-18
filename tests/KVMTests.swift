import AppKit
import CoreGraphics
import Darwin
import Foundation

@main
enum KVMTests {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "cli" {
            let directory = URL(fileURLWithPath: CommandLine.arguments[2])
            exit(KVMIPC.cli(Array(CommandLine.arguments.dropFirst(3)), directory: directory))
        }
        if CommandLine.arguments.dropFirst().first == "--input-inspector" {
            try inputInspector()
            return
        }
        if CommandLine.arguments.dropFirst().first == "--macos-window" {
            try macOSWindow()
            return
        }
        try topology()
        try arrangedTopology()
        try savedRouting()
        try deviceControls()
        try pairingPrompt()
        try editorCloseReadiness()
        try macOSWindow()
        try check(UniversalControl.matches("UniversalControl") && !UniversalControl.matches("USB") &&
                  !UniversalControl.matches(nil), "Only Universal Control HID transport signals active input")
        try check(UniversalControl.isMac(["platform": "macos", "name": "Desk"]) &&
                  UniversalControl.isMac(["displayName": "Home MacBook Pro"]) &&
                  !UniversalControl.isMac(["platform": "windows", "name": "Mac mini"]),
                  "Discovery metadata takes priority over older peers’ names")
        print("PASS Universal Control transport and Mac peer detection")
        try workspaceActivation()
        try focusReturn()
        try reopenOrdering()
        try cursor()
        try pointerSpeed()
        try pointerPreferences()
        try earlyRefusals()
        try ackRollback()
        try hotkeys()
        try extraButtons()
        try recoveryAndOwnership()
        try inputInspector()
        try recordingAcknowledgement()
        try shortcutAndPermissionTimeouts()
        try replayCancellation()
        try deferredWheel()
        try localYield()
        try permissions()
        try identity(URL(fileURLWithPath: CommandLine.arguments[1]))
        try ipcStartup(URL(fileURLWithPath: CommandLine.arguments[1]))
        try ipc(URL(fileURLWithPath: CommandLine.arguments[1]))
        try editorActions()
        try receiver()
        try receiverRules()
        try receiverListenerRecovery()
        try receiverFirstPacket()
    }

    struct Failure: Error { let message: String }

    static func check(_ test: @autoclosure () -> Bool, _ message: String) throws {
        guard test() else { throw Failure(message: message) }
    }

    static func macOSWindow() throws {
        let wide = NSRect(x: -1920, y: 40, width: 1920, height: 1000)
        let frame = EditorWindow.initialFrame(in: wide)
        try check(frame == NSRect(x: -1450, y: 190, width: 980, height: 700),
                  "The editor centers at target size in the visible area of a secondary display")
        let short = NSRect(x: 0, y: -620, width: 1400, height: 620)
        let shortFrame = EditorWindow.initialFrame(in: short)
        try check(shortFrame.width == 980 && shortFrame.height == short.height * 0.85 &&
                  shortFrame.midX == short.midX && shortFrame.midY == short.midY,
                  "The height cap applies independently of the width")
        let compact = NSRect(x: 80, y: 50, width: 900, height: 600)
        try check(EditorWindow.initialFrame(in: compact) == NSRect(x: 147.5, y: 95, width: 765, height: 510),
                  "A compact screen caps both axes at 85 percent and keeps the window centered")
        print("PASS centered editor frame and independent 85 percent display caps")

        try check(MenuBarStatus.opensMenu(for: .rightMouseUp, modifiers: []) &&
                  MenuBarStatus.opensMenu(for: .leftMouseUp, modifiers: [.control, .shift]) &&
                  !MenuBarStatus.opensMenu(for: .leftMouseUp, modifiers: []) &&
                  !MenuBarStatus.opensMenu(for: .leftMouseUp, modifiers: .option) &&
                  !MenuBarStatus.opensMenu(for: nil, modifiers: .control),
                  "Right and Control-left click open the menu while primary and keyboard actions open the editor")
        print("PASS menu bar click routing")
    }

    static func pairingPrompt() throws {
        let resource = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/en.json")
        let english = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: resource))
        let data = Data(#"""
        {"id":"aaaaaaaa-0000-4000-8000-000000000001","incoming":true,"direction":"both",
         "peerName":"Desk {3}","address":"192.0.2.1:47823","peerFingerprint":"AAAA","localFingerprint":"BBBB"}
        """#.utf8)
        let prompt = try JSONDecoder().decode(KVMController.Prompt.self, from: data)
        let zh = prompt.details { $0 }
        let en = prompt.details { english[$0] ?? $0 }
        try check(zh.contains("Desk {3}（192.0.2.1:47823）\n对方指纹 AAAA\n本机指纹 BBBB") &&
                  zh.contains("双方当前角色和开关") && !zh.contains("双方均可控制对方"),
                  "Pairing establishes identity, not permanent control in both directions")
        try check(en.contains("Desk {3} (192.0.2.1:47823)\nPeer fingerprint AAAA\nLocal fingerprint BBBB") &&
                  en.contains("current roles and switches") && english["配对请求"] == "Pairing request" &&
                  english["允许"] == "Allow" && english["拒绝"] == "Deny",
                  "The English native prompt uses the same identity and control policy as the Web editor")
        print("PASS native bilingual pairing, both fingerprints and live role/switch policy")
    }

    static func editorCloseReadiness() throws {
        var scheduled: [(DispatchTimeInterval, DispatchWorkItem)] = []
        var probes: [(Bool?) -> Void] = []
        var closed = 0
        func gate(_ sharing: Bool = true) -> EditorCloseGate {
            EditorCloseGate(build: AppBuild(info: ["deviceSharing": sharing])) { scheduled.append(($0, $1)) }
        }
        func request(_ gate: EditorCloseGate) -> Bool {
            gate.shouldClose(probe: { probes.append($0) }, close: { closed += 1 })
        }
        try check(request(gate(false)) && probes.isEmpty && scheduled.isEmpty,
                  "Default builds never probe or delay settings close")
        let saving = gate()
        try check(!request(saving) && !request(saving) && probes.count == 1 && scheduled.count == 1 &&
                  scheduled[0].0 == .milliseconds(2500), "Repeated closes share an independent deadline and one probe")
        let deadline = scheduled.removeFirst().1
        for _ in 0..<2 {
            probes.removeFirst()(false)
            try check(closed == 0 && scheduled.count == 1 && scheduled[0].0 == .milliseconds(60),
                      "An in-flight save or conflict replay must keep the editor alive")
            scheduled.removeFirst().1.perform()
        }
        probes.removeFirst()(true)
        try check(closed == 1 && deadline.isCancelled, "Only the final completion closes the window")

        let reopened = gate()
        _ = request(reopened)
        let stale = probes.removeFirst()
        reopened.cancel()
        try check(scheduled.removeFirst().1.isCancelled && !request(reopened), "Reopening retires old close work")
        stale(true)
        try check(closed == 1, "An old document callback cannot close a reopened window")
        scheduled.removeFirst().1.perform()
        probes.removeFirst()(false)
        try check(closed == 2 && scheduled.isEmpty, "An unresponsive script times out once and late replies do nothing")

        let missing = gate()
        _ = request(missing)
        probes.removeFirst()(nil)
        try check(closed == 3 && scheduled.removeFirst().1.isCancelled, "Missing or failed script allows closure")
        let failed = gate()
        _ = request(failed)
        failed.documentEnded()
        probes.removeFirst()(true)
        try check(closed == 4 && scheduled.removeFirst().1.isCancelled, "Web process loss completes once")
        let quitting = gate()
        _ = request(quitting)
        probes.removeFirst()(false)
        quitting.terminate()
        try check(request(quitting) && scheduled.count == 2 && scheduled.allSatisfy { $0.1.isCancelled } &&
                  probes.isEmpty && closed == 4, "Explicit quit bypasses the wait and cancels all pending work")
        print("PASS bounded editor close, save replay, reentry, reopen, timeout, script loss, quit and default bypass")
    }

    static func identity(_ root: URL) throws {
        let parent = root.appendingPathComponent("TestKeyArc")
        let folder = parent.appendingPathComponent("KVM")
        let file = folder.appendingPathComponent("identity.json")
        func load() throws {
            let core = try KVMIdentity.createCore(in: folder, defaultDeviceName: "Test Mac")
            try check(keyarc_core_destroy(core) == 0, "Identity core cleanup")
        }
        func reject(_ expected: KVMIdentity.Failure) throws {
            do {
                try load()
                throw Failure(message: "Unsafe or corrupt identity accepted")
            } catch let error as KVMIdentity.Failure {
                try check(error == expected, "Unexpected identity failure")
            }
        }
        try load()
        for directory in [parent, folder] {
            try check(KVMIPC.metadata(directory.path).map { $0.st_mode & 0o7777 } == 0o700, "Private identity directory")
        }
        try check(KVMIPC.metadata(file.path).map { $0.st_mode & 0o7777 } == 0o600, "Private identity file")
        let first = try Data(contentsOf: file)
        let fields = try JSONDecoder().decode([String: [UInt8]].self, from: first)
        let certificate = String(decoding: fields["certificateDer"] ?? [], as: UTF8.self)
        let prefix = "urn:keyarc:device:"
        guard let range = certificate.range(of: prefix),
              UUID(uuidString: String(certificate[range.upperBound...].prefix(36))) != nil
        else { throw Failure(message: "Missing certificate device UUID") }
        try load()
        let second = try Data(contentsOf: file)
        try check(first == second, "Certificate, device UUID and key must survive reopening")
        try check(chmod(file.path, 0o644) == 0, "Set unsafe mode")
        try reject(.identityUnsafe)
        try check(chmod(file.path, 0o600) == 0, "Restore private mode")
        let original = parent.appendingPathComponent("original")
        let manager = FileManager.default
        try manager.moveItem(at: file, to: original)
        try manager.createSymbolicLink(at: file, withDestinationURL: original)
        try reject(.identityUnsafe)
        try manager.removeItem(at: file)
        for bad in ["{", "{}", #"{"certificateDer":[1],"privateKeyPkcs8":[2]}"#] {
            let bytes = Data(bad.utf8)
            try bytes.write(to: file)
            try check(chmod(file.path, 0o600) == 0, "Set private mode")
            try reject(.identityCorrupt)
            let after = try Data(contentsOf: file)
            try check(after == bytes, "Never overwrite a damaged identity")
        }
        let moved = parent.appendingPathComponent("moved")
        try manager.moveItem(at: folder, to: moved)
        try manager.createSymbolicLink(at: folder, withDestinationURL: moved)
        try reject(.identityUnsafe)
        print("PASS private identity storage, stable certificate UUID, permissions, symlinks and corruption")
    }

    static func permissions() throws {
        try check(!KVMController.discoveryReady(enabled: false, listening: "[::]:47823", discoveryError: false),
                  "Discovery must stay false while sharing is disabled")
        try check(!KVMController.discoveryReady(enabled: true, listening: NSNull(), discoveryError: false),
                  "Discovery must stay false without a bound listener")
        try check(!KVMController.discoveryReady(enabled: true, listening: "[::]:47823", discoveryError: true),
                  "Discovery must stay false after a discovery error")
        try check(KVMController.discoveryReady(enabled: true, listening: "[::]:47823", discoveryError: false),
                  "Discovery must be true once sharing is enabled and listening")
        let start = DispatchTime.now().uptimeNanoseconds
        let name = KVMController.defaultDeviceName()
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        try check(!name.isEmpty && name.count <= 63 && !name.lowercased().hasSuffix(".local"),
                  "Default device name must be bounded and omit the local suffix")
        try check(elapsed < 100_000_000, "Computer name lookup exceeded 100 ms")
        print("PASS local computer name lookup in \(Double(elapsed) / 1_000_000) ms")
    }

    static func topology() throws {
        let left = KVMTopology.Display(id: 1, rect: CGRect(x: -800, y: -100, width: 800, height: 600))
        let right = KVMTopology.Display(id: 2, rect: CGRect(x: 0, y: 0, width: 800, height: 300))
        let mirror = KVMTopology.Display(id: 3, rect: right.rect)
        let topology = KVMTopology(displays: [left, right, mirror], side: .right, corners: 24)
        try check(topology.displays.count == 2, "Equal mirrored rectangles must collapse")
        let testPoint = CGPoint(x: -1, y: -50)
        guard let seam = topology.seams.first(where: { $0.contains(testPoint) }) else {
            throw Failure(message: "Negative global origin must have an outer edge")
        }
        try check(!topology.seams.contains { $0.contains(CGPoint(x: -1, y: 100)) }, "Touching edge must be excluded")
        try check(!topology.seams.contains { $0.contains(CGPoint(x: -1, y: -80)) }, "Physical corner must be excluded")
        let destination = seam.decode(seam.encode(testPoint))
        try check(destination.x == -8 && abs(destination.y + 50) < 0.002, "Return must round-trip inside the same seam")
        try check(topology.returnPoint(entry: testPoint, seam: seam, position: nil, primary: 2) == CGPoint(x: -400, y: 200),
                  "Emergency return must center the entry display")
        try check(topology.returnPoint(entry: testPoint, seam: seam, position: seam.encode(testPoint), primary: 2) == destination,
                  "Edge return must keep its seam")
        try check(KVMController.wireName(String(repeating: "屏", count: 24)).utf8.count == 63, "UTF-8 limit")
        var pressure = KVMEdgePressure()
        var settings = KVMEdgePressure.Settings()
        func move(_ time: UInt64, _ dx: CGFloat, dragging: Bool = false, p: CGPoint = testPoint) -> Bool {
            pressure.move(point: p, delta: CGPoint(x: dx, y: 0), dragging: dragging, at: time,
                          topology: topology, settings: settings) != nil
        }
        try check(!move(0, 4) && !move(50, -2, p: CGPoint(x: -3, y: -45)) &&
                  !move(90, 0, p: CGPoint(x: -2, y: -41)) && move(120, 4), "Jitter and sliding preserve outward pressure")
        pressure = KVMEdgePressure()
        try check(!move(0, 5) && !move(80, -4) && !move(120, 4) && !move(450, 6), "Withdrawal and timeout reset pressure")
        pressure = KVMEdgePressure()
        try check(!move(0, 4) && !move(119, 3) && move(120, 1), "120 ms and 8 pt are both required")
        try check(!move(121, 10), "The edge may not immediately retrigger")
        try check(!move(122, -10, p: CGPoint(x: -30, y: -50)), "Leaving the band rearms the edge")
        settings.resistance = false
        try check(!move(369, 1) && !move(370, 10, dragging: true) && move(371, 1),
                  "250 ms cooldown and drag suppression apply with resistance disabled")
        print("PASS multi-display edge clipping, pressure, cooldown and return position")
    }

    final class MockCursor: CursorBackend {
        var calls: [String] = []
        var failures: Set<String> = []
        func step(_ name: String) -> CGError {
            calls.append(name)
            return failures.contains(name) ? .failure : .success
        }
        func associate(_ enabled: Bool) -> CGError { step(enabled ? "associate" : "disassociate") }
        func hide(_ display: CGDirectDisplayID) -> CGError { step("hide:\(display)") }
        func show(_ display: CGDirectDisplayID) -> CGError { step("show:\(display)") }
        func warp(_ point: CGPoint) -> CGError { step("warp") }
    }

    static func savedRouting() throws {
        let router = InputRouter(testing: true)
        let cursor = MockCursor()
        let controller = KVMController(router: router, cursorBackend: cursor) { _ in }
        let screen = KVMTopology.Display(id: 7, rect: CGRect(x: 0, y: 0, width: 1920, height: 1080), stableID: "mini")
        let book = "aaaaaaaa-0000-4000-8000-000000000001"
        let win = "aaaaaaaa-0000-4000-8000-000000000002"
        func link(_ peer: String, _ side: String, _ entry: String) -> [String: Any] {
            ["from": screen.node, "fromSide": side, "fromSpan": [0, 65535], "to": "peer:" + peer,
             "toSide": entry, "toSpan": [0, 65535], "bidirectional": true]
        }
        let links = [link(win, "left", "right"), link(book, "bottom", "top")]
        let records = [book: ["outboundControl": false], win: ["enabled": true]]
        func save(_ revision: UInt64, _ peers: [String], _ links: [[String: Any]], online: [String],
                  role: String = "controller", emergency: Int = 44) {
            let config: [String: Any] = [
                "revision": revision, "role": role, "devices": [String: Any](), "listenPort": 47823,
                "hotkeys": ["return": ["mods": ["control", "option", "command"], "hid": emergency], "switch": [:]],
                "edge": ["side": "left", "enabled": true, "resistance": true, "dwellMs": 120, "pushDp": 8, "cornerDp": 24],
                "topology": ["remoteNodes": peers.map { ["id": "peer:" + $0] }, "links": links],
            ]
            let ready = Dictionary(uniqueKeysWithValues: online.map { ($0, ["peerReady": true]) })
            controller.simulateSavedConfig(config, display: screen, snapshot: ["edgePeerId": book, "devices": ready],
                                           trusted: records)
        }
        func target(_ x: CGFloat, _ y: CGFloat) -> String? {
            let current = router.installedSwitching
            guard let seam = current.topology.seams.first(where: { $0.contains(CGPoint(x: x, y: y)) }) else { return nil }
            return current.routes.first(where: { $0.seam == seam })?.target ?? current.edgePeer
        }
        save(1, [], [], online: [book])
        try check(target(0, 540) == book, "An empty layout supports the legacy side")
        save(2, [book, win], links, online: [book])
        try check(target(0, 540) == nil && target(960, 1079) == book, "Offline Windows must not redirect left to MacBook")
        save(3, [book, win], links, online: [book, win])
        try check(target(0, 540) == win && target(960, 1079) == book, "Saved routes must apply immediately")
        save(4, [book], [], online: [book])
        try check(router.installedSwitching.revision == 4 && router.installedSwitching.edgePeer == nil &&
                  target(0, 540) == nil, "Remote nodes alone disable fallback")
        save(3, [book, win], links, online: [book, win])
        try check(router.installedSwitching.revision == 4 && target(0, 540) == nil,
                  "An older autosave response cannot roll back revision 4")
        save(5, [book, win], links, online: [book, win], role: "receiver")
        try check(target(960, 1079) == nil, "Receiver role retires capture routes")
        save(6, [book, win], links, online: [book, win], role: "both", emergency: 41)
        try check(target(960, 1079) == book && router.installedSwitching.emergency?.hid == 41,
                  "Changing roles keeps paired routes and an existing custom emergency key")
        controller.simulateCaptureTarget(book)
        controller.simulateDisable(win, request: 7)
        try check(target(0, 540) == nil && target(960, 1079) == book && !cursor.calls.contains("associate"),
                  "Disabling an unrelated device leaves the current capture alone")
        controller.simulateDeviceReply(records, request: 6)
        try check(target(0, 540) == nil, "A delayed devices reply cannot reopen a disabled edge")
        controller.simulateDisable(book, request: 8)
        try check(target(960, 1079) == nil && cursor.calls.suffix(2) == ["associate", "show:7"],
                  "Disabling the active controller target restores cursor ownership")
        controller.simulateDeviceReply(records, request: 9)
        try check(target(960, 1079) == book, "Re-enabling restores an unchanged paired layout")
        save(7, [], [], online: [book])
        controller.simulateDisable(book, request: 10)
        try check(router.installedSwitching.edgePeer == nil, "Legacy edge cannot bypass a disabled peer")
        print("PASS layout adoption, revision order, role changes, disabled edges, capture cleanup and re-enable")
    }

    static func deviceControls() throws {
        let id = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        let emergency = KVMController.defaultEmergency
        try check(emergency.hid == 0x2c && emergency.macKey == 49 &&
                  emergency.flags == [.maskCommand, .maskAlternate, .maskControl],
                  "Default emergency binding is Control-Option-Command-Space")
        let legacy: [String: Any] = ["displayName": "Desk", "inboundControl": false, "outboundControl": false]
        var disabled = legacy
        disabled["enabled"] = false
        try check(SharingMenu.deviceEnabled(legacy) && !SharingMenu.deviceEnabled(disabled) &&
                  !SharingMenu.deviceEnabled(nil) && SharingMenu.deviceEnabled(["enabled": 0]),
                  "Only an explicit boolean false disables a paired device")
        let hotkey = InputRouter.Hotkey(mods: ["option"], hid: 4)
        let keys = [id: hotkey, other: hotkey, "local": emergency]
        let bindings = KVMController.targetShortcuts(keys, enabled: true, coreAvailable: true,
                                                     trusted: [id: disabled, other: legacy])
        try check(Set(bindings.map(\.0)) == [other, "local"] && keys.count == 3,
                  "A disabled hotkey cannot switch, without deleting the mapping or the local return")
        try check(KVMController.editorActions.contains("kvm.setDeviceEnabled"), "Device switch is public")
        for value in [true, false] {
            let body: [String: Any] = ["action": "kvm.setDeviceEnabled", "target": id.uppercased(), "enabled": value]
            let request = KVMController.DeviceChange(body)?.request
            try check(request?.count == 3 && request?["cmd"] as? String == "set_device_enabled" &&
                      request?["peer"] as? String == id && request?["enabled"] as? Bool == value,
                      "Use the core command, canonical peer UUID and exact Boolean")
        }
        for invalid in [0, 1, "false", NSNull()] as [Any] {
            try check(KVMController.DeviceChange(["target": id, "enabled": invalid]) == nil,
                      "Reject non-boolean device switches")
        }
        try check(KVMController.DeviceChange(["target": "local", "enabled": true]) == nil &&
                  KVMController.DeviceChange(["target": id]) == nil, "Reject non-peer and incomplete requests")
        print("PASS device bridge, paired role compatibility, disabled shortcuts, emergency Space")
    }

    static func arrangedTopology() throws {
        let laptop = KVMTopology.Display(id: 1, rect: CGRect(x: -1280, y: 0, width: 1280, height: 800), stableID: "laptop")
        let main = KVMTopology.Display(id: 2, rect: CGRect(x: 0, y: 0, width: 2560, height: 1440), stableID: "main")
        let backup = KVMTopology.Display(id: 9, rect: main.rect, stableID: "different")
        let a = "aaaaaaaa-0000-4000-8000-000000000001"
        let b = "aaaaaaaa-0000-4000-8000-000000000002"
        let layout = KVMTopology.Layout(links: [
            .init(from: main.node, fromSide: .right, fromSpan: [0, 28000], to: "peer:" + a,
                  toSide: .left, toSpan: [6000, 59000], bidirectional: true),
            .init(from: main.node, fromSide: .right, fromSpan: [32000, 65535], to: "peer:" + b,
                  toSide: .left, toSpan: [0, 65535], bidirectional: true),
        ])
        func active(_ displays: [KVMTopology.Display]) -> [KVMTopology.Route] {
            KVMTopology(displays: displays, side: .right, corners: 24)
                .routes(layout, primary: 2, corners: 24, ready: [a, b])
        }
        let routes = active([laptop, main])
        try check(routes.count == 2, "Two disjoint peers can share the same physical edge")
        let sample = CGPoint(x: 2559, y: 1000)
        try check(routes.first { $0.seam.contains(sample) }?.target == b, "Pointer enters the correct peer")
        let expected = (Int((1000.0 / 1440 * 65535).rounded()) - 32000) * 65535 / (65535 - 32000)
        try check(abs(Int(routes[1].position(sample)) - expected) <= 1, "Mapping uses the full physical edge")
        try check(active([laptop]).isEmpty && active([laptop, backup]).isEmpty,
                  "Unplugging must suspend a seam even at the same geometry")
        let replugged = KVMTopology.Display(id: 21, rect: main.rect, stableID: "main")
        try check(active([laptop, replugged]).count == 2, "The same stable ID restores both seams")
        print("PASS multiple arranged seams, normalized coordinates and stable display reattachment")
    }

    static func earlyRefusals() throws {
        let reports = KVMController(router: InputRouter(testing: true)) { _ in }.simulateEarlyRefusals()
        try check(reports[0]["target"] as? String == "a" && reports[0]["result"] as? String == "remote" &&
                  reports[0]["rollback"] as? String == "restored", "Keep the previous lease separate")
        for (report, source, target, reason) in [(reports[1], "hotkey", "b", "offline"),
                                                 (reports[2], "menu", "c", "displayChanged")] {
            try check(report["source"] as? String == source && report["target"] as? String == target &&
                      report["reason"] as? String == reason && report["result"] as? String == "rejected" &&
                      report["activation"] as? String == "notRequested" && report["rollback"] as? String == "notNeeded",
                      "Each refusal identifies the latest request without inheriting an old capture or callback")
        }
        try check(reports[1]["coreResult"] as? String == "offline" && reports[2]["coreResult"] == nil,
                  "Distinguish a Rust rejection from a local refusal")
        let state: [String: Any] = ["role": "both", "retryTarget": "b",
            "deviceStates": ["b": ["session": "offline"]],
            "devices": ["trusted": ["b": ["displayName": "Desk", "outboundControl": true]]]]
        let offline = SharingMenu.targets(state, enabled: true)
        var online = state
        online["deviceStates"] = ["b": ["session": "ready", "peerReady": true]]
        try check(offline.first?.id == "b" && offline.first?.ready == false &&
                  SharingMenu.targets(online, enabled: true).first?.ready == true &&
                  SharingMenu.retryHint("offline") == "设备离线" && SharingMenu.retryHint("displayChanged") == "本机未就绪",
                  "Show offline failure and re-enable retry after readiness returns")
        print("PASS independent request diagnostics, offline and menu refusal, delayed result and retry")
    }

    static func ackRollback() throws {
        func controller(_ backend: MockCursor = MockCursor()) -> KVMController {
            KVMController(router: InputRouter(testing: true), cursorBackend: backend) { _ in }
        }
        for resultFirst in [false, true] {
            let timeout = controller().simulateAckRollback(result: "timed_out", resultFirst: resultFirst)
            try check(timeout.report["coreResult"] as? String == "timed_out" &&
                      timeout.report["result"] as? String == "rejected" &&
                      timeout.report["reason"] as? String == "timed_out" && timeout.report["endReason"] == nil &&
                      timeout.report["rollback"] as? String == "restored" &&
                      timeout.owner == .local && timeout.retry == "a",
                      "Restore and the Ack timeout must agree in either order")
        }
        let specific = controller().simulateAckRollback(result: "timed_out", resultFirst: false,
                                                        reason: "lostWhilePreparing")
        let cancelled = controller().simulateAckRollback(result: "timed_out", resultFirst: false, localCancel: true)
        let newer = controller().simulateAckRollback(result: "timed_out", resultFirst: false, newerTarget: true)
        try check(specific.report["reason"] as? String == "lostWhilePreparing" &&
                  cancelled.report["result"] as? String == "cancelled" && cancelled.report["reason"] == nil &&
                  cancelled.retry == nil && newer.retry == "b" && newer.report["target"] as? String == "a",
                  "A late core failure preserves the local cause, explicit cancellation and newest retry target")
        print("PASS Ack timeout and restore in either order, cancellation and newer request isolation")

        let fake = MockCursor()
        fake.failures = ["associate"]
        let stalled = controller(fake).simulateAckRollback(result: "ok", resultFirst: true)
        try check(stalled.owner == .restoring && stalled.report["rollback"] as? String == "retrying" &&
                  stalled.report["result"] as? String == "cancelled" && stalled.report["endReason"] == nil &&
                  fake.calls.filter { $0 == "associate" }.count == 1,
                  "A late successful router activation cannot commit a retained capture or start another rollback")
        print("PASS stale activation after incomplete cursor restoration")
    }

    static func pointerPreferences() throws {
        let domain = "KeyArcTests.Pointer." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = WindowsPointerPreferences(defaults: defaults)
        let pc = UUID().uuidString.lowercased()
        let other = UUID().uuidString.lowercased()
        let config: [String: Any] = [
            "role": "both", "revision": UInt64(3),
            "devices": [pc: ["alias": "Desk", "manualEndpoints": ["192.0.2.1:47823"]]],
            "hotkeys": ["switch": [pc: ["hid": 40]]], "topology": ["remoteNodes": [["id": "peer:" + pc]]]
        ]
        let before = try JSONSerialization.data(withJSONObject: config, options: .sortedKeys)
        func save(_ percent: Any, id: String = pc, platform: String = "windows",
                  allowed: Bool = true, revision: UInt64 = 3, mixed: Bool = false) -> String? {
            var patch: [String: Any] = ["windowsPointer": ["id": id, "percent": percent]]
            if mixed { patch["role"] = "controller" }
            return store.save(patch, revision: revision, config: config,
                              trusted: [id: ["outboundControl": false, "enabled": allowed]],
                              states: [id: ["session": "ready", "platform": platform]])
        }
        try check(store.values.isEmpty && save(125) == nil && save(400, id: other) == nil,
                  "Store speeds in a separate, UUID-keyed Mac domain")
        let reopened = WindowsPointerPreferences(defaults: UserDefaults(suiteName: domain)!)
        try check(reopened.values == [pc: 125, other: 400], "Independent speeds survive reopening")
        for invalid in [9, 401, 100.5, true, "135", NSNull()] as [Any] {
            try check(save(invalid) != nil, "Reject invalid local speed patches")
        }
        try check(save(135, platform: "macos") != nil && save(135, platform: "") != nil &&
                  save(135, allowed: false) != nil && save(135, revision: 2) != nil &&
                  save(135, mixed: true) != nil && save(135, id: "unknown") != nil &&
                  store.values[pc] == 125, "Require current revision, UUID, Windows, authorization and a speed-only patch")
        let after = try JSONSerialization.data(withJSONObject: config, options: .sortedKeys)
        try check(before == after && save(100) == nil && store.values == [other: 400],
                  "Reset only this peer without modifying core settings")
        store.remove(UUID(uuidString: other)!)
        try check(store.values.isEmpty, "Forgetting a device clears its preference")
        print("PASS Mac-only speed persistence, authorization, strict patch and per-device reset")
    }

    static func pointerSpeed() throws {
        for platform in [nil, "macos", "other"] as [String?] {
            var inert = InputRouter.PointerMotion(percent: 150, platform: platform)
            try check(inert.move(11, -9) == (11, -9), "Stored speed ignored unless Windows confirmed")
        }
        for percent in [nil, -1, 0, 9, 401, Int.max] as [Int?] {
            var inert = InputRouter.PointerMotion(percent: percent, platform: "windows")
            try check(inert.move(11, -9) == (11, -9), "Legacy and invalid settings are neutral")
        }
        var maximum = InputRouter.PointerMotion(percent: 400, platform: "windows")
        try check(maximum.move(Int64.max, Int64.min) == (Int32.max, Int32.min), "Saturate extreme deltas")
        var slow = InputRouter.PointerMotion(percent: 10, platform: "windows")
        for _ in 0..<9 { try check(slow.move(1,-1) == (0,0), "Retain fractional motion") }
        try check(slow.move(1,-1) == (1,-1), "Exact tenths")
        let router = InputRouter(testing: true)
        var sent: [KeyArcKvmInput] = []
        router.attach(send: { sent.append($0); return .accepted }, revoked: {})
        func move(_ type: CGEventType, _ x: Int64, _ y: Int64) {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .left)!
            event.setIntegerValueField(.mouseEventDeltaX, value: x)
            event.setIntegerValueField(.mouseEventDeltaY, value: y)
            _ = router.route(event, type: type)
        }
        for generation in 1...2 {
            let lease = InputRouter.Lease(generation: UInt64(generation), epoch: UInt32(generation))
            try check(router.prepare(lease) && router.activate(lease, peer: UUID(),
                pointer: .init(percent: 125, platform: "windows")), "Pointer lease")
            move(.mouseMoved, 3, -1)
            try check(sent.last?.a == 3 && sent.last?.b == -1, "Fresh target starts without old remainder")
            move(.leftMouseDragged, 1, -3)
            try check(sent.last?.a == 2 && sent.last?.b == -4, "Drag shares movement fractions independently per axis")
            move(.mouseMoved, 3, -3)
            router.returnLocal()
        }
        let controller = KVMController(router: router) { _ in }
        let historical = controller.simulateHistory("platformUnavailable")
        try check(historical["reason"] is NSNull && historical["lastError"] as? String == "platformUnavailable",
                  "Historical platform failures never become current while sharing is disabled")
        try check(SharingMenu.returnLabel(["inputMode": "local", "handoffTarget": "b"]) == "取消切换" &&
                  SharingMenu.returnLabel(["inputMode": "receiving"]) == "停止被控" &&
                  SharingMenu.returnLabel(["inputMode": "remote"]) == "拉回本机" &&
                  SharingMenu.returnLabel(["inputMode": "remote", "handoffTarget": "b"]) == "取消切换" &&
                  SharingMenu.returnLabel(["inputMode": "transitioning"]) == "取消切换", "Mac menu follows direction")
        print("PASS Mac menu and Windows pointer speed, drag, fractions, lease reset, legacy and invalid settings")
    }

    static func workspaceActivation() throws {
        let opened = ForegroundGate.Event.opened(pid: getpid(), error: nil)
        for completionFirst in [false, true] {
            var gate = ForegroundGate()
            try check(gate.step(.start, active: false, key: false) == .activate, "Background requests LaunchServices")
            if completionFirst {
                try check(gate.step(opened, active: true, key: true) == .none &&
                          gate.step(.key, active: true, key: true) == .none,
                          "Same PID and even key cannot replace didBecomeActive")
            }
            try check(gate.step(.active, active: true, key: false) == .makeKey,
                      "Only an active notification requests key")
            let key = gate.step(.key, active: true, key: true)
            if completionFirst {
                try check(key == .verify, "Key after completion schedules verification")
            } else {
                try check(key == .none && gate.step(.nextTurn, active: true, key: true) == .none &&
                          gate.step(opened, active: true, key: true) == .verify,
                          "An active key panel still waits for PID confirmation")
            }
            try check(gate.workspaceResult == "sameProcess" &&
                      gate.step(opened, active: true, key: true) == .none &&
                      gate.step(.nextTurn, active: true, key: true, frontmost: true) == .confirmed &&
                      gate.step(.nextTurn, active: true, key: true) == .none,
                      "Both orders require a fresh turn and confirm only once")
        }
        var fast = ForegroundGate()
        try check(fast.step(.start, active: true, key: false) == .makeKey &&
                  fast.workspaceResult == "notRequested" &&
                  fast.step(.key, active: true, key: true) == .verify &&
                  fast.step(.nextTurn, active: true, key: true, frontmost: false) == .failed("notFrontmost"),
                  "The fast path skips LaunchServices and still checks frontmost ownership")
        let invalid: [(ForegroundGate.Event, String)] = [
            (.opened(pid: getpid(), error: -42), "workspaceError"),
            (.opened(pid: nil, error: nil), "workspacePIDMismatch"),
            (.opened(pid: getpid() + 1, error: nil), "workspacePIDMismatch"),
            (.timeout, "workspaceTimeout"), (.cancel, "cancelled"), (.resign, "lostWhilePreparing"),
            (.blocked("lock"), "lock"), (.blocked("secureInput"), "secureInput")
        ]
        for (event, reason) in invalid {
            var gate = ForegroundGate()
            _ = gate.step(.start, active: false, key: false)
            _ = gate.step(.active, active: true, key: true)
            try check(gate.step(event, active: true, key: true) == .failed(reason) &&
                      gate.step(opened, active: true, key: true) == .none &&
                      gate.step(.active, active: true, key: true) == .none, "No re-entry after " + reason)
        }
        var timeout = ForegroundGate()
        _ = timeout.step(.start, active: false, key: false)
        _ = timeout.step(opened, active: false, key: false)
        try check(timeout.step(.timeout, active: false, key: false) == .failed("activationTimeout"),
                  "Distinguish a successful open without activation from a pending completion")
        let session: [String: Any] = [kCGSessionOnConsoleKey as String: true,
            kCGSessionLoginDoneKey as String: true, kCGSessionUserIDKey as String: NSNumber(value: getuid())]
        func block(_ value: [String: Any]?, _ inactive: String? = nil, secure: Bool = false,
                   login: Bool = false) -> String? {
            ForegroundGate.sessionBlock(inactive: inactive, secure: secure, session: value, loginWindow: login)
        }
        var switched = session
        switched[kCGSessionOnConsoleKey as String] = false
        try check(block(session) == nil && block(nil) == "inactiveSession" &&
                  block(switched) == "inactiveSession" && block(session, login: true) == "inactiveSession" &&
                  block(session, secure: true) == "secureInput" && block(session, "lock") == "lock",
                  "Only the unlocked interactive console session can request foreground")
        print("PASS workspace activation order, PID, error, timeout, real foreground and session safety")
    }

    static func focusReturn() throws {
        var focus = CaptureFocus()
        try check(!focus.consumeReopen(now: 0, panelOpen: false, senderPID: nil) &&
                  !focus.consumeReopen(now: 0, panelOpen: false, senderPID: getpid()),
                  "Without an outstanding request the ordinary reopen remains available")
        focus.begin(1, deadline: 1300, now: 0)
        try check(!focus.shouldReturn(1, now: 50, ownsFocus: false, late: false) &&
                  focus.consumeReopen(now: 100, panelOpen: false, senderPID: nil) &&
                  focus.shouldReturn(1, now: 101, ownsFocus: true, late: true) &&
                  !focus.shouldReturn(1, now: 102, ownsFocus: true, late: true) &&
                  !focus.consumeReopen(now: 103, panelOpen: false, senderPID: nil),
                  "Cancelled self-open suppresses its delayed reopen and repays a late activation once")
        focus.begin(2, deadline: 1400, now: 105)
        focus.activated()
        try check(focus.consumeReopen(now: 106, panelOpen: true, senderPID: nil) &&
                  !focus.shouldReturn(2, now: 107, ownsFocus: false, late: false) && focus.returnAction == nil,
                  "Manual switch to a third application cancels focus return")
        focus.begin(3, deadline: 1500, now: 200)
        focus.begin(4, deadline: 1600, now: 300)
        try check(!focus.shouldReturn(3, now: 301, ownsFocus: true, late: true) &&
                  focus.consumeReopen(now: 302, panelOpen: true, senderPID: getpid()) &&
                  focus.consumeReopen(now: 303, panelOpen: false, senderPID: nil) &&
                  focus.shouldReturn(4, now: 4000, ownsFocus: true, late: false),
                  "Only the current action can restore focus after a long lease")
        focus.begin(5, deadline: 5500, now: 4200)
        try check(!focus.shouldReturn(5, now: 7200, ownsFocus: true, late: true) &&
                  !focus.consumeReopen(now: 7200, panelOpen: false, senderPID: nil),
                  "Missing reopen and delayed focus guards expire")
        focus.begin(6, deadline: 8600, now: 7300)
        focus.relinquish()
        try check(!focus.shouldReturn(6, now: 7400, ownsFocus: true, late: true) &&
                  focus.consumeReopen(now: 7500, panelOpen: false, senderPID: nil),
                  "Lock revokes focus return but keeps the outstanding reopen guard")
        focus = CaptureFocus()
        focus.begin(7, deadline: 9000, now: 7800)
        try check(focus.consumeReopen(now: 11000, panelOpen: false, senderPID: getpid()) &&
                  !focus.consumeReopen(now: 11001, panelOpen: false, senderPID: getpid()),
                  "A self-sent reopen delayed beyond the fallback window consumes exactly one ticket")
        try check(CaptureFocus.shouldParkEditor(visible: true, miniaturized: false, active: false) &&
                  !CaptureFocus.shouldParkEditor(visible: false, miniaturized: false, active: false) &&
                  !CaptureFocus.shouldParkEditor(visible: true, miniaturized: true, active: false) &&
                  !CaptureFocus.shouldParkEditor(visible: true, miniaturized: false, active: true),
                  "Only background capture parks an existing visible editor")
        focus.begin(8, deadline: 13000, now: 12000)
        focus.activated()
        try check(focus.shouldReturn(8, now: 15000, ownsFocus: true, late: false) &&
                  !focus.canRestoreEditor(panelOpen: false, active: true, frontmost: true) &&
                  focus.canRestoreEditor(panelOpen: false, active: false, frontmost: false),
                  "Stopping a long capture returns focus before ordering the prior editor behind the user app")
        focus.begin(9, deadline: 17000, now: 16000)
        focus.activated()
        try check(!focus.shouldReturn(9, now: 16500, ownsFocus: false, late: false) &&
                  focus.canRestoreEditor(panelOpen: false, active: false, frontmost: false),
                  "Stopping after a manual app switch restores editor ordering without stealing focus")
        print("PASS focus and editor return on stop, cancellation, user changes and lock")
    }

    static func reopenOrdering() throws {
        let own = getpid()
        let external = getppid()
        var focus = CaptureFocus()
        func begin(_ id: UInt64, at now: UInt64) {
            focus.begin(id, deadline: now + 1300, now: now)
            focus.relinquish() // Cancel before the reopen arrives.
        }
        func consume(_ pid: pid_t?, at now: UInt64, panel: Bool = false) -> Bool {
            focus.consumeReopen(now: now, panelOpen: panel, senderPID: pid)
        }

        begin(1, at: 0)
        begin(2, at: 3000)
        try check(consume(own, at: 3100) && consume(own, at: 3150) && !consume(own, at: 3200) &&
                  !consume(nil, at: 3250), "An expired fallback cannot erase the old self-open or expose the new one")

        begin(3, at: 4000)
        try check(!consume(external, at: 4050) && !consume(external, at: 6900),
                  "User reopen passes both inside and outside the anonymous grace period")
        begin(4, at: 7000)
        try check(consume(external, at: 7010, panel: true) && !consume(external, at: 7020) &&
                  consume(own, at: 7030) && consume(nil, at: 7040) && !consume(nil, at: 7050) &&
                  consume(own, at: 7060) && !consume(own, at: 7070),
                  "External events spend neither guard and the old self event leaves the newer fallback intact")

        begin(5, at: 8000)
        try check(consume(nil, at: 8010) && !consume(nil, at: 8020), "Anonymous fallback is one-shot")
        begin(6, at: 8100)
        try check(consume(own, at: 8110) && consume(0, at: 8120) && !consume(-1, at: 8130) &&
                  consume(own, at: 12000) && !consume(own, at: 12001),
                  "Anonymous or invalid senders cannot discharge a verified self-open")
        for id in 1...100 { begin(UInt64(id), at: 13000) }
        let anonymous = (1...100).filter { _ in consume(nil, at: 13001) }.count
        try check(anonymous == 32 && (1...100).allSatisfy { _ in consume(own, at: 13002) } &&
                  !consume(own, at: 13003), "Bound anonymous storage without losing verified self-open counts")
        focus.begin(201, deadline: 20100, now: 20000)
        try check(!focus.canRestoreEditor(panelOpen: false, active: false, frontmost: false) &&
                  focus.consumeReopen(now: 23000, panelOpen: false, senderPID: external, tagged: true) &&
                  !focus.consumeReopen(now: 23001, panelOpen: false, senderPID: external),
                  "A delayed LaunchServices proxy is distinct from an explicit user reopen")
        try check(!focus.canRestoreEditor(panelOpen: true, active: false, frontmost: false) &&
                  !focus.canRestoreEditor(panelOpen: false, active: true, frontmost: false) &&
                  !focus.canRestoreEditor(panelOpen: false, active: false, frontmost: true) &&
                  focus.canRestoreEditor(panelOpen: false, active: false, frontmost: false),
                  "Only restore the previously open editor behind the returned application")
        print("PASS overlapping, proxied and explicit reopen, late self events and editor restoration")
    }

    static func cursor() throws {
        let fake = MockCursor()
        let cursor = CursorCoordinator(backend: fake)
        var gate = ForegroundGate()
        try check(gate.step(.start, active: false, key: false) == .activate &&
                  gate.step(.opened(pid: getpid(), error: nil), active: false, key: false) == .none &&
                  gate.step(.key, active: false, key: true) == .none &&
                  gate.step(.active, active: true, key: false) == .makeKey &&
                  gate.step(.key, active: true, key: true) == .verify && fake.calls.isEmpty,
                  "Wait for activation, key, then another turn")
        try check(gate.step(.nextTurn, active: true, key: true) == .confirmed &&
                  cursor.acquire(display: 7) && fake.calls == ["disassociate", "hide:7"],
                  "Acquire only after foreground confirmation")
        try check(gate.step(.resign, active: false, key: false) == .lost &&
                  gate.step(.resign, active: false, key: false) == .none,
                  "Revoke once after confirmation")
        for event in [ForegroundGate.Event.cancel, .timeout, .resign] {
            var denied = ForegroundGate()
            _ = denied.step(.start, active: false, key: false)
            guard case .failed = denied.step(event, active: false, key: false) else {
                throw Failure(message: "Denial must complete")
            }
            try check(denied.step(.active, active: true, key: true) == .none &&
                      denied.step(.cancel, active: true, key: true) == .none, "Ignore late activation and double cleanup")
        }
        for valid in [true, false] {
            var fast = ForegroundGate()
            try check(fast.step(.start, active: true, key: false) == .makeKey &&
                      fast.step(.key, active: true, key: true) == .verify &&
                      fast.step(.nextTurn, active: true, key: false, current: valid) ==
                        .failed(valid ? "lostWhilePreparing" : "cancelled"), "Active fast path still verifies focus and token")
        }
        try check(KVMController.activationBudget(1500) == 1300 && KVMController.activationBudget(190) == 0,
                  "Use the remaining budget, never a fresh lease")
        let lease = InputRouter.Lease(generation: 2, epoch: 3)
        let status: [String: Any] = ["mode": "transitioning", "peer": "A", "generation": UInt64(2), "epoch": UInt32(3)]
        try check(KVMController.matches(status, lease: lease, target: "A") &&
                  !KVMController.matches(status, lease: lease, target: "B") &&
                  !KVMController.matches(status, lease: .init(generation: 2, epoch: 4), target: "A"),
                  "Do not carry a foreground result into another target or lease")
        print("PASS activation order, denial, stale callbacks, loss, budget and lease identity")
        cursor.commit()
        let edge = KVMTopology.Seam(display: .init(id: 7, rect: CGRect(x: 0, y: 0, width: 800, height: 600)),
                                    side: .right, span: 24...576)
        let point = edge.decode(edge.encode(CGPoint(x: 799, y: 300)))
        try check(point.x == 792 && cursor.restore(point: point, fallbackDisplay: 7) &&
                  cursor.restore(point: point, fallbackDisplay: 7) &&
                  fake.calls == ["disassociate", "hide:7", "warp", "associate", "show:7"],
                  "Repeated return warps once eight points inside the seam and balances cursor ownership")
        fake.calls.removeAll()
        fake.failures = ["disassociate"]
        try check(!cursor.acquire(display: 7) && fake.calls == ["disassociate"] &&
                  cursor.results["detach"] == CGError.failure.rawValue, "Detach failure records CGError and skips hide")
        fake.calls.removeAll()
        fake.failures = ["hide:7"]
        try check(!cursor.acquire(display: 7) && cursor.results["hide"] == CGError.failure.rawValue && cursor.owner == .local &&
                  fake.calls == ["disassociate", "hide:7", "associate"], "Hide failure rolls back detach only")
        fake.calls.removeAll()
        fake.failures.removeAll()
        try check(cursor.acquire(display: 7) && cursor.owner == .acquiring, "Cursor waits for commit")
        cursor.commit()
        try check(cursor.owner == .remote, "ACK commits cursor ownership")
        fake.failures = ["warp", "associate", "show:1"]
        try check(!cursor.restore(point: .zero, fallbackDisplay: 1, validDisplays: [1]) &&
                  fake.calls == ["disassociate", "hide:7", "warp", "associate", "show:1"],
                  "All restoration steps must run after partial failures")
        try check(cursor.owner == .restoring && !cursor.acquire(display: 1) &&
                  cursor.panelToClose(revoked: 42) == nil, "Debts hold the panel and block a subsequent lease")
        fake.failures.removeAll()
        try check(cursor.restore(point: .zero, fallbackDisplay: 1, validDisplays: [1]) &&
                  fake.calls.suffix(2) == ["associate", "show:1"] && cursor.owner == .local && !cursor.warpFailed,
                  "Only outstanding association and visibility are retried and recovery clears the old warp error")
        try check(cursor.panelToClose(revoked: 0) == 42 && cursor.panelToClose(revoked: 0) == nil,
                  "Successful retry closes exactly the originally revoked panel once")
        try check(cursor.acquire(display: 1), "Another capture can follow recovery")
        fake.failures = ["warp"]
        try check(!cursor.restore(point: .zero, fallbackDisplay: 1) && cursor.owner == .local && cursor.warpFailed,
                  "Return reports its own warp failure even when no cursor debt remains")
        let calls = fake.calls
        try check(cursor.restore(point: .zero, fallbackDisplay: 1) && !cursor.warpFailed && fake.calls == calls,
                  "A later return while already local succeeds without warping again")
        print("PASS cursor ownership and recovery ordering using a mock backend")
    }

    static func localYield() throws {
        let router = InputRouter(testing: true)
        var yields: [UInt64] = []
        func receive(_ generation: UInt64) {
            router.observeReceiver(generation) { yields.append($0) }
        }
        func move(_ ms: UInt64, _ dx: Int64, _ dy: Int64 = 0, tag: Int64 = 0) throws {
            let event = CGEvent(source: nil)!
            event.type = .mouseMoved
            event.timestamp = ms * 1_000_000
            event.setIntegerValueField(.mouseEventDeltaX, value: dx)
            event.setIntegerValueField(.mouseEventDeltaY, value: dy)
            event.setIntegerValueField(.eventSourceUserData, value: tag)
            try check(router.route(event, type: .mouseMoved) === event, "Local movement must pass")
        }
        try move(0, 100)
        receive(1)
        try move(1, 100, tag: SyntheticEvent.kvmTag)
        try move(2, 100, tag: SyntheticEvent.tag)
        try move(3, 5)
        try move(250, 10)
        try move(404, -9)
        try check(yields.isEmpty, "Synthetic input and expired samples must not count")
        try move(405, 3, 4)
        try move(410, 80)
        try check(yields == [1], "24 pt cumulative travel yields once")
        receive(2)
        let click = CGEvent(source: nil)!
        click.type = .leftMouseDown
        SyntheticEvent.mark(click)
        _ = router.route(click, type: .leftMouseDown)
        try check(yields == [1], "Synthetic click must not yield")
        let physical = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left)!
        let delivered = router.route(physical, type: .leftMouseDown)
        try check(delivered === physical && yields == [1, 2], "Physical click yields and passes: \(yields)")

        receive(3)
        let key = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        let keyResult = router.route(key, type: .keyDown)
        try check(keyResult === key && yields == [1, 2, 3], "Physical key yields and passes: \(yields)")
        receive(4)
        try move(500, 23)
        try move(901, 1)
        receive(5)
        try move(902, 23)
        receive(0)
        try move(903, 100)
        try check(yields.count == 3, "Idle, lease changes and Local reset motion history")
        var switches = 0
        let display = KVMTopology.Display(id: 1, rect: CGRect(x: 0, y: 0, width: 800, height: 600))
        var edge = KVMEdgePressure.Settings()
        edge.resistance = false
        router.setSwitching(.init(edge: edge, topology: KVMTopology(displays: [display], side: .right, corners: 24),
                                  edgePeer: "A")) { _ in switches += 1 }
        _ = router.route(CGEvent(source: nil)!, type: .leftMouseUp)
        receive(6)
        let outward = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved,
                              mouseCursorPosition: CGPoint(x: 799, y: 300), mouseButton: .left)!
        outward.setIntegerValueField(.mouseEventDeltaX, value: 24)
        outward.timestamp = 1000_000_000
        _ = router.route(outward, type: .mouseMoved)
        try check(yields.last == 6 && switches == 0, "Physical motion yields before switching")
        receive(0)
        outward.timestamp += 1_000_000
        _ = router.route(outward, type: .mouseMoved)
        try check(switches == 1, "Receiver can immediately push back across the edge")
        print("PASS receiver physical-input yield, sliding distance window and injected bypass")
    }

    static func hotkeys() throws {
        let router = InputRouter(testing: true)
        let peer = UUID()
        let nextPeer = UUID()
        var stale = false
        var sends: [KeyArcKvmInput] = []
        var intents: [InputRouter.SwitchIntent] = []
        var revocations = 0
        router.attach(send: { if stale { return .stale }; sends.append($0); return .accepted }, revoked: { revocations += 1 })
        let emergency = InputRouter.Hotkey(mods: ["control", "option"], hid: 69)
        let device = InputRouter.Hotkey(mods: ["control", "option"], hid: 30)
        router.setSwitching(.init(emergency: emergency, shortcuts: [(nextPeer.uuidString, device)])) {
            intents.append($0)
        }
        let lease = InputRouter.Lease(generation: 8, epoch: 1)
        func key(_ spec: InputRouter.Hotkey, _ down: Bool, repeatKey: Bool = false) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(spec.macKey!), keyDown: down)!
            event.flags = down ? spec.flags : []
            if repeatKey { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            return event
        }
        var settings = InputRouter.Settings()
        settings.shortcutSession = InputRouter.ShortcutRecording()
        router.configure(settings, listen: false, canPost: false)
        for binding in [device, emergency] {
            for down in [true, false] {
                let event = key(binding, down)
                try check(router.route(event, type: event.type) === event, "Recording must pass shortcuts to the editor")
            }
        }
        try check(intents.isEmpty && revocations == 0, "Recording cannot switch targets or trigger emergency return")
        settings.shortcutSession = nil
        router.configure(settings, listen: false, canPost: false)
        try check(router.prepare(lease) && router.activate(lease, peer: peer), "Test lease did not activate")
        try check(router.route(key(device, true), type: .keyDown) == nil &&
                  router.route(key(device, true, repeatKey: true), type: .keyDown) == nil &&
                  router.route(key(device, false), type: .keyUp) == nil,
                  "The device shortcut's down, repeat and up are swallowed")
        try check(intents.map(\.target) == [nextPeer.uuidString] && sends.isEmpty, "Remote A dispatches exactly one intent for B")
        func modifier(_ virtualKey: UInt16, _ flags: CGEventFlags, _ sideBits: UInt64) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: virtualKey, keyDown: true)!
            event.type = .flagsChanged
            event.flags = CGEventFlags(rawValue: flags.rawValue | sideBits)
            return event
        }
        let ctrlDown = modifier(0x3B, .maskControl, 0x0001)
        let optionDown = modifier(0x3A, [.maskControl, .maskAlternate], 0x0021)
        try check(router.route(ctrlDown, type: ctrlDown.type) == nil &&
                  router.route(optionDown, type: optionDown.type) == nil &&
                  sends.map(\.b) == [0xE0, 0xE2] && sends.map(\.flags) == [1, 1],
                  "Real flagsChanged edges for left Ctrl and Option reach the active receiver")
        let down = key(emergency, true)
        let up = key(emergency, false)
        try check(router.route(down, type: .keyDown) === down && router.mode == .local && revocations == 1 &&
                  sends.count == 2, "The tap revokes capture itself and forwards the trigger only to Carbon")
        try check(router.route(up, type: .keyUp) === up && revocations == 1,
                  "Emergency key-up still reaches Carbon without another revocation")
        let optionUp = modifier(0x3A, .maskControl, 0x0001)
        let ctrlUp = modifier(0x3B, [], 0)
        try check(router.route(optionUp, type: optionUp.type) == nil &&
                  router.route(ctrlUp, type: ctrlUp.type) == nil && sends.count == 2,
                  "Remote modifier releases are isolated from the local app")
        let ordinary = key(device, true)
        ordinary.flags = []
        try check(router.route(ordinary, type: .keyDown) === ordinary && sends.count == 2,
                  "The next unrelated key is immediately local")
        _ = router.route(key(device, false), type: .keyUp)

        for (enabled, coreAvailable) in [(false, true), (true, false)] {
            router.setSwitching(.init(emergency: emergency, shortcuts: KVMController.targetShortcuts(
                [peer.uuidString: device], enabled: enabled, coreAvailable: coreAvailable,
                trusted: [peer.uuidString.lowercased(): [:]]))) { intents.append($0) }
            let down = key(device, true)
            let up = key(device, false)
            try check(router.route(down, type: .keyDown) === down && router.route(up, type: .keyUp) === up &&
                      intents.count == 1, "Unavailable sharing leaves configured target shortcuts alone")
        }
        let secondLease = InputRouter.Lease(generation: 9, epoch: 2)
        try check(router.prepare(secondLease) && router.activate(secondLease, peer: peer), "Stale test lease activates")
        stale = true
        let staleDown = key(device, true)
        staleDown.flags = []
        try check(router.route(staleDown, type: .keyDown) == nil && router.mode == .local && revocations == 1,
                  "An old generation falls back locally without cancelling the core handoff")
        print("PASS target shortcuts, disabled hotkey passthrough and remote Ctrl+Option emergency return")
    }

    static func receiver() throws {
        var events: [CGEvent] = []
        var localKey: UInt16?
        var localButton: UInt32?
        var location = CGPoint(x: 300, y: 200)
        let display = KVMTopology.Display(id: 1, rect: CGRect(x: 0, y: 0, width: 800, height: 600))
        let neighbor = KVMTopology.Display(id: 2, rect: CGRect(x: -500, y: 0, width: 500, height: 600))
        let topology = KVMTopology(displays: [display, neighbor], side: .left, corners: 24)
        let settings = KVMEdgePressure.Settings()
        let backend = MacInputInjector.Backend(location: { location }, post: { event in
            if [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(event.type) {
                location = event.location
            }
            events.append(event)
            return true
        }, keyHeld: { localKey == $0 }, buttonHeld: { localButton == $0 }, layout: { 0 })
        let injector = MacInputInjector(backend: backend)
        let lease = InputRouter.Lease(generation: 7, epoch: 2)
        func inject(_ tag: Int32, _ flags: UInt16, _ a: Int32, _ b: Int32, at: UInt64 = 0)
            -> (Bool, (KVMSide, UInt16)?) {
            let action = KeyArcKvmAction(generation: 7, action_id: 1, request_id: 0, epoch: 2,
                                         tag: 4, flags: flags, a: a, b: b, c: tag, reserved: 0)
            return injector.apply(action, topology: topology, settings: settings, at: at)
        }

        try check(injector.prepare(lease, edge: 0, position: 32768, display: display, settings: settings),
                  "Receiver must place the cursor inside the selected edge")
        try check(events.count == 1 && location.x == 8 && abs(location.y - 300) < 0.1,
                  "Entry must emit exactly one mock move at the logical point")
        let beforeIgnored = events.count
        for usage in [Int32(0x47), 0x64] {
            try check(inject(1, 1, 7, usage).0 && inject(1, 2, 7, usage).0 && inject(1, 0, 7, usage).0,
                      "Scroll Lock and the ANSI-unmapped ISO key must keep the receiving lease usable")
        }
        localKey = 0
        localButton = 0
        try check(inject(1, 1, 7, 4).0 && inject(2, 1, 1, 0).0,
                  "Physically held local inputs must be acknowledged without injection")
        localKey = nil
        localButton = nil
        try check(inject(1, 2, 7, 4).0 && inject(1, 0, 7, 4).0 && inject(2, 0, 1, 0).0
                  && events.count == beforeIgnored, "An ignored input must not emit its repeat or up")
        try check(inject(1, 1, 7, 0xe0).0 && inject(1, 1, 7, 0xe4).0 && inject(1, 0, 7, 0xe0).0,
                  "Receiver must accept left/right control and release them independently")
        try check(events[1].type == .flagsChanged && events[1].getIntegerValueField(.keyboardEventKeycode) == 0x3b,
                  "Left Ctrl must retain the macOS physical keycode")
        try check(events[2].getIntegerValueField(.keyboardEventKeycode) == 0x3e
                  && events[2].flags.rawValue & 0x2001 == 0x2001
                  && events[3].flags.rawValue & 0x2001 == 0x2000
                  && events[3].flags.contains(.maskControl), "Modifier flags must represent whichever sides remain pressed")
        try check(inject(1, 1, 7, 4).0 && inject(1, 2, 7, 4).0
                  && events.last?.getIntegerValueField(.keyboardEventAutorepeat) == 1,
                  "Repeated physical keys must be posted as repeat")
        try check(inject(4, 0, 120, -240).0
                  && events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -1
                  && events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -2,
                  "Wire positive horizontal wheel must become a negative macOS delta")
        for natural in [false, true] {
            for reverse in [false, true] {
                injector.systemNaturalScroll = natural
                injector.reverseMouseScroll = reverse
                let expected: Int64 = natural == reverse ? -1 : 1
                try check(inject(4, 1, 120, -120).0 &&
                          events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis1) == expected &&
                          events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis2) == -1,
                          "Receiver applies Natural XOR Reverse only to vertical mouse steps")
                try check(inject(4, 1, 0, 240).0 &&
                          events.last?.getIntegerValueField(.scrollWheelEventDeltaAxis1) == -2 * expected,
                          "Upward multi-step mouse scroll obeys the receiver settings")
                try check(inject(4, 1, 0, -60).0 &&
                          events.last?.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) == Double(expected) / 2 &&
                          events.last.map(SyntheticEvent.kind) == (reverse ? .localSynthetic : .kvmInjected),
                          "Confirmed fractional mouse wheels normalize on macOS and only user reversal is synthetic")
                for delta: Int32 in [-60, 30, 120, -240] {
                    try check(inject(4, 0, 0, delta).0 &&
                              events.last?.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) == Double(delta) / 120,
                              "Unknown wheels retain direction even at exact multiples of 120")
                }
            }
        }
        try check(inject(2, 1, 5, 0).0 && inject(3, 0, -7, 0, at: 10).1 == nil
                  && events.last?.type == .otherMouseDragged
                  && events.last?.getIntegerValueField(.mouseEventButtonNumber) == 4,
                  "X2 drag must retain its button and suppress edge return")
        try check(inject(2, 0, 5, 0).0 && inject(3, 0, -4, 0, at: 20).1 == nil,
                  "Edge return must honor the dwell and push thresholds")
        try check(injector.returnCue?.seam.side == .left && injector.returnCue?.progress == 0.25,
                  "A half push on the return edge must show partial progress")
        let returned = inject(3, 0, -4, 0, at: 140).1
        try check(injector.returnCue == nil, "Returning must dismiss the cue")
        try check(location.x < 0 && returned?.0 == .left && abs(Int(returned?.1 ?? 0) - 32768) < 5,
                  "Return must carry the original edge and normalized coordinate")

        try check(inject(2, 1, 4, 0).0, "Second auxiliary button must be accepted")
        let beforeRelease = events.count
        try check(injector.releaseAll() && injector.releaseAll(), "Disconnect must release held inputs idempotently")
        try check(events.count == beforeRelease + 3 && events.last?.flags.contains(.maskControl) == false,
                  "Release must post the held button, regular key, and remaining modifier")
        try check(events.allSatisfy { SyntheticEvent.contains($0)
                  && ($0.type == .scrollWheel || SyntheticEvent.kind($0) == .kvmInjected) },
                  "Every synthesized event must bypass the InputRouter")
        location = CGPoint(x: 8, y: 300)
        let beforeHotkeyEntry = events.count
        try check(injector.prepare(lease, edge: 4, position: 0, display: display, settings: settings)
                  && events.count == beforeHotkeyEntry, "Hotkey entry must leave the cursor in place")
        try check(inject(3, 0, -7, 0, at: 200).1 == nil, "Default return edge must keep its dwell")
        let hotkeyReturn = inject(3, 0, -4, 0, at: 320).1
        try check(hotkeyReturn?.0 == .left && abs(Int(hotkeyReturn?.1 ?? 0) - 32768) < 5,
                  "Hotkey entry must return through the same default left edge as Windows")
        _ = inject(3, 0, 30, 0, at: 650)
        _ = inject(3, 0, -30, 0, at: 700)
        try check(injector.returnCue != nil, "A new outward push must show feedback")
        _ = inject(3, 0, 30, 0, at: 720)
        try check(injector.returnCue == nil, "Leaving the edge must dismiss feedback")
        _ = inject(3, 0, -30, 0, at: 740)
        try check(injector.returnCue != nil && injector.releaseAll() && injector.returnCue == nil,
                  "Ending a lease must discard pressure and feedback")
        print("PASS macOS receiver injection, modifier sides, wheels, edge return and release")
    }

    static func receiverFirstPacket() throws {
        let router = InputRouter(testing: true)
        var installs = 0
        router.simulatedInstall = { installs += 1; return ([], []) }
        router.simulateAsyncOwner = true
        var posted: [CGEventType] = []
        let injector = MacInputInjector(backend: .init(location: { .zero }, post: {
            posted.append($0.type)
            return true
        }, keyHeld: { _ in false }, buttonHeld: { _ in false }, layout: { 0 }))
        let host = KVMController(router: router, cursorBackend: MockCursor(), injector: injector) { _ in }
        host.simulateReceiver(display: .init(id: 1, rect: CGRect(x: 0, y: 0, width: 800, height: 600)))
        var settings = InputRouter.Settings()
        settings.keyboard = true
        settings.rules = try RuleDocument(text: #"[{"from":"a","media":"MUTE"},{"from":"c","media":"MUTE"}]"#,
                                          keyMap: KeyMap()).compiled
        settings.mouseRules = try MouseRuleDocument(text: #"""
        {"schemaVersion":1,"rules":[
          {"buttonNumber":17,"modifiers":[],"media":"MUTE","allowExtraModifiers":false,"enabled":true}]}
        """#, keyMap: KeyMap())
        let mute = MediaKey.codes["MUTE"]!
        let pair = MacInputInjector.MediaPair(
            down: CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!,
            up: CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: false)!)
        injector.configure(settings, reverse: false, media: [mute: pair])
        func refresh(_ shared: Bool) throws {
            let result = router.refreshFromHost(settings, localListener: true, sharingEnabled: shared,
                                                permission: true, listenerFailed: false)
            try check(result?.running == true && installs == 1, "Sharing changes reuse the existing tap")
        }
        func localA(_ down: Bool) {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
            event.flags = []
            _ = router.route(event, type: event.type)
        }
        func auxiliary(_ down: Bool) {
            let type: CGEventType = down ? .otherMouseDown : .otherMouseUp
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
            event.flags = []
            event.setIntegerValueField(.mouseEventButtonNumber, value: 17)
            _ = router.route(event, type: type)
        }
        func step(_ tag: UInt16, _ generation: UInt64, down: Bool = true) {
            host.simulateReceiverStep(KeyArcKvmAction(generation: generation, action_id: 1, request_id: 0, epoch: 2,
                                                       tag: tag, flags: down ? 1 : 0, a: tag == 1 ? 4 : 7,
                                                       b: tag == 4 ? 6 : 0, c: 1, reserved: 0))
        }
        // Hold the real owner loop behind a barrier while the control queue
        // accepts the lease and both edges of C. Never install a system tap.
        func firstPair(_ generation: UInt64, shared: Bool) throws {
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            let finished = DispatchSemaphore(value: 0)
            router.simulateOwnerWork { entered.signal(); _ = resume.wait(timeout: .now() + 2) }
            try check(entered.wait(timeout: .now() + 1) == .success, "Owner barrier entered")
            posted.removeAll()
            step(1, generation)
            step(7, generation)
            let accepted = injector.hasLease && host.receivingInput
            step(4, generation)
            step(4, generation, down: false)
            step(7, 0)
            router.simulateOwnerWork { finished.signal() }
            resume.signal()
            try check(finished.wait(timeout: .now() + 1) == .success && accepted && !injector.hasLease,
                      "Receiver admitted the first packet before the observation callback")
            try check(posted == (shared ? [] : [.keyDown, .keyUp]),
                      "First C must respect an existing local MUTE before observeReceiver runs")
        }

        try refresh(true)
        localA(true)
        let listener = router.receiverListener
        try firstPair(1, shared: true)
        try refresh(true)
        try check(router.ownsMedia(mute) && router.receiverListener == listener,
                  "Lease end and periodic refresh preserve both the held target and the installation")
        try firstPair(2, shared: true)
        localA(false)
        try firstPair(3, shared: false)
        try refresh(false)
        localA(true)
        try check(!router.ownsMedia(mute) && !host.simulateReceiverStep(sharing: true),
                  "A local-only tap cannot admit a lease before the host enables publication")
        try refresh(true)
        try check(router.ownsMedia(mute) && router.receiverListener != listener && host.simulateReceiverStep(),
                  "Already-held outputs must be published before an existing tap becomes ready")
        try firstPair(4, shared: true)
        try refresh(false)
        try check(!router.ownsMedia(mute) && router.receiverListener == nil,
                  "Turning off sharing clears published ownership without disabling the keyboard")
        localA(false)
        try refresh(true)
        try firstPair(5, shared: false)
        auxiliary(true)
        try check(router.ownsMedia(mute), "Mapped high buttons publish targets even without a wire edge")
        auxiliary(false)
        try check(!router.ownsMedia(mute), "High button Up retires its mapped owner without a wire edge")
        auxiliary(true)
        try firstPair(6, shared: true)
        try check(!router.ownsMedia(mute), "Lease entry retired the held local mouse mapping")
        auxiliary(false)
        try firstPair(7, shared: false)
        localA(true)
        try check(router.ownsMedia(mute) && router.prepare(.init(generation: 8, epoch: 2)) && !router.ownsMedia(mute),
                  "Switching control away balances and unpublishes local mappings")
        router.returnLocal()
        localA(false)
        localA(true)
        router.stop(canPost: false)
        try check(!router.ownsMedia(mute) && !router.receiverOwnersReady, "Stop clears the ownership snapshot")
        print("PASS local media ownership before asynchronous lease entry, between leases and across sharing toggles")
    }

    static func receiverListenerRecovery() throws {
        let router = InputRouter(testing: true)
        var posted: [CGEvent] = []
        let injector = MacInputInjector(backend: .init(location: { .zero }, post: {
            posted.append($0)
            return true
        }, keyHeld: { _ in false }, buttonHeld: { _ in false }, layout: { 0 }))
        let host = KVMController(router: router, cursorBackend: MockCursor(), injector: injector) { _ in }
        host.simulateReceiver(display: .init(id: 1, rect: CGRect(x: 0, y: 0, width: 800, height: 600)))
        var attempts = 0
        var installable = false
        var localKeys: Set<Int> = []
        var settings = InputRouter.Settings()
        settings.keyboard = true
        settings.rules = try RuleDocument(text: #"[{"from":"a","to":"b"}]"#, keyMap: KeyMap()).compiled
        var sharing = true
        var failed = false
        router.simulatedInstall = {
            attempts += 1
            return installable ? (localKeys, []) : nil
        }
        // Same demand and retry policy as AppDelegate's timer, with an
        // injected clock and installation snapshot instead of Quartz.
        func refresh(_ ms: UInt64, permission: Bool = true, retry: Bool = false) -> Bool? {
            router.simulatedTime = ms * 1_000_000
            let result = router.refreshFromHost(settings, localListener: settings.keyboard, sharingEnabled: sharing,
                                                permission: permission, listenerFailed: failed, retry: retry)
            if let result { failed = settings.keyboard && permission && !result.running }
            return result?.running
        }
        func step(_ tag: UInt16, _ usage: Int32 = 0, generation: UInt64 = 7) {
            host.simulateReceiverStep(KeyArcKvmAction(generation: generation, action_id: 1, request_id: 0, epoch: 2,
                                                       tag: tag, flags: 1, a: tag == 1 ? 4 : 7, b: usage,
                                                       c: 1, reserved: 0))
        }

        router.simulatedTapRunning = true
        try check(!host.simulateReceiverStep(), "A running tap without an ownership snapshot is not ready")
        router.simulatedTapRunning = false
        try check(refresh(0) == false && failed && attempts == 1 && !host.simulateReceiverStep(),
                  "A missing tap blocks an otherwise authorized receiver-only Mac")
        step(1)
        step(7)
        step(4, 0xe0)
        try check(!injector.hasLease && posted.isEmpty, "A failed first install cannot admit even a modifier Down")
        installable = true
        try check(refresh(100, retry: true) == false && refresh(900) == false && attempts == 1,
                  "Notifications and host retry callbacks cannot spin on failed installation")
        try check(refresh(1000) == true && attempts == 2 && host.simulateReceiverStep(),
                  "A normal tick recovers despite the keyboard listener failure latch")
        router.simulatedStall = true
        try check(!host.simulateReceiverStep() && refresh(1100) == true && attempts == 2,
                  "A stalled tap blocks input without creating another tap")
        router.simulatedStall = false
        step(1)
        step(7)
        step(4, 8)
        step(4, 0xe0)
        try check(posted.map(\.type) == [.keyDown, .flagsChanged] && injector.hasLease,
                  "A healthy receiver-only installation accepts E and Ctrl")
        router.simulateLoss(buttons: [], restored: false)
        step(4, 5)
        step(7, generation: 0)
        sharing = false
        try check(posted.count == 2 && injector.needsRelease && !host.simulateReceiverStep(sharing: false)
                  && router.needsSharingListener(enabled: sharing),
                  "A failed reinstall fences new Downs and retains old outputs even after sharing is disabled")
        installable = false
        try check(refresh(1200) == false && attempts == 2 && failed && refresh(2100) == false && attempts == 3,
                  "Failed immediate recovery and subsequent timer failures share the same retry budget")
        settings.keyboard = false
        installable = true
        localKeys = [59] // Physical left Ctrl reached macOS while the tap was down.
        try check(refresh(2300) == false && attempts == 3 && refresh(3100) == true && attempts == 4 &&
                  router.receiverOwnersReady && router.ownsKey(59), "Pending release alone reinstalls and publishes owners")
        host.simulateReceiverStep()
        try check(!injector.hasLease && !router.receiverReleasePending && posted.count == 3 &&
                  posted.last?.type == .keyUp && posted.last?.getIntegerValueField(.keyboardEventKeycode) == 14,
                  "Retry releases E only, leaving local Ctrl down")
        try check(refresh(3200) == false && !router.receiverOwnersReady && !router.needsSharingListener(enabled: false),
                  "The last cleanup listener is retired when the debt clears")

        sharing = true
        localKeys = []
        try check(refresh(4000, permission: false) == false && attempts == 4 && !host.simulateReceiverStep(sharing: true),
                  "Missing permission never triggers an install or receiver readiness")
        try check(refresh(5000) == true && host.simulateReceiverStep() && attempts == 5,
                  "Sharing alone can install and become ready after permission returns")
        step(1)
        step(7)
        step(4, 0xe0)
        router.simulateLoss(buttons: [], restored: true)
        step(4, 5)
        try check(posted.suffix(2).map(\.type) == [.flagsChanged, .flagsChanged] && !injector.hasLease,
                  "Immediate recovery permits old Ups but never a new Down under the stale lease")
        step(7, generation: 0)

        let peer = UUID().uuidString.lowercased()
        host.simulateDeviceReply([peer: ["enabled": true]], request: 1)
        step(1)
        step(7)
        step(4, 8)
        let count = posted.count
        host.simulateDisable(peer, request: 2, state: ["mode": "receiving", "peer": peer, "generation": UInt64(7)])
        step(4, 5)
        step(7, generation: 0)
        try check(!injector.hasLease && posted.count == count + 1 && posted.last?.type == .keyUp,
                  "Disabling a live receiver issues one Up and rejects late Downs")
        sharing = false
        _ = refresh(5100)
        settings.keyboard = true
        installable = false
        try check(refresh(5200) == false && attempts == 6 && refresh(7200) == false && attempts == 6,
                  "Local-only listener failures still require an explicit retry")
        installable = true
        try check(refresh(7300, retry: true) == true && attempts == 7,
                  "Explicit local retry remains available")
        print("PASS host receiver readiness, timer retries, tap loss, deferred release and local-only behavior")

        let slow = InputRouter(testing: true)
        let entered = DispatchSemaphore(value: 0), unblock = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        var installs = 0
        slow.simulatedTime = 0
        slow.simulatedInstall = {
            installs += 1
            entered.signal()
            _ = unblock.wait(timeout: .now() + 2)
            return nil
        }
        func retrySlow() -> InputRouter.ListenerResult? {
            slow.refreshFromHost(settings, localListener: true, sharingEnabled: true, permission: true,
                                 listenerFailed: true)
        }
        let initial = retrySlow()
        let started = entered.wait(timeout: .now() + 1)
        let concurrent = retrySlow()
        slow.simulateOwnerWork { finished.signal() }
        unblock.signal()
        try check(started == .success && finished.wait(timeout: .now() + 1) == .success &&
                  initial == nil && concurrent == nil, "A slow install cannot block host refresh or claim readiness")
        try check(retrySlow()?.running == false && installs == 1 && !slow.receiverOwnersReady,
                  "A timed-out refresh cannot re-enter installation or bypass the failure cooldown")
        print("PASS bounded host refresh and non-reentrant shared listener installation")
    }

    static func receiverRules() throws {
        let gate = KVMController.ReceiverGate()
        try check(gate.record() && !gate.receive(), "A granted shortcut recorder excludes incoming leases")
        gate.endReceiving()
        try check(gate.recording, "Stale receiver cleanup cannot cancel recording")
        gate.endRecording()
        try check(gate.receive() && !gate.record(), "A receiver blocks all shortcut recording pages")
        gate.endRecording()
        try check(gate.receiving, "Stale recording cancellation cannot reopen reception")
        gate.endReceiving()

        var events: [CGEvent] = []
        var refuse: CGEventType?
        var localKey: UInt16?
        let router = InputRouter(testing: true)
        var yielded = false
        var sent = false
        router.attach(send: { _ in sent = true; return .accepted }, revoked: { sent = true })
        let display = KVMTopology.Display(id: 1, rect: CGRect(x: 0, y: 0, width: 800, height: 600))
        let topology = KVMTopology(displays: [display], side: .left, corners: 24)
        let edge = KVMEdgePressure.Settings()
        let lease = InputRouter.Lease(generation: 71, epoch: 3)
        let backend = MacInputInjector.Backend(location: { CGPoint(x: 300, y: 200) }, post: { event in
            if event.type == refuse { return false }
            events.append(event)
            // Simulate the post coming back through the shared event tap.
            return router.route(event, type: event.type) === event
        }, keyHeld: { $0 == localKey }, buttonHeld: { _ in false }, layout: { 0 })
        let injector = MacInputInjector(backend: backend)
        injector.router = router
        let map = KeyMap()
        var config = InputRouter.Settings()
        config.frontmost = "Demo"
        config.keyboard = true
        config.rules = try RuleDocument(text: #"""
        [{"from":"a","to":"b","name":"Alpha"},{"from":"c","media":"MUTE"},
         {"from":"rightCtrl+d","to":"cmd+left","allowExtraModifiers":true}]
        """#, keyMap: map).compiled
        config.gestures = true
        let gestures = try GestureDocument(text: #"[{"gesture":"R","name":"Right","to":"b"}]"#, keyMap: map)
        config.gestureActions = gestures.compiled
        config.mouseRules = try MouseRuleDocument(text: #"""
        {"schemaVersion":1,"rules":[
          {"buttonNumber":2,"modifiers":[],"to":"b","allowExtraModifiers":false,"enabled":true},
          {"buttonNumber":3,"modifiers":[],"to":"ctrl+left","allowExtraModifiers":false,"enabled":true},
          {"buttonNumber":4,"modifiers":[],"to":"ctrl+right","allowExtraModifiers":false,"enabled":true},
          {"buttonNumber":4,"modifiers":["rightCtrl"],"media":"MUTE","allowExtraModifiers":true,"enabled":true}]}
        """#, keyMap: map)
        let mute = MediaKey.codes["MUTE"]!
        // Fake templates avoid AppKit, hardware, and system posting.
        let media = MacInputInjector.MediaPair(
            down: CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: true)!,
            up: CGEvent(keyboardEventSource: nil, virtualKey: 99, keyDown: false)!)
        func configure() { injector.configure(config, reverse: true, media: [mute: media]) }
        func prepare() -> Bool {
            injector.prepare(lease, edge: 4, position: 0, display: display, settings: edge)
        }
        func input(_ kind: Int32, _ a: Int32, _ b: Int32, _ flags: UInt16 = 0,
                   epoch: UInt32 = 3, tag: UInt16 = 4) -> Bool {
            let action = KeyArcKvmAction(generation: 71, action_id: 1, request_id: 0, epoch: epoch,
                                         tag: tag, flags: flags, a: a, b: b, c: kind, reserved: 0)
            let result = injector.apply(action, topology: topology, settings: edge, at: 500)
            return result.0 && result.1 == nil
        }
        func key(_ usage: Int32, _ state: UInt16) -> Bool { input(1, 7, usage, state) }
        func button(_ id: Int32, _ down: Bool) -> Bool { input(2, id, 0, down ? 1 : 0) }
        func code(_ event: CGEvent) -> Int64 { event.getIntegerValueField(.keyboardEventKeycode) }
        func synthetic(_ event: CGEvent) -> Bool {
            SyntheticEvent.kind(event) == .localSynthetic &&
                event.getIntegerValueField(.eventSourceUserData) == SyntheticEvent.receiverSyntheticTag
        }
        let recording = MouseRecording(id: 40)
        config.mouseRecording = recording
        router.configure(config, listen: true, canPost: true)
        configure()
        try check(prepare() && !input(1, 7, 4, 1, epoch: 2) && events.isEmpty, "Stale lease cannot run rules")
        router.inspect(true)
        try check(button(4, true) && button(4, false) && !recording.finished, "Echoes cannot fill the mouse recorder")
        router.observeReceiver(71) { _ in yielded = true }
        try check(recording.finished, "Lease arrival ends a local mouse draft")
        config.mouseRecording = nil
        try check(button(5, true) && button(5, false), "Both side buttons map on the receiver")
        try check(events.map(code) == [123, 123, 124, 124] && events.allSatisfy {
            synthetic($0) && $0.flags.contains([.maskControl, .maskNumericPad, .maskSecondaryFn])
        }, "Actual side-button output carries Ctrl, native arrow flags and local synthesis on both edges")
        let rows = router.samples()!
        try check(rows.count == 4 && rows.map(\.code) == [3, 3, 4, 4] && rows.allSatisfy {
            guard case .rule(let trace, false) = $0.decision else { return false }
            return trace.index == $0.code - 2 && $0.app == "Demo" && $0.source.tag == SyntheticEvent.kvmTag
        }, "HUD retains original KVM buttons and decisions without four skipped echoes")
        events.removeAll()
        try check(key(4, 1) && key(4, 2) && button(3, true) && key(5, 1) && key(4, 0) && button(3, false),
                  "A remap, a mouse remap and raw B can own the same destination")
        try check(events.map(code) == [11, 11] && events.last?.getIntegerValueField(.keyboardEventAutorepeat) == 1,
                  "Duplicate owners must not repeat or prematurely release B")
        try check(button(2, true) && input(3, 45, 0) && button(2, false) &&
                  router.samples()?.last?.decision == .sharedGesture("→", "#1 Right → b") &&
                  events.last?.type == .mouseMoved, "A shared gesture neither drags nor releases a held target")
        try check(key(5, 0) && events.count == 4 && events.last?.type == .keyUp && synthetic(events.last!),
                  "Release uses the first Down even when the last owner was raw")
        events.removeAll()
        try check(button(2, true) && input(3, 30, 0) && button(2, false) &&
                  events.map(\.type) == [.mouseMoved, .keyDown, .keyUp] && events.suffix(2).allSatisfy(synthetic)
                  && router.samples()?.last?.decision == .gesture("→", "#1 Right → b"), "Mapped gesture posts once")
        try check(button(2, true) && button(2, false) && events.suffix(2).map(\.type) == [.rightMouseDown, .rightMouseUp]
                  && events.suffix(2).allSatisfy(synthetic), "Plain right click replays exactly one pair")
        events.removeAll()
        try check(button(2, true), "Start a gesture before changing apps")
        config.frontmostPID = 10
        config.excludedFrontmostApp = gestures.excludedBundleIDs.contains("com.apple.screensharing")
        configure()
        try check(button(2, false) && events.isEmpty, "App switch cannot replay a pending click")
        try check(button(2, true) && input(3, 40, 0) && button(2, false) &&
                  events.map(\.type) == [.rightMouseDown, .rightMouseDragged, .rightMouseUp] &&
                  events.allSatisfy { SyntheticEvent.kind($0) == .kvmInjected } &&
                  router.samples()?.last?.decision == .excluded, "Screen Sharing bypasses right gestures")
        try check(button(4, true) && button(4, false) && events.suffix(2).allSatisfy(synthetic),
                  "Implicit Screen Sharing exclusion does not disable side buttons")
        config.mouseExcluded = true
        configure()
        try check(button(4, true) && button(4, false) && events.last?.type == .otherMouseUp &&
                  router.samples()?.last?.decision == .excluded, "Manual exclusions bypass the receiver mouse table")
        config.mouseExcluded = false
        config.excludedFrontmostApp = false
        configure()
        events.removeAll()
        try check(key(0xe4, 1) && key(0xe1, 1) && key(7, 1) && code(events.last!) == 123 &&
                  events.last!.flags.contains([.maskCommand, .maskShift]) && !events.last!.flags.contains(.maskControl),
                  "Side-specific keyboard matching preserves extra modifiers")
        try check(key(7, 0) && button(5, true) && key(0xe4, 0) && key(0xe1, 0) && key(6, 1) && button(5, false) &&
                  key(6, 0) && events.filter { code($0) == 99 }.map(\.type) == [.keyDown, .keyUp] &&
                  events.filter { code($0) == 99 }.allSatisfy(synthetic), "Media outputs share ownership and balance")
        events.removeAll()
        injector.emergency = .init(mods: ["control"], hid: 0x50)
        try check(button(4, true) && button(4, false) && events.isEmpty,
                  "A remap cannot invoke the registered emergency shortcut")
        injector.emergency = nil
        localKey = 11
        try check(key(4, 1) && key(4, 0) && events.isEmpty, "A local owner must not be released")
        localKey = nil
        try check(input(4, 0, 120, 1) && synthetic(events.last!) && router.samples()?.last?.decision == .reversed,
                  "Mouse reversal is a receiver synthetic output")
        try check(input(4, 0, 120) && SyntheticEvent.kind(events.last!) == .kvmInjected &&
                  router.samples()?.last?.decision == .pass, "Legacy wheel cannot trigger reversal by magnitude")
        events.removeAll()
        try check(key(4, 1) && button(3, true) && button(2, true) && input(2, 2, 0, tag: 5)
                  && injector.releaseAll() && events.map(\.type) == [.keyDown, .keyUp] && events.allSatisfy(synthetic),
                  "Core cleanup cancels right click and releases all shared outputs only once")
        try check(prepare() && button(4, true), "Next lease begins clean")
        injector.releaseIfCurrent(70)
        try check(button(2, true), "A stale takeover cannot clear a different generation")
        injector.revoke(canPost: false)
        try check(injector.needsRelease && !button(2, false) && !prepare(), "Lock fences further delivery until cleanup")
        refuse = .keyUp
        try check(!injector.releaseAll() && !prepare(), "Failed Up retains release responsibility")
        refuse = nil
        try check(injector.releaseAll() && events.map(\.type) == [.keyDown, .keyUp, .keyDown, .keyUp],
                  "Retry balances exactly once without replaying a right click")
        let old = router.inspect(true)
        router.inspect(false)
        router.inspect(true)
        router.observeInjection(rows[0], epoch: old)
        try check(router.samples()?.isEmpty == true, "Closed or cleared HUD rejects late KVM batches")
        try check(!yielded && !sent, "No injection or synthesis triggers local takeover, capture or switching")
        events.removeAll()
        try check(prepare() && key(4, 1), "Remote A owns B before local takeover")
        router.observeReceiver(71) { injector.releaseIfCurrent($0) }
        let physicalB = CGEvent(keyboardEventSource: nil, virtualKey: 11, keyDown: true)!
        physicalB.flags = []
        try check(router.route(physicalB, type: .keyDown) === physicalB && events.map(\.type) == [.keyDown]
                  && !key(4, 0), "Local B takes over the mapped target before release")
        router.observeReceiver(0) { _ in }
        let localUp = CGEvent(keyboardEventSource: nil, virtualKey: 11, keyDown: false)!
        try check(router.route(localUp, type: .keyUp) === localUp, "Physical B supplies the final release")
        // The receiver is already idle by the time Secure Input ends. The
        // outstanding Up must still see any new physical or mapped owner.
        func localKeyEvent(_ code: UInt16, _ down: Bool) -> CGEvent? {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            event.flags = []
            return router.route(event, type: event.type)
        }
        func deferRelease() {
            injector.revoke(canPost: false)
            router.observeReceiver(0) { _ in yielded = true }
        }
        var releaseTransitions: [Bool] = []
        router.receiverReleaseChanged = { [weak router] in
            if let router { releaseTransitions.append(router.receiverReleasePending) }
        }
        for failFirst in [false, true] {
            events.removeAll()
            router.observeReceiver(71) { _ in yielded = true }
            try check(prepare() && key(4, 1) && button(2, true), "Remote A owns B and starts right tracking")
            deferRelease()
            try check(router.receiverReleasePending && !router.prepare(lease) && !prepare() && !key(4, 0),
                      "Neither direction nor late packets can cross a deferred release")
            if failFirst {
                refuse = .keyUp
                try check(!injector.releaseAll() && !prepare(), "Failed retry cannot admit an overlapping lease")
                refuse = nil
            }
            try check(localKeyEvent(11, true) != nil && injector.releaseAll() && events.map(\.type) == [.keyDown],
                      "A physical B pressed after revocation must survive deferred release")
            try check(localKeyEvent(11, false) != nil && injector.releaseAll() && events.count == 1,
                      "Only the physical owner releases B, without a second Up or replayed click")
        }

        try check(releaseTransitions == [true, false, true, false] && !router.ownsKey(11),
                  "Retry does not revive reception or request duplicate listener changes")

        func localButton(_ number: UInt32, _ down: Bool) -> CGEvent? {
            let type: CGEventType = number == 0 ? (down ? .leftMouseDown : .leftMouseUp)
                : (down ? .otherMouseDown : .otherMouseUp)
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero,
                                mouseButton: number == 0 ? .left : .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
            event.flags = []
            return router.route(event, type: type)
        }
        func localCtrl(_ down: Bool) -> CGEvent? {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 62, keyDown: down)!
            event.type = .flagsChanged
            event.flags = down ? CGEventFlags(rawValue: 0x42000) : []
            return router.route(event, type: event.type)
        }
        events.removeAll()
        router.observeReceiver(71) { _ in yielded = true }
        try check(prepare() && key(4, 1) && key(6, 1) && button(4, true) && button(1, true)
                  && key(8, 1) && key(0xe4, 1), "Mapped key, media, arrow, button, raw E and right Ctrl are held")
        deferRelease()
        try check(localKeyEvent(0, true).map(code) == 11 && localKeyEvent(8, true) == nil &&
                  localButton(3, true).map(code) == 123 && localButton(0, true) != nil && localCtrl(true) != nil,
                  "Local keyboard, media and mouse mappings still work while remote cleanup waits")
        try check(router.ownsKey(11) && router.ownsMedia(mute) && router.ownsKey(123) &&
                  router.ownsButton(0) && router.ownsKey(62) && !router.ownsKey(14),
                  "Publish delivered targets and modifier sides independently of receive mode")
        refuse = .keyUp
        try check(!injector.releaseAll() && events.count == 6 && !prepare() && router.receiverReleasePending,
                  "All shared targets transfer, leaving only the rejected raw E Up")
        refuse = nil
        try check(injector.releaseAll() && events.count == 7 && events.last?.type == .keyUp && code(events.last!) == 14,
                  "Only the unowned output gets an Up on the next retry")
        try check(!router.receiverReleasePending && !router.ownsMedia(mute) && !router.ownsKey(123)
                  && !router.ownsButton(0) && !router.ownsKey(62) && !yielded,
                  "Ownership publication stops at settlement and never triggers a second yield")
        try check(localCtrl(false) != nil && localButton(0, false) != nil && localButton(3, false)?.type == .keyUp
                  && localKeyEvent(8, false) == nil && localKeyEvent(0, false)?.type == .keyUp,
                  "Local owners still supply their own final Ups")

        events.removeAll()
        router.observeReceiver(71) { _ in yielded = true }
        try check(prepare() && key(4, 1) && button(1, true), "Hold a key and button before a permission gap")
        deferRelease()
        router.simulateLoss(buttons: [], restored: false)
        try check(!router.receiverOwnersReady && router.receiverReleasePending && !prepare(),
                  "No retry against a stale snapshot while the tap is unavailable")
        router.simulateInstall(keys: [11], buttons: [0])
        try check(router.receiverOwnersReady && router.ownsKey(11) && router.ownsButton(0)
                  && injector.releaseAll() && events.count == 2 && !router.receiverReleasePending,
                  "First post-gap physical snapshot is published before a retry can release either target")
        try check(localKeyEvent(11, false) != nil && localButton(0, false) != nil,
                  "Reinstalled owner delivers the real final Ups")
        events.removeAll()
        router.observeReceiver(71) { _ in yielded = true }
        try check(prepare() && button(2, true), "A tracked right click has no delivered Down")
        deferRelease()
        try check(!injector.needsRelease && !router.receiverReleasePending && events.isEmpty,
                  "Pausing before a gesture finishes needs neither a synthetic click nor a cleanup listener")

        router.observeReceiver(71) { _ in yielded = true }
        try check(prepare() && key(0xe4, 1), "A lone modifier requires a real release")
        deferRelease()
        try check(router.receiverReleasePending && localCtrl(true) != nil && injector.releaseAll()
                  && events.count == 1 && localCtrl(false) != nil,
                  "A lone modifier retains ownership tracking across a pause")
        print("PASS deferred receiver cleanup, local handoff, partial retries and permission resync")

        events.removeAll()
        refuse = .rightMouseUp
        try check(prepare() && button(2, true) && !button(2, false), "Failed click release remains pending")
        refuse = nil
        try check(injector.releaseAll() && events.map(\.type) == [.rightMouseDown, .rightMouseUp]
                  && events.allSatisfy(synthetic), "Recovery retries only the missing synthetic Up")
        router.stop(canPost: false)
        try check(!router.receiverOwnersReady && !router.receiverReleasePending, "Stop retires the synchronized snapshot")
        print("PASS leased receiver remaps, gestures, exclusions, media, HUD, echo isolation, recording and cleanup")
    }

    static func ipcStartup(_ scratch: URL) throws {
        let local = scratch.appendingPathComponent("local-only")
        let lock = try KVMIPC.InstanceLock(directory: local)
        try withExtendedLifetime(lock) {
            let other = KVMController(router: InputRouter(testing: true)) { _ in }
            try check(other.claimInstance(directory: local) == .duplicate,
                      "A local-only instance also excludes a sharing build")
            try check(KVMIPC.metadata(local.appendingPathComponent("control.sock").path) == nil,
                      "Claiming the local instance must not create a control endpoint")
        }
        let stale = scratch.appendingPathComponent("stale")
        try check(mkdir(stale.path, 0o700) == 0, "Create a private test directory")
        let endpoint = stale.appendingPathComponent("control.sock").path
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        try check(fd >= 0, "Create a Unix socket to simulate a crash after bind")
        do {
            defer { close(fd) }
            let result = try KVMIPC.address(endpoint) { bind(fd, $0, $1) }
            try check(result == 0 && chmod(endpoint, 0o700) == 0 && !KVMIPC.privateSocket(endpoint),
                      "The crash residue is an owned socket with a non-publicable mode")
        }
        let router = InputRouter(testing: true)
        let owner = KVMController(router: router) { _ in }
        let second = KVMController(router: router) { _ in }
        try check(owner.claimInstance(directory: stale) == .primary && KVMIPC.privateSocket(endpoint),
                  "A bound stale socket is replaced securely after acquiring the lock")
        try check(second.claimInstance(directory: stale) == .duplicate, "A genuinely held lock identifies a duplicate")
        let unsafe = scratch.appendingPathComponent("unsafe")
        try check(mkdir(unsafe.path, 0o700) == 0, "Create an isolated endpoint directory")
        let link = unsafe.appendingPathComponent("control.sock")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: endpoint))
        try check(second.claimInstance(directory: unsafe) == .localOnly,
                  "An unsafe socket path disables KVM without treating the App as a duplicate")
        try check(KVMIPC.metadata(link.path).map { $0.st_mode & S_IFMT == S_IFLNK } == true,
                  "A rejected symlink is left intact")
        let doctor = KVMIPC.Request(v: 1, id: "startup-diagnostic", cmd: "doctor", args: [:])
        let response = KVMIPC.invoke(doctor, directory: unsafe)
        let checks = (response["data"] as? [String: Any])?["checks"] as? [String: Any]
        try check(KVMIPC.exitCode(response) == 3 && checks?["ipcIssue"] as? String == "unsafeSocket",
                  "Doctor explains that the rejected endpoint is unsafe")
        let imported = scratch.appendingPathComponent("imported")
        try check(mkdir(imported.path, 0o755) == 0 && chmod(imported.path, 0o755) == 0,
                  "Simulate a restored KeyArc directory")
        let importedServer = try KVMIPC.Server(directory: imported) { request, _, reply in
            reply(request.response(0))
        }
        try withExtendedLifetime(importedServer) {
            try check(KVMIPC.metadata(imported.path).map { $0.st_mode & 0o777 } == 0o700,
                      "A directory owned by the current UID is restricted to 0700")
            try check(KVMIPC.exitCode(KVMIPC.invoke(doctor, directory: imported)) == 0,
                      "CLI connects to the repaired directory")
        }
        let directoryLink = scratch.appendingPathComponent("linked-directory")
        try FileManager.default.createSymbolicLink(at: directoryLink, withDestinationURL: imported)
        do {
            _ = try KVMIPC.Server(directory: directoryLink) { _, _, _ in }
            throw Failure(message: "IPC must not follow a symlink directory")
        } catch KVMIPC.Failure.startup {}
        try check(KVMIPC.metadata(directoryLink.path).map { $0.st_mode & S_IFMT } == S_IFLNK,
                  "Rejected directory symlink is left intact")
        withExtendedLifetime(owner) {}
        print("PASS IPC fallback, genuine duplicate exclusion and stale socket recovery")
    }

    static func editorActions() throws {
        let router = InputRouter(testing: true)
        let controller = KVMController(router: router) { _ in }
        let actions = KVMController.editorActions
        try check(actions.contains("kvm.allow") && actions.contains("kvm.saveSettings") &&
                  !actions.contains("kvm.connect") && !actions.contains("kvm.execute"), "Editor accepts only public UI actions")
        var replies: [String: String] = [:]
        for command in ["kvm.state", "kvm.doctor", "kvm.recheck", "kvm.enable", "kvm.allow", "kvm.execute"] {
            controller.editorRequest(["action": command, "pairId": UUID().uuidString]) {
                replies[command] = $0 ?? ""
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while replies.count < 6 && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
        try check(replies["kvm.state"] == "" && replies["kvm.doctor"] == "" && replies["kvm.recheck"] == "" &&
                  replies["kvm.enable"] == "设备共享不可用" && replies["kvm.allow"] == "设备共享不可用" &&
                  replies["kvm.execute"] != "", "Editor UI states and mutations fail closed without a running core")
        print("PASS KVM editor action whitelist and unavailable-state replies")
    }

    static func ipc(_ scratch: URL) throws {
        let directory = scratch.appendingPathComponent("ipc")
        let makeRequest: (String, String?, Int) -> KVMIPC.Request = { cmd, target, version in
            .init(v: version, id: UUID().uuidString, cmd: cmd, args: target.map { ["target": $0] } ?? [:])
        }
        let missing = KVMIPC.invoke(makeRequest("status", nil, 1), directory: directory)
        try check(KVMIPC.exitCode(missing) == 3, "Missing GUI must return 3 without a side effect")
        let server = try KVMIPC.Server(directory: directory) { request, _, reply in
            let data: [String: Any] = ["topologyReady": true, "displayGeneration": 42, "mode": "local"]
            let code = ["denied": 4, "offline": 5, "timeout": 6, "display": 7, "storage": 1]
            let matching = request.target.map {
                KVMIPC.matchingDevices($0, aliases: ["012": "ambiguous", "034": "ambiguous"], trusted: [:], discovered: [])
            } ?? []
            reply(request.response(matching.count > 1 ? 2 : request.target.flatMap { code[$0] } ?? 0, data: data))
        }
        try withExtendedLifetime(server) {
            do {
                _ = try KVMIPC.Server(directory: directory) { _, _, _ in }
                throw Failure(message: "Second GUI may not elect itself")
            } catch KVMIPC.Failure.duplicate {}
            let status = KVMIPC.invoke(makeRequest("status", nil, 1), directory: directory)
            try check((status["data"] as? [String: Any])?["displayGeneration"] as? Int == 42,
                      "Status crosses the real socket with its display generation")
            for command in ["status", "devices", "switch", "return", "enable", "disable", "doctor", "pair"] {
                try cli(command, target: ["switch", "pair"].contains(command) ? "local" : nil, code: 0, directory: directory)
            }
            for (target, code) in [("storage", 1), ("ambiguous", 2), ("denied", 4), ("offline", 5), ("timeout", 6), ("display", 7)] {
                try cli("switch", target: target, code: code, directory: directory)
            }
            let version = KVMIPC.invoke(makeRequest("status", nil, 2), directory: directory)
            try check(KVMIPC.exitCode(version) == 8, "Version is checked by the IPC server")
        }
        let link = scratch.appendingPathComponent("ipc-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        try check(KVMIPC.exitCode(KVMIPC.invoke(makeRequest("status", nil, 1), directory: link)) == 3,
                  "Symlink directory must be refused")
        print("PASS CLI JSON, exit codes 0–8, peer credentials and single instance over a real Unix socket")
    }

    static func cli(_ command: String, target: String?, code: Int, directory: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        process.arguments = ["cli", directory.path, command] + (target.map { [$0] } ?? []) + ["--json"]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        try check(process.terminationStatus == Int32(code), "CLI \(command) must exit \(code)")
        let response = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        try check(data.last == 10 && data.filter { $0 == 10 }.count == 1 &&
                  response.map(KVMIPC.exitCode) == code, "CLI must emit a single JSON line")
    }
}

extension KVMTests {
    static func extraButtons() throws {
        var records: [KeyArcKvmInput] = []
        var releases: [Int] = []
        let router = InputRouter(testing: true, testRelease: { releases.append($0) })
        router.attach(send: { records.append($0); return .accepted }, revoked: {})
        var settings = InputRouter.Settings()
        func button(_ n: Int, _ type: CGEventType) -> CGEvent? {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n))
            event.setIntegerValueField(.mouseEventDeltaX, value: 8)
            event.flags = []
            return router.route(event, type: type)
        }
        router.inspect(true)
        router.simulatedSender = 7
        for n in 2...4 {
            let session = MouseRecording(id: n)
            var captured: [Int] = []
            session.completion = { number, _ in captured.append(number ?? -1) }
            settings.mouseRecording = session
            router.configure(settings, listen: true, canPost: true)
            try check(button(n, .otherMouseDown) == nil && captured == [n], "One shot")
            try check(button(41, .otherMouseDown) != nil, "High native down delivered")
            let lease = InputRouter.Lease(generation: UInt64(n), epoch: 4)
            try check(router.prepare(lease) && router.activate(lease, peer: UUID()), "Remote capture")
            try check(releases.last == 256 + 41, "Held high button released before switching")
            try check(button(n, .otherMouseUp) == nil && records.isEmpty, "Quarantine consumes recorded up")
            try check(button(41, .otherMouseDragged) == nil && button(41, .otherMouseUp) == nil
                      && button(50, .otherMouseDown) == nil && records.isEmpty, "No unsupported frames or drag")
            try check(router.samples()?.last?.decision == .unsupported, "Unsupported not reported as sent")
            try check(button(n, .otherMouseDown) == nil && button(n, .otherMouseUp) == nil
                      && records.map(\.a) == [Int32(n + 1), Int32(n + 1)], "Next supported click forwarded")
            try check(router.samples()?.last?.decision == .submitted, "Real submission traced")
            router.returnLocal()
            try check(button(50, .otherMouseUp) == nil && button(n, .otherMouseDown) != nil
                      && button(n, .otherMouseUp) != nil, "Next local click unaffected")
            records.removeAll()
        }
        let cancelled = MouseRecording(id: 7)
        settings.mouseRecording = cancelled
        router.configure(settings, listen: true, canPost: true)
        router.observeReceiver(4) { _ in }
        try check(cancelled.finished, "Receiver takeover cancels recording")
        router.observeReceiver(0) { _ in }
        settings.mouseRecording = nil
        settings.mouseRules = try MouseRuleDocument(text: #"""
        {"schemaVersion":1,"rules":[{"buttonNumber":3,"to":"b","enabled":true,"modifiers":[],"allowExtraModifiers":false}]}
        """#, keyMap: KeyMap())
        router.configure(settings, listen: true, canPost: true)
        try check(button(3, .otherMouseDown)?.type == .keyDown, "Local mapping before tap loss")
        router.simulateLoss(buttons: [3])
        try check(router.samples()?.isEmpty == true && releases.last == Int(KeyMap().code(for: "b")!)
                  && button(3, .otherMouseUp) == nil, "Loss clears samples, releases output and fences original up")
        print("PASS high buttons, recording quarantine across leases, delivery, unsupported decisions and tap loss")
    }
}

extension KVMTests {
    static func recoveryAndOwnership() throws {
        let map = KeyMap()
        let b = Int(map.code(for: "b")!)
        var released: [Int] = []
        let router = InputRouter(testing: true, testRelease: { released.append($0) })
        var settings = InputRouter.Settings()
        settings.mouseRules = try MouseRuleDocument(text: #"""
        {"schemaVersion":1,"rules":[
         {"buttonNumber":17,"to":"b","enabled":true,"modifiers":[],"allowExtraModifiers":false},
         {"buttonNumber":3,"to":"b","enabled":true,"modifiers":[],"allowExtraModifiers":false}]}
        """#, keyMap: map)
        settings.keyboard = true
        settings.rules = try RuleDocument(text: #"[{"from":"escape","to":"cmd+w"},{"from":"a","to":"b"}]"#,
                                          keyMap: map).compiled
        settings.gestures = true
        settings.showOverlay = false
        settings.gestureActions = try GestureDocument(text: #"[{"gesture":"R","name":"Pulse","to":"b"}]"#,
                                                        keyMap: map).compiled
        func apply(_ listen: Bool = true) {
            router.configure(settings, listen: listen, canPost: true)
        }
        func button(_ n: Int, _ type: CGEventType) -> CGEvent? {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(n))
            event.flags = []
            return router.route(event, type: type)
        }
        func key(_ code: Int, _ down: Bool, flags: CGEventFlags = []) -> CGEvent? {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)!
            event.flags = flags
            return router.route(event, type: down ? .keyDown : .keyUp)
        }
        func gesture() {
            for type in [CGEventType.rightMouseDown, .rightMouseUp] {
                let point = CGPoint(x: type == .rightMouseDown ? 0 : 100, y: 0)
                let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .right)!
                event.flags = []
                _ = router.route(event, type: type)
            }
            router.simulateGestureFlush()
        }
        apply()
        router.simulateLoss(keys: [b], buttons: [4])
        try check(released.isEmpty && button(17, .otherMouseDown) == nil && button(17, .otherMouseUp) == nil,
                  "A B down delivered during the gap is counted as a physical owner")
        try check(key(b, false) != nil && button(4, .otherMouseUp) != nil,
                  "New keyboard and button presses during tap loss retain their native ups")
        _ = key(b, true)
        router.simulateLoss(keys: [b], buttons: [])
        try check(released == [b] && key(b, false) == nil,
                  "A pre-loss B was released by recovery and its physical up remains isolated")
        released.removeAll()
        print("PASS recovery distinguishes pre-loss and newly delivered presses")
        router.simulateInstall(keys: [b])
        try check(button(17, .otherMouseDown) == nil && button(17, .otherMouseUp) == nil,
                  "An already-delivered physical target is neither pressed again nor released")
        gesture()
        try check(released.isEmpty && key(b, false) != nil, "Physical up remains the final owner")
        try check(button(17, .otherMouseDown)?.type == .keyDown, "Mouse presses target")
        gesture()
        try check(released.isEmpty && button(17, .otherMouseUp)?.type == .keyUp, "Gesture cannot release a mapped target")
        _ = key(0, true)
        gesture()
        try check(released.isEmpty && key(0, false)?.type == .keyUp, "Keyboard ownership also covers gestures")
        gesture()
        try check(released == [b], "Unowned gestures emit one pulse")
        print("PASS initial physical ledger and shared keyboard, mouse and gesture targets")

        var drains = 0
        router.drained = { drains += 1 }
        router.simulatedSender = 22
        _ = button(17, .otherMouseDown)
        router.simulateLoss(buttons: [17])
        try check(released.last == b && button(17, .otherMouseDragged) == nil && button(17, .otherMouseUp) == nil,
                  "A live mapping remains fenced when recovery itself releases its target")
        for number in [17, 3] {
            for recording in [false, true] {
                settings.mouseRecording = recording ? MouseRecording(id: number) : nil
                apply()
                let down = button(number, .otherMouseDown)
                try check(recording ? settings.mouseRecording?.finished == true && down == nil : down?.type == .keyDown,
                          "Mapped or recorded down")
                settings.mouseRecording = nil
                apply(false)
                let before = drains
                router.simulateLoss(buttons: [number])
                try check(drains == before && button(number, .otherMouseDragged) == nil && button(number, .otherMouseUp) == nil,
                          "Held buttons remain isolated after loss")
                try check(drains == before + 1, "Quarantined up completes drain exactly once")
                apply()
                try check(button(number, .otherMouseDown)?.type == .keyDown && button(number, .otherMouseUp)?.type == .keyUp,
                          "First new click after recovery survives")
                _ = button(number, .otherMouseDown)
                apply(false)
                router.simulateLoss(buttons: [])
                try check(drains == before + 2, "Lost up during downtime finishes drain without an event")
            }
        }
        apply()
        _ = button(17, .otherMouseDown)
        apply(false)
        router.simulateLoss(buttons: [17], restored: false)
        try check(drains == 9, "Failed reinstall also completes drain")
        print("PASS recovery resync, raw 17 and low button quarantine, missing ups and failed reinstall")

        let recording = MouseRecording(id: 100)
        settings.mouseRecording = recording
        var results: [Int] = []
        recording.completion = { value, _ in results.append(value ?? -1) }
        router.simulatedSender = 0
        apply()
        try check(button(17, .otherMouseDown) == nil && button(17, .otherMouseUp) == nil
                  && results.isEmpty, "Untrusted mapped click cannot trigger rules or capture")
        try check(button(4, .otherMouseDown) == nil && button(4, .otherMouseUp) == nil
                  && results.isEmpty, "Untrusted non-mapped click cannot escape to WebKit")
        try check(key(53, true) == nil && results == [-1], "Escape cancels without invoking cmd+w")
        settings.mouseRecording = nil
        apply(false)
        try check(key(53, false) == nil && drains == 10, "Paired cancellation up consumed after last listener closed")
        apply()
        try check(key(53, true)?.flags.contains(.maskCommand) == true && key(53, false) != nil, "Next Escape remaps")
        var revoked = false
        router.attach(send: { _ in .accepted }, revoked: { revoked = true })
        router.setSwitching(.init(emergency: .init(mods: ["control"], hid: 41))) { _ in }
        settings.mouseRecording = MouseRecording(id: 101)
        apply()
        try check(key(53, true, flags: .maskControl) != nil && revoked && key(53, false) != nil,
                  "Emergency route still takes precedence over cancellation")
        print("PASS untrusted recording isolation, mapped Escape cancellation and emergency priority")
    }

    static func inputInspector() throws {
        try inspectorHUD()
        try inspectorAutoClearControl()
        try inspectorHistorySelection()
        try inspectorPermissionDuringRead()
        try inspectorLifecycle()
        try inspectorAutoClear()
        try stalledInspection()
    }

    static func inspectorHUD() throws {
        // Same slots and presentation data used by the native HUD. No NSWindow,
        // input listener, system text conversion or real sender lookup.
        typealias Layout = InspectorHUDLayout
        func slots(_ frames: [CGRect], in box: CGRect) throws {
            for (index, frame) in frames.enumerated() {
                try check(box.contains(frame) && !frame.isEmpty, "HUD slot inside its container")
                for sibling in frames.prefix(index) {
                    try check(frame.intersection(sibling).isEmpty, "HUD labels never overlap")
                }
            }
        }
        try check((340...380).contains(Layout.frame.width) && Layout.frame.height <= 450 &&
                  Layout.controls.count == 3 && Layout.controls.allSatisfy { $0.width >= 24 && $0.height >= 24 },
                  "Compact borderless HUD with three click targets")
        try slots([Layout.title, Layout.card, Layout.recent, Layout.autoClear, Layout.wheel, Layout.scroll, Layout.hint]
                  + Layout.controls, in: Layout.frame)
        try check(Layout.controls.allSatisfy { $0.midY == Layout.autoClear.midY } &&
                  Layout.autoClear.maxY < Layout.card.minY &&
                  Layout.controls[0].minX - Layout.autoClear.maxX >= 8, "Auto-clear aligns with the toolbar")
        try slots([Layout.app, Layout.status, Layout.icon, Layout.headline, Layout.edge,
                   Layout.raw, Layout.modifiers, Layout.source, Layout.outcome], in: Layout.card)
        let row = CGRect(x: 0, y: 0, width: Layout.documentSize(20).width, height: Layout.rowHeight)
        try slots([Layout.rowKey, Layout.rowBadge, Layout.rowSource, Layout.rowApp], in: row)
        try check(Layout.scroll.height >= 5 * row.height && Layout.documentSize(20).height == 20 * row.height &&
                  Layout.documentSize(5).height == Layout.scroll.height && row.width + 16 <= Layout.scroll.width,
                  "Five whole rows above the fold, twenty scrollable, scroller outside text")
        let screen = CGRect(x: -800, y: 40, width: 800, height: 500)
        let distant = Layout.frame.offsetBy(dx: 1500, dy: -900)
        try check(screen.contains(Layout.clamped(distant, to: screen)), "Panel returns to the smaller display")
        print("PASS HUD geometry, title controls, primary card, five complete rows, scroll clearance and relocation")

        for phase: InspectorSession.Phase in [.waitingForVisibility, .starting, .running, .paused, .interrupted] {
            let zh = InspectorHUDControls(phase: phase, english: false)
            let en = InspectorHUDControls(phase: phase, english: true)
            let active = phase.webState["starting"] == true || phase.webState["running"] == true
            try check(zh.labels == [active ? "暂停" : "继续", "清空历史", "关闭"] &&
                      en.labels == [active ? "Pause" : "Resume", "Clear history", "Close"] &&
                      en.pauseSymbol == (active ? "pause.fill" : "play.fill") && en.paused != active &&
                      zh.title == "KeyArc 输入检测" && en.title == "KeyArc Input Inspector",
                      "Bilingual first-click controls and native/web state agree")
        }
        let event = CGEvent(keyboardEventSource: nil, virtualKey: 123, keyDown: true)!
        event.flags = Modifiers.replacing([], with: Set(["leftCtrl"]))
        var key = InputSample(event, type: .keyDown, app: "Finder")!
        func entry(_ sample: InputSample, _ english: Bool = false) -> InspectorHUDEntry {
            InspectorHUDEntry(sample, detail: .init(origin: sample.keyboard ? .keyboard : .mouse, product: "Demo"),
                              english: english)
        }
        let left = entry(key)
        try check(left.headline == "⌃ ←" && left.edge == "↓ 按下" && left.raw.contains("keyCode=123") &&
                  left.raw.contains("flags=0x") && left.modifiers == "修饰键=左⌃" && left.source.contains("Demo") &&
                  left.tone == .neutral && left.app == "Finder", "ANSI symbols, side, raw metadata and inferred device")
        for code in 123...126 {
            let arrow = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: true)!
            arrow.flags = CGEventFlags(rawValue: 0xa40001)
            let raw = entry(InputSample(arrow, type: .keyDown, app: "Finder")!, true)
            try check(raw.headline == "⌃ " + ["←", "→", "↓", "↑"][code - 123] &&
                      raw.raw.hasSuffix("flags=0xa40001") && raw.modifiers == "Mods=L⌃ fn" && !raw.rowKey.contains("fn"),
                      "Implicit Fn stays in raw metadata without claiming a physical Fn press")
        }
        key.count = 7
        try check(entry(key, true).rowKey == "↓  ⌃ ← ×7", "Repeats stay grouped")
        let right = CGEvent(keyboardEventSource: nil, virtualKey: 54, keyDown: false)!
        right.flags = Modifiers.replacing([], with: Set(["leftCmd"]))
        let flags = InputSample(right, type: .flagsChanged, app: "Test")!
        try check(entry(flags, true).headline == "R⌘" && entry(flags, true).edge == "↑ Up" &&
                  entry(flags, true).modifiers == "Mods=L⌘", "One side can release while the other stays down")
        print("PASS HUD English and Chinese control state, keyboard symbols, side releases and repeat count")

        let mouse = CGEvent(mouseEventSource: nil, mouseType: .otherMouseDown, mouseCursorPosition: .zero, mouseButton: .center)!
        mouse.flags = []
        mouse.setIntegerValueField(.mouseEventButtonNumber, value: 3)
        var button = InputSample(mouse, type: .otherMouseDown, app: "Browser")!
        button.decision = .rule(RuleTrace(index: 2, name: "浏览器后退", output: .key("cmd+[")), shared: false)
        let shown = entry(button)
        try check(shown.headline == "Mouse Button 4" && shown.raw.contains("buttonNumber=3") &&
                  shown.badge == "已改键" && shown.tone == .green && shown.outcome == "#3 浏览器后退 ⇒ ⌘ [" &&
                  shown.rowBadge.hasPrefix("#3") && entry(button, true).rowBadge == "#3  Remapped ⇒ ⌘ [", "Side-button remap")
        let trace = RuleTrace(index: 1, name: "查看右侧桌面", output: .key("ctrl+right"))
        for (down, up, event): (CGEventType, CGEventType, CGEvent) in [
            (.keyDown, .keyUp, event), (.otherMouseDown, .otherMouseUp, mouse)
        ] {
            var pressed = InputSample(event, type: down, app: "Test")!
            var released = InputSample(event, type: up, app: "Test")!
            pressed.decision = .rule(trace, shared: false)
            released.decision = pressed.decision
            try check(entry(pressed).badge == "已改键" && entry(pressed, true).badge == "Remapped" &&
                      entry(released).badge == "配对释放" && entry(released, true).rowBadge == "#2  Released ⇒ ⌃ →" &&
                      entry(released).outcome == "#2 查看右侧桌面 ⇒ ⌃ →" && entry(released).edge == "↑ 抬起" &&
                      entry(released).raw.contains("flags=0x") && entry(released).modifiers.hasPrefix("修饰键="),
                      "Only a paired release gets the release badge and the arrow key stays distinct")
            released.decision = .rule(trace, shared: true)
            try check(entry(released, true).badge == "Released" && entry(released, true).outcome.hasSuffix("Already held"),
                      "A shared destination remains held even after this source releases")
        }
        try check(InputDecision.rule(trace, shared: false).label(false) == "#2 查看右侧桌面 ⇒ ctrl+right",
                  "The plain rule label also uses the double-line arrow")
        button.decision = .rule(RuleTrace(index: 7, name: "long\n" + String(repeating: "n", count: 180),
                                          output: .media("PLAY")), shared: false)
        try check(!entry(button).outcome.contains("\n") && entry(button).outcome.hasSuffix("播放 / 暂停") &&
                  entry(button, true).rowBadge.hasSuffix("PLAY"), "Long notes cannot create extra lines or hide row actions")
        for (kind, name): (CGEventType, String) in [(.leftMouseUp, "左键"), (.rightMouseUp, "右键")] {
            let up = entry(InputSample(mouse, type: kind, app: "Browser")!)
            try check(up.edge == "↑ 抬起" && up.raw.contains(name), "Left/right buttons retain true up edges")
        }
        for (decision, tone): (InputDecision, InspectorHUDEntry.Tone) in [
            (.excluded, .amber), (.pass, .neutral), (.submitted, .blue), (.marked, .neutral),
            (.failed, .red), (.unsupported, .red), (.gesture("→", ""), .neutral), (.gesture("←", "#4 Back"), .green)
        ] {
            button.decision = decision
            try check(entry(button).tone == tone && !entry(button, true).outcome.isEmpty, "Actual decision drives both layouts")
        }
        let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
        wheel.flags = []
        var buffer = InspectionBuffer()
        buffer.reset(active: true)
        buffer.append(button)
        for _ in 0..<8 { buffer.append(InputSample(wheel, type: .scrollWheel, app: "Browser")!) }
        try check(buffer.rows.count == 1 && entry(buffer.rows[0]).headline == "Mouse Button 4",
                  "Merged wheel count never replaces the key card")
        let wheelEntry = entry(buffer.drain().last!, true)
        try check(wheelEntry.source.contains("Demo") && wheelEntry.wheelLabel == "Wheel ×8 · Mouse ≈ · Browser · Passed",
                  "Wheel badge preserves the app and decision without repeating the product name")
        print("PASS HUD side buttons, raw numbers, action labels, decision colors, mouse edges and wheel isolation")
    }

    static func inspectorLifecycle() throws {
        // Run the panel's real state transitions and timer without creating an
        // NSApplication, a window or a system tap.
        let router = InputRouter(testing: true)
        let session = InspectorSession(router: router)
        let off = ["enabled": false, "starting": false, "running": false]
        let pending = ["enabled": true, "starting": true, "running": false]
        let active = ["enabled": true, "starting": false, "running": true]
        let paused = ["enabled": true, "starting": false, "running": false]
        var states: [[String: Bool]] = []
        var listenerChanges: [Bool] = []
        var ticks = 0
        session.tick = { ticks += 1 }
        session.changed = { [weak session] previous in
            guard let phase = session?.phase else { return }
            if previous.webState != phase.webState { states.append(phase.webState) }
            if previous.needsListener != phase.needsListener { listenerChanges.append(phase.needsListener) }
        }
        func sample() {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)!
                event.flags = []
                _ = router.route(event, type: event.type)
            }
        }
        func checkPanel(_ windowOpen: Bool = true, occluded: Bool = false, permitted: Bool = true, listener: Bool? = nil) {
            session.check(windowOpen: windowOpen, occluded: occluded, permitted: permitted, listener: listener)
        }
        try check(session.phase.webState == off && session.timer == nil, "Closed by default")
        session.open()
        let first = session.timer!
        for _ in 0..<12 {
            session.open()
            checkPanel(occluded: true)
            first.fire()
            sample()
        }
        try check(states == [pending] && listenerChanges.isEmpty && session.timer === first &&
                  ticks == 12 && router.samples() == nil, "Late initial visibility never closes the panel or collects")
        checkPanel()
        for _ in 0..<4 { checkPanel() }
        sample()
        try check(states == [pending] && listenerChanges == [true] && router.samples() == nil,
                  "A pending listener refresh does not report a pause or start sampling")
        checkPanel(listener: true)
        let epoch = session.epoch
        for _ in 0..<4 { checkPanel(listener: true) }
        sample()
        try check(states == [pending, active] && session.timer === first && session.epoch == epoch &&
                  router.samples()?.count == 2, "Foreground refreshes do not restart an active panel")
        sample()
        session.resetBuffer()
        try check(!router.inspecting(epoch) && router.samples()?.isEmpty == true, "Clear invalidates prior samples")
        session.pause()
        checkPanel(listener: true)
        session.open()
        sample()
        try check(session.phase == .paused && session.timer === first && router.samples() == nil,
                  "Pause stops sampling and keeps one privacy watch")
        session.resume(windowOpen: true, permitted: true)
        checkPanel(listener: true)
        sample()
        session.history.append(router.samples() ?? [])
        let resumed = session.epoch
        for occluded in [true, false, true, false] {
            checkPanel(occluded: occluded, listener: true)
            try check(session.phase == .running && session.epoch == resumed && session.history.rows.count == 2,
                      "Mission Control, Space changes and transient cover preserve capture and history")
        }
        sample()
        try check(router.samples()?.count == 2, "Input still arrives after transient occlusion")
        checkPanel(false, occluded: true)
        router.simulateLoss(buttons: [])
        checkPanel(listener: true)
        sample()
        try check(states == [pending, active, paused, pending, active] && listenerChanges == [true, false, true] &&
                  session.phase == .running && session.timer === first && session.epoch == resumed &&
                  session.history.rows.count == 2 && router.samples()?.count == 2,
                  "Hidden panels and a successful tap reinstall preserve history and continue capturing")
        print("PASS inspector initial visibility, listener acknowledgement, manual pause, clear, occlusion and tap recovery")

        session.close()
        session.open()
        let opening = session.timer!
        checkPanel()
        session.close()
        session.close()
        session.suspend()
        checkPanel(listener: true)
        try check(session.phase.webState == off && session.timer == nil && !opening.isValid,
                  "Closing during start rejects late listener and visibility notifications")
        session.open()
        checkPanel()
        checkPanel(listener: true)
        let old = session.epoch
        sample()
        var late: Bool?
        router.readSamples(old) { late = $0 == nil }
        session.close()
        session.open()
        checkPanel()
        checkPanel(listener: true)
        let fresh = session.epoch
        let limit = Date().addingTimeInterval(1)
        while late == nil && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.01)) }
        try check(late == true && old != fresh && router.inspecting(fresh) && router.samples()?.isEmpty == true,
                  "Rapid reopen rejects the old batch and starts empty")
        session.close()
        let before = ticks
        first.fire()
        opening.fire()
        try check(ticks == before && !router.inspecting(fresh), "Closed timers and gates stay inactive")
        print("PASS inspector quick close, duplicate callbacks, reopen, stale batches and timer cancellation")

        for manuallyPaused in [false, true] {
            session.open()
            checkPanel()
            checkPanel(listener: true)
            sample()
            session.history.append(router.samples() ?? [])
            if manuallyPaused { session.pause() }
            checkPanel(permitted: false)
            try check(session.phase == .permission && session.history.rows.count == 2 &&
                      router.samples() == nil && session.history.timer == nil,
                      "Permission loss stops capture and retains visible history")
            checkPanel(permitted: false, listener: true)
            try check(session.phase == .permission, "A stale listener callback cannot override missing permission")
            checkPanel()
            checkPanel(listener: true)
            try check(session.phase == (manuallyPaused ? .paused : .running) && session.history.rows.count == 2,
                      "Permission restoration resumes capture unless the user manually paused")
            session.close()
            try check(session.history.rows.isEmpty && session.timer == nil, "Closing clears the retained entries")
        }

        for cause in ["tap", "failure"] {
            session.open()
            checkPanel()
            checkPanel(listener: cause != "failure")
            sample()
            session.history.append(router.samples() ?? [])
            if cause == "tap" {
                router.simulateLoss(buttons: [], restored: false)
                checkPanel()
            }
            checkPanel(listener: true)
            session.resume(windowOpen: false, permitted: true)
            let count = cause == "tap" ? 2 : 0
            try check(session.phase == .interrupted && session.phase.webState == paused &&
                      session.timer == nil && router.samples() == nil && session.history.rows.count == count,
                      "Listener failure stops capture and retains visible entries")
            session.resume(windowOpen: true, permitted: true)
            checkPanel(listener: true)
            try check(session.phase == .running && router.samples()?.isEmpty == true, "Manual recovery after \(cause)")
            session.close()
        }
        print("PASS inspector permission retention and recovery, manual pause, failed listener and tap loss")

        // Real owner heartbeat, but no system listener is requested or installed.
        let owner = InputRouter()
        let waiting = InspectorSession(router: owner)
        waiting.open()
        waiting.check(windowOpen: true, permitted: true)
        let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        defer { resume.signal() }
        Thread.sleep(forTimeInterval: 0.04)
        owner.simulateOwnerWork {
            entered.signal()
            _ = resume.wait(timeout: .now() + 2)
        }
        try check(entered.wait(timeout: .now() + 1) == .success, "Owner stalled during listener setup")
        let applied = owner.configureFromHost(.init(), listen: false, canPost: false, retry: false)
        waiting.check(windowOpen: true, permitted: true, listener: applied?.running)
        try check(applied == nil && waiting.phase == .starting && waiting.epoch == 0,
                  "Short configuration timeout leaves the panel pending without capture")
        Thread.sleep(forTimeInterval: 0.14)
        waiting.check(windowOpen: true, permitted: true)
        waiting.check(windowOpen: true, permitted: true, listener: true)
        try check(waiting.phase == .interrupted && waiting.timer == nil && waiting.epoch == 0,
                  "Missed heartbeat stops startup and prevents late recovery")
        print("PASS inspector short owner timeout versus missed heartbeat")
    }

    static func inspectorAutoClearControl() throws {
        // Exercise the actual target-action connection without ordering the HUD on screen.
        _ = NSApplication.shared
        let inspector = InputInspector(router: InputRouter(testing: true))
        let hud = inspector.testHUD
        let control = hud.autoClear
        for english in [false, true] {
            hud.configure(phase: .closed, english: english)
            let frame = control.frame
            try check(control.cell.map { $0.cellSize.width <= frame.width && $0.cellSize.height <= frame.height } == true,
                      "The entire bilingual checkbox fits its toolbar slot")
            let checkbox = NSPoint(x: frame.minX + 7, y: frame.midY)
            let label = NSPoint(x: frame.minX + 30, y: frame.midY)
            let title = NSPoint(x: InspectorHUDLayout.title.midX, y: InspectorHUDLayout.title.midY)
            try check(hud.hitTest(hud.convert(title, to: hud.superview)) === hud,
                      "Decorative HUD text still drags the panel")
            for button in [hud.pause, hud.clear, hud.closeButton] {
                let center = NSPoint(x: button.frame.midX, y: button.frame.midY)
                try check(hud.hitTest(hud.convert(center, to: hud.superview)) === button,
                          "Every toolbar button accepts clicks")
            }
            let scroll = NSPoint(x: InspectorHUDLayout.scroll.midX, y: InspectorHUDLayout.scroll.midY)
            let scrollHit = hud.hitTest(hud.convert(scroll, to: hud.superview))
            try check(scrollHit is NSScrollView || scrollHit?.enclosingScrollView != nil,
                      "The scroll area still receives input")
            for (point, state): (NSPoint, NSControl.StateValue) in [(checkbox, .on), (label, .off)] {
                let hit = hud.hitTest(hud.convert(point, to: hud.superview)) as? NSButton
                try check(hit === control && control.acceptsFirstMouse(for: nil) && !control.needsPanelToBecomeKey,
                          "Both checkbox and label receive the first click on an inactive HUD")
                hit?.performClick(nil)
                try check(control.state == state && inspector.testAutoClearEnabled == (state == .on),
                          "The switch action updates the inspector history setting")
            }
        }
        print("PASS inspector bilingual auto-clear checkbox and label hit testing and target-action")
    }

    static func inspectorHistorySelection() throws {
        _ = NSApplication.shared
        let inspector = InputInspector(router: InputRouter(testing: true))
        let hud = inspector.testHUD, session = inspector.testSession
        inspector.permitted = { true }
        func startListening() {
            session.check(windowOpen: true, permitted: true)
            session.check(windowOpen: true, permitted: true, listener: true)
        }
        let older = InputSample(received: .otherMouseUp, code: 3, flags: .maskCommand, app: "Finder",
                                autorepeat: false, decision: .excluded)
        let newest = InputSample(received: .keyDown, code: 0, flags: [], app: "Safari",
                                 autorepeat: false, decision: .pass)
        let click = NSEvent.mouseEvent(with: .leftMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        func hitRow(_ index: Int) -> NSView? {
            let row = hud.testRow(index)
            let text = NSPoint(x: InspectorHUDLayout.rowKey.midX, y: InspectorHUDLayout.rowKey.midY)
            return hud.hitTest(row.convert(text, to: hud.superview))
        }
        session.open()
        startListening()
        session.history.append([older, newest])
        inspector.refreshLanguage()
        try check(hitRow(1) !== hud.testRow(1) && hud.testCard[1] == "A", "Live rows leave the newest input on the card")

        session.pause()
        let base = hud.testCard
        let row = hitRow(1)
        try check(row === hud.testRow(1) && row?.acceptsFirstMouse(for: nil) == true &&
                  row?.needsPanelToBecomeKey == false && row?.mouseDownCanMoveWindow == false,
                  "A paused row receives the first click over its text without dragging or activating")
        try check(hitRow(2) !== hud.testRow(2), "Empty history slots cannot be selected")
        row?.mouseDown(with: click)
        let english = base[4].hasPrefix("Mods=")
        let expected = InspectorHUDEntry(older, detail: nil, english: english)
        try check(row?.layer?.borderWidth == 1 &&
                  hud.testCard == [expected.app, expected.headline, expected.edge, expected.raw,
                                   expected.modifiers, expected.source, expected.outcome, expected.badge],
                  "The selected row is highlighted and every detail comes from that sample")
        hitRow(0)?.mouseDown(with: click)
        try check(hud.testRow(0).layer?.borderWidth == 1 && row?.layer?.borderWidth == 0 && hud.testCard[0] == "Safari",
                  "Selecting another row moves the highlight and updates the card")

        session.resume(windowOpen: true, permitted: true)
        startListening()
        try check(hud.testRow(0).layer?.borderWidth == 0 && hud.testCard[1] == "A", "Resume clears selection and follows the newest input")
        session.pause()
        hitRow(1)?.mouseDown(with: click)
        hud.clear.performClick(nil)
        try check(hud.testRow(1).layer?.borderWidth == 0 && session.history.rows.isEmpty && hud.testCard[3].isEmpty,
                  "Clear removes selection and history while paused")

        session.resume(windowOpen: true, permitted: true)
        startListening()
        session.history.append([older, newest])
        session.pause()
        hitRow(1)?.mouseDown(with: click)
        inspector.permissionLost()
        try check(session.history.rows.count == 2 && !hud.testRow(1).isHidden &&
                  hud.testCard[7] == (english ? "Permission required" : "缺少辅助功能权限"),
                  "Revoking permissions keeps the rows visible and shows the permission badge")
        startListening()
        hitRow(1)?.mouseDown(with: click)
        inspector.close()
        try check(hud.testRow(1).layer?.borderWidth == 0 && hud.testRow(1).isHidden && session.history.rows.isEmpty,
                  "Closing clears selection and history")
        print("PASS paused history hit testing, full selected detail, highlight, resume, clear, permission badge and close")
    }

    static func inspectorPermissionDuringRead() throws {
        _ = NSApplication.shared
        let router = InputRouter(testing: true)
        let inspector = InputInspector(router: router)
        let session = inspector.testSession
        var permitted = true
        inspector.permitted = { permitted }
        defer { inspector.close() }

        session.open()
        session.check(windowOpen: true, permitted: true)
        inspector.listenerUpdated(true)
        let epoch = session.epoch
        let history = InputSample(received: .keyDown, code: 0, flags: [], app: "Finder",
                                  autorepeat: false, decision: .pass)
        session.history.append([history])
        router.observeInjection(InputSample(received: .keyDown, code: 1, flags: [], app: "Finder",
                                            autorepeat: false, decision: .submitted), epoch: epoch)
        guard let heartbeat = session.timer else { throw Failure(message: "Running inspector has a heartbeat") }
        heartbeat.fireDate = .distantFuture
        heartbeat.fire()
        // readSamples delivers on main. Revoke permission before letting that callback run.
        permitted = false
        var drained = false
        router.afterOwner { drained = true }
        let limit = Date().addingTimeInterval(1)
        while !drained && Date() < limit {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        try check(drained && session.phase == .permission && session.timer === heartbeat && heartbeat.isValid,
                  "The pending read leaves the permission state and its recovery heartbeat intact")
        try check(!router.inspecting(epoch) && session.history.rows.map(\.code) == [0],
                  "Permission loss preserves history and discards the pending sample")

        permitted = true
        heartbeat.fire()
        try check(session.phase == .waitingForVisibility, "The heartbeat detects restored permission without a Resume click")
        // Supply the visibility acknowledgement without showing a real window.
        session.check(windowOpen: true, permitted: true)
        inspector.listenerUpdated(true)
        try check(session.phase == .running && session.epoch != epoch && router.inspecting(session.epoch) &&
                  session.history.rows.map(\.code) == [0], "Reauthorization restarts capture with the same history")
        print("PASS inspector permission revoked during pending read and automatically restored")
    }

    static func inspectorAutoClear() throws {
        let key = InputSample(received: .keyDown, code: 3, flags: [], app: "Test",
                              autorepeat: false, decision: .pass)
        let wheel = InputSample(received: .scrollWheel, code: 0, flags: [], app: "Test",
                                autorepeat: false, decision: .pass)
        var now = wheel.recordedAt + 1
        let history = InspectorHistory(now: { now })
        let session = InspectorSession(router: InputRouter(testing: true), history: history)
        var updates = 0
        history.expired = { updates += 1 }

        session.open()
        session.check(windowOpen: true, permitted: true)
        session.check(windowOpen: true, permitted: true, listener: true)
        history.append(Array(repeating: key, count: 25) + [wheel])
        try check(history.rows.count == 20 && history.wheel != nil && history.timer == nil,
                  "Auto-clear defaults off and keeps the 20-row limit")
        history.setAutoClear(true)
        try check(history.rows.count == 20 && updates == 0, "Enabling keeps entries younger than three seconds")
        let first = history.timer!
        now = key.recordedAt + 2.99
        first.fire()
        try check(history.rows.count == 20 && updates == 0, "An early wake never removes a fresh entry")
        now = key.recordedAt + 3
        history.timer!.fire()
        try check(history.rows.isEmpty && updates == 1, "Each row expires at three seconds from capture")
        if let remaining = history.timer {
            now = wheel.recordedAt + 3
            remaining.fire()
        }
        try check(history.wheel == nil && history.timer == nil, "The wheel badge expires and empty history stops scheduling")

        func addFreshRow() {
            let sample = InputSample(received: .keyDown, code: 3, flags: [], app: "Test",
                                     autorepeat: false, decision: .pass)
            now = sample.recordedAt
            history.append([sample])
        }
        addFreshRow()
        let beforePause = history.timer!
        session.pause()
        now += 4
        beforePause.fire()
        try check(!beforePause.isValid && history.timer == nil && history.rows.count == 1,
                  "Manual pause freezes history even after expiry")
        session.resume(windowOpen: true, permitted: true)
        session.check(windowOpen: true, permitted: true, listener: true)
        try check(history.rows.isEmpty && history.timer == nil, "Resume applies elapsed deadlines")

        addFreshRow()
        let beforeToggle = history.timer!
        history.setAutoClear(false)
        now += 4
        beforeToggle.fire()
        try check(!beforeToggle.isValid && history.rows.count == 1 && history.timer == nil,
                  "Disabling auto-clear preserves existing events")
        history.setAutoClear(true)
        try check(history.rows.isEmpty && history.timer == nil, "Enabling again prunes only already expired events")

        addFreshRow()
        let beforeClear = history.timer!
        session.resetBuffer()
        try check(history.rows.isEmpty && !beforeClear.isValid && history.timer == nil,
                  "Clear removes history and cancels the expiry")
        addFreshRow()
        let beforeClose = history.timer!, heartbeat = session.timer!, before = updates
        session.close()
        beforeClose.fire()
        heartbeat.fire()
        try check(history.rows.isEmpty && history.wheel == nil && history.timer == nil && session.timer == nil &&
                  !beforeClose.isValid && !heartbeat.isValid && updates == before,
                  "Closing leaves no expiry, heartbeat or late refresh")
        print("PASS inspector three-second auto-clear, 20-row limit, pause, disable, clear and close")
    }

    static func stalledInspection() throws {
        // Only the worker run loop is created. No configure or tap installation.
        let router = InputRouter()
        let epoch = router.inspect(true)
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let ended = DispatchSemaphore(value: 0)
        router.simulateOwnerWork {
            started.signal()
            _ = resume.wait(timeout: .now() + 2)
        }
        try check(started.wait(timeout: .now() + 1) == .success, "Simulated owner stall entered")
        var late = false
        router.readSamples(epoch) { batch in late = batch == nil }
        let start = DispatchTime.now().uptimeNanoseconds
        // Simulate the status timer and app activation in the first heartbeat
        // interval. Even if the block ran unexpectedly listen=false cannot install a tap.
        let refreshed = router.configureFromHost(.init(), listen: false, canPost: false, retry: false)
        router.cancelGesture(frontmostChanged: true)
        router.inspect(false)
        try check(refreshed == nil && !router.inspecting(epoch),
                  "Bounded refresh must yield to a capture stop before the 120 ms watchdog")
        router.afterOwner { ended.signal() }
        let elapsed = DispatchTime.now().uptimeNanoseconds - start
        resume.signal()
        try check(!router.inspecting(epoch) && elapsed < 200_000_000, "Stop and listener notification cannot wait on tap")
        let limit = Date().addingTimeInterval(1)
        while Date() < limit && ended.wait(timeout: .now()) != .success {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
        try check(late && !router.inspecting(epoch), "Late samples rejected by generation")
        print("PASS stalled owner, immediate inspection gate, asynchronous clear and late batch rejection")
    }
}

extension KVMTests {
    static func deferredWheel() throws {
        let scroll = MouseScrollReverser()
        let first = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
        let second = first.copy()!
        let worker = DispatchSemaphore(value: 0)
        let gate = DispatchSemaphore(value: 0)
        let done = DispatchSemaphore(value: 0)
        var replayed: [Bool] = []
        var order: [CGEvent] = []
        scroll.lookupForTest = { sender in
            if !Thread.isMainThread { worker.signal() }
            _ = gate.wait(timeout: .now() + 2)
            return sender == 7
        }
        scroll.replayForTest = { event, mouse in
            order.append(event)
            replayed.append(mouse)
        }
        func flush() {
            scroll.flush { work in
                DispatchQueue.main.async {
                    work()
                    done.signal()
                }
            }
        }
        func finish() throws {
            gate.signal()
            let limit = Date().addingTimeInterval(1)
            while done.wait(timeout: .now()) != .success {
                try check(Date() < limit, "Timed out waiting for simulated wheel classification")
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
        }
        scroll.enqueueForTest(first, sender: 7)
        flush()
        try check(worker.wait(timeout: .now() + 1) == .success, "Sender lookup runs off owner")
        scroll.enqueueForTest(second, sender: 7)
        flush()
        try check(order.isEmpty, "Pending first event cannot be overtaken")
        try finish()
        try check(replayed == [true, true] && order[0] === first && order[1] === second, "First mouse wheel reversed in order")
        scroll.enqueueForTest(second, sender: 8)
        flush()
        scroll.discardDeferred()
        try finish()
        try check(replayed.count == 2, "Invalidated lookup cannot replay into a later lease")
        print("PASS off-owner wheel lookup, first-event classification, ordering and invalidation")
    }
}

extension KVMTests {
    static func recordingAcknowledgement() throws {
        let router = InputRouter(testing: true)
        router.simulatedTapRunning = true
        router.simulatedSender = 42
        var settings = InputRouter.Settings()
        settings.keyboard = true
        func apply() -> InputRouter.ListenerResult? {
            router.configureFromHost(settings, listen: true, canPost: true, retry: true)
        }
        try check(apply()?.running == true, "Other feature has already installed the simulated tap")

        let entered = DispatchSemaphore(value: 0)
        let unblock = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        router.simulateOwnerWork {
            entered.signal()
            _ = unblock.wait(timeout: .now() + 2)
        }
        try check(entered.wait(timeout: .now() + 1) == .success, "Owner blocked")
        let session = MouseRecording(id: 1001)
        var captures: [Int] = []
        session.completion = { button, _ in captures.append(button ?? -1) }
        settings.mouseRecording = session
        let early = apply()
        // Model the editor losing focus immediately after the failed start.
        session.invalidate()
        settings.mouseRecording = nil
        Thread.sleep(forTimeInterval: 0.14)
        let late = MouseRecording(id: 1002)
        settings.mouseRecording = late
        let stalled = apply()
        late.invalidate()
        settings.mouseRecording = nil
        router.simulateOwnerWork { drained.signal() }
        unblock.signal()
        try check(early == nil && stalled == nil && drained.wait(timeout: .now() + 1) == .success,
                  "Neither a fresh stall nor a missed heartbeat can acknowledge a recording")

        func mouse(_ type: CGEventType) -> CGEvent? {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: 17)
            return router.route(event, type: type)
        }
        try check(mouse(.otherMouseDown) != nil && mouse(.otherMouseUp) != nil && captures.isEmpty,
                  "Timed-out work cannot resurrect recording on recovery")
        Thread.sleep(forTimeInterval: 0.04)
        settings.mouseRecording = MouseRecording(id: 1003, now: 0)
        try check(apply()?.recordingReady == false, "Expired session is not acknowledged")
        let active = MouseRecording(id: 1004)
        active.completion = { button, _ in captures.append(button ?? -1) }
        settings.mouseRecording = active
        try check(apply()?.recordingReady == true && mouse(.otherMouseDown) == nil &&
                  mouse(.otherMouseUp) == nil && captures == [17], "Only an installed session can acknowledge and capture")
        print("PASS owner-confirmed recording, bounded refresh, expiry and focus cancellation during stalls")
    }

    static func shortcutAndPermissionTimeouts() throws {
        let map = KeyMap()
        let a = map.code(for: "a")!, b = map.code(for: "b")!
        var releases: [Int] = []
        var duringRelease: (() -> Void)?
        let router = InputRouter(testing: true, testRelease: { releases.append($0); duringRelease?() })
        router.simulatedTapRunning = true
        var settings = InputRouter.Settings()
        settings.keyboard = true
        settings.rules = try RuleDocument(text: #"[{"from":"a","to":"b"},{"from":"c","media":"MUTE"}]"#,
                                          keyMap: map).compiled
        settings.mouseRules = try MouseRuleDocument(text: #"""
        {"schemaVersion":1,"rules":[
         {"buttonNumber":3,"to":"b","enabled":true,"modifiers":[],"allowExtraModifiers":false}]}
        """#, keyMap: map)
        func apply(_ granted: Bool = true) -> InputRouter.ListenerResult? {
            router.configureFromHost(settings, listen: granted, canPost: granted, retry: true)
        }
        func press(_ code: CGKeyCode) -> [CGKeyCode] {
            [true, false].compactMap { down in
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
                event.flags = []
                return router.route(event, type: event.type).map { CGKeyCode($0.getIntegerValueField(.keyboardEventKeycode)) }
            }
        }
        func blockOwner() throws -> DispatchSemaphore {
            let entered = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
            router.simulateOwnerWork {
                entered.signal()
                _ = resume.wait(timeout: .now() + 2)
            }
            try check(entered.wait(timeout: .now() + 1) == .success, "Blocking a live input owner")
            return resume
        }
        func resumeOwner(_ resume: DispatchSemaphore) throws {
            let drained = DispatchSemaphore(value: 0)
            router.simulateOwnerWork { drained.signal() }
            resume.signal()
            try check(drained.wait(timeout: .now() + 1) == .success, "Expired work drained")
        }

        try check(apply()?.running == true, "Another feature is already listening")
        let resume = try blockOwner()
        var queued: [CGKeyCode] = []
        router.simulateOwnerWork { queued = press(a) }
        let rejected = InputRouter.ShortcutRecording()
        settings.shortcutSession = rejected
        let result = apply()
        try check(result == nil && !rejected.confirm(result) && !rejected.active,
                  "An existing tap cannot acknowledge a timed-out shortcut start")
        settings.shortcutSession = nil
        try resumeOwner(resume)
        try check(queued == [b, b] && press(a) == [b, b], "Old mapping remains normal outside a confirmed recording")
        let session = InputRouter.ShortcutRecording()
        settings.shortcutSession = session
        let ready = apply()
        let c = map.code(for: "c")!
        try check(session.confirm(ready) && ready?.recordingReady == false && press(a) == [a, a] && press(c) == [c, c],
                  "Confirmed shortcuts bypass both key and media rules independently of mouse capture")
        session.cancel()
        try check(!session.confirm(ready) && press(a) == [b, b], "Revocation reaches the installed snapshot before refresh")
        settings.shortcutSession = nil
        print("PASS shortcut confirmation, queued remap before refresh, media bypass and late cancellation")

        func button(_ type: CGEventType) -> CGEvent? {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: 3)
            event.flags = []
            return router.route(event, type: type)
        }
        // Start the refresh within budget but block it halfway through releasing
        // a mapped button on a foreground change, before settings are installed.
        try check(button(.otherMouseDown)?.type == .keyDown, "Hold B before changing foreground")
        let started = DispatchSemaphore(value: 0), finish = DispatchSemaphore(value: 0)
        duringRelease = { started.signal(); _ = finish.wait(timeout: .now() + 2) }
        let late = InputRouter.ShortcutRecording()
        settings.shortcutSession = late
        settings.frontmostPID = 99
        let expired = apply()
        try check(started.wait(timeout: .now() + 1) == .success && !late.confirm(expired), "In-flight refresh timed out")
        try resumeOwner(finish)
        duringRelease = nil
        settings.shortcutSession = nil
        try check(button(.otherMouseUp) == nil && releases == [Int(b)] && press(a) == [b, b],
                  "Late settings cannot revive the rejected shortcut session")
        releases.removeAll()

        for shutdown in [false, true] {
            try check(apply()?.running == true, "Granted configuration applied")
            let down = button(.otherMouseDown)
            try check(down?.type == .keyDown && down?.getIntegerValueField(.keyboardEventKeycode) == Int64(b), "Held mapped B")
            let unblock = try blockOwner()
            let saved = settings
            settings = .init()
            try check(apply(false) == nil && releases.isEmpty, "The first permission-loss refresh expires")
            try resumeOwner(unblock)
            if shutdown { router.stop(canPost: false) }
            try check(apply(false)?.running == false && apply(false) != nil && releases == [Int(b)],
                      "Revoke retry or shutdown balances the previous down exactly once")
            _ = button(.otherMouseUp)
            releases.removeAll()
            settings = saved
        }
        let web = InputRouter.ShortcutRecording()
        settings = .init()
        settings.shortcutSession = web
        let offline = apply(false)
        try check(offline?.running == false && web.confirm(offline), "Web shortcuts still work without a tap")
        print("PASS permission timeout, retry and shutdown balance held target once, web recording without tap")
    }

    static func replayCancellation() throws {
        for variant in ["current", "foreground", "disabled", "ownerBusy"] {
            let router = InputRouter(testing: true)
            router.simulatedTapRunning = true
            var settings = InputRouter.Settings()
            settings.frontmostPID = 100
            settings.keyboard = true
            settings.gestures = true
            settings.showOverlay = false
            settings.reverseScroll = true
            let scroll = router.testScroll
            let gestures = router.testGestures
            func apply() -> InputRouter.ListenerResult? {
                router.configureFromHost(settings, listen: true, canPost: true, retry: true)
            }
            try check(apply()?.running == true, "Initial replay context active")

            let started = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            var clicks = 0
            var wheels = 0
            var clicksDone = false
            var wheelsDone = false
            gestures.resolveClickForTest = { down, up in
                started.signal()
                _ = release.wait(timeout: .now() + 2)
                return [down, up]
            }
            gestures.postClickForTest = { _ in clicks += 1 }
            scroll.lookupForTest = { _ in
                started.signal()
                _ = release.wait(timeout: .now() + 2)
                return true
            }
            scroll.replayForTest = { _, _ in wheels += 1 }
            for type in [CGEventType.rightMouseDown, .rightMouseUp] {
                let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .right)!
                event.flags = []
                _ = router.route(event, type: type)
            }
            gestures.flush()
            gestures.afterClicksForTest { clicksDone = true }
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
            scroll.enqueueForTest(event, sender: 9)
            scroll.flush { work in
                DispatchQueue.main.async {
                    work()
                    DispatchQueue.main.async { wheelsDone = true }
                }
            }
            try check(started.wait(timeout: .now() + 1) == .success && started.wait(timeout: .now() + 1) == .success,
                      "Both lookups held in flight")
            let busy = DispatchSemaphore(value: 0)
            let resume = DispatchSemaphore(value: 0)
            if variant == "ownerBusy" {
                router.simulateOwnerWork {
                    busy.signal()
                    _ = resume.wait(timeout: .now() + 2)
                }
                try check(busy.wait(timeout: .now() + 1) == .success, "Blocked reconfiguration")
            }
            if variant == "foreground" {
                router.cancelGesture(frontmostChanged: true)
                settings.frontmostPID = 200
            } else if variant != "current" {
                settings.gestures = false
                settings.reverseScroll = false
            }
            let refreshed = apply()
            try check((refreshed == nil) == (variant == "ownerBusy"), "Only a blocked owner defers refresh")
            release.signal()
            release.signal()
            let limit = Date().addingTimeInterval(1)
            while !(clicksDone && wheelsDone) && Date() < limit {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            resume.signal()
            let valid = variant == "current"
            try check(clicksDone && wheelsDone && clicks == (valid ? 2 : 0) && wheels == (valid ? 1 : 0),
                      "Late right-click and first wheel must honor \(variant) context")
        }
        print("PASS blocked click and wheel lookups across focus changes, disabled features and pending host updates")
    }
}
