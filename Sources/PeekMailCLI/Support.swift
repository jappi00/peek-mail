import Foundation
import MailCore

/// Colours and wrapping on a terminal; plain text when piped or with NO_COLOR set.
enum Terminal {
    static let isTTY = isatty(STDOUT_FILENO) == 1
    static let usesColor: Bool = {
        let environment = ProcessInfo.processInfo.environment
        return isTTY && environment["NO_COLOR"] == nil && environment["TERM"] != "dumb"
    }()

    static var width: Int {
        var size = winsize()
        guard isTTY, ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0, size.ws_col > 0 else { return 100 }
        return Int(size.ws_col)
    }

    private static func style(_ text: String, _ code: String) -> String {
        usesColor ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    static func bold(_ text: String) -> String { style(text, "1") }
    static func dim(_ text: String) -> String { style(text, "2") }

    static func symbol(_ status: DeliveryCheck.Status) -> String {
        switch status {
        case .pass: style("✓", "32")
        case .warning: style("!", "33;1")
        case .fail: style("✗", "31;1")
        case .info: style("i", "2")
        }
    }

    /// Wraps at the terminal's width; piped output keeps each paragraph on one line for grep.
    static func wrap(_ text: String, indent: Int) -> String {
        let prefix = String(repeating: " ", count: indent)
        guard isTTY else { return prefix + text }
        let limit = max(40, min(width, 110)) - indent
        var lines: [String] = []
        var line = ""
        for word in text.split(separator: " ", omittingEmptySubsequences: true) {
            if !line.isEmpty && line.count + 1 + word.count > limit {
                lines.append(line)
                line = String(word)
            } else {
                line += (line.isEmpty ? "" : " ") + word
            }
        }
        if !line.isEmpty { lines.append(line) }
        return lines.map { prefix + $0 }.joined(separator: "\n")
    }

    static func error(_ message: String) {
        FileHandle.standardError.write(Data(("peekmail: " + message + "\n").utf8))
    }

    /// Progress notes go to standard error, so standard output stays clean for pipes.
    static func note(_ message: String) {
        FileHandle.standardError.write(Data((message + "\n").utf8))
    }
}

enum Files {
    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    /// A file name from a mail, made safe: no folders, no hidden files, nothing outside the target folder.
    static func safeName(_ name: String) -> String {
        // "../../etc/evil.pdf" → "evil.pdf"
        let last = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? ""
        var cleaned = last.components(separatedBy: CharacterSet(charactersIn: "/\\:\0").union(.controlCharacters)).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        cleaned = String(cleaned.prefix(200))
        return cleaned.isEmpty ? "attachment" : cleaned
    }

    /// `url`, or "name 2.ext", "name 3.ext"… when that exists.
    static func unused(_ url: URL) -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return url }
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for number in 2... {
            let candidate = folder.appendingPathComponent("\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)"))
            if !manager.fileExists(atPath: candidate.path) { return candidate }
        }
        return url
    }

    static func save(_ attachment: MailAttachment, in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = unused(folder.appendingPathComponent(safeName(attachment.filename)))
        try attachment.data.write(to: url, options: .withoutOverwriting)
        return url
    }
}

