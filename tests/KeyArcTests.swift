import CoreGraphics
import AppKit
import Foundation

private struct TestFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

private func expect(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw TestFailure(message: message) }
}

private func expectError(_ message: String, _ work: () throws -> Void) throws {
    do {
        try work()
    } catch {
        return
    }
    throw TestFailure(message: message)
}

private func expectConflict(_ message: String, _ work: () throws -> Void) throws {
    do {
        try work()
    } catch ConfigurationFileIssue.changed {
        return
    }
    throw TestFailure(message: message)
}

private func waitFor(_ message: String, _ condition: () -> Bool) throws {
    let until = Date().addingTimeInterval(6)
    while !condition() && Date() < until {
        RunLoop.main.run(until: Date().addingTimeInterval(0.025))
    }
    try expect(condition(), message)
}

private func runStoreOperation(
    _ operation: (@escaping (Result<Void, Error>) -> Void) -> Void
) throws {
    var result: Result<Void, Error>?
    operation { result = $0 }
    try waitFor("Timed out waiting for a store operation") { result != nil }
    try result!.get()
}

@main
private struct KeyArcTests {
    static func main() {
        let resources = URL(fileURLWithPath: CommandLine.arguments[1])
        do {
            try testRecognizer()
            print("PASS MouseGestureRecognizer")
            try testGestureRouting()
            print("PASS mouse gesture routing")
            try testScreenSharingSource()
            print("PASS screen sharing mouse event source")
            try testMouseClickReplay()
            print("PASS mouse click replay")
            try testRemapper()
            print("PASS KeyboardRemapper")
            try testInputRouter()
            try mouseRouting()
            try mappedArrowOutputs()
            print("PASS mapped arrow flags, repeat, ownership, cleanup and ordinary shortcuts")
            try wheelGrouping()
            print("PASS InputRouter capture, isolation, bypass and rollback")
            try testFunctionKeyModifiers()
            print("PASS implicit Fn matching and output flags")
            try testNaturalScroll()
            print("PASS SystemNaturalScroll")
            try testRunningApps()
            print("PASS RunningApps filtering and recent-use ordering")
            try testLanguageAndRulesLocation()
            print("PASS language resolution and default rules location")
            try testRenamingMigration()
            print("PASS legacy preferences and KeyArc update identity")
            try testSharingTargets()
            try testBuildPages()
            print("PASS build-time device sharing and restored editor pages")
            try testMenuBarStatus(resources: resources)
            print("PASS menu bar lighting and localized running-feature labels")
            try testRuleMetadata()
            print("PASS rule descriptions and enabled state")
            try testDocuments(resources: resources)
            print("PASS RuleDocument and GestureDocument")
            try testMouseRuleDocument()
            print("PASS mouse rule schema, validation, button matching, and original row indices")
            try testManualExclusions()
            print("PASS manual and default Screen Sharing exclusions")
            try testMouseRuleStore()
            print("PASS coordinated mouse rule store, isolated corruption, reset, reload, and folder switch")
            try testStores(resources: resources)
            print("PASS coordinated stores, revisions, fallback, and FSEvents")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func testBuildPages() throws {
        for info: [String: Any] in [[:], ["deviceSharing": false], ["deviceSharing": "1"]] {
            let build = AppBuild(info: info)
            try expect(!build.deviceSharing && build.editorPages == [.rules, .mouse, .inspector, .settings, .about],
                       "Default Mac builds expose the Input Inspector without the sharing page")
            try expect(build.resolve(.sharing) == .settings && build.resolve(.mouse) == .mouse,
                       "A stale sharing page falls back without affecting local pages")
            try expect(build.resolve(.inspector) == .inspector, "Default Mac builds restore the Input Inspector page")
        }
        let enabled = AppBuild(info: ["deviceSharing": true])
        try expect(enabled.deviceSharing && enabled.editorPages == [.rules, .mouse, .sharing, .inspector, .settings, .about]
                   && enabled.resolve(.sharing) == .sharing && enabled.resolve(.inspector) == .inspector,
                   "Sharing builds restore and advertise both the sharing and Input Inspector pages")
    }

    private static func testSharingTargets() throws {
        let legacy: [String: Any] = ["displayName": "Desk", "inboundControl": false, "outboundControl": false]
        var disabled = legacy
        disabled["outboundControl"] = true
        disabled["enabled"] = false
        let ready: [String: Any] = ["session": "ready", "peerReady": true]
        var state: [String: Any] = [
            "role": "controller", "retryTarget": "off",
            "devices": ["trusted": ["old": legacy, "off": disabled]],
            "config": ["devices": ["old": ["alias": "Home"]]],
            "deviceStates": ["old": ready, "off": ready, "unpaired": ready]
        ]
        for role in ["controller", "both"] {
            state["role"] = role
            let targets = SharingMenu.targets(state, enabled: true)
            try expect(targets.count == 1 && targets.first?.id == "old" && targets.first?.name == "Home" &&
                       targets.first?.ready == true, "Use current role and pairing, filter disabled retry and unpaired IDs")
        }
        state["deviceStates"] = ["old": ["session": "ready", "peerReady": false]]
        try expect(SharingMenu.targets(state, enabled: true).first?.ready == false,
                   "A live session alone does not grant remote control")
        state["role"] = "receiver"
        try expect(SharingMenu.targets(state, enabled: true).isEmpty, "Receiver-only has no target commands")
        state["role"] = "controller"
        try expect(SharingMenu.targets(state, enabled: false).isEmpty, "Global switch still fences the menu")
        print("PASS sharing menu follows live roles, pairing, aliases, device switch, availability and retry")
    }

    private static func testMenuBarStatus(resources: URL) throws {
        let toggle = NSMenuItem(title: "启用设备共享", action: nil, keyEquivalent: "")
        let row = MenuToggleRow(toggle)
        toggle.view = row
        toggle.state = .on
        row.refresh()
        try expect(row.accessibilityRole() == .checkBox && row.accessibilityLabel() == toggle.title &&
                   row.accessibilityValue() as? Int == 1, "A menu switch exposes its name and new state")
        toggle.isEnabled = false
        row.refresh()
        try expect(!row.accessibilityPerformPress(), "Disabled switches must ignore activation")
        let sharing: [String: Any] = ["role": "both",
            "devices": ["trusted": ["a": ["displayName":"MacBook","outboundControl":true],
                                    "b": ["displayName":"Windows","outboundControl":true]]],
            "deviceStates": ["a":["session":"ready","peerReady":true],"b":["session":"offline"]]]
        try expect(SharingMenu.targets(sharing, enabled: true).map(\.id) == ["a"] &&
                   SharingMenu.targets(sharing, enabled: false).isEmpty, "Sharing group lists only enabled online targets")
        let english = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: resources.appendingPathComponent("en.json")))
        let cases: [(MenuBarStatus, Bool, String)] = [
            (.init(keyboardActive: false, scrollActive: false, gesturesActive: false), false, "No features running"),
            (.init(keyboardActive: true, scrollActive: false, gesturesActive: false), false, "Keyboard"),
            (.init(keyboardActive: false, scrollActive: true, gesturesActive: false), true, "Scroll"),
            (.init(keyboardActive: false, scrollActive: false, gesturesActive: true), true, "Gestures"),
            (.init(keyboardActive: true, scrollActive: true, gesturesActive: true), true, "Keyboard · Scroll · Gestures"),
        ]
        for (status, mouseActive, runningNames) in cases {
            try expect(status.mouseActive == mouseActive, "Either running mouse feature lights the mouse")
            try expect(status.toolTip { english[$0] ?? $0 } == "KeyArc · \(runningNames)",
                       "Only the running features are shown in the English tooltip")
        }
        try expect(cases[3].0.toolTip { $0 } == "键芒 · 鼠标手势", "The Chinese tooltip names the running mouse feature")
    }

