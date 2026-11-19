import SwiftUI
import UniformTypeIdentifiers
import WebKit

struct MarkdownImageSource: Equatable, Encodable, Sendable {
    enum Revision: Equatable, Encodable, Sendable {
        case commit(String), index, workingTree
    }

    let directory: String
    let documentPath: String
    let revision: Revision

    static func supportsDocument(_ path: String?) -> Bool {
        guard let path else { return false }
        return ["md", "markdown"].contains((path as NSString).pathExtension.lowercased())
    }

    func imagePath(_ reference: String) -> String? {
        guard let url = URLComponents(string: reference), url.scheme == nil, url.host == nil,
              let path = url.percentEncodedPath.removingPercentEncoding, !path.isEmpty,
              !path.contains("\\"), path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        var components = path.hasPrefix("/") ? [] : documentPath.split(separator: "/").dropLast().map(String.init)
        for part in path.split(separator: "/") {
            if part == "." { continue }
            if part == ".." {
                guard !components.isEmpty else { return nil }
                components.removeLast()
            } else {
                guard part.lowercased() != ".git" else { return nil }
                components.append(String(part))
            }
        }
        return components.isEmpty ? nil : components.joined(separator: "/")
    }

    func image(_ reference: String) async throws -> (Data, String)? {
        guard let path = imagePath(reference) else { return nil }
        let fileExtension = (path as NSString).pathExtension.lowercased()
        let isSVG = fileExtension == "svg"
        guard isSVG || ImageContent.supports(path),
              let mime = UTType(filenameExtension: fileExtension)?.preferredMIMEType else { return nil }
        let limit = 4 * 1024 * 1024
        let repository = Repository(name: "", directory: directory)
        let data: Data?
        switch revision {
        case .commit(let hash):
            data = try await GitService.blob(path, revision: hash, repository: repository, conflicted: false, maximumSize: limit)
        case .index:
            data = try await GitService.blob(path, revision: nil, repository: repository, conflicted: false, maximumSize: limit)
        case .workingTree:
            let root = URL(fileURLWithPath: directory, isDirectory: true).resolvingSymlinksInPath()
            let file = root.appendingPathComponent(path).resolvingSymlinksInPath()
            guard file.path.hasPrefix(root.path + "/"),
                  try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return nil }
            let relative = String(file.path.dropFirst(root.path.count + 1))
            guard !relative.split(separator: "/").contains(where: { $0.lowercased() == ".git" }) else { return nil }
            data = try GitService.workingFile(relative, repository: Repository(name: "", directory: root.path), maximumSize: limit)
        }
        guard let data, !data.isEmpty, isSVG || ImageContent(data: data) != nil else { return nil }
        return (data, mime)
    }
}

struct MarkdownPreviewToggle: View {
    @Binding var isOn: Bool

    var body: some View {
        Toggle(isOn: $isOn) { Image(systemName: "doc.richtext") }
            .toggleStyle(IconToggleStyle())
            .help(isOn ? "Show source diff" : "Preview Markdown")
            .accessibilityLabel("Preview Markdown")
            .accessibilityIdentifier("preview-markdown")
    }
}

struct MarkdownPreview: NSViewRepresentable {
    let document: DiffDocument
    let collapseUnchanged: Bool
    @Environment(\.reviewPalette) private var palette

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: "debrief-image")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.underPageBackgroundColor = NSColor(Color(reviewHex: palette.background))
        if let page = context.coordinator.page {
            view.loadFileURL(page, allowingReadAccessTo: page.deletingLastPathComponent())
        } else {
            view.loadHTMLString("<p>Markdown preview unavailable.</p>", baseURL: nil)
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.update(view, document: document, palette: palette, collapseUnchanged: collapseUnchanged)
    }

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
        coordinator.cancelImages()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKURLSchemeHandler {
        let page = Bundle.module.url(forResource: "markdown", withExtension: "html", subdirectory: "Resources")
        private var ready = false
        private var lastDocument: DiffDocument?
        private var lastPalette: ReviewPalette?
        private var collapseUnchanged = false
        private var imageSources: [String: MarkdownImageSource] = [:]
        private var imageTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        private var sides: [[String: String]] = []

        func update(_ view: WKWebView, document: DiffDocument, palette: ReviewPalette, collapseUnchanged: Bool) {
            let collapseChanged = self.collapseUnchanged != collapseUnchanged
            self.collapseUnchanged = collapseUnchanged
            guard document != lastDocument || palette != lastPalette else {
                if ready, collapseChanged {
                    view.callAsyncJavaScript("globalThis.debriefCollapseMarkdown(collapseUnchanged)",
                                             arguments: ["collapseUnchanged": collapseUnchanged], in: nil, in: .page) { _ in }
                }
                return
            }
            if document != lastDocument {
                lastDocument = document
                imageSources = [:]
                sides = []
                if document.changeKind != .added {
                    appendSide(label: document.originalLabel, content: document.original, images: document.markdownBefore)
                }
                if document.changeKind != .deleted {
                    appendSide(label: document.modifiedLabel, content: document.modified, images: document.markdownAfter)
                }
            }
            lastPalette = palette
            view.underPageBackgroundColor = NSColor(Color(reviewHex: palette.background))
            render(view)
        }

        private func appendSide(label: String, content: String, images: MarkdownImageSource?) {
            var side = ["label": label, "source": content]
            if let images {
                let key = "/" + UUID().uuidString
                imageSources[key] = images
                side["imageKey"] = key
            }
            sides.append(side)
        }

        private func render(_ view: WKWebView) {
            guard ready, let palette = lastPalette else { return }
            let colors: [String: Any] = ["background": palette.background, "foreground": palette.foreground,
                                         "panel": palette.panel, "border": palette.border, "accent": palette.accent, "dark": palette.dark]
            view.callAsyncJavaScript("globalThis.debriefMarkdown({ sides, palette, collapseUnchanged })",
                                     arguments: ["sides": sides, "palette": colors, "collapseUnchanged": collapseUnchanged],
                                     in: nil, in: .page) { _ in }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            ready = true
            render(webView)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if let page, url.isFileURL, url.path == page.path { return .allow }
            if action.navigationType == .linkActivated, ["https", "http"].contains(url.scheme?.lowercased() ?? "") {
                NSWorkspace.shared.open(url)
            }
            return .cancel
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            ready = false
            cancelImages()
            webView.reload()
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            guard let url = task.request.url, url.host == "preview", let source = imageSources[url.path],
                  let reference = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value else {
                task.didFailWithError(URLError(.resourceUnavailable))
                return
            }
            let id = ObjectIdentifier(task)
            imageTasks[id] = Task { [weak self] in
                let image = try? await source.image(reference)
                guard let self, self.imageTasks.removeValue(forKey: id) != nil, !Task.isCancelled else { return }
                guard let (data, mime) = image else {
                    task.didFailWithError(URLError(.resourceUnavailable))
                    return
                }
                task.didReceive(URLResponse(url: url, mimeType: mime, expectedContentLength: data.count, textEncodingName: nil))
                task.didReceive(data)
                task.didFinish()
            }
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
            imageTasks.removeValue(forKey: ObjectIdentifier(task))?.cancel()
        }

        func cancelImages() {
            for task in imageTasks.values { task.cancel() }
            imageTasks.removeAll()
        }
    }
}
