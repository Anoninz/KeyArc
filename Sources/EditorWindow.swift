import AppKit
import WebKit

final class EditorWindow: NSWindowController, NSWindowDelegate, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    typealias Reply = (Any?, String?) -> Void
    private let asset: URL
    private let webView: WKWebView
    private let closeGate = EditorCloseGate(build: .current)
    private let handleRequest: ([String: Any], @escaping Reply) -> Void
    var onDocumentEnd: (() -> Void)?
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        documentEnded()
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { documentEnded() }

    private func documentEnded() {
        onDocumentEnd?()
        closeGate.documentEnded()
    }

    var onClose: (() -> Void)?

    static func initialFrame(in visibleFrame: NSRect) -> NSRect {
        let width = min(980, visibleFrame.width * 0.85)
        let height = min(700, visibleFrame.height * 0.85)
        return NSRect(x: visibleFrame.midX - width / 2, y: visibleFrame.midY - height / 2,
                      width: width, height: height)
    }

    init(
        asset: URL,
        handleRequest: @escaping ([String: Any], @escaping Reply) -> Void
    ) {
        self.asset = asset
        self.handleRequest = handleRequest

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        if let bridge = try? String(contentsOf: asset.deletingLastPathComponent().appendingPathComponent("bridge.js"), encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(
                source: bridge, injectionTime: .atDocumentStart, forMainFrameOnly: true
            ))
        }
        if let strings = try? String(contentsOf: asset.deletingLastPathComponent().appendingPathComponent("en.json"), encoding: .utf8) {
            configuration.userContentController.addUserScript(WKUserScript(
                source: "window.keyArcEnglish = \(strings)", injectionTime: .atDocumentStart, forMainFrameOnly: true
            ))
        }
        webView = WKWebView(frame: .zero, configuration: configuration)
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
        let frame = Self.initialFrame(in: screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1200, height: 900))
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let window = NSWindow(
            contentRect: NSWindow.contentRect(forFrameRect: frame, styleMask: style),
            styleMask: style,
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "键芒"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.minSize = NSSize(width: min(450, frame.width), height: min(390, frame.height))
        window.hidesOnDeactivate = false
        window.setFrame(frame, display: false)
        window.delegate = self

        let content = NSView()
        let dragStrip = WindowDragStrip()
        for view in [webView, dragStrip] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        window.contentView = content
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: dragStrip.bottomAnchor),
            webView.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            dragStrip.topAnchor.constraint(equalTo: content.topAnchor),
            dragStrip.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 78),
            dragStrip.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            dragStrip.heightAnchor.constraint(equalToConstant: 28),
        ])
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "keyboardRules")
        webView.navigationDelegate = self
        webView.loadFileURL(asset, allowingReadAccessTo: asset.deletingLastPathComponent())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func updateState(_ state: [String: Any]) {
        window?.title = L("键芒")
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { return }
        let json = String(decoding: data, as: UTF8.self)
        webView.evaluateJavaScript("window.showAppState?.(\(json))")
    }

    func cancelPendingClose() { closeGate.cancel() }
    func prepareToTerminate() { closeGate.terminate() }

    func restoreAfterAuthorization() {
        guard let window, !window.isVisible, !window.isMiniaturized else { return }
        // Put the editor back without taking focus from System Settings.
        window.order(.below, relativeTo: 0)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === window else { return true }
        return closeGate.shouldClose(probe: { [weak webView] reply in
            guard let webView else { reply(nil); return }
            // Only a literal false means more saves. Missing API, malformed
            // results and script errors must never trap the settings window.
            webView.evaluateJavaScript("window.keyArcLayoutCloseReady?.() !== false") { value, error in
                reply(error == nil ? value as? Bool : nil)
            }
        }, close: { [weak self, weak sender] in
            guard let self, let sender, self.window === sender else { return }
            sender.close()
        })
    }

    func windowWillClose(_ notification: Notification) {
        closeGate.terminate()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "keyboardRules", contentWorld: .page)
        onClose?()
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(navigationAction.targetFrame?.isMainFrame == true &&
                        navigationAction.request.url?.standardizedFileURL == asset.standardizedFileURL ? .allow : .cancel)
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == asset.standardizedFileURL,
              let body = message.body as? [String: Any],
              let size = try? JSONSerialization.data(withJSONObject: body).count,
              size <= 256 * 1024 else {
            replyHandler(nil, L("无法读取规则窗口的请求。"))
            return
        }
        handleRequest(body, replyHandler)
    }
}

private final class WindowDragStrip: NSView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        window?.performDrag(with: event)
    }
}
