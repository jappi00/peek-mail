import Foundation

/// Checks that need DNS: the sender's SPF, DMARC and DKIM records, MX, reverse DNS and blocklists.
/// Only domain names and the sending server's IP address are looked up; nothing from the mail's content.
public struct OnlineReport: Sendable {
    public struct Record: Sendable {
        public var title: String
        public var value: String
    }

    public var date: Date
    public var checks: [DeliveryCheck]
    /// What was found, quoted for the PDF.
    public var records: [Record]
}

public enum OnlineChecks {
    public struct Blocklist: Sendable {
        public var name: String
        public var zone: String
    }

    public static let blocklists: [Blocklist] = [
        Blocklist(name: "Spamhaus ZEN", zone: "zen.spamhaus.org"),
        Blocklist(name: "SpamCop", zone: "bl.spamcop.net"),
        Blocklist(name: "Barracuda", zone: "b.barracudacentral.org"),
        Blocklist(name: "Mailspike", zone: "bl.mailspike.net"),
        Blocklist(name: "PSBL", zone: "psbl.surriel.com"),
        Blocklist(name: "NiX Spam", zone: "ix.dnsbl.manitu.net"),
        Blocklist(name: "UCEPROTECT Level 1", zone: "dnsbl-1.uceprotect.net"),
        Blocklist(name: "DroneBL", zone: "dnsbl.dronebl.org"),
    ]

    /// What the analysis knows that the online checks start from.
    public struct Input: Sendable {
        public var fromDomain: String?
        public var envelopeDomain: String?
        public var dkimSignatures: [(domain: String, selector: String)]
        public var serverIP: String?

        public init(analysis: HeaderAnalysis, message: MailMessage) {
            fromDomain = HeaderAnalysis.senders(headers: message.headers, message: message).first?.email.flatMap(HeaderAnalysis.domain)
            envelopeDomain = analysis.authResults.first { $0.method == .spf }?.domain
                ?? HeaderAnalysis.values(of: "return-path", in: message.headers).first.flatMap(HeaderAnalysis.domain)
            var seen: Set<String> = []
            dkimSignatures = HeaderAnalysis.values(of: "dkim-signature", in: message.headers).compactMap { value in
                let tags = OnlineChecks.tags(value)
                guard let d = tags["d"]?.lowercased(), let s = tags["s"], seen.insert("\(s)._domainkey.\(d)").inserted else { return nil }
                return (d, s)
            }.prefix(3).map { $0 }
            serverIP = analysis.inboundHop?.ip
        }

        public var canRun: Bool { fromDomain != nil || serverIP != nil }
    }

    public static func run(_ input: Input, resolver: DNSResolver) async -> OnlineReport {
        async let spf = spfCheck(input, resolver)
        async let dmarc = dmarcCheck(input, resolver)
        async let dkim = dkimChecks(input, resolver)
        async let mx = mxCheck(input, resolver)
        async let reverse = reverseDNSCheck(input, resolver)
        async let lists = blocklistChecks(input, resolver)
        let parts = await [spf, dmarc, dkim, mx, reverse, lists]
        return OnlineReport(date: Date(), checks: parts.flatMap(\.checks), records: parts.flatMap(\.records))
    }

    typealias Part = (checks: [DeliveryCheck], records: [OnlineReport.Record])

    private static func check(_ id: String, _ status: DeliveryCheck.Status, _ title: String, _ detail: String) -> DeliveryCheck {
        DeliveryCheck("online.\(id)", .online, status, title, detail)
    }

    private static let unreachable = "The DNS lookup didn't answer. Check the internet connection and try again."

    // MARK: - SPF

    private static func spfRecord(_ domain: String, _ resolver: DNSResolver) async -> (records: [String], failed: Bool) {
        switch await resolver.lookup(domain, .txt) {
        case .records(let values): return (values.filter { $0.lowercased().hasPrefix("v=spf1") && ($0.count == 6 || $0.dropFirst(6).first == " ") }, false)
        case .notFound: return ([], false)
        case .failed: return ([], true)
        }
    }

