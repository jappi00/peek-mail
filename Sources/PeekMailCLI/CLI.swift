import AppKit
import Foundation
import MailCore
import MailRender

/// Exit status: 0 = fine, 1 = `check` found a problem (or a warning with --strict), 2 = usage or file error.
enum ExitStatus {
    static let ok: Int32 = 0
    static let problems: Int32 = 1
    static let error: Int32 = 2
}

struct UsageError: Error {
    var message: String
}

/// Parsed command line: the command, its files, flags and options with a value.
struct Invocation {
    var command: String
    var files: [String] = []
    var flags: Set<String> = []
    var values: [String: String] = [:]

    /// Options each command accepts; `true` means the option takes a value.
    static let options: [String: [String: Bool]] = [
        "check": ["--online": false, "--json": false, "--pdf": true, "--strict": false, "--quiet": false],
        "show": ["--html": false],
        "headers": ["--raw": false],
        "attachments": ["--save": true, "--all": false],
        "pdf": ["--output": true],
        "open": [:],
    ]
    static let aliases = ["-o": "--output", "-q": "--quiet"]

    init(_ arguments: [String]) throws {
        guard let command = arguments.first else { throw UsageError(message: "") }
        guard let known = Self.options[command] else {
            throw UsageError(message: "Unknown command “\(command)”.")
        }
        self.command = command
        var rest = arguments.dropFirst()[...]
        var onlyFiles = false
        while let argument = rest.popFirst() {
            if onlyFiles || argument == "-" || !argument.hasPrefix("-") {
                files.append(argument)
            } else if argument == "--" {
                onlyFiles = true
            } else {
                var name = Self.aliases[argument] ?? argument
                var inlineValue: String?
                if let equals = name.firstIndex(of: "="), name.hasPrefix("--") {
                    inlineValue = String(name[name.index(after: equals)...])
                    name = String(name[..<equals])
                }
                guard let takesValue = known[name] else {
                    throw UsageError(message: "\(command) doesn't know the option \(argument).")
                }
                if takesValue {
                    guard let value = inlineValue ?? rest.popFirst() else {
                        throw UsageError(message: "\(name) needs a value.")
                    }
                    values[name] = value
                } else {
                    flags.insert(name)
                }
            }
        }
        guard !files.isEmpty else { throw UsageError(message: "\(command) needs at least one mail file.") }
    }
}

@MainActor
enum CLI {
    static let usage = """
    Usage: peekmail <command> [options] <file>…

    Reads .eml, .emlx, .msg and winmail.dat files. Use - to read a mail from standard input.

    Commands:
      check         Delivery checklist: sender, SPF, DKIM and DMARC, sending server, the
                    Gmail, Yahoo and Microsoft requirements, and the content
          --online      also check DNS records, reverse DNS and blocklists (sends only the
                        sender's domain names and the sending server's IP address)
          --pdf PATH    save a PDF report (a folder when checking several files)
          --json        print JSON: an array with one object per file
          --quiet, -q   print only the verdict
          --strict      exit with 1 on warnings too
      show          Sender, recipients, date, attachments and the text of the mail
          --html        print the HTML body instead of the text
      headers       All headers, decoded
          --raw         without decoding
      attachments   List attachments
          --save DIR    save them to DIR
          --all         include inline images
      pdf           Save the mail as a PDF, like File → Export as PDF in Peek Mail
          --output PATH, -o PATH
                        where to save (a folder for several files); default: next to the mail
      open          Open the files in Peek Mail

    Exit status: 0 when fine, 1 when check finds a problem, 2 on errors.
    Links in mails are never opened, and nothing is sent anywhere except the DNS
    lookups of check --online.
    """

    nonisolated static func needsAppKit(_ arguments: [String]) -> Bool {
        arguments.first == "pdf" || (arguments.first == "check" && arguments.contains { $0 == "--pdf" || $0.hasPrefix("--pdf=") })
    }

