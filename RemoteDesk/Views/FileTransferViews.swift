import SwiftUI
import rootshellVNC

/// Drawn over the remote screen while files are dragged on the Mac: release them here to download.
struct DownloadTarget: View {
    var isOver: Bool

    var body: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: isOver ? [] : [8, 6]))
            .foregroundStyle(.white)
            .background {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(isOver ? Color.accentColor.opacity(0.55) : Color.black.opacity(0.45))
            }
            .overlay {
                Label(isOver ? "Release to Download" : "Drop Here to Download", systemImage: "square.and.arrow.down")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .minimumScaleFactor(0.6)
                    .lineLimit(1)
            }
            .animation(.easeInOut(duration: 0.15), value: isOver)
    }
}

/// A compact progress capsule while uploads or downloads run. Tap to open Downloads.
struct TransfersPill: View {
    let transfers: VNCFileTransferController
    var onTap: () -> Void

    var body: some View {
        let active = transfers.transfers.filter(\.isActive)
        let total = active.reduce(Int64(0)) { $0 + $1.totalBytes }
        let done = active.reduce(Int64(0)) { $0 + $1.completedBytes }
        let uploading = active.contains { $0.direction == .upload }

        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: uploading ? "square.and.arrow.up" : "square.and.arrow.down")
                VStack(alignment: .leading, spacing: 4) {
                    Text(active.count == 1 ? active[0].name : "\(active.count) transfers")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if total > 0 {
                        ProgressView(value: Double(done), total: Double(total))
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                .frame(width: 180)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .glassSurface(in: Capsule(), interactive: true)
    }
}

/// Transfers from this session, and files downloaded from the Mac, ready to share or save to Files.
struct DownloadsView: View {
    let transfers: VNCFileTransferController
    @Environment(\.dismiss) private var dismiss
    private let store = VNCDownloadStore.shared

    var body: some View {
        NavigationStack {
            List {
                if !transfers.transfers.isEmpty {
                    Section("This Session") {
                        ForEach(transfers.transfers) { t in
                            TransferRow(transfer: t) { transfers.cancel(t.id) }
                        }
                    }
                }
                Section {
                    if store.downloads.isEmpty {
                        Text("Drag files on the Mac to the top of the screen to download them.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(store.downloads) { d in
                        HStack(spacing: 12) {
                            Image(systemName: d.isDirectory ? "folder" : "doc")
                                .foregroundStyle(.tint)
                                .frame(width: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(d.name).lineLimit(1)
                                Text(ByteCountFormatter.string(fromByteCount: d.byteCount, countStyle: .file))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            ShareLink(item: d.url) { Image(systemName: "square.and.arrow.up") }
                                .buttonStyle(.borderless)
                        }
                        .swipeActions {
                            Button("Delete", role: .destructive) { Task { await store.delete(d) } }
                        }
                    }
                } header: {
                    Text("Downloaded")
                } footer: {
                    Text("Downloads are kept temporarily. Use Share ▸ Save to Files to keep them.")
                }
            }
            .navigationTitle("Files")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if transfers.transfers.contains(where: { !$0.isActive }) {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Clear") { transfers.clearFinished() }
                    }
                }
            }
            .task { await store.refresh() }
        }
    }
}

private struct TransferRow: View {
    let transfer: VNCFileTransfer
    var onCancel: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: transfer.direction == .upload ? "square.and.arrow.up" : "square.and.arrow.down")
                .foregroundStyle(.tint)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.name).lineLimit(1)
                switch transfer.state {
                case .dragging, .preparing:
                    Text("Preparing…").font(.caption).foregroundStyle(.secondary)
                case .transferring:
                    if let f = transfer.fractionCompleted { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                case .completed:
                    Text(transfer.direction == .upload
                         ? "Uploaded\(transfer.remoteFolder.map { " to \(($0 as NSString).lastPathComponent)" } ?? "")"
                         : "Downloaded")
                        .font(.caption).foregroundStyle(.secondary)
                case .failed(let message):
                    Text(message).font(.caption).foregroundStyle(.red)
                case .cancelled:
                    Text("Cancelled").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if transfer.isActive {
                Button(action: onCancel) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel")
            }
        }
    }
}

/// Live dictation at the top of the screen: what's been heard, Cancel, and Send to type it on the Mac.
struct DictationBar: View {
    let dictation: Dictation
    var onSend: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "mic.fill")
                .font(.title3)
                .foregroundStyle(dictation.phase == .listening ? Color.red : .secondary)
                .symbolEffect(.pulse, isActive: dictation.phase == .listening)
            Group {
                switch dictation.phase {
                case .failed(let message):
                    Text(message).foregroundStyle(.secondary)
                case .listening where !dictation.transcript.isEmpty:
                    Text(dictation.transcript)
                default:
                    Text("Listening…").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .lineLimit(3)
            .frame(maxWidth: 420, alignment: .leading)

            Button { dictation.cancel() } label: {
                Image(systemName: "xmark").frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel Dictation")

            if dictation.phase == .listening {
                Button("Send") { onSend(dictation.finish()) }
                    .buttonStyle(.borderedProminent)
                    .disabled(dictation.transcript.isEmpty)
            }
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .glassSurface(in: Capsule())
        .transition(.move(edge: .top).combined(with: .opacity))
    }
}
