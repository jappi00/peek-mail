import AppKit
import WebKit

/// Prints an HTML document or saves it as a paginated PDF. Renders in an offscreen web view that may only
/// load that document: no JavaScript, redirects, frames or form submissions. Used by the app and the CLI.
@MainActor
public final class HTMLPrinter: NSObject, WKNavigationDelegate {
    /// Keeps running jobs alive until they finish.
    private static var running: [HTMLPrinter] = []

    private let window: NSWindow
    private let webView: WKWebView
    private let exportURL: URL?
    private let jobTitle: String
    private let completion: (Bool) -> Void
    private var document: WKNavigation?
    private var finished = false

    /// Shows the print panel when `exportURL` is nil, otherwise writes a PDF there without asking.
    /// Mails print like Mail does, without backgrounds; the delivery report needs its coloured labels.
    public static func run(html: String, title: String, exportURL: URL?, printsBackgrounds: Bool,
                           completion: @escaping (Bool) -> Void = { _ in }) {
        let printer = HTMLPrinter(exportURL: exportURL, jobTitle: title, printsBackgrounds: printsBackgrounds, completion: completion)
        running.append(printer)
        printer.document = printer.webView.loadHTMLString(html, baseURL: nil)
    }

    /// Writes a PDF and returns whether that worked.
    public static func exportPDF(html: String, title: String, to url: URL, printsBackgrounds: Bool) async -> Bool {
        await withCheckedContinuation { continuation in
            run(html: html, title: title, exportURL: url, printsBackgrounds: printsBackgrounds) { continuation.resume(returning: $0) }
        }
    }

    private init(exportURL: URL?, jobTitle: String, printsBackgrounds: Bool, completion: @escaping (Bool) -> Void) {
        self.exportURL = exportURL
        self.jobTitle = jobTitle
        self.completion = completion
        window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 800, height: 1000),
                          styleMask: .borderless, backing: .buffered, defer: false)
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.shouldPrintBackgrounds = printsBackgrounds
        webView = WKWebView(frame: window.contentView!.bounds, configuration: configuration)
        super.init()
        window.contentView!.addSubview(webView)
        webView.navigationDelegate = self
    }

    // Only the generated document may load; no redirects, frames or form submissions.
    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        let isDocument = navigationAction.request.url?.scheme?.lowercased() == "about"
            && (navigationAction.targetFrame?.isMainFrame ?? false)
        decisionHandler(isDocument ? .allow : .cancel)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard navigation === document else { return }
        // Give inline images a moment to lay out before paginating.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.runPrintOperation() }
    }

    // Blocked navigations (a meta refresh, say) fail too; only the document's own load counts.
    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === document { finish(success: false) }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === document { finish(success: false) }
    }

    private func runPrintOperation() {
        let info: NSPrintInfo
        if let exportURL {
            info = NSPrintInfo(dictionary: [.jobSavingURL: exportURL])
            info.jobDisposition = .save
        } else {
            info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        }
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isVerticallyCentered = false
        info.topMargin = 36
        info.bottomMargin = 36
        info.leftMargin = 36
        info.rightMargin = 36

        let operation = webView.printOperation(with: info)
        operation.jobTitle = jobTitle
        operation.showsPrintPanel = exportURL == nil
        operation.showsProgressPanel = exportURL == nil
        operation.view?.frame = webView.bounds
        let parent = NSApp.keyWindow ?? NSApp.mainWindow ?? window
        operation.runModal(for: parent, delegate: self,
                           didRun: #selector(printOperationDidRun(_:success:contextInfo:)), contextInfo: nil)
    }

    @objc private func printOperationDidRun(_ operation: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        finish(success: success)
    }

    private func finish(success: Bool) {
        guard !finished else { return }
        finished = true
        Self.running.removeAll { $0 === self }
        completion(success)
    }
}