    static func main(_ arguments: [String]) async -> Int32 {
        switch arguments.first {
        case nil, "help", "-h", "--help":
            print(usage)
            return arguments.isEmpty ? ExitStatus.error : ExitStatus.ok
        case "--version", "-v", "version":
            print("peekmail \(appVersion)")
            return ExitStatus.ok
        default:
            break
        }
        if arguments.dropFirst().contains(where: { $0 == "-h" || $0 == "--help" }) {
            print(usage)
            return ExitStatus.ok
        }
        do {
            let invocation = try Invocation(arguments)
            switch invocation.command {
            case "check": return await check(invocation)
            case "show": return show(invocation)
            case "headers": return headers(invocation)
            case "attachments": return attachments(invocation)
            case "pdf": return await pdf(invocation)
            default: return open(invocation)
            }
        } catch let error as UsageError {
            if !error.message.isEmpty { Terminal.error(error.message) }
            Terminal.error("Run “peekmail help” for the commands and options.")
            return ExitStatus.error
        } catch {
            Terminal.error(error.localizedDescription)
            return ExitStatus.error
        }
    }

    // MARK: - Reading mails

    struct Loaded {
        var path: String
        var name: String
        var message: MailMessage
    }

    static func load(_ path: String) -> Loaded? {
        do {
            let data: Data
            if path == "-" {
                data = FileHandle.standardInput.readDataToEndOfFile()
            } else {
                data = try Data(contentsOf: URL(fileURLWithPath: path))
            }
            let name = path == "-" ? "stdin" : (path as NSString).lastPathComponent
            return Loaded(path: path, name: name, message: try MailParser.parse(data: data))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            Terminal.error("\(path): no such file")
        } catch {
            Terminal.error("\(path): \(error.localizedDescription)")
        }
        return nil
    }

    // MARK: - check

    static func check(_ invocation: Invocation) async -> Int32 {
        let json = invocation.flags.contains("--json")
        let quiet = invocation.flags.contains("--quiet")
        let strict = invocation.flags.contains("--strict")
        var status = ExitStatus.ok
        var objects: [[String: Any]] = []
        var first = true

        for path in invocation.files {
            guard let mail = load(path) else {
                status = ExitStatus.error
                continue
            }
            let analysis = HeaderAnalysis(message: mail.message)
            var online: OnlineReport?
            var onlineSkipped = false
            if invocation.flags.contains("--online") {
                let input = OnlineChecks.Input(analysis: analysis, message: mail.message)
                if input.canRun {
                    online = await OnlineChecks.run(input, resolver: SystemDNSResolver())
                } else {
                    onlineSkipped = true
                }
            }
            let verdict = analysis.verdict(adding: online)
            if status != ExitStatus.error, verdict.status == .fail || (strict && verdict.status == .warning) {
                status = ExitStatus.problems
            }

            if let pdfPath = invocation.values["--pdf"] {
                do {
                    let url = try outputURL(pdfPath, for: mail, suffix: " report", single: invocation.files.count == 1)
                    let html = AnalysisReport.html(analysis: analysis, message: mail.message, online: online, fileName: mail.name)
                    if await HTMLPrinter.exportPDF(html: html, title: mail.name, to: url, printsBackgrounds: true) {
                        if !json && !quiet { Terminal.note("Saved \(url.path)") }
                    } else {
                        Terminal.error("\(mail.path): couldn't write the PDF to \(url.path)")
                        status = ExitStatus.error
                    }
                } catch {
                    Terminal.error("\(error.localizedDescription)")
                    status = ExitStatus.error
                }
            }

            if json {
                objects.append(JSONOutput.check(mail: mail, analysis: analysis, online: online, verdict: verdict))
            } else if quiet {
                print("\(Terminal.symbol(verdict.status)) \(mail.name): \(verdict.title) (\(verdict.summary))")
            } else {
                if !first { print("") }
                printChecklist(mail: mail, analysis: analysis, online: online, verdict: verdict,
                               onlineRequested: invocation.flags.contains("--online"), onlineSkipped: onlineSkipped)
            }
            first = false
        }
        if json { print(JSONOutput.string(objects)) }
        return status
    }