    private static func testLanguageAndRulesLocation() throws {
        for locale in ["zh", "zh-Hans-CN", "zh-Hant-TW"] {
            try expect(AppLanguage.system.resolved(preferred: [locale]) == .zhHans, "\(locale) uses Simplified Chinese")
        }
        for locale in ["en-US", "ja-JP", "fr-FR"] {
            try expect(AppLanguage.system.resolved(preferred: [locale, "zh-Hans"]) == .en,
                       "\(locale) uses English even with Chinese as the second preference")
        }
        try expect(AppLanguage.system.resolved(preferred: []) == .en, "Missing preferred language falls back to English")
        try expect(AppLanguage.en.resolved(preferred: ["zh-Hans"]) == .en, "Explicit English overrides the system")
        try expect(AppLanguage.zhHans.resolved(preferred: ["fr-FR"]) == .zhHans, "Explicit Chinese overrides the system")

        let home = FileManager.default.temporaryDirectory.appendingPathComponent("KeyArcHome-\(UUID())")
        defer { try? FileManager.default.removeItem(at: home) }
        let path = RulesLocation.url(savedPath: nil, home: home)
        try expect(path == home.appendingPathComponent(".configs/KeyArc/rules.json"), "First launch uses ~/.configs/KeyArc")
        let existing = home.appendingPathComponent("Documents/dotfiles/keyremap/rules.json")
        try expect(RulesLocation.url(savedPath: existing.path, legacyURL: path, home: home) == existing,
                   "A saved path takes precedence over both migration and the default")
        try expect(RulesLocation.url(savedPath: nil, legacyURL: existing, home: home) == existing,
                   "An existing legacy rules file can still be migrated")
        let previous = home.appendingPathComponent(".configs/KeyRemap/rules.json")
        try FileManager.default.createDirectory(at: previous.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("[]\n".utf8).write(to: previous)
        try expect(RulesLocation.url(savedPath: nil, home: home) == previous, "An upgrade reuses the previous default file in place")
        try expect(!FileManager.default.fileExists(atPath: path.path), "Resolving the legacy path does not create a second file")
        let store = RuleStore(snapshot: RuleSnapshot(url: path, keyMap: KeyMap()))
        var ready = false
        store.onChange = { rules, _, _ in ready = rules.document != nil }
        store.start(creatingDefault: true)
        try waitFor("First launch creates an editable rules file") { ready }
        try expect(try String(contentsOf: path, encoding: .utf8) == RuleDocument.emptyText, "Default file is an empty JSON array")
        try expect(RulesLocation.url(savedPath: nil, home: home) == path, "An existing KeyArc file takes precedence over the old default")
        let retained = #"[{"from":"a","to":"b"}]"# + "\n"
        try Data(retained.utf8).write(to: path, options: .atomic)
        store.start(creatingDefault: true)
        var checked = false
        store.reload { checked = true }
        try waitFor("Startup rechecks the existing default file") { checked }
        try expect(try String(contentsOf: path, encoding: .utf8) == retained, "Startup never replaces an existing default file")
    }

    private static func testRenamingMigration() throws {
        let oldDomain = "KeyArcTests.old.\(UUID())"
        let newDomain = "KeyArcTests.new.\(UUID())"
        let old = UserDefaults(suiteName: oldDomain)!
        let current = UserDefaults(suiteName: newDomain)!
        defer {
            old.removePersistentDomain(forName: oldDomain)
            current.removePersistentDomain(forName: newDomain)
        }
        let rulesPath = "/test/iCloud/keyremap/rules.json"
        old.setPersistentDomain([
            "rulesFilePath": rulesPath, "remappingEnabled": true, "reverseMouseScroll": false,
            "mouseGesturesEnabled": true, "showGestureOverlay": true, "showInMenuBar": false,
            "appLanguage": "zh-Hans", "editorPage": "mouse", "hasOpenedEditor": true, "didMigrateRulesPath": true,
            "downloadedUpdate": ["version": "0.3.0"],
        ], forName: oldDomain)
        current.set(false, forKey: "showGestureOverlay")
        AppPreferences.migrateLegacyDefaults(into: current, from: oldDomain)
        try expect(current.string(forKey: "rulesFilePath") == rulesPath, "The saved folder path is copied verbatim")
        try expect(current.bool(forKey: "remappingEnabled") && current.bool(forKey: "mouseGesturesEnabled"),
                   "Enabled feature preferences are carried over")
        try expect(current.object(forKey: "reverseMouseScroll") as? Bool == false
                   && current.object(forKey: "showInMenuBar") as? Bool == false, "Explicit off values are carried over")
        try expect(!current.bool(forKey: "showGestureOverlay"), "A setting already made in KeyArc takes precedence")
        try expect(current.string(forKey: "appLanguage") == "zh-Hans" && current.string(forKey: "editorPage") == "mouse"
                   && current.bool(forKey: "hasOpenedEditor") && current.bool(forKey: "didMigrateRulesPath"),
                   "The language, last page, and previous migration are preserved")
        try expect(current.object(forKey: "downloadedUpdate") == nil, "Downloaded state belongs to the old updater and cache")
        current.removeObject(forKey: "rulesFilePath")
        AppPreferences.migrateLegacyDefaults(into: current, from: oldDomain)
        try expect(current.object(forKey: "rulesFilePath") == nil, "The old path is not recopied after the one-time migration")
        let package = UpdatePackage(version: "0.3.1", digest: "")
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        try expect(package.url.lastPathComponent == "KeyArc-0.3.1-macOS27-\(architecture).dmg", "The updater matches the KeyArc DMG name")
        try expect(UpdatePackage.releases.absoluteString == "https://github.com/Anoninz/KeyArc/releases",
                   "About opens the full GitHub Releases list")
    }

    private static func testRuleMetadata() throws {
        let map = KeyMap()
        let legacy = try RuleDocument(text: #"[{"from":"a","to":"b","custom":7}]"#, keyMap: map)
        try expect(legacy.compiled.count == 1, "Legacy rules are enabled by default")
        let named = try legacy.applying(.save(index: 0, RuleDraft(source: "a", output: .key("b"),
                                                                 allowExtraModifiers: true, name: "  Forward  ", enabled: false)),
                                        keyMap: map)
        try expect(named.compiled.isEmpty && named.entries[0]["name"] as? String == "Forward"
                   && named.entries[0]["enabled"] as? Bool == false && named.entries[0]["custom"] as? Int == 7,
                   "Disabled named rules keep their metadata and are skipped by the remapper")
        let enabled = try named.applying(.setEnabled(index: 0, true), keyMap: map)
        try expect(enabled.compiled.count == 1 && enabled.entries[0]["enabled"] == nil
                   && enabled.entries[0]["name"] as? String == "Forward",
                   "Enabling a rule removes the override and preserves its description")
        let unnamed = try enabled.applying(.save(index: 0, RuleDraft(source: "a", output: .key("b"),
                                                                    allowExtraModifiers: true, name: "  ")), keyMap: map)
        try expect(unnamed.entries[0]["name"] == nil, "Whitespace-only descriptions are not serialized")
        let deleted = try unnamed.applying(.delete(index: 0), keyMap: map)
        try expect(deleted.entries.isEmpty && deleted.compiled.isEmpty, "Legacy-format keyboard rows can still be deleted")
        let unavailable = try RuleDocument(text: #"[{"from":"unavailable-key","to":"b","enabled":false}]"#, keyMap: map)
        let added = try unavailable.applying(.save(index: nil, RuleDraft(source: "a", output: .key("b"),
                                                                        allowExtraModifiers: true)), keyMap: map)
        try expect(added.entries.count == 2 && added.compiled.count == 1,
                   "An unavailable shortcut in a disabled row does not prevent adding other rules")

        let gestures = try GestureDocument(text: #"[{"gesture":"L","media":"MUTE","name":"Silence"}]"#, keyMap: map)
        let excluded = try gestures.addingExcludedApp("com.example.game", keyMap: map)
        let disabled = try excluded.applying(.setEnabled(index: 0, false), keyMap: map)
        try expect(disabled.compiled.isEmpty && disabled.entries[0].name == "Silence"
                   && disabled.excludedBundleIDs.contains("com.example.game"), "Gesture toggle retains name and exclusions")
        let restored = try disabled.applying(.setEnabled(index: 0, true), keyMap: map)
        let unexcluded = try restored.removingExcludedApp("COM.EXAMPLE.GAME", keyMap: map)
        try expect(unexcluded.compiled["L"] != nil && unexcluded.entries[0].enabled == nil
                   && unexcluded.excludedApps == ["com.apple.ScreenSharing"], "Gesture and bundled-app exclusions toggle independently")
    }

    private static func testNaturalScroll() throws {
        try expect(SystemNaturalScroll.resolve(nil) == true, "Missing preference defaults to natural scrolling")
        try expect(SystemNaturalScroll.resolve(kCFBooleanTrue) == true, "Explicit natural scrolling is recognized")
        try expect(SystemNaturalScroll.resolve(kCFBooleanFalse) == false, "Explicit traditional scrolling is recognized")
        try expect(SystemNaturalScroll.resolve("invalid" as CFString) == nil, "An invalid preference leaves the direction unknown")
    }

    private static func testRunningApps() throws {
        let app2 = RunningApps.Candidate(bundleID: "local.app2", localizedName: "App 2",
                                         activationPolicy: .regular, isTerminated: false)
        let app10 = RunningApps.Candidate(bundleID: "local.app10", localizedName: "App 10",
                                          activationPolicy: .regular, isTerminated: false)
        let game = RunningApps.Candidate(bundleID: "com.steam.example", localizedName: "Steam Game",
                                         activationPolicy: .regular, isTerminated: false)
        let duplicate = RunningApps.Candidate(bundleID: "COM.STEAM.EXAMPLE", localizedName: "Steam Game",
                                              activationPolicy: .regular, isTerminated: false)
        let editor = RunningApps.Candidate(bundleID: "local.editor", localizedName: "Editor",
                                           activationPolicy: .regular, isTerminated: false)
        let candidates = [
            app10, game, duplicate, editor, app2,
            .init(bundleID: "LOCAL.KEYARC.KEYARC", localizedName: "KeyArc", activationPolicy: .regular, isTerminated: false),
            .init(bundleID: "local.accessory", localizedName: "Accessory", activationPolicy: .accessory, isTerminated: false),
            .init(bundleID: "local.service", localizedName: "Service", activationPolicy: .prohibited, isTerminated: false),
            .init(bundleID: "local.exited", localizedName: "Exited", activationPolicy: .regular, isTerminated: true),
            .init(bundleID: "", localizedName: "No ID", activationPolicy: .regular, isTerminated: false),
            .init(bundleID: nil, localizedName: "Missing ID", activationPolicy: .regular, isTerminated: false),
            .init(bundleID: "zz.unnamed", localizedName: nil, activationPolicy: .regular, isTerminated: false),
        ]
        var running = RunningApps()
        running.recordActivation(of: game)
        running.recordActivation(of: editor)
        running.recordActivation(of: duplicate)
        let entries = running.entries(from: candidates, excluding: "local.keyarc.KeyArc")
        try expect(entries.map(\.bundleID) == ["com.steam.example", "local.editor", "local.app2", "local.app10", "zz.unnamed"],
                   "Eligible apps are deduplicated and ordered by activation before natural name order")
        try expect(entries.last?.name == "zz.unnamed", "An app without a localized name uses its bundle ID")
        let withoutGame = candidates.filter { $0.bundleID?.lowercased() != "com.steam.example" }
        try expect(running.entries(from: withoutGame, excluding: "local.keyarc.KeyArc").first?.bundleID == "local.editor",
                   "A recently activated app that is no longer running is omitted")
    }

    private static func testInputRouter() throws {
        var records: [KeyArcKvmInput] = []
        var releases: [Int] = []
        var accepting = true
        let router = InputRouter(testing: true, testRelease: { releases.append($0) })
        router.attach(send: { records.append($0); return accepting ? .accepted : .failed }, revoked: {})
        var settings = InputRouter.Settings()
        settings.keyboard = true
        settings.reverseScroll = true
        settings.gestures = true
        let keyMap = KeyMap()
        let from = try Shortcut("a", keyMap: keyMap)
        let target = try Shortcut("b", keyMap: keyMap)
        settings.rules = [from.key: [KeyRule(from: from, to: .key(target), allowExtra: false)]]
        router.configure(settings, listen: false, canPost: false)

        func key(_ code: UInt16, _ down: Bool) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)!
            event.flags = []
            return event
        }
        func mouse(_ type: CGEventType, _ button: CGMouseButton) -> CGEvent {
            CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: button)!
        }
        let localA = router.route(key(from.key, true), type: .keyDown)
        try expect(localA?.getIntegerValueField(.keyboardEventKeycode) == Int64(target.key), "Local input uses existing remapper")
        try expect(router.route(key(from.key, false), type: .keyUp) != nil, "Local remapping balances its key")
        let localC = UInt16(0x08)
        _ = router.route(key(localC, true), type: .keyDown)
        let localButton = mouse(.leftMouseDown, .left)
        _ = router.route(localButton, type: .leftMouseDown)

        let peer = UUID()
        let lease = InputRouter.Lease(generation: 77, epoch: 3)
        try expect(router.prepare(lease) && router.activate(lease, peer: peer), "Capture is armed after the platform handshake")
        try expect(releases == [Int(localC), 256], "Already-delivered local key and button are released before switching")
        try expect(router.route(key(localC, false), type: .keyUp) == nil, "Pre-switch key-up is isolated")
        try expect(router.route(mouse(.leftMouseUp, .left), type: .leftMouseUp) == nil, "Pre-switch button-up is isolated")
        try expect(records.isEmpty, "No previous-owner releases reach the receiver")

        let synthetic = key(from.key, true)
        synthetic.setIntegerValueField(.eventSourceUserData, value: SyntheticEvent.kvmTag)
        try expect(router.route(synthetic, type: .keyDown) === synthetic, "Own injection bypasses the router")
        let remoteA = key(from.key, true)
        try expect(router.route(remoteA, type: .keyDown) == nil, "Remote key is swallowed locally")
        try expect(remoteA.getIntegerValueField(.keyboardEventKeycode) == Int64(from.key), "Remote input bypasses local remapping")
        try expect(records.last?.b == 4 && records.last?.flags == 1, "Physical ANSI A down uses HID usage 4")

        let rightControl = key(0x3e, true)
        rightControl.flags = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x2000)
        _ = router.route(rightControl, type: .flagsChanged)
        let leftControl = key(0x3b, true)
        leftControl.flags = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x2001)
        _ = router.route(leftControl, type: .flagsChanged)
        rightControl.flags = CGEventFlags(rawValue: CGEventFlags.maskControl.rawValue | 0x0001)
        _ = router.route(rightControl, type: .flagsChanged)
        try expect(records.suffix(3).map { $0.b } == [0xe4, 0xe0, 0xe4]
                   && records.suffix(3).map { $0.flags } == [1, 1, 0], "Left/right Ctrl follow independent physical edges")