    private static func spfCheck(_ input: Input, _ resolver: DNSResolver) async -> Part {
        guard let domain = input.envelopeDomain ?? input.fromDomain else { return ([], []) }
        let (records, failed) = await spfRecord(domain, resolver)
        if failed { return ([check("spf", .warning, "SPF record not checked", unreachable)], []) }
        guard let record = records.first else {
            return ([check("spf", .fail, "No SPF record", "\(domain) doesn't publish an SPF record, so receivers can't tell which servers may send for it.")], [])
        }
        let quoted = [OnlineReport.Record(title: "SPF record of \(domain)", value: records.joined(separator: "\n"))]
        if records.count > 1 {
            return ([check("spf", .fail, "More than one SPF record", "\(domain) publishes \(records.count) SPF records. Receivers treat that as an error; merge them into one.")], quoted)
        }
        var visited: Set<String> = [domain]
        let (lookups, problem) = await countLookups(record, resolver, depth: 0, visited: &visited)
        let terms = record.lowercased().split(separator: " ")
        let all = terms.first { $0.hasSuffix("all") && $0.count <= 4 }
        let hasRedirect = terms.contains { $0.hasPrefix("redirect=") }

        var checks: [DeliveryCheck] = []
        if let problem {
            checks.append(check("spf", .fail, "SPF record is broken", problem))
        } else if lookups > 10 {
            checks.append(check("spf", .fail, "SPF needs too many lookups",
                                "Checking the record takes \(lookups) DNS lookups; the limit is 10. Receivers then treat SPF as failed (permerror)."))
        } else {
            switch all {
            case "-all", "~all":
                checks.append(check("spf", .pass, "SPF record set up",
                                    "\(domain) lists its servers and \(all == "-all" ? "rejects" : "marks") all others. \(lookups) of 10 DNS lookups used."))
            case "?all":
                checks.append(check("spf", .warning, "SPF record is neutral", "The record ends in ?all, which tells receivers nothing about other servers. Use ~all or -all."))
            case "+all", "all":
                checks.append(check("spf", .fail, "SPF allows every server", "The record ends in +all, so any server in the world may send for \(domain)."))
            default:
                checks.append(hasRedirect
                    ? check("spf", .pass, "SPF record set up", "\(domain) uses the record it redirects to. \(lookups) of 10 DNS lookups used.")
                    : check("spf", .warning, "SPF record has no “all”", "Without ~all or -all at the end, receivers don't know what to do with other servers."))
            }
        }
        return (checks, quoted)
    }