/// Readable text from an HTML body, for `show` when a mail has no plain-text part. Links keep their target.
enum PlainText {
    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    private static let hidden = regex(#"<(head|style|script|title|template)\b.*?</\1\s*>|<!--.*?-->"#)
    private static let whitespace = regex(#"\s+"#)
    private static let lineBreak = regex(#"<br\b[^>]*>"#)
    private static let blockEnd = regex(#"</(p|div|tr|table|h[1-6]|ul|ol|blockquote|pre|section|header|footer)\s*>|<(p|div|tr|table|h[1-6]|hr)\b[^>]*>"#)
    private static let listItem = regex(#"<li\b[^>]*>"#)
    private static let anchor = regex(#"<a\b[^>]*?href\s*=\s*(?:"([^"]*)"|'([^']*)')[^>]*>(.*?)</a\s*>"#)
    private static let tag = regex(#"<[^>]+>"#)
    private static let numericEntity = regex(#"&#(x[0-9a-f]+|[0-9]+);"#)
    private static let spaces = regex(#"[ \t\x{00A0}]+"#)
    private static let blankLines = regex(#"\n{3,}"#)

    private static let entities: [String: String] = [
        "nbsp": " ", "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "hellip": "…", "mdash": "—",
        "ndash": "–", "lsquo": "‘", "rsquo": "’", "ldquo": "“", "rdquo": "”", "bdquo": "„", "euro": "€",
        "copy": "©", "reg": "®", "trade": "™", "bull": "•", "middot": "·", "auml": "ä", "ouml": "ö", "uuml": "ü",
        "Auml": "Ä", "Ouml": "Ö", "Uuml": "Ü", "szlig": "ß", "eacute": "é", "egrave": "è", "zwnj": "", "zwj": "", "shy": "",
    ]

    private static func replace(_ regex: NSRegularExpression, in text: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
    }

    static func from(html: String) -> String {
        var text = replace(hidden, in: html, with: "")
        text = replace(whitespace, in: text, with: " ")

        // "text <https://target>", unless the text already is the address.
        let ns = text as NSString
        var linked = ""
        var position = 0
        for match in anchor.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            linked += ns.substring(with: NSRange(location: position, length: match.range.location - position))
            let target = [1, 2].map { match.range(at: $0) }.first { $0.location != NSNotFound }.map { ns.substring(with: $0) } ?? ""
            let inner = ns.substring(with: match.range(at: 3))
            let label = replace(tag, in: inner, with: "").trimmingCharacters(in: .whitespaces)
            let href = decode(target)
            if href.isEmpty || href.lowercased().hasPrefix("javascript:") || decode(label) == href || "mailto:" + decode(label) == href {
                linked += inner
            } else {
                // Private-use characters stand in for < > until the tags are stripped.
                linked += inner + " \u{E000}\(href)\u{E001}"
            }
            position = match.range.location + match.range.length
        }
        linked += ns.substring(from: position)

        text = replace(lineBreak, in: linked, with: "\n")
        text = replace(listItem, in: text, with: "\n• ")
        text = replace(blockEnd, in: text, with: "\n")
        text = replace(tag, in: text, with: "")
        text = decode(text)
        text = text.replacingOccurrences(of: "\u{E000}", with: "<").replacingOccurrences(of: "\u{E001}", with: ">")
        text = replace(spaces, in: text, with: " ")
        text = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        text = replace(blankLines, in: text, with: "\n\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func decode(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var result = text
        let ns = result as NSString
        for match in numericEntity.matches(in: result, range: NSRange(location: 0, length: ns.length)).reversed() {
            let value = ns.substring(with: match.range(at: 1))
            let code = value.lowercased().hasPrefix("x") ? UInt32(value.dropFirst(), radix: 16) : UInt32(value)
            let character = code.flatMap(Unicode.Scalar.init).map { String(Character($0)) } ?? ""
            result = (result as NSString).replacingCharacters(in: match.range, with: character)
        }
        for (name, character) in entities {
            result = result.replacingOccurrences(of: "&\(name);", with: character)
        }
        return result
    }
}

/// JSON for `check --json`. Keys are stable; texts are the same English sentences as in the app.
enum JSONOutput {
    static func check(mail: CLI.Loaded, analysis: HeaderAnalysis, online: OnlineReport?, verdict: DeliveryCheck.Verdict) -> [String: Any] {
        let iso = ISO8601DateFormatter()
        let message = mail.message
        var object: [String: Any] = [
            "file": mail.path,
            "subject": message.subject,
            "verdict": [
                "status": verdict.status.key,
                "title": verdict.title,
                "summary": verdict.summary,
                "problems": verdict.problems,
                "warnings": verdict.warnings,
                "passed": verdict.passed,
            ] as [String: Any],
            "checks": (analysis.checks + (online?.checks ?? [])).map { check in
                ["id": check.id, "group": check.group.key, "status": check.status.key, "title": check.title, "detail": check.detail]
            },
            "authentication": analysis.authResults.map { result -> [String: Any] in
                var entry: [String: Any] = ["method": result.method.title.lowercased(), "result": result.result]
                if let domain = result.domain { entry["domain"] = domain }
                return entry
            },
            "route": analysis.hops.map { hop -> [String: Any] in
                var entry: [String: Any] = ["tls": hop.isEncrypted]
                if let by = hop.by { entry["by"] = by }
                if let from = hop.from { entry["from"] = from }
                if let ip = hop.ip { entry["ip"] = ip }
                if let date = hop.date { entry["date"] = iso.string(from: date) }
                if let delay = hop.delay { entry["delaySeconds"] = Int(delay.rounded()) }
                return entry
            },
        ]
        object["from"] = message.from?.email ?? NSNull()
        object["date"] = message.date.map { iso.string(from: $0) } ?? NSNull()
        object["verifiedDomain"] = analysis.verifiedDomain ?? NSNull()
        if let online {
            object["online"] = [
                "date": iso.string(from: online.date),
                "records": online.records.map { ["title": $0.title, "value": $0.value] },
            ] as [String: Any]
        } else {
            object["online"] = NSNull()
        }
        return object
    }

    static func string(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else {
            return "[]"
        }
        return String(decoding: data, as: UTF8.self)
    }
}
