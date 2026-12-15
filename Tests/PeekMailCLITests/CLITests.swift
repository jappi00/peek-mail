@testable import PeekMailCLI
import XCTest

final class CLITests: XCTestCase {
    func testArguments() throws {
        let invocation = try Invocation(["check", "--online", "--pdf=out", "-q", "a.eml", "-", "--", "--weird.eml"])
        XCTAssertEqual(invocation.command, "check")
        XCTAssertEqual(invocation.flags, ["--online", "--quiet"])
        XCTAssertEqual(invocation.values, ["--pdf": "out"])
        XCTAssertEqual(invocation.files, ["a.eml", "-", "--weird.eml"])
        XCTAssertEqual(try Invocation(["pdf", "-o", "x.pdf", "a.eml"]).values, ["--output": "x.pdf"])

        XCTAssertThrowsError(try Invocation(["check"]), "needs a file")
        XCTAssertThrowsError(try Invocation(["check", "--pdf"]), "needs a value")
        XCTAssertThrowsError(try Invocation(["show", "--online", "a.eml"]), "option of another command")
        XCTAssertThrowsError(try Invocation(["frobnicate", "a.eml"]))
        XCTAssertTrue(CLI.needsAppKit(["check", "--pdf=x", "a.eml"]))
        XCTAssertFalse(CLI.needsAppKit(["check", "--online", "a.eml"]))
    }

    func testSafeNames() {
        XCTAssertEqual(Files.safeName("../../../etc/passwd"), "passwd")
        XCTAssertEqual(Files.safeName("..\\..\\evil.exe"), "evil.exe")
        XCTAssertEqual(Files.safeName(".hidden"), "hidden")
        XCTAssertEqual(Files.safeName("a:b\u{0}c.txt"), "a-b-c.txt")
        XCTAssertEqual(Files.safeName(".."), "attachment")
        XCTAssertEqual(Files.safeName(""), "attachment")
        XCTAssertEqual(Files.safeName("Rechnung März.pdf"), "Rechnung März.pdf")
    }

    func testPlainText() {
        let html = """
        <html><head><title>T</title><style>p { x: y }</style></head><body>
        <h1>Hello&nbsp;there</h1><!-- note --><p>Visit <a href="https://shop.test/a?x=1&amp;y=2">our   shop</a>,
        <a href="https://shop.test">https://shop.test</a> or <a href="mailto:a@b.test">a@b.test</a>.</p>
        <ul><li>One</li><li>Two &#8211; &#x2713; &auml;</li></ul><p>Bye<br>Team</p><script>alert(1)</script></body></html>
        """
        XCTAssertEqual(PlainText.from(html: html), """
        Hello there

        Visit our shop <https://shop.test/a?x=1&y=2>, https://shop.test or a@b.test.

        • One
        • Two – ✓ ä

        Bye
        Team
        """)
    }
}
