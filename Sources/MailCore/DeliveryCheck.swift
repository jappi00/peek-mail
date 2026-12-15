import Foundation

/// One line of the delivery checklist: what was checked, the outcome and an explanation in plain words.
public struct DeliveryCheck: Sendable, Identifiable {
    public enum Status: Int, Sendable, Comparable {
        /// Not counted: not applicable, or worth knowing without being a problem.
        case info, pass, warning, fail

        public static func < (a: Status, b: Status) -> Bool { a.rawValue < b.rawValue }

        /// Stable name for JSON output.
        public var key: String {
            switch self {
            case .info: "info"
            case .pass: "pass"
            case .warning: "warning"
            case .fail: "fail"
            }
        }

        public var label: String {
            switch self {
            case .info: "Note"
            case .pass: "Pass"
            case .warning: "Warning"
            case .fail: "Problem"
            }
        }
    }

    public enum Group: String, CaseIterable, Sendable {
        case sender = "Sender"
        case authentication = "Authentication"
        case server = "Sending server"
        case bulk = "Gmail, Yahoo and Microsoft requirements"
        case content = "Content"
        case online = "Online checks"

        /// Stable name for JSON output.
        public var key: String {
            switch self {
            case .sender: "sender"
            case .authentication: "authentication"
            case .server: "server"
            case .bulk: "requirements"
            case .content: "content"
            case .online: "online"
            }
        }
    }

    public var id: String
    public var group: Group
    public var status: Status
    public var title: String
    public var detail: String

    public init(_ id: String, _ group: Group, _ status: Status, _ title: String, _ detail: String) {
        self.id = id
        self.group = group
        self.status = status
        self.title = title
        self.detail = detail
    }

    /// Overall result of a checklist.
    public struct Verdict: Sendable {
        public var problems: Int
        public var warnings: Int
        public var passed: Int
        /// Whether the mail went through servers that recorded their checks. Sent copies and drafts didn't.
        public var hasDeliveryData: Bool

        public init(checks: [DeliveryCheck], hasDeliveryData: Bool = true) {
            self.hasDeliveryData = hasDeliveryData
            problems = checks.filter { $0.status == .fail }.count
            warnings = checks.filter { $0.status == .warning }.count
            passed = checks.filter { $0.status == .pass }.count
        }

        public var status: Status {
            problems > 0 ? .fail : warnings > 0 ? .warning : hasDeliveryData ? .pass : .info
        }

        public var title: String {
            switch status {
            case .fail: problems == 1 ? "1 problem found" : "\(problems) problems found"
            case .warning: "No problems, \(warnings == 1 ? "1 warning" : "\(warnings) warnings")"
            case .info: "Only the content was checked"
            default: "Set up correctly"
            }
        }

        public var summary: String {
            if !hasDeliveryData && problems == 0 && warnings == 0 {
                return "This copy has no delivery headers, so authentication can't be checked. Use the mail as the recipient received it"
            }
            var parts = ["\(passed) of \(passed + warnings + problems) checks passed"]
            if problems > 0 && warnings > 0 { parts.append(warnings == 1 ? "1 warning" : "\(warnings) warnings") }
            return parts.joined(separator: ", ")
        }
    }

    public static func reportLines(_ checks: [DeliveryCheck]) -> [String] {
        var lines: [String] = []
        for group in Group.allCases {
            let rows = checks.filter { $0.group == group }
            guard !rows.isEmpty else { continue }
            lines.append(group.rawValue)
            lines += rows.map { "  [\($0.status.label)] \($0.title). \($0.detail)" }
            lines.append("")
        }
        return lines
    }
}

// MARK: - Checks from the message

extension DeliveryCheck {
    static func evaluate(_ analysis: HeaderAnalysis, headers: [MailHeader], message: MailMessage) -> [DeliveryCheck] {
        var checks: [DeliveryCheck] = []
        checks += senderChecks(analysis, headers: headers, message: message)
        let isBulk = Self.isBulk(headers)
        checks += authenticationChecks(analysis, headers: headers, isBulk: isBulk)
        checks += serverChecks(analysis)
        checks += bulkChecks(analysis, headers: headers, isBulk: isBulk)
        checks += ContentAnalysis(message: message).checks
        return checks
    }

