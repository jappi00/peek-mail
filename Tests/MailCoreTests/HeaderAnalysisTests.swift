@testable import MailCore
import XCTest

final class HeaderAnalysisTests: XCTestCase {
    private func analyze(_ headers: String) throws -> HeaderAnalysis {
        HeaderAnalysis(message: try MailParser.parse(data: Data((headers + "\n\nBody").utf8)))
    }

    /// Titles of the checks that count against the mail, in order.
    private func titles(_ analysis: HeaderAnalysis) -> [String] {
        analysis.checks.filter { $0.status >= .warning }.map(\.title)
    }

    private func status(_ analysis: HeaderAnalysis, _ id: String) -> DeliveryCheck.Status? {
        analysis.checks.first { $0.id == id }?.status
    }

    func testVerifiedMailWithRoute() throws {
        let analysis = try analyze("""
        Received: from mail.example.com (mail.example.com. [192.0.2.10])
                by mx.google.com with ESMTPS id abc
                for <me@gmail.com>
                (version=TLS1_3 cipher=TLS_AES_256_GCM_SHA384 bits=256/256);
                Tue, 01 Dec 2026 10:10:03 -0800 (PST)
        Authentication-Results: mx.google.com;
               dkim=pass header.i=@example.com header.s=s1;
               spf=pass (google.com: domain of a@mail.example.com; ok) smtp.mailfrom=a@mail.example.com;
               dmarc=pass (p=REJECT sp=REJECT dis=NONE) header.from=example.com
        Received: from [10.0.0.5] (unknown [IPv6:2001:db8::1])
                by mail.example.com (Postfix) with ESMTP id X; Tue, 1 Dec 2026 18:00:00 +0000 (UTC)
        From: Ann <ann@example.com>
        Date: Tue, 1 Dec 2026 18:00:00 +0000
        """)
        XCTAssertEqual(analysis.verifiedDomain, "example.com")
        XCTAssertEqual(titles(analysis), ["Message format"], "Only the missing Message-ID")
        XCTAssertEqual(analysis.inboundHop?.by, "mx.google.com")
        XCTAssertEqual(analysis.inboundHop?.reverseDNS, .name("mail.example.com"))
        XCTAssertEqual(status(analysis, "server.rdns"), .pass)
        XCTAssertEqual(status(analysis, "server.tls"), .pass)
        XCTAssertEqual(analysis.authServer, "mx.google.com")
        XCTAssertEqual(analysis.authResults.map(\.method), [.spf, .dkim, .dmarc])
        XCTAssertEqual(analysis.authResults.map(\.domain), ["mail.example.com", "example.com", "example.com"])
        XCTAssertEqual(analysis.hops.map(\.by), ["mail.example.com", "mx.google.com"])
        XCTAssertEqual(analysis.hops.map(\.ip), ["2001:db8::1", "192.0.2.10"])
        XCTAssertEqual(analysis.hops.map(\.isEncrypted), [false, true])
        XCTAssertEqual(analysis.hops[1].delay, 603)
        XCTAssertEqual(analysis.totalTime, 603)
    }

    func testMicrosoftResultsWithoutServerName() throws {
        let analysis = try analyze("""
        Received: from A.outlook.com (2603:10a6:20b::5) by B.outlook.com with Microsoft SMTP Server (version=TLS1_2, cipher=X) id 15.20 via Frontend Transport; Tue, 1 Dec 2026 10:00:00 +0000
        Authentication-Results: spf=pass (sender IP is 192.0.2.1) smtp.mailfrom=example.com; dkim=none (message not signed) header.d=none;dmarc=bestguesspass action=none header.from=example.com;compauth=pass reason=109
        From: a@example.com
        """)
        XCTAssertNil(analysis.authServer)
        XCTAssertEqual(analysis.authResults.map(\.result), ["pass", "none", "bestguesspass", "pass"])
        XCTAssertNil(analysis.authResults[1].domain)
        XCTAssertEqual(analysis.verifiedDomain, "example.com")
        XCTAssertEqual(analysis.hops[0].transport, "Microsoft SMTP Server")
        XCTAssertEqual(analysis.hops[0].ip, "2603:10a6:20b::5")
        XCTAssertTrue(analysis.hops[0].isEncrypted)
    }

    func testSpoofedSender() throws {
        let analysis = try analyze("""
        Return-Path: <x@evil.test>
        Authentication-Results: mx.example.org; spf=pass smtp.mailfrom=evil.test; dmarc=fail header.from=bank.example
        Authentication-Results: mx.example.org; dkim=pass header.d=evil.test; dmarc=pass header.from=bank.example
        From: "service@paypal.com" <info@bank.example>
        Reply-To: x@evil.test
        """)
        XCTAssertNil(analysis.verifiedDomain, "A lower DMARC result must not override the topmost one")
        XCTAssertEqual(titles(analysis), ["DMARC failed", "The sender's name shows a different address",
                                          "Replies go to a different domain", "Bounces go to a different domain",
                                          "Message format"])
        XCTAssertEqual(status(analysis, "auth.dmarc"), .info, "A failed DMARC counts once, as the sender check")
    }

