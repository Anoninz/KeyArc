import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import ServiceManagement
import UniformTypeIdentifiers

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum ConfigurationKind: String { case rules, gestures, mouseRules = "mouse-rules" }

    private enum RemappingState: String {
        case rules, paused, permission, listener, active

        var title: String {
            switch self {
            case .rules: return "规则未就绪"
            case .paused: return "改键已暂停"
            case .permission: return "需要授权"
            case .listener: return "监听未启动"
            case .active: return "改键已启用"
            }
        }
    }

    private let preferences = UserDefaults.standard
    private let inputRouter = InputRouter()
    private let build = AppBuild.current
    private var localInstanceLock: KVMIPC.InstanceLock?
    private lazy var kvm: KVMController? = build.deviceSharing ? KVMController(router: inputRouter) { [weak self] enabled in
        guard let self else { return }
        self.sharingEnabled = enabled
        self.updateSharingMenu()
        self.refreshListeners(retry: true)
    } : nil
    private var sharingEnabled = false
    private var sharingState: [String: Any] = [:]
    private lazy var sharingMenuItem = item("", action: #selector(runSharingMenuAction(_:)))
    private var sharingActions: [NSMenuItem] = []
    private var toggleItems: [NSMenuItem] {
        [mouseButtonsItem, reverseScrollItem, mouseGesturesItem, keyboardItem, inspectorItem] + (build.deviceSharing ? [sharingMenuItem] : []) + [loginItem]
    }
    private var inputObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private enum MouseFeature: String {
        case buttons = "mouseButtonRemapEnabled"
        case scroll = "reverseMouseScroll"
        case gestures = "mouseGesturesEnabled"
    }
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let statusMenu = NSMenu()
    private lazy var mouseButtonsItem = item("", action: #selector(toggleMouseFeature))
    private lazy var inspectorItem = item("", action: #selector(toggleInspector))
    private var inspector: InputInspector?
    private var inactiveSources = Set<String>()
    private var mouseSession: MouseRecording?
    private var mouseTimeout: Timer?
    private var lastMouseID = 0
    private var mouseButtonState: RemappingState = .paused
    private lazy var keyboardItem = item("", action: #selector(toggleKeyboard))
    private lazy var reverseScrollItem = item("", action: #selector(toggleMouseFeature))
    private lazy var mouseGesturesItem = item("", action: #selector(toggleMouseFeature))
    private lazy var loginItem = item("", action: #selector(toggleLogin))
    private lazy var settingsItem = item("", action: #selector(showSettings), key: ",")
    private lazy var updateItem = item("", action: #selector(showUpdateOffer))
    private lazy var quitItem = item("", action: #selector(quit), key: "q")
    private var menuBarIconState: (keyboard: Bool, mouse: Bool)?
    private var shortcutMenuItems: [NSMenuItem] = []
    private var excludedAppCache: [String: AppIdentity] = [:]
    private lazy var appIcon = Self.iconURL(NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
    private lazy var notices = ["THIRD-PARTY-NOTICES", "Rust-THIRD-PARTY-NOTICES"]
        .compactMap { name in
            Bundle.main.url(forResource: name, withExtension: "txt")
                .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        }
        .joined(separator: "\n\n")
    private var editor: EditorWindow?
    private var runningApps = RunningApps()
    private var activationObserver: NSObjectProtocol?
    private var shortcutSession: InputRouter.ShortcutRecording? {
        didSet { oldValue?.cancel() }
    }
    private var recordingTimeout: Timer?
    private var editorPage: EditorPage = .settings
    private var permissionGuide: PermissionGuide?
    private var store: RuleStore!
    private var rules: RuleSnapshot!
    private var gestures = GestureSnapshot()
    private var mouseRules = MouseRuleSnapshot()
    private var pendingFolder: URL?
    private var isChoosingFolder = false
    private var folderError = ""
    private var remappingState: RemappingState = .rules
    private var mouseScrollState: RemappingState = .paused
    private var systemNaturalScroll: Bool?
    private var mouseGestureState: RemappingState = .paused
    private var permissionGranted = false
    private var authorizationRequested = false
    private weak var editorVisibleBeforeAuthorization: EditorWindow?
    private var statusTimer: Timer?
    private var stateSerial = 0
    private static let updateInterval: TimeInterval = 24 * 60 * 60
    private var updateTimer: Timer?
    private var isDevelopmentBuild: Bool {
        let channel = build.info["channel"] as? String
        return channel == "dev" || channel == "ci"
    }
    private lazy var updateStatus = isDevelopmentBuild ? "已关闭自动更新，仅手动检查正式版。" : "每天自动检查新版。"
    private var checkingForUpdate = false
    private var updatePackage: UpdatePackage?
    private var presentingUpdateOffer = false
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
    private var wantsRemapping: Bool { preferences.bool(forKey: "remappingEnabled") }
    private var wantsMouseScrollReversal: Bool { preferences.bool(forKey: MouseFeature.scroll.rawValue) }
    private var wantsMouseButtonRemap: Bool { preferences.bool(forKey: "mouseButtonRemapEnabled") }
    private var wantsMouseGestures: Bool { preferences.bool(forKey: MouseFeature.gestures.rawValue) }
    private var showsGestureOverlay: Bool { preferences.object(forKey: "showGestureOverlay") as? Bool ?? true }
    private var listenerFailed: Bool { [remappingState, mouseScrollState, mouseGestureState, mouseButtonState].contains(.listener) }
    private var hasRequestedListener: Bool { (rules.hasRules && wantsRemapping) || wantsMouseScrollReversal || wantsMouseGestures
        || (mouseRules.hasRules && wantsMouseButtonRemap) || inspector?.needsListener == true || mouseSession != nil }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if let kvm {
            if kvm.claimInstance() == .duplicate { NSApp.terminate(nil); return }
        } else {
            do {
                localInstanceLock = try KVMIPC.InstanceLock()
            } catch KVMIPC.Failure.duplicate {
                NSApp.terminate(nil)
                return
            } catch {
                NSLog("KeyArc: could not acquire instance lock (%@).", String(describing: error))
            }
        }
        AppPreferences.migrateLegacyDefaults(into: preferences)
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = launchEvent?.eventID == kAEOpenApplication
            && launchEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        let location = initialRulesLocation()
        rules = RuleSnapshot(url: location.url, keyMap: KeyMap.current())
        store = RuleStore(snapshot: rules)
        gestures = store.gestures.snapshot
        store.onChange = { [weak self] rules, gestures, mouseRules in
            guard let self else { return }
            self.rules = rules
            if rules.document != nil && self.preferences.string(forKey: "rulesFilePath")?.isEmpty != false {
                self.saveRulesPath()
            }
            if self.gestures.url != gestures.url { self.inputRouter.cancelGesture() }
            self.gestures = gestures
            self.mouseRules = mouseRules
            self.refreshListeners()
            self.publishState()
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(layoutChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(naturalScrollChanged),
            name: SystemNaturalScroll.changeNotification, object: nil, suspensionBehavior: .deliverImmediately
        )
        inputRouter.drained = { [weak self] in
            DispatchQueue.main.async { self?.refreshListeners(checkNaturalScroll: false) }
        }
        inputRouter.receiverReleaseChanged = inputRouter.drained
        inputRouter.interrupted = { [weak self] in
            DispatchQueue.main.async {
                if self?.inspector?.enabled == true { self?.inspector?.suspend() }
            }
        }
        for name in ["com.apple.screenIsLocked", "com.apple.screenIsUnlocked"] {
            DistributedNotificationCenter.default().addObserver(
                self, selector: #selector(lockChanged(_:)), name: Notification.Name(name),
                object: nil, suspensionBehavior: .deliverImmediately)
        }
        let workspace = NSWorkspace.shared
        if let frontmost = workspace.frontmostApplication {
            runningApps.recordActivation(of: Self.runningAppCandidate(frontmost))
        }
        activationObserver = workspace.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: workspace, queue: .main
        ) { [weak self] notification in
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            self?.kvm?.frontmostChanged(app)
            self?.runningApps.recordActivation(of: Self.runningAppCandidate(app))
            self?.inputRouter.cancelGesture(frontmostChanged: true)
            self?.refreshListeners(checkNaturalScroll: false)
        }

        for (name, active, source) in [
            (NSWorkspace.willSleepNotification, false, "sleep"),
            (NSWorkspace.didWakeNotification, true, "sleep"),
            (NSWorkspace.screensDidSleepNotification, false, "screenSleep"),
            (NSWorkspace.screensDidWakeNotification, true, "screenSleep"),
            (NSWorkspace.sessionDidResignActiveNotification, false, "inactiveSession"),
            (NSWorkspace.sessionDidBecomeActiveNotification, true, "inactiveSession"),
        ] {
            let center = workspace.notificationCenter
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                guard let self else { return }
                self.setSession(active, source: source)
                if active { self.refreshListeners(retry: true) }
            }
            inputObservers.append((center, token))
        }
        let center = NotificationCenter.default
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if self?.editor?.window?.isKeyWindow != true { self?.finishMouse() }
                guard self?.shortcutSession != nil else { return }
                if self?.editor?.window?.isKeyWindow != true { self?.shortcutSession = nil }
                self?.refreshListeners(checkNaturalScroll: false)
            }
            inputObservers.append((center, token))
        }
        kvm?.onViewState = { [weak self] state in
            guard let self else { return }
            let previousPair = (self.sharingState["pendingPair"] as? [String: Any])?["id"] as? String
            self.sharingState = state
            if !self.localControl { self.finishMouse() }
            if let prompt = state["pendingPair"] as? [String: Any], prompt["incoming"] as? Bool == true,
               prompt["id"] as? String != previousPair,
               self.editor?.window?.isVisible == true, self.editorPage != .sharing {
                self.setEditorPage(.sharing)
            }
            self.updateSharingMenu()
            if self.editor?.window?.isVisible == true { self.editor?.updateState(self.editorState()) }
        }
        kvm?.showPairInEditor = { [weak self] in self?.editor?.window?.isVisible == true }
        kvm?.start()
        for toggle in toggleItems { toggle.view = MenuToggleRow(toggle) }

        statusMenu.delegate = self
        statusMenu.autoenablesItems = false
        reverseScrollItem.representedObject = MouseFeature.scroll.rawValue
        mouseGesturesItem.representedObject = MouseFeature.gestures.rawValue
        mouseButtonsItem.representedObject = MouseFeature.buttons.rawValue
        var items = [mouseButtonsItem, reverseScrollItem, mouseGesturesItem, .separator(), keyboardItem, inspectorItem, .separator()]
        if build.deviceSharing { items += [sharingMenuItem, .separator()] }
        items += [loginItem, settingsItem, updateItem, quitItem]
        items.forEach(statusMenu.addItem)

        // The app menu supplies the same shortcuts while the settings window has focus.
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        let appMenu = NSMenu()
        shortcutMenuItems = [item("", action: #selector(showSettings), key: ","),
                             item("", action: #selector(quit), key: "q")]
        shortcutMenuItems.forEach(appMenu.addItem)
        appMenuItem.submenu = appMenu
        mainMenu.addItem(appMenuItem)
        NSApp.mainMenu = mainMenu

        if let button = statusItem.button {
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(handleStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem.isVisible = preferences.object(forKey: "showInMenuBar") as? Bool ?? true

        refreshListeners()
        publishState()
        store.start(creatingDefault: location.creatingDefault)
        if !launchedAtLogin {
            showDefaultEditor()
        }
        startUpdateChecks()
    }

    static func makeMenuBarIcon(keyboardActive: Bool, mouseActive: Bool) -> NSImage {
        // Matches Resources/MenuBarIcon.svg: hero keycap with ↓→ gesture + lower-left mouse.
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setStrokeColor(CGColor(gray: 0, alpha: 1))
            context.setLineWidth(1.35)
            context.setLineCap(.round)
            context.setLineJoin(.round)

            context.saveGState()
            context.setAlpha(keyboardActive ? 1 : 0.34)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setAlpha(1)
            // Hero keycap frame with clean knockout around the lower-left mouse.
            context.move(to: CGPoint(x: 5.2, y: 5.7))
            context.addLine(to: CGPoint(x: 5.2, y: 3.9))
            context.addArc(tangent1End: CGPoint(x: 5.2, y: 1.85), tangent2End: CGPoint(x: 7.25, y: 1.85), radius: 2.05)
            context.addLine(to: CGPoint(x: 14.35, y: 1.85))
            context.addArc(tangent1End: CGPoint(x: 16.4, y: 1.85), tangent2End: CGPoint(x: 16.4, y: 3.9), radius: 2.05)
            context.addLine(to: CGPoint(x: 16.4, y: 11.45))
            context.addArc(tangent1End: CGPoint(x: 16.4, y: 13.5), tangent2End: CGPoint(x: 14.35, y: 13.5), radius: 2.05)
            context.addLine(to: CGPoint(x: 9.55, y: 13.5))
            context.strokePath()

            // ↓→ gesture arrow inside the keycap.
            context.move(to: CGPoint(x: 9.6, y: 4.8))
            context.addLine(to: CGPoint(x: 9.6, y: 8.0))
            context.addArc(tangent1End: CGPoint(x: 9.6, y: 9.4), tangent2End: CGPoint(x: 11.0, y: 9.4), radius: 1.4)
            context.addLine(to: CGPoint(x: 13.8, y: 9.4))
            context.move(to: CGPoint(x: 12.4, y: 7.9))
            context.addLine(to: CGPoint(x: 14.0, y: 9.4))
            context.addLine(to: CGPoint(x: 12.4, y: 10.9))
            context.strokePath()
            context.endTransparencyLayer()
            context.restoreGState()

            // Foreground mini mouse at lower-left.
            context.saveGState()
            context.setAlpha(mouseActive ? 1 : 0.34)
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setAlpha(1)
            let mouse = CGRect(x: 1.6, y: 7.8, width: 5.8, height: 8.4)
            context.addPath(CGPath(roundedRect: mouse, cornerWidth: 2.9, cornerHeight: 2.9, transform: nil))
            context.move(to: CGPoint(x: 4.5, y: 8.0))
            context.addLine(to: CGPoint(x: 4.5, y: 10.8))
            context.strokePath()
            context.endTransparencyLayer()
            context.restoreGState()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func initialRulesLocation() -> (url: URL, creatingDefault: Bool) {
        let saved = preferences.string(forKey: "rulesFilePath")
        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        var legacyURL: URL?
        if saved?.isEmpty != false && !preferences.bool(forKey: "didMigrateRulesPath") {
            preferences.set(true, forKey: "didMigrateRulesPath")
            if preferences.bool(forKey: "hasOpenedEditor") {
                let folder = home.appendingPathComponent("Documents/dotfiles")
                legacyURL = ["hammerspoon2/rules.json", "keyremap/rules.json"]
                    .map { folder.appendingPathComponent($0) }.first { files.fileExists(atPath: $0.path) }
            }
        }
        let selected = RulesLocation.url(savedPath: saved, legacyURL: legacyURL, home: home)
        return (selected, saved?.isEmpty != false && selected == RulesLocation.defaultURL(in: home))
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard !terminating, kvm?.consumeCaptureReopen() != true else { return false }
        showDefaultEditor()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // The router schedules media releases on the main queue. Let those
        // releases finish before AppKit terminates the event loop.
        terminating = true
        editor?.prepareToTerminate()
        inspector?.close()
        finishMouse()
        kvm?.emergencyReturn()
        // Settle receiver outputs while the tap still publishes local owners.
        kvm?.stop()
        inputRouter.stop(canPost: permissionGranted)
        DispatchQueue.main.async { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusTimer?.invalidate()
        updateTimer?.invalidate()
        if !terminating {
            kvm?.stop()
            inputRouter.stop(canPost: permissionGranted)
        }
        for (center, observer) in inputObservers { center.removeObserver(observer) }
        inputObservers.removeAll()
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateSharingMenu()
        refreshListeners()
        publishState()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard store != nil else { return }
        kvm?.returnLateActivation()
        refreshListeners()
        publishState()
    }

    func applicationDidChangeScreenParameters(_ notification: Notification) {
        inspector?.relocate()
        kvm?.screenParametersChanged()
    }

    @objc private func layoutChanged(_ notification: Notification) {
        store.reloadLayout()
    }

    @objc private func naturalScrollChanged(_ notification: Notification) {
        refreshListeners()
    }

    @objc private func showSettings() { showEditor(on: .settings) }

    @objc private func handleStatusItemClick(_ button: NSStatusBarButton) {
        let event = NSApp.currentEvent
        if MenuBarStatus.opensMenu(for: event?.type, modifiers: event?.modifierFlags ?? []) {
            // A permanently attached NSStatusItem menu would intercept the primary click.
            button.highlight(true)
            defer { button.highlight(false) }
            let bottom = button.isFlipped ? button.bounds.maxY : button.bounds.minY
            statusMenu.popUp(positioning: nil, at: NSPoint(x: button.bounds.minX, y: bottom), in: button)
        } else {
            showDefaultEditor()
        }
    }

    private func showDefaultEditor() {
        if editor != nil {
            showEditor(on: editorPage)
        } else if rules.url != nil, permissionGranted,
                  let page = EditorPage(rawValue: preferences.string(forKey: "editorPage") ?? "") {
            showEditor(on: page)
        } else {
            showSettings()
        }
    }

    private func setEditorPage(_ page: EditorPage) {
        if page != .mouse { finishMouse() }
        editorPage = build.resolve(page)
        preferences.set(editorPage.rawValue, forKey: "editorPage")
    }

    private func showEditor(on page: EditorPage) {
        editor?.cancelPendingClose()
        setEditorPage(page)
        if editor == nil {
            guard let asset = Bundle.main.url(forResource: "rules-editor", withExtension: "html") else {
                showAlert("找不到改键窗口。")
                return
            }
            let window = EditorWindow(asset: asset) { [weak self] body, reply in
                guard let self else {
                    reply(nil, L("规则窗口已关闭。"))
                    return
                }
                self.handleEditorRequest(body, reply: reply)
            }
            window.onDocumentEnd = { [weak self] in self?.resetRecording() }
            window.onClose = { [weak self] in
                self?.kvm?.setCaptureEditor(nil)
                self?.editorVisibleBeforeAuthorization = nil
                self?.resetRecording()
                self?.editor = nil
                self?.refreshListeners()
            }
            editor = window
        }
        kvm?.setCaptureEditor(editor?.window) { [weak self] in
            guard let self else { return }
            self.editor?.updateState(self.editorState())
        }
        preferences.set(true, forKey: "hasOpenedEditor")
        refreshListeners()
        editor?.updateState(editorState())
        NSApp.activate(ignoringOtherApps: true)
        if let window = editor?.window, window.isMiniaturized { window.deminiaturize(nil) }
        editor?.showWindow(nil)
        editor?.window?.makeKeyAndOrderFront(nil)
    }

    private func chooseFolder() {
        guard !isChoosingFolder else { return }
        showSettings()
        guard let window = editor?.window else { return }
        isChoosingFolder = true
        folderError = ""
        publishState()
        let panel = NSOpenPanel()
        panel.message = L("选择一个保存规则的文件夹。放在 iCloud Drive 里的文件夹可以在多台 Mac 上使用。")
        panel.prompt = L("选择文件夹")
        panel.directoryURL = pendingFolder ?? rules.url?.deletingLastPathComponent()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self else { return }
            guard response == .OK, let folder = panel.url else {
                self.isChoosingFolder = false
                self.publishState()
                return
            }
            self.selectFolder(folder)
        }
    }

    private func selectFolder(_ folder: URL) {
        pendingFolder = nil
        store.selectFolder(folder) { [weak self] result in
            guard let self else { return }
            self.isChoosingFolder = false
            switch result {
            case .success(.opened): self.saveRulesPath()
            case .success(.newFile):
                self.pendingFolder = folder
                self.editorPage = .settings
            case .failure(let error): self.folderError = error.localizedDescription
            }
            self.publishState()
        }
    }

    private func saveRulesPath() {
        if let path = rules.url?.path { preferences.set(path, forKey: "rulesFilePath") }
    }

    private func updateSharingMenu() {
        guard build.deviceSharing else { return }
        sharingMenuItem.title = L("启用设备共享")
        sharingMenuItem.state = sharingEnabled ? .on : .off
        sharingMenuItem.representedObject = ["action": sharingEnabled ? "kvm.disable" : "kvm.enable"]
        (sharingMenuItem.view as? MenuToggleRow)?.refresh()
        guard let menu = sharingMenuItem.menu else { return }
        var rows: [(String, [String: String], Bool, Bool)] = []
        let active = sharingState["activeDeviceId"] as? String
        if sharingEnabled, let action = SharingMenu.returnLabel(sharingState) {
            rows.append((L(action), ["action": "kvm.return"], true, false))
        }
        if let reason = sharingState["retryReason"] as? String, sharingEnabled {
            let hint = L(SharingMenu.retryHint(reason))
            rows.append((L("上次切换失败 · {0}").replacingOccurrences(of: "{0}", with: hint), [:], false, false))
        }
        for target in SharingMenu.targets(sharingState, enabled: sharingEnabled) {
            let retry = sharingState["retryTarget"] as? String == target.id
            rows.append((L(retry ? "重试切到 {0}" : "切到 {0}").replacingOccurrences(of: "{0}", with: target.name),
                         ["action": "kvm.switch", "target": target.id], target.ready, active == target.id))
        }
        while sharingActions.count > rows.count { menu.removeItem(sharingActions.removeLast()) }
        for (index, row) in rows.enumerated() {
            if index == sharingActions.count {
                let action = item(row.0, action: #selector(runSharingMenuAction(_:)))
                menu.insertItem(action, at: menu.index(of: sharingMenuItem) + index + 1)
                sharingActions.append(action)
            }
            let action = sharingActions[index]
            action.title = row.0
            action.representedObject = row.1
            action.isEnabled = row.2
            action.state = row.3 ? .on : .off
        }
    }

    @objc private func runSharingMenuAction(_ sender: NSMenuItem) {
        guard let kvm, let request = sender.representedObject as? [String: Any] else { return }
        kvm.editorRequest(request, source: "menu") { [weak self] error in
            guard let error else { return }
            if request["action"] as? String == "kvm.switch" {
                // The controller publishes the reason and retry target before replying.
                // A modal alert would steal focus from the user or a still-active peer.
                self?.updateSharingMenu()
            } else {
                self?.showAlert(error)
            }
        }
    }

    private func handleEditorRequest(_ body: [String: Any], reply: @escaping EditorWindow.Reply) {
        let action = body["action"] as? String ?? ""
        if action.hasPrefix("kvm."), kvm == nil {
            reply(nil, L("无法识别此操作。"))
            return
        }
        if action == "kvm.openDisplays" {
            if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension"), NSWorkspace.shared.open(url) {
                reply(editorState(), nil)
            } else { reply(nil, L("无法打开显示器设置")) }
            return
        }
        let recheck = ["authorize", "recheck", "kvm.recheck"].contains(action)
        if recheck || KVMController.editorActions.contains(action) {
            if recheck {
                if action == "authorize" { requestInputPermission() }
                refreshListeners(retry: true)
                publishState()
            }
            guard let kvm else { reply(editorState(), nil); return }
            kvm.editorRequest(recheck ? ["action": "kvm.recheck"] : body) { [weak self] error in
                if let error { reply(nil, L(error)) }
                else { reply(self?.editorState(), nil) }
            }
            return
        }
        switch action {
        case "setInputInspector":
            guard let enabled = body["enabled"] as? Bool else { reply(nil, L("无法识别此操作。")); return }
            setInspector(enabled)
        case "startMouseSourceRecording":
            guard let id = body["sessionId"] as? Int, id > lastMouseID, canRecordMouse else {
                if !hasInputPermission() { requestInputPermission() }
                reply(nil, L("无法开始录制，请重试。"))
                return
            }
            guard beginMouse(id) else { reply(nil, L("监听未启动")); return }
            reply(nil, nil)
            return
        case "cancelMouseSourceRecording":
            if let id = body["sessionId"] as? Int, mouseSession?.id == id { finishMouse() }
            reply(nil, nil)
            return
        case "setShortcutRecording":
            guard let enabled = body["enabled"] as? Bool else {
                reply(nil, L("无法读取快捷键录制状态。"))
                return
            }
            if enabled && kvm != nil {
                guard NSApp.isActive, editor?.window?.isKeyWindow == true, localControl else {
                    reply(nil, L("无法开始录制，请重试。"))
                    return
                }
            }
            recordingTimeout?.invalidate()
            if enabled { finishMouse() }
            shortcutSession = enabled ? InputRouter.ShortcutRecording() : nil
            let session = shortcutSession
            let applied = refreshListeners(checkNaturalScroll: false)
            if let session {
                guard session.confirm(applied) else {
                    if shortcutSession === session {
                        shortcutSession = nil
                        kvm?.setShortcutRecording(false)
                    }
                    reply(nil, L("无法开始录制，请重试。"))
                    return
                }
                if editorPage == .sharing {
                    recordingTimeout = Timer.scheduledTimer(withTimeInterval: 35, repeats: false) { [weak self, weak session] _ in
                        guard let self, let session, self.shortcutSession === session else { return }
                        self.shortcutSession = nil
                        self.refreshListeners(checkNaturalScroll: false)
                    }
                }
            }
            reply(nil, nil)
            return
        case "state":
            refreshListeners()
        case "setLanguage":
            guard let value = body["language"] as? String, let choice = AppLanguage(rawValue: value) else {
                reply(nil, L("无法识别此语言。"))
                return
            }
            preferences.set(choice.rawValue, forKey: "appLanguage")
            inspector?.refreshLanguage()
            permissionGuide?.refreshLanguage()
            publishState()
        case "listRunningApps":
            reply(runningAppItems(), nil)
            return
        case "showConfiguration", "resetConfiguration":
            do {
                guard let file = body["file"] as? String, let kind = ConfigurationKind(rawValue: file),
                      let path = body["path"] as? String else {
                    throw RuleError("找不到要处理的配置文件。")
                }
                let selected: URL?
                switch kind {
                case .rules: selected = rules.url
                case .gestures: selected = gestures.url
                case .mouseRules: selected = mouseRules.url
                }
                let url = try ConfigurationFile.selectedURL(selected, matching: path)
                if action == "showConfiguration" {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    let finish: (Result<Void, Error>) -> Void = { [weak self] result in
                        switch result {
                        case .success: reply(self?.editorState(), nil)
                        case .failure(let error): reply(nil, L(error.localizedDescription))
                        }
                    }
                    switch kind {
                    case .rules: store.reset(path: path, completion: finish)
                    case .gestures: store.gestures.reset(path: path, completion: finish)
                    case .mouseRules: store.mouseRules.reset(path: path, completion: finish)
                    }
                    return
                }
            } catch {
                reply(nil, L(error.localizedDescription))
                return
            }
        case "reload":
            store.reload { [weak self] in reply(self?.editorState(), nil) }
            return
        case "save", "delete", "setRuleEnabled", "saveGesture", "deleteGesture", "setGestureEnabled",
             "importGestures", "addExcludedApp", "removeExcludedApp", "saveMouseRule", "deleteMouseRule",
             "setMouseRuleEnabled":
            let finish: (Result<Void, Error>) -> Void = { [weak self] result in
                switch result {
                case .success: reply(self?.editorState(), nil)
                case .failure(let error): reply(nil, L(error.localizedDescription))
                }
            }
            do {
                let revision = try Self.decodeRevision(body)
                switch action {
                case "setRuleEnabled":
                    store.update(try Self.decodeEnabled(body), at: revision, completion: finish)
                case "setGestureEnabled":
                    store.gestures.update(try Self.decodeEnabled(body), at: revision, completion: finish)
                case "setMouseRuleEnabled":
                    store.mouseRules.update(try Self.decodeEnabled(body), at: revision, completion: finish)
                case "saveMouseRule", "deleteMouseRule":
                    let change = try Self.decodeEdit(body, deleting: action == "deleteMouseRule", draftKey: "mouseRule") { draft in
                        let data = try JSONSerialization.data(withJSONObject: draft)
                        guard var rule = try? JSONDecoder().decode(MouseRuleDraft.self, from: data) else {
                            throw RuleError("无法读取鼠标按键规则，字段类型须正确。")
                        }
                        let name = rule.name?.trimmingCharacters(in: .whitespacesAndNewlines)
                        rule.name = name?.isEmpty == false ? name : nil
                        return rule
                    }
                    store.mouseRules.update(change, at: revision, completion: finish)
                case "save", "delete":
                    let change = try Self.decodeEdit(body, deleting: action == "delete", draftKey: "rule") { draft in
                        guard let source = draft["from"] as? String,
                              let allowExtra = draft["allowExtraModifiers"] as? Bool else {
                            throw RuleError("请选择原按键。")
                        }
                        return RuleDraft(source: source, output: try Self.decodeOutput(draft), allowExtraModifiers: allowExtra,
                                         name: draft["name"] as? String, enabled: draft["enabled"] as? Bool ?? true)
                    }
                    store.update(change, at: revision, completion: finish)
                case "importGestures":
                    guard let example = Bundle.main.url(forResource: "example-gestures", withExtension: "json") else {
                        throw RuleError("找不到示例手势。")
                    }
                    store.gestures.importExamples(from: example, at: revision, completion: finish)
                case "addExcludedApp":
                    guard let bundleID = body["bundleId"] as? String else {
                        throw RuleError("请输入应用的 Bundle ID。")
                    }
                    if body["manual"] as? Bool == true {
                        store.gestures.setManualExclusion(bundleID, excluded: true, at: revision, completion: finish)
                    } else {
                        store.gestures.addExcludedApp(bundleID, at: revision, completion: finish)
                    }
                case "removeExcludedApp":
                    guard let bundleID = body["bundleId"] as? String else {
                        throw RuleError("找不到要移除的应用。")
                    }
                    if body["manual"] as? Bool == true {
                        store.gestures.setManualExclusion(bundleID, excluded: false, at: revision, completion: finish)
                    } else {
                        store.gestures.removeExcludedApp(bundleID, at: revision, completion: finish)
                    }
                default:
                    let change = try Self.decodeEdit(body, deleting: action == "deleteGesture", draftKey: "gestureRule") { draft in
                        guard let gesture = draft["gesture"] as? String, let name = draft["name"] as? String,
                              let enabled = draft["enabled"] as? Bool else {
                            throw RuleError("无法读取手势设置。")
                        }
                        let output = try Self.decodeOutput(draft)
                        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        return GestureDraft(gesture: gesture, to: output.keyText, media: output.mediaName,
                                            name: title.isEmpty ? nil : title, enabled: enabled ? nil : false)
                    }
                    store.gestures.update(change, at: revision, completion: finish)
                }
            } catch {
                reply(nil, L(error.localizedDescription))
            }
            return
        case "navigate":
            guard let name = body["page"] as? String, let page = EditorPage(rawValue: name) else {
                reply(nil, L("找不到这个设置页面。"))
                return
            }
            setEditorPage(page)
        case "setMenuBarVisible":
            guard let visible = body["enabled"] as? Bool else {
                reply(nil, L("无法读取菜单栏开关。"))
                return
            }
            preferences.set(visible, forKey: "showInMenuBar")
            statusItem.isVisible = visible
        case "setMouseButtonRemap":
            guard let enabled = body["enabled"] as? Bool else {
                reply(nil, L("无法读取鼠标功能开关。"))
                return
            }
            setMouseFeature(.buttons, enabled: enabled)
        case "setReverseMouseScroll", "setMouseGestures", "setGestureOverlay":
            guard let enabled = body["enabled"] as? Bool else {
                reply(nil, L("无法读取鼠标功能开关。"))
                return
            }
            switch action {
            case "setReverseMouseScroll": setMouseFeature(.scroll, enabled: enabled)
            case "setMouseGestures": setMouseFeature(.gestures, enabled: enabled)
            default:
                preferences.set(enabled, forKey: "showGestureOverlay")
            }
        case "setLoginEnabled":
            guard let enabled = body["enabled"] as? Bool else {
                reply(nil, L("无法读取登录启动开关。"))
                return
            }
            do {
                try setLoginEnabled(enabled)
            } catch {
                publishState()
                reply(nil, L(error.localizedDescription))
                return
            }
        case "openLoginSettings":
            SMAppService.openSystemSettingsLoginItems()
        case "checkForUpdates":
            checkForUpdates(confirmed: body["confirmed"] as? Bool == true)
        case "openUpdatePackage":
            showUpdateOffer()
        case "openRepository":
            guard NSWorkspace.shared.open(UpdatePackage.repository) else {
                reply(nil, L("无法打开 GitHub 项目。"))
                return
            }
        case "openReleases":
            guard NSWorkspace.shared.open(UpdatePackage.releases) else {
                reply(nil, L("无法打开 GitHub 发布页。"))
                return
            }
        case "chooseFolder":
            chooseFolder()
        case "cancelNewFile":
            if !isChoosingFolder { pendingFolder = nil }
        case "createEmpty", "createExample":
            guard let folder = pendingFolder, !isChoosingFolder else {
                reply(nil, L("请先选择规则文件夹。"))
                return
            }
            let example = Bundle.main.url(forResource: "example-rules", withExtension: "json")
            let useExample = body["action"] as? String == "createExample"
            guard !useExample || example != nil else {
                reply(nil, L("找不到示例规则。"))
                return
            }
            isChoosingFolder = true
            folderError = ""
            publishState()
            store.create(in: folder, example: useExample ? example : nil) { [weak self] result in
                guard let self else {
                    reply(nil, L("规则窗口已关闭。"))
                    return
                }
                self.isChoosingFolder = false
                switch result {
                case .success:
                    self.pendingFolder = nil
                    self.saveRulesPath()
                case .failure(let error): self.folderError = error.localizedDescription
                }
                self.publishState()
                reply(self.editorState(), nil)
            }
            return
        case "openSettings":
            let settings = URL(fileURLWithPath: "/System/Applications/System Settings.app")
            guard NSWorkspace.shared.open(settings) else {
                reply(nil, L("无法打开系统设置。"))
                return
            }
        case "openKeyboardSettings":
            let keyboard = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
            guard NSWorkspace.shared.open(keyboard) else {
                reply(nil, L("无法打开系统键盘设置。"))
                return
            }
        case "enable", "pause", "check":
            runRemappingAction(action)
        default:
            reply(nil, L("无法识别此操作。"))
            return
        }
        reply(editorState(), nil)
    }

    private static func decodeRevision(_ body: [String: Any]) throws -> DocumentRevision {
        guard let path = body["path"] as? String, let text = body["revision"] as? String else {
            throw ConfigurationFileIssue.changed
        }
        return DocumentRevision(path: path, text: text)
    }

    private static func decodeEdit<Draft>(
        _ body: [String: Any], deleting: Bool, draftKey: String, decodeDraft: ([String: Any]) throws -> Draft
    ) throws -> EntryChange<Draft> {
        let index: Int?
        if body["index"] is NSNull {
            index = nil
        } else if let number = body["index"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = number as? Int, value >= 0 {
            index = value
        } else {
            throw RuleError("找不到这条规则。请重新读取。")
        }
        if deleting {
            guard let index else { throw RuleError("找不到这条规则。请重新读取。") }
            return .delete(index: index)
        }
        guard let draft = body[draftKey] as? [String: Any] else { throw RuleError("无法读取规则设置。") }
        return .save(index: index, try decodeDraft(draft))
    }

    private static func decodeEnabled<Draft>(_ body: [String: Any]) throws -> EntryChange<Draft> {
        guard let number = body["index"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              let index = number as? Int, index >= 0, let enabled = body["enabled"] as? Bool else {
            throw RuleError("找不到这条规则。请重新读取。")
        }
        return .setEnabled(index: index, enabled)
    }

    private static func decodeOutput(_ draft: [String: Any]) throws -> RuleOutput {
        if draft["media"] == nil, let key = draft["to"] as? String { return .key(key) }
        if draft["to"] == nil, let media = draft["media"] as? String { return .media(media) }
        throw RuleError("请选择一个快捷键或媒体键。")
    }

    private func startUpdateChecks() {
        guard !isDevelopmentBuild else { return }
        if let saved = preferences.dictionary(forKey: "downloadedUpdate"),
           let version = saved["version"] as? String, let digest = saved["digest"] as? String {
            let package = UpdatePackage(version: version, digest: digest)
            if UpdatePackage.isNewer(version, than: appVersion), package.isValid(at: package.url) {
                updatePackage = package
                updateStatus = "新版 \(version) 已下载。"
                publishState()
            }
        }
        let lastCheck = preferences.object(forKey: "lastUpdateCheck") as? Date ?? .distantPast
        let nextCheck = max(Date(), lastCheck.addingTimeInterval(Self.updateInterval))
        let timer = Timer(fire: nextCheck, interval: Self.updateInterval, repeats: true) { [weak self] _ in
            self?.checkForUpdates()
        }
        updateTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func checkForUpdates(confirmed: Bool = false) {
        guard !isDevelopmentBuild || confirmed else { return }
        guard !checkingForUpdate, !presentingUpdateOffer else { return }
        checkingForUpdate = true
        updateStatus = isDevelopmentBuild ? "正在检查正式版…" : "正在检查和下载更新…"
        publishState()
        Task { @MainActor in
            if isDevelopmentBuild {
                do {
                    if let version = try await UpdatePackage.newerVersion(than: appVersion) {
                        updateStatus = "有新正式版 \(version)，可前往发布页下载。"
                    } else {
                        updateStatus = "没有更新的正式版。"
                    }
                } catch {
                    updateStatus = "暂时无法完成更新检查。请稍后再试。"
                }
                checkingForUpdate = false
                publishState()
                return
            }
            do {
                let previous = updatePackage
                updatePackage = try await UpdatePackage.downloadNewer(than: appVersion)
                if let package = updatePackage {
                    preferences.set(["version": package.version, "digest": package.digest], forKey: "downloadedUpdate")
                    updateStatus = "新版 \(package.version) 已下载。"
                } else {
                    preferences.removeObject(forKey: "downloadedUpdate")
                    updateStatus = "当前已是最新版本。"
                }
                if let previous, previous.version != updatePackage?.version {
                    try? FileManager.default.removeItem(at: previous.url)
                }
            } catch {
                updateStatus = "暂时无法完成更新检查。请稍后再试。"
            }
            preferences.set(Date(), forKey: "lastUpdateCheck")
            checkingForUpdate = false
            publishState()
            if let package = updatePackage,
               preferences.string(forKey: "lastOfferedUpdate") != package.version {
                showUpdateOffer()
            }
        }
    }

    @objc private func showUpdateOffer() {
        guard !checkingForUpdate, !presentingUpdateOffer, let package = updatePackage else { return }
        presentingUpdateOffer = true
        preferences.set(package.version, forKey: "lastOfferedUpdate")
        let alert = NSAlert()
        alert.messageText = L("键芒 \(package.version) 已下载")
        alert.informativeText = L("打开安装包会退出当前「键芒」。把窗口里的「键芒」拖到 Applications，点「替换」，再打开新版。")
        alert.addButton(withTitle: L("打开安装包并退出"))
        alert.addButton(withTitle: L("稍后"))
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            self?.presentingUpdateOffer = false
            if response == .alertFirstButtonReturn { self?.openUpdatePackage(package) }
        }
        if let window = editor?.window, window.isVisible, window.attachedSheet == nil {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            finish(alert.runModal())
        }
    }

    private func openUpdatePackage(_ package: UpdatePackage) {
        guard package.isValid(at: package.url), NSWorkspace.shared.open(package.url) else {
            showAlert("无法打开安装包。可以重新检查更新，或到 GitHub 发布页下载。")
            return
        }
        quit()
    }

    @objc private func toggleKeyboard() {
        switch remappingState {
        case .active: runRemappingAction("pause")
        case .permission, .paused: runRemappingAction("enable")
        case .listener: runRemappingAction("check")
        case .rules: break
        }
    }

    @objc private func toggleMouseFeature(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String, let feature = MouseFeature(rawValue: key) else { return }
        setMouseFeature(feature, enabled: !preferences.bool(forKey: key))
    }

    private func setMouseFeature(_ feature: MouseFeature, enabled: Bool) {
        preferences.set(enabled, forKey: feature.rawValue)
        if enabled { requestInputPermission() }
        refreshListeners(retry: true)
        publishState()
    }

    private func runRemappingAction(_ action: String) {
        switch action {
        case "pause": preferences.set(false, forKey: "remappingEnabled")
        case "enable":
            guard rules.hasRules else { return }
            preferences.set(true, forKey: "remappingEnabled")
            requestInputPermission()
        default: break
        }
        refreshListeners(retry: true)
        publishState()
        if action == "check" { kvm?.editorRequest(["action": "kvm.recheck"]) { _ in } }
    }

    private func requestInputPermission() {
        guard !hasInputPermission() else { return }
        authorizationRequested = true
        if editor?.window?.isVisible == true { editorVisibleBeforeAuthorization = editor }
        if #available(macOS 27.3, *) {
            _ = CGRequestPostEventAccess()
        } else {
            if permissionGuide == nil {
                permissionGuide = PermissionGuide(appURL: Bundle.main.bundleURL.standardizedFileURL) { [weak self] in
                    self?.runRemappingAction("check")
                }
            }
            permissionGuide?.present(from: editor?.window)
        }
    }

    private func hasInputPermission() -> Bool {
        KVMController.hasInputPermission()
    }

    private var refreshPending = false
    private var terminating = false

    // A running tap alone does not acknowledge a new recording session.
    @discardableResult
    private func refreshListeners(retry: Bool = false, checkNaturalScroll: Bool = true) -> InputRouter.ListenerResult? {
        guard !terminating else { return nil }
        let oldStates = [remappingState, mouseScrollState, mouseGestureState, mouseButtonState]
        let oldPermission = permissionGranted
        let oldNaturalScroll = systemNaturalScroll
        if checkNaturalScroll { systemNaturalScroll = SystemNaturalScroll.read() ?? systemNaturalScroll }
        permissionGranted = hasInputPermission()
        if permissionGranted, let visibleEditor = editorVisibleBeforeAuthorization {
            editorVisibleBeforeAuthorization = nil
            visibleEditor.restoreAfterAuthorization()
        }
        if !permissionGranted { inspector?.suspend() }
        let keyboard = rules.hasRules && wantsRemapping
        let gesturesAvailable = wantsMouseGestures
        let scrollAvailable = wantsMouseScrollReversal && inputRouter.scrollAvailable
        let buttons = mouseRules.hasRules && wantsMouseButtonRemap
        let localListener = keyboard || gesturesAvailable || scrollAvailable
            || buttons || mouseSession != nil || inspector?.needsListener == true
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontmostID = frontmost?.bundleIdentifier?.lowercased()
        let excluded = frontmostID.map { gestures.document?.excludedBundleIDs.contains($0) == true } ?? false
        var settings = InputRouter.Settings()
        settings.rules = rules.document?.compiled ?? [:]
        settings.frontmostPID = frontmost?.processIdentifier ?? 0
        settings.frontmost = frontmost?.localizedName ?? frontmostID ?? "—"
        settings.mouseRules = permissionGranted && buttons ? mouseRules.document : nil
        settings.mouseExcluded = frontmostID.map { gestures.document?.manualExcludedBundleIDs.contains($0) == true } ?? false
        settings.mouseRecording = permissionGranted ? mouseSession : nil
        settings.gestureActions = gestures.document?.compiled ?? [:]
        settings.keyboard = permissionGranted && keyboard
        settings.reverseScroll = permissionGranted && scrollAvailable
        settings.gestures = permissionGranted && gesturesAvailable
        settings.showOverlay = showsGestureOverlay
        settings.excludedFrontmostApp = excluded
        if NSApp.isActive && editor?.window?.isKeyWindow == true { settings.shortcutSession = shortcutSession }
        if !settings.recordingShortcut { kvm?.setShortcutRecording(false) }
        settings.naturalScroll = systemNaturalScroll
        kvm?.updateReceiverSettings(settings, reverse: wantsMouseScrollReversal)
        guard let result = inputRouter.refreshFromHost(settings, localListener: localListener,
                                                       sharingEnabled: sharingEnabled, permission: permissionGranted,
                                                       listenerFailed: listenerFailed, retry: retry) else {
            // Retry with freshly read state, never a retained recording request.
            if !refreshPending {
                refreshPending = true
                inputRouter.afterOwner { [weak self] in
                    self?.refreshPending = false
                    self?.refreshListeners(retry: true)
                }
            }
            if inspector?.needsListener == true && inputRouter.stalled { inspector?.suspend() }
            if mouseSession != nil && !canRecordMouse { finishMouse() }
            return nil
        }
        if settings.recordingShortcut, kvm?.setShortcutRecording(result.shortcutSession?.active == true) == false {
            settings.shortcutSession?.cancel()
            return nil
        }
        let running = result.running
        func status(_ requested: Bool, supported: Bool = true) -> RemappingState {
            if !requested { return .paused }
            if !permissionGranted { return .permission }
            return running && supported ? .active : .listener
        }
        remappingState = rules.hasRules ? status(keyboard) : .rules
        mouseScrollState = status(wantsMouseScrollReversal, supported: scrollAvailable)
        mouseGestureState = status(wantsMouseGestures)
        mouseButtonState = mouseRules.hasRules ? status(buttons) : .rules
        if mouseSession != nil && (!canRecordMouse || !running) { finishMouse() }
        inspector?.listenerUpdated(running && permissionGranted)

        if !permissionGranted {
            permissionGuide?.showPermissionInstructionsIfRetrying()
        } else if listenerFailed, authorizationRequested, permissionGuide?.window?.isVisible == true {
            permissionGuide?.showListenerFailure()
        } else {
            let guideWindow = permissionGuide?.window
            let anchor = guideWindow?.isVisible == true ? guideWindow : editor?.window
            permissionGuide?.dismiss()
            if authorizationRequested {
                authorizationRequested = false
                PermissionGuide.showSuccess(near: anchor)
            }
        }

        if hasRequestedListener || inputRouter.needsSharingListener(enabled: sharingEnabled)
            || editor != nil || permissionGuide?.window?.isVisible == true {
            if statusTimer == nil {
                let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                    guard let self else { return }
                    self.refreshListeners(checkNaturalScroll: self.editor != nil)
                }
                statusTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        } else {
            statusTimer?.invalidate()
            statusTimer = nil
        }
        if oldStates != [remappingState, mouseScrollState, mouseGestureState, mouseButtonState]
            || oldPermission != permissionGranted || oldNaturalScroll != systemNaturalScroll {
            publishState()
        }
        return result
    }

    private static func runningAppCandidate(_ app: NSRunningApplication) -> RunningApps.Candidate {
        RunningApps.Candidate(bundleID: app.bundleIdentifier, localizedName: app.localizedName,
                              activationPolicy: app.activationPolicy, isTerminated: app.isTerminated)
    }

    private struct AppIdentity {
        let name: String
        let icon: String

        func payload(bundleID: String) -> [String: String] {
            ["bundleId": bundleID, "name": name, "icon": icon]
        }
    }

    private func runningAppItems() -> [[String: String]] {
        let processes = NSWorkspace.shared.runningApplications
        let candidates = processes.map(Self.runningAppCandidate)
        let entries = runningApps.entries(from: candidates, excluding: Bundle.main.bundleIdentifier)
        var icons: [String: NSRunningApplication] = [:]
        for (app, candidate) in zip(processes, candidates) {
            if let id = candidate.selectableID?.lowercased(), icons[id] == nil { icons[id] = app }
        }
        return entries.map { entry in
            let app = icons[entry.bundleID.lowercased()]
            let image = app?.icon ?? app?.bundleURL.map { NSWorkspace.shared.icon(forFile: $0.path) }
            return AppIdentity(name: entry.name, icon: Self.iconURL(image)).payload(bundleID: entry.bundleID)
        }
    }

    private func excludedApp(_ bundleID: String) -> [String: String] {
        let key = bundleID.lowercased()
        if let cached = excludedAppCache[key] { return cached.payload(bundleID: bundleID) }
        let workspace = NSWorkspace.shared
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        let url = app?.bundleURL ?? workspace.urlForApplication(withBundleIdentifier: bundleID)
        let bundle = url.flatMap { Bundle(url: $0) }
        let name = app?.localizedName ?? bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
            ?? url?.deletingPathExtension().lastPathComponent ?? bundleID
        let icon = app?.icon ?? url.map { workspace.icon(forFile: $0.path) }
            ?? workspace.icon(for: .applicationBundle)
        let identity = AppIdentity(name: name, icon: Self.iconURL(icon))
        excludedAppCache[key] = identity
        return identity.payload(bundleID: bundleID)
    }

    private static func iconURL(_ image: NSImage?) -> String {
        let size = 64
        var rect = CGRect(x: 0, y: 0, width: size, height: size)
        guard let source = image?.cgImage(forProposedRect: &rect, context: nil, hints: nil),
              let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return "" }
        let scale = CGFloat(size) / CGFloat(max(source.width, source.height))
        let width = CGFloat(source.width) * scale
        let height = CGFloat(source.height) * scale
        context.interpolationQuality = .high
        context.draw(source, in: CGRect(x: (CGFloat(size) - width) / 2, y: (CGFloat(size) - height) / 2,
                                        width: width, height: height))
        guard let raster = context.makeImage(),
              let png = NSBitmapImageRep(cgImage: raster).representation(using: .png, properties: [:]) else { return "" }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    private func editorState() -> [String: Any] {
        stateSerial += 1
        let permissionPane: String
        let dragAuthorization: Bool
        if #available(macOS 27.3, *) {
            permissionPane = L("System & App Protection Override（系统与 App 保护覆盖）")
            dragAuthorization = false
        } else {
            permissionPane = L("Accessibility（辅助功能）")
            dragAuthorization = true
        }
        let loginStatus = SMAppService.mainApp.status
        var gestureData = gestures.editorData
        let excluded = gestures.document?.excludedApps ?? []
        let ids = Set(excluded.map { $0.lowercased() })
        excludedAppCache = excludedAppCache.filter { ids.contains($0.key) }
        gestureData["excludedAppItems"] = excluded.map(excludedApp)
        let language = AppText.selection
        return ["serial": stateSerial, "page": editorPage.rawValue, "language": language.resolved().rawValue,
                "capabilities": ["pages": build.editorPages.map(\.rawValue), "mouseButtonRemap": true, "inputInspector": true],
                "inputInspector": inspector?.webState ?? InspectorSession.Phase.closed.webState,
                "kvm": sharingState,
                "languageSelection": language.rawValue,
                "about": ["icon": appIcon, "version": appVersion, "notices": notices,
                          "buildInfo": build.info,
                          "build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""],
                "settings": ["showInMenuBar": statusItem.isVisible,
                             "launchAtLogin": loginStatus == .enabled || loginStatus == .requiresApproval,
                             "loginNeedsApproval": loginStatus == .requiresApproval,
                             "reverseMouseScroll": wantsMouseScrollReversal, "mouseScrollState": mouseScrollState.rawValue,
                             "systemNaturalScroll": systemNaturalScroll.map { $0 as Any } ?? NSNull(),
                             "mouseGesturesEnabled": wantsMouseGestures, "mouseGestureState": mouseGestureState.rawValue,
                             "mouseButtonRemapState": mouseButtonState.rawValue,
                             "showGestureOverlay": showsGestureOverlay, "mouseButtonRemapEnabled": wantsMouseButtonRemap],
                "permission": ["granted": permissionGranted, "listenerFailed": listenerFailed,
                               "pane": permissionPane, "dragAuthorization": dragAuthorization,
                               "appPath": Bundle.main.bundleURL.path],
                "updates": ["status": L(updateStatus), "ready": updatePackage != nil, "checking": checkingForUpdate],
                "gestureRecognition": ["start": MouseGestureRecognizer.startThreshold,
                                       "turn": MouseGestureRecognizer.turnThreshold,
                                       "maxSteps": MouseGestureRecognizer.maxSteps],
                "rules": rules.editorData, "mouseRules": mouseRules.editorData, "gestures": gestureData, "pendingFolder": pendingFolder?.path ?? "",
                "choosingFolder": isChoosingFolder, "folderError": L(folderError),
                "remapping": ["state": remappingState.rawValue, "text": L(remappingState.title),
                              "requested": wantsRemapping, "version": appVersion]]
    }

    private func publishState() {
        let status = MenuBarStatus(keyboardActive: remappingState == .active,
                                   scrollActive: mouseScrollState == .active,
                                   gesturesActive: mouseGestureState == .active, buttonsActive: mouseButtonState == .active)
        if let button = statusItem.button {
            if menuBarIconState?.keyboard != status.keyboardActive || menuBarIconState?.mouse != status.mouseActive {
                button.image = Self.makeMenuBarIcon(keyboardActive: status.keyboardActive, mouseActive: status.mouseActive)
                menuBarIconState = (status.keyboardActive, status.mouseActive)
            }
            let toolTip = status.toolTip()
            if button.toolTip != toolTip {
                button.toolTip = toolTip
                button.setAccessibilityLabel(toolTip)
            }
        }
        mouseButtonsItem.title = L("启用鼠标按键改键")
        mouseButtonsItem.state = wantsMouseButtonRemap ? .on : .off
        inspectorItem.title = L("输入检测")
        inspectorItem.state = inspector?.enabled == true ? .on : .off
        reverseScrollItem.title = L("反转鼠标滚轮")
        mouseGesturesItem.title = L("启用右键手势")
        keyboardItem.title = L("启用键盘改键")
        loginItem.title = L("登录时启动")
        settingsItem.title = L("设置…")
        quitItem.title = L("退出")
        NSApp.mainMenu?.items.first?.title = L("键芒")
        shortcutMenuItems.first?.title = settingsItem.title
        shortcutMenuItems.last?.title = quitItem.title
        updateItem.isHidden = updatePackage == nil
        updateItem.title = L("安装已下载的新版…")
        reverseScrollItem.state = wantsMouseScrollReversal ? .on : .off
        mouseGesturesItem.state = wantsMouseGestures ? .on : .off
        keyboardItem.isEnabled = rules.hasRules
        keyboardItem.state = remappingState == .active ? .on
            : (wantsRemapping && rules.hasRules ? .mixed : .off)
        let loginStatus = SMAppService.mainApp.status
        loginItem.state = loginStatus == .requiresApproval ? .mixed : (loginStatus == .enabled ? .on : .off)
        updateItem.isEnabled = !checkingForUpdate
        updateSharingMenu()
        for toggle in toggleItems { (toggle.view as? MenuToggleRow)?.refresh() }
        editor?.updateState(editorState())
    }

    private func setLoginEnabled(_ enabled: Bool) throws {
        let service = SMAppService.mainApp
        let status = service.status
        let registered = status == .enabled || status == .requiresApproval
        guard enabled != registered else { return }
        if enabled {
            try service.register()
        } else {
            try service.unregister()
        }
    }

    @objc private func toggleLogin() {
        let status = SMAppService.mainApp.status
        do {
            try setLoginEnabled(status != .enabled && status != .requiresApproval)
            publishState()
        } catch {
            showAlert(error.localizedDescription)
        }
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func item(_ title: String, action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = L(message)
        alert.addButton(withTitle: L("好"))
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}


private extension AppDelegate {
    var localControl: Bool {
        kvm?.receivingInput != true && (sharingState["inputMode"] as? String ?? "local") == "local"
            && (sharingState["handoffTarget"] as? String ?? "").isEmpty
    }

    var sessionSafe: Bool {
        inactiveSources.isEmpty && !IsSecureEventInputEnabled() && hasInputPermission()
    }

    var canRecordMouse: Bool {
        editorPage == .mouse && NSApp.isActive && editor?.window?.isKeyWindow == true
            && localControl && sessionSafe
    }

    func beginMouse(_ id: Int) -> Bool {
        finishMouse()
        lastMouseID = id
        recordingTimeout?.invalidate()
        shortcutSession = nil
        let session = MouseRecording(id: id)
        mouseSession = session
        session.completion = { [weak self, weak session] button, modifiers in
            DispatchQueue.main.async {
                guard let self, let session, self.mouseSession === session else { return }
                self.finishMouse(button: button, modifiers: modifiers)
            }
        }
        let timer = Timer(timeInterval: 30, repeats: false) { [weak self, weak session] _ in
            if let session, self?.mouseSession === session { self?.finishMouse() }
        }
        mouseTimeout = timer
        RunLoop.main.add(timer, forMode: .common)
        guard refreshListeners(retry: true, checkNaturalScroll: false)?.recordingReady == true,
              mouseSession === session, canRecordMouse, DispatchTime.now().uptimeNanoseconds < session.deadline else {
            if mouseSession === session { finishMouse() }
            return false
        }
        return true
    }

    func finishMouse(button: Int? = nil, modifiers: [String] = [], notify: Bool = true) {
        guard let session = mouseSession else { return }
        session.invalidate()
        mouseSession = nil
        mouseTimeout?.invalidate()
        mouseTimeout = nil
        refreshListeners(checkNaturalScroll: false)
        guard notify, let editor else { return }
        var result: [String: Any] = ["sessionId": session.id, "status": "cancelled"]
        if let button, canRecordMouse, DispatchTime.now().uptimeNanoseconds < session.deadline {
            result["status"] = "captured"
            result["source"] = ["buttonNumber": button, "modifiers": modifiers]
        }
        var state = editorState()
        state["mouseSourceRecording"] = result
        editor.updateState(state)
    }

    func resetRecording() {
        lastMouseID = 0
        recordingTimeout?.invalidate()
        shortcutSession = nil
        finishMouse(notify: false)
        refreshListeners(checkNaturalScroll: false)
    }

    @objc func toggleInspector() { setInspector(inspector?.enabled != true) }

    func setInspector(_ enabled: Bool) {
        if enabled {
            guard hasInputPermission() else { requestInputPermission(); return }
            if inspector == nil {
                let panel = InputInspector(router: inputRouter)
                panel.permitted = { [weak self] in self?.sessionSafe == true }
                panel.changed = { [weak self] listenerChanged, stateChanged in
                    guard let self else { return }
                    if stateChanged { self.publishState() }
                    guard listenerChanged else { return }
                    if self.inspector?.needsListener == true {
                        self.refreshListeners(retry: true, checkNaturalScroll: false)
                    } else {
                        // Stop capture and clear the UI before waiting for owner cleanup.
                        self.inputRouter.afterOwner { [weak self] in
                            self?.refreshListeners(checkNaturalScroll: false)
                        }
                    }
                }
                inspector = panel
            }
            inspector?.open()
        } else { inspector?.close() }
    }

    func setSession(_ active: Bool, source: String) {
        kvm?.setSessionActive(active, source: source)
        if active { inactiveSources.remove(source) }
        else {
            inactiveSources.insert(source)
            if inspector?.enabled == true { inspector?.suspend() }
            finishMouse()
        }
    }

    @objc func lockChanged(_ notification: Notification) {
        setSession(notification.name.rawValue == "com.apple.screenIsUnlocked", source: "lock")
    }
}

extension AppDelegate {
    func applicationDidResignActive(_ notification: Notification) {
        kvm?.backgrounded()
        finishMouse()
    }
    func applicationDidHide(_ notification: Notification) {
        if inspector?.enabled == true { inspector?.suspend() }
    }
}
