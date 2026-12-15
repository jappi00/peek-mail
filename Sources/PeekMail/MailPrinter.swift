import AppKit
import MailCore
import MailRender
import UniformTypeIdentifiers

/// Prints the selected message or exports it (or its delivery report) as a PDF, through HTMLPrinter.
@MainActor
enum MailPrinter {
    /// Prints (⌘P) or exports (⇧⌘E) the message selected in the history, with its header above the body.
    static func printSelection(exportAsPDF: Bool) {
        let store = HistoryStore.shared
        guard let item = store.selectedItem, let message = store.cachedMessage(for: item) else {
            NSSound.beep()
            return
        }
        let title = message.subject.isEmpty ? (item.fileName as NSString).deletingPathExtension : message.subject

        var exportURL: URL?
        if exportAsPDF {
            guard let url = askForPDFLocation(name: title) else { return }
            exportURL = url
        }
        let html = MailDocument.standaloneHTML(for: message, allowRemoteContent: store.remoteContentAllowed.contains(item.id))
        HTMLPrinter.run(html: html, title: title, exportURL: exportURL, printsBackgrounds: false)
    }

    /// Asks where to save, then writes `html` as a PDF.
    static func exportPDF(html: String, suggestedName: String) {
        guard let url = askForPDFLocation(name: suggestedName) else { return }
        HTMLPrinter.run(html: html, title: suggestedName, exportURL: url, printsBackgrounds: true)
    }

    private static func askForPDFLocation(name: String) -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = safeFilename(name) + ".pdf"
        return panel.runModal() == .OK ? panel.url : nil
    }

    private static func safeFilename(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/:\\?%*|\"<>")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Mail" : String(cleaned.prefix(120))
    }
}
