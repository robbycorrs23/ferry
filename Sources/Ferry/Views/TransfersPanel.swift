import SwiftUI
import FerryCore

struct TransfersPanel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let tm = model.transfers
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Transfers").font(.headline)
                summary
                Spacer()
                Button {
                    tm.setPaused(!tm.isPaused)
                } label: {
                    Label(tm.isPaused ? "Resume All" : "Pause All", systemImage: tm.isPaused ? "play.fill" : "pause.fill")
                }
                .controlSize(.small)
                .tint(tm.isPaused ? .green : nil)
                .buttonStyle(.borderedProminent)
                .help("⇧⌘P")

                Button("Clear Finished") { tm.clearFinished() }
                    .controlSize(.small)
                    .disabled(!tm.jobs.contains { $0.state.isFinished })
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { model.showTransfers = false }
                } label: { Image(systemName: "chevron.down") }
                    .buttonStyle(.borderless)
                    .help("Hide (⌘T)")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            if tm.isPaused {
                HStack {
                    Image(systemName: "pause.circle.fill")
                    Text("Transfers are paused. New transfers will wait until you resume.")
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.orange)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }

            Divider()

            if tm.jobs.isEmpty && model.edits.sessions.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "arrow.up.arrow.down").font(.title2).foregroundStyle(.tertiary)
                    Text("Drag files between panes, or select them and press ⇧⌘C.")
                        .foregroundStyle(.secondary).font(.callout)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if !model.edits.sessions.isEmpty {
                            sectionHeader("Editing: saves upload automatically")
                            ForEach(model.edits.sortedSessions) { s in
                                EditRow(session: s)
                                Divider().padding(.leading, 44)
                            }
                            if !tm.jobs.isEmpty { sectionHeader("Transfers") }
                        }
                        ForEach(tm.jobs) { job in
                            TransferRow(job: job)
                            Divider().padding(.leading, 44)
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func sectionHeader(_ t: String) -> some View {
        Text(t.uppercased())
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 8).padding(.bottom, 2)
    }

    @ViewBuilder private var summary: some View {
        let tm = model.transfers
        let active = tm.activeCount
        if active > 0 {
            HStack(spacing: 6) {
                Text("\(active) active").foregroundStyle(.secondary)
                if tm.overallSpeed > 0 {
                    Text("· \(Fmt.speed(tm.overallSpeed))").foregroundStyle(.secondary).monospacedDigit()
                }
                if let f = tm.overallFraction {
                    TransferBar(fraction: f, color: .accentColor).frame(width: 90)
                }
            }
            .font(.caption)
        }
    }
}

struct TransferRow: View {
    @Environment(AppModel.self) private var model
    let job: TransferJob
    @State private var hovering = false

