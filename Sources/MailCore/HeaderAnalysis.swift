import Foundation

/// What a mail's headers say about its route, its authentication and its sender.
public struct HeaderAnalysis: Sendable {
    /// One server that accepted the mail, parsed from a `Received` header.
    public struct Hop: Sendable {
        /// Name the sending side gave for itself.
        public var from: String?
        /// IP address the receiving server saw.
        public var ip: String?
        /// Server that accepted the mail and wrote the header.
        public var by: String?
        public var transport: String?
        /// The header mentions TLS. `false` only means it doesn't say so.
        public var isEncrypted = false
        public var date: Date?
        /// Time since the previous hop with a date; negative when the servers' clocks disagree.
        public var delay: TimeInterval?
    }

    public enum Method: String, CaseIterable, Sendable {
        case spf, dkim, dmarc, arc, compauth

        public var title: String {
            self == .compauth ? "Composite" : rawValue.uppercased()
        }
    }

    public enum Verdict: Sendable {
        case pass, fail, neutral

        init(result: String) {
            switch result {
            case "pass", "bestguesspass": self = .pass
            case "fail", "softfail", "hardfail", "permerror": self = .fail
            default: self = .neutral
            }
        }
    }

    /// One `method=result` entry as reported by the receiving server.
    public struct AuthResult: Sendable {
        public var method: Method
        public var result: String
        /// Domain the check was about.
        public var domain: String?
        /// The server's own remark, e.g. "p=REJECT dis=NONE".
        public var comment: String?
        public var verdict: Verdict { Verdict(result: result) }
    }

    public struct Finding: Sendable {
        public enum Severity: Sendable { case warning, notice }
        public var severity: Severity
        public var title: String
        public var detail: String
    }

    /// Oldest first, i.e. from the sender to the recipient.
    public private(set) var hops: [Hop] = []
    public private(set) var authResults: [AuthResult] = []
    /// Server that performed the authentication checks, if it named itself.
    public private(set) var authServer: String?
    /// Domain of the From address if DMARC, or a matching SPF or DKIM result, confirms it.
    public private(set) var verifiedDomain: String?
    /// Most important first.
    public private(set) var findings: [Finding] = []

    /// Time between the first and the last server.
    public var totalTime: TimeInterval? {
        let dates = hops.compactMap(\.date)
        guard dates.count > 1 else { return nil }
        return max(0, dates[dates.count - 1].timeIntervalSince(dates[0]))
    }

    public init(message: MailMessage) {
        let headers = message.headers
        guard !headers.isEmpty else { return }
        hops = Self.hops(from: headers)
        (authResults, authServer) = Self.authentication(from: headers)
        evaluate(headers: headers, message: message)
    }

    // MARK: - Received

    private static func hops(from headers: [MailHeader]) -> [Hop] {
        var hops = values(of: "received", in: headers).reversed().map(parseReceived)
        var previous: Date?
        for index in hops.indices {
            guard let date = hops[index].date else { continue }
            if let previous { hops[index].delay = date.timeIntervalSince(previous) }
            previous = date
        }
        return hops
    }