    func testResultsOfOtherServersAreIgnored() throws {
        let analysis = try analyze("""
        Authentication-Results: mx.example.org; spf=none smtp.mailfrom=bank.example
        Authentication-Results: mx.forged.test; dkim=pass header.d=bank.example; dmarc=pass header.from=bank.example
        From: info@bank.example
        """)
        XCTAssertEqual(analysis.authResults.map(\.method), [.spf])
        XCTAssertNil(analysis.verifiedDomain)
        XCTAssertEqual(status(analysis, "sender.verified"), .fail)
        XCTAssertEqual(status(analysis, "auth.spf"), .fail)
    }

    func testPassForAnotherDomainDoesNotVerify() throws {
        let analysis = try analyze("""
        Authentication-Results: mx.example.org; spf=pass smtp.mailfrom=b@sender.test; dkim=pass header.d=sender.test
        From: a@example.co.uk
        """)
        XCTAssertNil(analysis.verifiedDomain)
        XCTAssertEqual(analysis.checks.first?.title, "Sender not verified")
    }

    func testForwardedMailKeepsVerification() throws {
        let analysis = try analyze("""
        Authentication-Results: mx.example.org; spf=softfail smtp.mailfrom=a@example.com; dkim=pass header.d=example.com; dmarc=pass header.from=example.com
        From: a@example.com
        """)
        XCTAssertEqual(analysis.verifiedDomain, "example.com")
        XCTAssertEqual(titles(analysis), ["SPF failed", "Message format"])
        XCTAssertEqual(status(analysis, "auth.spf"), .warning, "DMARC passed through DKIM")
    }

    func testInternalExchangeMailIsNotFlagged() throws {
        let headers = """
        Authentication-Results: dkim=none (message not signed) header.d=none;dmarc=none action=none header.from=example.com;
        X-MS-Exchange-Organization-AuthAs: Internal
        From: a@example.com
        """
        let internalMail = try analyze("Received: from A by B with Microsoft SMTP Server id 15; Tue, 1 Dec 2026 10:00:00 +0000\n" + headers)
        XCTAssertEqual(status(internalMail, "sender.verified"), .info)
        XCTAssertEqual(status(internalMail, "auth.dmarc"), .info)
        // Outside of Exchange anyone can add the header.
        XCTAssertEqual(status(try analyze(headers), "sender.verified"), .fail)
    }

    func testReceivedSPFFallback() throws {
        let analysis = try analyze("""
        Received-SPF: Pass (mx: domain of a@example.com) client-ip=192.0.2.1; envelope-from="a@example.com"; helo=x
        From: a@example.com
        """)
        XCTAssertEqual(analysis.authResults.map(\.result), ["pass"])
        XCTAssertEqual(analysis.verifiedDomain, "example.com")
    }

    func testClockSkewAndUnusualDates() throws {
        let analysis = try analyze("""
        Received: from b by c with SMTP; Tue, 1 Dec 2026 09:59:58 +0000
        Received: from a by b with SMTP; 2026-12-01 10:00:00.123456 +0000 UTC m=+0.5
        Received: (qmail 123 invoked by uid 89); 1 Dec 2026 09:59:59 -0000
        From: a@example.com
        Date: Sat, 28 Nov 2026 10:00:00 +0000
        """)
        XCTAssertEqual(analysis.hops.map(\.by), [nil, "b", "c"])
        XCTAssertEqual(analysis.hops.map(\.delay), [nil, 1, -2])
        XCTAssertEqual(analysis.totalTime, 0)
        XCTAssertEqual(HeaderAnalysis.delayText(-2), "clock 2s behind")
        XCTAssertEqual(titles(analysis), ["The date doesn't match the delivery"])
        XCTAssertEqual(analysis.verdict.title, "No problems, 1 warning")
    }

    func testMalformedHeadersDoNotCrash() throws {
        for header in ["Received:", "Received: ;;;", "Received: from", "Received: from (((", "Received: from \"a by b; c",
                       "Authentication-Results:", "Authentication-Results: ;=;spf=", "Received-SPF: ()", "Reply-To: @", "From: <>"] {
            let analysis = try analyze(header + "\nFrom: @")
            XCTAssertFalse(analysis.report.isEmpty)
        }
    }

