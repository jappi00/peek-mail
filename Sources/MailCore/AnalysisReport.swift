import Foundation

/// A printable HTML report of the analysis, for a PDF to hand to a customer or a mail provider.
public enum AnalysisReport {
    public static func html(analysis: HeaderAnalysis, message: MailMessage, online: OnlineReport?, fileName: String, created: Date = Date()) -> String {
        let e = MailDocument.escape
        var checks = analysis.checks
        if let online { checks += online.checks }
        let verdict = analysis.verdict(adding: online)
        // The report is in English, so its dates are too, whatever the Mac's region.
        let english = Locale(identifier: "en_US")
        let dateFormat = Date.FormatStyle(date: .long, time: .shortened, locale: english)
        let hopFormat = Date.FormatStyle(date: .numeric, time: .standard, locale: english)

        var meta: [(String, String)] = []
        if let from = message.from { meta.append(("From", from.formatted)) }
        if !message.to.isEmpty { meta.append(("To", message.to.map(\.formatted).joined(separator: ", "))) }
        if let date = message.date { meta.append(("Sent", date.formatted(dateFormat))) }
        if let id = HeaderAnalysis.values(of: "message-id", in: message.headers).first { meta.append(("Message-ID", id)) }
        meta.append(("File", fileName))

        var html = """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
        <title>Delivery report: \(e(message.subject.isEmpty ? fileName : message.subject))</title>
        <style>\(css)</style></head><body>
        <header>
          <div class="kicker">Email delivery report</div>
          <h1>\(e(message.subject.isEmpty ? "(No Subject)" : message.subject))</h1>
          <table class="meta">\(meta.map { "<tr><th>\($0.0)</th><td>\(e($0.1))</td></tr>" }.joined())</table>
        </header>
        <section class="verdict \(cssClass(verdict.status))">
          <div class="verdict-title">\(e(verdict.title))</div>
          <div>\(e(verdict.summary))\(analysis.verifiedDomain.map { ". Sender verified: <b>\(e($0))</b>" } ?? "")\(online == nil ? ". Online checks not run." : ".")</div>
        </section>        <p class="about">Created \(e(created.formatted(dateFormat))) with Peek Mail (peekmail.oesterl.ing). The checks are \
        based on the headers the receiving servers recorded\(online == nil ? "" : " and on DNS lookups at the time of this report"). \
        They describe this one mail; spam complaint rates and a provider's own reputation data aren't visible in a mail.</p>
        """

        for group in DeliveryCheck.Group.allCases {
            let rows = checks.filter { $0.group == group }
            guard !rows.isEmpty else { continue }
            html += "<section class=\"keep\"><h2>\(e(group.rawValue))</h2>"
            if group == .online, let online {
                html += "<p class=\"note\">Looked up on \(e(online.date.formatted(dateFormat))) through DNS.</p>"
            }
            html += "<table class=\"checks\">"
            html += rows.map { check in
                "<tr><td class=\"status\"><span class=\"pill \(cssClass(check.status))\">\(e(check.status.label))</span></td>"
                    + "<td><b>\(e(check.title))</b><br><span class=\"detail\">\(e(check.detail))</span></td></tr>"
            }.joined()
            html += "</table></section>"
        }

        if !analysis.authResults.isEmpty {
            html += "<section class=\"keep\"><h2>Authentication results</h2>"
            html += "<p class=\"note\">As recorded by \(e(analysis.authServer ?? "the receiving server")). These results are as reliable as the server that added them.</p>"
            html += "<table class=\"grid\"><tr><th>Check</th><th>Result</th><th>Domain</th><th>Remark</th></tr>"
            html += analysis.authResults.map { result in
                "<tr><td>\(e(result.method.title))</td><td><span class=\"pill \(cssClass(result.verdict))\">\(e(result.result))</span></td>"
                    + "<td>\(e(result.domain ?? "–"))</td><td class=\"detail\">\(e(result.comment ?? ""))</td></tr>"
            }.joined()
            html += "</table></section>"
        }

        if !analysis.hops.isEmpty {
            html += "<section class=\"keep\"><h2>Delivery route</h2>"
            if let total = analysis.totalTime { html += "<p class=\"note\">\(e(HeaderAnalysis.duration(total))) from the first to the last server.</p>" }
            html += "<table class=\"grid\"><tr><th>#</th><th>Received by</th><th>From</th><th>Time</th><th>Wait</th></tr>"
            for (index, hop) in analysis.hops.enumerated() {
                let source = [hop.from, hop.ip.map { "[\($0)]" }].compactMap { $0 }.joined(separator: " ")
                let transport = [hop.transport, hop.isEncrypted ? "TLS" : nil].compactMap { $0 }.joined(separator: ", ")
                html += "<tr><td>\(index + 1)</td><td>\(e(hop.by ?? "–"))<br><span class=\"detail\">\(e(transport))</span></td>"
                    + "<td>\(e(source.isEmpty ? "–" : source))</td>"
                    + "<td class=\"nowrap\">\(e(hop.date?.formatted(hopFormat) ?? "–"))</td>"
                    + "<td class=\"nowrap\">\(e(hop.delay.map(HeaderAnalysis.delayText) ?? ""))</td></tr>"
            }
            html += "</table></section>"
        }

        if let online, !online.records.isEmpty {
            html += "<section><h2>DNS records</h2>"
            html += online.records.map { "<div class=\"keep\"><h3>\(e($0.title))</h3><pre>\(e($0.value))</pre></div>" }.joined()
            html += "</section>"
        }

        let relevant = ["return-path", "received", "authentication-results", "received-spf", "arc-authentication-results",
                        "dkim-signature", "from", "sender", "reply-to", "to", "date", "message-id", "list-unsubscribe",
                        "list-unsubscribe-post", "list-id", "x-spam-status", "x-spamd-result", "x-forefront-antispam-report",
                        "x-ms-exchange-organization-scl"]
        let headers = message.headers.filter { relevant.contains($0.name.lowercased()) }
        if !headers.isEmpty {
            html += "<section><h2>Relevant headers</h2>"
            html += "<div class=\"headers\">\(headers.map { "<div><b>\(e($0.name)):</b> \(e($0.value))</div>" }.joined())</div></section>"
        }

        html += "</body></html>"
        return html
    }

