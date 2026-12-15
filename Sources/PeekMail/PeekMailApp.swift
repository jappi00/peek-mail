import AppKit
import SwiftUI

@main
struct PeekMailApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = HistoryStore.shared
    @ObservedObject private var updater = AppUpdater.shared

    var body: some Scene {
        Window("Peek Mail", id: "main") {
            ContentView()
                .environment(store)
                .frame(minWidth: 860, minHeight: 500)
        }
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Peek Mail") { AppInfo.showAboutPanel() }
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
                Divider()
                Button("Install Command Line Tool…") { CommandLineTool.install() }
            }
            CommandGroup(replacing: .help) {
                Link("Peek Mail Website", destination: AppInfo.website)
                Link("Contact Support…", destination: AppInfo.supportMail)
                Divider()
                Link("Report an Issue on GitHub", destination: AppInfo.issues)
                Link("Source Code", destination: AppInfo.sourceCode)
            }
            CommandGroup(replacing: .newItem) {
                Button("Open…") { store.presentOpenPanel() }
                    .keyboardShortcut("o")
            }
            CommandGroup(after: .newItem) {
                Button("Clear History…", role: .destructive) { store.isConfirmingClear = true }
                    .disabled(store.items.isEmpty)
            }
            CommandGroup(replacing: .printItem) {
                Button("Export as PDF…") { MailPrinter.printSelection(exportAsPDF: true) }
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                    .disabled(store.selectedItem == nil)
                Button("Print…") { MailPrinter.printSelection(exportAsPDF: false) }
                    .keyboardShortcut("p")
                    .disabled(store.selectedItem == nil)
            }
        }

        Settings {
            SettingsView()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()

        // Launch argument `-PeekMailWindowSize 1200x760` gives screenshots a consistent window size.
        if let value = UserDefaults.standard.string(forKey: "PeekMailWindowSize") {
            let parts = value.split(separator: "x").compactMap { Double($0) }
            if parts.count == 2 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    guard let window = NSApp.windows.first(where: { $0.isVisible }) else { return }
                    window.setContentSize(NSSize(width: parts[0], height: parts[1]))
                    window.center()
                }
            }
        }

        // Launch argument `-PeekMailFocusContent YES` moves keyboard focus from the history list to the
        // message or source text, so screenshots show the gray (unfocused) sidebar selection.
        if UserDefaults.standard.bool(forKey: "PeekMailFocusContent") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let window = NSApp.windows.first(where: { $0.isVisible }), let root = window.contentView else { return }
                if let target = Self.firstView(in: root, where: { view in
                    view is NonDropWebView || ((view as? NSTextView).map { !$0.isFieldEditor } ?? false)
                }) {
                    window.makeFirstResponder(target)
                } else {
                    // Views without text (Analysis) have nothing to focus; just leave the search field.
                    window.makeFirstResponder(nil)
                }
            }
        }

        // Ask about automatic update checks once the main window is on screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            AppUpdater.shared.askAboutAutomaticChecksIfNeeded()
        }
    }

    /// Called when files are opened from Finder (double-click, "Open With", dropping on the Dock icon).
    func application(_ application: NSApplication, open urls: [URL]) {
        HistoryStore.shared.open(urls)
        NSApp.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private static func firstView(in view: NSView, where matches: (NSView) -> Bool) -> NSView? {
        if matches(view) { return view }
        for subview in view.subviews {
            if let found = firstView(in: subview, where: matches) { return found }
        }
        return nil
    }
}