    private static func senderChecks(_ analysis: HeaderAnalysis, headers: [MailHeader], message: MailMessage) -> [DeliveryCheck] {
        let senders = HeaderAnalysis.senders(headers: headers, message: message)
        let sender = senders.first
        let fromDomain = sender?.email.flatMap(HeaderAnalysis.domain)
        let dmarc = analysis.authResults.first { $0.method == .dmarc }
        var checks: [DeliveryCheck] = []
        func add(_ id: String, _ status: Status, _ title: String, _ detail: String) {
            checks.append(DeliveryCheck(id, .sender, status, title, detail))
        }

        if let domain = analysis.verifiedDomain {
            add("sender.verified", .pass, "Sender verified",
                "The authentication results confirm that the mail comes from \(domain). They don't say whether the sender is trustworthy.")
        } else if let dmarc, dmarc.result == "fail" {
            add("sender.verified", .fail, "DMARC failed",
                "Neither SPF nor DKIM confirms \(fromDomain ?? "the domain in the From address"). The sender may be forged; mailing lists and forwarding can also cause this.")
        } else if analysis.authResults.isEmpty {
            add("sender.verified", .info, "No authentication results",
                "The receiving server didn't record SPF, DKIM or DMARC results. This is normal for sent mail, drafts and mail within one organization.")
        } else if HeaderAnalysis.isInternalExchangeMail(headers) {
            add("sender.verified", .info, "Internal mail", "Exchange delivered this mail within one organization, where it isn't checked.")
        } else {
            add("sender.verified", .fail, "Sender not verified",
                "No SPF, DKIM or DMARC result confirms that this mail comes from \(fromDomain ?? "the sender's domain").")
        }

        if senders.count > 1 {
            add("sender.multiple", .fail, "More than one sender",
                "The From header names \(senders.count) addresses. Mail apps may show only one of them: " + senders.map(\.formatted).joined(separator: ", "))
        }
        if let sender, let fromDomain, let shown = sender.name.flatMap(HeaderAnalysis.domainOfAddress),
           !HeaderAnalysis.isSameOrganization(shown, fromDomain) {
            add("sender.name", .fail, "The sender's name shows a different address",
                "The name reads “\(sender.name ?? "")”, but the mail was sent as \(sender.email ?? "").")
        }
        if let fromDomain, fromDomain.split(separator: ".").contains(where: { $0.hasPrefix("xn--") }) {
            add("sender.punycode", .warning, "The sender's domain contains special characters",
                "\(fromDomain) is an encoded international domain name. Such names can look like a different, familiar domain.")
        }
        if let fromDomain {
            let replyDomains = HeaderAnalysis.values(of: "reply-to", in: headers)
                .flatMap { EMLParser.parseAddresses($0) }.compactMap { $0.email.flatMap(HeaderAnalysis.domain) }
            if let other = replyDomains.first(where: { !HeaderAnalysis.isSameOrganization($0, fromDomain) }) {
                add("sender.replyto", analysis.verifiedDomain == nil ? .warning : .info, "Replies go to a different domain",
                    "The mail is from \(fromDomain), but replies are sent to \(other).")
            }
            // Newsletter services use their own bounce address, so this only matters when nothing confirms the sender.
            if analysis.verifiedDomain == nil,
               let bounce = HeaderAnalysis.values(of: "return-path", in: headers).first.flatMap(HeaderAnalysis.domain),
               !HeaderAnalysis.isSameOrganization(bounce, fromDomain) {
                add("sender.returnpath", .warning, "Bounces go to a different domain",
                    "The mail is from \(fromDomain), but its Return-Path is at \(bounce).")
            }
        }
        if let written = EMLParser.parseDate(HeaderAnalysis.values(of: "date", in: headers).first),
           let received = analysis.hops.compactMap(\.date).first, abs(received.timeIntervalSince(written)) > 86_400 {
            add("sender.date", .warning, "The date doesn't match the delivery",
                "The Date header is more than a day \(written < received ? "before" : "after") the time the first server received the mail.")
        }
        return checks
    }

    /// Newsletters and other mail sent through lists, which Gmail, Yahoo and Microsoft hold to stricter rules.
    static func isBulk(_ headers: [MailHeader]) -> Bool {
        let has = { (name: String) in !HeaderAnalysis.values(of: name, in: headers).isEmpty }
        return has("list-unsubscribe") || has("list-id") || has("feedback-id")
            || HeaderAnalysis.values(of: "precedence", in: headers).contains { ["bulk", "list"].contains($0.trimmed.lowercased()) }
    }

    private static func authenticationChecks(_ analysis: HeaderAnalysis, headers: [MailHeader], isBulk: Bool) -> [DeliveryCheck] {
        let results = analysis.authResults
        guard !results.isEmpty else { return [] }
        let internalMail = HeaderAnalysis.isInternalExchangeMail(headers)
        // With DMARC passed, one failing method doesn't stop delivery: worth fixing, but not a problem.
        let verified = analysis.verifiedDomain != nil
        let stillVerified = " DMARC still passed through the other method, so the mail is accepted."
        var checks: [DeliveryCheck] = []
        func add(_ id: String, _ status: Status, _ title: String, _ detail: String) {
            checks.append(DeliveryCheck(id, .authentication, internalMail && status > .pass ? .info : status, title, detail))
        }

        let spf = results.first { $0.method == .spf }
        let domain = spf?.domain.map { " for \($0)" } ?? ""
        switch spf?.result {
        case "pass":
            add("auth.spf", .pass, "SPF passed", "The delivering server is allowed to send mail\(domain).")
        case "fail", "softfail", "hardfail":
            add("auth.spf", verified ? .warning : .fail, "SPF failed",
                "The delivering server isn't on the list of servers allowed to send mail\(domain). This is common for forwarded mail."
                    + (verified ? stillVerified : ""))
        case "none":
            add("auth.spf", .fail, "No SPF record", "The sender's domain\(domain.isEmpty ? "" : " (\(spf!.domain!))") doesn't publish an SPF record.")
        case "permerror":
            add("auth.spf", .fail, "SPF record is broken", "The SPF record\(domain) contains an error, for example too many DNS lookups.")
        case let result?:
            add("auth.spf", .warning, "SPF result: \(result)", "SPF couldn't confirm the delivering server\(domain).")
        case nil:
            add("auth.spf", .warning, "No SPF result", "The receiving server didn't record an SPF check.")
        }

        let dkim = results.filter { $0.method == .dkim }
        if let pass = dkim.first(where: { $0.verdict == .pass }) {
            add("auth.dkim", .pass, "DKIM signature valid",
                "The mail was signed\(pass.domain.map { " by \($0)" } ?? "") and arrived unchanged.")
        } else if let failed = dkim.first(where: { $0.verdict == .fail }) {
            add("auth.dkim", verified ? .warning : .fail, "DKIM signature invalid",
                "The signature\(failed.domain.map { " of \($0)" } ?? "") couldn't be verified. The mail may have been changed on the way, for example by a mailing list."
                    + (verified ? stillVerified : ""))
        } else if dkim.isEmpty || dkim.allSatisfy({ $0.result == "none" }) {
            add("auth.dkim", isBulk ? .fail : .warning, "Not signed with DKIM",
                "The mail has no DKIM signature, so its content and sender can't be confirmed." + (isBulk ? " Bulk senders need one." : ""))
        } else {
            add("auth.dkim", .warning, "DKIM result: \(dkim[0].result)", "The DKIM signature couldn't be checked.")
        }

        let dmarc = results.first { $0.method == .dmarc }
        let policy = dmarc?.comment.flatMap(Self.dmarcPolicy)
        switch dmarc?.result {
        case "pass":
            if policy == "none" {
                add("auth.dmarc", .warning, "DMARC passed, policy is none",
                    "DMARC is set up, but its policy is p=none, so receivers deliver mail that fails it anyway. Consider quarantine or reject.")
            } else {
                add("auth.dmarc", .pass, "DMARC passed", "SPF or DKIM matches the domain in the From address" + (policy.map { ", and the policy is p=\($0)." } ?? "."))
            }
        case "bestguesspass":
            add("auth.dmarc", isBulk ? .fail : .warning, "No DMARC record", "The domain has no DMARC record. Microsoft guessed that the mail would pass one.")
        case "fail":
            // Counted once, as "Sender" above.
            checks.append(DeliveryCheck("auth.dmarc", .authentication, .info, "DMARC failed",
                "Neither SPF nor DKIM matches the domain in the From address, so the sender isn't verified (see above)."
                    + (policy.map { " The domain's policy is p=\($0)." } ?? "")))
        case "none":
            add("auth.dmarc", isBulk ? .fail : .warning, "No DMARC record",
                "The sender's domain doesn't publish a DMARC record. Gmail, Yahoo and Microsoft require one for bulk senders.")
        case let result?:
            add("auth.dmarc", .warning, "DMARC result: \(result)", "DMARC couldn't be evaluated.")
        case nil:
            add("auth.dmarc", .warning, "No DMARC result", "The receiving server didn't record a DMARC check.")
        }
        return checks
    }

    /// "p=REJECT sp=NONE dis=NONE" → "reject".
    static func dmarcPolicy(_ comment: String) -> String? {
        guard let range = comment.range(of: #"\bp=([A-Za-z]+)"#, options: .regularExpression) else { return nil }
        return comment[range].dropFirst(2).lowercased()
    }

    private static func serverChecks(_ analysis: HeaderAnalysis) -> [DeliveryCheck] {
        var checks: [DeliveryCheck] = []
        if let hop = analysis.inboundHop {
            let server = hop.ip ?? "The sending server"
            let receiver = hop.by.map { " to \($0)" } ?? ""
            switch hop.reverseDNS {
            case .name(let name):
                checks.append(DeliveryCheck("server.rdns", .server, .pass, "Reverse DNS set up", "\(server) resolves to \(name)."))
            case .missing:
                checks.append(DeliveryCheck("server.rdns", .server, .fail, "No reverse DNS",
                    "The receiving server found no name for \(server). Gmail, Yahoo and Microsoft require one."))
            case nil:
                break
            }
            checks.append(hop.isEncrypted
                ? DeliveryCheck("server.tls", .server, .pass, "Delivered over TLS", "The handover\(receiver) was encrypted.")
                : DeliveryCheck("server.tls", .server, .warning, "No TLS noted", "The headers don't show encryption for the handover\(receiver)."))
        }
        for score in analysis.spamScores {
            let title = switch score.status {
            case .fail: "\(score.filter) rated it as spam"
            case .warning: "\(score.filter) found it suspicious"
            default: "\(score.filter) spam filter passed"
            }
            checks.append(DeliveryCheck("server.spam.\(score.filter.lowercased())", .server, score.status, title,
                                        "The recipient's spam filter scored this mail \(score.value)."))
        }
        if let total = analysis.totalTime, total > 3600 {
            checks.append(DeliveryCheck("server.delay", .server, .warning, "Slow delivery",
                                        "The mail took \(HeaderAnalysis.duration(total)) from the first to the last server."))
        }
        return checks
    }

    /// Only what the other groups don't cover already, so no problem counts twice.
    private static func bulkChecks(_ analysis: HeaderAnalysis, headers: [MailHeader], isBulk: Bool) -> [DeliveryCheck] {
        guard !analysis.authResults.isEmpty else { return [] }
        var checks: [DeliveryCheck] = []
        func add(_ id: String, _ status: Status, _ title: String, _ detail: String) {
            // Personal mail doesn't have to meet these; for it they are advice.
            checks.append(DeliveryCheck(id, .bulk, !isBulk && status > .pass ? .info : status, title, detail))
        }
        add("bulk.basics", .info, "Authentication, reverse DNS and TLS",
            isBulk ? "Required for bulk mail: SPF and DKIM, a DMARC record, a From domain that matches, reverse DNS and TLS. See the checks above."
                : "All senders need SPF or DKIM, reverse DNS and TLS; bulk senders also need DMARC. See the checks above.")

        let unsubscribe = HeaderAnalysis.values(of: "list-unsubscribe", in: headers).first ?? ""
        let oneClick = HeaderAnalysis.values(of: "list-unsubscribe-post", in: headers)
            .contains { $0.replacingOccurrences(of: " ", with: "").lowercased().contains("list-unsubscribe=one-click") }
        if !isBulk {
            add("bulk.unsubscribe", .info, "One-click unsubscribe", "Not needed: this doesn't look like a newsletter or other bulk mail.")
        } else if !HeaderAnalysis.values(of: "list-post", in: headers).isEmpty && !(oneClick && unsubscribe.lowercased().contains("<https://")) {
            // Discussion lists (with List-Post) aren't marketing mail, which the one-click rule is about.
            checks.append(DeliveryCheck("bulk.unsubscribe", .bulk, .info, "One-click unsubscribe",
                "This is a mailing list. One-click unsubscribe is recommended, but the rule applies to newsletters and other marketing mail."))
        } else if oneClick && unsubscribe.lowercased().contains("<https://") {
            add("bulk.unsubscribe", .pass, "One-click unsubscribe", "List-Unsubscribe and List-Unsubscribe-Post are set up.")
        } else if unsubscribe.isEmpty {
            add("bulk.unsubscribe", .fail, "No unsubscribe header", "Bulk mail needs a List-Unsubscribe header with one-click unsubscribe.")
        } else {
            add("bulk.unsubscribe", .fail, "No one-click unsubscribe",
                "List-Unsubscribe is set, but one-click unsubscribe also needs an https link and List-Unsubscribe-Post: List-Unsubscribe=One-Click.")
        }

        var missing: [String] = []
        if HeaderAnalysis.values(of: "message-id", in: headers).isEmpty { missing.append("a Message-ID") }
        if HeaderAnalysis.values(of: "date", in: headers).isEmpty { missing.append("a Date") }
        if HeaderAnalysis.values(of: "from", in: headers).count != 1 { missing.append("exactly one From header") }
        // A broken format is a problem for any sender.
        checks.append(DeliveryCheck("bulk.format", .bulk, missing.isEmpty ? .pass : .fail, "Message format",
            missing.isEmpty ? "Message-ID, Date and From are present, as RFC 5322 requires."
                : "The mail lacks \(missing.joined(separator: " and ")), which RFC 5322 requires."))
        if isBulk {
            add("bulk.spamrate", .info, "Spam complaint rate",
                "Must stay below 0.3%. Only the mailbox providers know it, for example in Google Postmaster Tools.")
        }
        return checks
    }
}
