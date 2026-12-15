# Peek Mail

A small, native macOS app for viewing exported emails. Drop in `.eml` or Outlook `.msg` files and read them the way they were meant to look, with no mail account, no Outlook and no setup.

Built with SwiftUI. The only third-party dependency is [Sparkle](https://sparkle-project.org) for updates. Website: [peekmail.oesterl.ing](https://peekmail.oesterl.ing)

## Features

- **Opens `.eml`, `.msg` and Apple Mail's `.emlx` files.** Drag them onto the window or Dock icon, use <kbd>⌘O</kbd>, or double-click them in Finder (several files at once work too). Large files open in the background without freezing the window.
- **Rendered messages.** HTML mails render with inline images; plain-text mails get clickable links. Attached emails open right inside the viewer.
- **Outlook `winmail.dat` unpacked.** Mails from Outlook or Exchange that hide their body and attachments in a TNEF `winmail.dat` part show their real content. A `winmail.dat` you saved on its own opens too: drag it into the window or use <kbd>⌘O</kbd>.
- **Quick Look.** Press <kbd>Space</kbd> on an `.msg` file in Finder to preview it without opening the app. For `.eml` files macOS uses Apple Mail's preview by default; to use Peek Mail's instead, turn off Mail under *System Settings → General → Login Items & Extensions → Quick Look*.
- **Find, print and export.** Search inside the message with <kbd>⌘F</kbd>, print with <kbd>⌘P</kbd>, or export as PDF with <kbd>⇧⌘E</kbd>, always with the header (sender, recipients, date, attachments) above the body.
- **History sidebar.** Every opened mail is kept with sender, subject and date, with search. Re-opening the same file jumps back to its entry instead of adding a duplicate.
- **Privacy and safety by default.**
  - Remote images, stylesheets and tracking pixels are blocked until you click *Load Images*.
  - JavaScript in mails is disabled, and mails can't navigate, submit forms or open local files or apps.
  - Opened attachments are marked as downloaded so Gatekeeper checks them, and programs or scripts ask for confirmation first.
- **Clickable addresses.** Click a sender or recipient to see the full address, copy it, or start a new email.
- **Attachments.** Open them with a click or save them anywhere.
- **Debugging tools.**
  - *Analysis* view with a delivery checklist: whether SPF, DKIM and DMARC confirm the sender, reverse DNS and TLS of the sending server, spam filter scores, the Gmail, Yahoo and Microsoft sender requirements (one-click unsubscribe, message format), and the content (plain-text version, Gmail's 102 KB limit, images without alt text, links that show a different address than they open, shortened links, risky attachments). Plus the route with the delay at each server.
  - Optional **Check Online**: looks up the sender's SPF, DMARC and DKIM records, MX, forward-confirmed reverse DNS and 8 IP blocklists plus the Spamhaus domain list.
  - **Export PDF…** writes a neutral delivery report, for showing a customer that their mail is set up correctly or for reporting a problem to a mail provider. Or copy it as plain text.
  - *Headers* view with every header in original order and decoded values for `=?utf-8?…?=` words.
  - *Source* view with the raw `.eml` source (or extracted data for binary `.msg` and `winmail.dat` files).
  - Syntax highlighting for header names, SPF/DKIM/DMARC results, addresses, MIME boundaries, base64 data and HTML tags.
  - Search with match highlighting and <kbd>⌘F</kbd>.

## Install

### Download

Download **[PeekMail.dmg](https://github.com/jappi00/peek-mail/releases/latest/download/PeekMail.dmg)** from the [latest release](https://github.com/jappi00/peek-mail/releases/latest), open it and drag *Peek Mail* to *Applications*.

Releases are universal (Apple Silicon and Intel), signed with a Developer ID and notarized by Apple. They require macOS 14 Sonoma or later.

### Build from source

Requires Xcode 16 or later (make sure it's the active developer directory: `sudo xcode-select -s /Applications/Xcode.app`). The Command Line Tools alone aren't enough, because they lack the SwiftUI macro plugins needed together with the Sparkle package.

```bash
git clone https://github.com/jappi00/peek-mail.git
cd peek-mail
./build.sh            # builds "build/Peek Mail.app"
./build.sh --install  # builds and copies it to /Applications
```

Local builds are signed ad hoc and run without Gatekeeper warnings on the Mac they were built on.

### Open `.eml` files with Peek Mail by default

Peek Mail registers itself for `.eml`, `.emlx` and `.msg`, but Apple Mail usually stays the default for `.eml`. To change that, right-click an `.eml` file → **Get Info** → **Open with:** *Peek Mail* → **Change All…**

## Command-line tool

Peek Mail includes a `peekmail` command. Choose **Peek Mail → Install Command Line Tool…** to link it into `/usr/local/bin`; it updates together with the app.

```bash
peekmail check mail.eml                          # delivery checklist, like the Analysis view
peekmail check --online --pdf report.pdf mail.eml   # with DNS checks, saved as a PDF report
peekmail check --json -q *.eml                   # JSON for scripts
peekmail show mail.msg                           # sender, recipients and the text
peekmail headers mail.eml
peekmail attachments --save ~/Desktop winmail.dat
peekmail pdf mail.eml                            # the mail itself as a PDF
peekmail open mail.eml                           # open in Peek Mail
cat mail.eml | peekmail check -                  # read from standard input
```

`check` exits with 1 when it finds a problem (with `--strict` also on warnings) and 2 on errors, so it can run in CI. Run `peekmail help` for all options.

## Privacy

- Everything happens locally, and Peek Mail collects no data.
- The only connection Peek Mail makes on its own is the optional update check (via [Sparkle](https://sparkle-project.org)). On first launch Peek Mail asks whether to check automatically, and you can change that anytime in **Settings**. A check downloads a small update list from `peekmail.oesterl.ing` (served by Cloudflare and GitHub), which see your IP address and Peek Mail version. Nothing else is sent, and never anything about your emails.
- To keep the history working after you move or delete the original files, Peek Mail stores a copy of every opened mail in `~/Library/Application Support/PeekMail`. **File → Clear History…** or the *Clear All* button deletes them.
- Remote content in HTML mails is blocked until you allow it for that message.
- **Check Online** in the Analysis view (and `peekmail check --online`) only runs when you ask for it. It sends DNS queries through your Mac's resolver for the sender's domains, its DKIM selectors and the sending server's IP address (including to the blocklist operators). The mail's content never leaves your Mac, and links in mails are never opened, since that could count as a click or unsubscribe the recipient.

## Project structure

```
Sources/
├── MailCore/            Parsing library (Foundation only)
│   ├── EMLParser.swift      MIME, encoded words, charsets, RFC 2231 parameters
│   ├── CompoundFile.swift   OLE2 / Compound File Binary reader
│   ├── MSGParser.swift      Outlook .msg properties, recipients, attachments
│   ├── RTF.swift            Compressed RTF + HTML de-encapsulation
│   ├── HeaderAnalysis.swift Delivery route, SPF/DKIM/DMARC results, spam scores
│   ├── DeliveryCheck.swift  The checklist and its verdict
│   ├── ContentAnalysis.swift Body, link and attachment checks
│   ├── OnlineChecks.swift   DNS checks: records, reverse DNS, blocklists
│   ├── SystemDNSResolver.swift DNS lookups through the system resolver (dnssd)
│   ├── AnalysisReport.swift HTML for the PDF report
├── MailRender/          WebKit printing and PDF export, shared by the app and the CLI
├── PeekMailCLI/         The `peekmail` command (Contents/Helpers/peekmail in the app)
│   ├── MailSource.swift     Source text for the debug view
│   └── SourceHighlighter.swift
├── PeekMail/            The SwiftUI app
└── maildump/            CLI that prints what the parser extracts
Tests/MailCoreTests/     Unit tests for the parsing library
Resources/Info.plist     Bundle metadata and document types
Scripts/                 Icon rendering, DMG packaging, notarization
website/                 Landing page (Cloudflare Workers static assets)
build.sh                 Builds the .app bundle
```

To debug parsing without the app:

```bash
swift run maildump path/to/mail.eml path/to/mail.msg
swift run maildump --dns _dmarc.example.com txt   # a single lookup
swift run PeekMailCLI check path/to/mail.eml      # the peekmail command, from source
swift test
```

## Releasing

Releases are built by [`.github/workflows/release.yml`](.github/workflows/release.yml) when a version tag is pushed:

```bash
git tag v1.0.0
git push origin v1.0.0
```

Release notes come from `release-notes/<tag>.md` (for example `release-notes/v1.2.0.md`) if that file exists, otherwise GitHub generates them. They're also shown in the in-app update window, so it's worth writing them by hand.

The workflow builds a universal app, signs it with the Developer ID certificate, notarizes and staples both the app and `PeekMail.dmg`, verifies them with Gatekeeper and publishes a GitHub release with a SHA-256 checksum.

It needs these repository secrets:

| Secret | Contents |
|---|---|
| `MACOS_CERTIFICATE_P12_BASE64` | *Developer ID Application* certificate with private key, exported as `.p12`, base64-encoded |
| `MACOS_CERTIFICATE_PASSWORD` | Password of the `.p12` file |
| `NOTARY_KEY_P8_BASE64` | App Store Connect API key (`.p8`), base64-encoded |
| `NOTARY_KEY_ID` | Key ID of that API key |
| `NOTARY_ISSUER_ID` | Issuer ID of that API key |

## Known limitations

- S/MIME signed or encrypted mails show the `smime.p7m` part as an attachment.
- Emails attached inside `.msg` files are skipped.
- `.partial.emlx` files don't contain their attachments, because Apple Mail stores those in separate files.
- Mails that store their body only as RTF are shown as plain text, without formatting, unless the RTF wraps an HTML mail.

Bug reports with (anonymized) sample files are very welcome.

## Support

- Questions and help: [support@oesterl.ing](mailto:support@oesterl.ing)
- Bugs and feature requests: [GitHub issues](https://github.com/jappi00/peek-mail/issues)
- Security issues: please report privately, see [SECURITY.md](SECURITY.md)

## Contributing

Issues and pull requests are welcome. Please avoid adding new dependencies and run `./build.sh` before opening a PR.

## License

[MIT](LICENSE) © 2026 Jan-Phillip Oesterling · [jp@oesterl.ing](mailto:jp@oesterl.ing) · [peekmail.oesterl.ing](https://peekmail.oesterl.ing)

Supported by [dispoly.net](https://dispoly.net)
