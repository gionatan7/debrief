// WebKit bridge with structured arguments and local, bundled editor assets.
import SwiftUI
import DebriefControl
import WebKit

struct DiffHint: Encodable, Equatable, Sendable {
    let id: String
    let line: Int
    let originalLine: Int
    let hasExplanation: Bool
    var endLine: Int? = nil
}

struct DiffWebView: NSViewRepresentable {
    let document: DiffDocument?
    let unified: Bool
    let wrap: Bool
    let collapseUnchanged: Bool
    let theme: ReviewTheme
    let preserveContent: Bool
    let navigationRequest: Int
    let navigationDirection: Int
    var hints: [DiffHint] = []
    var focusLine: Int? = nil
    var focusRequest = 0
    var onSelectBlock: @MainActor (String, CGRect) -> Void = { _, _ in }
    var onHoverBlock: @MainActor (String, CGRect) -> Void = { _, _ in }
    var onEndHover: @MainActor () -> Void = { }
    var onVisibleBlock: @MainActor (String) -> Void = { _ in }
    let onError: @MainActor (String) -> Void
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator(onError: onError, onSelectBlock: onSelectBlock, onHoverBlock: onHoverBlock, onEndHover: onEndHover, onVisibleBlock: onVisibleBlock)
    }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(context.coordinator, name: "bridge")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.allowsBackForwardNavigationGestures = false
        context.coordinator.webView = view
        context.coordinator.updateSurface(theme: theme, dark: colorScheme == .dark)
        if let url = Bundle.module.url(forResource: "diff", withExtension: "html", subdirectory: "Resources") {
            view.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else { onError("The bundled diff renderer is missing. Rebuild the app.") }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.updateSurface(theme: theme, dark: colorScheme == .dark)
        context.coordinator.update(document: document, unified: unified, wrap: wrap,
                                   collapseUnchanged: collapseUnchanged, theme: theme, dark: colorScheme == .dark,
                                   preserveContent: preserveContent, hints: hints)
        context.coordinator.revealLine(focusLine, request: focusRequest)
        if context.coordinator.navigationRequest != navigationRequest {
            context.coordinator.navigationRequest = navigationRequest
            view.callAsyncJavaScript("window.debrief?.navigate(direction)", arguments: ["direction": navigationDirection], in: nil, in: .page) { _ in }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: WKWebView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 600, height: 400))
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "bridge")
        view.navigationDelegate = nil
    }

    @MainActor final class Coordinator: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
        weak var webView: WKWebView?
        var navigationRequest = 0
        private var ready = false
        private var pendingPayload: [String: Any]?
        private var lastDocument: DiffDocument?
        private var lastOptions: Options?
        private let onError: @MainActor (String) -> Void
        private let onSelectBlock: @MainActor (String, CGRect) -> Void
        private let onHoverBlock: @MainActor (String, CGRect) -> Void
        private let onEndHover: @MainActor () -> Void
        private let onVisibleBlock: @MainActor (String) -> Void
        private var focusLine: Int?
        private var focusRequest = 0
        private var surface: Surface?
        private struct Surface: Encodable, Equatable {
            let background: String
            let foreground: String
            let scheme: String
        }
        private struct Options: Equatable {
            let unified: Bool
            let wrap: Bool
            let collapseUnchanged: Bool
            let theme: ReviewTheme
            let dark: Bool
            let hints: [DiffHint]
        }

        init(onError: @escaping @MainActor (String) -> Void, onSelectBlock: @escaping @MainActor (String, CGRect) -> Void,
             onHoverBlock: @escaping @MainActor (String, CGRect) -> Void, onEndHover: @escaping @MainActor () -> Void,
             onVisibleBlock: @escaping @MainActor (String) -> Void) {
            self.onError = onError; self.onSelectBlock = onSelectBlock
            self.onHoverBlock = onHoverBlock; self.onEndHover = onEndHover; self.onVisibleBlock = onVisibleBlock
        }

        func updateSurface(theme: ReviewTheme, dark: Bool) {
            let palette = theme.palette(dark: dark)
            let value = Surface(background: palette.background, foreground: palette.foreground, scheme: palette.dark ? "dark" : "light")
            guard value != surface, let webView else { return }
            webView.underPageBackgroundColor = NSColor(Color(reviewHex: palette.background))
            do {
                let encoded = String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
                let script = """
                {
                    const surface = \(encoded);
                    const root = document.documentElement;
                    root.style.backgroundColor = surface.background;
                    root.style.color = surface.foreground;
                    root.style.colorScheme = surface.scheme;
                }
                """
                // This controller owns one appearance script; replace it so reloads use the current theme.
                let controller = webView.configuration.userContentController
                controller.removeAllUserScripts()
                controller.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
                if ready { webView.callAsyncJavaScript(script, arguments: [:], in: nil, in: .page) { _ in } }
                surface = value
            } catch { onError(error.localizedDescription) }
        }

        func update(document: DiffDocument?, unified: Bool, wrap: Bool, collapseUnchanged: Bool, theme: ReviewTheme, dark: Bool,
                    preserveContent: Bool, hints: [DiffHint]) {
            // The native loading overlay hides the previous file; avoid rendering an empty document between clicks.
            if document == nil && preserveContent { return }
            let options = Options(unified: unified, wrap: wrap, collapseUnchanged: collapseUnchanged, theme: theme, dark: dark, hints: hints)
            guard document != lastDocument || options != lastOptions else { return }
            lastDocument = document
            lastOptions = options
            let hintDicts: [[String: Any]] = hints.map { hint in
                var entry: [String: Any] = [
                    "id": hint.id,
                    "line": hint.line,
                    "originalLine": hint.originalLine,
                    "hasExplanation": hint.hasExplanation
                ]
                if let endLine = hint.endLine { entry["endLine"] = endLine }
                return entry
            }
            // Bridge native values directly to WebKit instead of JSON-encoding/parsing multi-MB source strings on @MainActor.
            pendingPayload = [
                "path": document?.path ?? "",
                "original": document?.original ?? "",
                "modified": document?.modified ?? "",
                "unified": unified,
                "wrap": wrap,
                "collapseUnchanged": collapseUnchanged,
                "dark": dark,
                "theme": theme.rawValue,
                "hints": hintDicts,
                "changeKind": (document?.changeKind ?? .modified).rawValue
            ]
            render()
        }

        private func render() {
            guard ready, let pendingPayload else { return }
            webView?.callAsyncJavaScript("window.debrief.render(payload); if (line > 0) window.debrief.revealLine(line)", arguments: ["payload": pendingPayload, "line": focusLine ?? 0], in: nil, in: .page) { [weak self] result in
                if case .failure(let error) = result { self?.onError(error.localizedDescription) }
            }
        }

        func revealLine(_ line: Int?, request: Int) {
            guard line != focusLine || request != focusRequest else { return }
            focusRequest = request
            focusLine = line
            guard ready, let line else { return }
            webView?.callAsyncJavaScript("window.debrief.revealLine(line)", arguments: ["line": line], in: nil, in: .page) { _ in }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String else { return }
            if type == "ready" { ready = true; render() }
            else if type == "error" { onError(body["message"] as? String ?? "The diff renderer failed.") }
            else if type == "viewportBlock", let id = body["blockID"] as? String { onVisibleBlock(id) }
            else if type == "blockHoverEnd" { onEndHover() }
            else if ["block", "blockHover"].contains(type), let id = body["blockID"] as? String, let anchor = body["anchor"] as? [String: Double],
                    let x = anchor["x"], let y = anchor["y"], let width = anchor["width"], let height = anchor["height"],
                    [x, y, width, height].allSatisfy(\.isFinite), width > 0, height > 0 {
                let rect = CGRect(x: x, y: y, width: width, height: height)
                if type == "block" { onSelectBlock(id, rect) }
                else { onHoverBlock(id, rect) }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
            navigationAction.request.url?.isFileURL == true ? .allow : .cancel
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onError(error.localizedDescription)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            DiagnosticLog.shared.error("renderer.terminated")
            ready = false
            webView.reload()
        }
    }
}
