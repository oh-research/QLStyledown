//
//  PreviewViewController.swift
//  qlstyledownPreview
//

import Cocoa
import Quartz
import WebKit
import UniformTypeIdentifiers
import os

/// View-based Quick Look preview controller.
///
/// The Markdown→HTML rendering pipeline (markdown-it, KaTeX, Mermaid, …) runs as
/// JavaScript inside the page, so the preview must own a `WKWebView` that executes
/// scripts. A data-based `QLPreviewReply` is rendered by a system web view that does
/// not run the extension's JavaScript, which left the preview blank and made Quick
/// Look fall back to the raw plain-text view.
final class PreviewViewController: NSViewController, QLPreviewingController {

    private static let logger = Logger(
        subsystem: "com.ohresearch.qlstyledown",
        category: "preview"
    )

    private var webView: WKWebView!

    override func loadView() {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(
            frame: NSRect(x: 0, y: 0, width: 800, height: 1000),
            configuration: configuration
        )
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        self.webView = webView
        self.view = webView
        self.preferredContentSize = NSSize(width: 800, height: 1000)
    }

    // MARK: - Preview (view-based)

    func preparePreviewOfFile(at url: URL) async throws {
        let rawMarkdown = try readMarkdownFile(at: url)
        let (frontmatter, markdown) = parseFrontmatter(rawMarkdown)

        guard let data = markdown.data(using: .utf8) else {
            throw PreviewError.encodingFailed
        }

        let bundle = Bundle(for: type(of: self))
        let html = try assembleHTML(
            bundle: bundle,
            base64: data.base64EncodedString(),
            userCSS: loadUserCSS(frontmatter: frontmatter, mdDirectory: url.deletingLastPathComponent())
        )

        // WKWebView runs inline scripts only for content loaded from a real origin,
        // so write the assembled page to a temp file and load it via file URL.
        let tempHTML = FileManager.default.temporaryDirectory
            .appendingPathComponent("qlstyledown-preview.html")
        try html.write(to: tempHTML, atomically: true, encoding: .utf8)

        webView.loadFileURL(tempHTML, allowingReadAccessTo: tempHTML.deletingLastPathComponent())
    }

    // MARK: - HTML assembly

    private func assembleHTML(bundle: Bundle, base64: String, userCSS: String) throws -> String {
        guard let template = loadResource(bundle: bundle, name: "template", ext: "html") else {
            throw PreviewError.templateNotFound
        }
        guard let defaultCSS = loadResource(bundle: bundle, name: "default", ext: "css") else {
            throw PreviewError.cssNotFound
        }
        guard let markdownItJS = loadResource(bundle: bundle, name: "markdown-it.min", ext: "js") else {
            throw PreviewError.jsNotFound
        }

        let highlightCSS = buildHighlightCSS(bundle: bundle)

        let substitutions: [(String, String, EscapeType)] = [
            ("{{DEFAULT_CSS}}", defaultCSS, .style),
            ("{{HIGHLIGHT_CSS}}", highlightCSS, .style),
            ("{{USER_CSS}}", userCSS, .style),
            ("{{KATEX_CSS}}", loadResource(bundle: bundle, name: "katex.min", ext: "css") ?? "", .style),
            ("{{MARKDOWN_IT_JS}}", markdownItJS, .script),
            ("{{HIGHLIGHT_JS}}", loadResource(bundle: bundle, name: "highlight.min", ext: "js") ?? "", .script),
            ("{{KATEX_JS}}", loadResource(bundle: bundle, name: "katex.min", ext: "js") ?? "", .script),
            ("{{TEXMATH_JS}}", loadResource(bundle: bundle, name: "markdown-it-texmath.min", ext: "js") ?? "", .script),
            ("{{DOMPURIFY_JS}}", loadResource(bundle: bundle, name: "purify.min", ext: "js") ?? "", .script),
            ("{{MERMAID_JS}}", loadResource(bundle: bundle, name: "mermaid.min", ext: "js") ?? "", .script),
            ("{{MARKDOWN_BASE64}}", base64, .none),
        ]

        var html = template
        for (placeholder, content, escape) in substitutions {
            html = html.replacingOccurrences(of: placeholder, with: escaped(content, type: escape))
        }
        return html
    }

    // MARK: - Bundle resources

