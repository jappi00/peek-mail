@testable import MailCore
import XCTest

final class FileFormatTests: XCTestCase {
    // MARK: - .emlx

    private let eml = "Subject: Grüße\nFrom: Ann <ann@example.com>\n\nHello\n"

    private func emlx(_ eml: String, prefix: String? = nil) -> Data {
        Data(((prefix ?? "\(eml.utf8.count)       ") + "\n" + eml + "<?xml version=\"1.0\"?>\n<plist><dict/></plist>\n").utf8)
    }

    func testEMLX() throws {
        let message = try MailParser.parse(data: emlx(eml))
        XCTAssertEqual(message.subject, "Grüße")
        XCTAssertEqual(message.from?.email, "ann@example.com")
        XCTAssertEqual(message.textBody, "Hello\n", "The property list must not end up in the body")
        XCTAssertEqual(MailParser.sourceText(data: emlx(eml)), eml)
    }

    func testEMLXWithWrongLength() throws {
        XCTAssertEqual(try MailParser.parse(data: emlx(eml, prefix: "999999")).subject, "Grüße")
    }

    func testPlainEMLIsNotUnwrapped() {
        for text in [eml, "", "\n", "12", "12: a\n\nx", "-5\nSubject: a\n\n"] {
            XCTAssertEqual(MailParser.unwrapEMLX(Data(text.utf8)), Data(text.utf8))
        }
    }

    // MARK: - winmail.dat

    private func le32(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(value >> ($0 * 8) & 0xFF) } }

    private func attribute(_ level: UInt8, _ tag: Int, _ value: [UInt8]) -> [UInt8] {
        [level] + le32(tag) + le32(value.count) + value + [0, 0] // checksum isn't verified
    }

    private func property(_ type: Int, _ id: Int, _ value: [UInt8]) -> [UInt8] {
        let header = le32(id << 16 | type)
        if type == 0x0040 { return header + value }
        return header + le32(1) + le32(value.count) + value + [UInt8](repeating: 0, count: (4 - value.count % 4) % 4)
    }

    private func winmail(_ attributes: [UInt8]...) -> Data {
        Data([0x78, 0x9F, 0x3E, 0x22, 1, 0] + attributes.joined())
    }

    func testStandaloneWinmail() throws {
        let fileTime = 133_500_000_000_000_000 // 2024-01-17 21:20:00 UTC
        let properties = [
            property(0x001F, 0x0037, Array("Offer".data(using: .utf16LittleEndian)!)),
            property(0x001E, 0x0C1A, Array("Ann\0".utf8)),
            property(0x001E, 0x0C1F, Array("ann@example.com\0".utf8)),
            property(0x0040, 0x0039, le32(fileTime & 0xFFFF_FFFF) + le32(fileTime >> 32)),
            property(0x0102, 0x1013, Array("<p>Hi</p>".utf8)),
        ]
        let data = winmail(
            attribute(1, 0x0006_9003, le32(properties.count) + properties.joined()),
            attribute(2, 0x0006_9002, [0, 0]),
            attribute(2, 0x0001_8010, Array("offer.pdf\0".utf8)),
            attribute(2, 0x0006_800F, Array("%PDF".utf8)))

        XCTAssertTrue(MailParser.isWinmail(data))
        let message = try MailParser.parse(data: data)
        XCTAssertEqual(message.subject, "Offer")
        XCTAssertEqual(message.from, MailAddress(name: "Ann", email: "ann@example.com"))
        XCTAssertEqual(message.date, Date(timeIntervalSince1970: 1_705_526_400))
        XCTAssertEqual(message.htmlBody, "<p>Hi</p>")
        XCTAssertEqual(message.attachments.map(\.filename), ["offer.pdf"])
        XCTAssertEqual(message.attachments.map(\.data), [Data("%PDF".utf8)])
        XCTAssertTrue(MailParser.sourceText(data: data).contains("offer.pdf"))
    }

    func testWinmailSubjectAttribute() throws {
        let message = try MailParser.parse(data: winmail(
            attribute(1, 0x0001_8004, Array("Old style\0".utf8)), attribute(1, 0x0002_800C, Array("Body\0".utf8))))
        XCTAssertEqual(message.subject, "Old style")
        XCTAssertEqual(message.textBody, "Body")
        XCTAssertNil(message.from)
    }

    func testWinmailWithRTFBody() throws {
        let rtf = Array(#"{\rtf1\ansi\ansicpg1252{\fonttbl{\f0 Arial;}}{\*\generator X;}\f0 Caf\'e9 \b now\b0\par \u8364?5 \endash  \{ok\}}"#.utf8)
        let compressed = le32(rtf.count + 12) + le32(rtf.count) + le32(0x414C_454D) + le32(0) + rtf // stored uncompressed
        let message = try MailParser.parse(data: winmail(
            attribute(1, 0x0006_9003, le32(1) + property(0x0102, 0x1009, compressed))))
        XCTAssertNil(message.htmlBody)
        XCTAssertEqual(message.textBody, "Café now\n€5 – {ok}")
    }

    func testDamagedWinmailFails() {
        XCTAssertThrowsError(try MailParser.parse(data: winmail()))
        XCTAssertThrowsError(try MailParser.parse(data: winmail([1, 4, 0x80, 1, 0, 0xFF, 0xFF, 0xFF, 0xFF])))
        XCTAssertFalse(MailParser.isWinmail(Data([0x78, 0x9F])))
    }
}