    func testNewsletterRequirements() throws {
        let headers = """
        Received: from out.mailer.test (out.mailer.test [192.0.2.7]) by mx.example.org with ESMTP; Tue, 1 Dec 2026 10:00:00 +0000
        Authentication-Results: mx.example.org; spf=pass smtp.mailfrom=bounce.shop.test; dkim=pass header.d=shop.test; dmarc=pass (p=NONE) header.from=shop.test
        Received: from x (unknown [198.51.100.9]) by out.mailer.test with ESMTP; Tue, 1 Dec 2026 09:59:59 +0000
        From: Shop <news@shop.test>
        Date: Tue, 1 Dec 2026 10:00:00 +0000
        Message-ID: <1@shop.test>
        X-Spam-Status: No, score=-0.4 required=5.0 tests=DKIM_VALID
        X-Forefront-Antispam-Report: CIP:192.0.2.7;SFV:NSPM;SCL:5;
        """
        let analysis = try analyze(headers + "\nList-Unsubscribe: <mailto:u@shop.test>")
        XCTAssertEqual(status(analysis, "auth.dmarc"), .warning, "p=none")
        XCTAssertEqual(status(analysis, "bulk.unsubscribe"), .fail)
        XCTAssertEqual(status(analysis, "server.tls"), .warning)
        XCTAssertEqual(status(analysis, "server.rdns"), .pass, "Only the handover to the recipient counts, not internal hops")
        XCTAssertEqual(analysis.spamScores.map(\.status), [.pass, .fail])
        XCTAssertEqual(status(analysis, "bulk.format"), .pass)

        let oneClick = try analyze(headers + "\nList-Unsubscribe: <https://shop.test/u/1>, <mailto:u@shop.test>\nList-Unsubscribe-Post: List-Unsubscribe=One-Click")
        XCTAssertEqual(status(oneClick, "bulk.unsubscribe"), .pass)
        let list = try analyze(headers + "\nList-Unsubscribe: <mailto:u@shop.test>\nList-Post: <mailto:list@shop.test>")
        XCTAssertEqual(status(list, "bulk.unsubscribe"), .info, "Discussion lists aren't held to the newsletter rule")
    }

    func testMissingReverseDNS() throws {
        let analysis = try analyze("""
        Received: from helo.test (unknown [203.0.113.5]) by mx.example.org with ESMTPS (TLS1.3); Tue, 1 Dec 2026 10:00:00 +0000
        Authentication-Results: mx.example.org; spf=pass smtp.mailfrom=a.test
        From: a@a.test
        """)
        XCTAssertEqual(status(analysis, "server.rdns"), .fail)
        XCTAssertEqual(status(analysis, "server.tls"), .pass)
    }

    func testContentChecks() throws {
        let html = #"""
        <html><head><style>.x{}</style></head><body>
        <a href="https://evil.test/login">www.paypal.com</a>
        <a href="https://bit.ly/abc">Offer</a> <a href="http://shop.test/a">plain</a>
        <a href="https://news.shop.test/x">shop.test</a>
        <img src="cid:a"> <img src="https://t.test/p.gif" width="1" height="1"> <img src="cid:b" alt="Logo">
        <script>alert(1)</script></body></html>
        """#
        let mail = "From: a@shop.test\nContent-Type: text/html\n\n" + html
        let analysis = HeaderAnalysis(message: try MailParser.parse(data: Data(mail.utf8)))
        let content = analysis.checks.filter { $0.group == .content }
        XCTAssertEqual(content.map(\.id), ["content.text", "content.size", "content.alt", "content.images", "content.active",
                                           "content.misleading", "content.shorteners", "content.http"])
        XCTAssertEqual(content.first { $0.id == "content.alt" }?.title, "1 image without alt text", "Tracking pixels don't count")
        XCTAssertTrue(content.first { $0.id == "content.misleading" }!.detail.contains("“www.paypal.com” leads to evil.test"))
        XCTAssertFalse(content.first { $0.id == "content.misleading" }!.detail.contains("shop.test”"), "Same organization is fine")
    }

    func testOrganizationsAndDurations() {
        XCTAssertTrue(HeaderAnalysis.isSameOrganization("mail.example.com", "example.com"))
        XCTAssertTrue(HeaderAnalysis.isSameOrganization("a.example.co.uk", "example.co.uk"))
        XCTAssertFalse(HeaderAnalysis.isSameOrganization("other.co.uk", "example.co.uk"))
        XCTAssertFalse(HeaderAnalysis.isSameOrganization("example.com.evil.test", "example.com"))
        XCTAssertEqual(HeaderAnalysis.duration(0.2), "0s")
        XCTAssertEqual(HeaderAnalysis.duration(603), "10m 3s")
        XCTAssertEqual(HeaderAnalysis.duration(90_000), "1d 1h")
        XCTAssertEqual(HeaderAnalysis.duration(86_405), "1d")
    }
}
