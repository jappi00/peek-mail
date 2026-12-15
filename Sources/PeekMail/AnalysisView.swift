import AppKit
import MailCore
import SwiftUI

/// The delivery checklist: verdict, checks by group, optional online checks, authentication results and the route.
struct AnalysisView: View {
    let message: MailMessage
    let item: HistoryItem
    @State private var online = OnlineCheckStore.shared

    var body: some View {
        let analysis = HeaderAnalysis(message: message)
        let report = online.report(for: item.id)
        let verdict = analysis.verdict(adding: report)
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield")
                    .foregroundStyle(.secondary)
                Text("Delivery analysis")
                    .font(.callout)
                Spacer()
                Button {
                    let html = AnalysisReport.html(analysis: analysis, message: message, online: report, fileName: item.fileName)
                    let subject = message.subject.isEmpty ? (item.fileName as NSString).deletingPathExtension : message.subject
                    MailPrinter.exportPDF(html: html, suggestedName: "Delivery report – \(subject)")
                } label: {
                    Label("Export PDF…", systemImage: "arrow.down.doc")
                }
                .help("Save the analysis as a PDF report, for example for a customer or a mail provider")
                CopyReportButton(report: analysis.report + (report.map { "\n\n" + DeliveryCheck.reportLines($0.checks).joined(separator: "\n") } ?? ""))
            }
            .controlSize(.small)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Divider()

            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 26) {
                    VerdictBanner(verdict: verdict, verifiedDomain: analysis.verifiedDomain)
                    ForEach(DeliveryCheck.Group.allCases, id: \.self) { group in
                        if group == .online {
                            OnlineSection(analysis: analysis, message: message, item: item)
                                .id("online")
                        } else {
                            let rows = analysis.checks.filter { $0.group == group }
                            if !rows.isEmpty {
                                CheckGroup(title: group.rawValue, checks: rows)
                            }
                        }
                    }
                    if !analysis.authResults.isEmpty {
                        AuthenticationSection(analysis: analysis)
                    }
                    DeliverySection(analysis: analysis)
                }
                .textSelection(.enabled)
                .frame(maxWidth: 760, alignment: .leading)
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: report?.date) {
                // With `-PeekMailCheckOnline` (screenshots), show the results once they're in.
                if report != nil, ProcessInfo.processInfo.arguments.contains("-PeekMailCheckOnline") {
                    proxy.scrollTo("online", anchor: .top)
                }
            }
            }
        }
    }
}

extension DeliveryCheck.Status {
    var symbol: String {
        switch self {
        case .pass: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .fail: "xmark.octagon.fill"
        case .info: "info.circle.fill"
        }
    }

    var color: Color {
        switch self {
        case .pass: .green
        case .warning: .orange
        case .fail: .red
        case .info: .secondary
        }
    }
}

private struct VerdictBanner: View {
    let verdict: DeliveryCheck.Verdict
    let verifiedDomain: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: verdict.status == .pass ? "checkmark.seal.fill" : verdict.status.symbol)
                .font(.title2)
                .foregroundStyle(verdict.status.color)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verdict.title).font(.title3.weight(.semibold))
                Text(verdict.summary + (verifiedDomain.map { ". Sender verified: \($0)" } ?? ""))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(verdict.status.color.opacity(verdict.status == .info ? 0.08 : 0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CheckGroup: View {
    let title: String
    let checks: [DeliveryCheck]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: title)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(checks) { CheckRow(check: $0) }
            }
        }
    }
}

private struct CheckRow: View {
    let check: DeliveryCheck

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: check.status.symbol)
                .foregroundStyle(check.status.color)
                .frame(width: 18)
                .help(check.status.label)
                .accessibilityLabel(check.status.label)
            VStack(alignment: .leading, spacing: 2) {
                Text(check.title).font(.callout.weight(.semibold))
                Text(check.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
    }
}

/// Opt-in DNS checks. Nothing goes out until the user clicks, and the text says exactly what does.
private struct OnlineSection: View {
    let analysis: HeaderAnalysis
    let message: MailMessage
    let item: HistoryItem
    @State private var store = OnlineCheckStore.shared
    @State private var showsRecords = false

    var body: some View {
        let input = OnlineChecks.Input(analysis: analysis, message: message)
        if input.canRun {
            VStack(alignment: .leading, spacing: 10) {
                SectionTitle(title: DeliveryCheck.Group.online.rawValue,
                             detail: store.report(for: item.id).map { "Checked \($0.date.formatted(date: .omitted, time: .shortened))" })
                switch store.states[item.id] {
                case nil:
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Look up the sender's SPF, DMARC and DKIM records, its mail servers and reverse DNS, and check the sending server against \(OnlineChecks.blocklists.count) blocklists.")
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(privacyNote(input))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            store.run(for: item.id, input: input)
                        } label: {
                            Label("Check Online", systemImage: "globe")
                        }
                    }
                    .padding(14)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                case .running:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("Looking up DNS records and blocklists…").font(.callout).foregroundStyle(.secondary)
                    }
                case .done(let report):
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(report.checks) { CheckRow(check: $0) }
                    }
                    HStack(spacing: 12) {
                        if !report.records.isEmpty {
                            Button(showsRecords ? "Hide DNS Records" : "Show DNS Records") { showsRecords.toggle() }
                        }
                        Button("Check Again") { store.run(for: item.id, input: input) }
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                    if showsRecords {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(Array(report.records.enumerated()), id: \.offset) { _, record in
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(record.title).font(.caption.weight(.semibold))
                                    Text(record.value)
                                        .font(.system(.caption, design: .monospaced))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .padding(8)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }
                    }
                }
            }
            .task(id: item.id) {
                // Launch argument `-PeekMailCheckOnline YES` runs the checks right away (for screenshots).
                // Read from the launch arguments only, so a stored default can't turn on lookups unasked.
                if ProcessInfo.processInfo.arguments.contains("-PeekMailCheckOnline"), store.states[item.id] == nil {
                    store.run(for: item.id, input: input)
                }
            }
        }
    }

    private func privacyNote(_ input: OnlineChecks.Input) -> String {
        let domains = [input.fromDomain, input.envelopeDomain].compactMap { $0 }
            .reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        var looked: [String] = []
        if !domains.isEmpty { looked.append("the sender's domain\(domains.count == 1 ? "" : "s") (\(domains.joined(separator: ", ")))") }
        if let ip = input.serverIP { looked.append("the sending server's address (\(ip))") }
        return "Only \(looked.joined(separator: " and ")) go out, as DNS queries through your Mac's resolver. "
            + "The mail itself stays on your Mac, and its links are never opened: that could count as a click or even unsubscribe the recipient."
    }

}