    /// DNS lookups an SPF check costs (include, a, mx, ptr, exists, redirect), following includes. RFC 7208 allows 10.
    private static func countLookups(_ record: String, _ resolver: DNSResolver, depth: Int, visited: inout Set<String>) async -> (Int, String?) {
        guard depth < 10 else { return (0, "The SPF includes loop or are nested too deeply.") }
        var count = 0
        for term in record.split(separator: " ").dropFirst() {
            let mechanism = term.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "+-~?"))
            var target: String?
            if mechanism.hasPrefix("include:") {
                target = String(mechanism.dropFirst(8))
            } else if mechanism.hasPrefix("redirect=") {
                target = String(mechanism.dropFirst(9))
            } else if ["a", "mx", "ptr"].contains(where: { mechanism == $0 || mechanism.hasPrefix($0 + ":") || mechanism.hasPrefix($0 + "/") })
                        || mechanism.hasPrefix("exists:") {
                count += 1
                continue
            } else {
                continue
            }
            count += 1
            guard let target, !target.contains("%") else { continue } // macros can't be followed
            guard visited.insert(target).inserted else { continue }
            let (records, failed) = await spfRecord(target, resolver)
            if failed { continue }
            guard let nested = records.first else { return (count, "The SPF record includes \(target), which has no SPF record.") }
            let (more, problem) = await countLookups(nested, resolver, depth: depth + 1, visited: &visited)
            count += more
            if let problem { return (count, problem) }
        }
        return (count, nil)
    }

    // MARK: - DMARC

    static func tags(_ record: String) -> [String: String] {
        var tags: [String: String] = [:]
        for part in record.split(separator: ";") {
            guard let equals = part.firstIndex(of: "=") else { continue }
            let key = part[..<equals].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            tags[key] = part[part.index(after: equals)...].filter { !$0.isWhitespace }
        }
        return tags
    }

    private static func dmarcCheck(_ input: Input, _ resolver: DNSResolver) async -> Part {
        guard let domain = input.fromDomain else { return ([], []) }
        let organization = HeaderAnalysis.organizationalDomain(domain)
        var name = "_dmarc.\(domain)"
        var answer = await resolver.lookup(name, .txt)
        if answer == .notFound || answer == .records([]), organization != domain {
            name = "_dmarc.\(organization)"
            answer = await resolver.lookup(name, .txt)
        }
        let records: [String]
        switch answer {
        case .failed: return ([check("dmarc", .warning, "DMARC record not checked", unreachable)], [])
        case .notFound: records = []
        case .records(let values): records = values.filter { $0.lowercased().replacingOccurrences(of: " ", with: "").hasPrefix("v=dmarc1") }
        }
        guard let record = records.first else {
            return ([check("dmarc", .fail, "No DMARC record", "\(domain) has no DMARC record. Gmail, Yahoo and Microsoft require one for bulk senders, at least with p=none.")], [])
        }
        let quoted = [OnlineReport.Record(title: "DMARC record (\(name))", value: record)]
        let tags = tags(record)
        let policy = tags["p"]?.lowercased() ?? ""
        var checks: [DeliveryCheck] = []
        switch policy {
        case "reject", "quarantine":
            let pct = tags["pct"].flatMap(Int.init) ?? 100
            checks.append(pct < 100
                ? check("dmarc", .warning, "DMARC applies to \(pct)% of mail", "The policy is p=\(policy), but pct=\(pct) applies it only to part of the failing mail.")
                : check("dmarc", .pass, "DMARC policy: \(policy)", "Receivers \(policy == "reject" ? "reject" : "quarantine") mail that fails DMARC for \(organization)."))
        case "none":
            checks.append(check("dmarc", .warning, "DMARC policy: none", "The record only monitors. Mail that fails DMARC is still delivered; move to quarantine or reject once reports look clean."))
        default:
            checks.append(check("dmarc", .fail, "DMARC record is broken", "The record has no valid p= policy."))
        }
        if tags["rua"] == nil {
            checks.append(check("dmarc.rua", .info, "No DMARC reports", "Without rua=, the domain owner gets no reports about who sends mail in its name."))
        }
        return (checks, quoted)
    }

    // MARK: - DKIM

    private static func dkimChecks(_ input: Input, _ resolver: DNSResolver) async -> Part {
        var result: Part = ([], [])
        for signature in input.dkimSignatures {
            let name = "\(signature.selector)._domainkey.\(signature.domain)"
            let id = "dkim.\(signature.domain).\(signature.selector)"
            switch await resolver.lookup(name, .txt) {
            case .failed:
                result.checks.append(check(id, .warning, "DKIM key not checked", unreachable))
            case .notFound, .records([]):
                result.checks.append(check(id, .fail, "DKIM key missing", "\(name) doesn't exist, so receivers can't verify the signature of \(signature.domain)."))
            case .records(let values):
                let record = values.joined()
                let tags = tags(record)
                let key = tags["p"] ?? ""
                result.records.append(OnlineReport.Record(title: "DKIM key (\(name))", value: record))
                if key.isEmpty {
                    result.checks.append(check(id, .fail, "DKIM key revoked", "The key for selector \(signature.selector) of \(signature.domain) is empty, which means it was revoked."))
                } else if tags["k"]?.lowercased() == "ed25519" {
                    result.checks.append(check(id, .pass, "DKIM key: Ed25519", "Selector \(signature.selector) of \(signature.domain) uses a modern Ed25519 key."))
                } else if let bits = rsaKeyBits(base64: key) {
                    let status: DeliveryCheck.Status = bits >= 2048 ? .pass : bits >= 1024 ? .warning : .fail
                    result.checks.append(check(id, status, "DKIM key: RSA \(bits) bits",
                        status == .pass ? "Selector \(signature.selector) of \(signature.domain) uses a strong key."
                            : "Selector \(signature.selector) of \(signature.domain) uses a \(bits)-bit key. Use 2048 bits; shorter keys can be broken."))
                } else {
                    result.checks.append(check(id, .warning, "DKIM key unreadable", "The key for selector \(signature.selector) of \(signature.domain) couldn't be read."))
                }
                if tags["t"]?.lowercased().split(separator: ":").contains("y") == true {
                    result.checks.append(check(id + ".test", .warning, "DKIM key in test mode", "t=y asks receivers to treat signatures of \(signature.domain) as a test."))
                }
            }
        }
        return result
    }

    /// Modulus length of an RSA key in a DKIM record: SubjectPublicKeyInfo or a bare RSAPublicKey, DER encoded.
    static func rsaKeyBits(base64: String) -> Int? {
        guard let data = Data(base64Encoded: base64) else { return nil }
        let bytes = [UInt8](data)
        var i = 0
        func header() -> (tag: UInt8, length: Int)? {
            guard i + 2 <= bytes.count else { return nil }
            let tag = bytes[i]
            var length = Int(bytes[i + 1])
            i += 2
            if length & 0x80 != 0 {
                let count = length & 0x7F
                guard count > 0, count <= 4, i + count <= bytes.count else { return nil }
                length = bytes[i..<(i + count)].reduce(0) { $0 << 8 | Int($1) }
                i += count
            }
            return (tag, length)
        }
        guard header()?.tag == 0x30, let next = header() else { return nil }
        if next.tag == 0x30 { // SubjectPublicKeyInfo: skip the algorithm, enter the BIT STRING
            i += next.length
            guard header()?.tag == 0x03, i < bytes.count else { return nil }
            i += 1 // unused-bits byte
            guard header()?.tag == 0x30, let modulus = header(), modulus.tag == 0x02 else { return nil }
            return bits(bytes, at: i, length: modulus.length)
        }
        guard next.tag == 0x02 else { return nil } // RSAPublicKey: the modulus comes first
        return bits(bytes, at: i, length: next.length)
    }

    private static func bits(_ bytes: [UInt8], at start: Int, length: Int) -> Int? {
        guard length > 0, start + length <= bytes.count else { return nil }
        var i = start
        var remaining = length
        while remaining > 1 && bytes[i] == 0 { i += 1; remaining -= 1 }
        return (remaining - 1) * 8 + (8 - bytes[i].leadingZeroBitCount)
    }

    // MARK: - MX and reverse DNS

    private static func mxCheck(_ input: Input, _ resolver: DNSResolver) async -> Part {
        guard let domain = input.fromDomain else { return ([], []) }
        switch await resolver.lookup(domain, .mx) {
        case .failed:
            return ([check("mx", .warning, "MX not checked", unreachable)], [])
        case .notFound, .records([]):
            return ([check("mx", .warning, "No MX record", "\(domain) has no MX record, so replies to the sender may not arrive.")], [])
        case .records(let values):
            let hosts = values.sorted { (Int($0.split(separator: " ")[0]) ?? 0) < (Int($1.split(separator: " ")[0]) ?? 0) }
            let quoted = [OnlineReport.Record(title: "MX of \(domain)", value: hosts.joined(separator: "\n"))]
            if hosts.count == 1, hosts[0].hasSuffix(" .") {
                return ([check("mx", .warning, "Domain accepts no mail", "\(domain) publishes a null MX: replies to the sender can't be delivered.")], quoted)
            }
            return ([check("mx", .pass, "Can receive replies", "\(domain) has \(hosts.count == 1 ? "a mail server" : "\(hosts.count) mail servers") for replies and bounces.")], quoted)
        }
    }

    /// `192.0.2.1` → `1.2.0.192.in-addr.arpa`, IPv6 in nibble format under ip6.arpa.
    static func reverseName(_ ip: String, zone: String? = nil) -> String? {
        var v4 = in_addr()
        if inet_pton(AF_INET, ip, &v4) == 1 {
            return ip.split(separator: ".").reversed().joined(separator: ".") + "." + (zone ?? "in-addr.arpa")
        }
        var v6 = in6_addr()
        guard zone == nil, inet_pton(AF_INET6, ip, &v6) == 1 else { return nil }
        let bytes = withUnsafeBytes(of: &v6) { Array($0) }
        return bytes.reversed().flatMap { [String($0 & 0xF, radix: 16), String($0 >> 4, radix: 16)] }.joined(separator: ".") + ".ip6.arpa"
    }

    private static func reverseDNSCheck(_ input: Input, _ resolver: DNSResolver) async -> Part {
        guard let ip = input.serverIP, HeaderAnalysis.isPublic(ip), let name = reverseName(ip) else { return ([], []) }
        switch await resolver.lookup(name, .ptr) {
        case .failed:
            return ([check("rdns", .warning, "Reverse DNS not checked", unreachable)], [])
        case .notFound, .records([]):
            return ([check("rdns", .fail, "No reverse DNS", "The sending server \(ip) has no PTR record. Gmail, Yahoo and Microsoft require one.")], [])
        case .records(let hosts):
            let host = hosts[0].trimmingCharacters(in: CharacterSet(charactersIn: "."))
            let quoted = [OnlineReport.Record(title: "Reverse DNS of \(ip)", value: host)]
            let type: DNSRecordType = ip.contains(":") ? .aaaa : .a
            guard case .records(let addresses) = await resolver.lookup(host, type) else {
                return ([check("rdns", .fail, "Reverse DNS doesn't match", "\(ip) points to \(host), but \(host) doesn't point back to any address.")], quoted)
            }
            let matches = addresses.contains { normalized($0) == normalized(ip) }
            return ([matches
                ? check("rdns", .pass, "Reverse DNS matches", "\(ip) points to \(host), and \(host) points back to \(ip).")
                : check("rdns", .fail, "Reverse DNS doesn't match", "\(ip) points to \(host), but \(host) points to \(addresses.joined(separator: ", ")).")], quoted)
        }
    }

    private static func normalized(_ ip: String) -> String {
        var v6 = in6_addr()
        guard ip.contains(":"), inet_pton(AF_INET6, ip, &v6) == 1 else { return ip }
        return withUnsafeBytes(of: &v6) { Array($0) }.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Blocklists

    private enum Listing { case clean, listed, refused, failed }

    /// 127.0.0.x means listed; 127.255.255.x is the operators' way of refusing a query (e.g. through public resolvers).
    private static func listing(_ answer: DNSAnswer) -> Listing {
        switch answer {
        case .notFound, .records([]): return .clean
        case .failed: return .failed
        case .records(let values):
            if values.allSatisfy({ $0.hasPrefix("127.255.255.") || !$0.hasPrefix("127.") }) { return .refused }
            return .listed
        }
    }

    private static func blocklistChecks(_ input: Input, _ resolver: DNSResolver) async -> Part {
        var checks: [DeliveryCheck] = []
        var records: [OnlineReport.Record] = []

        if let ip = input.serverIP, HeaderAnalysis.isPublic(ip) {
            if ip.contains(":") {
                checks.append(check("blocklists", .info, "Blocklists not checked", "The sending server uses IPv6 (\(ip)); the common blocklists cover IPv4 only."))
            } else {
                let results = await withTaskGroup(of: (Int, Listing).self) { group in
                    for (index, list) in blocklists.enumerated() {
                        group.addTask { (index, listing(await resolver.lookup(reverseName(ip, zone: list.zone)!, .a))) }
                    }
                    var results = [Listing](repeating: .failed, count: blocklists.count)
                    for await (index, listing) in group { results[index] = listing }
                    return results
                }
                let names = { (state: Listing) in zip(blocklists, results).filter { $0.1 == state }.map(\.0.name) }
                let listed = names(.listed), unchecked = names(.refused) + names(.failed)
                let checked = blocklists.count - unchecked.count
                var note = ""
                if !names(.refused).isEmpty {
                    note = " \(names(.refused).joined(separator: ", ")) refused the query, usually because the Mac uses a public DNS resolver."
                }
                if !names(.failed).isEmpty { note += " \(names(.failed).joined(separator: ", ")) didn't answer." }
                if !listed.isEmpty {
                    checks.append(check("blocklists", .fail, "Listed on \(listed.count == 1 ? "a blocklist" : "\(listed.count) blocklists")",
                                        "\(ip) is listed on \(listed.joined(separator: ", ")). Mail from this server may be rejected." + note))
                } else if checked == 0 {
                    checks.append(check("blocklists", .warning, "Blocklists not checked", "None of the blocklists answered." + note))
                } else {
                    checks.append(check("blocklists", .pass, "Not on blocklists", "\(ip) isn't listed on \(checked) of \(blocklists.count) blocklists checked." + note))
                }
                records.append(OnlineReport.Record(title: "Blocklists for \(ip)", value: zip(blocklists, results).map { list, state in
                    let text = switch state {
                    case .clean: "not listed"
                    case .listed: "LISTED"
                    case .refused: "refused the query"
                    case .failed: "no answer"
                    }
                    return "\(list.name) (\(list.zone)): \(text)"
                }.joined(separator: "\n")))
            }
        }

        if let domain = input.fromDomain {
            let organization = HeaderAnalysis.organizationalDomain(domain)
            switch listing(await resolver.lookup("\(organization).dbl.spamhaus.org", .a)) {
            case .listed:
                checks.append(check("dbl", .fail, "Domain on Spamhaus DBL", "\(organization) is listed on the Spamhaus Domain Block List."))
            case .clean:
                checks.append(check("dbl", .pass, "Domain not on Spamhaus DBL", "\(organization) isn't on the Spamhaus Domain Block List."))
            case .refused, .failed:
                checks.append(check("dbl", .info, "Domain blocklist not checked", "Spamhaus didn't answer, usually because the Mac uses a public DNS resolver."))
            }
        }
        return (checks, records)
    }
}
