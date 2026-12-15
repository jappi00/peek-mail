import AppKit

/// Installs the `peekmail` command: a link in /usr/local/bin to the tool inside the app, so it updates with the app.
@MainActor
enum CommandLineTool {
    static let linkPath = "/usr/local/bin/peekmail"
    static var toolPath: String { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/peekmail").path }

    private static var linkTarget: String? {
        try? FileManager.default.destinationOfSymbolicLink(atPath: linkPath)
    }

    static var isInstalled: Bool { linkTarget == toolPath }

    static func install() {
        let bundlePath = Bundle.main.bundlePath
        // A link into a translocated copy or a disk image breaks as soon as that copy goes away.
        if bundlePath.contains("/AppTranslocation/") || bundlePath.hasPrefix("/Volumes/") {
            alert("Move Peek Mail to Applications first",
                  "The command links to this copy of Peek Mail, which macOS runs from a temporary place. Drag Peek Mail into the Applications folder, open it from there and try again.")
            return
        }
        guard FileManager.default.isExecutableFile(atPath: toolPath) else {
            alert("The command isn't part of this build", "Peek Mail couldn't find \(toolPath).")
            return
        }
        if isInstalled {
            let answer = alert("The peekmail command is installed", usage, buttons: ["OK", "Remove Command"])
            if answer == .alertSecondButtonReturn { uninstall() }
            return
        }
        // Something else already uses the name: ask before replacing it.
        if FileManager.default.fileExists(atPath: linkPath) || linkTarget != nil {
            let current = linkTarget.map { "a link to \($0)" } ?? "a file"
            let answer = alert("Replace the existing peekmail command?", "\(linkPath) is \(current).", buttons: ["Replace", "Cancel"])
            guard answer == .alertFirstButtonReturn else { return }
        }

        let quotedTool = shellQuote(toolPath)
        if run(privileged: false, "/bin/mkdir -p /usr/local/bin && /bin/ln -sfn \(quotedTool) \(linkPath)")
            || run(privileged: true, "/bin/mkdir -p /usr/local/bin && /bin/ln -sfn \(quotedTool) \(linkPath)") {
            if isInstalled {
                alert("The peekmail command is installed", usage)
            } else {
                alert("The command couldn't be installed", "Peek Mail couldn't create \(linkPath).")
            }
        }
    }

    private static func uninstall() {
        // Only ever removes the link to this app's tool.
        guard isInstalled else { return }
        if run(privileged: false, "/bin/rm \(linkPath)") || run(privileged: true, "/bin/rm \(linkPath)") {
            if !FileManager.default.fileExists(atPath: linkPath) && linkTarget == nil {
                alert("The peekmail command was removed", "You can install it again from the Peek Mail menu.")
            }
        }
    }

    private static let usage = """
    Open Terminal and try:

    peekmail check mail.eml
    peekmail check --online --pdf report.pdf mail.eml
    peekmail show mail.msg
    peekmail attachments --save ~/Desktop winmail.dat

    Run “peekmail help” for all commands.
    """

    /// Runs a shell command; with `privileged`, macOS asks for an administrator's password first.
    /// Returns false when it failed or the user cancelled the password prompt.
    private static func run(privileged: Bool, _ command: String) -> Bool {
        if !privileged {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }
        let escaped = command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let source = "do shell script \"\(escaped)\" with prompt \"Peek Mail wants to install the peekmail command in /usr/local/bin.\" with administrator privileges"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        return error == nil
    }

    private static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    @discardableResult
    private static func alert(_ title: String, _ text: String, buttons: [String] = ["OK"]) -> NSApplication.ModalResponse {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        for button in buttons { alert.addButton(withTitle: button) }
        return alert.runModal()
    }
}
