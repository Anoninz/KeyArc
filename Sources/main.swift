import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum EditorPage: String { case rules, settings }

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
    private let remapper = KeyboardRemapper()
    private let mouseScroll = MouseScrollReverser()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let stateItem = NSMenuItem(title: "规则未就绪", action: nil, keyEquivalent: "")
    private let enableItem = NSMenuItem(title: "启用改键", action: #selector(runMenuRemappingAction), keyEquivalent: "")
    private let checkItem = NSMenuItem(title: "重新检查", action: #selector(runMenuRemappingAction), keyEquivalent: "")
    private let pauseItem = NSMenuItem(title: "暂停改键", action: #selector(runMenuRemappingAction), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "登录时打开", action: #selector(toggleLogin), keyEquivalent: "")
    private let updateItem = NSMenuItem(title: "安装已下载的新版…", action: #selector(showUpdateOffer), keyEquivalent: "")
    private var editor: EditorWindow?
    private var editorPage: EditorPage = .settings
    private var permissionGuide: PermissionGuide?
    private var store: RuleStore!
    private var rules: RuleSnapshot!
    private var pendingFolder: URL?
    private var isChoosingFolder = false
    private var folderError = ""
    private var remappingState: RemappingState = .rules
    private var permissionGranted = false
    private var authorizationRequested = false
    private var statusTimer: Timer?
    private var stateSerial = 0
    private static let updateInterval: TimeInterval = 24 * 60 * 60
    private var updateTimer: Timer?
    private var updateStatus = "每天自动检查新版。"
    private var checkingForUpdate = false
    private var updatePackage: UpdatePackage?
    private var presentingUpdateOffer = false
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }
    private var wantsRemapping: Bool { preferences.bool(forKey: "remappingEnabled") }
    private var wantsMouseScrollReversal: Bool { preferences.bool(forKey: "reverseMouseScroll") }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let launchedAtLogin = launchEvent?.eventID == kAEOpenApplication
            && launchEvent?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        rules = RuleSnapshot(url: initialRulesURL(), keyMap: KeyMap.current())
        store = RuleStore(snapshot: rules)
        store.onChange = { [weak self] snapshot in
            guard let self else { return }
            self.rules = snapshot
            self.remapper.rules = snapshot.document?.compiled ?? [:]
            self.refreshRemapping()
            self.publishState()
        }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(layoutChanged),
            name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil
        )

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(stateItem)
        menu.addItem(.separator())
        menu.addItem(item("改键规则…", action: #selector(showRules)))
        menu.addItem(item("设置…", action: #selector(showSettings)))
        updateItem.target = self
        menu.addItem(updateItem)
        menu.addItem(.separator())
        checkItem.representedObject = "check"
        pauseItem.representedObject = "pause"
        for actionItem in [enableItem, checkItem, pauseItem] {
            actionItem.target = self
            menu.addItem(actionItem)
        }
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(item("退出键位", action: #selector(quit)))

        statusItem.button?.image = Self.makeMenuBarIcon()
        statusItem.button?.imagePosition = .imageOnly
        statusItem.button?.setAccessibilityLabel("键位")
        statusItem.button?.toolTip = "键位"
        statusItem.menu = menu
        statusItem.isVisible = preferences.object(forKey: "showInMenuBar") as? Bool ?? true

        refreshRemapping()
        publishState()
        store.start()
        if !launchedAtLogin {
            showSettings()
        }
        startUpdateChecks()
    }

    private static func makeMenuBarIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.setStrokeColor(CGColor(gray: 0, alpha: 1))
            context.setLineWidth(1.5)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            let keycap = CGRect(x: 1.75, y: 3, width: 14.5, height: 12)
            context.addPath(CGPath(roundedRect: keycap, cornerWidth: 3.25, cornerHeight: 3.25, transform: nil))
            context.strokePath()

            context.move(to: CGPoint(x: 5.25, y: 6.75))
            context.addLine(to: CGPoint(x: 5.25, y: 8))
            context.addQuadCurve(to: CGPoint(x: 7, y: 9.75), control: CGPoint(x: 5.25, y: 9.75))
            context.addLine(to: CGPoint(x: 12.5, y: 9.75))
            context.move(to: CGPoint(x: 10.25, y: 12))
            context.addLine(to: CGPoint(x: 12.5, y: 9.75))
            context.addLine(to: CGPoint(x: 10.25, y: 7.5))
            context.strokePath()
            return true
        }
        image.isTemplate = true
        return image
    }

    private func initialRulesURL() -> URL? {
        let savedPath = preferences.string(forKey: "rulesFilePath") ?? ""
        if savedPath.isEmpty {
            guard !preferences.bool(forKey: "didMigrateRulesPath") else { return nil }
            preferences.set(true, forKey: "didMigrateRulesPath")
            guard preferences.bool(forKey: "hasOpenedEditor") else { return nil }
        }

        let files = FileManager.default
        let home = files.homeDirectoryForCurrentUser
        let legacyPath = "Documents/dotfiles/hammerspoon2/rules.json"
        let legacy = home.appendingPathComponent(legacyPath)
        let cloudLegacy = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
            .appendingPathComponent(legacyPath)
        var selected = savedPath.isEmpty ? legacy : URL(fileURLWithPath: savedPath)
        let oldFolder = selected.deletingLastPathComponent()
        if [legacy.path, cloudLegacy.path].contains(selected.standardizedFileURL.path),
           !files.fileExists(atPath: oldFolder.path) {
            let renamed = oldFolder.deletingLastPathComponent().appendingPathComponent("keyremap/rules.json")
            if files.fileExists(atPath: renamed.path) { selected = renamed }
        }

        if selected.path != savedPath { preferences.set(selected.path, forKey: "rulesFilePath") }
        return selected
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        statusTimer?.invalidate()
        updateTimer?.invalidate()
        remapper.stop()
        mouseScroll.stop()
        DistributedNotificationCenter.default().removeObserver(self)
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshRemapping()
        publishState()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        guard store != nil else { return }
        refreshRemapping()
        publishState()
    }

    @objc private func layoutChanged(_ notification: Notification) {
        store.reloadLayout()
    }

    @objc private func showRules() { showEditor(on: .rules) }

    @objc private func showSettings() { showEditor(on: .settings) }

    private func showEditor(on page: EditorPage) {
        editorPage = page
        if editor == nil {
            guard let asset = Bundle.main.url(forResource: "rules-editor", withExtension: "html") else {
                showAlert("找不到改键窗口。")
                return
            }
            let window = EditorWindow(asset: asset) { [weak self] body, reply in
                guard let self else {
                    reply(nil, "规则窗口已关闭。")
                    return
                }
                self.handleEditorRequest(body, reply: reply)
            }
            window.onClose = { [weak self] in self?.editor = nil }
            editor = window
        }
        preferences.set(true, forKey: "hasOpenedEditor")
        editor?.updateState(editorState())
        NSApp.activate(ignoringOtherApps: true)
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
        panel.message = "选择一个保存规则的文件夹。放在 iCloud Drive 里的文件夹可以在多台 Mac 上使用。"
        panel.prompt = "选择文件夹"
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

    private func handleEditorRequest(_ body: [String: Any], reply: @escaping EditorWindow.Reply) {
        switch body["action"] as? String {
        case "state":
            refreshRemapping()
        case "reload":
            store.reload { [weak self] in reply(self?.editorState(), nil) }
            return
        case "save", "delete":
            store.update(body) { [weak self] result in
                switch result {
                case .success: reply(self?.editorState(), nil)
                case .failure(let error): reply(nil, error.localizedDescription)
                }
            }
            return
        case "navigate":
            guard let name = body["page"] as? String, let page = EditorPage(rawValue: name) else {
                reply(nil, "找不到这个设置页面。")
                return
            }
            editorPage = page
        case "setMenuBarVisible":
            guard let visible = body["enabled"] as? Bool else {
                reply(nil, "无法读取菜单栏开关。")
                return
            }
            preferences.set(visible, forKey: "showInMenuBar")
            statusItem.isVisible = visible
        case "setReverseMouseScroll":
            guard let enabled = body["enabled"] as? Bool else {
                reply(nil, "无法读取滚轮方向开关。")
                return
            }
            if enabled {
                guard hasInputPermission() else {
                    reply(nil, "当前授权无法启用鼠标滚轮反转。")
                    return
                }
                guard mouseScroll.start() else {
                    reply(nil, "当前系统无法启动鼠标滚轮监听。")
                    return
                }
            }
            preferences.set(enabled, forKey: "reverseMouseScroll")
            refreshRemapping()
        case "setLoginEnabled":
            guard let enabled = body["enabled"] as? Bool else {
                reply(nil, "无法读取登录启动开关。")
                return
            }
            do {
                try setLoginEnabled(enabled)
            } catch {
                publishState()
                reply(nil, error.localizedDescription)
                return
            }
        case "openLoginSettings":
            SMAppService.openSystemSettingsLoginItems()
        case "checkForUpdates":
            checkForUpdates()
        case "openUpdatePackage":
            showUpdateOffer()
        case "openLatestRelease":
            guard NSWorkspace.shared.open(UpdatePackage.releases) else {
                reply(nil, "无法打开 GitHub 发布页。")
                return
            }
        case "chooseFolder":
            chooseFolder()
        case "cancelNewFile":
            if !isChoosingFolder { pendingFolder = nil }
        case "createEmpty", "createExample":
            guard let folder = pendingFolder, !isChoosingFolder else {
                reply(nil, "请先选择规则文件夹。")
                return
            }
            let example = Bundle.main.url(forResource: "example-rules", withExtension: "json")
            let useExample = body["action"] as? String == "createExample"
            guard !useExample || example != nil else {
                reply(nil, "找不到示例规则。")
                return
            }
            isChoosingFolder = true
            folderError = ""
            publishState()
            store.create(in: folder, example: useExample ? example : nil) { [weak self] result in
                guard let self else {
                    reply(nil, "规则窗口已关闭。")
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
                reply(nil, "无法打开系统设置。")
                return
            }
        case "openKeyboardSettings":
            let keyboard = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")!
            guard NSWorkspace.shared.open(keyboard) else {
                reply(nil, "无法打开系统键盘设置。")
                return
            }
        case "enable", "authorize", "pause", "check":
            runRemappingAction(body["action"] as? String ?? "")
        default:
            reply(nil, "无法识别此操作。")
            return
        }
        reply(editorState(), nil)
    }

    private func startUpdateChecks() {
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

    private func checkForUpdates() {
        guard !checkingForUpdate, !presentingUpdateOffer else { return }
        checkingForUpdate = true
        updateStatus = "正在检查和下载更新…"
        publishState()
        Task { @MainActor in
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
        alert.messageText = "键位 \(package.version) 已下载"
        alert.informativeText = "打开安装包会退出当前「键位」。把窗口里的「键位」拖到 Applications，点「替换」，再打开新版。"
        alert.addButton(withTitle: "打开安装包并退出")
        alert.addButton(withTitle: "稍后")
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

    @objc private func runMenuRemappingAction(_ sender: NSMenuItem) {
        if let action = sender.representedObject as? String { runRemappingAction(action) }
    }

    private func runRemappingAction(_ action: String) {
        switch action {
        case "pause": preferences.set(false, forKey: "remappingEnabled")
        case "enable", "authorize":
            guard rules.hasRules else { return }
            preferences.set(true, forKey: "remappingEnabled")
            if action == "authorize", remappingState != .active {
                authorizationRequested = true
                if !hasInputPermission() {
                    if #available(macOS 27.3, *) {
                        _ = CGRequestPostEventAccess()
                    } else {
                        showPermissionGuide()
                    }
                }
            }
        default: break
        }
        refreshRemapping(retry: true)
        publishState()
    }

    private func showPermissionGuide() {
        if permissionGuide == nil {
            permissionGuide = PermissionGuide(appURL: Bundle.main.bundleURL.standardizedFileURL) { [weak self] in
                self?.runRemappingAction("check")
            }
        }
        permissionGuide?.present(from: editor?.window)
    }

    private func hasInputPermission() -> Bool {
        if CGPreflightPostEventAccess() { return true }
        if #available(macOS 27.3, *) { return false }
        return AXIsProcessTrusted()
    }

    private func refreshRemapping(retry: Bool = false) {
        let oldState = remappingState
        let oldPermission = permissionGranted
        let oldMouseScrollState = mouseScroll.isRunning
        let hasPermission = (rules.hasRules || wantsMouseScrollReversal) && hasInputPermission()
        permissionGranted = rules.hasRules && hasPermission
        if wantsMouseScrollReversal && hasPermission {
            _ = mouseScroll.start()
        } else {
            mouseScroll.stop()
        }
        if !rules.hasRules || !wantsRemapping {
            remapper.stop(releaseKeys: permissionGranted || oldPermission)
            remappingState = rules.hasRules ? .paused : .rules
        } else if !permissionGranted {
            remapper.stop(releaseKeys: false)
            remappingState = .permission
        } else {
            if !remapper.isRunning, retry || oldState != .listener {
                _ = remapper.start()
            }
            remappingState = remapper.isRunning ? .active : .listener
        }
        if remappingState == .permission {
            permissionGuide?.showPermissionInstructionsIfRetrying()
        } else if remappingState == .listener, authorizationRequested, permissionGuide?.window?.isVisible == true {
            permissionGuide?.showListenerFailure()
        } else {
            let guideWindow = permissionGuide?.window
            let anchor = guideWindow?.isVisible == true ? guideWindow : editor?.window
            permissionGuide?.dismiss()
            switch remappingState {
            case .active where authorizationRequested:
                authorizationRequested = false
                PermissionGuide.showSuccess(near: anchor)
            case .rules, .paused:
                authorizationRequested = false
            default:
                break
            }
        }
        if (rules.hasRules && wantsRemapping) || wantsMouseScrollReversal {
            if statusTimer == nil {
                let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refreshRemapping() }
                statusTimer = timer
                RunLoop.main.add(timer, forMode: .common)
            }
        } else {
            statusTimer?.invalidate()
            statusTimer = nil
        }
        if oldState != remappingState {
            NSLog("KeyRemap listening state: %@", remappingState.rawValue)
        }
        if oldState != remappingState || oldPermission != permissionGranted || oldMouseScrollState != mouseScroll.isRunning {
            publishState()
        }
    }

    private var primaryAction: String {
        switch remappingState {
        case .rules: return ""
        case .paused: return permissionGranted ? "enable" : "authorize"
        case .permission: return "authorize"
        case .listener: return "check"
        case .active: return "pause"
        }
    }

    private var primaryTitle: String {
        switch primaryAction {
        case "enable": return "启用改键"
        case "authorize": return "授权并启用"
        case "check": return "重新检查"
        case "pause": return "暂停改键"
        default: return ""
        }
    }

    private var canPausePending: Bool { wantsRemapping && remappingState != .active }

    private func editorState() -> [String: Any] {
        stateSerial += 1
        let permissionPane: String
        let dragAuthorization: Bool
        if #available(macOS 27.3, *) {
            permissionPane = "System & App Protection Override（系统与 App 保护覆盖）"
            dragAuthorization = false
        } else {
            permissionPane = "Accessibility（辅助功能）"
            dragAuthorization = true
        }
        let loginStatus = SMAppService.mainApp.status
        return ["serial": stateSerial, "page": editorPage.rawValue,
                "settings": ["showInMenuBar": statusItem.isVisible,
                             "launchAtLogin": loginStatus == .enabled || loginStatus == .requiresApproval,
                             "loginNeedsApproval": loginStatus == .requiresApproval,
                             "reverseMouseScroll": wantsMouseScrollReversal,
                             "mouseScrollActive": mouseScroll.isRunning],
                "updates": ["status": updateStatus, "ready": updatePackage != nil, "checking": checkingForUpdate],
                "rules": rules.editorData, "pendingFolder": pendingFolder?.path ?? "",
                "choosingFolder": isChoosingFolder, "folderError": folderError,
                "remapping": ["state": remappingState.rawValue, "text": remappingState.title,
                              "action": primaryAction, "button": primaryTitle, "requested": wantsRemapping,
                              "permissionPane": permissionPane, "dragAuthorization": dragAuthorization,
                              "version": appVersion,
                              "appPath": Bundle.main.bundleURL.path]]
    }

    private func publishState() {
        stateItem.title = remappingState.title
        statusItem.button?.toolTip = "键位 · \(remappingState.title)"
        enableItem.title = primaryTitle
        enableItem.representedObject = primaryAction
        enableItem.isHidden = primaryAction.isEmpty
        checkItem.isHidden = remappingState != .permission
        pauseItem.isHidden = !canPausePending
        let loginStatus = SMAppService.mainApp.status
        loginItem.state = loginStatus == .requiresApproval ? .mixed : (loginStatus == .enabled ? .on : .off)
        updateItem.isHidden = updatePackage == nil
        updateItem.isEnabled = !checkingForUpdate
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

    private func item(_ title: String, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func showAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