    private static func printChecklist(mail: Loaded, analysis: HeaderAnalysis, online: OnlineReport?, verdict: DeliveryCheck.Verdict,
                                       onlineRequested: Bool, onlineSkipped: Bool) {
        let message = mail.message
        print(Terminal.bold(mail.name) + (message.subject.isEmpty ? "" : Terminal.dim(" · ") + message.subject))
        if let from = message.from { print(Terminal.dim("From " + from.formatted)) }
        print("")
        print("\(Terminal.symbol(verdict.status)) " + Terminal.bold(verdict.title))
        var summary = verdict.summary
        if let domain = analysis.verifiedDomain { summary += ". Sender verified: \(domain)" }
        if !onlineRequested { summary += ". Add --online for DNS and blocklist checks" }
        if onlineSkipped { summary += ". Online checks skipped: no sender domain or server address found" }
        print(Terminal.wrap(summary + ".", indent: 2))

        let checks = analysis.checks + (online?.checks ?? [])
        for group in DeliveryCheck.Group.allCases {
            let rows = checks.filter { $0.group == group }
            guard !rows.isEmpty else { continue }
            print("")
            print(Terminal.bold(group.rawValue))
            for check in rows {
                print("  \(Terminal.symbol(check.status)) \(check.title)")
                print(Terminal.dim(Terminal.wrap(check.detail, indent: 4)))
            }
        }

        if !analysis.hops.isEmpty {
            print("")
            print(Terminal.bold("Delivery route") + (analysis.totalTime.map { Terminal.dim(" · " + HeaderAnalysis.duration($0)) } ?? ""))
            for (index, hop) in analysis.hops.enumerated() {
                var line = "  \(index + 1). \(hop.by ?? "?")"
                let source = [hop.from, hop.ip.map { "[\($0)]" }].compactMap { $0 }.joined(separator: " ")
                if !source.isEmpty { line += Terminal.dim(" from \(source)") }
                if hop.isEncrypted { line += Terminal.dim(" · TLS") }
                if let delay = hop.delay { line += Terminal.dim(" · \(HeaderAnalysis.delayText(delay))") }
                print(line)
            }
        }
    }

    /// Where a PDF goes: `path` itself for one mail when it names a .pdf file, otherwise a file inside the folder `path`.
    static func outputURL(_ path: String, for mail: Loaded, suffix: String, single: Bool) throws -> URL {
        let expanded = (path as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory)
        if single && !isDirectory.boolValue && expanded.lowercased().hasSuffix(".pdf") {
            return URL(fileURLWithPath: expanded).absoluteURL
        }
        if !exists {
            try FileManager.default.createDirectory(atPath: expanded, withIntermediateDirectories: true)
        }
        return URL(fileURLWithPath: expanded).absoluteURL.appendingPathComponent(Files.safeName(baseName(mail) + suffix + ".pdf"))
    }

    static func baseName(_ mail: Loaded) -> String {
        if mail.path == "-" {
            return Files.safeName(mail.message.subject.isEmpty ? "mail" : String(mail.message.subject.prefix(80)))
        }
        return (mail.name as NSString).deletingPathExtension
    }

    // MARK: - show, headers, attachments

