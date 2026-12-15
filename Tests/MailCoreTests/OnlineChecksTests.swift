@testable import MailCore
import XCTest

/// Answers from a fixed table; names it doesn't know don't exist.
private struct FakeDNS: DNSResolver {
    var answers: [String: DNSAnswer]
    func lookup(_ name: String, _ type: DNSRecordType) async -> DNSAnswer {
        answers["\(name) \(type)"] ?? .notFound
    }
}

final class OnlineChecksTests: XCTestCase {
    private let key1024 = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDSGZCZfG3NTUGlzjn37UgpTcFBnCJ4GlPqglOEks8IPx/Jufi1vgzLU+yj7h1OemXTSSIzCWUMgyZE/OZBaKANOOM0kuc4S+vHgEYgJASkK0ezkSVw3csE7uT8a2cds7a5S8+pux+15Suyu7vZvoTBX9e62Adki++nyJl3yjlg8QIDAQAB"
    private let key3072 = "MIIBigKCAYEAsYnLW91XMNx2yjahgd5TyqNgjvh8GLnQaSXzlGdtJ19/ro6Qe07G53AJmnbVHcF2d4ohAlaAKhM56JWXi1dnGkAoW28dNM++88qLA2R47r033NLGZi8sc4rOsnsjucx4SoHSX0+wgWTFvRMvo40d7Oohj6Ej5DC+evRC+QKp8H2hgMotJm4VaUxwa0hJaaElpXBPJB4IL5gQOlcVshKzQN1qfu3piyFNDftITHKLfyBEv63d4NwbSk2NyCPwP7SE9eGWLCzXJH94aMUMVHFZD1A2rhAxZVcVcqEUzhWMpyyoNiTFEY3I9gNTMYNZbxClStoWlSg8L9a/BE23v6aYtexcLCmuXEzapCmpLREIxiPzBkiggp6LMQLV3godWIu/kXEqa23aqrabcd6bL6F9ZpAnbAVSyJ7nhKApurLG3s8yH3b0VN8UwKE6XuEQpyrumViIBd8yp6BarcjnFjsNDNaSad2m8+Svn6T+AFfsZwFTFxFQQfvJ5SCcOVqaeYA1AgMBAAE="

    private func input(from: String = "shop.test", envelope: String? = "bounce.shop.test", dkim: [(String, String)] = [], ip: String? = "192.0.2.7") throws -> OnlineChecks.Input {
        let message = try MailParser.parse(data: Data("From: a@\(from)\nAuthentication-Results: mx; spf=pass smtp.mailfrom=\(envelope ?? "")\n\nx".utf8))
        var input = OnlineChecks.Input(analysis: HeaderAnalysis(message: message), message: message)
        input.dkimSignatures = dkim.map { ($0.0, $0.1) }
        input.serverIP = ip
        if envelope == nil { input.envelopeDomain = nil }
        return input
    }