    private func loadResource(bundle: Bundle, name: String, ext: String) -> String? {
        guard let url = bundle.url(forResource: name, withExtension: ext) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func buildHighlightCSS(bundle: Bundle) -> String {
        let light = loadResource(bundle: bundle, name: "highlight-github", ext: "css") ?? ""
        let dark = loadResource(bundle: bundle, name: "highlight-github-dark", ext: "css") ?? ""
        return light + "\n@media (prefers-color-scheme: dark) {\n" + dark + "\n}\n"
    }

    // MARK: - Injection guard

    private enum EscapeType { case style, script, none }

    private func escaped(_ content: String, type: EscapeType) -> String {
        switch type {
        case .style:  return content.replacingOccurrences(of: "</style>", with: "<\\/style>")
        case .script: return content.replacingOccurrences(of: "</script>", with: "<\\/script>")
        case .none:   return content
        }
    }

    // MARK: - Frontmatter parsing

    private func parseFrontmatter(_ text: String) -> (css: String?, body: String) {
        let lines = text.components(separatedBy: .newlines)

        guard !lines.isEmpty, lines[0].trimmingCharacters(in: .whitespaces) == "---" else {
            return (nil, text)
        }

        var endIndex: Int?
        for i in 1..<lines.count {
            if lines[i].trimmingCharacters(in: .whitespaces) == "---" {
                endIndex = i
                break
            }
        }

        guard let end = endIndex else { return (nil, text) }

        var cssValue: String?
        for i in 1..<end {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.lowercased().hasPrefix("css:") {
                let value = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { cssValue = value }
                break
            }
        }

        let body = lines[(end + 1)...].joined(separator: "\n")
        return (cssValue, body)
    }

    // MARK: - CSS resolution (priority order)

    private func loadUserCSS(frontmatter: String?, mdDirectory: URL) -> String {
        if let cssFilename = frontmatter {
            let cssURL = mdDirectory.appendingPathComponent(cssFilename)
            if let css = try? String(contentsOf: cssURL, encoding: .utf8) { return css }
        }

        let localCSS = mdDirectory.appendingPathComponent("style.css")
        if let css = try? String(contentsOf: localCSS, encoding: .utf8) { return css }

        if let containerCSS = AppGroupConstants.containerCSSURL,
           let css = try? String(contentsOf: containerCSS, encoding: .utf8) { return css }

        return ""
    }

    // MARK: - Markdown file reading (encoding fallback)

    private func readMarkdownFile(at url: URL) throws -> String {
        let rawData = try Data(contentsOf: url)

        if rawData.starts(with: [0xEF, 0xBB, 0xBF]),
           let text = String(data: Data(rawData.dropFirst(3)), encoding: .utf8) { return text }
        if rawData.starts(with: [0xFF, 0xFE]),
           let text = String(data: rawData, encoding: .utf16LittleEndian) { return text }
        if rawData.starts(with: [0xFE, 0xFF]),
           let text = String(data: rawData, encoding: .utf16BigEndian) { return text }

        if let text = String(data: rawData, encoding: .utf8) { return text }

        let cfEncoding = CFStringConvertEncodingToNSStringEncoding(
            CFStringEncoding(CFStringEncodings.EUC_KR.rawValue)
        )
        if let text = String(data: rawData, encoding: String.Encoding(rawValue: cfEncoding)) { return text }

        throw PreviewError.unsupportedEncoding
    }
}

// MARK: - WKNavigationDelegate (load diagnostics)

extension PreviewViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Self.logger.error("preview navigation failed: \(error.localizedDescription, privacy: .public)")
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        Self.logger.error("preview provisional navigation failed: \(error.localizedDescription, privacy: .public)")
    }
}

// MARK: - Errors

enum PreviewError: Error, LocalizedError {
    case encodingFailed
    case templateNotFound
    case cssNotFound
    case jsNotFound
    case unsupportedEncoding

    var errorDescription: String? {
        switch self {
        case .encodingFailed:      return "Failed to encode markdown as UTF-8"
        case .templateNotFound:    return "template.html not found in bundle"
        case .cssNotFound:         return "default.css not found in bundle"
        case .jsNotFound:          return "markdown-it.min.js not found in bundle"
        case .unsupportedEncoding: return "Unsupported file encoding"
        }
    }
}