    private static let tlsRegex = try! NSRegularExpression(pattern: #"TLSv?\d|TLS_|SSLv\d"#, options: .caseInsensitive)
    private static let receivedKeywords: Set<String> = ["from", "by", "via", "with", "id", "for"]

    /// Parses `from A (rdns [ip]) by B (software) with ESMTPS id X for <y>; date`.
    static func parseReceived(_ value: String) -> Hop {
        var segments = split(value, at: ";")
        var hop = Hop()
        if segments.count > 1 { hop.date = parseHopDate(segments.removeLast()) }
        let route = segments.joined(separator: ";")

        var clauses: [String: (words: [String], comments: [String])] = [:]
        var keyword = ""
        for token in tokens(route) {
            if token.hasPrefix("(") {
                clauses[keyword, default: ([], [])].comments.append(unwrapComment(token))
            } else if receivedKeywords.contains(token.lowercased()), clauses[token.lowercased()] == nil {
                keyword = token.lowercased()
                clauses[keyword] = ([], [])
            } else {
                clauses[keyword, default: ([], [])].words.append(token)
            }
        }

        hop.from = clauses["from"]?.words.first
        hop.by = clauses["by"]?.words.first
        hop.transport = clauses["with"]?.words.joined(separator: " ").nonEmpty
        // The comment is what the receiving server saw; the name before it is only what the sender claimed.
        if let from = clauses["from"] {
            hop.ip = (from.comments + from.words).lazy.compactMap(ipAddress).first
        }
        let scheme = clauses["with"]?.words.first?.uppercased() ?? ""
        hop.isEncrypted = (scheme.contains("TP") && (scheme.hasSuffix("S") || scheme.hasSuffix("SA")))
            || tlsRegex.firstMatch(in: route, range: NSRange(location: 0, length: (route as NSString).length)) != nil
        return hop
    }

    private static func parseHopDate(_ text: String) -> Date? {
        if let date = EMLParser.parseDate(text) { return date }
        // Fractional seconds, and Go's "2026-01-02 15:04:05.123 +0000 UTC m=+0.1".
        let plain = text.trimmed.replacingOccurrences(of: #"(:\d\d)\.\d+"#, with: "$1", options: .regularExpression)
        if let date = EMLParser.parseDate(plain) { return date }
        guard let range = plain.range(of: #"^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}"#, options: .regularExpression) else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        return formatter.date(from: String(plain[range]))
    }

    private static func ipAddress(in text: String) -> String? {
        text.replacingOccurrences(of: "IPv6:", with: " ", options: .caseInsensitive)
            .split { !($0.isHexDigit || $0 == "." || $0 == ":") }
            .map(String.init)
            .first { candidate in
                var buffer = in6_addr()
                return inet_pton(AF_INET, candidate, &buffer) == 1 || inet_pton(AF_INET6, candidate, &buffer) == 1
            }
    }

    // MARK: - Authentication

    /// Servers add headers on top, so the topmost results are the recipient's own. Results further down may have been
    /// added by other servers, or by the sender, so each method is only taken from the topmost header that has it.
    private static func authentication(from headers: [MailHeader]) -> ([AuthResult], String?) {
        var results: [AuthResult] = []
        var server: String?
        for (index, value) in values(of: "authentication-results", in: headers).enumerated() {
            let (headerServer, entries) = parseAuthenticationResults(value)
            if index == 0 {
                server = headerServer
            } else if headerServer?.lowercased() != server?.lowercased() {
                break
            }
            let known = Set(results.map(\.method))
            results += entries.filter { !known.contains($0.method) }
        }
        if !results.contains(where: { $0.method == .spf }),
           let value = values(of: "received-spf", in: headers).first, let spf = parseReceivedSPF(value) {
            results.append(spf)
        }
        let order = Method.allCases
        // Stable: several DKIM signatures keep their order.
        return (order.flatMap { method in results.filter { $0.method == method } }, server)
    }

    /// Parses `server; spf=pass (comment) smtp.mailfrom=a@b; dkim=…`. Microsoft leaves out the server.
    static func parseAuthenticationResults(_ value: String) -> (server: String?, results: [AuthResult]) {
        var server: String?
        var results: [AuthResult] = []
        for (index, segment) in split(value, at: ";").enumerated() {
            let parts = tokens(segment)
            guard let first = parts.first(where: { !$0.hasPrefix("(") }) else { continue }
            guard let equals = first.firstIndex(of: "=") else {
                if index == 0 { server = first }
                continue
            }
            let name = first[..<equals].split(separator: "/").first.map { $0.lowercased() } ?? ""
            guard let method = Method(rawValue: name) else { continue }

            var properties: [String: String] = [:]
            for part in parts where !part.hasPrefix("(") {
                guard let equals = part.firstIndex(of: "=") else { continue }
                properties[part[..<equals].lowercased()] = String(part[part.index(after: equals)...])
            }
            let keys: [String]
            switch method {
            case .spf: keys = ["smtp.mailfrom", "smtp.mail", "smtp.helo"]
            case .dkim: keys = ["header.d", "header.i"]
            case .dmarc, .compauth: keys = ["header.from"]
            case .arc: keys = []
            }
            results.append(AuthResult(
                method: method,
                result: first[first.index(after: equals)...].lowercased(),
                domain: keys.lazy.compactMap { properties[$0].flatMap(domain) }.first,
                comment: parts.first { $0.hasPrefix("(") }.map(unwrapComment)?.nonEmpty))
        }
        return (server, results)
    }

    /// Parses `pass (comment) client-ip=…; envelope-from="a@b"; …`.
    private static func parseReceivedSPF(_ value: String) -> AuthResult? {
        let parts = split(value, at: ";").flatMap(tokens)
        guard let result = parts.first, !result.hasPrefix("("), !result.contains("=") else { return nil }
        let sender = parts.first { $0.lowercased().hasPrefix("envelope-from=") }?.dropFirst("envelope-from=".count)
        return AuthResult(method: .spf, result: result.lowercased(), domain: sender.flatMap { domain(String($0)) },
                          comment: parts.first { $0.hasPrefix("(") }.map(unwrapComment))
    }

    // MARK: - Findings

    private mutating func evaluate(headers: [MailHeader], message: MailMessage) {
        let fromHeaders = Self.values(of: "from", in: headers)
        let senders = fromHeaders.isEmpty ? [message.from].compactMap { $0 } : fromHeaders.flatMap { EMLParser.parseAddresses($0) }
        let sender = senders.first
        let fromDomain = sender?.email.flatMap(Self.domain)

        let dmarc = authResults.first { $0.method == .dmarc }
        if let fromDomain, senders.count == 1 {
            let confirms = { (result: AuthResult) in
                result.verdict == .pass && result.domain.map { Self.isSameOrganization($0, fromDomain) } ?? (result.method == .dmarc)
            }
            let isConfirmed = dmarc.map(confirms) == true
                || (dmarc?.result != "fail" && authResults.contains { ($0.method == .spf || $0.method == .dkim) && confirms($0) })
            if isConfirmed { verifiedDomain = fromDomain }
        }

        var warnings: [Finding] = []
        var notices: [Finding] = []
        func warn(_ title: String, _ detail: String) { warnings.append(Finding(severity: .warning, title: title, detail: detail)) }
        func note(_ title: String, _ detail: String) { notices.append(Finding(severity: .notice, title: title, detail: detail)) }

        if senders.count > 1 {
            warn("More than one sender", "The From header names \(senders.count) addresses. Mail apps may show only one of them: "
                + senders.map(\.formatted).joined(separator: ", "))
        }
        if let sender, let fromDomain, let shown = sender.name.flatMap(Self.domainOfAddress),
           !Self.isSameOrganization(shown, fromDomain) {
            warn("The sender's name shows a different address",
                 "The name reads “\(sender.name ?? "")”, but the mail was sent as \(sender.email ?? "").")
        }
        if let fromDomain, fromDomain.split(separator: ".").contains(where: { $0.hasPrefix("xn--") }) {
            note("The sender's domain contains special characters",
                 "\(fromDomain) is an encoded international domain name. Such names can look like a different, familiar domain.")
        }

        if let dmarc, dmarc.result == "fail" {
            warn("DMARC failed", "Neither SPF nor DKIM confirms \(fromDomain ?? "the domain in the From address"). "
                + "The sender may be forged; mailing lists and forwarding can also cause this.")
        } else if verifiedDomain == nil, let fromDomain, !authResults.isEmpty, !Self.isInternalExchangeMail(headers) {
            warn("The sender isn't verified", "No SPF, DKIM or DMARC result confirms that this mail comes from \(fromDomain).")
        }

        let dkim = authResults.filter { $0.method == .dkim }
        if let failed = dkim.first(where: { $0.verdict == .fail }), !dkim.contains(where: { $0.verdict == .pass }) {
            note("The DKIM signature isn't valid", "The signature\(failed.domain.map { " of \($0)" } ?? "") couldn't be verified. "
                + "The mail may have been changed on the way, for example by a mailing list.")
        }
        if let spf = authResults.first(where: { $0.method == .spf && $0.verdict == .fail }) {
            note("SPF failed", "The delivering server isn't authorized to send for \(spf.domain ?? "the envelope sender's domain"). "
                + "This is common for forwarded mail.")
        }

        if let fromDomain {
            let replyDomains = Self.values(of: "reply-to", in: headers)
                .flatMap { EMLParser.parseAddresses($0) }.compactMap { $0.email.flatMap(Self.domain) }
            if let other = replyDomains.first(where: { !Self.isSameOrganization($0, fromDomain) }) {
                note("Replies go to a different domain", "The mail is from \(fromDomain), but replies are sent to \(other).")
            }
            // Newsletter services use their own bounce address, so this only matters when nothing confirms the sender.
            if verifiedDomain == nil, let bounce = Self.values(of: "return-path", in: headers).first.flatMap(Self.domain),
               !Self.isSameOrganization(bounce, fromDomain) {
                note("Bounces go to a different domain", "The mail is from \(fromDomain), but its Return-Path is at \(bounce).")
            }
        }

        if let written = EMLParser.parseDate(Self.values(of: "date", in: headers).first), let received = hops.compactMap(\.date).first,
           abs(received.timeIntervalSince(written)) > 86_400 {
            note("The date doesn't match the delivery", "The Date header is more than a day \(written < received ? "before" : "after") "
                + "the time the first server received the mail.")
        }
        findings = warnings + notices
    }

    /// Mail within one Exchange organization isn't checked. Exchange removes this header from outside mail, so it only
    /// counts if Exchange also delivered the message.
    private static func isInternalExchangeMail(_ headers: [MailHeader]) -> Bool {
        values(of: "x-ms-exchange-organization-authas", in: headers).first?.lowercased() == "internal"
            && values(of: "received", in: headers).first?.contains("Microsoft SMTP Server") == true
    }

    // MARK: - Helpers

    /// `name` must be lowercase.
    private static func values(of name: String, in headers: [MailHeader]) -> [String] {
        headers.filter { $0.name.lowercased() == name }.map(\.value)
    }

    /// Domain of an address, or of a plain domain name. "none" is Microsoft's placeholder.
    private static func domain(_ address: String) -> String? {
        let host = address.split(separator: "@", omittingEmptySubsequences: false).last.map(String.init) ?? address
        let clean = host.trimmingCharacters(in: CharacterSet(charactersIn: "<>\"'. ")).lowercased()
        return clean.contains(".") ? clean : nil
    }

    private static func domainOfAddress(in text: String) -> String? {
        text.range(of: #"[^\s@<>"'()]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+"#, options: .regularExpression).flatMap { domain(String(text[$0])) }
    }

    private static let secondLevelLabels: Set<String> = ["ac", "co", "com", "edu", "gov", "gv", "ne", "net", "or", "org"]

    /// Whether both domains belong to the same registrable domain (`mail.example.com` and `example.com`). Covers
    /// registries like .co.uk with a short list instead of shipping the Public Suffix List.
    static func isSameOrganization(_ a: String, _ b: String) -> Bool {
        func registrable(_ domain: String) -> [Substring] {
            let labels = domain.lowercased().split(separator: ".")
            guard labels.count > 2, labels[labels.count - 1].count == 2,
                  secondLevelLabels.contains(String(labels[labels.count - 2])) else { return labels.suffix(2) }
            return labels.suffix(3)
        }
        return registrable(a) == registrable(b)
    }

    /// Splits outside of quotes and (nested) comments.
    private static func split(_ text: String, at separator: Character) -> [String] {
        var parts = [""]
        scan(text) { character, isPlain in
            if isPlain && character == separator { parts.append("") } else { parts[parts.count - 1].append(character) }
        }
        return parts
    }

    /// Words and whole comments, the latter including their parentheses.
    private static func tokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        func flush() {
            if !current.isEmpty { tokens.append(current) }
            current = ""
        }
        var wasPlain = true
        scan(text) { character, isPlain in
            if isPlain && character.isWhitespace {
                flush()
            } else {
                if wasPlain && !isPlain && character == "(" { flush() }
                current.append(character)
                if isPlain && character == ")" { flush() }
            }
            wasPlain = isPlain
        }
        flush()
        return tokens
    }

    /// Calls `body` for each character and whether it's outside of quotes and comments. An opening parenthesis counts as
    /// inside its comment, the closing one as outside.
    private static func scan(_ text: String, _ body: (Character, Bool) -> Void) {
        var depth = 0
        var inQuotes = false
        var escaped = false
        for character in text {
            if escaped {
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" && depth == 0 {
                inQuotes.toggle()
            } else if character == "(" && !inQuotes {
                depth += 1
            } else if character == ")" && !inQuotes {
                depth = max(0, depth - 1)
            }
            body(character, depth == 0 && !inQuotes)
        }
    }

    private static func unwrapComment(_ token: String) -> String {
        var text = token.dropFirst()
        if text.last == ")" { text = text.dropLast() }
        return text.trimmed
    }
}

// MARK: - Text report

extension HeaderAnalysis {
    /// Plain-text version, for pasting into a ticket or mail.
    public var report: String {
        var lines: [String] = []
        if let verifiedDomain { lines += ["Sender verified: \(verifiedDomain)", ""] }
        if !findings.isEmpty {
            lines.append("Findings")
            lines += findings.map { "  \($0.severity == .warning ? "[!]" : "[i]") \($0.title). \($0.detail)" }
            lines.append("")
        }
        lines.append("Authentication" + (authServer.map { " (checked by \($0))" } ?? ""))
        lines += authResults.map { result in
            "  \(result.method.title): \(result.result)"
                + (result.domain.map { ", \($0)" } ?? "") + (result.comment.map { " (\($0))" } ?? "")
        }
        if authResults.isEmpty { lines.append("  No results") }
        lines += ["", "Delivery" + (totalTime.map { " (\(Self.duration($0)) in total)" } ?? "")]
        for (index, hop) in hops.enumerated() {
            var line = "  \(index + 1). \(hop.from ?? "-")" + (hop.ip.map { " [\($0)]" } ?? "") + " → \(hop.by ?? "-")"
            if let transport = hop.transport { line += ", \(transport)" }
            if hop.isEncrypted { line += ", TLS" }
            if let date = hop.date { line += ", \(date.formatted(.iso8601))" }
            if let delay = hop.delay { line += ", \(Self.delayText(delay))" }
            lines.append(line)
        }
        if hops.isEmpty { lines.append("  No Received headers") }
        return lines.joined(separator: "\n")
    }

    /// "+3s", or a hint when the clocks of two servers disagree.
    public static func delayText(_ delay: TimeInterval) -> String {
        delay < 0 ? "clock \(duration(-delay)) behind" : "+\(duration(delay))"
    }

    /// The two largest units, e.g. "1h 4m".
    public static func duration(_ interval: TimeInterval) -> String {
        let total = Int(interval.rounded())
        let units = [(total / 86_400, "d"), (total / 3600 % 24, "h"), (total / 60 % 60, "m"), (total % 60, "s")]
        guard let first = units.firstIndex(where: { $0.0 > 0 }) else { return "0s" }
        return units[first...].prefix(2).filter { $0.0 > 0 }.map { "\($0.0)\($0.1)" }.joined(separator: " ")
    }
}