    static func show(_ invocation: Invocation) -> Int32 {
        var status = ExitStatus.ok
        for (index, path) in invocation.files.enumerated() {
            guard let mail = load(path) else {
                status = ExitStatus.error
                continue
            }
            if index > 0 { print("\n" + String(repeating: "─", count: min(Terminal.width, 60)) + "\n") }
            let message = mail.message
            func field(_ name: String, _ value: String) {
                guard !value.isEmpty else { return }
                print(Terminal.bold(name + ":") + " " + value)
            }
            field("Subject", message.subject)
            field("From", message.from?.formatted ?? "")
            field("To", message.to.map(\.formatted).joined(separator: ", "))
            field("Cc", message.cc.map(\.formatted).joined(separator: ", "))
            field("Bcc", message.bcc.map(\.formatted).joined(separator: ", "))
            field("Date", message.date?.formatted(date: .abbreviated, time: .standard) ?? "")
            field("Attachments", message.visibleAttachments.map { "\($0.filename) (\(Files.size($0.data.count)))" }.joined(separator: ", "))
            print("")
            if invocation.flags.contains("--html") {
                print(message.htmlBody ?? "")
            } else if let text = message.textBody, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                print(text.trimmingCharacters(in: .newlines))
            } else if let html = message.htmlBody {
                print(PlainText.from(html: html))
            } else {
                print(Terminal.dim("(no text)"))
            }
        }
        return status
    }

    static func headers(_ invocation: Invocation) -> Int32 {
        var status = ExitStatus.ok
        for (index, path) in invocation.files.enumerated() {
            guard let mail = load(path) else {
                status = ExitStatus.error
                continue
            }
            if invocation.files.count > 1 { print((index > 0 ? "\n" : "") + Terminal.bold("==> \(mail.name) <==")) }
            for header in mail.message.headers {
                let value = invocation.flags.contains("--raw") ? header.value : header.decodedValue
                print(Terminal.bold(header.name + ":") + " " + value)
            }
        }
        return status
    }

    static func attachments(_ invocation: Invocation) -> Int32 {
        var status = ExitStatus.ok
        let saveDirectory = invocation.values["--save"].map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath).absoluteURL.standardizedFileURL }
        for path in invocation.files {
            guard let mail = load(path) else {
                status = ExitStatus.error
                continue
            }
            let visible = Set(mail.message.visibleAttachments.map(\.id))
            let attachments = mail.message.attachments.filter { invocation.flags.contains("--all") || visible.contains($0.id) }
            if invocation.files.count > 1 { print(Terminal.bold("==> \(mail.name) <==")) }
            if attachments.isEmpty {
                print(Terminal.dim("No attachments" + (invocation.flags.contains("--all") || mail.message.attachments.isEmpty ? "" : " (--all shows inline images)")))
                continue
            }
            for attachment in attachments {
                var line = "\(attachment.filename)  " + Terminal.dim("\(Files.size(attachment.data.count))  \(attachment.mimeType)")
                if !visible.contains(attachment.id) { line += Terminal.dim("  inline") }
                if let saveDirectory {
                    do {
                        let url = try Files.save(attachment, in: saveDirectory)
                        line += Terminal.dim("  → \(url.path)")
                    } catch {
                        Terminal.error("\(attachment.filename): \(error.localizedDescription)")
                        status = ExitStatus.error
                    }
                }
                print(line)
            }
        }
        return status
    }

    // MARK: - pdf, open

    static func pdf(_ invocation: Invocation) async -> Int32 {
        var status = ExitStatus.ok
        for path in invocation.files {
            guard let mail = load(path) else {
                status = ExitStatus.error
                continue
            }
            let url: URL
            do {
                if let output = invocation.values["--output"] {
                    url = try outputURL(output, for: mail, suffix: "", single: invocation.files.count == 1)
                } else {
                    // Next to the mail, never over an existing file.
                    let folder = path == "-" ? FileManager.default.currentDirectoryPath : (path as NSString).deletingLastPathComponent
                    url = Files.unused(URL(fileURLWithPath: folder.isEmpty ? "." : folder).absoluteURL.standardizedFileURL.appendingPathComponent(baseName(mail) + ".pdf"))
                }
            } catch {
                Terminal.error(error.localizedDescription)
                status = ExitStatus.error
                continue
            }
            // Remote content stays blocked, as in the app by default.
            let html = MailDocument.standaloneHTML(for: mail.message)
            if await HTMLPrinter.exportPDF(html: html, title: mail.message.subject, to: url, printsBackgrounds: false) {
                print(url.path)
            } else {
                Terminal.error("\(mail.path): couldn't write the PDF to \(url.path)")
                status = ExitStatus.error
            }
        }
        return status
    }

    static func open(_ invocation: Invocation) -> Int32 {
        var urls: [URL] = []
        for path in invocation.files {
            let expanded = (path as NSString).expandingTildeInPath
            guard path != "-", FileManager.default.fileExists(atPath: expanded) else {
                Terminal.error(path == "-" ? "open needs files, not standard input" : "\(path): no such file")
                return ExitStatus.error
            }
            urls.append(URL(fileURLWithPath: expanded))
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = (appBundle.map { ["-a", $0.path] } ?? ["-b", "ing.oesterl.peekmail"]) + urls.map(\.path)
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0 ? ExitStatus.ok : ExitStatus.error
        } catch {
            Terminal.error("Couldn't open Peek Mail: \(error.localizedDescription)")
            return ExitStatus.error
        }
    }

    // MARK: - The app around the tool

    /// Peek Mail.app, when this tool runs from its Contents/Helpers (also through the /usr/local/bin link).
    static var appBundle: URL? {
        guard let executable = Bundle.main.executableURL?.resolvingSymlinksInPath() else { return nil }
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    static var appVersion: String {
        guard let app = appBundle, let info = Bundle(url: app)?.infoDictionary,
              let version = info["CFBundleShortVersionString"] as? String else { return "(development build)" }
        return version + (info["CFBundleVersion"].map { " (\($0))" } ?? "")
    }
}
