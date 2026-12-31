import SwiftUI
import WebKit

#if os(macOS)
typealias NativeView = NSViewRepresentable

private final class ReplyWebView: WKWebView {
    override func scrollWheel(with event: NSEvent) {
        // 回复按内容高度展开，纵向滚动交给对话列表，横向滚动留给代码块和表格。
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX), let enclosingScrollView {
            enclosingScrollView.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
#else
typealias NativeView = UIViewRepresentable
#endif

struct MarkdownView: NativeView {
    var text: String
    var mode = "reply"
    var images: MarkdownImages?
    var offset: Double = 0
    var jump: Desk.Jump?
    var citations: [Citation] = []
    var cite: (Citation) -> Void = { _ in }
    var edit: (String) -> Void = { _ in }
    var select: (String) -> Void = { _ in }
    var scroll: (Double) -> Void = { _ in }
    var visible: (String) -> Void = { _ in }
    var height: (CGFloat) -> Void = { _ in }
    @Environment(\.colorScheme) private var theme

    private static let template: String = {
        func resource(_ name: String, _ ext: String) -> String {
            guard let file = Bundle.main.url(forResource: name, withExtension: ext) else { return "" }
            return (try? String(contentsOf: file, encoding: .utf8)) ?? ""
        }
        return resource("Reader", "html").replacingOccurrences(of: "<!-- dependencies -->",
                                                              with: resource("Typesetting", "txt"))
    }()

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    private func build(_ context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "reader")
        if mode != "reply" {
            config.setURLSchemeHandler(context.coordinator.imageHandler, forURLScheme: "oranpage-image")
        }
        #if os(iOS)
        let view = WKWebView(frame: .zero, configuration: config)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.isScrollEnabled = mode != "reply"
        #else
        let view = mode == "reply" ? ReplyWebView(frame: .zero, configuration: config)
                                   : WKWebView(frame: .zero, configuration: config)
        view.underPageBackgroundColor = .textBackgroundColor
        #endif
        view.navigationDelegate = context.coordinator
        view.loadHTMLString(Self.template, baseURL: nil)
        return view
    }

    #if os(macOS)
    func makeNSView(context: Context) -> WKWebView { build(context) }
    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.update(self, in: view) }
    #else
    func makeUIView(context: Context) -> WKWebView { build(context) }
    func updateUIView(_ view: WKWebView, context: Context) { context.coordinator.update(self, in: view) }
    #endif

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var owner: MarkdownView
        var ready = false
        var lastJump: UUID?
        var lastCitations: [Citation] = []
        var lastText: String?
        var lastMode: String?
        var lastTheme: ColorScheme?
        let imageHandler = MarkdownImageHandler()
        init(_ owner: MarkdownView) { self.owner = owner }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            update(owner, in: webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url,
               ["http", "https"].contains(url.scheme?.lowercased()) {
                #if os(macOS)
                NSWorkspace.shared.open(url)
                #else
                UIApplication.shared.open(url)
                #endif
            }
            decisionHandler(action.request.url?.scheme == "about" ? .allow : .cancel)
        }

        func update(_ current: MarkdownView, in view: WKWebView) {
            owner = current
            guard ready, lastText != owner.text || lastMode != owner.mode || lastTheme != owner.theme
                    || lastJump != owner.jump?.id || lastCitations != owner.citations || imageHandler.images != owner.images else { return }
            imageHandler.images = owner.images
            lastText = owner.text
            lastMode = owner.mode
            lastTheme = owner.theme
            var target: [String: Any] = [:]
            if let jump = owner.jump, jump.id != lastJump {
                let start = min(owner.text.count, max(0, jump.citation.block - 1))
                target = ["start": owner.text.prefix(start).utf16.count, "snippet": jump.citation.snippet]
            }
            lastJump = owner.jump?.id
            lastCitations = owner.citations
            let arguments: [Any] = [owner.text, owner.mode, owner.offset, owner.theme == .dark, owner.citations.map(\.id), target]
            guard let data = try? JSONSerialization.data(withJSONObject: arguments) else { return }
            let json = String(decoding: data, as: UTF8.self)
            view.evaluateJavaScript("display(...\(json))", completionHandler: nil)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, let values = message.body as? [String: Any] else { return }
            if let text = values["text"] as? String, owner.mode == "source" {
                lastText = text
                owner.edit(text)
            }
            if let id = values["citation"] as? Int, owner.mode == "reply",
               let citation = owner.citations.first(where: { $0.id == id }) { owner.cite(citation) }
            if let selected = values["selection"] as? String { owner.select(selected) }
            if let offset = values["offset"] as? Double { owner.scroll(max(0, min(1, offset))) }
            if let text = values["visible"] as? String { owner.visible(text) }
            if let height = values["height"] as? NSNumber { owner.height(CGFloat(height.doubleValue) + 2) }
        }
    }
}

struct RenderedReply: View {
    let text: String
    let citations: [Citation]
    let cite: (Citation) -> Void
    let onRender: () -> Void
    @State private var height: CGFloat = 34
    @State private var renderedLength = 0

    var body: some View {
        MarkdownView(text: text, citations: citations, cite: cite, height: {
            height = $0
            // 等 WebKit 测量完新增内容再滚动，单纯调整面板宽度时保留阅读位置。
            renderedLength = text.utf8.count
        })
        .frame(height: height)
        .onChange(of: renderedLength) { _ in onRender() }
    }
}
