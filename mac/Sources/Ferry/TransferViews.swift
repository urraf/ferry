import AppKit
import FerryCore
import SwiftUI

struct TransfersSection: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transfers").font(.headline)
                Spacer()
                if model.transfers.contains(where: { $0.isFinished && !$0.isPaused }) {
                    Button("Clear Finished") { model.clearFinished() }
                        .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            LazyVStack(spacing: 8) {
                ForEach(model.transfers) { t in
                    TransferRow(item: t)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 14)
        }
        .background(Color.primary.opacity(0.02))
    }
}

struct TransferRow: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var item: TransferItem
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 8 : 12) {
            Image(systemName: icon)
                .font(.system(size: compact ? 18 : 22))
                .foregroundStyle(iconColor)
                .frame(width: compact ? 22 : 28)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 4) {
                    Text(item.title)
                        .font(compact ? .callout.weight(.medium) : .body.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(item.direction == .send ? "→ \(item.peerName)" : "← \(item.peerName)")
                        .font(compact ? .caption : .callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)
                }
                if showsProgress {
                    ProgressView(value: item.snapshot.fraction)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                }
                Text(status)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(statusColor)
                    .lineLimit(2)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 4)
            actions
        }
        .padding(compact ? 7 : 10)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.04)))
    }

    @ViewBuilder private var actions: some View {
        let s = item.snapshot.state
        if case .paused = s {
            HStack(spacing: 6) {
                if item.canResume {
                    Button("Resume") { model.resume(item) }
                        .buttonStyle(.borderedProminent)
                }
                Button { model.discard(item) } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .help("Discard")
            }
            .controlSize(.small)
        } else if !s.isFinished {
            Button { item.session?.cancel() } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Cancel")
        } else if item.kind == .text, let text = item.text {
            HStack(spacing: 6) {
                if let url = TextShare.singleURL(text) {
                    Button("Open") { NSWorkspace.shared.open(url) }
                }
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
            }
            .controlSize(.small)
        } else if item.direction == .receive, s == .done {
            HStack(spacing: 6) {
                if item.savedItems.count == 1, let u = item.savedItems.first, !u.hasDirectoryPath {
                    Button("Open") { NSWorkspace.shared.open(u) }
                }
                Button(compact ? "Show" : "Show in Finder") { model.reveal(item.savedItems) }
            }
            .controlSize(.small)
        }
    }

    private var showsProgress: Bool {
        guard item.kind == .files else { return false }
        switch item.snapshot.state {
        case .transferring, .finishing, .reconnecting: return true
        default: return false
        }
    }

    private var icon: String {
        if item.kind == .text { return item.direction == .send ? "text.bubble.fill" : "text.bubble" }
        switch item.snapshot.state {
        case .done: return "checkmark.circle.fill"
        case .failed, .declined: return "exclamationmark.circle.fill"
        case .cancelled: return "xmark.circle.fill"
        case .paused: return "pause.circle.fill"
        case .reconnecting: return "arrow.triangle.2.circlepath.circle.fill"
        default: return item.direction == .send ? "arrow.up.circle.fill" : "arrow.down.circle.fill"
        }
    }

    private var iconColor: Color {
        switch item.snapshot.state {
        case .done: return .green
        case .failed, .declined, .reconnecting: return .orange
        case .cancelled: return .secondary
        case .paused: return .yellow
        default: return .accentColor
        }
    }

    private var statusColor: Color {
        switch item.snapshot.state {
        case .failed, .declined: return .orange
        default: return .secondary
        }
    }

    private var status: String { TransferStatus.text(item) }
}

enum TransferStatus {
    @MainActor
    static func text(_ item: TransferItem) -> String {
        let s = item.snapshot
        switch s.state {
        case .connecting: return "Connecting…"
        case .waitingForAcceptance: return "Waiting for \(item.peerName) to accept…"
        case .transferring:
            // Already-received bytes count as done; MB/s only measures what moves now.
            if s.isResume && s.transferredBytes == 0 {
                return "Resuming… \(Fmt.bytes(s.bytesDone)) of \(Fmt.bytes(s.totalBytes)) already there"
            }
            var parts = ["\(Fmt.bytes(s.bytesDone)) of \(Fmt.bytes(s.totalBytes))"]
            if s.bytesPerSecond > 0 { parts.append(Fmt.rate(s.bytesPerSecond)) }
            let eta = Fmt.eta(s.etaSeconds)
            if !eta.isEmpty { parts.append(eta) }
            if s.isResume { parts.append("resumed") }
            return parts.joined(separator: " · ")
        case .finishing: return "Finishing…"
        case .reconnecting:
            return "Reconnecting… \(Fmt.bytes(s.bytesDone)) of \(Fmt.bytes(s.totalBytes)) sent"
        case .paused(let why):
            return "Paused at \(Fmt.bytes(s.bytesDone)) of \(Fmt.bytes(s.totalBytes)) — \(why)"
        case .done:
            if item.kind == .text {
                return item.direction == .send ? "Delivered" : "Copied to clipboard · \(item.text?.prefix(80) ?? "")"
            }
            let verb = item.direction == .send ? "Sent" : "Received"
            var t = "\(verb) \(Fmt.bytes(s.totalBytes))"
            if s.transferredBytes > 0 { t += " · \(Fmt.rate(s.bytesPerSecond)) avg" }
            if s.isResume { t += " · resumed (\(Fmt.bytes(s.resumedBytes)) were already there)" }
            return t
        case .declined(let r):
            return FerryError.rejected(r).localizedDescription
        case .failed(let m): return m
        case .cancelled: return "Cancelled"
        }
    }
}
