import AppKit
import MailCore
import SwiftUI

/// Explains the headers: whether the sender is verified, what looks unusual and how the mail travelled.
struct AnalysisView: View {
    let message: MailMessage

    var body: some View {
        let analysis = HeaderAnalysis(message: message)
        if message.headers.isEmpty {
            ContentUnavailableView("Nothing to Analyze", systemImage: "point.topleft.down.to.point.bottomright.curvepath",
                                   description: Text("This message doesn't contain transport headers."))
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.shield")
                        .foregroundStyle(.secondary)
                    Text("Header analysis")
                        .font(.callout)
                    Spacer()
                    CopyReportButton(report: analysis.report)
                }
                .controlSize(.small)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                Divider()

                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        summary(analysis)
                        AuthenticationSection(analysis: analysis)
                        DeliverySection(analysis: analysis)
                    }
                    .textSelection(.enabled)
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(24)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    @ViewBuilder
    private func summary(_ analysis: HeaderAnalysis) -> some View {
        if analysis.verifiedDomain != nil || !analysis.findings.isEmpty {
            VStack(spacing: 8) {
                if let domain = analysis.verifiedDomain {
                    FindingRow(symbol: "checkmark.seal.fill", color: .green, title: "Sent by \(domain)",
                               detail: "The authentication results confirm the domain in the From address. "
                                   + "They don't say whether the sender is trustworthy.")
                }
                ForEach(Array(analysis.findings.enumerated()), id: \.offset) { _, finding in
                    FindingRow(symbol: finding.severity == .warning ? "exclamationmark.triangle.fill" : "info.circle.fill",
                               color: finding.severity == .warning ? .red : .orange,
                               title: finding.title, detail: finding.detail)
                }
            }
        }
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

private struct FindingRow: View {
    let symbol: String
    let color: Color
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(color.opacity(0.1), in: RoundedRectangle(cornerRadius: 9))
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
            SectionTitle(title: "Authentication", detail: analysis.authServer.map { "Checked by \($0)" })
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
            SectionTitle(title: "Delivery", detail: analysis.totalTime.map { "\(HeaderAnalysis.duration($0)) in total" })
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