    private var color: Color {
        switch job.state {
        case .running, .preparing, .queued: return job.direction == .upload ? .blue : .green
        case .paused: return .orange
        case .failed: return .red
        case .completed: return .green
        case .cancelled: return .gray
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: job.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(color)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(job.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                    Text(job.direction == .upload ? "→ \(job.server.name)" : "← \(job.server.name)")
                        .foregroundStyle(.secondary).lineLimit(1)
                    if let note = job.note {
                        Text(note)
                            .font(.caption)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Text(percentText).monospacedDigit().foregroundStyle(.secondary).font(.caption)
                }
                TransferBar(fraction: job.fraction, color: color,
                            indeterminate: job.state == .preparing)
                HStack(spacing: 6) {
                    Text(detailText).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    Text(job.destinationDir).lineLimit(1).truncationMode(.head).foregroundStyle(.tertiary)
                        .help(job.destinationDir)
                }
                .font(.caption)
                .foregroundStyle(job.state.isFailed ? Color.red : Color.secondary)
            }

            HStack(spacing: 2) { buttons }
                .buttonStyle(.borderless)
                .frame(width: 60, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(hovering ? Color.primary.opacity(0.04) : .clear)
        .onHover { hovering = $0 }
        .contextMenu {
            if job.direction == .download {
                Button("Show in Finder") { reveal() }
            }
            Button("Remove from List") { model.transfers.remove(job) }
        }
    }

    @ViewBuilder private var buttons: some View {
        let tm = model.transfers
        switch job.state {
        case .running, .preparing, .queued:
            Button { tm.pause(job) } label: { Image(systemName: "pause.circle") }.help("Pause")
            Button { tm.cancel(job) } label: { Image(systemName: "xmark.circle") }.help("Cancel")
        case .paused:
            Button { tm.resume(job) } label: { Image(systemName: "play.circle") }.help("Resume")
            Button { tm.cancel(job) } label: { Image(systemName: "xmark.circle") }.help("Cancel")
        case .failed:
            Button { tm.resume(job) } label: { Image(systemName: "arrow.clockwise.circle") }.help("Retry (continues where it stopped)")
            Button { tm.remove(job) } label: { Image(systemName: "xmark.circle") }.help("Remove")
        case .completed, .cancelled:
            if job.direction == .download && job.state == .completed {
                Button { reveal() } label: { Image(systemName: "magnifyingglass.circle") }.help("Show in Finder")
            }
            Button { tm.remove(job) } label: { Image(systemName: "xmark.circle") }.help("Remove")
        }
    }

    private func reveal() {
        let urls = job.roots.map { URL(fileURLWithPath: $0.destination) }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    private var percentText: String {
        switch job.state {
        case .completed: return "Done"
        case .preparing: return "Scanning…"
        case .queued: return "Waiting"
        default: return "\(Int((job.fraction * 100).rounded(.down)))%"
        }
    }

    private var detailText: String {
        switch job.state {
        case let .failed(msg): return msg
        case .cancelled: return "Cancelled"
        case .preparing: return "Counting files…"
        case .completed:
            var s = Fmt.bytes(job.totalBytes)
            if let f = job.files?.filter({ !$0.isDirectory }).count, f > 1 { s += " · \(f) files" }
            if let end = job.finishedAt { s += " · \(Fmt.time(end))" }
            return s
        default:
            var parts = ["\(Fmt.bytes(job.doneBytes)) of \(Fmt.bytes(job.totalBytes))"]
            if job.state == .running && job.speed > 0 { parts.append(Fmt.speed(job.speed)) }
            if let eta = job.eta { parts.append("\(Fmt.duration(eta)) left") }
            if job.state == .paused { parts.append("Paused") }
            if !job.fileCountText.isEmpty { parts.append(job.fileCountText) }
            if job.state == .running && !job.currentName.isEmpty && (job.files?.count ?? 0) > 1 { parts.append(job.currentName) }
            return parts.joined(separator: " · ")
        }
    }
}

extension TransferJob.State {
    var isFailed: Bool { if case .failed = self { return true }; return false }
}

struct EditRow: View {
    @Environment(AppModel.self) private var model
    let session: EditManager.Session

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil.circle.fill")
                .font(.system(size: 22))
                .foregroundStyle(session.error != nil ? Color.red : Color.accentColor)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(session.name).fontWeight(.medium)
                    Text("on \(session.server.name)").foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Group {
                    if session.uploading {
                        Text("Uploading…")
                    } else if let e = session.error {
                        Text(e).foregroundStyle(.red)
                    } else if let t = session.lastUploaded {
                        Text("Saved to server at \(Fmt.time(t)) · \(session.remotePath)")
                    } else {
                        Text("Watching for saves · \(session.remotePath)")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            }
            Spacer()
            HStack(spacing: 2) {
                if session.uploading { ProgressView().controlSize(.small) }
                Button { model.edits.reopen(session) } label: { Image(systemName: "arrow.up.forward.app") }
                    .help("Open in editor again")
                Button { model.edits.uploadNow(session) } label: { Image(systemName: "icloud.and.arrow.up") }
                    .help("Upload now")
                Button { model.edits.stop(session) } label: { Image(systemName: "xmark.circle") }
                    .help("Stop watching this file")
            }
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .contextMenu {
            Button("Show Local Copy in Finder") { model.edits.reveal(session) }
            Button("Stop Watching") { model.edits.stop(session) }
        }
    }
}
