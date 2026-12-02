import AppKit
import WebKit

final class EditorWindow: NSWindowController, NSWindowDelegate, WKScriptMessageHandlerWithReply, WKNavigationDelegate {
    typealias Reply = (Any?, String?) -> Void
    private let asset: URL
    private let webView: WKWebView
    private let handleRequest: ([String: Any], @escaping Reply) -> Void
    var onClose: (() -> Void)?

    init(
        asset: URL,
        handleRequest: @escaping ([String: Any], @escaping Reply) -> Void
    ) {
        self.asset = asset
        self.handleRequest = handleRequest

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        webView = WKWebView(frame: .zero, configuration: configuration)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 596),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        super.init(window: window)
        window.title = "键位"
        window.contentMinSize = NSSize(width: 450, height: 390)
        window.center()
        window.delegate = self
        window.contentView = webView
        configuration.userContentController.addScriptMessageHandler(self, contentWorld: .page, name: "keyboardRules")
        webView.navigationDelegate = self
        webView.loadFileURL(asset, allowingReadAccessTo: asset.deletingLastPathComponent())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    func updateState(_ state: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: state) else { return }
        let json = String(decoding: data, as: UTF8.self)
        webView.evaluateJavaScript("window.showAppState?.(\(json))")
    }

    func windowWillClose(_ notification: Notification) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "keyboardRules", contentWorld: .page)
        onClose?()
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
    ) {
        decisionHandler(navigationAction.request.url?.standardizedFileURL == asset.standardizedFileURL ? .allow : .cancel)
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        guard message.frameInfo.isMainFrame,
              message.frameInfo.request.url?.standardizedFileURL == asset.standardizedFileURL,
              let body = message.body as? [String: Any] else {
            replyHandler(nil, "无法读取规则窗口的请求。")
            return
        }
        handleRequest(body, replyHandler)
    }
}