private struct CopyReportButton: View {
    let report: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
            copied = true
        } label: {
            Label(copied ? "Copied" : "Copy Report", systemImage: copied ? "checkmark" : "doc.on.doc")
        }
        .help("Copy the analysis as plain text")
        .onChange(of: report) { copied = false }
    }
}

private struct SectionTitle: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.headline)
            Spacer()
            if let detail {
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct AuthenticationSection: View {
    let analysis: HeaderAnalysis

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionTitle(title: "Authentication results", detail: analysis.authServer.map { "Checked by \($0)" })
            if analysis.authResults.isEmpty {
                Text("The headers contain no SPF, DKIM or DMARC results.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 9) {
                    ForEach(Array(analysis.authResults.enumerated()), id: \.offset) { _, result in
                        GridRow {
                            Text(result.method.title)
                                .font(.callout.weight(.semibold))
                            Text(result.result)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(color(for: result.verdict))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(color(for: result.verdict).opacity(0.14), in: Capsule())
                            VStack(alignment: .leading, spacing: 1) {
                                if let domain = result.domain {
                                    Text(domain).font(.callout)
                                }
                                Text(explanation(for: result.method))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .help(result.comment ?? "")
                        }
                    }
                }
                Text("These results are only as reliable as the server that added them. Trust them if it belongs to the recipient's mail provider.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func color(for verdict: HeaderAnalysis.Verdict) -> Color {
        switch verdict {
        case .pass: .green
        case .fail: .red
        case .neutral: .orange
        }
    }

    private func explanation(for method: HeaderAnalysis.Method) -> String {
        switch method {
        case .spf: "Whether the delivering server may send for this domain"
        case .dkim: "Whether this domain signed the mail and it arrived unchanged"
        case .dmarc: "Whether SPF or DKIM matches the domain in the From address"
        case .arc: "Whether results passed on by forwarding servers are intact"
        case .compauth: "Microsoft's overall verdict on the sender"
        }
    }
}

private struct DeliverySection: View {
    let analysis: HeaderAnalysis

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionTitle(title: "Delivery route", detail: analysis.totalTime.map { "\(HeaderAnalysis.duration($0)) in total" })
            if analysis.hops.isEmpty {
                Text("The headers don't list any servers. This is normal for sent mail and drafts.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(analysis.hops.enumerated()), id: \.offset) { index, hop in
                        HopRow(hop: hop, isFirst: index == 0, isLast: index == analysis.hops.count - 1)
                    }
                }
            }
        }
    }
}

private struct HopRow: View {
    let hop: HeaderAnalysis.Hop
    let isFirst: Bool
    let isLast: Bool

    /// Waits from five minutes on stand out.
    private var isSlow: Bool { (hop.delay ?? 0) >= 300 }

    private var source: String? {
        guard let from = hop.from else { return hop.ip.map { "from \($0)" } }
        guard let ip = hop.ip, !from.contains(ip) else { return "from \(from)" }
        return "from \(from) (\(ip))"
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 0) {
                Rectangle().fill(isFirst ? Color.clear : Color(nsColor: .separatorColor)).frame(width: 2, height: 5)
                Circle().fill(isSlow ? Color.orange : Color.accentColor).frame(width: 9, height: 9)
                Rectangle().fill(isLast ? Color.clear : Color(nsColor: .separatorColor)).frame(width: 2)
            }
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(hop.by ?? "Unknown server")
                    .font(.callout.weight(.medium))
                if let source {
                    Text(source)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 4) {
                    if hop.isEncrypted {
                        Label("TLS", systemImage: "lock.fill")
                            .labelStyle(.titleAndIcon)
                            .help("Received over an encrypted connection")
                    }
                    if let transport = hop.transport {
                        Text(hop.isEncrypted ? "· \(transport)" : transport)
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .padding(.bottom, isLast ? 0 : 16)

            Spacer(minLength: 12)

            VStack(alignment: .trailing, spacing: 2) {
                if let delay = hop.delay {
                    Text(HeaderAnalysis.delayText(delay))
                        .font(.callout.weight(isSlow ? .semibold : .regular))
                        .foregroundStyle(isSlow ? Color.orange : Color.primary)
                }
                if let date = hop.date {
                    Text(date.formatted(date: .abbreviated, time: .standard))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .monospacedDigit()
            .fixedSize()
        }
    }
}