    private static func cssClass(_ status: DeliveryCheck.Status) -> String {
        switch status {
        case .pass: "pass"
        case .warning: "warn"
        case .fail: "fail"
        case .info: "info"
        }
    }

    private static func cssClass(_ verdict: HeaderAnalysis.Verdict) -> String {
        switch verdict {
        case .pass: "pass"
        case .fail: "fail"
        case .neutral: "warn"
        }
    }

    private static let css = """
    * { -webkit-print-color-adjust: exact; print-color-adjust: exact; box-sizing: border-box; }
    html { background: #fff; }
    body { margin: 0; color: #1d1d1f; font: 10.5pt/1.45 -apple-system, "Helvetica Neue", sans-serif; }
    .kicker { font-size: 8.5pt; letter-spacing: .08em; text-transform: uppercase; color: #6e6e73; font-weight: 600; }
    h1 { font-size: 19pt; line-height: 1.2; margin: 4px 0 12px; }
    h2 { font-size: 12.5pt; margin: 22px 0 8px; padding-bottom: 4px; border-bottom: 1px solid #d9d9de; }
    h3 { font-size: 9.5pt; margin: 12px 0 4px; color: #3a3a3c; }
    table { border-collapse: collapse; width: 100%; }
    tr { page-break-inside: avoid; break-inside: avoid; }
    .meta th { text-align: left; color: #6e6e73; font-weight: 600; padding: 1px 14px 1px 0; width: 1%; white-space: nowrap; vertical-align: top; }
    .meta td { padding: 1px 0; word-break: break-word; }
    .verdict { margin: 18px 0 6px; padding: 12px 16px; border-radius: 10px; border: 1px solid; }
    .verdict-title { font-size: 14pt; font-weight: 700; margin-bottom: 2px; }
    .verdict.pass { background: #eaf7ee; border-color: #b6e2c3; }
    .verdict.warn { background: #fff5e6; border-color: #f3d29b; }
    .verdict.fail { background: #fdeceb; border-color: #f2b8b5; }
    .verdict.info { background: #f2f2f5; border-color: #d9d9de; }
    .checks td { padding: 6px 0; border-bottom: 1px solid #ececf0; vertical-align: top; }
    .checks td.status { width: 82px; padding-right: 10px; }
    .pill { display: inline-block; min-width: 62px; text-align: center; font-size: 8pt; font-weight: 700; border-radius: 20px; padding: 1px 8px; }
    .pill.pass { background: #d9f2e1; color: #1d7a3a; }
    .pill.warn { background: #fdebc8; color: #9a5b00; }
    .pill.fail { background: #fbd9d7; color: #b3261e; }
    .pill.info { background: #ececf0; color: #55555c; }
    .detail { color: #55555c; }
    .note { color: #6e6e73; margin: -2px 0 8px; font-size: 9.5pt; }
    .grid th { text-align: left; font-size: 8.5pt; color: #6e6e73; font-weight: 600; padding: 4px 8px 4px 0; border-bottom: 1px solid #d9d9de; }
    .grid td { padding: 5px 8px 5px 0; border-bottom: 1px solid #ececf0; vertical-align: top; word-break: break-word; }
    .nowrap { white-space: nowrap; }
    pre { font: 8pt/1.45 ui-monospace, Menlo, monospace; white-space: pre-wrap; overflow-wrap: anywhere; background: #f5f5f7;
          border-radius: 8px; padding: 8px 10px; margin: 0; }
    .headers > div { font: 8pt/1.45 ui-monospace, Menlo, monospace; white-space: pre-wrap; overflow-wrap: anywhere;
                     padding: 3px 0 3px 18px; text-indent: -18px; border-bottom: 1px solid #ececf0; break-inside: avoid; page-break-inside: avoid; }
    .headers b { color: #6b3fa0; }
    .keep { page-break-inside: avoid; break-inside: avoid; }
    h2, h3 { page-break-after: avoid; break-after: avoid; }
    .about { font-size: 8pt; color: #8e8e93; margin: 0 0 4px; }
    """
}
