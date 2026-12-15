import Foundation

/// Checks of the mail's body and attachments, all done locally. Links are inspected but never opened.
struct ContentAnalysis {
    let message: MailMessage

    private static func regex(_ pattern: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators])
    }

    private static let anchorRegex = regex(#"<a\b([^>]*)>(.*?)</a\s*>"#)
    private static let hrefRegex = regex(#"\bhref\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let imageRegex = regex(#"<img\b[^>]*>"#)
    private static let altRegex = regex(#"\balt\s*="#)
    private static let trackingPixelRegex = regex(#"\b(?:width|height)\s*=\s*["']?[01]\b"#)
    private static let activeContentRegex = regex(#"<(script|iframe|form|embed|object|applet)\b"#)
    private static let hiddenRegex = regex(#"<(style|script|head)\b.*?</\1\s*>"#)
    private static let tagRegex = regex(#"<[^>]*>"#)
    private static let domainRegex = regex(#"(?:https?://)?((?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,24})\b"#)

    private static let shorteners: Set<String> = [
        "bit.ly", "tinyurl.com", "t.co", "goo.gl", "ow.ly", "is.gd", "buff.ly", "rebrand.ly", "cutt.ly",
        "shorturl.at", "rb.gy", "t.ly", "tiny.cc", "bl.ink", "s.id", "lnkd.in",
    ]
    private static let riskyExtensions: Set<String> = [
        "exe", "scr", "bat", "cmd", "com", "pif", "vbs", "vbe", "js", "jse", "wsf", "wsh", "jar", "msi", "ps1",
        "hta", "lnk", "iso", "img", "app", "pkg", "dmg", "docm", "xlsm", "pptm",
    ]

    var checks: [DeliveryCheck] {
        var checks: [DeliveryCheck] = []
        func add(_ id: String, _ status: DeliveryCheck.Status, _ title: String, _ detail: String) {
            checks.append(DeliveryCheck(id, .content, status, title, detail))
        }
        let html = message.htmlBody ?? ""
        let text = message.textBody?.trimmed ?? ""
        guard !html.isEmpty || !text.isEmpty else {
            add("content.body", .info, "No message text", "The mail has no text or HTML body to check.")
            return checks
        }

        if html.isEmpty {
            add("content.text", .pass, "Plain text mail", "The mail has no HTML, so it shows the same everywhere.")
        } else if text.isEmpty {
            add("content.text", .warning, "No plain-text version",
                "The mail is HTML only. Spam filters prefer mails that also include a plain-text version.")
        } else {
            add("content.text", .pass, "Plain-text version included", "The mail has an HTML and a plain-text version.")
        }

        if !html.isEmpty {
            let size = html.utf8.count
            let sizeText = ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
            add("content.size", size > 102_000 ? .warning : .pass, size > 102_000 ? "HTML too large for Gmail" : "HTML size",
                size > 102_000 ? "The HTML is \(sizeText). Gmail cuts off mails over 102 KB and hides the rest behind a link."
                    : "The HTML is \(sizeText), below the 102 KB at which Gmail cuts mails off.")

            let ns = html as NSString
            let all = NSRange(location: 0, length: ns.length)
            let images = Self.imageRegex.matches(in: html, range: all).map { ns.substring(with: $0.range) }
            let visibleImages = images.filter { Self.trackingPixelRegex.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) == nil }
            let withoutAlt = visibleImages.filter { Self.altRegex.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) == nil }
            if !withoutAlt.isEmpty {
                add("content.alt", .warning, withoutAlt.count == 1 ? "1 image without alt text" : "\(withoutAlt.count) images without alt text",
                    "Alt text is shown while images are blocked and read out by screen readers.")
            }

            let visibleText = Self.visibleText(html)
            if !visibleImages.isEmpty && visibleText.count < 200 {
                add("content.images", .warning, "Mostly images",
                    "The mail has little text besides its images. Spam filters distrust mails that consist mainly of images.")
            }

            let active = Set(Self.activeContentRegex.matches(in: html, range: all).map { ns.substring(with: $0.range(at: 1)).lowercased() })
            if !active.isEmpty {
                add("content.active", .warning, "Contains \(active.sorted().map { "<\($0)>" }.joined(separator: ", "))",
                    "Mail apps remove scripts, forms and embedded frames, and spam filters count them against the mail.")
            }

            checks += linkChecks(html)
        }

        let risky = message.attachments.map(\.filename).filter { Self.riskyExtensions.contains(($0 as NSString).pathExtension.lowercased()) }
        if !risky.isEmpty {
            add("content.attachments", .warning, "Attachments that can run code",
                "\(risky.joined(separator: ", ")) can contain programs or macros. Many providers block or quarantine such files.")
        }
        return checks
    }

    private func linkChecks(_ html: String) -> [DeliveryCheck] {
        let ns = html as NSString
        var misleading: [String] = []
        var shortened: Set<String> = []
        var plainHTTP = 0
        for anchor in Self.anchorRegex.matches(in: html, range: NSRange(location: 0, length: ns.length)) {
            let attributes = ns.substring(with: anchor.range(at: 1))
            let attrNS = attributes as NSString
            guard let href = Self.hrefRegex.firstMatch(in: attributes, range: NSRange(location: 0, length: attrNS.length)) else { continue }
            let target = (1...3).lazy.map { href.range(at: $0) }.first { $0.location != NSNotFound }
                .map { attrNS.substring(with: $0) }?.replacingOccurrences(of: "&amp;", with: "&") ?? ""
            guard let url = URL(string: target.trimmed), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  let host = url.host?.lowercased() else { continue }
            if scheme == "http" { plainHTTP += 1 }
            if Self.shorteners.contains(host) { shortened.insert(host) }

            // Link text that looks like an address must lead to the same organization.
            let text = Self.visibleText(ns.substring(with: anchor.range(at: 2)))
            let textNS = text as NSString
            if let shown = Self.domainRegex.firstMatch(in: text, range: NSRange(location: 0, length: textNS.length)).map({ textNS.substring(with: $0.range(at: 1)).lowercased() }),
               shown.contains("."), text.count < 120, !HeaderAnalysis.isSameOrganization(shown, host), !Self.shorteners.contains(host),
               shown.split(separator: ".").last.map({ $0.count >= 2 && $0.allSatisfy(\.isLetter) }) == true,
               !shown.hasSuffix(".png"), !shown.hasSuffix(".jpg"), !shown.hasSuffix(".pdf") {
                misleading.append("“\(shown)” leads to \(host)")
            }
        }

        var checks: [DeliveryCheck] = []
        if !misleading.isEmpty {
            let examples = misleading.prefix(3).joined(separator: "; ") + (misleading.count > 3 ? "; …" : "")
            checks.append(DeliveryCheck("content.misleading", .content, .fail, "Links that show a different address",
                                        "The visible text names another domain than the link opens: \(examples). This is typical for phishing."))
        }
        if !shortened.isEmpty {
            checks.append(DeliveryCheck("content.shorteners", .content, .warning, "Shortened links",
                                        "Links through \(shortened.sorted().joined(separator: ", ")) hide their destination. Spam filters often distrust them."))
        }
        if plainHTTP > 0 {
            checks.append(DeliveryCheck("content.http", .content, .info, plainHTTP == 1 ? "1 unencrypted link" : "\(plainHTTP) unencrypted links",
                                        "These links use http instead of https."))
        }
        return checks
    }

    /// Text a reader sees: without head, styles, scripts and tags, with common entities decoded.
    static func visibleText(_ html: String) -> String {
        var text = html
        for regex in [hiddenRegex, tagRegex] {
            text = regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: " ")
        }
        for (entity, character) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: entity, with: character)
        }
        return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
