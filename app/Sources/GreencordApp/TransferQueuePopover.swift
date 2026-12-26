import SwiftUI

struct TransferQueuePopover: View {
    @Bindable var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Transfers")
                    .font(.headline)
                Spacer()
                if model.transfers.contains(where: { $0.status.isTerminal }) {
                    Button("Clear Done") {
                        model.clearCompletedTransfers()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
            }
            .padding(12)

            Divider()

            if model.transfers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "arrow.left.arrow.right.circle")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("No recent transfers")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(model.transfers) { record in
                            TransferRow(record: record) {
                                model.cancelTransfer(record)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 320)
            }
        }
        .frame(width: 340)
    }
}

private struct TransferRow: View {
    let record: TransferRecord
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: record.direction == .download ? "arrow.down.circle.fill" : "arrow.up.circle.fill")
                    .foregroundStyle(statusColor)
                VStack(alignment: .leading, spacing: 1) {
                    Text(record.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let subtitle = record.subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if record.status == .completed, let url = record.revealedURL {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    } label: {
                        Image(systemName: "magnifyingglass.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Show in Finder")
                } else if record.status == .active {
                    Button(action: onCancel) {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Cancel transfer")
                }
            }

            if record.status == .active || record.status == .queued {
                ProgressView(value: record.progress)
                    .tint(Color.greencordEmerald)
            }

            HStack {
                Text(statusText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                if let eta = record.etaString {
                    Text(eta)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private var statusColor: Color {
        switch record.status {
        case .completed: return .greencordEmerald
        case .failed: return .red
        case .cancelled: return .secondary
        default: return .accentColor
        }
    }

    private var statusText: String {
        switch record.status {
        case .queued:
            return "Queued"
        case .active:
            let done = ByteCountFormatter.string(fromByteCount: Int64(record.bytesDone), countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: Int64(record.bytesTotal), countStyle: .file)
            let speed = ByteCountFormatter.string(fromByteCount: Int64(record.speedBytesPerSec), countStyle: .file)
            return "\(done) / \(total) • \(speed)/s"
        case .completed:
            return "Done • \(ByteCountFormatter.string(fromByteCount: Int64(record.bytesTotal), countStyle: .file))"
        case .cancelled:
            return "Cancelled"
        case .failed(let msg):
            return msg
        }
    }
}

struct ConflictResolutionSheet: View {
    let request: TransferConflictRequest
    @State private var applyToAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\"\(request.filename)\" already exists")
                        .font(.headline)
                    Text("Choose how to handle this file in \(request.destinationLabel).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Apply to all remaining conflicts", isOn: $applyToAll)

            HStack {
                Button("Skip") { request.onResolve(.skip, applyToAll) }
                Spacer()
                Button("Keep Both") { request.onResolve(.keepBoth, applyToAll) }
                Button("Replace") { request.onResolve(.replace, applyToAll) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}