    private func statuses(_ report: OnlineReport) -> [String: DeliveryCheck.Status] {
        Dictionary(report.checks.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
    }

    func testWellConfiguredDomain() async throws {
        let dns = FakeDNS(answers: [
            "bounce.shop.test txt": .records(["google-site-verification=x", "v=spf1 include:_spf.mailer.test ip4:192.0.2.0/24 -all"]),
            "_spf.mailer.test txt": .records(["v=spf1 include:a.mailer.test include:b.mailer.test ~all"]),
            "a.mailer.test txt": .records(["v=spf1 ip4:198.51.100.0/24 ~all"]),
            "b.mailer.test txt": .records(["v=spf1 a mx ~all"]),
            "_dmarc.shop.test txt": .records(["v=DMARC1; p=reject; rua=mailto:r@shop.test"]),
            "s1._domainkey.shop.test txt": .records(["v=DKIM1; k=rsa; p=\(key3072)"]),
            "shop.test mx": .records(["20 mx2.shop.test", "10 mx1.shop.test"]),
            "7.2.0.192.in-addr.arpa ptr": .records(["out.mailer.test."]),
            "out.mailer.test a": .records(["192.0.2.7"]),
            "shop.test.dbl.spamhaus.org a": .notFound,
        ])
        let report = await OnlineChecks.run(try input(dkim: [("shop.test", "s1")]), resolver: dns)
        let s = statuses(report)
        XCTAssertEqual(s["online.spf"], .pass)
        XCTAssertTrue(report.checks.first { $0.id == "online.spf" }!.detail.contains("5 of 10"), "3 includes + a + mx")
        XCTAssertEqual(s["online.dmarc"], .pass)
        XCTAssertNil(s["online.dmarc.rua"])
        XCTAssertEqual(report.checks.first { $0.id == "online.dkim.shop.test.s1" }?.title, "DKIM key: RSA 3072 bits")
        XCTAssertEqual(s["online.mx"], .pass)
        XCTAssertEqual(s["online.rdns"], .pass)
        XCTAssertEqual(s["online.blocklists"], .pass)
        XCTAssertEqual(s["online.dbl"], .pass)
        XCTAssertEqual(DeliveryCheck.Verdict(checks: report.checks).status, .pass)
        XCTAssertEqual(report.records.first { $0.title.hasPrefix("MX") }?.value, "10 mx1.shop.test\n20 mx2.shop.test")
    }

    func testProblems() async throws {
        var answers: [String: DNSAnswer] = [
            "bounce.shop.test txt": .records(["v=spf1 include:gone.test ~all"]),
            "_dmarc.shop.test txt": .notFound,
            "_dmarc.example.co.uk txt": .records(["v=DMARC1; p=none"]),
            "s1._domainkey.shop.test txt": .records(["v=DKIM1; t=y; p=\(key1024)"]),
            "old._domainkey.shop.test txt": .records(["v=DKIM1; p="]),
            "7.2.0.192.in-addr.arpa ptr": .records(["host.isp.test"]),
            "host.isp.test a": .records(["192.0.2.99"]),
            "7.2.0.192.zen.spamhaus.org a": .records(["127.255.255.254"]),
            "7.2.0.192.bl.spamcop.net a": .records(["127.0.0.2"]),
            "7.2.0.192.b.barracudacentral.org a": .failed,
        ]
        var report = await OnlineChecks.run(try input(dkim: [("shop.test", "s1"), ("shop.test", "old"), ("shop.test", "none")]), resolver: FakeDNS(answers: answers))
        var s = statuses(report)
        XCTAssertEqual(s["online.spf"], .fail, "include without a record")
        XCTAssertEqual(s["online.dmarc"], .fail)
        XCTAssertEqual(report.checks.first { $0.id == "online.dkim.shop.test.s1" }?.title, "DKIM key: RSA 1024 bits")
        XCTAssertEqual(s["online.dkim.shop.test.s1"], .warning)
        XCTAssertEqual(s["online.dkim.shop.test.s1.test"], .warning)
        XCTAssertEqual(s["online.dkim.shop.test.old"], .fail)
        XCTAssertEqual(report.checks.first { $0.id == "online.dkim.shop.test.none" }?.title, "DKIM key missing")
        XCTAssertEqual(s["online.mx"], .warning)
        XCTAssertEqual(s["online.rdns"], .fail)
        let blocklists = report.checks.first { $0.id == "online.blocklists" }!
        XCTAssertEqual(blocklists.status, .fail)
        XCTAssertTrue(blocklists.detail.contains("listed on SpamCop"))
        XCTAssertTrue(blocklists.detail.contains("Spamhaus ZEN refused the query"), "A refusal must not count as not listed")
        XCTAssertTrue(blocklists.detail.contains("Barracuda didn't answer"))

        // Falls back to the organizational domain for DMARC, and counts lookups past the limit.
        answers["bounce.shop.test txt"] = .records(["v=spf1 " + (1...11).map { "a:h\($0).test" }.joined(separator: " ") + " -all"])
        report = await OnlineChecks.run(try input(from: "mail.example.co.uk", ip: "2001:db8::1"), resolver: FakeDNS(answers: answers))
        s = statuses(report)
        XCTAssertEqual(report.checks.first { $0.id == "online.spf" }?.title, "SPF needs too many lookups")
        XCTAssertEqual(s["online.dmarc"], .warning, "p=none at example.co.uk")
        XCTAssertEqual(s["online.blocklists"], .info, "IPv6")
    }

    func testUnreachableDNSIsNotAPass() async throws {
        struct Offline: DNSResolver { func lookup(_ name: String, _ type: DNSRecordType) async -> DNSAnswer { .failed } }
        let report = await OnlineChecks.run(try input(dkim: [("shop.test", "s1")]), resolver: Offline())
        XCTAssertFalse(report.checks.contains { $0.status == .pass || $0.status == .fail }, report.checks.map(\.title).description)
    }

    func testKeyParsingAndNames() {
        XCTAssertEqual(OnlineChecks.rsaKeyBits(base64: key1024), 1024)
        XCTAssertEqual(OnlineChecks.rsaKeyBits(base64: key3072), 3072, "Bare RSAPublicKey")
        XCTAssertNil(OnlineChecks.rsaKeyBits(base64: "AAAA"))
        XCTAssertNil(OnlineChecks.rsaKeyBits(base64: "not base64"))
        XCTAssertEqual(OnlineChecks.reverseName("192.0.2.7"), "7.2.0.192.in-addr.arpa")
        XCTAssertEqual(OnlineChecks.reverseName("192.0.2.7", zone: "bl.test"), "7.2.0.192.bl.test")
        XCTAssertEqual(OnlineChecks.reverseName("2001:db8::1"), "1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2.ip6.arpa")
        XCTAssertEqual(OnlineChecks.tags("v=DMARC1; p = reject ;rua=mailto:a@b"), ["v": "DMARC1", "p": "reject", "rua": "mailto:a@b"])
    }
}