        let right = mouse(.rightMouseDown, .right)
        _ = router.route(right, type: .rightMouseDown)
        try expect(records.last?.tag == 2 && records.last?.a == 2, "Remote right-click bypasses gesture capture")
        let extra = mouse(.otherMouseDown, .center)
        extra.setIntegerValueField(.mouseEventButtonNumber, value: 4)
        _ = router.route(extra, type: .otherMouseDown)
        try expect(records.last?.a == 5, "X2 becomes physical mouse button 5")
        let move = mouse(.mouseMoved, .left)
        move.setIntegerValueField(.mouseEventDeltaX, value: -9)
        move.setIntegerValueField(.mouseEventDeltaY, value: 7)
        _ = router.route(move, type: .mouseMoved)
        try expect(records.last?.tag == 3 && records.last?.a == -9 && records.last?.b == 7, "Relative movement stays signed")
        let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                             wheel1: -1, wheel2: 2, wheel3: 0)!
        _ = router.route(scroll, type: .scrollWheel)
        try expect(records.last?.tag == 4 && records.last?.a == -240 && records.last?.b == -120,
                   "Quartz left-positive horizontal motion becomes wire right-positive without changing vertical motion")
        for natural in [false, true] {
            for reverse in [false, true] {
                settings.naturalScroll = natural
                settings.reverseScroll = reverse
                router.configure(settings, listen: false, canPost: false)
                let mouse = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2,
                                    wheel1: natural ? 1 : -1, wheel2: 1, wheel3: 0)!
                mouse.setIntegerValueField(.scrollWheelEventIsContinuous, value: 0)
                _ = router.route(mouse, type: .scrollWheel)
                try expect(records.last?.flags == 1 && records.last?.a == -120 && records.last?.b == -120,
                           "Physical mouse down is always -120 regardless of host scroll settings")
                let gesture = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                      wheel1: 1, wheel2: 0, wheel3: 0)!
                gesture.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                gesture.setDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1, value: 0.5)
                _ = router.route(gesture, type: .scrollWheel)
                try expect(records.last?.flags == 0 && records.last?.b == 60, "Continuous trackpad motion keeps its natural direction")
            }
        }
        try expect(records.allSatisfy { $0.generation == 77 && $0.epoch == 3 }, "Every input carries its lease")

        router.returnLocal(lease: lease)
        try expect(router.route(key(from.key, false), type: .keyUp) == nil, "Remote key-up cannot leak into the local app")
        try expect(router.route(mouse(.rightMouseDragged, .right), type: .rightMouseDragged) == nil,
                   "Dragging an isolated button does not leak")
        try expect(router.route(mouse(.rightMouseUp, .right), type: .rightMouseUp) == nil, "Remote button-up stays isolated")
        try expect(router.route(key(from.key, true), type: .keyDown)?.getIntegerValueField(.keyboardEventKeycode) == Int64(target.key),
                   "Local remapping is restored for the next fresh press")

        let next = InputRouter.Lease(generation: 78, epoch: 4)
        try expect(router.prepare(next), "Second lease enters transition")
        try expect(router.route(key(0x0e, true), type: .keyDown) != nil, "A key during transition stays local")
        try expect(!router.activate(next, peer: peer), "Late ACK cannot reopen the pending lease")
        let last = InputRouter.Lease(generation: 79, epoch: 5)
        try expect(router.prepare(last) && router.activate(last, peer: peer), "A fresh lease can follow rollback")
        accepting = false
        _ = router.route(key(0x07, true), type: .keyDown)
        try expect(router.mode == .local && router.route(key(0x07, false), type: .keyUp) == nil,
                   "Rejected capture safely returns local and fences the failed event")

        // This starts only the thread and its work source, never an event tap.
        let runner = EventTap(events: [], recover: {}, work: {}) { _, event in event }
        try expect(runner.sync { !Thread.isMainThread }, "Event tap operations run on their dedicated thread")
    }

    private static func testRecognizer() throws {
        var recognizer = MouseGestureRecognizer()
        func recognize(_ points: [CGPoint]) -> MouseGestureRecognizer.Outcome? {
            recognizer.begin(at: .zero)
            for point in points.dropLast() { recognizer.move(to: point) }
            return recognizer.end(at: points.last ?? .zero)
        }
        try expect(recognize([CGPoint(x: -18, y: 0)]) == .completed([.left]), "Left at exactly 18 pt")
        try expect(recognize([CGPoint(x: 18, y: 0)]) == .completed([.right]), "Right at exactly 18 pt")
        try expect(recognize([CGPoint(x: 0, y: -18)]) == .completed([.up]), "Quartz negative Y is up")
        try expect(recognize([CGPoint(x: 0, y: 18)]) == .completed([.down]), "Quartz positive Y is down")
        try expect(recognize([CGPoint(x: 9, y: 8), CGPoint(x: -9, y: -8), .zero]) == .passthroughClick,
                   "Short jitter must replay as a click")
        try expect(recognize([CGPoint(x: 12, y: 12)]) == .passthroughClick, "Diagonal 17 pt must remain a click")
        try expect(recognize([CGPoint(x: 0, y: 18), CGPoint(x: 0, y: 300), CGPoint(x: 0, y: 301),
                              CGPoint(x: 0, y: 274), CGPoint(x: 0, y: 273)]) == .completed([.down, .up]),
                   "A long drag advances its anchor, and reverses at 28 pt")
        try expect(recognize([CGPoint(x: 0, y: 300), CGPoint(x: 30, y: 300), CGPoint(x: 30, y: 272),
                              CGPoint(x: 2, y: 272), CGPoint(x: 2, y: 320)]) == .completed([.down, .right, .up, .left]),
                   "Turns are recorded in order and stop at four steps")
        recognizer.begin(at: .zero)
        recognizer.move(to: CGPoint(x: 100, y: 0))
        recognizer.cancel()
        try expect(recognizer.sequence.isEmpty, "Cancel clears the sequence")
        try expect(recognizer.end(at: CGPoint(x: 100, y: 15)) == nil, "Cancelled drag has no outcome")
        try expect(recognize([.zero]) == .passthroughClick, "A new right click works after cancellation")
        let excluded: Set<String> = ["com.valvesoftware.steam"]
        try expect(MouseGestureRecognizer.shouldBypass(flags: [], frontmostBundleID: "com.ValveSoftware.Steam", excludedBundleIDs: excluded),
                   "Excluded apps bypass mouse gesture recognition case-insensitively")
        try expect(!MouseGestureRecognizer.shouldBypass(flags: [], frontmostBundleID: "com.apple.Safari", excludedBundleIDs: excluded),
                   "Non-excluded apps allow gesture recognition")
        for modifier: CGEventFlags in [.maskCommand, .maskAlternate, .maskControl, .maskShift] {
            try expect(MouseGestureRecognizer.shouldBypass(flags: modifier, frontmostBundleID: "com.apple.Safari", excludedBundleIDs: excluded),
                       "Each escape modifier bypasses mouse gesture recognition")
        }
        try expect(!MouseGestureRecognizer.shouldBypass(flags: [.maskAlphaShift, .maskSecondaryFn], frontmostBundleID: "com.apple.Safari",
                                                        excludedBundleIDs: excluded),
                   "Caps Lock and Fn still allow ordinary gestures")
    }

    private static func testGestureRouting() throws {
        let controller = MouseGestureController()
        controller.showOverlay = false

        func mouse(_ type: CGEventType, x: CGFloat = 0, flags: CGEventFlags = []) -> CGEvent {
            let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                mouseCursorPosition: CGPoint(x: x, y: 0), mouseButton: .right)!
            event.flags = flags
            return event
        }

        let up = mouse(.rightMouseUp)
        for modifier: CGEventFlags in [.maskCommand, .maskAlternate, .maskControl, .maskShift] {
            let down = mouse(.rightMouseDown, flags: modifier)
            try expect(controller.route(down, type: down.type) === down
                       && controller.route(up, type: up.type) === up && !controller.intercepting,
                       "Modified right-clicks pass through the controller without tracking")
        }

        let down = mouse(.rightMouseDown)
        controller.bypassFrontmost = true
        try expect(controller.route(down, type: down.type) === down && controller.route(up, type: up.type) === up,
                   "Right-clicks pass through when the frontmost app is excluded")
        controller.bypassFrontmost = false
        let drag = mouse(.rightMouseDragged, x: 40)
        let gestureUp = mouse(.rightMouseUp, x: 40)
        try expect(controller.route(down, type: down.type) == nil && controller.intercepting
                   && controller.route(drag, type: drag.type) == nil
                   && controller.route(gestureUp, type: gestureUp.type) == nil && !controller.intercepting,
                   "An ordinary gesture is captured through completion")
        controller.discardDeferred()
    }

    private static func testScreenSharingSource() throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let agentPath = "/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
        var resolvedPIDs: [Int32] = []
        let matchingPath: (Int32) -> String? = { pid in
            resolvedPIDs.append(pid)
            return agentPath
        }
        for invalidPID in [0, -Int64(pid), Int64(Int32.max) + 1] {
            try expect(!MouseGestureRecognizer.isScreenSharingSource(invalidPID, executablePath: matchingPath),
                       "Invalid source PIDs are not identified as Screen Sharing")
        }
        try expect(resolvedPIDs.isEmpty, "Invalid source PIDs must not trigger process lookup")
        try expect(MouseGestureRecognizer.isScreenSharingSource(Int64(pid), executablePath: matchingPath),
                   "The exact agent path identifies the Screen Sharing source")
        try expect(resolvedPIDs == [pid], "Process lookup receives the event source PID")
        for otherPath in [nil, "/tmp/ScreensharingAgent", agentPath + ".other"] {
            try expect(!MouseGestureRecognizer.isScreenSharingSource(Int64(pid), executablePath: { _ in otherPath }),
                       "A failed lookup or different path does not identify Screen Sharing")
        }
    }

    private static func testMouseClickReplay() throws {
        let clickState = CGEventField.mouseEventClickState
        let eventNumber = CGEventField.mouseEventNumber
        let userData = CGEventField.eventSourceUserData
        let originalData: Int64 = 123_456
        let agentPath = "/System/Library/CoreServices/RemoteManagement/ScreensharingAgent.bundle/Contents/MacOS/ScreensharingAgent"
        let unknownSource: (Int32) -> String? = { _ in nil }

        func mouse(_ type: CGEventType, at point: CGPoint, flags: CGEventFlags, clicks: Int64, number: Int64) -> CGEvent {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .right)!
            event.flags = flags
            event.setIntegerValueField(clickState, value: clicks)
            event.setIntegerValueField(eventNumber, value: number)
            return event
        }

        func mousePair() -> (down: CGEvent, up: CGEvent) {
            let down = mouse(.rightMouseDown, at: CGPoint(x: 10, y: 20), flags: .maskAlphaShift, clicks: 2, number: 7123)
            let up = mouse(.rightMouseUp, at: CGPoint(x: 13, y: 24), flags: .maskSecondaryFn, clicks: 3, number: 8123)
            return (down, up)
        }

        let remote = mousePair()
        remote.down.setIntegerValueField(userData, value: originalData)
        remote.up.setIntegerValueField(userData, value: originalData)
        var posted: [CGEvent] = []
        var dataBeforeMark: [Int64] = []
        var rebuiltNumbersBeforeMark: [Int64] = []
        var marked = 0
        var markedWhenPosting: [Int] = []

        MouseGestureRecognizer.replayClick(down: remote.down, up: remote.up, executablePath: { _ in agentPath }, mark: {
            dataBeforeMark.append($0.getIntegerValueField(userData))
            rebuiltNumbersBeforeMark.append($0.getIntegerValueField(eventNumber))
            SyntheticEvent.mark($0)
            marked += 1
        }, post: {
            markedWhenPosting.append(marked)
            posted.append($0)
        })
        try expect(posted.count == 2 && posted[0] !== remote.down && posted[1] !== remote.up,
                   "Screen Sharing clicks replay with two fresh events")
        try expect(dataBeforeMark.count == 2 && dataBeforeMark.allSatisfy { $0 != originalData }
                   && remote.down.getIntegerValueField(userData) == originalData
                   && remote.up.getIntegerValueField(userData) == originalData,
                   "Rebuilding leaves original user data behind")
        try expect(markedWhenPosting == [2, 2], "Both events are marked before either is posted")
        for (event, original) in zip(posted, [remote.down, remote.up]) {
            try expect(event.type == original.type && event.location == original.location && event.flags == original.flags
                       && event.getIntegerValueField(clickState) == original.getIntegerValueField(clickState)
                       && event.getIntegerValueField(.mouseEventButtonNumber) == Int64(CGMouseButton.right.rawValue)
                       && event.getIntegerValueField(userData) == SyntheticEvent.tag,
                       "Each rebuilt event keeps its own type, position, flags and click state")
        }
        try expect(posted.map { $0.getIntegerValueField(eventNumber) } == rebuiltNumbersBeforeMark,
                   "Rebuilt events retain their event numbers through marking and posting")

        posted.removeAll()
        let local = mousePair()
        let originalNumbers = [local.down, local.up].map { $0.getIntegerValueField(eventNumber) }
        MouseGestureRecognizer.replayClick(down: local.down, up: local.up, executablePath: unknownSource) {
            posted.append($0)
        }
        try expect(posted.count == 2 && posted[0] === local.down && posted[1] === local.up
                   && posted.map { $0.getIntegerValueField(eventNumber) } == originalNumbers,
                   "Taggable clicks keep the original events and event numbers when source lookup fails")
        try expect(posted.allSatisfy { $0.getIntegerValueField(userData) == SyntheticEvent.tag },
                   "Both original events carry the replay tag")

        posted.removeAll()
        let partial = mousePair()
        marked = 0
        markedWhenPosting.removeAll()
        MouseGestureRecognizer.replayClick(down: partial.down, up: partial.up, executablePath: unknownSource, mark: {
            marked += 1
            if $0 !== partial.up { SyntheticEvent.mark($0) }
        }, post: {
            markedWhenPosting.append(marked)
            posted.append($0)
        })
        try expect(markedWhenPosting == [4, 4] && posted.count == 2 && posted[0] !== partial.down && posted[1] !== partial.up,
                   "One original readback failure rebuilds the entire pair once before posting")

        posted.removeAll()
        marked = 0
        let invalidTag = mousePair()
        MouseGestureRecognizer.replayClick(down: invalidTag.down, up: invalidTag.up, executablePath: unknownSource, mark: {
            marked += 1
            if $0.type == .rightMouseDown {
                SyntheticEvent.mark($0)
            } else {
                // In round-newt this is also a valid synthetic KVM tag, but it is not the replay tag.
                $0.setIntegerValueField(userData, value: 0x4B41_4B56)
            }
        }, post: { posted.append($0) })
        try expect(marked == 4 && posted.isEmpty, "An incorrect tag after rebuilding drops the pair without retrying")
    }

    private static func testRemapper() throws {
        let map = KeyMap()
        let from = try Shortcut("cmd+f", keyMap: map)
        let escape = try Shortcut("escape", keyMap: map)
        let tab = try Shortcut("tab", keyMap: map)
        let remapper = KeyboardRemapper()
        remapper.rules[from.key] = [KeyRule(from: from, to: .key(escape), allowExtra: false)]

        func commandF(_ down: Bool) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: from.key, keyDown: down)!
            event.flags = .maskCommand
            return event
        }

        for type in [CGEventType.keyDown, .keyUp] {
            let event = commandF(type == .keyDown)
            SyntheticEvent.mark(event)
            guard case .keyboard(let output) = remapper.transform(event, type: type) else {
                throw TestFailure(message: "Synthetic event was not passed through")
            }
            try expect(output === event && output.flags == .maskCommand && keyCode(output) == from.key,
                       "Synthetic ⌘F keeps its identity, key and flags")
        }

        let recordedDown = commandF(true)
        _ = remapper.transform(recordedDown, type: .keyDown, recording: true)
        try expect(keyCode(recordedDown) == from.key && recordedDown.flags == .maskCommand,
                   "Recording receives a physical shortcut before it is remapped")
        let recordedUp = commandF(false)
        _ = remapper.transform(recordedUp, type: .keyUp)
        try expect(keyCode(recordedUp) == from.key, "Leaving recording does not pair an unmapped press with a mapped release")

        let physicalDown = commandF(true)
        _ = remapper.transform(physicalDown, type: .keyDown)
        try expect(keyCode(physicalDown) == escape.key && !physicalDown.flags.contains(.maskCommand),
                   "Physical ⌘F remaps to Escape")

        remapper.rules[from.key] = [KeyRule(from: from, to: .key(tab), allowExtra: false)]
        let syntheticUp = commandF(false)
        SyntheticEvent.mark(syntheticUp)
        _ = remapper.transform(syntheticUp, type: .keyUp)
        try expect(keyCode(syntheticUp) == from.key, "Synthetic key-up leaves an in-progress physical mapping alone")
        let physicalUp = commandF(false)
        physicalUp.flags = []
        _ = remapper.transform(physicalUp, type: .keyUp, recording: true)
        try expect(keyCode(physicalUp) == escape.key, "Key-up uses the mapping captured on physical down")

        let nextDown = commandF(true)
        _ = remapper.transform(nextDown, type: .keyDown)
        try expect(keyCode(nextDown) == tab.key, "Next physical key-down uses the current rule")

        let a = Int(map.code(for: "a")!)
        let q = Int(map.code(for: "q")!)
        let layout = KeyMap(characters: [(a, "q"), (q, "a")])
        try expect(layout.namesByANSIPosition["a"] == "q" && layout.code(for: "q") == CGKeyCode(a),
                   "Recording uses the active layout's unmodified name for a physical key")
    }

    private static func testFunctionKeyModifiers() throws {
        let map = KeyMap()
        let f11 = try Shortcut("f11", keyMap: map)
        let fnF11 = try Shortcut("fn+f11", keyMap: map)
        let escape = try Shortcut("escape", keyMap: map)
        let fnEscape = try Shortcut("fn+escape", keyMap: map)
        let left = try Shortcut("left", keyMap: map)
        let remapper = KeyboardRemapper()

        func event(for shortcut: Shortcut, type: CGEventType = .keyDown, flags: CGEventFlags = []) -> CGEvent {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: shortcut.key, keyDown: type == .keyDown)!
            event.flags = flags
            return event
        }

        let document = try RuleDocument(text: #"[{"from":"f11","media":"SOUND_DOWN","allowExtraModifiers":false}]"#, keyMap: map)
        remapper.rules = document.compiled
        for type in [CGEventType.keyDown, .keyUp] {
            let input = event(for: f11, type: type, flags: .maskSecondaryFn)
            guard case .media(let output) = remapper.transform(input, type: type) else {
                throw TestFailure(message: "F11 with the system Fn flag must produce a volume event on both press and release")
            }
            try expect(!output.flags.contains(.maskSecondaryFn), "The media event must not inherit implicit Fn")
        }
        for modifier in [CGEventFlags.maskCommand, .maskShift] {
            let input = event(for: f11, flags: [.maskSecondaryFn, modifier])
            guard case .keyboard(let output) = remapper.transform(input, type: .keyDown) else {
                throw TestFailure(message: "F11 with a real extra modifier must not trigger a strict media rule")
            }
            try expect(output === input && keyCode(output) == f11.key && output.flags.contains(modifier),
                       "Rejected shortcuts preserve the original key and modifiers")
        }

        let ctrlF11 = try Shortcut("ctrl+f11", keyMap: map)
        let volumeDown = MediaKey.codes["SOUND_DOWN"]!
        remapper.rules[f11.key] = [KeyRule(from: ctrlF11, to: .media(volumeDown), allowExtra: true)]
        let shift = CGEventFlags(rawValue: CGEventFlags.maskShift.rawValue | 0x2)
        let inputFlags = shift.union([.maskControl, .maskSecondaryFn])
        for type in [CGEventType.keyDown, .keyUp] {
            let input = event(for: f11, type: type, flags: inputFlags)
            guard case .media(let code, let down, let flags) = remapper.route(input, type: type) else {
                throw TestFailure(message: "A media rule with extra Shift must produce a deferred media event")
            }
            try expect(code == volumeDown && down == (type == .keyDown) && flags == shift,
                       "The deferred media event retains the exact extra modifier on press and release")
            let output = MediaKey.makeEvent(code: code, isDown: down, flags: flags)
            try expect(output?.flags.contains(shift) == true
                       && output?.flags.intersection([.maskControl, .maskSecondaryFn]).isEmpty == true,
                       "The constructed media event carries extra Shift without the matched Ctrl or implicit Fn")
        }

        let explicitFn = KeyRule(from: fnF11, to: .key(escape), allowExtra: false)
        remapper.rules[f11.key] = [explicitFn]
        let noFn = event(for: f11)
        _ = remapper.transform(noFn, type: .keyDown)
        try expect(keyCode(noFn) == f11.key, "An explicit Fn shortcut does not match without Fn")
        remapper.rules[f11.key] = document.compiled[f11.key].map { $0 + [explicitFn] }
        let withFn = event(for: f11, flags: .maskSecondaryFn)
        _ = remapper.transform(withFn, type: .keyDown)
        try expect(keyCode(withFn) == escape.key && !withFn.flags.contains(.maskSecondaryFn),
                   "An explicit Fn shortcut still matches ahead of the implicit-Fn fallback and consumes Fn")

        remapper.rules[left.key] = [KeyRule(from: left, to: .key(escape), allowExtra: true)]
        let navigation = event(for: left, flags: [.maskSecondaryFn, .maskShift])
        _ = remapper.transform(navigation, type: .keyDown)
        try expect(keyCode(navigation) == escape.key && navigation.flags == .maskShift,
                   "An ordinary target receives only the real extra modifier from a navigation key")

        remapper.rules[f11.key] = [KeyRule(from: f11, to: .key(fnEscape), allowExtra: false)]
        for type in [CGEventType.keyDown, .keyUp] {
            let input = event(for: f11, type: type, flags: .maskSecondaryFn)
            _ = remapper.transform(input, type: type)
            try expect(keyCode(input) == escape.key && input.flags.contains(.maskSecondaryFn),
                       "A keyboard target can explicitly add Fn to both press and release")
        }
    }

    private static func keyCode(_ event: CGEvent) -> CGKeyCode {
        CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))
    }

    private static func testDocuments(resources: URL) throws {
        let keyMap = KeyMap()
        let keyboardText = try String(contentsOf: resources.appendingPathComponent("example-rules.json"), encoding: .utf8)
        let keyboard = try RuleDocument(text: keyboardText, keyMap: keyMap)
        try expect(keyboard.entries.count == 12 && keyboard.text == keyboardText, "Legacy example array remains intact")
        let legacy = try RuleDocument(text: """
            [{"from":"f9","media":"PLAY","to":"ignored","futureField":"keep"},{"from":"a","to":"b"}]
            """, keyMap: keyMap)
        let f9 = try Shortcut("f9", keyMap: keyMap)
        guard case .some(.media) = legacy.compiled[f9.key]?.first?.to else {
            throw TestFailure(message: "Legacy keyboard media target must take precedence")
        }
        let replaced = try legacy.applying(.save(index: 0, RuleDraft(source: "f9", output: .key("f10"), allowExtraModifiers: true)),
                                            keyMap: keyMap)
        try expect(replaced.entries[0]["futureField"] as? String == "keep" && replaced.entries[0]["media"] == nil,
                   "Editing a keyboard rule preserves extra fields and clears old target")
        for invalid in ["{", "{}", #"[{"from":"f9","to":"invalid-not-a-key"}]"#] {
            try expectError("Invalid keyboard rule must fail: \(invalid)") { _ = try RuleDocument(text: invalid, keyMap: keyMap) }
        }

        let gesturesURL = resources.appendingPathComponent("example-gestures.json")
        let gestureText = try String(contentsOf: gesturesURL, encoding: .utf8)
        let examples = try GestureDocument(text: gestureText, keyMap: keyMap)
        try expect(examples.entries.map(\.gesture) == ["L", "R", "LR", "RL", "DU", "UD", "UL", "UR"], "The example contains eight gestures")
        try expect(examples.compiled.count == 8, "All examples compile")
        let screenSharing = "com.apple.ScreenSharing"
        let missing = try GestureDocument(text: nil, keyMap: keyMap)
        try expect(missing.text == nil && missing.entries.isEmpty && missing.compiled.isEmpty,
                   "Missing gestures document has no saved text or gesture rules")
        let muted = try GestureDocument(text: #"[{"gesture":"R","media":"MUTE","enabled":false}]"#, keyMap: keyMap)
        try expect(muted.entries.count == 1 && muted.compiled.isEmpty, "A disabled gesture is editable and never dispatched")
        for text in [nil, muted.text, #"{"gestures":[]}"#, GestureDocument.emptyText] {
            let document = try GestureDocument(text: text, keyMap: keyMap)
            try expect(document.text == text && document.excludedApps == [screenSharing]
                       && document.excludedBundleIDs == [screenSharing.lowercased()],
                       "Missing, legacy and empty gesture documents expose the same default to the editor and recognizer")
        }
        let imported = try muted.importing(examples, keyMap: keyMap)
        try expect(imported.entries.count == 8 && imported.compiled.count == 7 && imported.entries.first?.media == "MUTE",
                   "Import fills missing directions and preserves custom actions and disabled rules")
        let payload = try JSONSerialization.jsonObject(with: Data(imported.text!.utf8)) as? [String: Any]
        try expect(payload?["excludedApps"] as? [String] == [] && payload?["allowScreenSharingGestures"] == nil
                   && (payload?["gestures"] as? [Any])?.count == 8,
                   "Import keeps the implicit default out of the saved exclusion list")
        let savedLegacy = try muted.applying(.save(index: 0, muted.entries[0]), keyMap: keyMap)
        let savedLegacyPayload = try JSONSerialization.jsonObject(with: Data(savedLegacy.text!.utf8)) as? [String: Any]
        try expect(savedLegacyPayload?["excludedApps"] as? [String] == [] && savedLegacy.excludedApps == [screenSharing],
                   "Saving a legacy gesture migrates the format and keeps the default implicit")
        let oldCustomExclusions = try GestureDocument(
            text: #"{"gestures":[],"excludedApps":["com.example.game"]}"#, keyMap: keyMap)
        try expect(oldCustomExclusions.excludedApps == ["com.example.game", screenSharing],
                   "An older object keeps its saved exclusions alongside the default")
        let withExcluded = try imported.addingExcludedApp(" com.valvesoftware.steam ", keyMap: keyMap)
        try expect(withExcluded.excludedApps == ["com.valvesoftware.steam", screenSharing]
                   && withExcluded.excludedBundleIDs == ["com.valvesoftware.steam", screenSharing.lowercased()],
                   "Adding an excluded app keeps the default alongside the trimmed bundle ID")
        try expectError("Duplicate excluded app must fail case-insensitively") {
            _ = try withExcluded.addingExcludedApp("COM.VALVESOFTWARE.STEAM", keyMap: keyMap)
        }
        try expectError("Empty or whitespace bundle ID must fail") {
            _ = try withExcluded.addingExcludedApp("com.bad app", keyMap: keyMap)
        }
        let withoutExcluded = try withExcluded.removingExcludedApp("COM.VALVESOFTWARE.STEAM", keyMap: keyMap)
        let withoutExcludedPayload = try JSONSerialization.jsonObject(with: Data(withoutExcluded.text!.utf8)) as? [String: Any]
        try expect(withoutExcludedPayload?["excludedApps"] as? [String] == [],
                   "Removing the last saved exclusion writes an empty exclusion array")
        let oldObject = try GestureDocument(
            text: #"{"gestures":[],"excludedApps":["com.example.game","COM.APPLE.SCREENSHARING","com.apple.ScreenSharing","COM.EXAMPLE.GAME"]}"#,
            keyMap: keyMap)
        let savedApps = ["com.example.game", "COM.APPLE.SCREENSHARING"]
        try expect(oldObject.excludedApps == savedApps && oldObject.excludedBundleIDs == ["com.example.game", screenSharing.lowercased()],
                   "Existing exclusions keep their first spelling and order when deduplicated case-insensitively")
        let editedOldObject = try oldObject.importing(examples, keyMap: keyMap)
        let editedOldPayload = try JSONSerialization.jsonObject(with: Data(editedOldObject.text!.utf8)) as? [String: Any]
        try expect(editedOldPayload?["excludedApps"] as? [String] == savedApps,
                   "Editing gestures preserves an explicit Screen Sharing entry")
        for document in [withExcluded, editedOldObject] {
            try expectError("Screen Sharing is already excluded case-insensitively") {
                _ = try document.addingExcludedApp("COM.APPLE.SCREENSHARING", keyMap: keyMap)
            }
            let otherApps = document.excludedApps.filter { $0.lowercased() != screenSharing.lowercased() }
            let removed = try document.removingExcludedApp(" COM.APPLE.SCREENSHARING ", keyMap: keyMap)
            let reloaded = try GestureDocument(text: removed.text, keyMap: keyMap)
            try expect(reloaded.excludedApps == otherApps && !reloaded.excludedBundleIDs.contains(screenSharing.lowercased()),
                       "Removing either form of the Screen Sharing exclusion survives reload")
            let enableFirstGesture = reloaded.entries[0].enabled == false
            let edited = try reloaded.applying(.setEnabled(index: 0, enableFirstGesture), keyMap: keyMap)
            let editedPayload = try JSONSerialization.jsonObject(with: Data(edited.text!.utf8)) as? [String: Any]
            try expect(edited.text != reloaded.text && editedPayload?["allowScreenSharingGestures"] as? Bool == true
                       && edited.excludedApps == otherApps,
                       "A later gesture edit preserves the Screen Sharing opt-out")
            let addedBack = try edited.addingExcludedApp(screenSharing, keyMap: keyMap)
            let restored = try GestureDocument(text: addedBack.text, keyMap: keyMap)
            let restoredPayload = try JSONSerialization.jsonObject(with: Data(addedBack.text!.utf8)) as? [String: Any]
            try expect(restored.excludedApps == otherApps + [screenSharing] && restoredPayload?["allowScreenSharingGestures"] == nil,
                       "Adding Screen Sharing back clears the opt-out and restores the exclusion on reload")
        }
        for invalid in ["{", "{}", #"[{"gesture":"UU","to":"cmd+a"}]"#,
                        #"[{"gesture":"UDLRL","to":"cmd+a"}]"#, #"[{"gesture":"X","to":"cmd+a"}]"#,
                        #"[{"gesture":"l","to":"cmd+a"}]"#, #"[{"gesture":"","to":"cmd+a"}]"#,
                        #"[{"gesture":"L","to":"cmd+a","media":"PLAY"}]"#, #"[{"gesture":"L"}]"#,
                        #"[{"gesture":"L","media":"BOGUS"}]"#, #"[{"gesture":"L","to":"cmd+bogus"}]"#,
                        #"[{"gesture":"L","media":"PLAY","enabled":"false"}]"#,
                        #"[{"gesture":"L","media":"PLAY","enabled":false},{"gesture":"L","to":"cmd+a"}]"#] {
            try expectError("Invalid gesture must fail: \(invalid)") { _ = try GestureDocument(text: invalid, keyMap: keyMap) }
        }
    }

    private static func testMouseRuleDocument() throws {
        let map = KeyMap()
        let text = """
        {"schemaVersion":1,"rules":[
          {"buttonNumber":3,"modifiers":[],"allowExtraModifiers":true,"to":"left","enabled":true},
          {"buttonNumber":3,"modifiers":["ctrl"],"allowExtraModifiers":true,"to":"right","enabled":true},
          {"buttonNumber":3,"modifiers":["rightCtrl"],"allowExtraModifiers":false,"media":"PLAY","enabled":true},
          {"buttonNumber":3,"modifiers":["leftCtrl"],"allowExtraModifiers":false,"media":"MUTE","enabled":false},
          {"buttonNumber":3,"modifiers":["rightCtrl","shift"],"allowExtraModifiers":true,"to":"cmd+a","enabled":true}
        ]}
        """
        let document = try MouseRuleDocument(text: text, keyMap: map)
        try expect(document.entries.count == 5 && document.compiled[3]?.map(\.index) == [4, 2, 1, 0],
                   "Compiled entries are ordered by specificity with their original indices; disabled entries stay editable")
        try expect(document.match(buttonNumber: 3, held: [])?.index == 0
                   && document.match(buttonNumber: 3, held: ["leftCtrl"])?.index == 1
                   && document.match(buttonNumber: 3, held: ["rightCtrl"])?.index == 2
                   && document.match(buttonNumber: 3, held: ["rightCtrl", "alt"])?.index == 1
                   && document.match(buttonNumber: 3, held: ["rightCtrl", "leftShift", "alt"])?.index == 4
                   && document.match(buttonNumber: 2, held: []) == nil,
                   "A side, extra modifiers, and a more specific chord select the correct raw-button rule")
        let combined = document.match(buttonNumber: 3, held: ["rightCtrl", "rightShift", "alt"])
        try expect(combined?.extraModifiers(in: ["rightCtrl", "rightShift", "alt"]) == ["alt"],
                   "A matched rule retains only modifiers not consumed by its source")
        if case .media(let code)? = document.match(buttonNumber: 3, held: ["rightCtrl"])?.target {
            try expect(code == MediaKey.codes["PLAY"], "Mouse outputs use the shared media compiler")
        } else { throw TestFailure(message: "Expected a media target") }
        if case .key(let key)? = combined?.target {
            try expect(key == Shortcut("cmd+a", keyMap: map), "Mouse outputs use the shared shortcut compiler")
        } else { throw TestFailure(message: "Expected a shortcut target") }
        let afterEnable = try document.applying(.setEnabled(index: 3, true), keyMap: map)
        try expect(afterEnable.match(buttonNumber: 3, held: ["leftCtrl"])?.index == 3, "Enable by the original row index")
        let afterDelete = try afterEnable.applying(.delete(index: 1), keyMap: map)
        try expect(afterDelete.entries.count == 4 && afterDelete.entries[1].modifiers == ["rightCtrl"],
                   "Deleting a rule preserves document order")
        let invalid = [
            #"{"buttonNumber":1,"modifiers":[],"allowExtraModifiers":true,"to":"a","enabled":true}"#,
            #"{"buttonNumber":2.5,"modifiers":[],"allowExtraModifiers":true,"to":"a","enabled":true}"#,
            #"{"buttonNumber":true,"modifiers":[],"allowExtraModifiers":true,"to":"a","enabled":true}"#,
            #"{"buttonNumber":2,"modifiers":["bad"],"allowExtraModifiers":true,"media":"PLAY","enabled":false}"#,
            #"{"buttonNumber":2,"modifiers":["ctrl","leftCtrl"],"allowExtraModifiers":true,"to":"a","enabled":true}"#,
            #"{"buttonNumber":2,"modifiers":[],"allowExtraModifiers":true,"to":"a","media":"PLAY","enabled":true}"#,
            #"{"buttonNumber":2,"modifiers":[],"allowExtraModifiers":true,"media":"BAD","enabled":true}"#
        ]
        let valid = #"{"buttonNumber":2,"modifiers":["option"],"allowExtraModifiers":true,"to":"a","enabled":true}"#
        for row in invalid + [valid.replacingOccurrences(of: "option", with: "alt")] {
            do {
                _ = try MouseRuleDocument(text: "{\"schemaVersion\":1,\"rules\":[\(valid),\(row)]}", keyMap: map)
                throw TestFailure(message: "Invalid or equivalent duplicate rule accepted")
            } catch let error as RuleError {
                try expect(error.message.hasPrefix("第 2 条鼠标按键规则："), "Validation identifies the original rule line")
            }
        }
    }

    private static func testManualExclusions() throws {
        let map = KeyMap()
        let screen = "com.apple.ScreenSharing"
        let legacy = try GestureDocument(text: #"[{"gesture":"D","media":"MUTE"}]"#, keyMap: map)
        let saved = try legacy.applying(.setEnabled(index: 0, false), keyMap: map)
        let manualGame = try saved.settingManualExclusion("com.example.game", excluded: true, keyMap: map)
        try expect(manualGame.defaultScreenSharingExclusion && manualGame.manualExcludedApps == ["com.example.game"]
                   && !manualGame.manualExcludedBundleIDs.contains(screen.lowercased()),
                   "Old arrays and later edits leave the Screen Sharing default gesture-only")
        let manualScreen = try manualGame.settingManualExclusion(" COM.APPLE.SCREENSHARING ", excluded: true, keyMap: map)
        let reload = try GestureDocument(text: manualScreen.text, keyMap: map)
        try expect(!reload.defaultScreenSharingExclusion && reload.manualExcludedBundleIDs.contains(screen.lowercased())
                   && !reload.allowScreenSharingGestures && reload.excludedApps.count == 2,
                   "Explicit Screen Sharing applies to both features alongside other manual entries")
        let afterDelete = try reload.settingManualExclusion(screen, excluded: false, keyMap: map)
        try expect(afterDelete.defaultScreenSharingExclusion && afterDelete.manualExcludedApps == ["com.example.game"],
                   "Removing the manual Screen Sharing entry restores the gesture default")
        let optedOut = try legacy.removingExcludedApp(screen, keyMap: map)
        let added = try optedOut.settingManualExclusion(screen, excluded: true, keyMap: map)
        let removed = try added.settingManualExclusion(screen, excluded: false, keyMap: map)
        let final = try GestureDocument(text: removed.text, keyMap: map)
        try expect(final.allowScreenSharingGestures && final.excludedApps.isEmpty,
                   "Explicit add and remove preserve a preexisting allowScreenSharingGestures opt-out")
    }

    private static func testMouseRuleStore() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("KeyArcMouseTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let rulesURL = root.appendingPathComponent("rules.json")
        let gesturesURL = root.appendingPathComponent("gestures.json")
        let mouseURL = root.appendingPathComponent("mouse-rules.json")
        try Data(RuleDocument.emptyText.utf8).write(to: rulesURL)
        let gestureText = #"{"gestures":[],"excludedApps":["com.apple.ScreenSharing"]}"#
        try Data(gestureText.utf8).write(to: gesturesURL)
        let store = RuleStore(snapshot: RuleSnapshot(url: rulesURL, keyMap: KeyMap()))
        var mouse: MouseRuleSnapshot?
        var gestures: GestureSnapshot?
        store.onChange = { _, gestureState, mouseState in
            mouse = mouseState
            gestures = gestureState
        }
        store.start()
        try waitFor("Missing mouse file loads as an empty document") { mouse?.document?.entries.isEmpty == true }
        try expect(mouse?.url == mouseURL && !FileManager.default.fileExists(atPath: mouseURL.path),
                   "Loading an absent file does not create it")
        let missing = DocumentRevision(path: mouseURL.path, text: "")
        let draft = MouseRuleDraft(buttonNumber: 2, modifiers: [], allowExtraModifiers: true, to: "a",
                                   media: nil, name: "Synthetic rule", enabled: true)
        try runStoreOperation { store.mouseRules.update(.save(index: nil, draft), at: missing, completion: $0) }
        let first = try String(contentsOf: mouseURL, encoding: .utf8)
        try expect(mouse?.document?.entries == [draft] && mouse?.hasRules == true, "First save atomically creates and publishes a rule")
        try expectConflict("An absent-file revision cannot replace a new file") {
            try runStoreOperation { store.mouseRules.update(.save(index: nil, draft), at: missing, completion: $0) }
        }
        let current = DocumentRevision(path: mouseURL.path, text: first)
        try runStoreOperation { store.mouseRules.update(.setEnabled(index: 0, false), at: current, completion: $0) }
        let disabled = try String(contentsOf: mouseURL, encoding: .utf8)
        try expect(mouse?.hasRules == false && mouse?.document?.entries.first?.enabled == false, "Toggle is persistent")
        let edited = MouseRuleDraft(buttonNumber: 4, modifiers: ["rightCmd"], allowExtraModifiers: false, to: nil,
                                    media: "MUTE", name: "Edited", enabled: true)
        let edit = DocumentRevision(path: mouseURL.path, text: disabled)
        try runStoreOperation { store.mouseRules.update(.save(index: 0, edited), at: edit, completion: $0) }
        try expect(mouse?.document?.entries == [edited], "Saving an edit replaces the selected row")
        try Data("{ broken".utf8).write(to: mouseURL, options: .atomic)
        try waitFor("The watcher publishes damaged mouse rules") { mouse?.problem?.canReset == true }
        try expect(mouse?.document?.entries == [edited] && gestures?.document?.manualExcludedApps == ["com.apple.ScreenSharing"],
                   "Damaged mouse rules retain their last snapshot and isolate gesture exclusions")
        let future = #"{"schemaVersion":2,"newFormat":[]}"#
        try Data(future.utf8).write(to: mouseURL, options: .atomic)
        try expectError("Reset cannot replace a future schema, even before the watcher updates") {
            try runStoreOperation { store.mouseRules.reset(path: mouseURL.path, completion: $0) }
        }
        try expect(mouse?.problem?.canReset == false && (try String(contentsOf: mouseURL, encoding: .utf8)) == future,
                   "The unknown schema is preserved with an explanatory problem")
        try Data([0xff]).write(to: mouseURL, options: .atomic)
        try runStoreOperation { store.mouseRules.reset(path: mouseURL.path, completion: $0) }
        try expect(try String(contentsOf: mouseURL, encoding: .utf8) == MouseRuleDocument.emptyText,
                   "Confirmed reset writes a valid empty mouse file")
        try expect(try String(contentsOf: rulesURL, encoding: .utf8) == RuleDocument.emptyText
                   && String(contentsOf: gesturesURL, encoding: .utf8) == gestureText,
                   "Reset does not touch the sibling files")

        let reset = DocumentRevision(path: mouseURL.path, text: MouseRuleDocument.emptyText)
        try runStoreOperation { store.mouseRules.update(.save(index: nil, draft), at: reset, completion: $0) }
        try Data("{ broken again".utf8).write(to: mouseURL, options: .atomic)
        try waitFor("Fallback is populated before changing folders") { mouse?.problem?.canReset == true }
        let next = root.appendingPathComponent("new", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: false)
        try Data(RuleDocument.emptyText.utf8).write(to: next.appendingPathComponent("rules.json"))
        let nextMouseURL = next.appendingPathComponent("mouse-rules.json")
        try Data("{ broken in a second folder".utf8).write(to: nextMouseURL)
        try runStoreOperation { finish in
            store.selectFolder(next) { result in finish(result.map { _ in () }) }
        }
        try expect(mouse?.url == nextMouseURL && mouse?.document == nil && mouse?.problem?.canReset == true,
                   "Changing folders does not inherit the previous folder's last-good configuration")
        try expectConflict("A stale editor cannot reset the former folder") {
            try runStoreOperation { store.mouseRules.reset(path: mouseURL.path, completion: $0) }
        }
        try Data(first.utf8).write(to: nextMouseURL, options: .atomic)
        var didReload = false
        store.reload { didReload = true }
        try waitFor("Explicit reload picks up the repaired mouse file") {
            didReload && mouse?.document?.entries == [draft] && mouse?.problem == nil
        }
        try Data("{ broken gestures".utf8).write(to: next.appendingPathComponent("gestures.json"), options: .atomic)
        try waitFor("A malformed gesture file is reported independently") { gestures?.problem?.canReset == true }
        try expect(mouse?.hasRules == true && mouse?.problem == nil, "Gesture-file damage does not affect mouse rule loading")
    }

    private static func testStores(resources: URL) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("KeyArcTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let rulesURL = folder.appendingPathComponent("rules.json")
        let gesturesURL = folder.appendingPathComponent("gestures.json")
        let keyboardText = "[]\n"
        try Data(keyboardText.utf8).write(to: rulesURL)
        let keyMap = KeyMap()
        let store = RuleStore(snapshot: RuleSnapshot(url: rulesURL, keyMap: keyMap))
        var rules: RuleSnapshot?
        var gestures: GestureSnapshot?
        store.onChange = { keyboardState, gestureState, _ in
            rules = keyboardState
            gestures = gestureState
        }
        store.start()
        try waitFor("The shared folder must load empty keyboard and gesture documents") {
            rules?.document?.entries.isEmpty == true && gestures?.document?.entries.isEmpty == true
        }
        try expect(gestures?.problem == nil && gestures?.document?.excludedApps == ["com.apple.ScreenSharing"]
                   && !FileManager.default.fileExists(atPath: gesturesURL.path), "First load applies the default without creating gestures.json")
        let missing = DocumentRevision(path: gesturesURL.path, text: "")
        let examples = resources.appendingPathComponent("example-gestures.json")
        try runStoreOperation { store.gestures.importExamples(from: examples, at: missing, completion: $0) }
        let firstGestureText = try String(contentsOf: gesturesURL, encoding: .utf8)
        try expect(gestures?.document?.entries.count == 8, "First import atomically creates the file")
        let afterImport = DocumentRevision(path: gesturesURL.path, text: firstGestureText)
        try runStoreOperation { store.gestures.addExcludedApp("com.valvesoftware.steam", at: afterImport, completion: $0) }
        try expect(gestures?.document?.excludedApps == ["com.valvesoftware.steam", "com.apple.ScreenSharing"]
                   && gestures?.document?.entries.count == 8,
                   "Adding an excluded app keeps existing gesture entries intact")
        let afterExcluded = DocumentRevision(path: gesturesURL.path, text: gestures?.document?.text ?? "")
        try runStoreOperation { store.gestures.removeExcludedApp("com.valvesoftware.steam", at: afterExcluded, completion: $0) }
        try expect(gestures?.document?.excludedApps == ["com.apple.ScreenSharing"], "Removing an excluded app leaves the default in the store")
        try expect(try String(contentsOf: rulesURL, encoding: .utf8) == keyboardText, "Gesture import cannot change the keyboard document")
        try expectConflict("A draft from before first creation must be rejected") {
            try runStoreOperation { store.gestures.update(.delete(index: 0), at: missing, completion: $0) }
        }
        let ruleRevision = DocumentRevision(path: rulesURL.path, text: keyboardText)
        let wrongPath = DocumentRevision(path: gesturesURL.path, text: keyboardText)
        let key = RuleDraft(source: "cmd+f", output: .key("escape"), allowExtraModifiers: false)
        try expectConflict("A keyboard write targeting another file must be rejected") {
            try runStoreOperation { store.update(.save(index: nil, key), at: wrongPath, completion: $0) }
        }
        try runStoreOperation { store.update(.save(index: nil, key), at: ruleRevision, completion: $0) }
        try expect(rules?.document?.entries.count == 1, "Typed keyboard save persists normally")
        try expectConflict("A stale keyboard revision must be rejected") {
            try runStoreOperation { store.update(.delete(index: 0), at: ruleRevision, completion: $0) }
        }
        try Data([0xFF, 0xFE, 0xFF]).write(to: rulesURL, options: .atomic)
        try waitFor("Corrupt keyboard encoding is recoverable") { rules?.problem?.canReset == true }
        try expect(rules?.document?.entries.count == 1, "Invalid encoding keeps the last keyboard snapshot before reset")
        try expectConflict("A reset targeting the wrong configuration file must be rejected") {
            try runStoreOperation { store.reset(path: gesturesURL.path, completion: $0) }
        }
        try runStoreOperation { store.reset(path: rulesURL.path, completion: $0) }
        try expect(try String(contentsOf: rulesURL, encoding: .utf8) == "[]\n", "Reset writes empty keyboard rules")
        try expect(rules?.document?.compiled.isEmpty == true && rules?.problem == nil,
                   "Reset publishes an editable keyboard document")

        let replacement = #"[{"gesture":"D","media":"MUTE","name":"Mute"}]"# + "\n"
        try Data(replacement.utf8).write(to: gesturesURL, options: .atomic)
        try waitFor("Shared folder watcher must reload an external gesture edit") { gestures?.document?.text == replacement }
        try expect(gestures?.document?.excludedApps == ["com.apple.ScreenSharing"]
                   && (try String(contentsOf: gesturesURL, encoding: .utf8)) == replacement,
                   "Loading a legacy array applies the default without rewriting the file")
        let stale = DocumentRevision(path: gesturesURL.path, text: firstGestureText)
        try expectConflict("A stale gesture revision must be rejected") {
            try runStoreOperation { store.gestures.update(.delete(index: 0), at: stale, completion: $0) }
        }
        try Data("{ invalid".utf8).write(to: gesturesURL, options: .atomic)
        try waitFor("Invalid synced gestures must offer reset") { gestures?.problem?.canReset == true }
        try expect(gestures?.document?.text == replacement && gestures?.document?.compiled["D"] != nil,
                   "Invalid edit keeps the last valid gesture mapping")
        try Data(replacement.utf8).write(to: gesturesURL, options: .atomic)
        try expectError("Reset must not overwrite a repaired configuration") {
            try runStoreOperation { store.gestures.reset(path: gesturesURL.path, completion: $0) }
        }
        try expect(try String(contentsOf: gesturesURL, encoding: .utf8) == replacement,
                   "A concurrent repair stays intact")
        try Data(#"{"gestures":[],"excludedApps":false}"#.utf8).write(to: gesturesURL, options: .atomic)
        try waitFor("Malformed gesture object must allow reset") { gestures?.problem?.canReset == true }
        try runStoreOperation { store.gestures.reset(path: gesturesURL.path, completion: $0) }
        try expect(try String(contentsOf: gesturesURL, encoding: .utf8) == GestureDocument.emptyText,
                   "Gesture reset writes the canonical empty object")
        try expect(gestures?.document?.compiled.isEmpty == true && gestures?.document?.excludedApps == ["com.apple.ScreenSharing"]
                   && gestures?.problem == nil, "Reset publishes editable empty gestures with the default exclusion")

        let placeholder = folder.appendingPathComponent(".gestures.json.icloud")
        try Data().write(to: placeholder)
        try FileManager.default.removeItem(at: gesturesURL)
        try waitFor("A cloud placeholder is visible without a reset action") {
            gestures?.problem?.canReset == false
        }
        try expectError("An iCloud placeholder must not be replaced by reset") {
            try runStoreOperation { store.gestures.reset(path: gesturesURL.path, completion: $0) }
        }
        try expect(!FileManager.default.fileExists(atPath: gesturesURL.path), "Reset left the pending download intact")
        try FileManager.default.removeItem(at: placeholder)
        try waitFor("An externally removed gestures file becomes a valid empty document") {
            gestures?.document?.entries.isEmpty == true && gestures?.problem == nil
        }
    }
}

private extension KeyArcTests {
    static func mappedArrowOutputs() throws {
        let map = KeyMap()
        var releases: [Int] = []
        let router = InputRouter(testing: true, testRelease: { releases.append($0) })
        var settings = InputRouter.Settings()
        settings.keyboard = true
        // Use the same compiled targets for both sources. UI Button 4/5 are Quartz 3/4.
        let targets = ["ctrl+left", "ctrl+right", "rightCtrl+down", "up", "cmd+[", "cmd+]", "cmd+w", "w"]
        let keys = ["a", "d", "s", "e", "f", "g", "h", "j"]
        let mouse = targets.enumerated().map { index, target in
            #"{"buttonNumber":\#(index + 3),"modifiers":[],"to":"\#(target)","allowExtraModifiers":true,"enabled":true}"#
        }
        settings.mouseRules = try MouseRuleDocument(
            text: #"{"schemaVersion":1,"rules":[\#(mouse.joined(separator: ","))]}"#, keyMap: map)
        let keyboard = zip(keys, targets).map { #"{"from":"\#($0)","to":"\#($1)"}"# }
            + [#"{"from":"ctrl+left","to":"w"}"#]
        settings.rules = try RuleDocument(text: "[" + keyboard.joined(separator: ",") + "]", keyMap: map).compiled
        router.configure(settings, listen: true, canPost: true)

        func route(_ index: Int, mouse: Bool, down: Bool, repeatKey: Bool = false) -> CGEvent? {
            let event: CGEvent
            if mouse {
                event = CGEvent(mouseEventSource: nil, mouseType: down ? .otherMouseDown : .otherMouseUp,
                                mouseCursorPosition: .zero, mouseButton: .center)!
                event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(index + 3))
            } else {
                event = CGEvent(keyboardEventSource: nil, virtualKey: map.code(for: keys[index])!, keyDown: down)!
                event.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0)
            }
            // Extra left Shift on the right Ctrl target. Mouse up uses its frozen down flags.
            event.flags = index == 2 && (down || !mouse) ? CGEventFlags(rawValue: 0x20002) : []
            event.setIntegerValueField(.eventSourceUserData, value: 0x1234)
            return router.route(event, type: event.type)
        }

        let flags: [UInt64] = [0xA40000, 0xA40000, 0xA62002, 0xA00000, 0x100000, 0x100000, 0x100000, 0]
        for index in targets.indices {
            let target = try Shortcut(targets[index], keyMap: map)
            for mouse in [true, false] {
                for down in [true, false] {
                    guard let output = route(index, mouse: mouse, down: down) else {
                        throw TestFailure(message: "Missing mapped edge for \(targets[index])")
                    }
                    try expect(output.type == (down ? .keyDown : .keyUp) && keyCode(output) == target.key &&
                               output.flags.rawValue == flags[index] &&
                               output.getIntegerValueField(.eventSourceUserData) == (mouse ? SyntheticEvent.tag : 0x1234),
                               "Both routes preserve output fields for \(targets[index])")
                    if mouse {
                        try expect(router.route(output, type: output.type) === output && keyCode(output) == target.key,
                                   "A tagged Ctrl+Left cannot re-enter the Ctrl+Left to W rule")
                    } else if down {
                        let repeated = route(index, mouse: false, down: true, repeatKey: true)
                        try expect(repeated?.getIntegerValueField(.keyboardEventAutorepeat) == 1 &&
                                   repeated?.flags == output.flags && repeated.map(keyCode) == target.key,
                                   "Keyboard repeat retains the mapped destination and flags")
                    }
                }
            }
        }
        for mouseFirst in [true, false] {
            try expect(route(0, mouse: mouseFirst, down: true)?.type == .keyDown &&
                       route(0, mouse: !mouseFirst, down: true) == nil &&
                       route(0, mouse: mouseFirst, down: false) == nil,
                       "Two sources share one arrow press")
            let last = route(0, mouse: !mouseFirst, down: false)
            try expect(last?.type == .keyUp && last?.flags.rawValue == flags[0] && last.map(keyCode) == 123,
                       "The final owner releases Ctrl+Left exactly once")
        }
        _ = route(1, mouse: true, down: true)
        _ = route(1, mouse: false, down: true)
        router.stop(canPost: true)
        try expect(releases == [124] && route(1, mouse: true, down: false) == nil &&
                   route(1, mouse: false, down: false) == nil, "Cancellation releases once and absorbs late ups")
    }

    static func mouseRouting() throws {
        let map = KeyMap()
        var releases: [Int] = []
        let router = InputRouter(testing: true, testRelease: { releases.append($0) })
        let document = try MouseRuleDocument(text: #"""
        {"schemaVersion":1,"rules":[
          {"buttonNumber":9,"modifiers":[],"to":"d","allowExtraModifiers":false,"enabled":false},
          {"buttonNumber":2,"modifiers":[],"name":"Middle","to":"b","allowExtraModifiers":false,"enabled":true},
          {"buttonNumber":3,"modifiers":[],"to":"b","allowExtraModifiers":false,"enabled":true},
          {"buttonNumber":4,"modifiers":[],"media":"PLAY","allowExtraModifiers":false,"enabled":true},
          {"buttonNumber":17,"modifiers":["rightCmd"],"to":"alt+c","allowExtraModifiers":true,"enabled":true}]}
        """#, keyMap: map)
        var settings = InputRouter.Settings()
        settings.frontmost = "Test"
        settings.keyboard = true
        settings.rules = try RuleDocument(text: #"[{"from":"a","to":"b","name":"Alpha"}]"#, keyMap: map).compiled
        settings.mouseRules = document
        settings.excludedFrontmostApp = true
        func apply() { router.configure(settings, listen: true, canPost: true) }
        apply()
        func button(_ number: Int, _ type: CGEventType = .otherMouseDown, flags: CGEventFlags = []) -> CGEvent? {
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: .zero, mouseButton: .center)!
            event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(number))
            event.flags = flags
            return router.route(event, type: type)
        }
        func key(_ name: String, _ down: Bool, repeatKey: Bool = false) -> CGEvent? {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: map.code(for: name)!, keyDown: down)!
            event.flags = []
            if repeatKey { event.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
            return router.route(event, type: down ? .keyDown : .keyUp)
        }
        let b = Int64(map.code(for: "b")!)
        try expect(router.samples() == nil, "Off by default")
        router.inspect(true)
        let middle = button(2)!
        try expect(middle.type == .keyDown && SyntheticEvent.contains(middle)
                   && middle.getIntegerValueField(.keyboardEventKeycode) == b, "Implicit right-click exception leaves middle mapped")
        try expect(router.route(middle, type: .keyDown) === middle, "Tagged outputs cannot reenter")
        let first = router.samples()!
        try expect(first.count == 2 && first[0].app == "Test" && first[0].code == 2 && first[1].decision == .marked
                   && first[0].decision == .rule(RuleTrace(index: 1, name: "Middle", output: .key("b")), shared: false),
                   "Decision uses original row before mapping")
        try expect(button(2) == nil && button(2, .otherMouseDragged)?.type == .mouseMoved, "No repeat or native middle drag")
        try expect(button(3) == nil && key("a", true) == nil && button(2, .otherMouseUp) == nil
                   && button(3, .otherMouseUp) == nil && key("a", false)?.type == .keyUp, "One final up across three owners")
        try expect(key("b", true) != nil && button(2) == nil && key("b", false) == nil
                   && button(2, .otherMouseUp)?.type == .keyUp, "Physical target first")
        try expect(button(3) != nil && key("b", true) == nil && button(3, .otherMouseUp) == nil
                   && key("b", false) != nil, "Physical target last")
        let right = CGEventFlags(rawValue: CGEventFlags.maskCommand.rawValue | 16 | CGEventFlags.maskShift.rawValue)
        let high = button(17, flags: right)!
        try expect(high.flags.contains([.maskShift, .maskAlternate]) && !high.flags.contains(.maskCommand)
                   && button(17, .otherMouseUp)?.flags == high.flags, "Side and extra modifiers frozen on down")
        try expect(button(17, flags: .maskCommand)?.type == .otherMouseDown && button(17, .otherMouseUp) != nil,
                   "Unmatched side remains native")
        try expect(button(4) == nil && button(4, .otherMouseUp) == nil, "Media pair intercepted")
        try expect(router.samples()?.last?.decision == .rule(RuleTrace(index: 3, name: nil, output: .media("PLAY")), shared: false),
                   "Media outcome comes from selected rule")
        _ = button(2)
        settings.frontmostPID = 2
        settings.mouseExcluded = true
        apply()
        try expect(releases == [Int(b)] && button(2, .otherMouseUp) == nil && button(2)?.type == .otherMouseDown,
                   "App changes release prior target and manual exclusions apply without gestures")
        try expect(router.samples()?.last?.decision == .excluded, "Excluded app recorded")
        _ = button(2, .otherMouseUp)
        settings.mouseExcluded = false
        apply()
        _ = button(3)
        settings.mouseRules = nil
        apply()
        try expect(releases.count == 2 && button(3, .otherMouseUp) == nil, "Disabling releases exactly once")
        _ = router.samples()
        let mapped = key("a", true)!
        for _ in 0..<80 { _ = key("a", true, repeatKey: true) }
        let rows = router.samples()!
        try expect(rows.count == 1 && rows[0].count == 81 && rows[0].code == Int(map.code(for: "a")!)
                   && mapped.getIntegerValueField(.keyboardEventKeycode) == b, "Repeat grouped, original key frozen")
        _ = key("a", false)
        let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
        for _ in 0..<100 { _ = router.route(scroll, type: .scrollWheel) }
        try expect(router.samples()?.map(\.count) == [1, 100], "Wheel counts are separate from keys")
        for _ in 0..<50 { _ = key("b", true); _ = key("b", false) }
        try expect(router.samples()?.count == 20, "Bounded history")
        _ = key("b", true)
        router.inspect(false)
        _ = key("b", false)
        try expect(router.samples() == nil, "No capture on close")
        router.inspect(true)
        try expect(router.samples()?.isEmpty == true, "Clear prevents old batches returning")
        let source = InputSample.Source(tag: 0, pid: 0, sender: 8)
        try expect(InputOrigin.classify(source, keyboard: true, sharing: false, acceleration: nil) == .keyboard
                   && InputOrigin.classify(source, keyboard: false, sharing: false, acceleration: nil) == .unknown
                   && InputOrigin.classify(source, keyboard: false, sharing: false, acceleration: "HIDTrackpadScrollAcceleration") == .trackpad
                   && InputOrigin.classify(source, keyboard: false, sharing: true, acceleration: nil) == .sharing
                   && InputOrigin.safeProduct("Model") == "Model" && InputOrigin.safeProduct("bad\nname") == nil,
                   "Evidence-based origin and safe product names")
        let injection = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        injection.setIntegerValueField(.eventSourceUserData, value: SyntheticEvent.kvmTag)
        try expect(router.route(injection, type: .keyDown) === injection, "Injected events remain untouched")
        try expect(router.samples()?.isEmpty == true, "A tag alone cannot manufacture receiver history")
        let localEvent = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)!
        SyntheticEvent.mark(localEvent)
        _ = router.route(localEvent, type: .keyDown)
        guard let local = router.samples()?.first else { throw TestFailure(message: "Local synthesis was not observed") }
        try expect(local.decision == .marked && InputOrigin.classify(local.source, keyboard: true,
                   sharing: false, acceleration: nil) == .local, "Local synthesis remains independently observable")
        settings.gestures = true
        settings.excludedFrontmostApp = false
        settings.gestureActions = try GestureDocument(text: #"[{"gesture":"R","name":"Quiet","media":"MUTE"}]"#,
                                                       keyMap: map).compiled
        apply()
        let rightDown = CGEvent(mouseEventSource: nil, mouseType: .rightMouseDown, mouseCursorPosition: .zero, mouseButton: .right)!
        rightDown.flags = []
        let rightUp = CGEvent(mouseEventSource: nil, mouseType: .rightMouseUp, mouseCursorPosition: CGPoint(x: 200, y: 0),
                              mouseButton: .right)!
        try expect(router.route(rightDown, type: .rightMouseDown) == nil && router.route(rightUp, type: .rightMouseUp) == nil
                   && router.samples()?.last?.decision == .gesture("→", "#1 Quiet → MUTE"), "Gesture outcome after recognition")
        let cancelled = MouseRecording(id: 99)
        var late = 0
        cancelled.completion = { _, _ in late += 1 }
        cancelled.invalidate()
        cancelled.finish(17)
        try expect(cancelled.finished && late == 0, "A cancelled session cannot publish a late capture")
        let session = MouseRecording(id: 1, now: 0)
        settings.mouseRecording = session
        apply()
        _ = key("a", true)
        try expect(session.finished, "Expired native recording cancels before routing")
        _ = key("a", false)
        settings.shortcutSession = InputRouter.ShortcutRecording()
        let conflict = MouseRecording(id: 2)
        settings.mouseRecording = conflict
        apply()
        try expect(conflict.finished, "Keyboard recording and button recording are mutually exclusive")
        print("PASS mouse owners, side modifiers, raw input decisions, source evidence, bounded privacy and recording")
    }
}

private extension KeyArcTests {
    static func wheelGrouping() throws {
        func wheel(_ app: String, _ decision: InputDecision = .pass, marked: Bool = false) -> InputSample {
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 1, wheel2: 0, wheel3: 0)!
            event.flags = []
            if marked { SyntheticEvent.mark(event) }
            var row = InputSample(event, type: .scrollWheel, app: app)!
            row.decision = decision
            return row
        }
        var buffer = InspectionBuffer()
        buffer.reset(active: true)
        let first = wheel("One")
        buffer.append(first)
        buffer.append(first)
        let pair = buffer.drain()[0]
        try expect(pair.count == 2, "Same wheel group counts together")
        for other in [wheel("Two"), wheel("One", .reversed), wheel("One", marked: true)] {
            buffer.append(first)
            buffer.append(other)
            var row = buffer.drain()[0]
            try expect(row.count == 1 && row.app == other.app && row.source == other.source && row.decision == other.decision,
                       "App, origin and decision delimit wheel groups inside a batch")
            row = other
            row.combineWheel(after: pair)
            try expect(row.count == 1, "The same group rules apply across ticks")
            buffer.append(other)
            buffer.append(first)
            buffer.append(first)
            row = buffer.drain()[0]
            row.combineWheel(after: pair)
            try expect(row.count == 2, "A change and return within one tick does not merge older counts")
        }
        var same = first
        same.combineWheel(after: pair)
        try expect(same.count == 3, "Same group continues across ticks")
        print("PASS wheel counts split by app, origin and routing decision inside and across ticks")
    }
}
